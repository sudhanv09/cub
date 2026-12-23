-- cmd.comment: commenting commands.
--
-- Comment syntax is per major mode: comment_start / comment_end (modes.define_major). A mode
-- without comment_start makes both commands echo a message and change nothing.
-- Setting: comment_column (column of comments added after code).
--
-- Commands
--   comment_dwim   M-;       active region: comments its non-blank lines at their common
--                            indentation, or uncomments them when all are comments. Otherwise
--                            a blank line gets a comment, a line with a comment moves point
--                            into it, and any other line gets one at comment_column.
--   comment_line   C-x C-;   toggles the comment of the region's lines, or of N lines (C-u N,
--                            negative: upwards) and moves to the next line.
--
-- API
--   M.split(line, start) -> code, index
--     code: the line with the contents of string literals blanked and everything from the
--     comment on removed (byte positions unchanged); index: where the comment starts, or nil.
--     Only single-line strings are recognized. Without start: the line itself.
local commands = require "commands"
local buffer = require "buffer"
local view = require "view"
local edit = require "edit"
local vars = require "vars"
local modes = require "modes"
local echo = require "echo"

local M = {}

vars.define("comment_column", {
  default = 32,
  type = "integer",
  doc = "Column where comment_dwim starts a comment after code.",
})

function M.split(line, start)
  if not start then return line, nil end
  local parts, n, done, i = {}, 0, 1, 1
  local comment
  while true do
    local q = line:find("[\"'`]", i)
    local c = line:find(start, i, true)
    if c and (not q or c < q) then
      comment = c
      break
    end
    if not q then break end
    local quote, j = line:byte(q), q + 1
    while j <= #line do
      local b = line:byte(j)
      if b == quote then break end
      j = j + (b == 92 and 2 or 1)
    end
    local finish = math.min(j, #line + 1)
    parts[n + 1], parts[n + 2] = line:sub(done, q), string.rep(" ", finish - q - 1)
    n, done, i = n + 2, finish, finish + 1
  end
  parts[n + 1] = line:sub(done, comment and comment - 1)
  return table.concat(parts), comment
end

-- The comment strings of the current buffer, or nil after echoing that there are none.
local function syntax(buf)
  local spec = modes.get_major(buf.major_mode)
  if spec and spec.comment_start then return spec.comment_start, spec.comment_end or "" end
  echo.show("No comment syntax in " .. (buf.major_mode or "fundamental-mode"))
end

local function escape(s) return (s:gsub("%p", "%%%0")) end

local function line_text(buf, line)
  local ls, le = buf:line_bounds(line)
  return buf:read(ls, le - ls), ls, le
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

-- Uncomments lines first..last when every non-blank one is a comment, else comments them.
local function toggle(buf, first, last, start, finish)
  local lo, hi = narrow_bounds(buf)
  local first_line, last_line = narrow_line_bounds(buf)
  first = math.max(first, first_line)
  last = math.min(last, last_line)
  if first > last then return end
  local commented, indent = true, nil
  local eligible = {}
  for line = first, last do
    local text, ls, le = line_text(buf, line)
    if ls >= lo and le <= hi then
      local ws = #text:match("^[ \t]*")
      if ws < #text then
        eligible[line] = true
        indent = math.min(indent or ws, ws)
        commented = commented and text:sub(ws + 1, ws + #start) == start
      end
    end
  end
  if not indent then return end
  -- A repeated last character ("---", "///") belongs to the opener.
  local opener = "^[ \t]*()" .. escape(start) .. escape(start:sub(-1)) .. "* ?()"
  local closer = finish ~= "" and "() ?" .. escape(finish) .. "[ \t]*$"
  for line = last, first, -1 do
    if eligible[line] then
      local text, ls, le = line_text(buf, line)
      if commented then
        local from, to = text:match(opener)
        local tail = closer and text:match(closer, to)
        if tail then edit.delete(buf, ls + tail - 1, le) end
        edit.delete(buf, ls + from - 1, ls + to - 1)
      else
        if finish ~= "" then edit.insert(buf, le, " " .. finish) end
        edit.insert(buf, ls + indent, start .. " ")
      end
    end
  end
end

-- First and last line of the selection s..e (a selection ending at a line start does not
-- include that line).
local function region_lines(buf, s, e)
  local first, last = buf:byte_to_line(s), buf:byte_to_line(e)
  if last > first and e == buf:line_to_byte(last) then last = last - 1 end
  return first, last
end

commands.define("comment_dwim", function()
  local buf, v = buffer.current(), view.current()
  local start, finish = syntax(buf)
  if not start then return end
  local s, e = v:selection()
  if s then
    local first, last = region_lines(buf, s, e)
    toggle(buf, first, last, start, finish)
    v:deactivate_mark()
    return
  end
  v:deactivate_mark()
  local lo, hi = narrow_bounds(buf)
  local line_s, line_e = buf:line_bounds(buf:byte_to_line(v:point()))
  local ls, le = math.max(line_s, lo), math.min(line_e, hi)
  if ls > le then
    echo.show("Text is outside the narrowed part")
    return
  end
  local text = buf:read(ls, le - ls)
  local tail = finish ~= "" and " " .. finish or ""
  if not text:find("%S") then
    edit.insert(buf, le, start .. " " .. tail)
    v:set_point(le + #start + 1)
    return
  end
  local _, at = M.split(text, start)
  if at then
    local after = at + #start
    if text:byte(after) == 32 then after = after + 1 end
    v:set_point(ls + after - 1)
    return
  end
  local from = le - #text:match("[ \t]*$")
  local pad = math.max(1, vars.get("comment_column") - v:column(from))
  local lead = string.rep(" ", pad) .. start .. " "
  edit.replace(buf, from, le, lead .. tail)
  v:set_point(from + #lead)
end, "Comment or uncomment the region, or add or find the line's comment")

commands.define("comment_line", function()
  local buf, v = buffer.current(), view.current()
  local start, finish = syntax(buf)
  if not start then return end
  local s, e = v:selection()
  if s then
    local first, last = region_lines(buf, s, e)
    toggle(buf, first, last, start, finish)
    v:deactivate_mark()
    return
  end
  local n = commands.numeric_prefix()
  if n == 0 then return end
  local first_line, last_line = narrow_line_bounds(buf)
  local lo, hi = narrow_bounds(buf)
  local line = buf:byte_to_line(v:point())
  local first, last = line, math.min(line + n - 1, last_line)
  if n < 0 then first, last = math.max(first_line, line + n + 1), line end
  toggle(buf, first, last, start, finish)
  v:deactivate_mark()
  -- Re-read bounds after toggle mutated the buffer.
  first_line, last_line = narrow_line_bounds(buf)
  lo, hi = narrow_bounds(buf)
  local target = n > 0 and last + 1 or first - 1
  if target > last_line then
    v:set_point(hi)
  else
    local text, ls = line_text(buf, math.max(first_line, target))
    v:set_point(math.max(lo, math.min(ls + #text:match("^[ \t]*"), hi)))
  end
end, "Comment or uncomment lines and move to the next one")

return M
