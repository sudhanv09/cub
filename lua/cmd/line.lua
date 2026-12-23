-- cmd.line: line editing (D7).
--
-- Commands
--   kill_line            C-k        kills to the end of the line; at the end of a line kills
--                                   the newline; consecutive kills append in the kill ring;
--                                   with a numeric prefix N kills N lines forward (N=0 kills
--                                   back to the line start, N<0 kills backward)
--   kill_whole_line      C-S-k      kills the whole line including its newline
--   duplicate_line       C-S-d      duplicates the line (or the selected text) below
--   move_line_up         M-up       moves the line (or the lines touched by the selection)
--   move_line_down       M-down     up/down one line, keeping point's column
--   join_line            C-j        joins the next line onto this one with a single space
--                                   (trailing whitespace of this line and leading whitespace of
--                                   the next line removed); with a numeric prefix N joins N
--                                   following lines, negative N joins preceding lines
--   open_line            C-o        inserts a newline at point, leaving point before it; with
--                                   a numeric prefix N inserts N newlines (N=0 moves point to
--                                   the end of the line)
--   open_line_below      C-enter    new empty line below, point on it
--   open_line_above      C-S-enter  new empty line above, point on it
-- M.bind(map)
local commands = require "commands"
local buffer = require "buffer"
local view = require "view"
local edit = require "edit"
local kill = require "cmd.kill"

local M = {}

-- Start and end (before the newline) of the line holding pos.
local function line_at(buf, pos)
  return buf:line_bounds(buf:byte_to_line(pos))
end

local function narrow_bounds(buf)
  local n = package.loaded.narrow
  if n and n.bounds then return n.bounds(buf) end
  return 0, buf:len()
end

local function narrow_line_bounds(buf)
  local n = package.loaded.narrow
  if n and n.line_bounds then return n.line_bounds(buf) end
  return 0, buf:line_count() - 1
end

commands.define("kill_line", function()
  local buf, v = buffer.current(), view.current()
  local pos = v:point()
  local lo, hi = narrow_bounds(buf)
  local target, prepend
  if commands.prefix_arg == nil then
    if pos >= hi then return end
    local _, finish = line_at(buf, pos)
    finish = math.min(finish, hi)
    local rest = buf:read(pos, finish - pos)
    if rest:find("[^ \t]") then
      target = finish
    else
      target = finish < hi and buf:next_char(finish) or finish
    end
  else
    local n = commands.numeric_prefix(1)
    local line = buf:byte_to_line(pos)
    if n >= 0 then
      local target_line = line + n
      target = target_line < buf:line_count() and buf:line_to_byte(target_line) or hi
    else
      target = buf:line_to_byte(math.max(0, line + n))
    end
    target = math.max(lo, math.min(target, hi))
    prepend = target < pos
  end
  target = math.max(lo, math.min(target, hi))
  if target == pos then return end
  local s, e = pos, target
  if e < s then s, e = e, s end
  s = math.max(lo, s)
  e = math.min(hi, e)
  if s >= e then return end
  kill.kill(edit.delete(buf, s, e), prepend)
  v:set_point(s)
end, "Kill to the end of the line, or N lines with a prefix argument")

commands.define("kill_whole_line", function()
  local buf, v = buffer.current(), view.current()
  local lo, hi = narrow_bounds(buf)
  local start, finish = line_at(buf, v:point())
  local s = math.max(lo, start)
  local e = math.min(hi, buf:next_char(finish))
  if s >= e then return end
  kill.kill(edit.delete(buf, s, e))
  v:set_point(s)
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
  local lo, hi = narrow_bounds(buf)
  local start, finish = line_at(buf, pos)
  start = math.max(lo, start)
  finish = math.min(hi, finish)
  local text = buf:read(start, finish - start)
  if finish == hi then
    text = "\n" .. text
    edit.insert(buf, finish, text)
  else
    -- the copy ends as its line does ("\n", or "\r\n" in a mixed file)
    local after = buf:next_char(finish)
    text = text .. buf:read(finish, after - finish)
    edit.insert(buf, after, text)
  end
  v:set_point(pos + #text)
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
  local lo, hi = narrow_bounds(buf)
  local first_line, last_line = narrow_line_bounds(buf)
  local first, last = touched_lines(buf, v)
  local other = dir < 0 and first - 1 or last + 1
  if other < first_line or other > last_line then return end
  local point, mark = v:point(), v:mark()
  local ostart, ofinish = buf:line_bounds(other)
  local bstart = buf:line_to_byte(first)
  -- Lines move with their own line end, "\n" or the "\r\n" of a mixed file.
  local term, delta
  if dir < 0 then
    local insert_pos = last == buf:line_count() - 1 and buf:len() or buf:line_to_byte(last + 1)
    if ostart < lo or insert_pos > hi then return end
    local otext = buf:read(ostart, ofinish - ostart)
    term = buf:read(ofinish, bstart - ofinish)
    -- the block ends after its last line; the neighbour goes there, then leaves its old place
    if last == buf:line_count() - 1 then
      edit.insert(buf, buf:len(), term .. otext)
    else
      edit.insert(buf, insert_pos, otext .. term)
    end
    edit.delete(buf, ostart, bstart)
    delta = -(#otext + #term)
  else
    local ds, de = ostart, ofinish
    if other == buf:line_count() - 1 then
      ds = select(2, buf:line_bounds(last))
      term = buf:read(ds, ostart - ds)
    else
      de = buf:next_char(ofinish)
      term = buf:read(ofinish, de - ofinish)
    end
    if bstart < lo or ds < lo or de > hi then return end
    local otext = buf:read(ostart, ofinish - ostart)
    edit.delete(buf, ds, de)
    edit.insert(buf, bstart, otext .. term)
    delta = #otext + #term
  end
  v:set_point(point + delta, { keep_goal = true })
  if mark then v:set_mark(mark + delta) end
end

commands.define("move_line_up", function() move_lines(-1) end, "Move the line or selected lines up")
commands.define("move_line_down", function() move_lines(1) end, "Move the line or selected lines down")

-- Joins line `left` and its following line, returning the byte offset of the join.
local function join_at(buf, left)
  local first_line, last_line = narrow_line_bounds(buf)
  if left < first_line or left + 1 > last_line then return nil end
  local lo, hi = narrow_bounds(buf)
  local lstart, lend = buf:line_bounds(left)
  local nstart, nfinish = buf:line_bounds(left + 1)
  local text = buf:read(lstart, lend - lstart)
  local finish = lstart + #(text:match("^(.-)[ \t]*$"))
  local rest = buf:read(nstart, nfinish - nstart)
  -- not a space carrying a combining mark: that is a character of the line
  local indent = buf:cluster_start(nstart + #(rest:match("^[ \t]*"))) - nstart
  if finish < lo or nstart + indent > hi then return nil end
  local sep = (finish > lstart and indent < #rest) and " " or ""
  edit.replace(buf, finish, nstart + indent, sep)
  return finish
end

commands.define("join_line", function()
  local buf, v = buffer.current(), view.current()
  local first_line = narrow_line_bounds(buf)
  local line = buf:byte_to_line(v:point())
  local n = commands.prefix_arg == nil and 1 or commands.numeric_prefix(1)
  if n == 0 then return end
  local anchor
  if n > 0 then
    for _ = 1, n do
      local f = join_at(buf, line)
      if not f then break end
      if not anchor then anchor = f end
    end
  else
    for _ = 1, -n do
      if line <= first_line then break end
      local f = join_at(buf, line - 1)
      if not f then break end
      line = line - 1
      anchor = f
    end
  end
  if anchor then v:set_point(anchor) end
end, "Join the next line onto this one with a single space")

commands.define("open_line", function()
  local buf, v = buffer.current(), view.current()
  local pos = v:point()
  if commands.prefix_arg == nil then
    edit.insert(buf, pos, "\n")
    v:set_point(pos)
    return
  end
  local n = commands.numeric_prefix(1)
  if n < 0 then error("Repetition argument has to be non-negative", 0) end
  if n == 0 then
    local _, hi = narrow_bounds(buf)
    local _, finish = line_at(buf, pos)
    v:set_point(math.min(finish, hi))
    return
  end
  edit.insert(buf, pos, string.rep("\n", n))
  v:set_point(pos)
end, "Insert a newline at point, leaving point before it")

commands.define("open_line_below", function()
  local buf, v = buffer.current(), view.current()
  local _, hi = narrow_bounds(buf)
  local _, finish = line_at(buf, v:point())
  finish = math.min(finish, hi)
  edit.insert(buf, finish, "\n")
  v:set_point(finish + 1)
end, "Open an empty line below")

commands.define("open_line_above", function()
  local buf, v = buffer.current(), view.current()
  local lo = narrow_bounds(buf)
  local start = line_at(buf, v:point())
  start = math.max(lo, start)
  edit.insert(buf, start, "\n")
  v:set_point(start)
end, "Open an empty line above")

return M
