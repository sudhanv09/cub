-- cmd.kill: the kill ring (D11), plus copy / cut / paste on the system clipboard.
--
-- The ring holds up to config.kill_ring_size entries, newest first. Every push also sets the
-- system clipboard. Consecutive kills (the previous command is in M.kill_commands) grow the
-- newest entry instead of adding one.
--
-- Commands
--   copy      C-c   copies the selection to the ring (echo "Copied N bytes")
--   cut       C-x   copies, then deletes the selection (echo "Cut N bytes")
--   paste     C-v   yanks: inserts the newest ring entry, replacing an active selection; when the
--                   system clipboard text is not what cub last put there, that text is yanked
--                   (and pushed to the ring) instead
--   yank_pop  M-y   right after paste/yank_pop: replaces the yanked text by the next older ring
--                   entry (cycling); otherwise echoes "Previous command was not a yank"
-- API
--   M.kill(text, prepend)   pushes text (appends to / prepends to the newest entry when the
--                           previous command was a kill); empty text is ignored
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

local M = {}

M.kill_commands = {
  kill_line = true, kill_whole_line = true, kill_word = true, backward_kill_word = true,
  kill_region = true,
}

local ring = {}         -- newest first
local clip_text = nil   -- what cub last put on the system clipboard
local yank = nil        -- { buf, start, finish, index } of the last yank, while it can be popped

local function set_clip(text)
  clip_text = text
  core.sys.clip_set(text)
end

local function push(text)
  table.insert(ring, 1, text)
  for i = #ring, config.kill_ring_size + 1, -1 do ring[i] = nil end
  set_clip(text)
end

function M.kill(text, prepend)
  if text == "" then return end
  if M.kill_commands[commands.last] and ring[1] then
    ring[1] = prepend and (text .. ring[1]) or (ring[1] .. text)
    set_clip(ring[1])
  else
    push(text)
  end
end

-- Copies the selection to the ring; returns its byte count or nil without a selection.
local function copy_selection()
  local s, e = view.current():selection()
  if not s then return nil end
  push(buffer.current():read(s, e - s))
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

commands.define("paste", function()
  local clip = core.sys.clip_get()
  local text
  if clip ~= "" and clip ~= clip_text then
    push(clip)
    text = clip
  else
    text = ring[1]
  end
  if not text then return end
  local v = view.current()
  local start = v:selection() or v:point()
  basic.insert_text(text)
  yank = { buf = buffer.current(), start = start, finish = v:point(), index = 1 }
end, "Yank the newest kill ring entry or the changed clipboard text")

commands.define("yank_pop", function()
  local v = view.current()
  if (commands.last ~= "paste" and commands.last ~= "yank_pop") or not yank
      or yank.buf ~= buffer.current() or v:point() ~= yank.finish then
    echo.show("Previous command was not a yank")
    return
  end
  yank.index = yank.index % #ring + 1
  local text = ring[yank.index]
  v:set_point(edit.replace(yank.buf, yank.start, yank.finish, text))
  yank.finish = v:point()
end, "Replace the yanked text by the next older kill ring entry")

commands.define("copy_region", function()
  local n = copy_selection()
  view.current():deactivate_mark()
  if n then echo.show(string.format("Copied %d bytes", n)) end
end, "Copy the active region to the kill ring and deactivate the mark")

commands.define("kill_region", function()
  local n = copy_selection()
  if not n then
    echo.show("No active region")
    return
  end
  basic.delete_selection()
  echo.show(string.format("Cut %d bytes", n))
end, "Kill the active region to the kill ring and deactivate the mark")

return M
