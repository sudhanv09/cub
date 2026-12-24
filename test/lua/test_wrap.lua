local H = dofile("test/lua/helpers.lua")
local core = require "core"
local buffer = require "buffer"
local view = require "view"
local modes = require "modes"
local vars = require "vars"
local hooks = require "hooks"
local commands = require "commands"
local decor = require "decor"
local edit = require "edit"

local function mx(cmd)
  H.keys("M-x")
  H.type(cmd)
  H.keys("enter")
end

local function check_visual_row_motion()
  local buf, v = H.buf(), H.view()
  local char_w = core.ui.metrics().char_w
  local tw = core.ui.text_width(v.id)
  local cols = math.max(12, math.floor(tw / math.max(1, char_w)))

  -- Build a single logical line with words spanning 4+ visual rows.
  local words = {}
  local word = "abcdefgh" -- 8 chars
  local needed = math.ceil(cols * 4.5 / (#word + 1)) + 4
  for _ = 1, needed do words[#words + 1] = word end
  local long_line = table.concat(words, " ")
  H.set_text(long_line .. "\nsecond short line\nthird line", 0)

  -- Off by default on *scratch* / non-markdown buffers.
  H.ok(not modes.is_minor_enabled(buf, "visual-line-mode"), "wrap off by default on *scratch*")
  H.eq(v.wrap, false, "v.wrap initially false")

  -- Turning wrap on resets scroll_x and enables mode + lighter.
  v.scroll_x = 40
  mx("visual_line_mode")
  H.ok(modes.is_minor_enabled(buf, "visual-line-mode"), "M-x visual_line_mode turns on")
  H.eq(v.wrap, true, "v.wrap true when enabled")
  H.eq(v.scroll_x, 0, "scroll_x reset when turning wrap on")
  H.ok(modes.mode_line(buf):find("Wrap", 1, true), "Wrap lighter in mode line")

  v:sync()
  local s0, e0 = core.ui.visual_line_bounds(v.id, 0)
  H.ok(e0 < #long_line, "first line actually wraps: e0=" .. e0 .. " len=" .. #long_line)
  H.eq(s0, 0, "row 0 starts at 0")

  -- C-n moves to next visual row inside the SAME logical line (line 0).
  H.keys("C-n")
  local p1 = H.point()
  H.ok(p1 > e0, "C-n moved past row 0 end")
  H.eq(buf:byte_to_line(p1), 0, "C-n stayed on logical line 0")
  local s1, e1 = core.ui.visual_line_bounds(v.id, p1)
  H.ok(s1 > 0 and e1 < #long_line, "row 1 is middle visual row of line 0")

  -- C-p moves back to row 0.
  H.keys("C-p")
  H.eq(H.point(), 0, "C-p returned to start of row 0")

  -- goal_x is preserved across multiple C-n steps.
  v:set_point(math.min(6, e0))
  H.keys("C-n")
  local gx = v.goal_x
  H.ok(gx ~= nil and gx > 0, "goal_x recorded on first C-n")
  local p_row1 = H.point()
  H.keys("C-n")
  H.eq(v.goal_x, gx, "goal_x preserved on second C-n")
  H.ok(H.point() > p_row1, "second C-n moved further down")
  H.eq(buf:byte_to_line(H.point()), 0, "still inside logical line 0")

  -- C-a / C-e / home / end land at visual row boundaries.
  H.keys("C-a")
  local rs, re = core.ui.visual_line_bounds(v.id, H.point())
  H.eq(H.point(), rs, "C-a lands at visual row start")
  H.eq(v.goal_x, nil, "C-a clears goal_x")
  H.keys("C-e")
  H.eq(H.point(), re, "C-e lands at visual row end")
  H.keys("home")
  H.eq(H.point(), rs, "home lands at visual row start")
  H.keys("end")
  H.eq(H.point(), re, "end lands at visual row end")

  -- Shift-arrow visual selection extension.
  H.keys("home")
  local start_sel = H.point()
  H.keys("S-end")
  local sa, sb = H.selection()
  H.eq(sa, start_sel, "S-end starts selection at visual row start")
  H.eq(sb, re, "S-end extends to visual row end")
  H.keys("S-down")
  local sa2, sb2 = H.selection()
  H.eq(sa2, start_sel, "S-down keeps anchor")
  H.ok(sb2 > re, "S-down extends past current visual row")
  H.keys("S-up")
  local _, sb3 = H.selection()
  H.eq(sb3, re, "S-up shrinks selection back up one visual row")

  -- Long-word splitting (no spaces).
  local giant_word = string.rep("x", cols * 3)
  H.set_text(giant_word, 0)
  v:sync()
  local ws0, we0 = core.ui.visual_line_bounds(v.id, 0)
  H.ok(we0 < #giant_word, "long word splits across visual rows")
  H.keys("C-n")
  local wp1 = H.point()
  H.ok(wp1 > we0, "C-n steps into split continuation row")
  H.keys("C-a")
  H.eq(H.point(), core.ui.visual_line_bounds(v.id, wp1), "C-a at split row start")
  H.keys("C-p")
  H.eq(H.point(), ws0, "C-p returns to first split row")

  -- C-k kills only the visual row, and consecutive C-k appends in kill ring.
  H.set_text(long_line .. "\ntail", 0)
  v:sync()
  local _, ke0 = core.ui.visual_line_bounds(v.id, 0)
  local expected_first = buf:read(0, ke0)
  local expected_rest_start = ke0
  local _, ke1_after = (function()
    H.keys("C-k")
    local rem = buf:text()
    H.eq(rem, (long_line .. "\ntail"):sub(expected_rest_start + 1), "first C-k kills only visual row 0")
    v:sync()
    local _, ke_next = core.ui.visual_line_bounds(v.id, 0)
    return 0, ke_next
  end)()
  local expected_second = buf:read(0, ke1_after)
  H.keys("C-k")
  local after_two = buf:text()
  H.ok(#after_two > 0 and after_two:find("tail", 1, true), "tail still intact after two visual row kills")
  -- Yank appended kill ring entry and verify it equals expected_first .. expected_second.
  H.set_text("", 0)
  H.keys("C-y")
  H.eq(H.text(), expected_first .. expected_second, "consecutive C-k appends in kill ring")

  -- C-k on last visual row with only whitespace remaining kills through newline.
  H.set_text("hello   \nworld", 5)
  v:sync()
  H.keys("C-k")
  H.eq(H.text(), "helloworld", "C-k with trailing whitespace kills through newline")

  -- C-k at visual row end on logical line kills the newline.
  H.set_text("one\ntwo", 3)
  v:sync()
  H.keys("C-k")
  H.eq(H.text(), "onetwo", "C-k at EOL kills newline")

  -- Numeric prefix: C-u 2 C-k kills 2 visual rows; C-u 0 C-k kills back to visual row start.
  H.set_text("aa\nbb\ncc\ndd", 0)
  v:sync()
  H.keys("C-u"); H.type("2"); H.keys("C-k")
  H.eq(H.text(), "cc\ndd", "C-u 2 C-k kills 2 visual rows")
  v:set_point(4)
  H.keys("C-u"); H.type("0"); H.keys("C-k")
  H.eq(H.text(), "cc\nd", "C-u 0 C-k kills back to visual row start")

  -- Turning wrap off resets scroll_row_byte and sets v.wrap = false.
  v.scroll_row_byte = 12
  mx("visual_line_mode")
  H.ok(not modes.is_minor_enabled(buf, "visual-line-mode"), "toggle off disables mode")
  H.eq(v.wrap, false, "v.wrap false when disabled")
  H.eq(v.scroll_row_byte, 0, "scroll_row_byte reset when turning wrap off")
end

local function check_auto_enable()
  local v = H.view()

  -- *Help* auto-enabled via help-mode_hook.
  local b_help = buffer.new("*Help*", { special = true, read_only = true })
  modes.set_major(b_help, "help-mode")
  H.ok(modes.is_minor_enabled(b_help, "visual-line-mode"), "auto-enabled on help-mode")

  -- *Messages* auto-enabled via view_messages / view_buffer_changed.
  commands.run("view_messages")
  local b_msg = buffer.current()
  H.eq(b_msg.name, "*Messages*", "switched to *Messages*")
  H.ok(modes.is_minor_enabled(b_msg, "visual-line-mode"), "auto-enabled on *Messages*")

  -- messages-mode_hook auto-enables.
  local b_msg2 = buffer.new("custom-log")
  modes.set_major(b_msg2, "messages-mode")
  H.ok(modes.is_minor_enabled(b_msg2, "visual-line-mode"), "auto-enabled on messages-mode")

  -- .md and .markdown files auto-enabled via buffer_opened and view_buffer_changed.
  local b_md = buffer.new("README.md", { path = "/tmp/README.md" })
  hooks.run("buffer_opened", b_md)
  H.ok(modes.is_minor_enabled(b_md, "visual-line-mode"), "auto-enabled on .md")

  local b_md2 = buffer.new("notes.markdown")
  v:set_buffer(b_md2)
  buffer.set_current(b_md2)
  H.ok(modes.is_minor_enabled(b_md2, "visual-line-mode"), "auto-enabled on .markdown via view_buffer_changed")

  -- .lua and .c3 files stay OFF.
  local b_lua = buffer.new("foo.lua", { path = "/tmp/foo.lua" })
  hooks.run("buffer_opened", b_lua)
  H.ok(not modes.is_minor_enabled(b_lua, "visual-line-mode"), "off on .lua")

  local b_c3 = buffer.new("bar.c3", { path = "/tmp/bar.c3" })
  hooks.run("buffer_opened", b_c3)
  H.ok(not modes.is_minor_enabled(b_c3, "visual-line-mode"), "off on .c3")

  -- User explicit toggle OFF is respected across hooks and buffer switches.
  v:set_buffer(b_md)
  buffer.set_current(b_md)
  H.ok(modes.is_minor_enabled(b_md, "visual-line-mode"), "md enabled before explicit toggle")
  commands.run("visual_line_mode")
  H.ok(b_md._visual_line_explicit, "explicit flag recorded")
  H.ok(not modes.is_minor_enabled(b_md, "visual-line-mode"), "md disabled after toggle")
  v:set_buffer(b_lua)
  buffer.set_current(b_lua)
  v:set_buffer(b_md)
  buffer.set_current(b_md)
  hooks.run("buffer_opened", b_md)
  hooks.run("text-mode_hook", b_md)
  H.ok(not modes.is_minor_enabled(b_md, "visual-line-mode"), "explicit disable persists across hooks and switches")

  -- Clean up test buffers.
  buffer.kill(b_md)
  buffer.kill(b_md2)
  buffer.kill(b_lua)
  buffer.kill(b_c3)
  buffer.kill(b_msg2)
  buffer.kill(b_help)
end

local function check_decor_visible_range()
  local buf = buffer.new("decor-wrap-test")
  local v = H.view()
  v:set_buffer(buf)
  buffer.set_current(buf)

  local lines = {}
  for i = 0, 149 do lines[#lines + 1] = string.format("line %03d", i) end
  edit.replace(buf, 0, 0, table.concat(lines, "\n"), { undo = false })
  v:set_point(0)
  v.scroll_line = 0
  v.wrap = false

  local real_set_spans = core.ui.set_spans
  local calls = {}
  core.ui.set_spans = function(view_id, arr, n)
    local copy = {}
    for i = 0, n - 1 do
      local s = arr[i]
      copy[#copy + 1] = { start = tonumber(s.start), finish = tonumber(s["end"]), face = s.face, priority = s.priority }
    end
    calls[#calls + 1] = { view = view_id, n = n, spans = copy }
  end
  local function find(spans, start, finish)
    for _, s in ipairs(spans) do
      if s.start == start and s.finish == finish then return s end
    end
  end

  local vis = v:visible_lines()
  local after_fold_line = 102
  H.ok(after_fold_line > vis + 10, "line 102 is well below unfolded viewport")
  local s_top = buf:line_to_byte(1)
  local s_past = buf:line_to_byte(after_fold_line)
  decor.set(buf, "wf", {
    { start = s_top, finish = s_top + 4, face = "match" },
    { start = s_past, finish = s_past + 4, face = "error" },
  })

  -- Unfolded: only line 1 is visible.
  v:push()
  decor.slice_and_push(v)
  local c1 = calls[#calls]
  H.ok(find(c1.spans, s_top, s_top + 4), "top span visible without fold")
  H.eq(find(c1.spans, s_past, s_past + 4), nil, "line 102 not visible without fold")

  -- Push a fold over lines 5..100: line 102 enters visible range and memo invalidates!
  local before_fold = #calls
  core.ui.set_folds(v.id, { { start_line = 5, end_line = 100 } })
  decor.slice_and_push(v)
  H.ok(#calls > before_fold, "fold invalidated decor memo")
  local c2 = calls[#calls]
  H.ok(find(c2.spans, s_top, s_top + 4), "top span still visible with fold")
  H.ok(find(c2.spans, s_past, s_past + 4), "span past fold is now pushed")

  -- Unfold: line 102 leaves visible range again.
  core.ui.set_folds(v.id, {})
  decor.slice_and_push(v)
  local c3 = calls[#calls]
  H.eq(find(c3.spans, s_past, s_past + 4), nil, "span past fold gone after unfolding")

  -- Soft wrap slicing: span on continuation visual row of line 0 appears when scrolled mid-line.
  local char_w = core.ui.metrics().char_w
  local cols = math.max(12, math.floor(core.ui.text_width(v.id) / math.max(1, char_w)))
  local long = string.rep("abcdefgh ", cols)
  edit.replace(buf, 0, buf:len(), long, { undo = false })
  v.wrap = true
  v.scroll_line = 0
  v.scroll_row_byte = 0
  v:push()
  local _, e0 = core.ui.visual_line_bounds(v.id, 0)
  local row2_start = core.ui.visual_move(v.id, 0, 2, 0)
  H.ok(row2_start > e0, "wrapped line has row 2")
  decor.set(buf, "wf", {
    { start = 0, finish = 4, face = "match" },
    { start = row2_start, finish = row2_start + 4, face = "error" },
  })
  v.scroll_row_byte = row2_start
  v:push()
  decor.slice_and_push(v)
  local c4 = calls[#calls]
  H.eq(find(c4.spans, 0, 4), nil, "row 0 span scrolled above wrapped viewport")
  H.ok(find(c4.spans, row2_start, row2_start + 4), "row 2 span visible in wrapped viewport")

  core.ui.set_spans = real_set_spans
  decor.clear(buf, "wf")
  v.wrap = false
  v.scroll_row_byte = 0
  buffer.kill(buf)
end

local function check_visual_paging_and_m6()
  local keymap = require "keymap"
  local bindings = require "bindings"
  local narrow = require "narrow"
  local buf, v = H.buf(), H.view()

  -- M3: C-v / M-v page by visual rows when visual-line-mode is enabled.
  local t = {}
  for i = 1, 100 do t[i] = i .. " " .. string.rep("word ", 200) end
  H.set_text(table.concat(t, "\n"), 0)
  modes.enable_minor(buf, "visual-line-mode")
  v.wrap = true
  v:sync()
  local start_line = buf:byte_to_line(H.point())
  H.eq(start_line, 0, "start at logical line 0")
  H.keys("C-v")
  v:sync()
  local p1 = H.point()
  local vr1 = core.ui.visible_range(v.id)
  H.ok(p1 > 0, "C-v advances point")
  H.ok(buf:byte_to_line(p1) < 10, "C-v pages by visual rows instead of skipping 25+ logical lines")
  H.ok(p1 >= vr1.first_byte and p1 <= vr1.last_byte, "point remains visible after C-v")
  H.keys("C-v")
  v:sync()
  local p2 = H.point()
  local vr2 = core.ui.visible_range(v.id)
  H.ok(p2 > p1, "second C-v advances further")
  H.ok(p2 >= vr2.first_byte and p2 <= vr2.last_byte, "point remains visible after second C-v")
  H.keys("M-v")
  v:sync()
  local p3 = H.point()
  local vr3 = core.ui.visible_range(v.id)
  H.eq(p3, p1, "M-v returns to previous visual page position")
  H.ok(p3 >= vr3.first_byte and p3 <= vr3.last_byte, "point remains visible after M-v")
  H.keys("M-v")
  v:sync()
  H.eq(H.point(), 0, "second M-v returns to start")

  -- M6: CUA preset keeps C-a bound to select_all when visual-line-mode is enabled.
  bindings.apply("cua")
  H.set_text("one two\nthree\n", 3)
  v:sync()
  H.eq(keymap.lookup("C-a"), "select_all", "CUA C-a stays select_all with visual-line-mode")
  H.eq(keymap.lookup("home"), "visual_line_start", "CUA home remaps to visual_line_start")
  H.eq(keymap.lookup("end"), "visual_line_end", "CUA end remaps to visual_line_end")
  H.eq(keymap.lookup("down"), "next_visual_line", "CUA down remaps to next_visual_line")
  H.eq(keymap.lookup("up"), "previous_visual_line", "CUA up remaps to previous_visual_line")
  H.eq(keymap.lookup("pagedown"), "visual_page_down", "CUA pagedown remaps to visual_page_down")
  H.eq(keymap.lookup("pageup"), "visual_page_up", "CUA pageup remaps to visual_page_up")
  H.keys("C-a")
  local sa, sb = H.selection()
  H.eq(sa, 0, "CUA C-a selects from 0")
  H.eq(sb, buf:len(), "CUA C-a selects to end")
  bindings.apply("emacs")
  H.eq(keymap.lookup("C-a"), "visual_line_start", "Emacs C-a remaps to visual_line_start")
  H.eq(keymap.lookup("C-v"), "visual_page_down", "Emacs C-v remaps to visual_page_down")
  H.eq(keymap.lookup("M-v"), "visual_page_up", "Emacs M-v remaps to visual_page_up")

  -- A negative prefix pages the other way by a whole page, also where little text is left ahead.
  do
    local lines = {}
    for i = 1, 300 do lines[i] = "line " .. i end
    H.set_text(table.concat(lines, "\n"), 0)
    local near_end = buf:line_to_byte(296)
    v:set_point(near_end)
    v:sync()
    H.keys("M-v")
    local up = H.point()
    v:set_point(near_end)
    v:sync()
    H.keys("C-u"); H.type("-1"); H.keys("C-v")
    H.eq(H.point(), up, "C-u -1 C-v moves like M-v")
  end

  -- Hard-split word: C-e stays on row's last char (idempotent), C-e C-a stays on row 0,
  -- and C-k removes the full visual row (no single trailing character left).
  H.set_text(string.rep("x", 400), 10)
  v:sync()
  local _, ce_end = core.ui.visual_line_bounds(v.id, 10)
  for i = 1, 4 do
    H.keys("C-e")
    v:sync()
    H.eq(H.point(), ce_end, "repeated C-e #" .. i .. " stays on row 0 last char")
  end
  H.keys("C-a")
  H.eq(H.point(), 0, "C-e C-a on hard-split row returns to row 0 start")

  -- Same for unbroken CJK text (multi-byte UTF-8).
  local cjk = string.rep("漢", 200)
  H.set_text(cjk, 3)
  v:sync()
  local _, cjk_end = core.ui.visual_line_bounds(v.id, 3)
  H.ok(cjk_end > 0 and cjk_end % 3 == 0, "CJK row end is on UTF-8 char boundary")
  H.keys("C-e C-e C-e")
  H.eq(H.point(), cjk_end, "repeated C-e on CJK stays on row 0 last char")
  H.keys("C-a")
  H.eq(H.point(), 0, "C-e C-a on CJK returns to row 0 start")

  -- C-k on hard-split word kills full row from start, or last char from C-e.
  H.set_text(string.rep("x", 400), 0)
  v:push()
  local next_s = core.ui.visual_line_bounds(v.id, core.ui.visual_move(v.id, 0, 1, 0))
  H.keys("C-k")
  H.eq(400 - buf:len(), next_s, "C-k kills full hard-split visual row")
  H.set_text(string.rep("x", 400), 0)
  v:sync()
  H.keys("C-e C-k")
  H.eq(buf:len(), 399, "C-e C-k on hard-split row kills its last char")

  -- LOW 1: long prose line (> 4096 bytes) never splits words at wrap segment boundaries.
  local prose = string.rep("alphabet soup ", 1500)
  H.set_text(prose, 0)
  v:sync()
  local q, mid = 0, 0
  while q < #prose do
    local a = core.ui.visual_line_bounds(v.id, q)
    local d = core.ui.visual_move(v.id, q, 1, 0)
    local b = core.ui.visual_line_bounds(v.id, d)
    if b == a then break end
    if prose:sub(b, b) ~= " " then mid = mid + 1 end
    q = d
  end
  H.eq(mid, 0, "no mid-word breaks across wrap segments on long prose line")

  -- Narrow clamping: kill_visual_line never deletes past narrowed bounds.
  H.set_text("visible alpha\nSECRET\n", 13)
  narrow.narrow(buf, 0, 13)
  v:set_point(13)
  H.keys("C-k")
  H.eq(buf:text(), "visible alpha\nSECRET\n", "C-k at narrow end preserves hidden text")
  narrow.widen(buf)

  H.set_text("above\nvisible\nSECRET 1\nSECRET 2\nSECRET 3\n", 6)
  narrow.narrow(buf, 6, 14)
  v:set_point(6)
  H.keys("C-u"); H.type("3"); H.keys("C-k")
  H.eq(buf:text(), "above\nSECRET 1\nSECRET 2\nSECRET 3\n", "C-u 3 C-k clamps to narrow bounds")
  narrow.widen(buf)

  modes.disable_minor(buf, "visual-line-mode")
  v:sync()
end

check_visual_row_motion()
check_auto_enable()
check_decor_visible_range()
check_visual_paging_and_m6()

-- wrap_at_fill_column: rows of at most fill_column cells in wide windows, the window's width
-- in narrow ones; drawing, bounds and moving agree and the text stays.
do
  local buf, v = H.buf(), view.current()
  local word = "abcd "
  local text = word:rep(60) .. "\nnext\n"
  H.set_text(text, 0)
  vars.set_local(buf, "fill_column", 20)
  local function rows()
    v:sync()
    local ends, pos = {}, 0
    while pos < 300 do
      local s, e = core.ui.visual_line_bounds(v.id, pos)
      H.eq(s, pos, "rows follow each other")
      H.ok(e > s, "a row is never empty")
      ends[#ends + 1] = e - s
      pos = e + 1 -- the space a row breaks at is not part of its bounds
    end
    return ends
  end
  if modes.is_minor_enabled(buf, "visual-line-mode") then modes.disable_minor(buf, "visual-line-mode") end
  mx("toggle_wrap_at_fill_column")
  H.ok(modes.is_minor_enabled(buf, "visual-line-mode"), "turns wrapping on")
  H.eq(#rows(), 15, "four words of five cells on each row")
  H.keys("C-n")
  H.eq(v:point(), 20, "down one row")
  H.keys("C-e C-n")
  H.eq(buf:byte_to_line(v:point()), 0, "still in the line")
  vars.set_local(buf, "fill_column", 40)
  H.eq(#rows(), 8, "follows fill_column")
  vars.set_local(buf, "fill_column", 100000)
  local wide = #rows()
  mx("toggle_wrap_at_fill_column")
  H.eq(#rows(), wide, "a column outside of the window: its edge")
  H.eq(v.wrap_column, 0)
  H.ok(modes.is_minor_enabled(buf, "visual-line-mode"), "still wrapped, at the edge")
  -- A word longer than the column is split; a wide character is not.
  vars.set_local(buf, "fill_column", 5)
  vars.set_local(buf, "wrap_at_fill_column", true)
  H.set_text("abcdefghijkl 日本語", 0)
  v:sync()
  local starts = {}
  for _, pos in ipairs { 0, 4, 5, 10, 13, 16, 19 } do
    starts[#starts + 1] = (core.ui.visual_line_bounds(v.id, pos))
  end
  H.eq(table.concat(starts, " "), "0 0 5 10 13 13 19", "two wide characters fit, the third does not")
  H.eq(buf:text(), "abcdefghijkl 日本語")
  modes.disable_minor(buf, "visual-line-mode")
  v:sync()
  H.eq(v.wrap_column, 0, "nothing without wrapping")
end
