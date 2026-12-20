-- cmd.indent: indentation (D6). Listed after cmd.basic in bindings, so its Enter and
-- Tab bindings replace cmd.basic's.
-- Settings: config.indent_width, config.indent_with_tabs, config.trim_trailing_whitespace,
-- config.ensure_final_newline (tab stops themselves are config.ui.tab_width, rendered by C3).
-- Settings are read when a command runs / a buffer is saved, never cached.
--
-- Commands
--   newline_and_indent   enter      newline, then the leading whitespace of the current line
--                                   (the part before point); replaces an active selection
--   indent               tab        with a selection: indent every touched line by one unit
--                                   (empty lines are left alone; the selection stays over the
--                                   same text); without: insert one indent unit at point (spaces
--                                   up to the next multiple of indent_width counted in
--                                   characters from the line start, or '\t')
--   dedent               S-tab      remove up to one indent unit (a tab, or up to indent_width
--                                   spaces) from the line / each selected line
-- before_save hooks (installed by this module): trim trailing whitespace and/or ensure a
-- final newline when the settings are on; the edits belong to the saving command's undo step.
-- M.bind(map)
local keymap = require "keymap"
local commands = require "commands"
local buffer = require "buffer"
local view = require "view"
local edit = require "edit"
local hooks = require "hooks"
local config = require "config"
local basic = require "cmd.basic"

local M = {}

local function unit_at(buf, pos)
  if config.indent_with_tabs then return "\t" end
  local width = math.max(1, config.indent_width)
  local col = buf:char_index(pos) - buf:char_index(buf:line_to_byte(buf:byte_to_line(pos)))
  return string.rep(" ", width - col % width)
end

-- First and last line touched by the selection s..e (a selection ending at a line start does
-- not touch that line).
local function touched_lines(buf, s, e)
  local first, last = buf:byte_to_line(s), buf:byte_to_line(e)
  if last > first and e == buf:line_to_byte(last) then last = last - 1 end
  return first, last
end

commands.define("newline_and_indent", function()
  local buf, v = buffer.current(), view.current()
  local from = v:selection() or v:point()
  local start = buf:line_to_byte(buf:byte_to_line(from))
  local ws = buf:read(start, from - start):match("^[ \t]*")
  basic.insert_text("\n" .. ws)
end, "Insert a newline and copy the line's indentation")

commands.define("indent", function()
  local buf, v = buffer.current(), view.current()
  local s, e = v:selection()
  if not s then
    basic.insert_text(unit_at(buf, v:point()))
    return
  end
  local point_at_end = v:point() == e
  local first, last = touched_lines(buf, s, e)
  local ns, ne = s, e
  for line = last, first, -1 do
    local ls, le = buf:line_bounds(line)
    if le > ls then
      local unit = unit_at(buf, ls)
      edit.insert(buf, ls, unit)
      if ls <= s then ns = ns + #unit end
      if ls < e then ne = ne + #unit end
    end
  end
  if point_at_end then
    v:set_point(ne)
    v:set_mark(ns)
  else
    v:set_point(ns)
    v:set_mark(ne)
  end
end, "Indent the selected lines or insert an indent unit")

commands.define("dedent", function()
  local buf, v = buffer.current(), view.current()
  local s, e = v:selection()
  local first, last
  if s then
    first, last = touched_lines(buf, s, e)
  else
    first = buf:byte_to_line(v:point())
    last = first
  end
  local width = math.max(1, config.indent_width)
  for line = last, first, -1 do
    local ls, le = buf:line_bounds(line)
    local lead = buf:read(ls, le - ls):match("^[ \t]*")
    local n
    if lead:sub(1, 1) == "\t" then
      n = 1
    else
      n = math.min(#lead:match("^ *"), width)
    end
    edit.delete(buf, ls, ls + n)
  end
end, "Remove one indent unit from the line or selected lines")

hooks.add("before_save", function(buf)
  if config.trim_trailing_whitespace then
    for line = buf:line_count() - 1, 0, -1 do
      local ls, le = buf:line_bounds(line)
      local text = buf:read(ls, le - ls)
      local trimmed = text:match("^(.-)[ \t]+$")
      if trimmed then edit.delete(buf, ls + #trimmed, le) end
    end
  end
  if config.ensure_final_newline then
    local len = buf:len()
    if len > 0 and buf:read(len - 1, 1) ~= "\n" then edit.insert(buf, len, "\n") end
  end
end)

function M.bind(map)
  keymap.bind(map, "enter", "newline_and_indent")
  keymap.bind(map, "S-enter", "newline_and_indent")
  keymap.bind(map, "tab", "indent")
  keymap.bind(map, "S-tab", "dedent")
end

return M
