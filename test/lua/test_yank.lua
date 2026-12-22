-- C-u C-y, the mark of a yank, and append_next_kill (C-M-w).
local H = dofile("test/lua/helpers.lua")
local core = require "core"

-- C-y leaves point after the text and the mark before it; C-u C-y the other way round.
H.set_text("first\n", 0)
H.keys("C-space C-e M-w")
H.set_text("[]", 1)
H.keys("C-y")
H.eq(H.text(), "[first]")
H.eq(H.point(), 6)
H.eq(H.view():raw_mark(), 1)
H.ok(not H.view().mark_active)
H.set_text("[]", 1)
H.keys("C-u C-y")
H.eq(H.text(), "[first]")
H.eq(H.point(), 1)
H.eq(H.view():raw_mark(), 6)
H.keys("C-x C-x")
H.eq(H.point(), 6)

-- yank_pop keeps the arrangement of the yank it replaces.
H.set_text("second", 0)
H.keys("C-space C-e M-w")
H.set_text("[]", 1)
H.keys("C-u C-y M-y")
H.eq(H.text(), "[first]")
H.eq(H.point(), 1)
H.eq(H.view():raw_mark(), 6)
H.keys("M-y")
H.eq(H.text(), "[second]")
H.eq(H.point(), 1)

-- C-M-w: the next kill appends although other commands came before.
local function yanked()
  H.set_text("", 0)
  H.keys("C-y")
  return H.text()
end
H.set_text("one two three", 0)
H.keys("M-d C-f")
H.keys("C-M-w M-d")
H.eq(yanked(), "one" .. "two")
-- Without it a kill after a motion starts a new entry.
H.set_text("one two three", 0)
H.keys("M-d C-f M-d")
H.eq(yanked(), "two")
-- A copy appends too; a killed-backward region is prepended.
H.set_text("abc def", 0)
H.keys("C-space C-f C-f C-f M-w")
H.keys("C-f C-space C-f C-f C-f C-M-w M-w")
H.eq(yanked(), "abcdef")
H.set_text("left right", 10)
H.keys("C-space C-b C-b C-b C-b C-b M-w")
H.view():set_point(4)
H.keys("C-space C-b C-b C-b C-b C-M-w C-w")
H.eq(yanked(), "leftright")
-- A prefix argument may come between; any other command drops it.
H.set_text("aa\nbb\ncc\n", 0)
H.keys("C-k")
H.keys("C-n C-M-w C-u")
H.type("1")
H.keys("M-d")
H.eq(yanked(), "aabb")
H.set_text("x y", 0)
H.keys("M-d")
H.keys("C-M-w C-f M-d")
H.eq(yanked(), "y")

-- C-w right after a kill appends to it.
H.set_text("head tail", 0)
H.keys("M-d")
H.view():set_mark(0, true) -- no command in between
H.view():set_point(H.buf():len())
H.keys("C-w")
H.eq(yanked(), "head tail")
H.eq(core.sys.clip_get(), "head tail")
