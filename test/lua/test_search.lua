-- cmd.search: Emacs isearch, pattern search, query-replace and query-replace-pattern.
jit.off()
local H = dofile("test/lua/helpers.lua")
require("bindings").apply("emacs")
local echo = require "echo"
local prompt = require "prompt"
local decor = require "decor"
local faces = require "faces"
local commands = require "commands"
local keymap = require "keymap"
local vars = require "vars"
local core = require "core"
local buffer_mod = require "buffer"
local window_mod = require "window"

-- The searched buffer and its view (view.current() is the minibuffer while a prompt is open).
local main_buf, main_view = H.buf(), H.view()
H.buf = function() return main_buf end
H.view = function() return main_view end

-- Captures the prompt state handed to the search callbacks (labels are asserted on it).
local st, st_label
local real_read = prompt.read
prompt.read = function(label, opts)
  st, st_label = nil, label
  if opts and opts.on_change then
    local on_change = opts.on_change
    opts.on_change = function(text, state) st = state; return on_change(text, state) end
    local keys = opts.keys or {}
    for k, fn in pairs(keys) do keys[k] = function(state) st = state; return fn(state) end end
  end
  return real_read(label, opts)
end
local function label() return st and st.label or st_label end

H.eq(keymap.lookup("C-s"), "isearch_forward", "C-s")
H.eq(keymap.lookup("C-M-s"), "isearch_forward_pattern", "C-M-s")
H.eq(keymap.lookup("C-M-r"), "isearch_backward_pattern", "C-M-r")
H.eq(keymap.lookup("C-M-%"), "query_replace_pattern", "C-M-%")
H.eq(keymap.lookup("M-s ."), "isearch_symbol_at_point", "M-s .")
H.eq(keymap.lookup("M-s o"), "occur", "M-s o")

local ISEARCH, MATCH = faces.id("isearch"), faces.id("match")
-- "start-finish:face" for the search namespace of the current view.
local function spans()
  local out = {}
  for i, s in ipairs(decor.spans(H.view(), "search")) do
    out[i] = s.start .. "-" .. s.finish .. ":" .. (s.face == ISEARCH and "i" or s.face == MATCH and "m" or "?")
  end
  return table.concat(out, ",")
end

-- typing forward: point at the match end, no region, counter in the prompt
H.set_text("one two three two one", 0)
H.keys("C-s")
H.ok(prompt.active())
H.eq(label(), "I-search")
H.type("t")
H.eq(H.point(), 5)
H.eq(label(), "I-search [1/3]")
H.eq(H.selection(), nil, "no active region")
H.type("wo")
H.eq(H.point(), 7)
H.eq(label(), "I-search [1/2]")
H.eq(spans(), "4-7:i,14-17:m")
-- failing
H.type("x")
H.eq(label(), "Failing I-search [0/0]")
H.eq(st.error, true)
H.eq(H.point(), 7, "point stays at the last match")
-- DEL pops the failing state, restoring the previous query and match
H.keys("backspace")
H.eq(label(), "I-search [1/2]")
H.eq(st.error, false)
H.eq(H.point(), 7)
H.eq(st.text, "two")
-- C-s repeats, then fails, then wraps
H.keys("C-s")
H.eq(H.point(), 17)
H.eq(label(), "I-search [2/2]")
H.keys("C-s")
H.eq(label(), "Failing I-search [2/2]")
H.eq(H.point(), 17)
H.eq(spans(), "4-7:m,14-17:i", "the current match stays highlighted")
H.keys("C-s")
H.eq(label(), "Wrapped I-search [1/2]")
H.eq(H.point(), 7)
-- DEL pops a repeat: restores point before the C-s
H.keys("backspace")
H.eq(H.point(), 17, "DEL restores the match before the repeat")
H.eq(label(), "Failing I-search [2/2]")
H.keys("C-s") -- wrap again, then accept
H.eq(label(), "Wrapped I-search [1/2]")
H.eq(H.point(), 7)
H.keys("enter")
H.ok(not prompt.active())
H.eq(H.point(), 7)
H.eq(H.view().mark_active, false)
H.eq(H.view():raw_mark(), 0)
H.eq(spans(), "", "highlights cleared")

-- typing backward: last match ending at or before the start, point at the match start
H.set_text("foo bar foo baz foo", 13)
commands.run("isearch_backward")
H.eq(label(), "I-search backward")
H.type("f")
H.eq(H.point(), 8)
H.eq(label(), "I-search [2/3] backward")
H.type("oo")
H.eq(H.point(), 8, "extending keeps the match")
H.keys("C-r")
H.eq(H.point(), 0)
H.eq(label(), "I-search [1/3] backward")
H.keys("C-r")
H.eq(label(), "Failing I-search [1/3] backward")
H.keys("C-r")
H.eq(label(), "Wrapped I-search [3/3] backward")
H.eq(H.point(), 16)
-- switching direction keeps the match, point to its other end
H.keys("C-s")
H.eq(label(), "Wrapped I-search [3/3]")
H.eq(H.point(), 19)
H.keys("C-r")
H.eq(H.point(), 16)
H.eq(label(), "Wrapped I-search [3/3] backward")
H.keys("C-r")
H.eq(H.point(), 8)
H.eq(label(), "Wrapped I-search [2/3] backward", "wrapped stays for the rest of the search")
-- DEL pops a direction switch, restoring the forward search and its point
H.keys("C-s")
H.eq(label(), "Wrapped I-search [2/3]")
H.eq(H.point(), 11)
H.keys("backspace")
H.eq(label(), "Wrapped I-search [2/3] backward")
H.eq(H.point(), 8)
H.keys("enter")
H.eq(H.view():raw_mark(), 13)

-- backward search: a match straddling the start is not found by the first character
H.set_text("ab xab", 5)
commands.run("isearch_backward")
H.type("b")
H.eq(H.point(), 1)
H.keys("C-g")

-- C-g restores point and scroll, nothing is saved
local lines = {}
for i = 1, 200 do lines[i] = "line " .. i end
H.set_text(table.concat(lines, "\n"), 0)
H.view():sync()
H.keys("C-s")
H.type("line 150")
H.ok(H.view().scroll_line > 100, "scrolled to the match")
local n = 0
for _ in spans():gmatch(":") do n = n + 1 end
H.eq(n, 1)
H.keys("C-g")
H.ok(not prompt.active())
H.eq(H.point(), 0)
H.eq(H.view().scroll_line, 0)
H.eq(spans(), "")
H.keys("C-s")
H.keys("escape")
H.eq(H.point(), 0)

-- empty query C-s / C-r reuse the last accepted search
H.set_text("ab cd ab cd", 0)
H.keys("C-s")
H.type("cd")
H.keys("enter")
H.view():set_point(0)
H.keys("C-s C-s")
H.eq(st.text, "cd")
H.eq(H.point(), 5)
H.keys("C-s")
H.eq(H.point(), 11)
H.keys("C-g")
H.view():set_point(11)
H.keys("C-s C-r")
H.eq(label(), "I-search [2/2] backward")
H.eq(H.point(), 9)
H.keys("C-g")

-- smart case, M-c toggles it for the search, DEL restores
H.set_text("Foo foo FOO fOo", 0)
H.keys("C-s")
H.type("foo")
H.eq(H.point(), 3, "lowercase query is case-insensitive")
H.eq(label(), "I-search [1/4]")
H.keys("C-s"); H.eq(H.point(), 7)
H.keys("C-s"); H.eq(H.point(), 11)
H.eq(spans(), "0-3:m,4-7:m,8-11:i,12-15:m")
H.keys("M-c")
H.eq(H.point(), 7, "M-c re-searches from the origin, case-sensitively")
H.eq(label(), "I-search [1/1]", "M-c makes the search case-sensitive")
H.keys("backspace")
H.eq(H.point(), 11, "DEL restores the case fold and previous match")
H.eq(label(), "I-search [3/4]")
H.keys("C-g")
H.keys("C-s")
H.type("fOo")
H.eq(H.point(), 15, "uppercase query matches exactly")
H.keys("C-g")
H.set_text("foo bar", 0)
H.keys("C-s")
H.type("Foo")
H.eq(st.error, true, "Foo does not match foo")
H.keys("C-g")

-- M-c on an uppercase query makes it case-insensitive
H.set_text("foo Foo", 0)
H.keys("C-s")
H.type("Foo")
H.eq(H.point(), 7, "uppercase starts case-sensitive")
H.eq(label(), "I-search [1/1]")
H.keys("M-c")
H.eq(H.point(), 3, "M-c folds case and re-searches from the origin")
H.eq(label(), "I-search [1/2]")
H.keys("C-s")
H.eq(H.point(), 7)
H.keys("C-g")

-- C-w yanks the next word (and following whitespace with the next word)
H.set_text("alpha beta gamma", 0)
H.keys("C-s")
H.type("al")
H.eq(H.point(), 2)
H.keys("C-w")
H.eq(st.text, "alpha")
H.eq(H.point(), 5)
H.keys("C-w")
H.eq(st.text, "alpha beta")
H.eq(H.point(), 10)
H.keys("C-g")

-- M-e edits the query in place; backspace then edits the text instead of popping
H.set_text("hello world", 0)
H.keys("C-s")
H.type("hello wrld")
H.eq(st.error, true)
H.keys("M-e left left left")
H.type("o")
H.eq(st.text, "hello world")
H.eq(st.error, false)
H.eq(H.point(), 11)
H.keys("end backspace")
H.eq(st.text, "hello worl")
H.keys("C-g")
H.set_text("abc", 0)
H.keys("C-s")
H.type("abc")
H.keys("M-e backspace")
H.eq(st.text, "ab")
H.eq(H.point(), 2)
H.keys("escape")
H.eq(H.point(), 0)

-- M-s . starts a search with the symbol at point
H.set_text("alpha beta alpha", 8)
H.keys("M-s .")
H.ok(prompt.active())
H.ok(H.minibuffer():find("beta", 1, true), "query prefilled with the symbol")
H.keys("enter")
H.eq(H.point(), 10)
H.set_text("alpha beta alpha", 0)
H.keys("M-s .")
H.eq(H.point(), 5)
H.keys("C-g")
H.set_text("  ", 1)
H.keys("M-s .")
H.ok(not prompt.active())
H.eq(echo.last, "No symbol at point")

-- matches across a leaf boundary; UTF-8
H.set_text(string.rep("a", 2040) .. "needle" .. string.rep("b", 3000), 0)
H.keys("C-s")
H.type("needle")
H.eq(H.point(), 2046)
H.keys("C-g")
H.set_text("caf\xc3\xa9 na\xc3\xafve \xe2\x82\xac5", 0)
H.keys("C-s")
H.type("\xe2\x82\xac5")
H.eq(H.point(), 17)
H.keys("enter")

-- prompt history of accepted searches: up and M-p go back, M-n restores the draft
H.set_text("alpha", 0)
H.keys("C-s up")
H.eq(st.text, "\xe2\x82\xac5")
H.keys("C-g")
H.set_text("UNIQUEQUERY", 0)
H.keys("C-s"); H.type("UNIQUEQUERY"); H.keys("enter")
H.set_text("UNIQUEQUERY", 0); main_view:set_point(0)
H.keys("C-s M-p")
H.eq(st.text, "UNIQUEQUERY")
H.eq(H.point(), 11)
H.keys("M-n")
H.eq(st.text, "")
H.eq(H.point(), 0)
H.keys("C-g")

---------------------------------------------------------------------------
-- Pattern search (C-M-s / C-M-r): Lua patterns per line
---------------------------------------------------------------------------

H.set_text("foo bar\nbar foo\ncaf\xc3\xa9\n123\n", 0)
H.keys("C-M-s")
H.eq(label(), "Pattern I-search")
H.type("^bar")
H.eq(label(), "Pattern I-search [1/1]")
H.keys("enter")
H.eq(H.point(), 11, "line-anchored pattern matches line 2 start")
local btext = "foo bar\nbar foo\n"
H.set_text(btext, #btext)
H.keys("C-M-r")
H.eq(label(), "Pattern I-search backward")
H.type("foo$")
H.eq(H.point(), 12, "backward pattern matches the last line-anchored match")
H.eq(label(), "Pattern I-search [1/1] backward")
H.keys("enter")
H.eq(H.point(), 12)

-- a pattern cannot match across lines
H.set_text("foo\nbar", 0)
H.keys("C-M-s")
H.type("foo.bar")
H.eq(st.error, true)
H.eq(label(), "Failing Pattern I-search [0/0]")
H.keys("C-g")

-- UTF-8: '.' matches a whole character, never half of one
H.set_text("\xc3\xa9x", 0)
H.keys("C-M-s")
H.type(".")
H.eq(label(), "Pattern I-search [1/2]")
H.keys("enter")
H.eq(H.point(), 2)
H.set_text("caf\xc3\xa9", 0)
H.keys("C-M-s")
H.type("\xc3\xa9")
H.keys("enter")
H.eq(H.point(), 5)
H.set_text("abc", 0)
H.keys("C-M-s")
H.type("%d+")
H.eq(st.error, true)
H.keys("C-g")

-- malformed patterns show an error state and never raise; enter does not accept them
for _, bad in ipairs { "(", "[a", "%", "a(", "zzz(" } do
  H.set_text("abc", 0)
  H.keys("C-M-s")
  H.type(bad)
  H.eq(st.error, true, "malformed pattern " .. bad)
  H.eq(label(), "Invalid pattern")
  H.ok(prompt.active(), "prompt stays open")
  H.keys("enter")
  H.ok(prompt.active(), "enter does not accept a malformed pattern")
  H.keys("escape")
  H.ok(not prompt.active())
end
-- DEL after a malformed state restores the previous good pattern
H.set_text("abc\n", 0)
H.keys("C-M-s")
H.type("a")
H.eq(label(), "Pattern I-search [1/1]")
H.type("%")
H.eq(st.error, true)
H.keys("backspace")
H.eq(label(), "Pattern I-search [1/1]")
H.eq(st.error, false)
H.keys("escape")

-- empty matches advance instead of looping: x* on "ab" matches at 0, 1 and 2
H.set_text("ab", 0)
H.keys("C-M-s")
H.type("x*")
H.eq(label(), "Pattern I-search [1/3]")
H.eq(H.point(), 0)
H.keys("C-s")
H.eq(label(), "Pattern I-search [2/3]")
H.eq(H.point(), 1)
H.keys("C-s")
H.eq(label(), "Pattern I-search [3/3]")
H.eq(H.point(), 2)
H.keys("C-s")
H.eq(label(), "Failing Pattern I-search [3/3]")
H.keys("C-s")
H.eq(label(), "Wrapped Pattern I-search [1/3]")
H.eq(H.point(), 0)
H.keys("C-g")

---------------------------------------------------------------------------
-- query-replace
---------------------------------------------------------------------------

local function qr(from, to)
  H.keys("M-%")
  H.eq(label(), "Query replace")
  H.type(from)
  H.keys("enter")
  H.eq(label(), "Query replace " .. from .. " with")
  H.type(to)
  H.keys("enter")
end

local function qr_re(from, to)
  H.keys("C-M-%")
  H.eq(label(), "Query replace pattern")
  H.type(from)
  H.keys("enter")
  H.eq(label(), "Query replace pattern " .. from .. " with")
  H.type(to)
  H.keys("enter")
end

-- y / n / y
H.set_text("a1 a2 a3 a4", 0)
qr("a", "bb")
H.ok(prompt.active())
H.eq(H.point(), 1)
H.eq(spans(), "0-1:i,3-4:m,6-7:m,9-10:m")
H.type("y")
H.eq(H.text(), "bb1 a2 a3 a4")
H.eq(H.point(), 5)
H.type("n")
H.eq(H.point(), 8)
H.type("z")
H.eq(H.text(), "bb1 a2 a3 a4", "other keys are ignored")
H.type("y")
H.eq(H.text(), "bb1 a2 bb3 a4")
H.type("n")
H.ok(not prompt.active(), "the prompt ends after the last match")
H.eq(echo.last, "Replaced 2 occurrences")
H.eq(H.selection(), nil)
H.eq(H.point(), 9)
H.eq(spans(), "")
-- one undo step for the whole command
H.keys("C-/")
H.eq(H.text(), "a1 a2 a3 a4")
H.ok(not H.buf():is_dirty())
H.keys("M-_")
H.eq(H.text(), "bb1 a2 bb3 a4")

-- ! replaces the rest (starting at point, no wrap), one undo step
H.set_text("x x x x x", 4)
qr("x", "yy")
H.type("!")
H.ok(not prompt.active())
H.eq(H.text(), "x x yy yy yy")
H.eq(echo.last, "Replaced 3 occurrences")
H.eq(H.point(), #H.text())
H.keys("C-/")
H.eq(H.text(), "x x x x x")

-- q / Escape / C-g stop; the replacements so far stay
H.set_text("q q q q", 0)
qr("q", "w")
H.type("y")
H.type("q")
H.ok(not prompt.active())
H.eq(H.text(), "w q q q")
H.eq(echo.last, "Replaced 1 occurrences")
H.set_text("q q q q", 0)
qr("q", "w")
H.type("y")
H.keys("escape")
H.eq(H.text(), "w q q q")
H.set_text("q q", 0)
qr("q", "w")
H.keys("C-g")
H.eq(H.text(), "q q")
H.eq(echo.last, "Replaced 0 occurrences")
H.ok(not H.buf():is_dirty())

-- no match: no prompt; cancelling the prompts changes nothing
H.set_text("abc", 0)
qr("zzz", "y")
H.ok(not prompt.active())
H.eq(echo.last, "Replaced 0 occurrences")
H.keys("M-% escape")
H.ok(not prompt.active())
H.keys("M-%")
H.type("a")
H.keys("enter escape")
H.ok(not prompt.active())
H.eq(H.text(), "abc")
-- empty query cancels silently
H.keys("M-% enter")
H.ok(not prompt.active())
H.eq(H.text(), "abc")

-- . replaces and stops
H.set_text("a a a a", 0)
qr("a", "X")
H.type("n")
H.eq(H.point(), 3)
H.type(".")
H.ok(not prompt.active())
H.eq(H.text(), "a X a a")
H.eq(H.point(), 3)
H.eq(echo.last, "Replaced 1 occurrences")

-- , replaces and stays at the replacement; the next key moves on
H.set_text("a a a a", 0)
qr("a", "X")
H.type(",")
H.eq(H.text(), "X a a a")
H.eq(H.point(), 1)
H.ok(prompt.active(), "comma stays in the loop")
H.type(",")
H.eq(H.text(), "X a a a", "second comma does not replace again")
H.type("q")
H.ok(not prompt.active())
H.eq(H.point(), 1)
H.eq(echo.last, "Replaced 1 occurrences")
H.set_text("a a a a", 0)
qr("a", "X")
H.type(",")
H.type("y")
H.eq(H.text(), "X a a a")
H.eq(H.point(), 3, "y after comma moves to the next occurrence")
H.type("y")
H.eq(H.text(), "X X a a")
H.type("q")

-- ^ goes back to previous occurrences, over replacements and skips
H.set_text("a a a a", 0)
qr("a", "X")
H.type("y")
H.eq(H.text(), "X a a a")
H.eq(H.point(), 3)
H.type("y")
H.eq(H.text(), "X X a a")
H.eq(H.point(), 5)
H.type("^")
H.eq(H.point(), 3, "^ backs up to the previous occurrence")
H.eq(H.text(), "X X a a", "^ does not undo the replacement")
H.type("^")
H.eq(H.point(), 1)
H.type("y")
H.eq(H.text(), "X X a a", "y at an already replaced occurrence moves on")
H.eq(H.point(), 5)
H.type("q")
H.set_text("a a a a", 0)
qr("a", "X")
H.type("n")
H.type("n")
H.eq(H.point(), 5)
H.type("^")
H.eq(H.point(), 3)
H.type("y")
H.eq(H.text(), "a X a a", "a skipped occurrence can be replaced after ^")
H.type("q")
H.eq(echo.last, "Replaced 1 occurrences")

-- case-preserving replacement when the query has no uppercase letter
H.set_text("Foo foo FOO fOo", 0)
qr("foo", "bar")
H.type("!")
H.eq(H.text(), "Bar bar BAR bar")
-- the variable turns it off
vars.set("query_replace_preserve_case", false)
H.set_text("Foo foo FOO fOo", 0)
qr("foo", "bar")
H.type("!")
H.eq(H.text(), "bar bar bar bar")
vars.set("query_replace_preserve_case", true)
-- an uppercase query matches exactly and does not transfer case
H.set_text("Foo foo FOO", 0)
qr("Foo", "x")
H.type("!")
H.eq(H.text(), "x foo FOO")
-- replacement not searched again
H.set_text("a a", 0)
qr("a", "aa")
H.type("!")
H.eq(H.text(), "aa aa")

-- active region limits replacements to the region (both selection directions)
H.set_text("x a x a x", 0)
H.keys("C-space C-f C-f C-f C-f C-f C-f C-f")
H.eq(select(2, H.selection()), 7)
qr("a", "b")
H.type("!")
H.eq(H.text(), "x b x b x", "only matches inside the region")
H.eq(echo.last, "Replaced 2 occurrences")
H.set_text("a a a a", 0)
H.keys("C-f C-f C-f C-space C-b C-b C-b")
H.eq(select(2, H.selection()), 3)
qr("a", "X")
H.type("!")
H.eq(H.text(), "X X a a", "reversed region limits replacements too")

-- UTF-8 replacement and region boundaries (never split a character)
H.set_text("caf\xc3\xa9 caf\xc3\xa9", 0)
qr("caf\xc3\xa9", "th\xc3\xa9")
H.type("!")
H.eq(H.text(), "th\xc3\xa9 th\xc3\xa9")
H.set_text("\xc3\xa9a", 0)
qr_re(".", "x")
H.type("!")
H.eq(H.text(), "xx", "pattern '.' replaces whole UTF-8 characters")

-- switching direction from a failing EOF search clears failing and moves to previous match
H.set_text("foo one foo two foo", 0)
H.keys("C-s")
H.type("foo")
H.eq(H.point(), 3)
H.keys("C-s")
H.eq(H.point(), 11)
H.keys("C-s")
H.eq(H.point(), 19)
H.keys("C-s")
H.eq(label(), "Failing I-search [3/3]")
H.eq(st.error, true)
H.keys("C-r")
H.eq(label(), "I-search [3/3] backward", "switching direction clears failing")
H.eq(st.error, false, "error flag cleared")
H.eq(H.point(), 16, "point moved to start of current match")
H.keys("C-r")
H.eq(label(), "I-search [2/3] backward", "second C-r does not wrap")
H.eq(st.error, false)
H.eq(H.point(), 8, "second C-r moves to previous match")
H.keys("C-g")

-- pattern search malformed state never raises on error; decor cleared mid-search
local wrapped_read = prompt.read
H.set_text("alpha beta alpha", 0)
prompt.read = function(lbl, opts)
  opts.on_change("alpha", { label = lbl, error = false })
  H.ok(spans() ~= "", "search spans set before error")
  error("mid-search boom")
end
commands.run("isearch_forward")
prompt.read = wrapped_read
H.ok(echo.last_error and echo.last:find("mid-search boom", 1, true), "isearch error reported")
H.eq(spans(), "", "isearch decor cleared on error")

H.set_text("alpha beta alpha", 0)
local qr_step = 0
prompt.read = function(lbl)
  qr_step = qr_step + 1
  if qr_step == 1 then return "alpha" end
  if qr_step == 2 then return "omega" end
  H.ok(spans() ~= "", "query_replace spans set before error")
  error("mid-replace boom")
end
commands.run("query_replace")
prompt.read = wrapped_read
H.ok(echo.last_error and echo.last:find("mid-replace boom", 1, true), "query_replace error reported")
H.eq(spans(), "", "query_replace decor cleared on error")

---------------------------------------------------------------------------
-- Pattern query-replace (C-M-%): captures and empty matches
---------------------------------------------------------------------------

H.set_text("ab12 cd34\nef56\n", 0)
qr_re("(%a%a)(%d+)", "%2-%1")
H.type("!")
H.ok(not prompt.active())
H.eq(H.text(), "12-ab 34-cd\n56-ef\n")
H.eq(echo.last, "Replaced 3 occurrences")
H.keys("C-/")
H.eq(H.text(), "ab12 cd34\nef56\n", "pattern replace is one undo step")

-- %0 is the whole match, %% a literal percent
H.set_text("a1", 0)
qr_re("(%a)(%d)", "%0:%1-%%")
H.type("!")
H.eq(H.text(), "a1:a-%")

-- empty matches advance: x* replaces at 0, 1 and 2 of "ab"
H.set_text("ab", 0)
qr_re("x*", "Y")
H.type("!")
H.ok(not prompt.active())
H.eq(H.text(), "YaYbY")
H.eq(echo.last, "Replaced 3 occurrences")
H.set_text("ab", 0)
qr_re("x*", "")
H.type("!")
H.eq(H.text(), "ab", "empty replacement with empty matches does not loop")
H.eq(echo.last, "Replaced 3 occurrences")

-- pattern replacements are limited to the active region
H.set_text("a1 a2 a3", 0)
H.keys("C-space C-f C-f C-f C-f C-f")
H.eq(select(2, H.selection()), 5)
qr_re("%d", "X")
H.type("!")
H.eq(H.text(), "aX aX a3")

-- malformed pattern prompt keeps an error state and never raises
H.set_text("abc", 0)
H.keys("C-M-%")
H.type("(")
H.eq(st.error, true)
H.eq(label(), "Invalid pattern")
H.keys("enter")
H.ok(prompt.active(), "malformed pattern prompt stays open")
H.keys("escape")
H.ok(not prompt.active())
H.eq(H.text(), "abc")
H.keys("C-M-% enter")
H.ok(not prompt.active())
H.eq(H.text(), "abc")

---------------------------------------------------------------------------
-- isearch handoff: M-%, M-s o, M-s C-e, C-y
---------------------------------------------------------------------------

-- M-% starts query-replace with the current query from the match
H.set_text("one two one two", 0)
H.keys("C-s")
H.type("one")
H.eq(label(), "I-search [1/2]")
H.keys("M-%")
H.ok(prompt.active())
H.eq(label(), "Query replace one with")
H.type("x")
H.keys("enter")
H.eq(label(), "Query replacing one with x (y/n/!/q)")
H.eq(H.point(), 3)
H.type("y")
H.eq(H.text(), "x two one two")
H.type("y")
H.eq(H.text(), "x two x two")
H.ok(not prompt.active())
H.eq(echo.last, "Replaced 2 occurrences")
H.eq(H.point(), 7)

-- M-% starts from the current match, not the first match in the buffer
H.set_text("one two one", 0)
H.keys("C-s")
H.type("one")
H.keys("C-s")
H.eq(H.point(), 11)
H.keys("M-%")
H.eq(label(), "Query replace one with")
H.type("X")
H.keys("enter")
H.type("y")
H.eq(H.text(), "one two X")

-- pattern mode is kept and captures work in the replacement
H.set_text("ab12 cd34", 0)
H.keys("C-M-s")
H.type("([a-z][a-z])(%d+)")
H.eq(label(), "Pattern I-search [1/2]")
H.keys("M-%")
H.eq(label(), "Query replace pattern ([a-z][a-z])(%d+) with")
H.type("%2-%1")
H.keys("enter")
H.eq(label(), "Query replacing ([a-z][a-z])(%d+) with %2-%1 (y/n/!/q)")
H.type("!")
H.ok(not prompt.active())
H.eq(H.text(), "12-ab 34-cd")
H.eq(echo.last, "Replaced 2 occurrences")

-- M-s o runs occur on the current query (literal smart-case) after accepting the search
H.set_text("alpha foo\nbeta foo\n", 0)
H.keys("C-s")
H.type("foo")
H.eq(label(), "I-search [1/2]")
H.keys("M-s o")
H.ok(not prompt.active())
H.eq(echo.last, "2 matches")
local ob = buffer_mod.get("*Occur*")
H.ok(buffer_mod.current() == ob, "*Occur* selected")
H.eq(ob:text(), "1:alpha foo\n2:beta foo\n")
H.eq(main_view:point(), 9, "accepted search point stays on the match")
H.eq(#window_mod.list(), 2)
H.keys("q")
H.eq(#window_mod.list(), 1)

-- M-s o from pattern search keeps pattern mode
H.set_text("a.b\naxb\n", 0)
H.keys("C-M-s")
H.type("a.b")
H.keys("M-s o")
H.ok(not prompt.active())
H.eq(buffer_mod.current(), ob)
H.eq(ob:text(), "1:a.b\n2:axb\n")
H.keys("q")
H.eq(#window_mod.list(), 1)

-- M-s C-e adds the rest of the line; DEL restores the previous query
H.set_text("foo bar baz\nnext", 0)
H.keys("C-s")
H.type("foo")
H.eq(H.point(), 3)
H.keys("M-s C-e")
H.eq(label(), "I-search [1/1]")
H.eq(st.text, "foo bar baz")
H.eq(H.point(), 11)
H.keys("backspace")
H.eq(st.text, "foo")
H.eq(H.point(), 3)
H.keys("C-g")
H.set_text("foo bar\n", 0)
H.keys("C-s")
H.type("bar")
H.eq(H.point(), 7)
H.keys("M-s C-e")
H.eq(st.text, "bar", "nothing left on the line changes nothing")
H.keys("C-g")

-- C-y yanks the last kill into the query
H.set_text("KILLED", 0)
H.keys("C-k")
H.eq(H.text(), "")
H.eq(core.sys.clip_get(), "KILLED")
H.set_text("abcKILLED def", 0)
H.keys("C-s")
H.type("abc")
H.eq(H.point(), 3)
H.keys("C-y")
H.eq(st.text, "abcKILLED")
H.eq(H.point(), 9)
H.keys("backspace")
H.eq(st.text, "abc")
H.keys("C-g")

-- e edits the replacement for this and the following matches
H.set_text("a a a", 0)
qr("a", "x")
H.type("e")
H.eq(label(), "Edit replacement string")
H.eq(H.minibuffer(), "Edit replacement string: x")
H.keys("backspace")
H.type("z")
H.keys("enter")
H.eq(H.text(), "z a a", "RET replaces this match with the edited replacement")
H.ok(prompt.active())
H.eq(label(), "Query replacing a with z (y/n/!/q)")
H.eq(H.point(), 3)
H.type("y")
H.eq(H.text(), "z z a")
H.type("q")
H.ok(not prompt.active())
H.eq(echo.last, "Replaced 2 occurrences")

-- e with pattern mode edits the replacement template for current and following matches
H.set_text("ab cd", 0)
qr_re("(%a+)", "%1")
H.type("e")
H.eq(H.minibuffer(), "Edit replacement string: %1")
H.keys("backspace backspace")
H.type("<%1>")
H.keys("enter")
H.eq(H.text(), "<ab> cd")
H.eq(label(), "Query replacing (%a+) with <%1> (y/n/!/q)")
H.type("y")
H.eq(H.text(), "<ab> <cd>")
H.type("q")

-- cancelling the replacement edit keeps the old replacement and the query loop
H.set_text("b b", 0)
qr("b", "Y")
H.type("e")
H.keys("escape")
H.eq(label(), "Query replacing b with Y (y/n/!/q)")
H.ok(prompt.active())
H.type("y")
H.eq(H.text(), "Y b")
H.type("q")

-- e on the last match replaces it and exits
H.set_text("a", 0)
qr("a", "x")
H.type("e")
H.keys("backspace")
H.type("z")
H.keys("enter")
H.ok(not prompt.active())
H.eq(H.text(), "z")
H.eq(echo.last, "Replaced 1 occurrences")
H.eq(H.point(), 1)

---------------------------------------------------------------------------
-- Sliced non-blocking isearch: parity, interruption, key replacement, idle
---------------------------------------------------------------------------
do
  local search = require "cmd.search"
  local timer = require "timer"
  local narrow = require "narrow"
  local orig_lit = search.SLICE_LIT_BYTES
  local orig_pat = search.SLICE_PAT_BYTES
  local orig_ms = search.SLICE_MS

  local function drain()
    local guard = 0
    while search.is_searching() do
      guard = guard + 1
      H.ok(guard < 5000, "sliced search did not terminate")
      timer.fire(core.sys.now() + 10)
    end
  end

  local function restore_slices()
    search.SLICE_LIT_BYTES = orig_lit
    search.SLICE_PAT_BYTES = orig_pat
    search.SLICE_MS = orig_ms
  end

  -- 1) Responsiveness, key replacement mid-search, C-g cancellation, idle timers.
  local chunks = {}
  for i = 1, 200 do
    chunks[i] = string.format("line %03d: alpha beta gamma delta\n", i)
  end
  chunks[195] = "line 195: alpha target_one target_two delta\n"
  local big_text = table.concat(chunks)

  search.SLICE_LIT_BYTES = 128
  search.SLICE_PAT_BYTES = 128
  search.SLICE_MS = 1000

  H.set_text(big_text, 0)
  H.view():sync()
  H.eq(timer.pending(), 0, "idle before search")
  H.keys("C-s")
  H.type("target_one")
  H.ok(search.is_searching(), "large literal search yields after first slice")
  H.ok(label():find("searching", 1, true) ~= nil, "label shows searching state")
  H.eq(timer.pending(), 1, "exactly one slice timer armed")

  -- Enter, DEL and a macro act on the finished search, not on the match of an earlier query.
  H.keys("C-g")
  local target = H.text():find("target_two", 1, true) + 9
  H.view():set_point(0)
  H.keys("C-s"); H.type("target_two")
  H.ok(search.is_searching(), "still searching when Enter is typed")
  H.keys("enter")
  H.eq(H.view():point(), target, "Enter goes to the match of the whole query")
  H.eq(timer.pending(), 0, "no search left behind")
  H.view():set_point(0)
  H.keys("C-s"); H.type("target_twoX"); H.keys("backspace enter")
  H.eq(H.view():point(), target, "DEL searches again for a query that was cut off")
  H.view():set_point(0)
  H.keys("f3 C-s"); H.type("target_two"); H.keys("enter f4")
  H.view():set_point(0)
  H.keys("f4")
  H.eq(H.view():point(), target, "a macro waits for its search")
  H.view():set_point(0)
  H.keys("C-s"); H.type("target_one")

  -- Typing a new key mid-search replaces the running job without leaking timers.
  H.keys("backspace backspace backspace")
  H.type("two")
  H.ok(search.is_searching(), "replacement search is active")
  H.eq(timer.pending(), 1, "still only one timer after replacement")
  drain()
  H.ok(not search.is_searching(), "finished after draining")
  H.eq(timer.pending(), 0, "zero timers when idle on match")
  H.eq(st.error, false)
  local expected_pos = big_text:find("target_two", 1, true) - 1 + #"target_two"
  H.eq(H.point(), expected_pos, "found replacement match across slices")

  -- C-g mid-search cancels timer and restores point and scroll cleanly.
  H.keys("C-s") -- wraps / fails after scanning to end
  H.type("ZZZNOPE")
  H.ok(search.is_searching(), "failing search yields")
  H.eq(timer.pending(), 1)
  H.keys("C-g")
  H.ok(not prompt.active())
  H.ok(not search.is_searching(), "C-g stops running search")
  H.eq(timer.pending(), 0, "zero timers after C-g")
  H.eq(H.point(), 0, "C-g restores origin")
  H.eq(H.view().scroll_line, 0, "C-g restores scroll")
  H.eq(spans(), "", "C-g clears highlights")

  -- Enter mid-search stops timer cleanly.
  H.keys("C-s")
  H.type("target_one")
  H.ok(search.is_searching())
  H.keys("enter")
  H.ok(not prompt.active())
  H.ok(not search.is_searching())
  H.eq(timer.pending(), 0, "zero timers after enter mid-search")

  -- Backward literal search yields and finishes cleanly.
  H.set_text(big_text, #big_text)
  H.keys("C-r")
  H.type("line 002")
  H.ok(search.is_searching(), "backward literal search yields")
  H.eq(timer.pending(), 1)
  drain()
  H.eq(timer.pending(), 0)
  H.eq(H.point(), big_text:find("line 002", 1, true) - 1, "backward sliced match exact")
  H.keys("C-g")
  H.eq(timer.pending(), 0)

  -- Pattern search forward & backward yield, cancel on C-g, and match cleanly.
  H.set_text(big_text, 0)
  H.keys("C-M-s")
  H.type("target_%a+")
  H.ok(search.is_searching(), "forward pattern search yields")
  H.eq(timer.pending(), 1)
  H.keys("C-g")
  H.ok(not search.is_searching())
  H.eq(timer.pending(), 0, "zero timers after pattern C-g")

  H.set_text(big_text, 0)
  H.keys("C-M-s")
  H.type("target_%a+")
  drain()
  H.eq(timer.pending(), 0)
  H.eq(H.point(), big_text:find("target_one", 1, true) - 1 + #"target_one")
  H.keys("C-g")

  H.set_text(big_text, #big_text)
  H.keys("C-M-r")
  H.type("line 00[12]")
  H.ok(search.is_searching(), "backward pattern search yields")
  drain()
  H.eq(timer.pending(), 0)
  H.eq(H.point(), big_text:find("line 002", 1, true) - 1)
  H.keys("C-g")

  -- 2) Randomized exact parity: unsliced vs tiny slices across random texts, queries,
  --    directions, case folding, narrowing, UTF-8, and Lua patterns.
  local rng_state = 0x12345678
  local function rng_next()
    rng_state = (rng_state * 48271) % 2147483647
    return rng_state
  end
  local function rng_int(n) return (rng_next() % n) + 1 end

  local tokens = {
    "ab", "aB", "Ab", "foo", "bar", "caf\xc3\xa9", "123", "x", "yy", " ", "\n", "aa", "aba",
  }

  local function random_text()
    local out = {}
    local n = 60 + rng_int(80)
    for i = 1, n do out[i] = tokens[rng_int(#tokens)] end
    return table.concat(out)
  end

  local function run_script(text, start_pt, narrow_lo, narrow_hi, mode, ops, slice_bytes)
    search.SLICE_LIT_BYTES = slice_bytes
    search.SLICE_PAT_BYTES = slice_bytes
    search.SLICE_MS = 1000
    narrow.widen(H.buf())
    H.set_text(text, start_pt)
    if narrow_lo then narrow.narrow(H.buf(), narrow_lo, narrow_hi) end
    H.keys(mode)
    local trace = {}
    for _, op in ipairs(ops) do
      if op.type then
        for ch in op.type:gmatch("[%z\1-\127\194-\244][\128-\191]*") do
          H.type(ch)
          drain()
        end
      elseif op.keys then
        H.keys(op.keys)
        drain()
      end
      trace[#trace + 1] = string.format("%d|%s|%s|%s",
        H.point(), tostring(label()), tostring(st and st.error), spans())
    end
    H.keys("C-g")
    H.eq(timer.pending(), 0, "no leaked timers in parity run")
    narrow.widen(H.buf())
    return table.concat(trace, "\n")
  end

  local lit_queries = { "ab", "Ab", "foo", "aba", "caf\xc3\xa9", "zzz", "aa", "12" }
  local pat_queries = { "a.", "%d+", "^foo", "bar$", "x*", "caf\xc3\xa9", "z+", "[ab]+" }
  local seen_lit, seen_pat = {}, {}

  for trial = 1, 25 do
    local text = random_text()
    local len = #text
    local start_pt = H.buf():next_char(0)
    H.set_text(text, 0)
    -- pick a valid UTF-8 start position
    local raw_pt = rng_next() % (len + 1)
    start_pt = H.buf():prev_char(H.buf():next_char(raw_pt))
    local use_narrow = (trial % 5 == 0) and len > 40
    local nlo, nhi
    if use_narrow then
      local a = H.buf():prev_char(H.buf():next_char(math.floor(len * 0.2)))
      local b = H.buf():prev_char(H.buf():next_char(math.floor(len * 0.8)))
      if b > a + 5 then
        nlo, nhi = a, b
        if start_pt < nlo or start_pt > nhi then start_pt = nlo end
      end
    end

    -- Literal forward & backward with repeats, direction flips, M-c, and DEL
    local q = lit_queries[rng_int(#lit_queries)]
    seen_lit[q] = true
    local ops = {
      { type = q },
      { keys = "C-s" },
      { keys = "C-s" },
      { keys = "C-r" },
      { keys = "M-c" },
      { keys = "C-s" },
      { keys = "backspace" },
      { keys = "C-r" },
    }
    local mode = (trial % 2 == 0) and "C-s" or "C-r"
    local ref = run_script(text, start_pt, nlo, nhi, mode, ops, 1e9)
    local sliced = run_script(text, start_pt, nlo, nhi, mode, ops, 19)
    H.eq(sliced, ref, "literal parity trial " .. trial .. " query=" .. q)

    -- Pattern forward & backward with repeats, wrap, direction flips, and DEL
    local pq = pat_queries[rng_int(#pat_queries)]
    seen_pat[pq] = true
    local pops = {
      { type = pq },
      { keys = "C-s" },
      { keys = "C-s" },
      { keys = "C-r" },
      { keys = "C-r" },
      { keys = "backspace" },
    }
    local pmode = (trial % 2 == 0) and "C-M-s" or "C-M-r"
    local pref = run_script(text, start_pt, nlo, nhi, pmode, pops, 1e9)
    local psliced = run_script(text, start_pt, nlo, nhi, pmode, pops, 23)
    H.eq(psliced, pref, "pattern parity trial " .. trial .. " pattern=" .. pq)
  end
  local nlit, npat = 0, 0
  for _ in pairs(seen_lit) do nlit = nlit + 1 end
  for _ in pairs(seen_pat) do npat = npat + 1 end
  H.ok(nlit >= 4, "randomized search tried distinct literal queries, got " .. nlit)
  H.ok(npat >= 4, "randomized search tried distinct pattern queries, got " .. npat)

  restore_slices()
end

---------------------------------------------------------------------------
-- Grapheme clusters: no match splits a visible character
---------------------------------------------------------------------------
do
  local search = require "cmd.search"
  local timer = require "timer"
  local core = require "core"

  local E = "e\204\129" -- decomposed e-acute
  local MARK = "\204\129"
  local family = "\240\159\145\168\226\128\141\240\159\145\169\226\128\141\240\159\145\167" -- ZWJ sequence
  local thumb = "\240\159\145\141\240\159\143\189" -- skin tone
  local RA, RB = "\240\159\135\166", "\240\159\135\167"

  local function drain()
    local guard = 0
    while search.is_searching() do
      guard = guard + 1
      H.ok(guard < 100000, "sliced search did not terminate")
      timer.fire(core.sys.now() + 10)
    end
  end

  local function find(text, from, key, query)
    H.set_text(text, from)
    H.keys(key)
    H.type(query)
    drain()
    local point, failing = H.point(), st and st.error
    H.keys("enter")
    return point, failing
  end

  local function replace(text, key, from, to)
    H.set_text(text, 0)
    H.keys(key)
    H.type(from)
    H.keys("enter")
    H.type(to)
    H.keys("enter")
    if prompt.active() then H.type("!") end
    return H.text()
  end

  -- literal: both ends on a boundary, forward and backward
  local text = "a " .. E .. " e " .. E
  H.eq(find(text, 0, "C-s", "e"), 7, "forward skips the decomposed e")
  H.eq(find(text, #text, "C-r", "e"), 6, "backward skips the decomposed e")
  H.eq(select(2, find(E, 0, "C-s", "e")), true, "only a split match fails")
  H.eq(find("a " .. E .. " " .. E, 0, "C-s", E), 5, "a whole cluster matches")
  H.eq(select(2, find(E .. "\204\163", 0, "C-s", E)), true, "a longer cluster is not matched")
  H.eq(select(2, find(RA .. RB .. RA .. RB, 0, "C-s", RB .. RA)), true, "flags are not split")
  H.eq(find(RA .. RB .. RB .. RA, 0, "C-s", RB .. RA), 16, "a whole flag matches")
  H.eq(select(2, find(family, 0, "C-s", "\240\159\145\169")), true, "not inside a ZWJ sequence")

  -- a query starting with a combining mark matches inside clusters; point stays on a boundary
  H.eq(find("a" .. E .. "b", 0, "C-s", MARK), 4, "mark forward")
  H.eq(find("a" .. E .. "\204\163b", 0, "C-s", MARK), 6, "mark inside a longer cluster")
  H.eq(find("a" .. E .. "b", 5, "C-r", MARK), 1, "mark backward")
  H.eq(replace("a" .. E, "M-%", MARK, "o"), "aeo", "mark replaced alone")

  -- patterns: starts inside are skipped, ends inside are extended, steps go by cluster
  H.eq(find(family .. "z", 0, "C-M-s", "."), #family, "dot takes the whole cluster")
  H.eq(find("z" .. family, #family + 1, "C-M-r", "."), 1, "dot backward")
  H.eq(replace(family, "C-M-%", ".", "X"), "X", "one replacement per family")
  H.eq(replace(E .. thumb, "C-M-%", ".", "X"), "XX", "one replacement per cluster")
  H.eq(replace(E .. thumb, "C-M-%", "q*", "-"), "-" .. E .. "-" .. thumb .. "-", "empty matches step by cluster")
  H.eq(replace(E .. "e", "C-M-%", "\204\129", "X"), E .. "e", "a match starting inside is skipped")
  H.eq(replace(E .. " e", "M-%", "e", "X"), E .. " X", "literal query-replace")
  H.eq(replace(family .. thumb, "M-%", "\240\159\145\168", "X"), family .. thumb, "no literal split")
  H.eq(replace("ab\r\ncd\n", "C-M-%", ".+", "X"), "X\r\nX\n", "CR of CR LF belongs to the newline")
  H.eq(replace("ab\r\n\r\n", "C-M-%", "$", ";"), "ab;\r\n;\r\n;", "end of line is before CR LF")
  H.eq(select(2, find("a\r\nb", 0, "C-s", "a\r")), true, "literal does not split CR LF")

  -- repeats, counter and highlighting
  local rep = E .. " e " .. E .. " e"
  H.set_text(rep, 0)
  H.keys("C-s")
  H.type("e")
  H.eq(label(), "I-search [1/2]", "split matches are not counted")
  H.eq(spans(), "4-5:i,10-11:m", "split matches are not highlighted")
  H.keys("C-s")
  H.eq(H.point(), 11)
  H.keys("C-r")
  H.keys("C-r")
  H.eq(H.point(), 4)
  H.keys("C-g")

  -- line_matches (occur, hi-lock, flush-lines, count-matches)
  local function starts(t, q, pattern_mode)
    local out = {}
    for _, m in ipairs(search.line_matches(t, q, pattern_mode)) do out[#out + 1] = m.start .. "-" .. m.finish end
    return table.concat(out, ",")
  end
  H.eq(starts(E .. " e", "e"), "4-5")
  H.eq(starts(family .. "a", ".", true), "0-" .. #family .. "," .. #family .. "-" .. (#family + 1))
  H.eq(starts("a\r", "%s", true), "")

  -- slice borders anywhere, with rejected candidates on both sides of the accepted one
  local lit_bytes, pat_bytes, slice_ms = search.SLICE_LIT_BYTES, search.SLICE_PAT_BYTES, search.SLICE_MS
  local noise = (E .. " " .. family .. "\n"):rep(4)
  local needle = "ee" .. thumb
  local body = noise .. "e" .. E .. thumb .. "\n" .. needle .. "\n" .. noise .. "e" .. E .. "\n"
  local at = body:find(needle, 1, true) - 1
  for bytes = 1, 24 do
    search.SLICE_LIT_BYTES, search.SLICE_PAT_BYTES = bytes, bytes
    local where = "slice of " .. bytes
    H.eq(find(body, 0, "C-s", needle), at + #needle, where)
    H.eq(find(body, #body, "C-r", needle), at, where)
    H.eq(find(body, 0, "C-s", "ee"), at + 2, where)
    H.eq(find(body, #body, "C-r", "ee"), at, where)
    H.eq(find(body, 0, "C-M-s", "ee."), body:find("e" .. E .. thumb, 1, true) - 1 + 1 + #E, where) -- extended
  end

  -- very many rejected candidates still yield and terminate
  search.SLICE_LIT_BYTES, search.SLICE_PAT_BYTES, search.SLICE_MS = lit_bytes, pat_bytes, 1
  local many = E:rep(30000)
  for _, case in ipairs({ { many .. "e", 0, "C-s", #many + 1 }, { "e" .. many, #many + 1, "C-r", 0 } }) do
    H.set_text(case[1], case[2])
    H.keys(case[3])
    H.type("e")
    H.ok(search.is_searching(), case[3] .. " yields while rejecting")
    drain()
    H.eq(H.point(), case[4], case[3] .. " finds the only whole match")
    H.keys("enter")
  end

  -- a mark typed while the letter is still being searched for: same result as if it had finished
  local pad = ("."):rep(2000)
  for _, case in ipairs({ { E .. pad .. "e" .. pad, 0, "C-s" }, { pad .. "e" .. pad .. E, #pad * 2 + 4, "C-r" } }) do
    local function go(bytes, wait)
      search.SLICE_LIT_BYTES = bytes
      H.set_text(case[1], case[2])
      H.keys(case[3])
      H.type("e")
      if wait then drain() end
      H.type(MARK)
      drain()
      local point, failing = H.point(), st.error
      H.keys("C-g")
      return point .. " " .. tostring(failing)
    end
    H.eq(go(1, false), go(lit_bytes, true), case[3])
  end
  search.SLICE_LIT_BYTES, search.SLICE_MS = lit_bytes, slice_ms
end

prompt.read = real_read
