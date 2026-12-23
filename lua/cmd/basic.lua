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
--   undo / redo        with a selection, undo stays inside it (undo.undo_in_region), unless the
--                      selection is what the last editing command left standing
--   keyboard_quit      C-g / escape      clears the selection and the echo line
--   set_mark                             sets the mark; with C-u jumps to it and cycles the
--                                        buffer's mark ring
--   pop_global_mark                      jumps to the newest global mark and rotates that ring
--   undo               C-z               redo  C-S-z / C-y
-- Mark ring: every buffer keeps the 16 marks before its current one. The global ring holds
-- 16 marks across buffers; a mark is added to it when its newest entry is in another buffer.
-- Entries are edit markers, so they follow edits. A killed buffer leaves the global ring.
--   M.push_mark(pos, old?)             old (when given) goes to the buffer's ring and pos
--                                        becomes the mark, inactive
--   M.go_back() -> bool                moves point to the newest mark not at point, spending
--                                        it: the buffer's marks first, then the newest global
--                                        mark of another buffer
-- As in 0.1, Shift is ignored on enter, backspace, delete and on the Ctrl shortcuts a, g, y (and
-- C-S-c / C-S-x / C-S-v / C-S-f / C-S-q in their modules): each shifted key runs the command of
-- the unshifted one. C-S-z, C-S-s, C-S-k, C-S-d, C-S-r have their own meaning.
-- M.bind(map) binds the keys above.
local commands = require "commands"
local core = require "core"
local keymap = require "keymap"
local buffer = require "buffer"
local view = require "view"
local edit = require "edit"
local undo = require "undo"
local echo = require "echo"
local hooks = require "hooks"

local M = {}

-- A region in rectangle mark mode is deleted as a rectangle.
local function delete_rectangle()
  if not (buffer.current().rectangle_mark and view.current():selection()) then return false end
  require("cmd.rect").delete() -- loads after this module
  return true
end

-- Replaces the selection (if any) by text and puts point after it.
local function insert_text(text)
  delete_rectangle()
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
  if delete_rectangle() then return true end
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

-- Vertical motion by `delta` lines. A proportional view keeps the pixel
-- goal_x; a monospace view keeps the goal column.
local function vertical(delta)
  local buf, v = buffer.current(), view.current()
  local pos = v:point()
  local first_line, last_line = narrow_line_bounds(buf)
  local lo, hi = narrow_bounds(buf)
  if v.family and v.family ~= 0 then
    v:push()
    local goal = v.goal_x
    local dst, out_x = core.ui.visual_move(v.id, pos, delta, goal or -1)
    move(math.max(lo, math.min(dst, hi)), { keep_goal = true })
    v.goal_x = goal or out_x
    return
  end
  local goal = v.goal_col or v:column(pos)
  local line = buf:byte_to_line(pos)
  local fold = package.loaded.fold
  if fold and fold.next_visible_line and delta ~= 0 then
    local steps = math.abs(delta)
    if delta > 0 then
      for _ = 1, steps do
        local nxt = fold.next_visible_line(v, line)
        if nxt > last_line then break end
        line = nxt
      end
    else
      for _ = 1, steps do
        local prev = fold.prev_visible_line(v, line)
        if prev < first_line then break end
        line = prev
      end
    end
  else
    line = math.max(first_line, math.min(line + delta, last_line))
  end
  move(math.max(lo, math.min(v:pos_at_column(line, goal), hi)), { keep_goal = true })
  v.goal_col = goal
end

local function define(name, fn, doc) commands.define(name, fn, doc) end

define("self_insert", function(text)
  local n = commands.numeric_prefix()
  if n < 1 then return end
  -- A prefixed insert is an undo step of its own, not part of the run of typed text.
  if commands.prefix_arg ~= nil then undo.boundary(buffer.current()) end
  delete_rectangle() -- before pairs, which would wrap the linear region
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
  local lo, hi = narrow_bounds(buf)
  local pos = v:point()
  if delta > 0 then
    for _ = 1, delta do
      if pos >= hi then break end
      pos = buf:next_char(pos)
      if pos > hi then pos = hi; break end
    end
  elseif delta < 0 then
    for _ = 1, -delta do
      if pos <= lo then break end
      pos = buf:prev_char(pos)
      if pos < lo then pos = lo; break end
    end
  end
  return pos
end

define("delete_backward", function()
  if delete_selection() then return end
  local n = commands.numeric_prefix()
  if n == 0 then return end
  local buf, v = buffer.current(), view.current()
  local pos = v:point()
  local lo, hi = narrow_bounds(buf)
  if n > 0 then
    if pos <= lo then return end
    if n == 1 and pos < hi and require("cmd.pairs").delete_pair() then return end
    local prev = step_chars(-n)
    edit.delete(buf, prev, pos)
    v:set_point(prev)
  else
    if pos >= hi then return end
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
  local lo, hi = narrow_bounds(buf)
  if n > 0 then
    if pos >= hi then return end
    local nxt = step_chars(n)
    edit.delete(buf, pos, nxt)
    v:set_point(pos)
  else
    if pos <= lo then return end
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
-- The pixel x of display column `col`, for the mono visual_move goal
-- (which takes pixels, not columns). Unclamped: a goal column past the
-- current line's end still keeps its pixel goal for the next line.
local function goal_px(v, col)
  if col == nil then return nil end
  return col * core.ui.metrics().char_w
end

define("page_down", function()
  local v = view.current()
  local n = commands.numeric_prefix()
  if n < 0 then n = -n end
  v:push()
  local src_col = v.goal_col or v:column(v:point())
  local goal = (v.family and v.family ~= 0) and v.goal_x or goal_px(v, src_col)
  local dst, out_x = core.ui.visual_move(v.id, v:point(), n * v:page_rows(1), goal or -1)
  local lo, hi = narrow_bounds(v.buf)
  move(math.max(lo, math.min(dst, hi)), { keep_goal = true })
  if v.family and v.family ~= 0 then v.goal_x = goal or out_x
  elseif v.goal_col == nil then v.goal_col = src_col end
end, "Move one page down")
define("page_up", function()
  local v = view.current()
  local n = commands.numeric_prefix()
  if n < 0 then n = -n end
  v:push()
  local src_col = v.goal_col or v:column(v:point())
  local goal = (v.family and v.family ~= 0) and v.goal_x or goal_px(v, src_col)
  local dst, out_x = core.ui.visual_move(v.id, v:point(), -n * v:page_rows(-1), goal or -1)
  local lo, hi = narrow_bounds(v.buf)
  move(math.max(lo, math.min(dst, hi)), { keep_goal = true })
  if v.family and v.family ~= 0 then v.goal_x = goal or out_x
  elseif v.goal_col == nil then v.goal_col = src_col end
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
define("buffer_start", function() move((narrow_bounds(buffer.current()))) end, "Move to the start of the buffer")
define("buffer_end", function()
  local _, hi = narrow_bounds(buffer.current())
  move(hi)
end, "Move to the end of the buffer")

local MARK_RING_MAX = 16
local global_ring = {} -- markers, newest last

local function push_ring(ring, marker)
  ring[#ring + 1] = marker
  if #ring > MARK_RING_MAX then edit.release(table.remove(ring, 1)) end
end

function M.push_mark(pos, old)
  local buf, v = buffer.current(), view.current()
  if old and old ~= pos then push_ring(buf.mark_ring, edit.marker(buf, old)) end
  buf._mark_ever_set = true
  v:set_mark(pos)
  v:deactivate_mark()
  local newest = global_ring[#global_ring]
  -- Buffers named with a leading space (minibuffers) are not places to return to.
  if (not newest or newest.buf ~= buf) and buf.name:byte() ~= 32 then
    push_ring(global_ring, edit.marker(buf, pos))
  end
end

local function show_at(buf, pos)
  local v = view.current()
  if buf ~= v.buf then
    v:set_buffer(buf)
    buffer.set_current(buf)
  end
  v:set_point(pos)
  local n = package.loaded.narrow
  if n and n.active and n.active(buf) then
    local lo, hi = n.bounds(buf)
    if pos < lo or pos > hi then
      echo.show("Position is outside the narrowed part")
    end
  end
end

function M.go_back()
  local buf, v = buffer.current(), view.current()
  v:deactivate_mark()
  while buf._mark_ever_set do
    local pos = v:raw_mark()
    local older = table.remove(buf.mark_ring)
    if older then
      v:set_mark(older.pos)
      v:deactivate_mark()
      edit.release(older)
    else
      buf._mark_ever_set = nil
    end
    if pos ~= v:point() then
      v:set_point(pos)
      local n = package.loaded.narrow
      if n and n.active and n.active(buf) then
        local lo, hi = n.bounds(buf)
        if pos < lo or pos > hi then
          echo.show("Position is outside the narrowed part")
        end
      end
      return true
    end
  end
  for i = #global_ring, 1, -1 do
    local m = global_ring[i]
    if m.buf ~= buf then
      table.remove(global_ring, i)
      edit.release(m)
      show_at(m.buf, m.pos)
      return true
    end
  end
  return false
end

hooks.add("buffer_killed", function(buf)
  for i = #global_ring, 1, -1 do
    if global_ring[i].buf == buf then edit.release(table.remove(global_ring, i)) end
  end
end)

define("pop_global_mark", function()
  local m = table.remove(global_ring)
  if not m then
    echo.error("No global mark set")
    return
  end
  table.insert(global_ring, 1, m)
  show_at(m.buf, m.pos)
end, "Jump to the newest global mark, moving it to the end of the global ring")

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
    local n = package.loaded.narrow
    if n and n.active and n.active(buf) then
      local lo, hi = n.bounds(buf)
      if cur_mark < lo or cur_mark > hi then
        echo.show("Position is outside the narrowed part")
        return
      end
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
  M.push_mark(pt, (buf._mark_ever_set or v.mark_active) and old_mark or nil)
  v:set_mark(pt, true)
  echo.show("Mark set")
end, "Set the mark at point, or pop the mark ring with C-u")

define("exchange_point_and_mark", function()
  local v = view.current()
  local old_point = v:point()
  local old_mark = v:raw_mark()
  if commands.prefix_arg ~= nil then
    v:set_mark(old_mark, true)
    return
  end
  v:set_mark(old_point, true)
  v:set_point(old_mark, { extend = true })
end, "Exchange point and mark; with C-u, activate the mark without moving")

define("select_all", function()
  local v = view.current()
  local lo, hi = narrow_bounds(buffer.current())
  v:set_point(hi)
  v:set_mark(lo)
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

local function history(name, fn, done, empty, doc)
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
  end, doc)
end

-- The selection an editing command left standing (indent and duplicate keep theirs). Emacs
-- deactivates the mark on an edit, so undoing right then is not undo in region.
local leftover = {}
local gen_before

hooks.add("pre_command", function()
  local buf = buffer.current()
  gen_before = buf.gen
end)

hooks.add("post_command", function(name)
  local buf = buffer.current()
  if name ~= "undo" and name ~= "redo" and buf.gen ~= gen_before then
    leftover.buf, leftover.gen = buf, buf.gen
    leftover.s, leftover.e = view.current():selection()
  end
end)

-- Shows the region [s, e] again, point at the end it was on.
local function reselect(v, s, e, point_first)
  if point_first then s, e = e, s end
  v:set_mark(s, true)
  v:set_point(e, { extend = true })
end

-- Consecutive undos keep to the region the first one saw.
local function linear_or_region_undo(buf)
  local v = view.current()
  local s, e = v:selection()
  local chained = commands.last == "undo" and undo.region_chain(buf)
  if s and leftover.buf == buf and leftover.gen == buf.gen and leftover.s == s and leftover.e == e then
    s = nil
  end
  if not chained and not s then return undo.undo(buf) end
  local point_first = v:point() < v:raw_mark()
  if chained then s, e = undo.undo_in_region(buf) else s, e = undo.undo_in_region(buf, s, e) end
  if s then
    reselect(v, s, e, point_first)
    echo.show("Undo in region")
  else
    echo.show("No further undo information in region")
  end
  return false
end

define("undo", function()
  local buf, v = buffer.current(), view.current()
  local pos = linear_or_region_undo(buf)
  if pos == false then return end
  v:deactivate_mark()
  if pos then
    v:set_point(pos)
    echo.show("Undo")
  else
    echo.show("Nothing to undo")
  end
end, "Undo the last edit step; with an active region, the last one inside it")

define("redo", function()
  local buf, v = buffer.current(), view.current()
  local count = (commands.last == "undo" or commands.last == "redo") and undo.region_chain(buf)
  if count and count > 0 then
    local point_first = v:point() < v:raw_mark()
    local s, e = undo.redo_region(buf)
    reselect(v, s, e, point_first)
    echo.show("Redo")
    return
  end
  local pos = undo.redo(buf)
  v:deactivate_mark()
  if pos then
    v:set_point(pos)
    echo.show("Redo")
  else
    echo.show("Nothing to redo")
  end
end, "Redo the last undone step")

return M
