-- cmd.kill: the kill ring (D11), plus copy / cut / paste on the system clipboard.
--
-- The ring holds up to config.kill_ring_size entries, newest first. Every push also sets the
-- system clipboard. Consecutive kills (the previous command is in M.kill_commands) grow the
-- newest entry instead of adding one. An entry killed as a rectangle is yanked as one until a
-- later kill is appended to it.
--
-- Commands
--   copy      C-c   copies the selection to the ring (echo "Copied N bytes")
--   cut       C-x   copies, then deletes the selection (echo "Cut N bytes")
--   paste     C-v   yanks: inserts the newest ring entry, replacing an active selection; when the
--                   system clipboard text is not what cub last put there, that text is yanked
--                   (and pushed to the ring) instead. Point ends after the text and the mark
--                   before it; with C-u the other way round
--   yank_pop  M-y   right after paste/yank_pop: replaces the yanked text by the next older ring
--                   entry (cycling); otherwise echoes "Previous command was not a yank"
--   copy_region M-w / kill_region C-w
--                   copy_region that keeps the ring's rules: kill_region appends to a preceding
--                   kill (prepends when point is before the mark)
--   append_next_kill C-M-w  the next command, if it kills or copies, appends to the newest entry
-- In rectangle mark mode (cmd.rect) these act on the rectangle.
-- API
--   M.kill(text, prepend)   pushes text (appends to / prepends to the newest entry when the
--                           previous command was a kill); empty text is ignored
--   M.newest() -> text|nil  what paste would insert: text another program copied, else the
--                           newest entry
--   M.kill_commands         set of command names that count as kills for appending; modules
--                           defining kill commands add their names here
-- M.bind(map)
local core = require "core"
local commands = require "commands"
local buffer = require "buffer"
local view = require "view"
local echo = require "echo"
local basic = require "cmd.basic"
local edit = require "edit"
local config = require "config"
local hooks = require "hooks"
local rect = require "cmd.rect"

local M = {}

M.kill_commands = {
  kill_line = true, kill_whole_line = true, kill_word = true, backward_kill_word = true,
  kill_region = true,
}

local ring = {}         -- { text = s, rect = lines|nil }, newest first
local clip_text = nil   -- what cub last put on the system clipboard
local appending = false -- the next kill appends to the newest entry
-- The last yank while it can be popped: [start, finish) of `buf` took the place of `before`
-- with point at `at`; `point` is where the yank left point.
local yank = nil

local function set_clip(text)
  clip_text = text
  core.sys.clip_set(text)
end

local function push(text, lines)
  table.insert(ring, 1, { text = text, rect = lines })
  for i = #ring, config.kill_ring_size + 1, -1 do ring[i] = nil end
  set_clip(text)
end

function M.kill(text, prepend)
  if text == "" then return end
  if (appending or M.kill_commands[commands.last]) and ring[1] then
    local newest = ring[1].text
    ring[1] = { text = prepend and (text .. newest) or (newest .. text) }
    set_clip(ring[1].text)
  else
    push(text)
  end
end

-- What copying [from, to) of buf gives; a terminal leaves out the newlines that only wrap a line.
local function text_of(buf, from, to)
  if buf.copy_text then return buf.copy_text(buf, from, to) end
  return buf:read(from, to - from)
end

function M.newest()
  local clip = core.sys.clip_get()
  if clip and clip ~= "" and clip ~= clip_text then return clip end
  return ring[1] and ring[1].text
end

-- Copies the selection to the ring; returns its byte count or nil without a selection.
-- `killing` text joins a preceding kill.
local function copy_selection(killing)
  local v = view.current()
  local s, e = v:selection()
  if not s then return nil end
  local buf = buffer.current()
  local narrow = package.loaded.narrow
  if narrow and narrow.active and narrow.active(buf) then
    local lo, hi = narrow.bounds(buf)
    s = math.max(s, lo)
    e = math.min(e, hi)
    if s >= e then return nil end
  end
  if buf.rectangle_mark then
    local lines = rect.extract()
    local text = table.concat(lines, "\n")
    push(text, lines)
    return #text
  end
  local text = text_of(buf, s, e)
  if killing or appending then M.kill(text, v:point() == s) else push(text) end
  return e - s
end

commands.define("copy", function()
  local n = copy_selection()
  if n then echo.show(string.format("Copied %d bytes", n)) end
end, "Copy the selection to the kill ring and clipboard")

commands.define("cut", function()
  local n = copy_selection()
  if not n then return end
  basic.delete_selection()
  echo.show(string.format("Cut %d bytes", n))
end, "Cut the selection to the kill ring and clipboard")

-- Inserts a ring entry at point and returns its yank record; point ends after the text and
-- record.mark is where it starts.
local function insert_entry(entry)
  local buf, v = buffer.current(), view.current()
  local record
  if entry.rect then
    record = rect.insert(entry.rect)
  else
    local start = v:selection() or v:point()
    basic.insert_text(entry.text)
    record = { start = start, finish = v:point(), before = "", at = start, mark = start }
  end
  record.buf = buf
  return record
end

-- Leaves the mark at one end of the yanked text and point at the other (first end: flipped).
local function place(record, flipped, set_mark)
  local v = view.current()
  local first, after = record.mark, v:point()
  set_mark(flipped and after or first)
  if flipped then v:set_point(first) end
  record.point, record.flipped = v:point(), flipped
end

commands.define("paste", function()
  if buffer.current().terminal then return commands.run("terminal_paste") end
  local clip = core.sys.clip_get()
  if clip ~= "" and clip ~= clip_text then push(clip) end
  local entry = ring[1]
  if not entry then return end
  if rect.active() then rect.delete(true) end
  local record = insert_entry(entry)
  record.index = 1
  place(record, type(commands.prefix_arg) == "table", function(pos)
    local buf, v = buffer.current(), view.current()
    basic.push_mark(pos, buf._mark_ever_set and v:raw_mark() or nil)
  end)
  yank = record
end, "Yank the newest kill ring entry; with C-u leave point before it")

commands.define("yank_pop", function()
  local v = view.current()
  if (commands.last ~= "paste" and commands.last ~= "yank_pop") or not yank
      or yank.buf ~= buffer.current() or v:point() ~= yank.point then
    echo.show("Previous command was not a yank")
    return
  end
  local index = yank.index % #ring + 1
  edit.replace(yank.buf, yank.start, yank.finish, yank.before)
  v:set_point(yank.at)
  local record = insert_entry(ring[index])
  record.index = index
  place(record, yank.flipped, function(pos)
    v:set_mark(pos)
    v:deactivate_mark()
  end)
  yank = record
end, "Replace the yanked text by the next older kill ring entry")

-- What the last copy_region without a selection took: { buf, gen, point, s, e }.
local copied = nil

-- Copies the symbol at point; called again right after, the next larger thing around it.
local function copy_at_point()
  local buf, v = buffer.current(), view.current()
  local pos = v:point()
  local again = commands.last == "copy_region"
  local c = copied
  if again and not c then return end -- a second press after copying a selection
  copied = nil
  again = again and c.buf == buf and c.gen == buf.gen and c.point == pos
  local things = require "things"
  local s, e, name
  if not again then
    s, e = things.symbol(buf, pos)
    name = "symbol"
    if not s then s, e, name = things.around(buf, pos, pos) end
    if not s or not buf:read(s, e - s):find("%S") then return echo.show("Nothing to copy here") end
  else
    s, e, name = things.around(buf, c.s, c.e)
    if not s then s, e, name = c.s, c.e, "buffer" end
    table.remove(ring, 1) -- one entry for the whole run
  end
  local text = buf:read(s, e - s)
  push(text)
  copied = { buf = buf, gen = buf.gen, point = pos, s = s, e = e }
  local line = text:gsub("%s*\n.*", " ...")
  echo.show("Copied " .. name .. ": " .. line)
end

commands.define("copy_region", function()
  if not view.current():selection() then return copy_at_point() end
  copied = nil
  local n = copy_selection()
  view.current():deactivate_mark()
  if n then echo.show(string.format("Copied %d bytes", n)) end
end, "Copy the region; without one the symbol at point, and a larger piece each time it is repeated")

commands.define("kill_region", function()
  local n = copy_selection(true)
  if not n then
    echo.show("No active region")
    return
  end
  basic.delete_selection()
  echo.show(string.format("Cut %d bytes", n))
end, "Kill the active region to the kill ring and deactivate the mark")

commands.define("append_next_kill", function()
  appending = true
  echo.show("If the next command is a kill, it appends")
end, "Make the next kill or copy append to the newest kill ring entry")

-- Commands that come between C-M-w and the kill.
local KEEPS_APPENDING = {
  append_next_kill = true, universal_argument = true, digit_argument = true,
  negative_argument = true, execute_extended_command = true,
}

hooks.add("post_command", function(name)
  if not KEEPS_APPENDING[name] and not commands.busy() then appending = false end
end)

return M
