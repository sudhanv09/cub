-- cmd.search: Emacs isearch and query-replace.
jit.off()
local H = dofile("test/lua/helpers.lua")
require("bindings").apply("cua")
local echo = require "echo"
local prompt = require "prompt"
local decor = require "decor"
local faces = require "faces"
local commands = require "commands"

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

local ISEARCH, MATCH = faces.id("isearch"), faces.id("match")
-- "start-finish:face" for the search namespace of the current view.
local function spans()
  local out = {}
  for i, s in ipairs(decor.spans(H.view(), "search")) do
    out[i] = s.start .. "-" .. s.finish .. ":" .. (s.face == ISEARCH and "i" or s.face == MATCH and "m" or "?")
  end
  return table.concat(out, ",")
end

-- typing forward: point at the match end, no region
H.set_text("one two three two one", 0)
H.keys("C-f")
H.ok(prompt.active())
H.eq(label(), "I-search")
H.type("t")
H.eq(H.point(), 5)
H.eq(H.selection(), nil, "no active region")
H.type("wo")
H.eq(H.point(), 7)
H.eq(spans(), "4-7:i,14-17:m")
-- failing
H.type("x")
H.eq(label(), "Failing I-search")
H.eq(st.error, true)
H.eq(H.point(), 7, "point stays at the last match")
H.keys("backspace")
H.eq(label(), "I-search")
H.eq(st.error, false)
H.eq(H.point(), 7)
-- C-s repeats, then fails, then wraps
H.keys("C-s")
H.eq(H.point(), 17)
H.keys("C-s")
H.eq(label(), "Failing I-search")
H.eq(H.point(), 17)
H.eq(spans(), "4-7:m,14-17:i", "the current match stays highlighted")
H.keys("C-s")
H.eq(label(), "Wrapped I-search")
H.eq(H.point(), 7)
-- accept: point stays, inactive mark at the origin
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
H.type("oo")
H.eq(H.point(), 8, "extending keeps the match")
H.keys("C-r")
H.eq(H.point(), 0)
H.keys("C-r")
H.eq(label(), "Failing I-search backward")
H.keys("C-r")
H.eq(label(), "Wrapped I-search backward")
H.eq(H.point(), 16)
-- switching direction keeps the match, point to its other end
H.keys("C-s")
H.eq(label(), "Wrapped I-search")
H.eq(H.point(), 19)
H.keys("C-r")
H.eq(H.point(), 16)
H.keys("C-r")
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
H.keys("C-f")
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
H.keys("C-f")
H.keys("escape")
H.eq(H.point(), 0)

-- empty query C-s / C-r reuse the last accepted search
H.set_text("ab cd ab cd", 0)
H.keys("C-f")
H.type("cd")
H.keys("enter")
H.view():set_point(0)
H.keys("C-f C-s")
H.eq(st.text, "cd")
H.eq(H.point(), 5)
H.keys("C-s")
H.eq(H.point(), 11)
H.keys("C-g")
H.view():set_point(11)
H.keys("C-f C-r")
H.eq(label(), "I-search backward")
H.eq(H.point(), 9)
H.keys("C-g")

-- smart case
H.set_text("Foo foo FOO fOo", 0)
H.keys("C-f")
H.type("foo")
H.eq(H.point(), 3, "lowercase query is case-insensitive")
H.keys("C-s"); H.eq(H.point(), 7)
H.keys("C-s"); H.eq(H.point(), 11)
H.eq(spans(), "0-3:m,4-7:m,8-11:i,12-15:m")
H.keys("C-g")
H.keys("C-f")
H.type("fOo")
H.eq(H.point(), 15, "uppercase query matches exactly")
H.keys("C-g")
H.set_text("foo bar", 0)
H.keys("C-f")
H.type("Foo")
H.eq(st.error, true, "Foo does not match foo")
H.keys("C-g")

-- matches across a leaf boundary; UTF-8
H.set_text(string.rep("a", 2040) .. "needle" .. string.rep("b", 3000), 0)
H.keys("C-f")
H.type("needle")
H.eq(H.point(), 2046)
H.keys("C-g")
H.set_text("caf\xc3\xa9 na\xc3\xafve \xe2\x82\xac5", 0)
H.keys("C-f")
H.type("\xe2\x82\xac5")
H.eq(H.point(), 17)
H.keys("enter")

-- prompt history of accepted searches
H.set_text("alpha", 0)
H.keys("C-f up")
H.eq(st.text, "\xe2\x82\xac5")
H.keys("C-g")

-- query_replace
local function qr(from, to)
  H.keys("C-h")
  H.eq(label(), "Query replace")
  H.type(from)
  H.keys("enter")
  H.eq(label(), "Query replace " .. from .. " with")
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
H.keys("C-z")
H.eq(H.text(), "a1 a2 a3 a4")
H.ok(not H.buf():is_dirty())
H.keys("C-y")
H.eq(H.text(), "bb1 a2 bb3 a4")

-- ! replaces the rest (starting at point, no wrap), one undo step
H.set_text("x x x x x", 4)
qr("x", "yy")
H.type("!")
H.ok(not prompt.active())
H.eq(H.text(), "x x yy yy yy")
H.eq(echo.last, "Replaced 3 occurrences")
H.eq(H.point(), #H.text())
H.keys("C-z")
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
H.keys("C-h escape")
H.ok(not prompt.active())
H.keys("C-h")
H.type("a")
H.keys("enter escape")
H.ok(not prompt.active())
H.eq(H.text(), "abc")

-- smart case; the replacement is not searched again
H.set_text("Foo foo FOO", 0)
qr("foo", "x")
H.type("!")
H.eq(H.text(), "x x x")
H.set_text("Foo foo FOO", 0)
qr("Foo", "x")
H.type("!")
H.eq(H.text(), "x foo FOO")
H.set_text("a a", 0)
qr("a", "aa")
H.type("!")
H.eq(H.text(), "aa aa")

-- switching direction from a failing EOF search clears failing and moves to previous match
H.set_text("foo one foo two foo", 0)
H.keys("C-f")
H.type("foo")
H.eq(H.point(), 3)
H.keys("C-s")
H.eq(H.point(), 11)
H.keys("C-s")
H.eq(H.point(), 19)
H.keys("C-s")
H.eq(label(), "Failing I-search")
H.eq(st.error, true)
H.keys("C-r")
H.eq(label(), "I-search backward", "switching direction clears failing")
H.eq(st.error, false, "error flag cleared")
H.eq(H.point(), 16, "point moved to start of current match")
H.keys("C-r")
H.eq(label(), "I-search backward", "second C-r does not wrap")
H.eq(st.error, false)
H.eq(H.point(), 8, "second C-r moves to previous match")
H.keys("C-g")

-- decor is cleared even if an error is raised mid-search or mid-query-replace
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

prompt.read = real_read
