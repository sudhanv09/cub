-- cmd.basic: 0.1 editing, motion, selection and undo commands.
--
-- Commands (name -> default keys). Motion commands extend the selection when the
-- triggering key had Shift (keymap.shift_held()), so each is bound with and without S-.
--   self_insert(text)  TEXT events       replaces an active selection
--   newline            enter
--   insert_tab         tab
--   delete_backward    backspace         deletes the selection if active, else one character
--   delete_forward     delete            idem, forward
--   forward_char       right / S-right   backward_char  left / S-left    (UTF-8 aware)
--   next_line          down / S-down     previous_line  up / S-up        (goal column)
--   line_start         home / S-home     line_end       end / S-end
--   page_down          pagedown / S-pagedown            page_up  pageup / S-pageup
--   buffer_start       C-home / C-S-home buffer_end     C-end / C-S-end
--   select_all         C-a
--   keyboard_quit      C-g / escape      clears the selection and the echo line
--   undo               C-z               redo  C-S-z / C-y
-- As in 0.1, Shift is ignored on enter, backspace, delete and on the Ctrl shortcuts a, g, y (and
-- C-S-c / C-S-x / C-S-v / C-S-f / C-S-q in their modules): each shifted key runs the command of
-- the unshifted one. C-S-z, C-S-s, C-S-k, C-S-d, C-S-r have their own meaning.
-- M.bind(map) binds the keys above.
local commands = require "commands"
local keymap = require "keymap"
local buffer = require "buffer"
local view = require "view"
local edit = require "edit"
local undo = require "undo"
local echo = require "echo"

local M = {}

-- Replaces the selection (if any) by text and puts point after it.
local function insert_text(text)
  local buf, v = buffer.current(), view.current()
  local s, e = v:selection()
  local pos
  if s then
    pos = edit.replace(buf, s, e, text)
  else
    pos = edit.insert(buf, v:point(), text)
  end
  v:set_point(pos)
end
M.insert_text = insert_text

-- Deletes the selection; returns true when there was one.
local function delete_selection()
  local buf, v = buffer.current(), view.current()
  local s, e = v:selection()
  if not s then return false end
  edit.delete(buf, s, e)
  v:set_point(s)
  return true
end
M.delete_selection = delete_selection

local function move(pos, opts)
  opts = opts or {}
  opts.extend = keymap.shift_held()
  view.current():set_point(pos, opts)
end

-- Vertical motion by `delta` lines keeping the goal column.
local function vertical(delta)
  local buf, v = buffer.current(), view.current()
  local pos = v:point()
  local goal = v.goal_col or v:column(pos)
  local line = math.max(0, math.min(buf:byte_to_line(pos) + delta, buf:line_count() - 1))
  move(v:pos_at_column(line, goal), { keep_goal = true })
  v.goal_col = goal
end

local function define(name, fn, doc) commands.define(name, fn, doc) end

define("self_insert", function(text) insert_text(text) end, "Insert the typed text")
define("newline", function() insert_text("\n") end, "Insert a newline")
define("insert_tab", function() insert_text("\t") end, "Insert a tab")

define("delete_backward", function()
  if delete_selection() then return end
  local buf, v = buffer.current(), view.current()
  local pos = v:point()
  local prev = buf:prev_char(pos)
  edit.delete(buf, prev, pos)
  v:set_point(prev)
end, "Delete the selection or the previous character")

define("delete_forward", function()
  if delete_selection() then return end
  local buf, v = buffer.current(), view.current()
  local pos = v:point()
  edit.delete(buf, pos, buf:next_char(pos))
  v:set_point(pos)
end, "Delete the selection or the next character")

define("forward_char", function()
  move(buffer.current():next_char(view.current():point()))
end, "Move one character right")
define("backward_char", function()
  move(buffer.current():prev_char(view.current():point()))
end, "Move one character left")
define("next_line", function() vertical(1) end, "Move to the next line")
define("previous_line", function() vertical(-1) end, "Move to the previous line")
define("page_down", function() vertical(math.max(1, view.current():visible_lines())) end, "Move one page down")
define("page_up", function() vertical(-math.max(1, view.current():visible_lines())) end, "Move one page up")

define("line_start", function()
  local buf = buffer.current()
  move((buf:line_bounds(buf:byte_to_line(view.current():point()))))
end, "Move to the start of the line")
define("line_end", function()
  local buf = buffer.current()
  local _, finish = buf:line_bounds(buf:byte_to_line(view.current():point()))
  move(finish)
end, "Move to the end of the line")
define("buffer_start", function() move(0) end, "Move to the start of the buffer")
define("buffer_end", function() move(buffer.current():len()) end, "Move to the end of the buffer")

define("select_all", function()
  local v = view.current()
  v:set_point(buffer.current():len())
  v:set_mark(0)
end, "Select the whole buffer")

define("keyboard_quit", function()
  view.current():deactivate_mark()
  echo.clear()
end, "Clear the selection and the echo line")

local function history(name, fn, done, empty)
  define(name, function()
    local buf, v = buffer.current(), view.current()
    local pos = fn(buf)
    v:deactivate_mark()
    if pos then
      v:set_point(pos)
      echo.show(done)
    else
      echo.show(empty)
    end
  end, name == "undo" and "Undo the last edit step" or "Redo the last undone step")
end
history("undo", undo.undo, "Undo", "Nothing to undo")
history("redo", undo.redo, "Redo", "Nothing to redo")

function M.bind(map)
  local function bind(keys, cmd) keymap.bind(map, keys, cmd) end
  bind("enter", "newline")
  bind("S-enter", "newline")
  bind("tab", "insert_tab")
  bind("backspace", "delete_backward")
  bind("S-backspace", "delete_backward")
  bind("delete", "delete_forward")
  bind("S-delete", "delete_forward")
  for _, m in ipairs {
    { "right", "forward_char" }, { "left", "backward_char" },
    { "down", "next_line" }, { "up", "previous_line" },
    { "home", "line_start" }, { "end", "line_end" },
    { "pagedown", "page_down" }, { "pageup", "page_up" },
    { "C-home", "buffer_start" }, { "C-end", "buffer_end" },
  } do
    bind(m[1], m[2])
    bind(keymap.normalize("S-" .. m[1]), m[2])
  end
  bind("C-a", "select_all")
  bind("C-S-a", "select_all")
  bind("C-g", "keyboard_quit")
  bind("C-S-g", "keyboard_quit")
  bind("escape", "keyboard_quit")
  bind("C-z", "undo")
  bind("C-S-z", "redo")
  bind("C-y", "redo")
  bind("C-S-y", "redo")
end

return M
