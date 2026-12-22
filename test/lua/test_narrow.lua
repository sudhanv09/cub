-- Narrowing (C-x n n / C-x n w): marker bounds, motion, editing, search,
-- query-replace, mode line, full-buffer save, buffer switching, and C3 clipping.
local H = dofile("test/lua/helpers.lua")
local core = require "core"
local narrow = require "narrow"
local config = require "config"
local edit = require "edit"
local buffer = require "buffer"
local window = require "window"

local function mode_right()
  H.view():sync()
  local _, right = H.mode_line()
  return right
end

-- Helper: select [s, e] and press C-x n n
local function narrow_range(s, e)
  local v = H.view()
  v:set_point(s)
  v:set_mark(e, true)
  H.keys("C-x n n")
  v:sync()
end

---------------------------------------------------------------------------
-- 1. No mark set / widen when not narrowed
---------------------------------------------------------------------------
H.set_text("hello world", 0)
H.buf()._mark_ever_set = nil
H.view():deactivate_mark()
H.keys("C-x n n")
H.eq(narrow.active(H.buf()), false, "should not narrow without mark")
H.eq(H.echo(), "Mark not set")
H.keys("C-x n w") -- no-op when not narrowed
H.eq(narrow.active(H.buf()), false)

---------------------------------------------------------------------------
-- 2. Narrow to region, mode line, C3 visible range, motion
---------------------------------------------------------------------------
local sample = table.concat({
  "BEFORE foo line1",
  "BEFORE blank line",
  "",
  "mid alpha foo",
  "mid beta bar",
  "",
  "mid gamma foo",
  "AFTER foo line8",
  "AFTER line9",
}, "\n")
H.set_text(sample, 0)
local nlo = sample:find("mid alpha", 1, true) - 1
local nhi = sample:find("AFTER foo", 1, true) - 1 -- includes trailing '\n' of "mid gamma foo"
local mid_text = sample:sub(nlo + 1, nhi)

narrow_range(nlo, nhi)
H.eq(narrow.active(H.buf()), true, "narrow active")
local lo, hi = narrow.bounds(H.buf())
H.eq(lo, nlo, "lo bound")
H.eq(hi, nhi, "hi bound")
H.eq(H.selection(), nil, "mark deactivated after C-x n n")
H.ok(mode_right():find("Narrow", 1, true), "mode line shows Narrow: " .. mode_right())

-- C3 visible_range clipped to narrowed lines
window.layout()
H.view():sync()
local vr = core.ui.visible_range(H.view().id)
H.ok(vr.first_byte >= nlo, "visible first_byte >= nlo")
H.ok(vr.last_byte <= nhi, "visible last_byte <= nhi")

-- M-< and M-> stay inside [lo, hi]
H.keys("M->")
H.eq(H.point(), nhi, "M-> goes to hi")
H.keys("M-<")
H.eq(H.point(), nlo, "M-< goes to lo")

-- C-b / C-f clamp at lo / hi
H.keys("C-b C-b")
H.eq(H.point(), nlo, "C-b clamped at lo")
H.keys("M-> C-f C-f")
H.eq(H.point(), nhi, "C-f clamped at hi")

-- C-p / C-n clamp inside narrowed lines
H.keys("M-< C-p C-p")
H.eq(H.point(), nlo, "C-p clamped at lo")
H.keys("M-> C-n C-n")
H.eq(H.point(), nhi, "C-n clamped at hi")

-- C-a / C-e clamp inside narrowed bounds
H.keys("M-< C-a")
H.eq(H.point(), nlo, "C-a clamped at lo")
H.keys("M-> C-e")
H.eq(H.point(), nhi, "C-e clamped at hi")

-- C-x h selects [lo, hi]
H.keys("C-x h")
local ss, se = H.selection()
H.eq(ss, nlo, "C-x h start")
H.eq(se, nhi, "C-x h end")
H.keys("C-g")

-- goto_line (M-g g) is relative to narrowed region
H.keys("M-g g")
H.type("1")
H.keys("enter")
H.eq(H.point(), nlo, "goto_line 1 -> lo")
H.keys("M-g g")
H.type("99")
H.keys("enter")
H.eq(H.point(), nhi, "goto_line 99 -> clamped to hi")

-- forward_paragraph / backward_paragraph stay inside [lo, hi]
H.keys("M-< M-} M-} M-}")
H.eq(H.point(), nhi, "M-} clamped at hi")
H.keys("M-{ M-{ M-{")
H.eq(H.point(), nlo, "M-{ clamped at lo")

---------------------------------------------------------------------------
-- 3. Deletion guards (Backspace at lo, C-d at hi, C-k, C-S-backspace)
---------------------------------------------------------------------------
H.keys("M-< backspace backspace")
H.eq(H.text(), sample, "backspace at lo does not delete outside")
H.keys("M-> C-d C-d")
H.eq(H.text(), sample, "C-d at hi does not delete outside")

-- kill_line at hi does nothing
H.keys("M-> C-k")
H.eq(H.text(), sample, "C-k at hi does nothing")

-- Mid-line narrowing: Backspace/C-d/C-a/C-e/C-k/C-S-backspace
H.set_text("aaa(bbb)ccc", 0)
narrow_range(4, 7) -- "bbb"
H.keys("M-< C-a")
H.eq(H.point(), 4, "mid-line C-a clamped to lo")
H.keys("M-> C-e")
H.eq(H.point(), 7, "mid-line C-e clamped to hi")
H.keys("M-< backspace")
H.eq(H.text(), "aaa(bbb)ccc", "mid-line backspace at lo")
H.keys("M-> C-d")
H.eq(H.text(), "aaa(bbb)ccc", "mid-line C-d at hi")
H.keys("M-< C-k")
H.eq(H.text(), "aaa()ccc", "mid-line C-k stops at hi")
lo, hi = narrow.bounds(H.buf())
H.eq(lo, 4, "lo preserved after kill to hi")
H.eq(hi, 4, "hi collapsed to lo after kill to hi")
H.keys("C-x n w")

-- Pair straddling narrow boundary must not delete outside pair char
H.set_text("xx()yy", 0)
narrow_range(3, 3) -- between '(' and ')'
H.keys("backspace")
H.eq(H.text(), "xx()yy", "delete_pair blocked at narrow boundary")
H.keys("C-d")
H.eq(H.text(), "xx()yy", "C-d blocked on empty narrowed region")
-- Typing inside empty narrowed region expands it
H.type("Z")
lo, hi = narrow.bounds(H.buf())
H.eq(lo, 3)
H.eq(hi, 4)
H.eq(H.text(), "xx(Z)yy")
H.keys("C-x n w")

---------------------------------------------------------------------------
-- 4. Editing inside narrowed region expands bounds cleanly
---------------------------------------------------------------------------
H.set_text("PRE|body|POST", 0)
narrow_range(4, 8) -- "body"
H.keys("M-<")
H.type("1") -- insert at start: stays INSIDE
lo, hi = narrow.bounds(H.buf())
H.eq(lo, 4, "insert at lo keeps lo")
H.eq(hi, 9, "insert at lo expands hi")
H.keys("M->")
H.type("2") -- insert at finish: expands region
lo, hi = narrow.bounds(H.buf())
H.eq(lo, 4, "insert at hi keeps lo")
H.eq(hi, 10, "insert at hi expands hi")
H.eq(H.buf():read(lo, hi - lo), "1body2")
H.eq(H.text(), "PRE|1body2|POST")
H.keys("C-x n w")

-- kill_whole_line on a mid-line narrowed range only kills inside [lo, hi]
H.set_text("HEAD\n123456\nTAIL", 0)
narrow_range(7, 10) -- "345"
H.keys("C-S-backspace")
H.eq(H.text(), "HEAD\n126\nTAIL", "kill_whole_line clamped to narrow bounds")
H.keys("C-x n w")

---------------------------------------------------------------------------
-- 5. isearch (C-s / C-r, wrap, pattern) restricted to narrowed region
---------------------------------------------------------------------------
H.set_text(sample, 0)
narrow_range(nlo, nhi)
local ev = window.current().view
H.keys("M-< C-s")
H.type("foo")
local mb = H.minibuffer()
H.ok(mb:find("[1/2]", 1, true), "isearch count only counts inside narrow: " .. tostring(mb))
local m1 = ev:point()
H.ok(m1 >= nlo and m1 <= nhi, "first match inside narrow: " .. tostring(m1))
H.keys("C-s")
local m2 = ev:point()
H.ok(m2 > m1 and m2 <= nhi, "second match inside narrow: " .. tostring(m2))
H.keys("C-s") -- fails at end (ignores "AFTER foo")
H.ok(H.minibuffer():find("Failing", 1, true), "fails instead of matching AFTER: " .. H.minibuffer())
H.keys("C-s") -- wraps back to first match inside narrow (ignores "BEFORE foo")
H.ok(H.minibuffer():find("Wrapped", 1, true), "wraps inside narrow: " .. H.minibuffer())
H.eq(ev:point(), m1, "wrapped back to first match inside narrow")
H.keys("enter")

-- Backward isearch ignores "BEFORE foo" and wraps to m2
H.keys("M-> C-r")
H.type("foo")
H.eq(ev:point(), m2 - 3, "backward match 2")
H.keys("C-r")
H.eq(ev:point(), m1 - 3, "backward match 1")
H.keys("C-r")
H.ok(H.minibuffer():find("Failing", 1, true), "backward fails instead of matching BEFORE")
H.keys("C-r")
H.ok(H.minibuffer():find("Wrapped", 1, true), "backward wraps inside narrow")
H.eq(ev:point(), m2 - 3, "backward wrapped to last match inside narrow")
H.keys("enter")

-- Search for text that only exists outside narrow must fail
H.keys("M-< C-s")
H.type("BEFORE")
H.ok(H.minibuffer():find("Failing", 1, true), "BEFORE not found inside narrow")
H.keys("C-g")

-- Pattern isearch respects narrow bounds too
H.keys("M-< C-M-s")
H.type("f%a+")
H.ok(H.minibuffer():find("[1/2]", 1, true), "pattern isearch counts only inside narrow: " .. H.minibuffer())
H.keys("C-g")

---------------------------------------------------------------------------
-- 6. query-replace (M-% and C-M-%) restricted to narrowed region
---------------------------------------------------------------------------
H.keys("M-< M-%")
H.type("foo")
H.keys("enter")
H.type("QUX")
H.keys("enter")
H.type("!")
H.eq(H.echo(), "Replaced 2 occurrences", "query-replace only replaced inside narrow")
local after_qr = H.text()
H.ok(after_qr:find("BEFORE foo", 1, true), "BEFORE foo untouched")
H.ok(after_qr:find("AFTER foo", 1, true), "AFTER foo untouched")
H.ok(after_qr:find("mid alpha QUX", 1, true), "first inside replaced")
H.ok(after_qr:find("mid gamma QUX", 1, true), "second inside replaced")

-- Pattern query-replace respects narrow bounds
H.keys("M-< C-M-%")
H.type("QUX")
H.keys("enter")
H.type("BAR")
H.keys("enter")
H.type("!")
H.eq(H.echo(), "Replaced 2 occurrences", "pattern query-replace only inside narrow")
H.ok(H.text():find("BEFORE foo", 1, true), "BEFORE foo untouched after pattern qr")
H.ok(H.text():find("AFTER foo", 1, true), "AFTER foo untouched after pattern qr")

---------------------------------------------------------------------------
-- 7. Saving writes the ENTIRE buffer (including outside text)
---------------------------------------------------------------------------
local tmp = "build/narrow_test_tmp"
os.execute("rm -rf " .. tmp .. " && mkdir -p " .. tmp)
local path = tmp .. "/note.txt"
local full_orig = "HEAD  \nmid foo  \nTAIL  "
H.set_text(full_orig, 0)
H.buf():set_path(path)
narrow_range(7, 16) -- "mid foo  "
H.keys("M-<")
H.type(">") -- edit inside narrowed region
local expected_full = "HEAD  \n>mid foo  \nTAIL  "

local prev_trim = config.trim_trailing_whitespace
local prev_nl = config.ensure_final_newline
config.trim_trailing_whitespace = false
config.ensure_final_newline = false
H.keys("C-x C-s")
local f = assert(io.open(path, "rb"))
local on_disk = f:read("*a")
f:close()
H.eq(on_disk, expected_full, "save wrote entire buffer including outside text")
H.eq(narrow.active(H.buf()), true, "still narrowed after save")

-- Save with trim_trailing_whitespace + ensure_final_newline keeps narrowing valid
config.trim_trailing_whitespace = true
config.ensure_final_newline = true
edit.insert(H.buf(), H.point(), " ")
H.keys("C-x C-s")
f = assert(io.open(path, "rb"))
on_disk = f:read("*a")
f:close()
config.trim_trailing_whitespace = prev_trim
config.ensure_final_newline = prev_nl
H.ok(on_disk:match("^HEAD\n> mid foo\nTAIL\n$"), "trimmed & final newline full save: " .. string.format("%q", on_disk))
H.eq(narrow.active(H.buf()), true, "still narrowed after before_save hooks")
lo, hi = narrow.bounds(H.buf())
H.ok(lo >= 0 and hi <= H.buf():len() and lo <= hi, "narrow bounds valid after before_save hooks")

-- Revert / buf:load widens cleanly
H.buf():load(path)
H.eq(narrow.active(H.buf()), false, "load widens narrowed buffer")
H.ok(not mode_right():find("Narrow", 1, true), "Narrow hidden after load")

---------------------------------------------------------------------------
-- 8. Widen restores full buffer visibility and motion
---------------------------------------------------------------------------
H.set_text(sample, 0)
narrow_range(nlo, nhi)
H.ok(mode_right():find("Narrow", 1, true), "Narrow shown")
H.keys("C-x n w")
H.eq(narrow.active(H.buf()), false, "narrow inactive after C-x n w")
H.ok(not mode_right():find("Narrow", 1, true), "Narrow hidden after C-x n w")
H.keys("M-<")
H.eq(H.point(), 0, "M-< goes to 0 after widen")
H.keys("M->")
H.eq(H.point(), #sample, "M-> goes to len after widen")
H.view():sync()
vr = core.ui.visible_range(H.view().id)
H.eq(vr.first_byte, 0, "C3 visible_range widened to start")

---------------------------------------------------------------------------
-- 9. Re-narrow, buffer switching, and inactive mark
---------------------------------------------------------------------------
narrow_range(nlo, nhi)
-- Narrow to smaller sub-region inside existing narrow
narrow_range(nlo + 4, nlo + 9)
lo, hi = narrow.bounds(H.buf())
H.eq(lo, nlo + 4)
H.eq(hi, nlo + 9)

-- Switching to another buffer clears C3 narrowing on the view, switching back restores it
local other = buffer.new("*other*")
edit.insert(other, 0, "other buffer content line1\nline2\nline3")
local v = H.view()
local orig_buf = H.buf()
v:set_buffer(other)
buffer.set_current(other)
v:sync()
H.eq(narrow.active(other), false)
H.ok(not mode_right():find("Narrow", 1, true), "other buffer not narrowed")
v:set_buffer(orig_buf)
buffer.set_current(orig_buf)
v:sync()
H.eq(narrow.active(orig_buf), true)
H.ok(mode_right():find("Narrow", 1, true), "returning to narrowed buffer restores Narrow")
H.ok(v:point() >= lo and v:point() <= hi, "point clamped when returning to narrowed buffer")

H.keys("C-x n w")
H.eq(narrow.active(orig_buf), false)

-- Inactive mark (mark was set earlier, then deactivated with C-g) still works for C-x n n
H.keys("M-<")
H.keys("C-space C-f C-f C-f C-f C-g")
H.keys("C-x n n")
H.eq(narrow.active(orig_buf), true, "narrow_to_region uses raw_mark when _mark_ever_set")
lo, hi = narrow.bounds(orig_buf)
H.eq(lo, 0)
H.eq(hi, 4)
H.keys("C-x n w")

buffer.kill(other)
os.execute("rm -rf " .. tmp)
