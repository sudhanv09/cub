-- cmd.basic: 0.1 editing, motion, selection and undo commands.
--
-- Commands (name -> default keys). Motion commands extend the selection when the
-- triggering key had Shift (keymap.shift_held()), so each is bound with and without S-.
--   self_insert(text)  TEXT events       replaces an active selection; C-u N types it N times.
--                                        cmd.pairs may pair it, cmd.indent reindents on a closer
--   newline            enter
--   insert_tab         tab
--   delete_backward    backspace         deletes the selection if active, else one character
--                                        (both of an empty pair, see cmd.pairs)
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
  v:deactivate_mark()
end
M.insert_text = insert_text

-- Deletes the selection; returns true when there was one.
local function delete_selection()
  local buf, v = buffer.current(), view.current()
  local s, e = v:selection()
  if not s then return false end
  edit.delete(buf, s, e)
  v:set_point(s)
  v:deactivate_mark()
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

define("self_insert", function(text)
  local n = commands.numeric_prefix()
  if n < 1 then return end
  -- A prefixed insert is an undo step of its own, not part of the run of typed text.
  if commands.prefix_arg ~= nil then undo.boundary(buffer.current()) end
  -- Required here: both modules load after this one.
  if not require("cmd.pairs").insert(text, n) then
    insert_text(n == 1 and text or text:rep(n))
  end
  require("cmd.indent").electric_close(text)
end, "Insert the typed text")
define("newline", function() insert_text("\n") end, "Insert a newline")
define("insert_tab", function() insert_text("\t") end, "Insert a tab")

local function step_chars(delta)
  local buf, v = buffer.current(), view.current()
  local pos = v:point()
  if delta > 0 then
    local len = buf:len()
    for _ = 1, delta do
      if pos >= len then break end
      pos = buf:next_char(pos)
    end
  elseif delta < 0 then
    for _ = 1, -delta do
      if pos <= 0 then break end
      pos = buf:prev_char(pos)
    end
  end
  return pos
end

define("delete_backward", function()
  if delete_selection() then return end
  local n = commands.numeric_prefix()
  if n == 0 or (n == 1 and require("cmd.pairs").delete_pair()) then return end
  local buf, v = buffer.current(), view.current()
  local pos = v:point()
  if n > 0 then
    local prev = step_chars(-n)
    edit.delete(buf, prev, pos)
    v:set_point(prev)
  else
    local nxt = step_chars(-n)
    edit.delete(buf, pos, nxt)
    v:set_point(pos)
  end
end, "Delete the selection or the previous character")

define("delete_forward", function()
  if delete_selection() then return end
  local n = commands.numeric_prefix()
  if n == 0 then return end
  local buf, v = buffer.current(), view.current()
  local pos = v:point()
  if n > 0 then
    local nxt = step_chars(n)
    edit.delete(buf, pos, nxt)
    v:set_point(pos)
  else
    local prev = step_chars(n)
    edit.delete(buf, prev, pos)
    v:set_point(prev)
  end
end, "Delete the selection or the next character")

define("forward_char", function()
  move(step_chars(commands.numeric_prefix()))
end, "Move one character right")
define("backward_char", function()
  move(step_chars(-commands.numeric_prefix()))
end, "Move one character left")
define("next_line", function() vertical(commands.numeric_prefix()) end, "Move to the next line")
define("previous_line", function() vertical(-commands.numeric_prefix()) end, "Move to the previous line")
define("page_down", function()
  vertical(commands.numeric_prefix() * math.max(1, view.current():visible_lines()))
end, "Move one page down")
define("page_up", function()
  vertical(-commands.numeric_prefix() * math.max(1, view.current():visible_lines()))
end, "Move one page up")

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

local MARK_RING_MAX = 16

define("set_mark", function()
  local buf, v = buffer.current(), view.current()
  local pt = v:point()
  if type(commands.prefix_arg) == "table" then
    if not buf._mark_ever_set then
      echo.show("No mark set in this buffer")
      return
    end
    local cur_mark = v:raw_mark()
    v:set_point(cur_mark)
    local ring = buf.mark_ring
    if ring and #ring > 0 then
      local m = table.remove(ring)
      local popped = m.pos
      edit.release(m)
      v:set_mark(popped)
      v:deactivate_mark()
      table.insert(ring, 1, edit.marker(buf, pt))
    else
      v:deactivate_mark()
    end
    echo.show("Mark popped")
    return
  end
  local old_mark = v:raw_mark()
  if commands.last == "set_mark" and v.mark_active == true and pt == old_mark then
    v:deactivate_mark()
    echo.show("Mark deactivated")
    return
  end
  if (buf._mark_ever_set or v.mark_active) and old_mark ~= pt then
    buf.mark_ring = buf.mark_ring or {}
    local ring = buf.mark_ring
    ring[#ring + 1] = edit.marker(buf, old_mark)
    if #ring > MARK_RING_MAX then
      edit.release(table.remove(ring, 1))
    end
  end
  buf._mark_ever_set = true
  v:set_mark(pt, true)
  echo.show("Mark set")
end, "Set the mark at point, or pop the mark ring with C-u")

define("exchange_point_and_mark", function()
  local v = view.current()
  local old_point = v:point()
  local old_mark = v:raw_mark()
  v:set_mark(old_point, true)
  v:set_point(old_mark, { extend = true })
end, "Exchange point and mark")

define("select_all", function()
  local v = view.current()
  v:set_point(buffer.current():len())
  v:set_mark(0)
end, "Select the whole buffer")

define("keyboard_quit", function()
  keymap.clear_prefix()
  commands.clear_prefix_arg()
  local mb = package.loaded.minibuffer
  if mb and mb.active and mb.active() then
    mb.abort()
    echo.show("Quit")
    return
  end
  view.current():deactivate_mark()
  echo.show("Quit")
end, "Cancel the current prefix, selection, minibuffer, or command")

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

return M
