-- edit module: mutations, markers, hooks, undo recording switch.
local H = dofile("test/lua/helpers.lua")
local buffer = require "buffer"
local edit = require "edit"
local hooks = require "hooks"
local undo = require "undo"

local function fresh(text)
  local b = buffer.new("t")
  if text and text ~= "" then edit.insert(b, 0, text) end
  return b
end

-- Basic mutations and return values.
do
  local b = fresh()
  H.eq(edit.insert(b, 0, "héllo"), 6, "insert returns end")
  H.eq(b:text(), "héllo", "insert text")
  H.eq(edit.insert(b, 6, " world"), 12, "append")
  H.eq(edit.delete(b, 0, 1), "h", "delete returns removed text")
  H.eq(edit.delete(b, 0, 2), "é", "delete multibyte")
  H.eq(b:text(), "llo world", "after deletes")
  H.eq(edit.replace(b, 0, 3, "XY"), 2, "replace returns end")
  H.eq(b:text(), "XY world", "replace text")
  H.eq(edit.replace(b, 2, 8, ""), 2, "replace with empty = delete")
  H.eq(b:text(), "XY", "replace-as-delete")
  H.eq(edit.replace(b, 1, 1, "--"), 3, "replace empty range = insert")
  H.eq(b:text(), "X--Y", "replace-as-insert")
end

-- Empty edits are no-ops: no hooks, no undo entry, no dirtiness.
do
  local b = fresh("abc")
  undo.mark_saved(b)
  local calls = 0
  local f = hooks.add("before_change", function() calls = calls + 1 end)
  local g = hooks.add("after_change", function() calls = calls + 1 end)
  H.eq(edit.insert(b, 1, ""), 1, "empty insert returns pos")
  H.eq(edit.delete(b, 2, 2), "", "empty delete returns ''")
  H.eq(edit.replace(b, 1, 1, ""), 1, "empty replace returns pos")
  H.eq(calls, 0, "no hooks for empty edits")
  H.ok(not b:is_dirty(), "empty edits leave buffer clean")
  H.eq(b:text(), "abc", "text unchanged")
  hooks.remove("before_change", f)
  hooks.remove("after_change", g)
end

-- Marker rules for insert.
do
  local b = fresh("0123456789")
  local before = edit.marker(b, 2)
  local at = edit.marker(b, 5)
  local at_adv = edit.marker(b, 5, true)
  local after = edit.marker(b, 8)
  H.eq(at.advance, false, "default advance")
  H.eq(at_adv.advance, true, "advance flag")
  edit.insert(b, 5, "abc")
  H.eq(before.pos, 2, "before insert unchanged")
  H.eq(at.pos, 5, "marker at insert stays")
  H.eq(at_adv.pos, 8, "advancing marker at insert moves")
  H.eq(after.pos, 11, "marker after insert shifts")
  edit.insert(b, 0, "ZZ")
  H.eq(before.pos, 4, "insert at 0 shifts later markers")
  H.eq(at.pos, 7, "shifted")
  -- Insert at the very end with a marker at end.
  local last = edit.marker(b, b:len())
  local last_adv = edit.marker(b, b:len(), true)
  edit.insert(b, b:len(), "!")
  H.eq(last.pos, b:len() - 1, "end marker stays")
  H.eq(last_adv.pos, b:len(), "advancing end marker follows")
end

-- Marker rules for delete.
do
  local b = fresh("0123456789")
  local m_before = edit.marker(b, 1)
  local m_start = edit.marker(b, 3)
  local m_inside = edit.marker(b, 5)
  local m_inside_adv = edit.marker(b, 6, true)
  local m_end = edit.marker(b, 7)
  local m_after = edit.marker(b, 9)
  edit.delete(b, 3, 7)
  H.eq(b:text(), "012789", "deleted")
  H.eq(m_before.pos, 1, "before delete")
  H.eq(m_start.pos, 3, "at delete start")
  H.eq(m_inside.pos, 3, "inside collapses")
  H.eq(m_inside_adv.pos, 3, "inside collapses (advance)")
  H.eq(m_end.pos, 3, "at delete end moves back")
  H.eq(m_after.pos, 5, "after delete shifts")
end

-- Replace moves markers through both halves.
do
  local b = fresh("hello world")
  local in_old = edit.marker(b, 3)
  local after = edit.marker(b, 8)
  local at_start = edit.marker(b, 0, true)
  edit.replace(b, 0, 5, "goodbye")
  H.eq(b:text(), "goodbye world", "replace result")
  H.eq(in_old.pos, 0, "marker inside replaced range collapses to start")
  H.eq(after.pos, 10, "marker after shifts by the difference")
  H.eq(at_start.pos, 7, "advancing marker at start follows the inserted text")
end

-- Multiple markers in several buffers are independent; release stops tracking.
do
  local a, c = fresh("aaaa"), fresh("cccc")
  local ma, mc = edit.marker(a, 2), edit.marker(c, 2)
  edit.insert(a, 0, "xx")
  H.eq(ma.pos, 4, "marker in edited buffer moves")
  H.eq(mc.pos, 2, "marker in other buffer untouched")
  edit.release(ma)
  edit.insert(a, 0, "yy")
  H.eq(ma.pos, 4, "released marker stops following")
  edit.release(ma) -- releasing twice is harmless
  local list = {}
  for i = 1, 50 do list[i] = edit.marker(c, i % 5 + 1) end
  edit.insert(c, 0, "12")
  for i = 1, 50 do H.eq(list[i].pos, i % 5 + 3, "many markers shift") end
end

-- Weak marker set: dropped markers do not keep following (and collecting is safe).
do
  local b = fresh("abc")
  edit.marker(b, 1)
  collectgarbage()
  collectgarbage()
  edit.insert(b, 0, "x")
  H.eq(b:text(), "xabc", "edit after marker was collected")
end

-- Hooks: exact arguments and order.
do
  local b = fresh("hello world")
  local log = {}
  local function rec(name)
    return hooks.add(name, function(buf, ...)
      H.ok(buf == b, "hook receives the buffer")
      log[#log + 1] = name .. ":" .. table.concat({ ... }, ",")
    end)
  end
  local f1, f2 = rec("before_change"), rec("after_change")
  -- after_change must see the new text, before_change the old one.
  local seen
  local f3 = hooks.add("before_change", function() seen = b:text() end)
  local f4 = hooks.add("after_change", function() log[#log + 1] = "text:" .. b:text() end)

  edit.insert(b, 5, ",")
  H.eq(seen, "hello world", "before_change sees old text")
  H.eq(table.concat(log, " "), "before_change:5,5 after_change:5,6,0 text:hello, world", "insert hooks")

  log = {}
  edit.delete(b, 0, 6)
  H.eq(table.concat(log, " "), "before_change:0,6 after_change:0,0,6 text: world", "delete hooks")

  log = {}
  edit.replace(b, 1, 6, "WORLD!")
  H.eq(table.concat(log, " "),
    "before_change:1,6 after_change:1,1,5 text:  before_change:1,1 after_change:1,7,0 text: WORLD!",
    "replace hooks (delete then insert)")

  hooks.remove("before_change", f1) hooks.remove("after_change", f2)
  hooks.remove("before_change", f3) hooks.remove("after_change", f4)
end

-- A failing hook does not break the edit.
do
  local b = fresh("ab")
  local f = hooks.add("after_change", function() error("boom") end)
  edit.insert(b, 1, "X")
  H.eq(b:text(), "aXb", "edit survives failing hook")
  hooks.remove("after_change", f)
end

-- Markers are already updated when after_change runs.
do
  local b = fresh("abcdef")
  local m = edit.marker(b, 4)
  local at
  local f = hooks.add("after_change", function() at = m.pos end)
  edit.delete(b, 0, 2)
  H.eq(at, 2, "marker updated before after_change")
  hooks.remove("after_change", f)
end

-- opts.undo == false is not recorded; recorded edits are.
do
  local b = fresh()
  undo.mark_saved(b)
  edit.insert(b, 0, "abc", { undo = false })
  H.ok(not b:is_dirty(), "unrecorded insert leaves history clean")
  H.eq(undo.undo(b), nil, "nothing to undo")
  edit.insert(b, 3, "def")
  edit.replace(b, 0, 1, "Q", { undo = false })
  H.eq(b:text(), "Qbcdef", "text after unrecorded edits")
  H.eq(undo.undo(b), 3, "only the recorded insert is undone (pos of the insert)")
  H.eq(b:text(), "Qbc", "undo removes just the recorded text")
end
