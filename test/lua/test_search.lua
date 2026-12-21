-- cmd.search: incremental search.
jit.off()
local H = dofile("test/lua/helpers.lua")
local echo = require "echo"
local prompt = require "prompt"

-- The searched buffer and its view (view.current() is the minibuffer while a prompt is open).
local main_buf, main_view = H.buf(), H.view()
function H.buf() return main_buf end
function H.view() return main_view end

local function sel()
  local s, e = H.selection()
  return s, e
end

H.set_text("one two three two one", 0)
H.keys("C-f")
H.ok(prompt.active())
H.eq(H.minibuffer(), "find: ")
H.type("t")
H.eq(H.minibuffer(), "find: t")
do local s, e = sel(); H.eq(s, 4); H.eq(e, 5) end
H.type("w")
do local s, e = sel(); H.eq(s, 4); H.eq(e, 6) end
H.type("o")
do local s, e = sel(); H.eq(s, 4); H.eq(e, 7) end
H.eq(H.point(), 7)

-- a miss shows the prompt as an error and keeps the last match
H.type("x")
H.eq(H.minibuffer(), "find: twox")
H.eq(H.minibuffer_error(), true)
do local s, e = sel(); H.eq(s, 4); H.eq(e, 7) end
H.keys("backspace")
H.eq(H.minibuffer_error(), false)

-- next match, then wrap around
H.keys("enter")
do local s, e = sel(); H.eq(s, 14); H.eq(e, 17) end
H.ok(prompt.active(), "Enter keeps searching")
H.keys("C-f")
do local s, e = sel(); H.eq(s, 4); H.eq(e, 7) end

-- Escape ends keeping the match selected, and clears the echo
H.keys("escape")
H.ok(not prompt.active())
H.eq(echo.last, "")
do local s, e = sel(); H.eq(s, 4); H.eq(e, 7) end

-- empty query: no selection change
H.set_text("abc", 1)
H.keys("C-f enter escape")
H.eq(H.selection(), nil)
H.eq(H.point(), 1)

-- search from the middle wraps to earlier matches
H.set_text("foo bar foo baz", 8)
H.keys("C-f")
H.type("bar")
do local s, e = sel(); H.eq(s, 4); H.eq(e, 7) end
H.keys("C-g")
H.eq(echo.last, "")
H.set_text("foo bar foo baz", 8)
H.keys("C-f")
H.type("foo")
do local s, e = sel(); H.eq(s, 8); H.eq(e, 11) end
H.keys("enter")
do local s, e = sel(); H.eq(s, 0); H.eq(e, 3) end
H.keys("escape")

-- matches across a leaf boundary
local chunk = string.rep("a", 2040)
H.set_text(chunk .. "needle" .. string.rep("b", 3000), 0)
H.keys("C-f")
H.type("needle")
do local s, e = sel(); H.eq(s, 2040); H.eq(e, 2046) end
H.keys("escape")
H.set_text(string.rep("a", 2046) .. "XY" .. string.rep("b", 3000), 0)
H.keys("C-f")
H.type("aXY")
do local s, e = sel(); H.eq(s, 2045); H.eq(e, 2048) end
H.keys("escape")

-- UTF-8 query
H.set_text("caf\xc3\xa9 na\xc3\xafve \xe2\x82\xac5", 0)
H.keys("C-f")
H.type("\xc3\xaf")
do local s, e = sel(); H.eq(s, 8); H.eq(e, 10) end
H.keys("escape")
H.keys("C-f")
H.type("\xe2\x82\xac5")
do local s, e = sel(); H.eq(s, 13); H.eq(e, 17) end
H.keys("escape")

-- Backward search with Shift+Enter, wrapping.
local core = require "core"
H.set_text("foo bar foo baz foo", 0)
H.keys("C-f")
H.type("foo")
do local s, e = sel(); H.eq(s, 0); H.eq(e, 3) end
H.keys("S-enter")
do local s, e = sel(); H.eq(s, 16); H.eq(e, 19) end
H.eq(echo.last, "find: foo (Wrapped)")
H.ok(prompt.active(), "the prompt survives the wrap notice")
H.keys("S-enter")
do local s, e = sel(); H.eq(s, 8); H.eq(e, 11) end
H.eq(echo.last, "find: foo", "no notice without wrapping")
H.keys("S-enter")
do local s, e = sel(); H.eq(s, 0); H.eq(e, 3) end
H.keys("enter")
do local s, e = sel(); H.eq(s, 8); H.eq(e, 11) end
-- typing after a backward jump continues from that match
H.type(" ")
do local s, e = sel(); H.eq(s, 8); H.eq(e, 12) end
H.keys("backspace S-enter")
do local s, e = sel(); H.eq(s, 0); H.eq(e, 3) end
H.keys("escape")

-- forward wrap shows the notice, a plain step does not
H.set_text("ab ab", 0)
H.keys("C-f")
H.type("ab")
H.keys("enter")
do local s = sel(); H.eq(s, 3) end
H.eq(echo.last, "find: ab")
H.keys("enter")
do local s = sel(); H.eq(s, 0) end
H.eq(echo.last, "find: ab (Wrapped)")
H.ok(prompt.active())
H.keys("escape")
H.eq(echo.last, "")

-- backward with a single match wraps onto itself; no match does nothing
H.set_text("only one", 0)
H.keys("C-f")
H.type("one")
H.keys("S-enter")
do local s, e = sel(); H.eq(s, 5); H.eq(e, 8) end
H.type("x")
H.keys("S-enter")
do local s, e = sel(); H.eq(s, 5); H.eq(e, 8) end
H.keys("escape")
-- S-enter before any query is ignored
H.set_text("abc", 1)
H.keys("C-f S-enter escape")
H.eq(H.point(), 1)

-- smart case
H.set_text("Foo foo FOO fOo", 0)
H.keys("C-f")
H.type("foo")
do local s = sel(); H.eq(s, 0, "lowercase query is case-insensitive") end
H.keys("enter"); do local s = sel(); H.eq(s, 4) end
H.keys("enter"); do local s = sel(); H.eq(s, 8) end
H.keys("enter"); do local s = sel(); H.eq(s, 12) end
H.keys("S-enter S-enter S-enter"); do local s = sel(); H.eq(s, 0) end
H.keys("escape")
H.set_text("Foo foo FOO fOo", 0)
H.keys("C-f")
H.type("Foo")
do local s = sel(); H.eq(s, 0) end
H.keys("enter"); do local s = sel(); H.eq(s, 0, "uppercase query matches exactly") end
H.eq(echo.last, "find: Foo (Wrapped)")
H.keys("escape")
H.set_text("Foo foo FOO fOo", 0)
H.keys("C-f")
H.type("fOo")
do local s = sel(); H.eq(s, 12) end
H.keys("escape")
H.set_text("foo bar", 0)
H.keys("C-f")
H.type("Foo")
H.eq(H.minibuffer_error(), true, "Foo does not match foo")
H.keys("escape")

-- highlights: every visible match while searching, cleared afterwards
local calls = {}
local real_hl = core.ui.set_highlights
core.ui.set_highlights = function(id, ranges)
  local copy = {}
  for i, r in ipairs(ranges) do copy[i] = r[1] .. "-" .. r[2] end
  calls[#calls + 1] = { id = id, ranges = table.concat(copy, ",") }
end
local function last_hl() return calls[#calls] and calls[#calls].ranges end

H.set_text("foo bar foo baz foo aa", 0)
H.keys("C-f")
H.eq(#calls, 0, "no highlight call for an empty query")
H.type("foo")
H.eq(last_hl(), "0-3,8-11,16-19")
H.eq(calls[#calls].id, H.view().id)
H.keys("enter")
H.eq(last_hl(), "0-3,8-11,16-19", "highlights stay on every match")
H.type("x")
H.eq(last_hl(), "", "a miss highlights nothing")
H.keys("backspace")
H.eq(last_hl(), "0-3,8-11,16-19")
H.keys("backspace backspace backspace")
H.eq(last_hl(), "", "empty query clears")
H.type("aa")
H.eq(last_hl(), "20-22")
H.keys("escape")
H.eq(last_hl(), "", "highlights cleared when the search ends")
H.keys("C-f")
H.type("a")
H.ok(last_hl() ~= "")
H.keys("C-g")
H.eq(last_hl(), "")
-- non-overlapping matches
H.set_text("aaaa", 0)
H.keys("C-f")
H.type("aa")
H.eq(last_hl(), "0-2,2-4")
H.keys("escape")
-- only the visible lines
local lines = {}
for i = 1, 200 do lines[i] = "x" end
H.set_text(table.concat(lines, "\n"), 0)
H.keys("C-f")
H.type("x")
local n = 0
for _ in last_hl():gmatch("%d+%-%d+") do n = n + 1 end
H.eq(n, H.view():visible_lines())
H.keys("escape")
-- case folded matches are highlighted too
H.set_text("Ab aB", 0)
H.keys("C-f")
H.type("ab")
H.eq(last_hl(), "0-2,3-5")
H.keys("escape")
core.ui.set_highlights = real_hl

-- query_replace
local undo = require "undo"
local function qr(from, to)
  H.keys("C-h")
  H.eq(H.minibuffer(), "replace: ")
  H.type(from)
  H.keys("enter")
  H.eq(H.minibuffer(), "with: ")
  H.type(to)
  H.keys("enter")
end

-- y / n / y
H.set_text("a1 a2 a3 a4", 0)
qr("a", "bb")
H.ok(prompt.active())
H.eq(H.minibuffer(), "replace? (y/n/!/q): ")
do local s, e = sel(); H.eq(s, 0); H.eq(e, 1) end
H.type("y")
H.eq(H.text(), "bb1 a2 a3 a4")
do local s, e = sel(); H.eq(s, 4); H.eq(e, 5) end
H.type("n")
do local s, e = sel(); H.eq(s, 7); H.eq(e, 8) end
H.type("z")
H.eq(H.minibuffer(), "replace? (y/n/!/q): ", "other keys are ignored")
H.eq(H.text(), "bb1 a2 a3 a4")
H.type("y")
H.eq(H.text(), "bb1 a2 bb3 a4")
H.type("n")
H.ok(not prompt.active(), "the prompt ends after the last match")
H.eq(echo.last, "Replaced 2 occurrences")
H.eq(H.selection(), nil)
H.eq(H.text(), "bb1 a2 bb3 a4")
-- one undo step for the whole command
H.keys("C-z")
H.eq(H.text(), "a1 a2 a3 a4")
H.ok(not H.buf():is_dirty())
H.keys("C-y")
H.eq(H.text(), "bb1 a2 bb3 a4")

-- ! replaces the rest (starting at point, no wrap), one undo step
H.set_text("x x x x x", 4)
qr("x", "yy")
do local s = sel(); H.eq(s, 4) end
H.type("!")
H.ok(not prompt.active())
H.eq(H.text(), "x x yy yy yy")
H.eq(echo.last, "Replaced 3 occurrences")
H.eq(H.point(), #H.text())
H.keys("C-z")
H.eq(H.text(), "x x x x x")
H.ok(not H.buf():is_dirty())

-- ! after skipping one
H.set_text("k k k", 0)
qr("k", "")
H.type("n")
H.type("!")
H.eq(H.text(), "k  ")
H.eq(echo.last, "Replaced 2 occurrences")

-- q and Escape stop; the replacements so far stay
H.set_text("q q q q", 0)
qr("q", "w")
H.type("y")
H.type("q")
H.ok(not prompt.active())
H.eq(H.text(), "w q q q")
H.eq(echo.last, "Replaced 1 occurrences")
H.eq(H.selection(), nil)
H.set_text("q q q q", 0)
qr("q", "w")
H.type("y")
H.keys("escape")
H.eq(H.text(), "w q q q")
H.eq(echo.last, "Replaced 1 occurrences")
H.set_text("q q", 0)
qr("q", "w")
H.keys("C-g")
H.eq(H.text(), "q q")
H.eq(echo.last, "Replaced 0 occurrences")
H.ok(not H.buf():is_dirty())

-- no match: no prompt
H.set_text("abc", 0)
qr("zzz", "y")
H.ok(not prompt.active())
H.eq(echo.last, "Replaced 0 occurrences")

-- cancelling the prompts changes nothing
H.set_text("abc", 0)
H.keys("C-h escape")
H.ok(not prompt.active())
H.eq(H.text(), "abc")
H.keys("C-h")
H.type("a")
H.keys("enter")
H.keys("escape")
H.ok(not prompt.active())
H.eq(H.text(), "abc")
H.keys("C-h enter")
H.ok(not prompt.active(), "empty search text cancels")

-- smart case in query_replace
H.set_text("Foo foo FOO", 0)
qr("foo", "x")
H.type("!")
H.eq(H.text(), "x x x")
H.set_text("Foo foo FOO", 0)
qr("Foo", "x")
H.type("!")
H.eq(H.text(), "x foo FOO")

-- replacement containing the query is not replaced again; UTF-8; multi-line
H.set_text("a a", 0)
qr("a", "aa")
H.type("!")
H.eq(H.text(), "aa aa")
H.set_text("caf\xc3\xa9 caf\xc3\xa9", 0)
qr("\xc3\xa9", "e")
H.type("y")
H.type("y")
H.eq(H.text(), "cafe cafe")
H.set_text("one\ntwo\none", 0)
qr("one", "1")
H.type("!")
H.eq(H.text(), "1\ntwo\n1")
-- highlights during query_replace are cleared at the end
local hl = {}
core.ui.set_highlights = function(id, ranges) hl[#hl + 1] = #ranges end
H.set_text("m m m", 0)
qr("m", "n")
H.eq(hl[#hl], 3)
H.type("y")
H.eq(hl[#hl], 2)
H.keys("escape")
H.eq(hl[#hl], 0)
core.ui.set_highlights = real_hl
