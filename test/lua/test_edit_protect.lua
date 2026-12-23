-- edit.protect: marker-backed read-only ranges and their enforcement.
local H = dofile("test/lua/helpers.lua")
local buffer = require "buffer"
local edit = require "edit"
local hooks = require "hooks"
local undo = require "undo"
local echo = require "echo"

local function fresh(text)
  local b = buffer.new("t")
  if text and text ~= "" then edit.insert(b, 0, text) end
  return b
end

local function refused(fn, msg)
  local ok, err = pcall(fn)
  H.ok(not ok, msg .. ": expected error")
  H.ok(tostring(err):find("Text is read%-only"), msg .. ": message: " .. tostring(err))
end

-- Insert inside refused; boundaries allowed and the inserted text is not protected.
do
  local b = fresh("abcdef")
  edit.protect(b, 2, 4) -- "cd"
  refused(function() edit.insert(b, 3, "X") end, "insert strictly inside")
  H.eq(b:text(), "abcdef", "refused insert leaves text")

  -- Start boundary: inserted text stays before the range; range shifts right.
  H.eq(edit.insert(b, 2, "X"), 3, "insert at start boundary")
  H.eq(b:text(), "abXcdef", "text after start insert")
  edit.delete(b, 2, 3) -- "X" is not protected
  H.eq(b:text(), "abcdef", "inserted at start is not protected")
  refused(function() edit.delete(b, 2, 3) end, "range still starts at 2")

  -- Finish boundary: inserted text stays after the range.
  H.eq(edit.insert(b, 4, "Y"), 5, "insert at finish boundary")
  H.eq(b:text(), "abcdYef", "text after finish insert")
  edit.delete(b, 4, 5) -- "Y" is not protected
  H.eq(b:text(), "abcdef", "inserted at finish is not protected")
  refused(function() edit.delete(b, 2, 3) end, "range still ends at 4")
end

-- Delete overlap refused (partial both sides, containment); adjacent allowed.
do
  local b = fresh("abcdef")
  edit.protect(b, 2, 4)
  refused(function() edit.delete(b, 1, 3) end, "delete partial left")
  refused(function() edit.delete(b, 3, 5) end, "delete partial right")
  refused(function() edit.delete(b, 0, 6) end, "delete containing")
  refused(function() edit.delete(b, 2, 4) end, "delete exact")
  H.eq(b:text(), "abcdef", "refused deletes leave text")

  H.eq(edit.delete(b, 1, 2), "b", "delete adjacent before")
  H.eq(b:text(), "acdef", "after adjacent delete before")
  -- The range moved with the deletion: [1, 3) is "cd".
  refused(function() edit.insert(b, 2, "X") end, "insert inside shifted range")
  H.eq(edit.delete(b, 3, 4), "e", "delete adjacent after")
  H.eq(b:text(), "acdf", "after adjacent delete after")
  refused(function() edit.delete(b, 1, 3) end, "range still protected")
end

-- Replace overlapping refused; empty-range replace inside refused.
do
  local b = fresh("abcdef")
  edit.protect(b, 2, 4)
  refused(function() edit.replace(b, 1, 3, "Z") end, "replace partial left")
  refused(function() edit.replace(b, 3, 5, "Z") end, "replace partial right")
  refused(function() edit.replace(b, 2, 4, "Z") end, "replace exact")
  refused(function() edit.replace(b, 3, 3, "Z") end, "replace-insert inside")
  H.eq(edit.replace(b, 2, 2, "Z"), 3, "replace-insert at start boundary")
  H.eq(b:text(), "abZcdef", "boundary insert text")
  edit.delete(b, 2, 3)
  H.eq(b:text(), "abcdef", "boundary insert not protected")
  edit.replace(b, 4, 6, "ZZ")
  H.eq(b:text(), "abcdZZ", "replace adjacent allowed")
end

-- Refused edits leave buffer, undo history, hooks and markers untouched.
do
  local b = fresh()
  edit.insert(b, 0, "abcdef")
  local h = edit.protect(b, 2, 4)
  local start_pos, finish_pos = h.start.pos, h.finish.pos
  local calls = 0
  local f1 = hooks.add("before_change", function() calls = calls + 1 end)
  local f2 = hooks.add("after_change", function() calls = calls + 1 end)
  refused(function() edit.insert(b, 3, "Q") end, "hook insert")
  refused(function() edit.delete(b, 1, 5) end, "hook delete")
  refused(function() edit.replace(b, 1, 5, "Q") end, "hook replace")
  H.eq(calls, 0, "refused edits run no hooks")
  H.eq(b:text(), "abcdef", "text untouched")
  H.eq(h.start.pos, start_pos, "start marker untouched")
  H.eq(h.finish.pos, finish_pos, "finish marker untouched")
  hooks.remove("before_change", f1)
  hooks.remove("after_change", f2)
  -- Undo still reverts the edit made before the range was protected.
  H.eq(undo.undo(b), 0, "undo returns insert position")
  H.eq(b:text(), "", "undo not blocked by protection")
end

-- opts.force bypasses protection; range keeps tracking the remaining text.
do
  local b = fresh("abcdef")
  edit.protect(b, 2, 4)
  edit.insert(b, 3, "X", { force = true })
  H.eq(b:text(), "abcXdef", "forced insert inside")
  refused(function() edit.delete(b, 2, 5) end, "expanded range protected")
  edit.delete(b, 1, 3, { force = true })
  H.eq(b:text(), "aXdef", "forced delete overlapping")
  -- Range was [2, 5) over "cXd"; deleting [1, 3) collapses start to 1 and moves
  -- finish to 3, so [1, 3) is "Xd" and safe.
  refused(function() edit.delete(b, 1, 3) end, "remaining range still protected")
  H.eq(edit.delete(b, 3, 5), "ef", "adjacent after forced delete")
end

-- Ranges move with edits before them.
do
  local b = fresh("0123456789")
  edit.protect(b, 3, 7) -- "3456"
  edit.insert(b, 0, "ab")
  H.eq(b:text(), "ab0123456789", "inserted before")
  refused(function() edit.insert(b, 6, "X") end, "range shifted by insert")
  H.eq(edit.delete(b, 0, 5), "ab012", "delete before range")
  H.eq(b:text(), "3456789", "range now at start")
  refused(function() edit.insert(b, 1, "X") end, "range shifted by delete")
  refused(function() edit.delete(b, 0, 1) end, "range start is not a delete boundary")
  H.eq(edit.delete(b, 4, 5), "7", "delete adjacent after shifted range")
  H.eq(b:text(), "345689", "text after adjacent delete")
end

-- unprotect and unprotect_all.
do
  local b = fresh("abcdef")
  local h1 = edit.protect(b, 1, 3)
  local h2 = edit.protect(b, 4, 6)
  edit.unprotect(h1)
  edit.unprotect(h1) -- harmless twice
  H.eq(edit.insert(b, 2, "X"), 3, "unprotected range editable")
  H.eq(b:text(), "abXcdef", "text after unprotect")
  refused(function() edit.insert(b, 6, "Y") end, "other range still protected")
  edit.unprotect_all(b)
  edit.unprotect_all(b) -- harmless when none
  H.eq(edit.insert(b, 5, "Y"), 6, "unprotect_all editable")
  H.eq(b:text(), "abXcdYef", "text after unprotect_all")
end

-- Typing through real key events into a protected range echoes the error and changes nothing.
do
  require("bindings").apply("cua")
  jit.off()
  local b = H.buf()
  H.set_text("abcdef", 3)
  local h = edit.protect(b, 2, 4)
  local start_pos, finish_pos = h.start.pos, h.finish.pos
  echo.clear()
  H.type("X")
  H.eq(H.echo(), "Text is read-only", "echo shows plain read-only error without file path")
  H.eq(H.text(), "abcdef", "typing did not change text")
  H.eq(H.point(), 3, "point unchanged")
  H.eq(h.start.pos, start_pos, "start marker unchanged")
  H.eq(h.finish.pos, finish_pos, "finish marker unchanged")

  -- Whole-buffer read-only also echoes without a Lua file path prefix.
  b.read_only = true
  echo.clear()
  H.type("Y")
  H.eq(H.echo(), "Buffer is read-only", "echo shows plain buffer read-only error")
  b.read_only = false
end

-- Killing a buffer drops its protected range list.
do
  local b = fresh("abcdef")
  local h = edit.protect(b, 2, 4)
  hooks.run("buffer_killed", b)
  edit.unprotect(h) -- stale handle is a no-op
  edit.unprotect_all(b)
  H.eq(edit.insert(b, 3, "X"), 4, "killed buffer range gone")
  H.eq(b:text(), "abcXdef", "edit on killed buffer allowed")
  local c = fresh("abcdef")
  edit.protect(c, 2, 4)
  refused(function() edit.insert(c, 3, "Y") end, "new buffer still protected")
end

-- A range collapsed by a forced delete is dropped, so later inserts cannot invert it.
do
  local b = fresh("abcdef")
  local h = edit.protect(b, 2, 4)
  edit.delete(b, 2, 4, { force = true })
  H.eq(b:text(), "abef", "forced delete removed range text")
  H.eq(edit.insert(b, 2, "X"), 3, "insert at collapsed position allowed")
  H.eq(b:text(), "abXef", "insert after collapsed range")
  edit.unprotect(h) -- stale handle is a no-op
  H.eq(edit.insert(b, 3, "Y"), 4, "range stays gone")
  H.eq(b:text(), "abXYef", "continued editing")
end

-- A range collapsed by an undo inverse delete is dropped for redo as well.
do
  local b = fresh()
  edit.insert(b, 0, "abcdef")
  edit.protect(b, 2, 4)
  H.eq(undo.undo(b), 0, "undo whole insert")
  H.eq(b:text(), "", "undo emptied text")
  H.ok(undo.redo(b) ~= nil, "redo whole insert")
  H.eq(b:text(), "abcdef", "redo restored text")
  H.eq(edit.insert(b, 2, "X"), 3, "redone text is not protected")
  H.eq(b:text(), "abXcdef", "edit after redo")
end

-- reset_markers (buffer:load) drops all protected ranges.
do
  local b = fresh("abcdef")
  local h = edit.protect(b, 2, 4)
  edit.reset_markers(b)
  H.eq(edit.insert(b, 3, "X"), 4, "edit after reset_markers")
  H.eq(b:text(), "abcXdef", "range gone after reset_markers")
  edit.unprotect(h) -- stale handle is a no-op
  edit.unprotect_all(b)
  H.eq(edit.insert(b, 4, "Y"), 5, "still editable after stale unprotect")
  local c = fresh("abcdef")
  edit.protect(c, 2, 4)
  refused(function() edit.insert(c, 3, "Z") end, "new protect after reset works")
end
