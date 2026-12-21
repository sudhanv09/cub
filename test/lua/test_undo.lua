-- undo module: steps, merging of typed text, positions, dirty tracking, fuzz.
local H = dofile("test/lua/helpers.lua")
-- `c3c test` runs with a tracking allocator that unwinds the stack on every
-- allocation; it aborts when the stack holds JIT-compiled code (hot fuzz loops).
jit.off()
local buffer = require "buffer"
local edit = require "edit"
local undo = require "undo"

local function fresh(text)
  local b = buffer.new("t")
  if text and text ~= "" then
    edit.insert(b, 0, text)
    undo.reset(b)
  end
  return b
end

-- Simulates typing one character as a self_insert command.
local function typed(b, ch)
  edit.insert(b, b:len(), ch)
  undo.command_done(b, "self_insert")
end

-- Basic undo/redo and returned positions.
do
  local b = fresh("hello")
  H.eq(undo.undo(b), nil, "undo on empty history")
  H.eq(undo.redo(b), nil, "redo on empty history")
  edit.insert(b, 5, " world")
  undo.command_done(b, "yank")
  H.eq(undo.undo(b), 5, "undoing an insert returns the insert position")
  H.eq(b:text(), "hello", "insert undone")
  H.eq(undo.redo(b), 11, "redo of an insert returns its end")
  H.eq(b:text(), "hello world", "insert redone")

  edit.delete(b, 0, 6)
  undo.command_done(b, "kill")
  H.eq(b:text(), "world", "deleted")
  H.eq(undo.undo(b), 6, "undoing a delete returns the position after the re-inserted text")
  H.eq(b:text(), "hello world", "delete undone")
  H.eq(undo.redo(b), 0, "redo of a delete returns its position")
  H.eq(b:text(), "world", "delete redone")
  H.eq(undo.redo(b), nil, "nothing more to redo")
end

-- Multi-entry steps: position from the earliest entry; entries applied in order.
do
  local b = fresh("abcdef")
  edit.insert(b, 0, ">>")
  edit.replace(b, 3, 5, "XYZ") -- delete [3,5) then insert at 3
  undo.boundary(b)
  H.eq(b:text(), ">>aXYZdef", "multi-entry step text")
  H.eq(undo.undo(b), 0, "position from the earliest entry (insert at 0)")
  H.eq(b:text(), "abcdef", "whole step reverted")
  H.eq(undo.redo(b), 6, "redo returns end of the last entry")
  H.eq(b:text(), ">>aXYZdef", "whole step reapplied")
  undo.undo(b)
  -- earliest entry is a delete: position after the re-inserted text
  local c = fresh("abcdef")
  edit.replace(c, 1, 3, "XYZ")
  undo.boundary(c)
  H.eq(undo.undo(c), 3, "earliest entry a delete -> after re-inserted text")
  H.eq(c:text(), "abcdef", "replace undone")
end

-- Steps are separated by boundaries; an empty boundary is a no-op.
do
  local b = fresh()
  undo.boundary(b)
  undo.boundary(b)
  edit.insert(b, 0, "a")
  undo.boundary(b)
  undo.boundary(b)
  edit.insert(b, 1, "b")
  undo.boundary(b)
  H.eq(undo.undo(b), 1, "second step")
  H.eq(b:text(), "a", "only second step undone")
  H.eq(undo.undo(b), 0, "first step")
  H.eq(b:text(), "", "all undone")
  H.eq(undo.undo(b), nil, "history exhausted")
end

-- Without boundaries all edits fall into one step.
do
  local b = fresh()
  edit.insert(b, 0, "a")
  edit.insert(b, 1, "b")
  edit.insert(b, 2, "c")
  H.eq(undo.undo(b), 0, "one step")
  H.eq(b:text(), "", "all in one step")
end

-- A typed run of 25 characters splits at 20.
do
  local b = fresh()
  for i = 1, 25 do typed(b, "a") end
  H.eq(b:len(), 25, "typed")
  undo.undo(b)
  H.eq(b:len(), 20, "last step holds the 5 characters over 20")
  undo.undo(b)
  H.eq(b:len(), 0, "first step holds 20")
  H.eq(undo.undo(b), nil, "only two steps")
  undo.redo(b)
  H.eq(b:len(), 20, "redo first")
  undo.redo(b)
  H.eq(b:len(), 25, "redo second")
end

-- Multi-byte characters count as characters, not bytes.
do
  local b = fresh()
  for i = 1, 20 do typed(b, "é") end
  typed(b, "é")
  undo.undo(b)
  H.eq(b:len(), 40, "21st character starts a new step")
  undo.undo(b)
  H.eq(b:len(), 0, "20 two-byte characters were one step")
end

-- Switching between whitespace and non-whitespace splits.
do
  local b = fresh()
  for _, ch in ipairs { "a", "b", " ", " ", "c", "\n", "d" } do typed(b, ch) end
  H.eq(b:text(), "ab  c\nd", "typed text")
  undo.undo(b)
  H.eq(b:text(), "ab  c\n", "d separate from newline")
  undo.undo(b)
  H.eq(b:text(), "ab  c", "newline separate from c")
  undo.undo(b)
  H.eq(b:text(), "ab  ", "c separate from spaces")
  undo.undo(b)
  H.eq(b:text(), "ab", "spaces separate from ab")
  undo.undo(b)
  H.eq(b:text(), "", "ab is one step")
end

-- Other commands end steps (even without edits); self_insert after them starts a new step.
do
  local b = fresh()
  typed(b, "a"); typed(b, "b")
  undo.command_done(b, "forward_char")
  typed(b, "c"); typed(b, "d")
  edit.delete(b, 3, 4)
  undo.command_done(b, "delete_backward")
  edit.delete(b, 2, 3)
  undo.command_done(b, "delete_backward")
  typed(b, "e")
  H.eq(b:text(), "abe", "text")
  undo.undo(b); H.eq(b:text(), "ab", "typing after deletes")
  undo.undo(b); H.eq(b:text(), "abc", "second delete")
  undo.undo(b); H.eq(b:text(), "abcd", "first delete")
  undo.undo(b); H.eq(b:text(), "ab", "cd run")
  undo.undo(b); H.eq(b:text(), "", "ab run")
end

-- A self_insert command that changes nothing does not end the run.
do
  local b = fresh()
  typed(b, "a")
  undo.command_done(b, "self_insert")
  typed(b, "b")
  H.eq(b:text(), "ab", "text")
  undo.undo(b)
  H.eq(b:text(), "", "a and b in one step")
end

-- Multi-character self_insert (paste via TEXT) counts all its characters.
do
  local b = fresh()
  edit.insert(b, 0, "abcdefghijklmnopqrs") -- 19 chars in one command
  undo.command_done(b, "self_insert")
  typed(b, "t") -- 20th
  typed(b, "u") -- 21st: new step
  undo.undo(b)
  H.eq(b:len(), 20, "20 characters in the first step")
  undo.undo(b)
  H.eq(b:len(), 0, "first step")
end

-- Redo is cleared by any new recorded edit (but not by unrecorded ones).
do
  local b = fresh()
  edit.insert(b, 0, "a"); undo.boundary(b)
  edit.insert(b, 1, "b"); undo.boundary(b)
  undo.undo(b)
  edit.insert(b, 1, "z", { undo = false })
  edit.delete(b, 1, 2, { undo = false })
  H.eq(undo.redo(b), 2, "redo survives unrecorded edits")
  undo.undo(b)
  edit.insert(b, 1, "c"); undo.boundary(b)
  H.eq(undo.redo(b), nil, "new edit clears redo")
  H.eq(b:text(), "ac", "text")
  undo.undo(b); undo.undo(b)
  H.eq(b:text(), "", "history continues from the new branch")
end

-- Undo/redo run hooks and update markers.
do
  local b = fresh("abcdef")
  local m = edit.marker(b, 4)
  local n = 0
  local f = require("hooks").add("after_change", function() n = n + 1 end)
  edit.delete(b, 0, 2); undo.boundary(b)
  H.eq(m.pos, 2, "marker after delete")
  undo.undo(b)
  H.eq(m.pos, 4, "marker restored by undo")
  undo.redo(b)
  H.eq(m.pos, 2, "marker moved by redo")
  H.eq(n, 3, "after_change fired for edit, undo and redo")
  require("hooks").remove("after_change", f)
end

-- Dirty tracking.
do
  local b = fresh()
  H.ok(not b:is_dirty(), "new buffer clean")
  edit.insert(b, 0, "a"); undo.boundary(b)
  H.ok(b:is_dirty(), "dirty after edit")
  undo.mark_saved(b)
  H.ok(not b:is_dirty(), "clean after save")
  edit.insert(b, 1, "b"); undo.boundary(b)
  H.ok(b:is_dirty(), "dirty after edit past save")
  undo.undo(b)
  H.ok(not b:is_dirty(), "undo back to saved state is clean")
  undo.undo(b)
  H.ok(b:is_dirty(), "undo below saved state is dirty")
  undo.redo(b)
  H.ok(not b:is_dirty(), "redo to saved state is clean")
  undo.redo(b)
  H.ok(b:is_dirty(), "redo past saved state is dirty")
  undo.undo(b)
  H.ok(not b:is_dirty(), "clean again")

  -- Diverging below the saved point makes it unreachable.
  undo.undo(b)
  edit.insert(b, 0, "Q"); undo.boundary(b)
  H.ok(b:is_dirty(), "diverged history is dirty")
  edit.delete(b, 0, 1); undo.boundary(b)
  H.ok(b:is_dirty(), "stays dirty (same step count as saved state, different history)")
  undo.undo(b); undo.undo(b)
  H.ok(b:is_dirty(), "undoing to the empty text is not the saved state")
  undo.mark_saved(b)
  H.ok(not b:is_dirty(), "save again")
  undo.reset(b)
  H.ok(not b:is_dirty(), "reset is clean")
  H.eq(undo.undo(b), nil, "reset clears history")
end

-- mark_saved ends the step: typing after a save never merges into the saved step.
do
  local b = fresh()
  typed(b, "a"); typed(b, "b")
  undo.mark_saved(b)
  H.ok(not b:is_dirty(), "clean")
  typed(b, "c")
  H.ok(b:is_dirty(), "dirty after typing post-save")
  undo.undo(b)
  H.eq(b:text(), "ab", "only post-save typing undone")
  H.ok(not b:is_dirty(), "clean again")
end

-- Saved state of an empty history: undo everything returns to it.
do
  local b = fresh("base")
  undo.mark_saved(b)
  edit.insert(b, 4, "x"); undo.boundary(b)
  H.ok(b:is_dirty(), "dirty")
  undo.undo(b)
  H.ok(not b:is_dirty(), "back at the empty-history saved state")
end

-- Amalgamated inserts cap records at 256 bytes; non-adjacent inserts stay separate.
do
  local b = fresh()
  for i = 1, 10 do edit.insert(b, i - 1, "a") end
  for i = 1, 300 do edit.insert(b, 9 + i, "b") end
  undo.boundary(b)
  local want = string.rep("a", 10) .. string.rep("b", 300)
  H.eq(b:text(), want, "typed 310 characters")
  H.eq(undo.undo(b), 0, "undo restores the insert position")
  H.eq(b:text(), "", "undo restores exactly after amalgamation and cap")
  H.eq(undo.redo(b), 310, "redo restores the end")
  H.eq(b:text(), want, "redo restores exactly")
end

do
  local b = fresh("012345")
  edit.insert(b, 0, "ab")
  edit.insert(b, 4, "cd")
  undo.boundary(b)
  H.eq(b:text(), "ab01cd2345", "non-adjacent inserts")
  H.eq(undo.undo(b), 0, "undo both inserts")
  H.eq(b:text(), "012345", "non-adjacent inserts undone")
  H.eq(undo.redo(b), 6, "redo returns the last entry's end")
  H.eq(b:text(), "ab01cd2345", "non-adjacent inserts redone")
end

-- Histories are per buffer.
do
  local a, b = fresh(), fresh()
  edit.insert(a, 0, "a"); undo.boundary(a)
  H.eq(undo.undo(b), nil, "other buffer has no history")
  H.ok(a:is_dirty() and not b:is_dirty(), "dirtiness per buffer")
  undo.undo(a)
  H.eq(a:text(), "", "own history works")
end

-- Fuzz: undo-all restores the initial text, redo-all the final text.
do
  math.randomseed(20240607)
  local alphabet = { "a", "b", " ", "\n", "é", "日", "😀", "xyz", "q w" }
  local function rtext()
    local t = {}
    for i = 1, math.random(1, 4) do t[i] = alphabet[math.random(#alphabet)] end
    return table.concat(t)
  end
  local function char_boundary(b, pos) -- snap a byte position to a character start
    local p = math.min(pos, b:len())
    return b:char_to_byte(b:char_index(p))
  end

  for round = 1, 5 do
    local b = fresh("start é日 text\nline")
    local initial = b:text()
    local steps = 0
    for i = 1, 200 do
      local op = math.random(3)
      local s = char_boundary(b, math.random(0, b:len()))
      local e = char_boundary(b, math.min(b:len(), s + math.random(0, 12)))
      if op == 1 then
        edit.insert(b, s, rtext())
      elseif op == 2 then
        edit.delete(b, s, e)
      else
        edit.replace(b, s, e, rtext())
      end
      if math.random() < 0.4 then undo.boundary(b) end
      if math.random() < 0.1 then undo.command_done(b, "self_insert") end
    end
    undo.boundary(b)
    local final = b:text()
    local n = 0
    while undo.undo(b) do n = n + 1 end
    H.ok(n > 1, "fuzz produced several steps")
    H.eq(b:text(), initial, "undo-all restores initial text (round " .. round .. ")")
    local m = 0
    while undo.redo(b) do m = m + 1 end
    H.eq(m, n, "redo-all replays every step")
    H.eq(b:text(), final, "redo-all restores final text (round " .. round .. ")")
  end
end
