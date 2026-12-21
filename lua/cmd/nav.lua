-- cmd.nav: navigation and the mark ring (D9).
--
-- Commands
--   goto_line           M-g        prompt "goto line: "; 1-based, clamped; bad input echoes an error
--   matching_bracket    C-]        jumps between ()[]{} pairs (point on or just after a bracket);
--                                  echo "No matching bracket" when none
--   forward_paragraph   C-down / C-S-down   to the next blank line (or buffer end)
--   backward_paragraph  C-up / C-S-up       to the previous blank line (or buffer start)
--   jump_back           M-,        pops the mark ring (echo "Mark ring empty" when empty)
--   recenter            C-l        scrolls so point's line is in the middle of the view
-- Mark ring: jumps push the position they left. A jump is any of buffer_start, buffer_end,
-- search, goto_line, matching_bracket that moved point (detected with pre/post_command hooks).
-- Ring size 16; entries are edit markers, so they follow edits. Ring entries are held strongly and
-- released when popped or dropped. A blank line is empty or whitespace-only.
-- M.bind(map)
local keymap = require "keymap"
local commands = require "commands"
local prompt = require "prompt"
local buffer = require "buffer"
local view = require "view"
local hooks = require "hooks"
local edit = require "edit"
local echo = require "echo"

local M = {}

local RING_SIZE = 16
local JUMPS = {
  buffer_start = true, buffer_end = true, search = true, goto_line = true, matching_bracket = true,
}

local ring = {}
local before -- fallback point when commands.frame is unavailable

local function origin_store()
  if commands.frame then
    local f = commands.frame()
    if f and f.data then return f.data end
  end
  return nil
end

hooks.add("pre_command", function(name)
  local from = JUMPS[name] and view.current():point() or nil
  local store = origin_store()
  if store then
    store.nav_before = from
  else
    before = from
  end
end)

local function drop(m) edit.release(m) end

hooks.add("post_command", function(name)
  local from
  local store = origin_store()
  if store then
    from = store.nav_before
    store.nav_before = nil
  else
    from = before
    before = nil
  end
  if not from or not JUMPS[name] then return end
  if view.current():point() == from then return end
  ring[#ring + 1] = edit.marker(buffer.current(), from)
  if #ring > RING_SIZE then drop(table.remove(ring, 1)) end
end)

local function move(pos)
  view.current():set_point(pos, { extend = keymap.shift_held() })
end

commands.define("goto_line", function()
  local text = prompt.read("goto line")
  if text == nil or text == "" then return end
  local n = text:match("^%s*([+-]?%d+)%s*$")
  if not n then
    echo.error("Not a line number")
    return
  end
  local buf, v = buffer.current(), view.current()
  local line = math.max(1, math.min(tonumber(n), buf:line_count()))
  v:set_point(buf:line_to_byte(line - 1))
end, "Go to a line number")

local PAIRS = { ["("] = ")", ["["] = "]", ["{"] = "}" }
local CLOSERS = { [")"] = "(", ["]"] = "[", ["}"] = "{" }

local CHUNK = 65536

-- Scans from byte `from` (the bracket) in direction `dir` for the bracket that balances it;
-- returns its byte offset or nil. Reads the buffer in chunks.
local function scan_bracket(buf, from, open, close, dir)
  local len = buf:len()
  local ob, cb = open:byte(), close:byte()
  local depth = 0
  local pos = from
  while pos >= 0 and pos < len do
    local start, n
    if dir == 1 then
      start, n = pos, math.min(CHUNK, len - pos)
    else
      n = math.min(CHUNK, pos + 1)
      start = pos + 1 - n
    end
    local chunk = buf:read(start, n)
    local i, last, step = 1, n, 1
    if dir == -1 then i, last, step = n, 1, -1 end
    while true do
      local c = chunk:byte(i)
      if c == ob then
        depth = depth + dir
      elseif c == cb then
        depth = depth - dir
      end
      if depth == 0 then return start + i - 1 end
      if i == last then break end
      i = i + step
    end
    pos = dir == 1 and start + n or start - 1
  end
end

commands.define("matching_bracket", function()
  local buf, v = buffer.current(), view.current()
  local pos = v:point()
  local at = buf:read(pos, 1)
  local prev = pos > 0 and buf:read(pos - 1, 1) or ""
  local from, open, close, dir
  if PAIRS[at] then
    from, open, close, dir = pos, at, PAIRS[at], 1
  elseif CLOSERS[at] then
    from, open, close, dir = pos, CLOSERS[at], at, -1
  elseif CLOSERS[prev] then
    from, open, close, dir = pos - 1, CLOSERS[prev], prev, -1
  elseif PAIRS[prev] then
    from, open, close, dir = pos - 1, prev, PAIRS[prev], 1
  else
    echo.show("No matching bracket")
    return
  end
  local found = scan_bracket(buf, from, open, close, dir)
  if found then
    v:set_point(found)
  else
    echo.show("No matching bracket")
  end
end, "Jump to the matching bracket")

local function blank(buf, line)
  local s, e = buf:line_bounds(line)
  return not buf:read(s, e - s):find("%S")
end

commands.define("forward_paragraph", function()
  local buf, v = buffer.current(), view.current()
  local last = buf:line_count() - 1
  local line = buf:byte_to_line(v:point())
  while line <= last and blank(buf, line) do line = line + 1 end
  while line <= last and not blank(buf, line) do line = line + 1 end
  move(line > last and buf:len() or buf:line_to_byte(line))
end, "Move to the next blank line")

commands.define("backward_paragraph", function()
  local buf, v = buffer.current(), view.current()
  local pos = v:point()
  local line = buf:byte_to_line(pos)
  -- Inside the text of a paragraph its own line is scanned too; at a line start or on a
  -- blank line the scan begins on the line above.
  if pos == buf:line_to_byte(line) or blank(buf, line) then line = line - 1 end
  while line >= 0 and blank(buf, line) do line = line - 1 end
  while line >= 0 and not blank(buf, line) do line = line - 1 end
  move(line < 0 and 0 or buf:line_to_byte(line))
end, "Move to the previous blank line")

commands.define("jump_back", function()
  while #ring > 0 do
    local m = table.remove(ring)
    local target_buf = m.buf
    local pos = m.pos
    drop(m)
    if target_buf and target_buf.alive ~= false then
      if target_buf ~= buffer.current() then
        view.current():set_buffer(target_buf)
        buffer.set_current(target_buf)
      end
      view.current():set_point(pos)
      return
    end
  end
  echo.show("Mark ring empty")
end, "Return to the position before the last jump")

commands.define("recenter", function()
  local buf, v = buffer.current(), view.current()
  local line = buf:byte_to_line(v:point())
  v.scroll_line = math.max(0, line - math.floor(v:visible_lines() / 2))
  v.follow = false
end, "Scroll so point's line is in the middle of the view")

function M.bind(map)
  local function bind(keys, cmd) keymap.bind(map, keys, cmd) end
  bind("M-g", "goto_line")
  bind("C-]", "matching_bracket")
  bind("C-down", "forward_paragraph")
  bind("C-S-down", "forward_paragraph")
  bind("C-up", "backward_paragraph")
  bind("C-S-up", "backward_paragraph")
  bind("M-,", "jump_back")
  bind("C-l", "recenter")
end

return M
