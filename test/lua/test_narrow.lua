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
H.keys("C-x n w")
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
narrow.widen(H.buf())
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
narrow.widen(H.buf())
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
narrow.widen(H.buf())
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

---------------------------------------------------------------------------
-- 10. H1 central edit guard, undo/redo enforcement, save/revert, clamps
---------------------------------------------------------------------------
do
  local undo = require "undo"
  local commands = require "commands"
  local modes = require "modes"
  local fold = require "fold"
  local vars = require "vars"
  local b = H.buf()
  local v = H.view()

  -- edit.insert / delete / replace refuse outside narrow; replace does not partially delete.
  H.set_text("HIDDEN1\nVISIBLE\nHIDDEN2\n", 0)
  narrow_range(8, 15) -- "VISIBLE"
  local ok = pcall(edit.insert, b, 2, "X")
  H.eq(ok, false, "edit.insert before lo refused")
  ok = pcall(edit.insert, b, 16, "X")
  H.eq(ok, false, "edit.insert after hi refused")
  ok = pcall(edit.delete, b, 6, 10)
  H.eq(ok, false, "edit.delete straddling lo refused")
  ok = pcall(edit.delete, b, 12, 18)
  H.eq(ok, false, "edit.delete straddling hi refused")
  ok = pcall(edit.replace, b, 12, 18, "ZZZ")
  H.eq(ok, false, "edit.replace straddling hi refused")
  H.eq(H.text(), "HIDDEN1\nVISIBLE\nHIDDEN2\n", "refused edits leave text intact")

  -- opts.undo == false does NOT bypass narrowing; allow_outside_narrow DOES.
  ok = pcall(edit.insert, b, 2, "X", { undo = false })
  H.eq(ok, false, "opts.undo == false must not bypass narrowing")
  edit.insert(b, 0, "!", { allow_outside_narrow = true })
  H.eq(b:read(0, 1), "!", "allow_outside_narrow bypasses narrowing")
  edit.delete(b, 0, 1, { allow_outside_narrow = true })
  H.eq(H.text(), "HIDDEN1\nVISIBLE\nHIDDEN2\n", "restored with allow_outside_narrow")
  narrow.widen(b)

  -- Undo/redo of change outside narrow refused without mutating text/bounds/stack.
  H.set_text("hidden line\nvisible line\n", 0)
  H.keys("C-d C-d C-d") -- delete "hid"
  narrow_range(b:len() - 13, b:len())
  local before = b:text()
  local blo, bhi = narrow.bounds(b)
  H.keys("C-/")
  H.eq(b:text(), before, "undo outside narrow leaves text untouched")
  local alo, ahi = narrow.bounds(b)
  H.eq(alo, blo, "undo outside narrow keeps lo")
  H.eq(ahi, bhi, "undo outside narrow keeps hi")
  H.ok(H.echo():find("outside", 1, true), "undo outside narrow explains refusal: " .. H.echo())
  H.keys("C-?")
  H.eq(b:text(), before, "redo outside narrow leaves text untouched")
  narrow.widen(b)
  H.keys("C-/")
  H.eq(b:text(), "hidden line\nvisible line\n", "undo stack intact after widening")

  -- misc.lua B2: narrow, delete all narrowed text, type, undo twice.
  H.set_text("AAA\nBBB\nCCC\n", 0)
  narrow_range(4, 8)
  v:set_point(4)
  H.keys("C-x h C-w")
  H.type("zz")
  H.keys("C-/")
  H.keys("C-/")
  H.eq(b:text(), "AAA\nBBB\nCCC\n", "B2: narrowed delete+type+undo restores text")
  alo, ahi = narrow.bounds(b)
  H.eq(alo, 4, "B2: lo preserved")
  H.eq(ahi, 8, "B2: hi restored")
  narrow.widen(b)

  -- Second window: mark clamped on narrow and scroll_line adjusted (not stuck on 1 line).
  local lines = {}
  for i = 1, 40 do lines[i] = "line " .. i end
  H.set_text(table.concat(lines, "\n") .. "\n", 0)
  H.keys("C-x 2 C-x o")
  local other_win = window.current()
  local other_v = other_win.view
  other_v:set_point(0)
  other_v:set_mark(b:len(), true)
  other_v.scroll_line = 20
  H.keys("C-x o")
  local s2, e2 = b:line_to_byte(15), b:line_to_byte(21)
  narrow.narrow(b, s2, e2)
  local osel_s, osel_e = other_v:selection()
  H.ok(other_v:point() >= s2 and other_v:point() <= e2, "other window point clamped")
  H.ok(not osel_s or (osel_s >= s2 and osel_e <= e2), "other window selection clamped")
  H.eq(other_v.scroll_line, 15, "other window scroll adjusted to show full narrowed region")
  narrow.widen(b)
  H.keys("C-x 1")

  -- eval_buffer only evaluates accessible portion while narrowed.
  _G._NARROW_TEST_H, _G._NARROW_TEST_V = 0, 0
  H.set_text("_G._NARROW_TEST_H = 1\n_G._NARROW_TEST_V = 1\n", 0)
  modes.set_major(b, "lua-mode")
  narrow_range(22, b:len())
  commands.run("eval_buffer")
  H.eq(_G._NARROW_TEST_H, 0, "eval_buffer did not evaluate hidden prefix")
  H.eq(_G._NARROW_TEST_V, 1, "eval_buffer evaluated visible portion")
  _G._NARROW_TEST_H, _G._NARROW_TEST_V = nil, nil
  narrow.widen(b)

  -- occur only searches within narrowed region.
  H.set_text("needle hidden\nvisible needle\nneedle tail\n", 0)
  narrow_range(14, 29)
  v:set_point(14)
  H.keys("M-s o")
  H.type("needle")
  H.keys("enter")
  local ob = buffer.get("*Occur*")
  H.ok(ob ~= nil, "*Occur* created")
  H.ok(not ob:text():find("hidden", 1, true), "occur skipped hidden prefix")
  H.ok(not ob:text():find("tail", 1, true), "occur skipped hidden suffix")
  H.ok(ob:text():find("visible needle", 1, true), "occur found visible match")
  H.keys("C-x 1")
  window.set_buffer(window.current(), b)
  buffer.set_current(b)
  v = H.view()
  narrow.widen(b)

  -- Jumps to hidden position say so.
  H.set_text("(\nvisible )\n", 0)
  narrow_range(2, 12)
  v:set_point(10)
  commands.run("matching_bracket")
  H.ok(v:point() >= 2 and v:point() <= 12, "matching_bracket clamped inside narrow")
  H.ok(H.echo():find("outside", 1, true), "matching_bracket echoes outside narrow: " .. H.echo())
  narrow.widen(b)

  -- isearch C-g restores folds opened during search; enter leaves them open.
  H.set_text("top {\n  needle_inside\n}\nbottom\n", 0)
  v:set_point(0)
  fold.close(v, 0, 2)
  fold.sync(v)
  H.eq(#fold.ranges(v), 1, "fold initially closed")
  H.keys("M-> C-r")
  H.type("needle_inside")
  H.eq(#fold.ranges(v), 0, "isearch opened fold to show match")
  H.keys("C-g")
  H.eq(#fold.ranges(v), 1, "isearch C-g re-closed opened fold")
  -- Accepting with enter leaves the fold open.
  H.keys("M-> C-r")
  H.type("needle_inside")
  H.keys("enter")
  H.eq(#fold.ranges(v), 0, "isearch enter leaves opened fold open")
  fold.open_all(v)

  -- rect.lua respects buffer-local tab_width.
  H.set_text("\tabc\n\tdef\n", 0)
  vars.set("tab_width", 4, b)
  v:set_mark(1, true) -- col 4
  v:set_point(6)      -- line 1 col 4
  commands.run("kill_rectangle")
  -- Extract with tab_width=4: mark at col 4, point at line 1 col 4 -> width 0.
  H.eq(b:text(), "\tabc\n\tdef\n", "rect respects buffer-local tab_width")
  vars.set("tab_width", nil, b)

  -- Item 4: self-rebuilding special buffers refresh cleanly even while narrowed.
  -- *Help*
  commands.run("describe_function"); H.type("widen"); H.keys("enter")
  local hb = buffer.get("*Help*")
  H.ok(hb ~= nil, "*Help* created")
  narrow.narrow(hb, 0, math.min(4, hb:len()))
  commands.run("describe_function"); H.type("forward_char"); H.keys("enter")
  H.eq(narrow.active(hb), false, "*Help* widened on rebuild")
  H.ok(hb:text():find("forward_char", 1, true) ~= nil, "*Help* rebuilt while narrowed")
  H.keys("C-x 1")
  window.set_buffer(window.current(), b); buffer.set_current(b)

  -- *Occur*
  H.set_text("alpha one\nbeta two\n", 0)
  H.keys("M-s o"); H.type("alpha"); H.keys("enter")
  local ob2 = buffer.get("*Occur*")
  narrow.narrow(ob2, 0, math.min(3, ob2:len()))
  H.keys("C-x 1")
  window.set_buffer(window.current(), b); buffer.set_current(b)
  H.keys("M-s o"); H.type("beta"); H.keys("enter")
  H.eq(narrow.active(ob2), false, "*Occur* widened on rebuild")
  H.ok(ob2:text():find("beta two", 1, true) ~= nil, "*Occur* rebuilt while narrowed")
  H.keys("C-x 1")
  window.set_buffer(window.current(), b); buffer.set_current(b)

  -- *Buffer List*
  commands.run("list_buffers")
  local bl = buffer.get("*Buffer List*")
  H.ok(bl ~= nil, "*Buffer List* created")
  narrow.narrow(bl, 0, math.min(5, bl:len()))
  commands.run("list_buffers")
  H.eq(narrow.active(bl), false, "*Buffer List* widened on rebuild")
  H.ok(bl:len() > 20, "*Buffer List* rebuilt while narrowed")
  H.keys("C-x 1")
  window.set_buffer(window.current(), b); buffer.set_current(b)

  -- Dired refresh (`g`) while narrowed
  local ddir = "/tmp/cub_test_dired_narrow"
  os.execute("rm -rf " .. ddir .. " && mkdir -p " .. ddir .. " && touch " .. ddir .. "/a " .. ddir .. "/b")
  commands.run("dired"); H.keys("C-a C-k"); H.type(ddir .. "/"); H.keys("enter")
  local db = H.buf()
  narrow.narrow(db, 0, math.min(5, db:len()))
  os.execute("touch " .. ddir .. "/c")
  H.keys("g")
  H.eq(narrow.active(db), false, "Dired widened on refresh")
  H.ok(db:text():find(" c", 1, true) ~= nil, "Dired refresh shows newly created file")
  buffer.kill(db)
  os.execute("rm -rf " .. ddir)
  window.set_buffer(window.current(), b); buffer.set_current(b)

  -- LOW 3: comment_dwim works at the very end of a narrowed region (trailing newline and mid-line).
  local orig_mode = b.major_mode
  modes.set_major(b, "lua-mode")
  H.set_text("hidden one\nvisible a\nvisible b\nhidden two\n", 0)
  narrow.narrow(b, 11, 31) -- "visible a\nvisible b\n"
  H.view():set_point(31)
  commands.run("comment_dwim")
  H.eq(b:text(), "hidden one\nvisible a\nvisible b\n-- hidden two\n",
    "comment_dwim works at very end of narrowed region without touching hidden text")
  local nlo3, nhi3 = narrow.bounds(b)
  H.eq(nlo3, 11, "comment_dwim preserves narrow lo")
  H.eq(nhi3, 34, "comment_dwim expands narrow hi over inserted comment")
  narrow.widen(b)

  H.set_text("hidden one\nvisible a\nhidden two\n", 0)
  narrow.narrow(b, 11, 18) -- "visible"
  H.view():set_point(18)
  commands.run("comment_dwim")
  H.ok(b:text():sub(1, 11) == "hidden one\n" and b:text():sub(-14) == " a\nhidden two\n",
    "comment_dwim at mid-line narrow end preserves hidden prefix/suffix")
  H.ok(b:text():find("-- ", 12, true) ~= nil, "comment_dwim inserted comment at mid-line narrow end")
  narrow.widen(b)
  modes.set_major(b, orig_mode or "fundamental-mode")

  -- LOW 4: trim-on-save while narrowed lets C-/ still undo user's own earlier typing.
  local spath = "/tmp/cub_test_narrow_trim_undo.txt"
  local sf = io.open(spath, "w"); sf:write("a  \nbb\nc   "); sf:close()
  commands.run("open_file"); H.keys("C-a C-k"); H.type(spath); H.keys("enter")
  local sb = H.buf()
  vars.set("trim_trailing_whitespace", true, sb)
  vars.set("ensure_final_newline", true, sb)
  narrow.narrow(sb, 4, 6) -- "bb"
  H.view():set_point(4)
  H.type("z")
  H.keys("C-x C-s")
  H.eq(sb:text(), "a\nzbb\nc\n", "save trimmed hidden lines and added final newline")
  H.eq(sb:is_dirty(), false, "buffer clean right after save")
  H.keys("C-/")
  H.eq(sb:text(), "a\nbb\nc\n", "C-/ after trim-on-save undoes user's typing while keeping hidden trims")
  H.eq(H.echo(), "Undo", "C-/ echoed Undo cleanly")
  H.keys("C-?")
  H.eq(sb:text(), "a\nzbb\nc\n", "C-? redoes user's typing cleanly")
  buffer.kill(sb)
  os.remove(spath)
  window.set_buffer(window.current(), b); buffer.set_current(b)

  -- LOW 5: refused occur-apply and refused middle click show clean error without lua/...:NNN: prefix.
  local echo = require "echo"
  H.set_text("aa one\naa two\naa three\n", 0)
  H.keys("M-s o"); H.type("aa"); H.keys("enter")
  local ocb = buffer.get("*Occur*")
  H.keys("e")
  local p_at = ocb:text():find(":aa", 1, true)
  H.view():set_point(p_at); H.type("X")
  narrow.narrow(b, 7, 14) -- only "aa two\n" is visible, line 1 ("aa one") is outside
  echo.last = nil
  H.keys("C-c C-c")
  H.eq(b:text(), "aa one\naa two\naa three\n", "refused occur-apply leaves source untouched")
  H.eq(echo.last, "Text is outside the narrowed part", "occur-apply error has no raw file:line prefix")
  H.keys("C-c C-k")
  H.keys("C-x 1")
  window.set_buffer(window.current(), b); buffer.set_current(b)
  narrow.widen(b)

  H.set_text("hidden one\nvisible a\nhidden two\n", 0)
  narrow.narrow(b, 11, 21)
  core.sys.primary_set("PASTED")
  echo.last = nil
  commands.run("mouse_yank_primary", H.view(), 0)
  H.eq(b:text(), "hidden one\nvisible a\nhidden two\n", "refused middle click leaves text untouched")
  H.eq(echo.last, "Text is outside the narrowed part", "middle click error has no raw file:line prefix")
  narrow.widen(b)

  -- LOW 6: new messages continue to be logged while *Messages* is narrowed.
  echo.show("msg-before-narrow")
  local mb = buffer.get("*Messages*")
  H.ok(mb ~= nil, "*Messages* exists")
  narrow.narrow(mb, 0, math.min(5, mb:len()))
  echo.show("msg-during-narrow-xyz")
  H.ok(mb:text():find("msg-during-narrow-xyz", 1, true) ~= nil,
    "new messages logged even while *Messages* is narrowed")
  H.eq(narrow.active(mb), true, "*Messages* stays narrowed while logging")
  narrow.widen(mb)

  -- LOW 7: auto-revert rewriting across narrow bounds widens the buffer cleanly.
  local avpath = "/tmp/cub_test_narrow_autorevert.txt"
  local function wfile(p, s) local f = io.open(p, "w"); f:write(s); f:close() end
  wfile(avpath, "hidden one\nvisible a\nvisible b\nhidden two\n")
  commands.run("open_file"); H.keys("C-a C-k"); H.type(avpath); H.keys("enter")
  local avb = H.buf()
  narrow.narrow(avb, 11, 31)
  -- External edit strictly after narrow end keeps narrow intact.
  wfile(avpath, "hidden one\nvisible a\nvisible b\nhidden two\nextra\n")
  require("autorevert").check_all()
  H.eq(narrow.active(avb), true, "autorevert outside bounds keeps narrow active")
  local alo2, ahi2 = narrow.bounds(avb)
  H.eq(alo2, 11, "autorevert after hi keeps lo")
  H.eq(ahi2, 31, "autorevert after hi keeps hi")
  -- External edit crossing narrow bounds widens cleanly (no stuck Narrow with start=0).
  wfile(avpath, "HIDDEN changed\nvisible a\nvisible b\nhidden two\nmore\n")
  require("autorevert").check_all()
  H.eq(narrow.active(avb), false, "autorevert across bounds widens buffer")
  buffer.kill(avb)
  os.remove(avpath)
  window.set_buffer(window.current(), b); buffer.set_current(b)
end

-- Killing a buffer that a window shows moves the window off it without a hook error.
do
  local echo = require "echo"
  local victim = buffer.new("victim")
  window.set_buffer(window.current(), victim)
  H.keys("C-f")
  echo.show("")
  buffer.kill(victim)
  H.eq(echo.last, "", "kill of a shown buffer")
end
