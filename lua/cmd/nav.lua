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
-- Ring size 16. A blank line is empty or whitespace-only.
-- M.bind(map)
local keymap = require "keymap"
local commands = require "commands"
local prompt = require "prompt"
local buffer = require "buffer"
local view = require "view"
local hooks = require "hooks"
local echo = require "echo"

local M = {}

local RING_SIZE = 16
local JUMPS = {
  buffer_start = true, buffer_end = true, search = true, goto_line = true, matching_bracket = true,
}

local ring = {}
local before -- point recorded before the running jump command

hooks.add("pre_command", function(name)
  before = JUMPS[name] and view.current():point() or nil
end)

hooks.add("post_command", function(name)
  local from = before
  before = nil
  if not from or not JUMPS[name] then return end
  if view.current():point() == from then return end
  ring[#ring + 1] = from
  if #ring > RING_SIZE then table.remove(ring, 1) end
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

commands.define("matching_bracket", function()
  local buf, v = buffer.current(), view.current()
  local text = buf:text()
  local pos = v:point()
  local at = text:sub(pos + 1, pos + 1)
  local prev = pos > 0 and text:sub(pos, pos) or ""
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
  local depth = 0
  local i = from + 1 -- 1-based index of the bracket
  local stop = dir == 1 and #text or 1
  while true do
    local ch = text:sub(i, i)
    if ch == open then
      depth = depth + dir
    elseif ch == close then
      depth = depth - dir
    end
    if depth == 0 then
      v:set_point(i - 1)
      return
    end
    if i == stop then break end
    i = i + dir
  end
  echo.show("No matching bracket")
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
  if #ring == 0 then
    echo.show("Mark ring empty")
    return
  end
  view.current():set_point(table.remove(ring))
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
