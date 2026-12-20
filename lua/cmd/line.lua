-- cmd.line: line editing (D7).
--
-- Commands
--   kill_line            C-k        kills to the end of the line; at the end of a line kills
--                                   the newline; consecutive kills append in the kill ring
--   kill_whole_line      C-S-k      kills the whole line including its newline
--   duplicate_line       C-S-d      duplicates the line (or the selected text) below
--   move_line_up         M-up       moves the line (or the lines touched by the selection)
--   move_line_down       M-down     up/down one line, keeping point's column
--   join_line            C-j        joins the next line onto this one with a single space
--                                   (trailing whitespace of this line and leading whitespace of
--                                   the next line removed)
--   open_line_below      C-enter    new empty line below, point on it
--   open_line_above      C-S-enter  new empty line above, point on it
-- M.bind(map)
local commands = require "commands"
local keymap = require "keymap"
local buffer = require "buffer"
local view = require "view"
local edit = require "edit"
local kill = require "cmd.kill"

local M = {}

-- Start and end (before the newline) of the line holding pos.
local function line_at(buf, pos)
  return buf:line_bounds(buf:byte_to_line(pos))
end

commands.define("kill_line", function()
  local buf, v = buffer.current(), view.current()
  local pos = v:point()
  local _, finish = line_at(buf, pos)
  if pos == finish then finish = math.min(finish + 1, buf:len()) end
  kill.kill(edit.delete(buf, pos, finish))
  v:set_point(pos)
end, "Kill to the end of the line, or the newline at its end")

commands.define("kill_whole_line", function()
  local buf, v = buffer.current(), view.current()
  local start, finish = line_at(buf, v:point())
  kill.kill(edit.delete(buf, start, math.min(finish + 1, buf:len())))
  v:set_point(start)
end, "Kill the whole line including its newline")

commands.define("duplicate_line", function()
  local buf, v = buffer.current(), view.current()
  local pos = v:point()
  local s, e = v:selection()
  if s then
    local text = buf:read(s, e - s)
    edit.insert(buf, e, text)
    local forward = pos == e
    v:set_point(forward and e + #text or e)
    v:set_mark(forward and e or e + #text)
    return
  end
  local start, finish = line_at(buf, pos)
  local text = buf:read(start, finish - start)
  if finish == buf:len() then
    edit.insert(buf, finish, "\n" .. text)
  else
    edit.insert(buf, finish + 1, text .. "\n")
  end
  v:set_point(pos + #text + 1)
end, "Duplicate the line or the selected text below")

-- First and last line touched by the selection (or the line of point). A selection that ends
-- at the start of a line does not touch that line.
local function touched_lines(buf, v)
  local s, e = v:selection()
  if not s then
    local l = buf:byte_to_line(v:point())
    return l, l
  end
  local last = buf:byte_to_line(e)
  if last > buf:byte_to_line(s) and e == buf:line_to_byte(last) then last = last - 1 end
  return buf:byte_to_line(s), last
end

-- Moves the lines [first, last] up (dir -1) or down (dir 1) past their neighbour.
local function move_lines(dir)
  local buf, v = buffer.current(), view.current()
  local first, last = touched_lines(buf, v)
  local other = dir < 0 and first - 1 or last + 1
  if other < 0 or other >= buf:line_count() then return end
  local point, mark = v:point(), v:mark()
  local ostart, ofinish = buf:line_bounds(other)
  local otext = buf:read(ostart, ofinish - ostart)
  local bstart = buf:line_to_byte(first)
  if dir < 0 then
    -- the block ends after its last line; the neighbour goes there, then leaves its old place
    if last == buf:line_count() - 1 then
      edit.insert(buf, buf:len(), "\n" .. otext)
    else
      edit.insert(buf, buf:line_to_byte(last + 1), otext .. "\n")
    end
    edit.delete(buf, ostart, bstart)
  else
    if other == buf:line_count() - 1 then
      edit.delete(buf, ostart - 1, ofinish)
    else
      edit.delete(buf, ostart, ofinish + 1)
    end
    edit.insert(buf, bstart, otext .. "\n")
  end
  local delta = dir * (#otext + 1)
  v:set_point(point + delta, { keep_goal = true })
  if mark then v:set_mark(mark + delta) end
end

commands.define("move_line_up", function() move_lines(-1) end, "Move the line or selected lines up")
commands.define("move_line_down", function() move_lines(1) end, "Move the line or selected lines down")

commands.define("join_line", function()
  local buf, v = buffer.current(), view.current()
  local line = buf:byte_to_line(v:point())
  if line + 1 >= buf:line_count() then return end
  local lstart, lend = buf:line_bounds(line)
  local nstart, nfinish = buf:line_bounds(line + 1)
  local text = buf:read(lstart, lend - lstart)
  local finish = lstart + #text:match("^(.-)[ \t]*$")
  local rest = buf:read(nstart, nfinish - nstart)
  local indent = #rest:match("^[ \t]*")
  local sep = (finish > lstart and indent < #rest) and " " or ""
  edit.replace(buf, finish, nstart + indent, sep)
  v:set_point(finish)
end, "Join the next line onto this one with a single space")

commands.define("open_line_below", function()
  local buf, v = buffer.current(), view.current()
  local _, finish = line_at(buf, v:point())
  edit.insert(buf, finish, "\n")
  v:set_point(finish + 1)
end, "Open an empty line below")

commands.define("open_line_above", function()
  local buf, v = buffer.current(), view.current()
  local start = line_at(buf, v:point())
  edit.insert(buf, start, "\n")
  v:set_point(start)
end, "Open an empty line above")

function M.bind(map)
  keymap.bind(map, "C-k", "kill_line")
  keymap.bind(map, "C-S-k", "kill_whole_line")
  keymap.bind(map, "C-S-d", "duplicate_line")
  keymap.bind(map, "M-up", "move_line_up")
  keymap.bind(map, "M-down", "move_line_down")
  keymap.bind(map, "C-j", "join_line")
  keymap.bind(map, "C-enter", "open_line_below")
  keymap.bind(map, "C-S-enter", "open_line_above")
end

return M
