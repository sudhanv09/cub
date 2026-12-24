-- cmd.hi_lock: persistent highlights, symbol/text/pattern prompts, removal and visible-only spans.
jit.off()
local H = dofile("test/lua/helpers.lua")
require("bindings").apply("emacs")
local echo = require "echo"
local prompt = require "prompt"
local decor = require "decor"
local faces = require "faces"
local keymap = require "keymap"
local core = require "core"

local buf, view = H.buf(), H.view()
local NS = "hi_lock"

local function spans()
  return decor.spans(buf, NS)
end

local function assert_spans(got, expected)
  H.eq(#got, #expected, "span count")
  for i = 1, #expected do
    H.eq(got[i].start, expected[i][1], "span " .. i .. " start")
    H.eq(got[i].finish, expected[i][2], "span " .. i .. " finish")
  end
end

H.eq(keymap.lookup("M-s h ."), "highlight_symbol_at_point", "M-s h .")
H.eq(keymap.lookup("M-s h r"), "highlight_pattern", "M-s h r")
H.eq(keymap.lookup("M-s h u"), "unhighlight_pattern", "M-s h u")

-- new rotating faces exist, are documented and distinct
local face_ids = {}
for i = 1, 4 do
  local name = "hi_lock_" .. i
  local rec = faces.get(name)
  H.ok(rec ~= nil, name .. " defined")
  H.ok(rec.id > 0, name .. " id")
  H.ok(type(rec.doc) == "string" and #rec.doc > 0, name .. " documented")
  face_ids[i] = rec.id
end
for i = 1, 4 do
  for j = i + 1, 4 do
    H.ok(face_ids[i] ~= face_ids[j], "faces distinct")
  end
end

---------------------------------------------------------------------------
-- Symbol at point
---------------------------------------------------------------------------

H.set_text("foo foobar foo\nFOO foo\n", 0)
H.keys("M-s h .")
H.eq(echo.last, "Highlighted foo")
local sp = spans()
-- whole symbols only: foo at 0-3 and 11-14 (not the prefix of foobar), then
-- smart-case foo/FOO at 15-18 and 19-22.
assert_spans(sp, { { 0, 3 }, { 11, 14 }, { 15, 18 }, { 19, 22 } })
for i = 1, #sp do H.eq(sp[i].face, face_ids[1], "first highlight face") end

-- uppercase symbol is case-sensitive and word boundaries still apply
H.keys("C-u M-s h u")
H.eq(#spans(), 0)
H.set_text("Foo foo FOO\n", 0)
H.keys("M-s h .")
assert_spans(spans(), { { 0, 3 } })
H.eq(spans()[1].face, face_ids[1], "rotation resets after removing all")

-- no symbol at point
H.keys("C-u M-s h u")
H.set_text("  ", 1)
H.keys("M-s h .")
H.eq(echo.last, "No symbol at point")
H.eq(echo.last_error, true)
H.eq(#spans(), 0)

---------------------------------------------------------------------------
-- Literal text (M-s h r) and C-u pattern
---------------------------------------------------------------------------

H.set_text("a.b axb a.b\n", 0)
H.keys("M-s h r")
H.eq(H.minibuffer(), "Highlight text: ")
H.type("a.b")
H.keys("enter")
H.ok(not prompt.active())
assert_spans(spans(), { { 0, 3 }, { 8, 11 } })
for i = 1, #spans() do H.eq(spans()[i].face, face_ids[1]) end

-- a second literal highlight gets the next face and both coexist
H.keys("M-s h r")
H.type("axb")
H.keys("enter")
sp = spans()
assert_spans(sp, { { 0, 3 }, { 4, 7 }, { 8, 11 } })
H.eq(sp[1].face, face_ids[1], "a.b face")
H.eq(sp[2].face, face_ids[2], "second pattern face")
H.eq(sp[3].face, face_ids[1], "a.b second span face")

-- C-u treats the input as a Lua pattern
H.keys("C-u M-s h u")
H.eq(#spans(), 0)
H.set_text("a.b axb\n", 0)
H.keys("C-u M-s h r")
H.eq(H.minibuffer(), "Highlight pattern: ")
H.type("a.b")
H.keys("enter")
assert_spans(spans(), { { 0, 3 }, { 4, 7 } })
for i = 1, #spans() do H.eq(spans()[i].face, face_ids[1]) end

-- malformed pattern keeps an error state in the prompt and adds nothing
H.keys("C-u M-s h u")
H.set_text("abc\n", 0)
H.keys("C-u M-s h r")
H.type("(")
H.eq(H.minibuffer(), "Invalid pattern: (")
H.eq(H.minibuffer_error(), true)
H.keys("enter")
H.ok(prompt.active())
H.eq(H.minibuffer_error(), true)
H.keys("escape")
H.ok(not prompt.active())
H.eq(#spans(), 0)

-- colours rotate over the four faces and wrap
H.keys("C-u M-s h u")
H.set_text("alpha beta gamma delta epsilon\n", 0)
local words = { "alpha", "beta", "gamma", "delta", "epsilon" }
for i = 1, #words do
  H.keys("M-s h r")
  H.type(words[i])
  H.keys("enter")
end
sp = spans()
H.eq(#sp, 5)
for i = 1, 5 do
  local expected = face_ids[(i - 1) % 4 + 1]
  H.eq(sp[i].face, expected, "rotating face " .. i)
end

---------------------------------------------------------------------------
-- Removing highlights: completing over active queries, or all with C-u
---------------------------------------------------------------------------

H.keys("C-u M-s h u")
H.eq(#spans(), 0)
H.set_text("one two three\n", 0)
for _, w in ipairs { "one", "two", "three" } do
  H.keys("M-s h r")
  H.type(w)
  H.keys("enter")
end
H.eq(#spans(), 3)

H.keys("M-s h u")
H.eq(H.minibuffer(), "Remove highlight: ")
local comp = H.completions()
H.ok(comp ~= nil, "completion list shown over active highlights")
H.ok(comp:find("one", 1, true) and comp:find("two", 1, true) and comp:find("three", 1, true),
  "active queries are completion candidates")
H.keys("escape")
H.ok(not prompt.active())

H.keys("M-s h u")
H.type("two")
H.keys("enter")
H.ok(not prompt.active())
H.eq(echo.last, "Removed highlight: two")
sp = spans()
assert_spans(sp, { { 0, 3 }, { 8, 13 } })
H.eq(sp[1].face, face_ids[1])
H.eq(sp[2].face, face_ids[3], "remaining patterns keep their faces")

H.keys("M-s h u")
H.type("zzz")
H.keys("enter")
H.eq(echo.last_error, true)
H.eq(echo.last, "Not highlighted: zzz")
H.eq(#spans(), 2)

H.keys("C-u M-s h u")
H.eq(#spans(), 0)
H.eq(echo.last, "Removed all highlights")
-- rotation restarts after all are removed
H.set_text("one two\n", 0)
H.keys("M-s h r")
H.type("one")
H.keys("enter")
H.eq(spans()[1].face, face_ids[1], "face rotation restarts after clearing all")

---------------------------------------------------------------------------
-- Highlights follow edits
---------------------------------------------------------------------------

H.keys("C-u M-s h u")
H.set_text("foo bar\nfoo baz\n", 0)
H.keys("M-s h .")
assert_spans(spans(), { { 0, 3 }, { 8, 11 } })
H.type("XX ") -- insert at the start of the buffer; the visible matches move
H.eq(H.text(), "XX foo bar\nfoo baz\n")
assert_spans(spans(), { { 3, 6 }, { 11, 14 } })

-- editing inside a highlighted word keeps matching the remaining symbol
H.keys("C-u M-s h u")
H.set_text("foo\nfoo\n", 0)
H.keys("M-s h .")
assert_spans(spans(), { { 0, 3 }, { 4, 7 } })
H.type("x") -- "xfoo" is no longer a whole-symbol match
H.eq(H.text(), "xfoo\nfoo\n")
assert_spans(spans(), { { 5, 8 } })

---------------------------------------------------------------------------
-- Only visible lines are scanned
---------------------------------------------------------------------------

H.keys("C-u M-s h u")
local lines = {}
for i = 1, 500 do lines[i] = "foo line " .. i end
H.set_text(table.concat(lines, "\n"), 0)
H.keys("M-s h .")
local visible = view:visible_lines()
sp = spans()
H.ok(visible > 0, "visible lines known")
H.eq(#sp, visible + 1, "the lines in view and the one partly below are highlighted")
local last_line = view.scroll_line + visible
local _, stop = buf:line_bounds(last_line)
H.ok(sp[#sp].finish <= stop, "no spans past the visible bottom")
H.ok(#sp < 500, "far fewer spans than the buffer's matches")

-- scrolling recomputes the visible window; old off-screen spans disappear
H.keys("C-v")
sp = spans()
local first_visible = buf:line_to_byte(view.scroll_line)
H.ok(sp[1].start >= first_visible, "first span is inside the new visible lines")
local last_now = math.min(view.scroll_line + visible, buf:line_count() - 1)
local _, stop_now = buf:line_bounds(last_now)
H.ok(sp[#sp].finish <= stop_now, "last span is inside the new visible lines")
H.eq(#sp, visible + 1, "still only visible lines are scanned")

-- edits refresh the visible highlights
view:set_point(first_visible)
H.type("foo ")
H.eq(#decor.spans(buf, NS), visible + 2, "inserted visible match appears after refresh")

-- The command again takes the highlight away; next and previous occurrence wrap around.
do
  H.keys("C-u M-s h u")
  H.set_text("foo bar foo\nfoobar foo", 0)
  H.keys("M-s h .")
  H.eq(#spans(), 3, "whole words")
  H.keys("M-s h .")
  H.eq(#spans(), 0, "again: off")
  H.keys("M-s h n")
  H.eq(H.point(), 8, "next, highlighted or not")
  H.keys("M-s h n")
  H.eq(H.point(), 19)
  H.keys("M-s h n")
  H.eq(H.point(), 0, "wraps")
  H.eq(H.echo(), "Wrapped")
  H.keys("M-s h p")
  H.eq(H.point(), 19, "wraps backwards")
  H.keys("C-u")
  H.type("2")
  H.keys("M-s h n")
  H.eq(H.point(), 8, "count")
  H.keys("C-u")
  H.type("-")
  H.keys("M-s h n")
  H.eq(H.point(), 0, "negative count")
  require("narrow").narrow(buf, 4, 11)
  H.view():set_point(8)
  H.keys("M-s h n")
  H.eq(H.point(), 8, "the only one of the narrowed part")
  require("narrow").widen(buf)
  H.set_text("", 0)
  H.keys("M-s h n")
  H.eq(H.echo(), "No symbol at point")
  H.set_text("ro", 0)
  buf.read_only = true
  H.keys("M-s h .")
  H.eq(#spans(), 1, "read-only buffers are highlighted too")
  buf.read_only = false
end
