local H = dofile("test/lua/helpers.lua")
local core = require "core"
local window = require "window"
local view = require "view"
local buffer = require "buffer"
local edit = require "edit"
local commands = require "commands"
local VIEW = core.ui.VIEW

local m = core.ui.metrics()
local FW, FH = m.fb_w, m.fb_h - m.echo_h

local function has(flags, f) return bit.band(flags, f) ~= 0 end

-- Lays out and checks the window rects tile the frame (fw x fh) exactly.
local function check_tiles(msg, fw, fh)
  fw, fh = fw or FW, fh or FH
  window.layout()
  local list = window.list()
  local area = 0
  for i, w in ipairs(list) do
    local r = w.rect
    H.ok(r.x >= 0 and r.y >= 0 and r.x + r.w <= fw and r.y + r.h <= fh, msg .. ": inside frame")
    area = area + r.w * r.h
    for j = i + 1, #list do
      local s = list[j].rect
      H.ok(r.x + r.w <= s.x or s.x + s.w <= r.x or r.y + r.h <= s.y or s.y + s.h <= r.y,
        msg .. ": overlap " .. i .. "/" .. j)
    end
  end
  H.eq(area, fw * fh, msg .. ": area")
end

local function lines(n)
  local t = {}
  for i = 1, n do t[i] = "line " .. i end
  return table.concat(t, "\n")
end

-- Single root window
local w0 = window.current()
H.ok(w0 and w0.view == view.current(), "root window shows the current view")
H.eq(#window.list(), 1, "one window")
check_tiles("root")
H.eq(w0.rect.w, FW, "root width"); H.eq(w0.rect.h, FH, "root height")
H.ok(has(w0.rect.flags, VIEW.ACTIVE), "root active")
H.ok(has(w0.rect.flags, VIEW.SHOW_MODE_LINE) and has(w0.rect.flags, VIEW.SHOW_GUTTER), "root chrome")
H.ok(not has(w0.rect.flags, VIEW.DIVIDER_LEFT), "no divider on the left edge")

-- Split below / right / nested
H.set_text(lines(50), 20)
local w1 = window.split("below")
H.ok(window.current() == w0, "split keeps selection")
H.ok(w1.view.buf == w0.view.buf, "same buffer")
H.eq(w1.view:point(), 20, "same point")
H.ok(window.list()[1] == w0 and window.list()[2] == w1, "tree order")
check_tiles("below")
H.eq(w0.rect.h + w1.rect.h, FH, "heights add up")
H.eq(w1.rect.y, w0.rect.h, "lower window starts below")
H.ok(math.abs(w0.rect.h - w1.rect.h) <= 1, "halves")
H.ok(not has(w1.rect.flags, VIEW.ACTIVE), "new window inactive")
local w2 = window.split("right", w1)
check_tiles("nested right")
H.eq(w2.rect.x, w1.rect.w, "right window x")
H.eq(w2.rect.y, w1.rect.y, "right window y")
H.ok(has(w2.rect.flags, VIEW.DIVIDER_LEFT), "divider on inner window")
H.ok(not has(w1.rect.flags, VIEW.DIVIDER_LEFT), "no divider on left window")
H.eq(core.ui.visible_lines(w0.view.id), w0.view:visible_lines(), "rect reached core")

-- Cycling
H.ok(window.next(w0) == w1 and window.next(w1) == w2 and window.next(w2) == w0, "next cycles")
H.ok(window.prev(w0) == w2 and window.prev(w2) == w1, "prev cycles")
window.select(w2)
H.ok(window.current() == w2 and view.current() == w2.view, "select sets current view")
commands.set_prefix_arg(2)
commands.run("other_window")
H.ok(window.current() == w1, "other_window with count 2")
commands.set_prefix_arg(-1)
commands.run("other_window")
H.ok(window.current() == w0, "other_window backwards")
commands.run("other_window")
H.ok(window.current() == w1, "other_window")
window.layout()
H.ok(has(w1.rect.flags, VIEW.ACTIVE) and not has(w0.rect.flags, VIEW.ACTIVE), "ACTIVE follows selection")

-- Delete: neighbour takes the space, selection moves to it
window.select(w2)
window.delete(w2)
H.ok(w2.deleted, "deleted flag")
H.ok(window.current() == w1, "neighbour selected")
H.eq(#window.list(), 2, "two left")
check_tiles("after delete")
H.eq(w1.rect.w, FW, "neighbour takes the width")
commands.run("delete_window")
H.ok(window.current() == w0, "remaining window selected")
check_tiles("after delete 2")
local ok, err = pcall(window.delete)
H.ok(not ok and tostring(err):find("Attempt to delete minibuffer or sole ordinary window", 1, true),
  "sole window error")

-- delete_others
window.split("below"); window.split("right")
H.eq(#window.list(), 3, "three windows")
commands.run("delete_other_windows")
H.eq(#window.list(), 1, "delete_others")
H.ok(window.current() == w0 and w0.parent == nil, "kept window is root")
check_tiles("delete_others")

-- Balance: nested below splits get equal heights
window.split("below")
window.split("below", window.list()[2])
check_tiles("unbalanced")
H.ok(window.list()[1].rect.h > window.list()[2].rect.h + 2, "unbalanced before")
commands.run("balance_windows")
check_tiles("balanced")
local hs = {}
for i, w in ipairs(window.list()) do hs[i] = w.rect.h end
H.ok(math.abs(hs[1] - hs[2]) <= 1 and math.abs(hs[2] - hs[3]) <= 1, "balanced heights")

-- Too small to split
local n = 0
while true do
  local sok, serr = pcall(window.split, "below", window.list()[1])
  if not sok then
    H.eq(serr, "Window too small to split", "too small error without path")
    break
  end
  n = n + 1
  H.ok(n < 50, "splits stop")
end
check_tiles("many windows")
for _, w in ipairs(window.list()) do
  H.ok(w.rect.h >= 2 * m.line_h + m.mode_h, "minimum height kept")
end
window.delete_others(w0)

-- Same buffer in two windows: independent point/scroll, markers follow edits
H.set_text(lines(200), 0)
local buf = H.buf()
local other = window.split("below")
other.view:set_point(buf:line_to_byte(150))
window.sync_all()
H.eq(w0.view:point(), 0, "selected point independent")
H.ok(other.view.scroll_line > 100, "other window scrolled to its point")
H.eq(w0.view.scroll_line, 0, "selected window not scrolled")
local before = other.view:point()
edit.insert(buf, 0, "abc\n")
H.eq(other.view:point(), before + 4, "other window point follows the edit")
H.eq(w0.view:point(), 0, "edit at point keeps point")
window.sync_all()

-- Per-view mode lines
local mbuf = buffer.new("mode-line-test")
window.set_buffer(other, mbuf)
window.sync_all()
H.eq(w0.view.mode_left, "* " .. buf.name, "selected mode line")
H.eq(other.view.mode_left, "  mode-line-test", "other mode line")
H.eq(other.view.mode_right, "Ln %l, Col %c   %p   %L lines   (Fundamental)", "other mode right")
H.ok(H.buf() == buf, "set_buffer on unselected window keeps current buffer")

-- Killing a buffer shown in two windows
window.select(other)
H.ok(buffer.current() == mbuf, "select sets current buffer")
window.split("right")
H.eq(#window.list(), 3, "three windows")
buffer.kill(mbuf)
for _, w in ipairs(window.list()) do
  H.ok(w.view.buf ~= mbuf and w.view.buf.alive, "window switched away from killed buffer")
end
H.ok(buffer.current() == window.current().view.buf, "current buffer is the selected window's")
window.sync_all()
window.delete_others(w0)
H.ok(view.current() == w0.view and H.buf() == buf, "back to the root window")

-- display_buffer: split, reuse, select; quit_window deletes the created window
local help = buffer.new("*Help-test*")
local hw = window.display_buffer(help)
H.eq(#window.list(), 2, "display_buffer split")
H.ok(hw.view.buf == help and window.current() == w0, "shown without selecting")
H.ok(window.display_buffer(help) == hw and #window.list() == 2, "reused")
window.quit_window(hw)
H.ok(hw.deleted and #window.list() == 1, "quit_window deletes the created window")
H.ok(window.current() == w0, "selection kept")
local right = window.display_buffer(help, { split = "right", select = true })
H.ok(window.current() == right and H.buf() == help, "selected right window")
check_tiles("display right")
H.eq(right.rect.x, FW - right.rect.w, "split right")
window.quit_window(nil, { kill = true })
H.ok(not help.alive and #window.list() == 1 and window.current() == w0, "quit + kill")

-- display_buffer with several windows reuses the next one; quit restores its buffer
local lower = window.split("below")
lower.view:set_point(buf:line_to_byte(10))
local help2 = buffer.new("*Help-two*")
local dw = window.display_buffer(help2, { select = true })
H.ok(dw == lower and lower.view.buf == help2, "next window used")
H.ok(window.current() == lower and H.buf() == help2, "selected")
window.quit_window()
H.ok(lower.view.buf == buf, "previous buffer restored")
H.eq(lower.view:point(), buf:line_to_byte(10), "previous point restored")
H.ok(window.current() == w0, "previous selection restored")
H.eq(#window.list(), 2, "window kept")
window.quit_window(lower)
H.ok(lower.view.buf ~= buf, "quit without restore info shows another buffer")
buffer.kill(help2)

-- scroll_other_window
window.set_buffer(lower, buf)
lower.view:set_point(0)
lower.view.scroll_line = 0
window.sync_all()
local vis = lower.view:visible_lines()
commands.run("scroll_other_window")
H.eq(lower.view.scroll_line, vis - 2, "scrolled by a screen minus 2")
local line = buf:byte_to_line(lower.view:point())
H.ok(line >= lower.view.scroll_line and line < lower.view.scroll_line + vis, "point kept visible")
H.eq(w0.view.scroll_line, 0, "selected window untouched")
commands.set_prefix_arg(5)
commands.run("scroll_other_window")
H.eq(lower.view.scroll_line, vis + 3, "numeric prefix scrolls lines")
commands.set_prefix_arg("-")
commands.run("scroll_other_window")
H.eq(lower.view.scroll_line, 5, "minus prefix scrolls back a screen")
window.sync_all()
window.delete(lower)
local sok, serr = pcall(window.scroll_other, 3)
H.ok(not sok and tostring(serr):find("no other window"), "scroll_other needs another window")

-- Minibuffer row
local mb = view.new(buffer.new(" *Minibuf-test*"))
window.set_minibuffer(mb)
window.sync_all()
H.ok(window.minibuffer_view() == mb, "minibuffer view")
H.ok(not has(w0.rect.flags, VIEW.ACTIVE), "window inactive while minibuffer shown")
H.eq(w0.rect.h, FH, "windows keep the frame above the echo row")
local mini_win = window.split("below")
window.select(mini_win)
H.ok(window.current() == mini_win and view.current() == w0.view, "select during minibuffer keeps view")
window.delete(mini_win)
window.set_minibuffer(nil)
window.sync_all()
H.ok(has(w0.rect.flags, VIEW.ACTIVE), "active again")
mb:destroy()

-- Resize relayout
window.split("right")
local real_metrics = core.ui.metrics
core.ui.metrics = function()
  local r = real_metrics()
  r.fb_w, r.fb_h = 600, 400
  return r
end
local ev = core.ffi.new("CubEvent")
ev.kind = core.EV.RESIZE
H.dispatch(ev)
check_tiles("resized", 600, 400 - m.echo_h)
H.eq(window.list()[2].rect.x, 300, "right window moved")
core.ui.metrics = real_metrics
H.dispatch(ev)
check_tiles("restored")
window.delete_others(w0)

-- Guard select / delete_others against dead or foreign windows
local live = window.split("below")
window.select(w0)
window.delete(live)
H.ok(live.deleted, "live is deleted")
local sel_before = window.current()
local list_before = #window.list()
local ok_sel, err_sel = pcall(window.select, live)
H.ok(not ok_sel and tostring(err_sel):find("not a live window", 1, true), "select dead raises")
local ok_nil, err_nil = pcall(window.select, nil)
H.ok(not ok_nil and tostring(err_nil):find("not a live window", 1, true), "select nil raises")
local ok_fake, err_fake = pcall(window.select, {})
H.ok(not ok_fake and tostring(err_fake):find("not a live window", 1, true), "select fake raises")
H.ok(window.current() == sel_before, "selection unchanged after bad select")

local keep = window.split("below")
local ok_do, err_do = pcall(window.delete_others, live)
H.ok(not ok_do and tostring(err_do):find("not a live window", 1, true), "delete_others dead raises")
local ok_dof, err_dof = pcall(window.delete_others, {})
H.ok(not ok_dof and tostring(err_dof):find("not a live window", 1, true), "delete_others fake raises")
H.eq(#window.list(), 2, "windows untouched after bad delete_others")
H.ok(window.current() == w0 and not keep.deleted, "selection and sibling untouched")
window.delete_others(w0)
H.eq(#window.list(), list_before, "back to single root")

-- Killing a buffer shown in w0 while w_menu shows a special buffer (*Buffer List*)
-- never replaces w0 with the special buffer; falls back to *scratch* when no other
-- non-special buffer exists.
do
  local doomed = buffer.new("only-normal")
  local menu = buffer.get_or_create("*Buffer List*", { special = true, read_only = true })
  window.set_buffer(w0, doomed)
  local w_menu = window.split("below")
  window.set_buffer(w_menu, menu)
  window.select(w_menu)
  -- Kill any extra non-special buffers left from earlier tests so only doomed + special exist.
  for _, b in ipairs(buffer.list()) do
    if b ~= doomed and not b.special then buffer.kill(b) end
  end
  buffer.kill(doomed)
  H.ok(w0.view.buf ~= menu, "killed buffer window never replaced by special *Buffer List*")
  H.eq(w0.view.buf.name, "*scratch*", "falls back to *scratch* instead of special buffer")
  window.delete_others(w0)
  buffer.kill(menu)
end

-- display_buffer with opts.other = true splits when buf is already in the selected window.
do
  local cur = w0.view.buf
  window.delete_others(w0)
  local other = window.display_buffer(cur, { select = true, other = true })
  H.eq(#window.list(), 2, "display_buffer other=true splits sole window")
  H.ok(other ~= w0, "display_buffer other=true targets a different window")
  H.ok(window.current() == other, "display_buffer other=true selects new window")
  H.ok(other.view.buf == cur, "new window shows target buffer")
  window.delete_others(w0)
end

-- Font zoom rollback on set_font failure and reset to config.base_font_px.
do
  local core = require "core"
  local config = require "config"
  local commands = require "commands"
  local echo = require "echo"
  local orig_headless = core.sys.headless
  local fonts = require "fonts"
  local orig_apply = fonts.apply
  local orig_px = config.font_px
  local orig_base = config.base_font_px

  config.font_px = 16
  config.base_font_px = 14
  core.sys.headless = function() return false end
  fonts.apply = function() return false, "bad font" end

  commands.run("text_scale_increase")
  H.eq(config.font_px, 16, "zoom increase rolls back font_px when the font fails to load")
  H.ok(echo.last:find("bad font", 1, true) ~= nil, "zoom failure echoes font error")

  fonts.apply = function() return true end
  commands.run("text_scale_increase")
  H.eq(config.font_px, 18, "zoom increase commits font_px on success")
  commands.run("text_scale_reset")
  H.eq(config.font_px, 14, "zoom reset uses configured base_font_px instead of default 20")

  core.sys.headless = orig_headless
  fonts.apply = orig_apply
  config.font_px = orig_px
  config.base_font_px = orig_base
end

-- Windmove across a 2x2 nested layout.
do
  local keymap = require "keymap"
  local echo = require "echo"
  H.eq(keymap.lookup("C-x C-left"), "windmove_left", "windmove_left key")
  H.eq(keymap.lookup("C-x C-right"), "windmove_right", "windmove_right key")
  H.eq(keymap.lookup("C-x C-up"), "windmove_up", "windmove_up key")
  H.eq(keymap.lookup("C-x C-down"), "windmove_down", "windmove_down key")
  H.eq(keymap.lookup("C-x 4 s"), "window_swap", "window_swap key")
  H.eq(keymap.lookup("C-x 4 t"), "transpose_frame", "transpose_frame key")
  H.eq(keymap.lookup("C-x ^"), "enlarge_window", "enlarge_window key")
  H.eq(keymap.lookup("C-x }"), "enlarge_window_horizontally", "enlarge_w_h key")
  H.eq(keymap.lookup("C-x {"), "shrink_window_horizontally", "shrink_w_h key")
  H.eq(keymap.lookup("C-x -"), "shrink_window_if_larger_than_buffer", "shrink-if-larger key")
  H.eq(keymap.lookup("C-x +"), "balance_windows", "balance key")
  H.eq(keymap.lookup("C-M-S-v"), "scroll_other_window_down", "scroll-other-down key")

  window.delete_others(window.list()[1])
  local root = window.list()[1]
  local function wmbuf(name)
    local nb = buffer.new(name)
    edit.insert(nb, 0, "0123456789\nabcdefghij", { undo = false })
    return nb
  end
  local b = wmbuf("wm-root")
  local right = window.split("right", root)
  local bl = window.split("below", root)
  local br = window.split("below", right)
  window.set_buffer(root, b)
  window.set_buffer(bl, wmbuf("wm-bl"))
  window.set_buffer(right, wmbuf("wm-tr"))
  window.set_buffer(br, wmbuf("wm-br"))
  window.select(root)
  check_tiles("2x2 before windmove")

  commands.run("windmove_right")
  H.ok(window.current() == right, "windmove_right selects top-right")
  commands.run("windmove_down")
  H.ok(window.current() == br, "windmove_down selects bottom-right")
  commands.run("windmove_left")
  H.ok(window.current() == bl, "windmove_left selects bottom-left")
  commands.run("windmove_up")
  H.ok(window.current() == root, "windmove_up selects top-left")
  echo.clear()
  commands.run("windmove_left")
  H.ok(window.current() == root, "no window left keeps selection")
  H.eq(echo.last, "No window left", "no window message")

  -- window_swap swaps buffers and view states without changing geometry.
  window.select(root)
  view.current():set_point(2)
  root.view:set_point(2)
  bl.view:set_point(3)
  local root_buf, bl_buf = root.view.buf, bl.view.buf
  local rects_before = {}
  for i, w in ipairs(window.list()) do
    rects_before[i] = { x = w.rect.x, y = w.rect.y, w = w.rect.w, h = w.rect.h }
  end
  commands.run("window_swap")
  window.layout()
  H.ok(root.view.buf == bl_buf, "window_swap: selected window gets next buffer")
  H.ok(bl.view.buf == root_buf, "window_swap: next window gets selected buffer")
  H.eq(root.view:point(), 3, "window_swap swaps view point into selected")
  H.eq(bl.view:point(), 2, "window_swap swaps view point into next")
  H.ok(buffer.current() == bl_buf, "window_swap updates current buffer")
  for i, w in ipairs(window.list()) do
    local r = rects_before[i]
    H.ok(w.rect.x == r.x and w.rect.y == r.y and w.rect.w == r.w and w.rect.h == r.h,
      "window_swap keeps geometry " .. i)
  end
  check_tiles("after window_swap")

  -- transpose_frame flips every split orientation; nested geometry still tiles exactly.
  commands.run("transpose_frame")
  window.layout()
  check_tiles("after transpose_frame")
  H.eq(root.rect.y, bl.rect.y, "transposed left column windows share a row")
  H.eq(root.rect.x + root.rect.w, bl.rect.x, "transposed top-left now left of bottom-left")
  H.eq(right.rect.y, br.rect.y, "transposed right column windows share a row")
  H.ok(right.rect.y >= root.rect.y + root.rect.h, "transposed second row is below first")
  H.eq(root.rect.w + bl.rect.w, FW, "transposed row spans the frame width")
  H.eq(root.rect.h + right.rect.h, FH, "transposed rows span the frame height")
  commands.run("transpose_frame")
  window.layout()
  check_tiles("after second transpose")
  H.eq(root.rect.y, right.rect.y, "second transpose restores columns")
  H.ok(root.rect.w + right.rect.w == FW, "columns span width again")
  H.eq(bl.rect.x, root.rect.x, "second transpose stacks left column again")

  window.delete_others(window.list()[1])
  for _, name in ipairs { "wm-root", "wm-bl", "wm-tr", "wm-br" } do
    local bb = buffer.get(name)
    if bb then buffer.kill(bb) end
  end
end

-- Window resizing: enlarge/shrink with prefix, clamping, shrink-to-buffer.
do
  local m = core.ui.metrics()
  local min_h = 2 * m.line_h + m.mode_h
  local min_w = 10 * m.char_w
  window.delete_others(window.list()[1])
  local root = window.list()[1]
  local text = {}
  for i = 1, 80 do text[i] = "resize line " .. i end
  local longbuf = buffer.new("resize-long")
  edit.insert(longbuf, 0, table.concat(text, "\n") .. "\n", { undo = false })
  window.set_buffer(root, longbuf)
  window.select(root)
  local lower = window.split("below", root)
  window.set_buffer(lower, buffer.new("resize-lower"))
  window.layout()
  local h0 = root.rect.h
  local delta = 3 * m.line_h

  commands.set_prefix_arg(3)
  commands.run("enlarge_window")
  window.layout()
  H.ok(math.abs((root.rect.h - h0) - delta) <= 1, "enlarge_window grows by prefix lines")
  check_tiles("after enlarge_window")
  commands.set_prefix_arg(3)
  commands.run("enlarge_window")
  commands.set_prefix_arg(-6)
  commands.run("enlarge_window")
  window.layout()
  H.ok(math.abs(root.rect.h - h0) <= 1, "negative prefix shrinks back")
  check_tiles("after shrink via negative prefix")
  commands.set_prefix_arg(-1000)
  commands.run("enlarge_window")
  window.layout()
  H.ok(lower.rect.h >= min_h, "clamped vertical resize keeps min window lines")
  H.ok(root.rect.h >= min_h, "clamped selected window still has min lines")
  check_tiles("after vertical clamp")
  commands.set_prefix_arg(1000)
  commands.run("enlarge_window")
  window.layout()
  H.ok(lower.rect.h >= min_h, "large enlarge keeps sibling min lines")
  check_tiles("after large enlarge")

  window.delete_others(root)
  window.set_buffer(root, longbuf)
  local rwin = window.split("right", root)
  window.set_buffer(rwin, buffer.new("resize-right"))
  window.layout()
  local w0 = root.rect.w
  commands.set_prefix_arg(4)
  commands.run("enlarge_window_horizontally")
  window.layout()
  H.ok(math.abs((root.rect.w - w0) - 4 * m.char_w) <= 1, "enlarge horizontally by prefix columns")
  check_tiles("after horizontal enlarge")
  commands.set_prefix_arg(4)
  commands.run("shrink_window_horizontally")
  window.layout()
  H.ok(math.abs(root.rect.w - w0) <= 1, "shrink_window_horizontally restores width")
  check_tiles("after horizontal shrink")
  commands.set_prefix_arg(-1000)
  commands.run("enlarge_window_horizontally")
  window.layout()
  H.ok(rwin.rect.w >= min_w, "horizontal resize clamps to min columns")
  check_tiles("after horizontal clamp")

  -- shrink_window_if_larger_than_buffer: sole window cannot shrink; split window can.
  window.delete_others(root)
  local shortbuf = buffer.new("resize-short")
  edit.insert(shortbuf, 0, "one\ntwo\nthree\n", { undo = false })
  window.set_buffer(root, shortbuf)
  window.layout()
  local sole_h = root.rect.h
  commands.run("shrink_window_if_larger_than_buffer")
  window.layout()
  H.eq(root.rect.h, sole_h, "sole window larger than buffer is not shrunk")
  local below = window.split("below", root)
  window.set_buffer(below, longbuf)
  window.layout()
  local before_h = root.rect.h
  H.ok(before_h > 3 * m.line_h + m.mode_h, "short buffer window starts taller than content")
  window.select(root)
  commands.run("shrink_window_if_larger_than_buffer")
  window.layout()
  H.ok(root.rect.h < before_h, "shrink_window_if_larger_than_buffer shrinks")
  local want_lines = math.max(2, shortbuf:line_count())
  H.eq(root.rect.h, want_lines * m.line_h + m.mode_h, "shrank to fit buffer lines")
  H.ok(below.rect.h >= min_h, "sibling grows and keeps min size")
  check_tiles("after shrink_to_fit")
  -- a buffer with many lines is not shrunk
  window.set_buffer(root, longbuf)
  window.layout()
  local tall = root.rect.h
  commands.run("shrink_window_if_larger_than_buffer")
  window.layout()
  H.eq(root.rect.h, tall, "large buffer window is left alone")

  -- scroll_other_window_down scrolls the next window toward the start.
  window.select(root)
  local vis = below.view:visible_lines()
  below.view.scroll_line = 0
  below.view.follow = false
  commands.run("scroll_other_window")
  H.eq(below.view.scroll_line, vis - 2, "scroll_other_window scrolls down")
  commands.run("scroll_other_window_down")
  H.eq(below.view.scroll_line, 0, "scroll_other_window_down scrolls back up")
  below.view.scroll_line = 10
  commands.set_prefix_arg(3)
  commands.run("scroll_other_window_down")
  H.eq(below.view.scroll_line, 7, "scroll_other_window_down honours numeric prefix")

  window.delete_others(root)
  buffer.kill(shortbuf)
  buffer.kill(longbuf)
  for _, name in ipairs { "resize-lower", "resize-right" } do
    local bb = buffer.get(name)
    if bb then buffer.kill(bb) end
  end
end

-- kill_buffer_and_window and other_window_prefix.
do
  local echo = require "echo"
  window.delete_others(window.list()[1])
  local root = window.list()[1]
  local b1 = buffer.new("kbw-one")
  window.set_buffer(root, b1)
  window.select(root)
  echo.clear()
  commands.run("kill_buffer_and_window")
  H.ok(echo.last:find("sole ordinary window", 1, true), "sole window refuses kill_buffer_and_window")
  H.eq(b1.alive, true, "sole-window refusal keeps buffer")
  H.eq(#window.list(), 1, "sole window stays")

  local b2 = buffer.new("kbw-two")
  local lower = window.split("below", root)
  window.set_buffer(root, b1)
  window.set_buffer(lower, b2)
  window.select(root)
  view.current():set_point(0)
  buffer.set_current(b1)
  edit.insert(b1, 0, "dirty")
  commands.run("kill_buffer_and_window")
  H.ok(H.minibuffer() and H.minibuffer():find("Kill modified buffer%?", 1), "dirty kill asks")
  H.type("n")
  H.eq(b1.alive, true, "n keeps buffer")
  H.eq(#window.list(), 2, "n keeps window")
  commands.run("kill_buffer_and_window")
  H.type("y")
  H.eq(b1.alive, false, "y kills buffer")
  H.eq(#window.list(), 1, "y deletes selected window")
  H.ok(window.current() == lower, "neighbour window selected")
  H.eq(lower.view.buf, b2, "neighbour buffer survives")
  buffer.kill(b2)

  -- other_window_prefix: next command's displayed buffer goes to another window.
  window.delete_others(window.list()[1])
  local root2 = window.list()[1]
  local base = buffer.new("owp-base")
  window.set_buffer(root2, base)
  window.select(root2)
  commands.run("other_window_prefix")
  commands.run("view_messages")
  window.layout()
  H.eq(#window.list(), 2, "other_window_prefix splits for the next display")
  H.ok(root2.view.buf == base, "original window keeps its buffer")
  H.ok(window.current() ~= root2, "other window selected")
  H.eq(window.current().view.buf.name, "*Messages*", "displayed buffer is in the other window")
  check_tiles("other_window_prefix")
  window.delete_others(root2)

  -- dropped when the next command shows no buffer
  local r3 = root2
  local a = buffer.new("owp-a")
  local b = buffer.new("owp-b")
  window.set_buffer(r3, a)
  local other = window.split("below", r3)
  window.set_buffer(other, b)
  window.select(r3)
  buffer.set_current(a)
  commands.run("other_window_prefix")
  commands.run("buffer_start")
  local wins_before = #window.list()
  commands.run("view_messages")
  H.eq(#window.list(), wins_before, "dropped prefix does not split")
  H.eq(r3.view.buf.name, "*Messages*", "normal display replaces the selected window buffer")
  window.delete_others(r3)
  buffer.kill(a)
  buffer.kill(b)
  local msg = buffer.get("*Messages*")
  if msg then buffer.kill(msg) end
end

-- Dividers: the line between columns, and the mode line above a lower window.
do
  window.delete_others(window.list()[1])
  local left = window.current()
  local right = window.split("right", left)
  local lower = window.split("below", right)
  window.layout()
  local outer, inner = left.parent, right.parent
  local x = right.rect.x
  local split, dir = window.divider_at(x, 5)
  H.ok(split == outer and dir == "right", "divider between columns")
  H.ok(window.divider_at(x + 3, 5) == outer and window.divider_at(x - 3, 5) == outer, "a few px of slack")
  H.eq(window.divider_at(x - 10, 5), nil, "text is no divider")
  split, dir = window.divider_at(x + 20, lower.rect.y - 1)
  H.ok(split == inner and dir == "below", "mode line above the lower window")
  H.eq(window.divider_at(x + 20, lower.rect.y - m.mode_h - 1), nil, "above the mode line")
  H.eq(window.divider_at(x + 20, lower.rect.y), nil, "below the boundary")
  H.eq(window.divider_at(5, FH - 1), nil, "the bottom mode line has nothing under it")

  H.ok(window.set_ratio(outer, 0.25), "moved")
  window.layout()
  H.eq(left.rect.w, math.floor(FW * 0.25), "left takes the share")
  H.eq(right.rect.x, left.rect.w, "right follows")
  check_tiles("set_ratio")
  H.ok(not window.set_ratio(outer, 0.25), "no change")
  H.ok(window.set_ratio(outer, 0), "clamped")
  window.layout()
  H.eq(left.rect.w, 10 * m.char_w, "to the minimum width")
  H.ok(window.set_ratio(outer, 2), "clamped the other way")
  window.layout()
  H.eq(right.rect.w, 10 * m.char_w, "right keeps its minimum")
  H.ok(window.set_ratio(inner, 0), "lower split")
  window.layout()
  H.eq(right.rect.h, 2 * m.line_h + m.mode_h, "minimum height")
  H.eq(right.rect.h + lower.rect.h, FH, "lower takes the rest")
  window.delete(lower)
  H.ok(not window.set_ratio(inner, 0.5), "a split that left the tree")
  window.delete_others(left)
  H.eq(window.divider_at(x, 5), nil, "one window has no divider")
end

-- other_window_prefix survives the prompt of the next command.
do
  window.delete_others(window.list()[1])
  local root = window.list()[1]
  local base = buffer.new("owp-prompt-base")
  window.set_buffer(root, base)
  window.select(root)
  local tmp = os.tmpname()
  local f = assert(io.open(tmp, "w"))
  f:write("prompted\n")
  f:close()
  commands.run("other_window_prefix")
  commands.run("open_file")
  H.ok(H.minibuffer() and H.minibuffer():find("open:", 1, true), "open prompt")
  H.type(tmp)
  H.keys("enter")
  window.layout()
  H.eq(#window.list(), 2, "open_file under other_window_prefix opens another window")
  H.ok(root.view.buf == base, "original window unchanged across prompt")
  H.ok(window.current() ~= root, "other window selected")
  H.eq(buffer.current().path, tmp, "opened file is in the other window")
  local opened = buffer.current()
  window.delete_others(root)
  buffer.kill(opened)
  buffer.kill(base)
  os.remove(tmp)
end

-- User-facing window errors omit internal Lua file/line prefixes.
do
  window.delete_others(window.list()[1])
  local ok1, err1 = pcall(window.swap)
  H.ok(not ok1 and err1 == "There is no other window", "swap plain error: " .. tostring(err1))
  local ok2, err2 = pcall(window.scroll_other, 1)
  H.ok(not ok2 and err2 == "There is no other window", "scroll_other plain error: " .. tostring(err2))
  local ok3, err3 = pcall(window.enlarge, 1)
  H.ok(not ok3 and err3 == "No window to resize", "enlarge plain error: " .. tostring(err3))
  local ok4, err4 = pcall(window.enlarge_horizontally, 1)
  H.ok(not ok4 and err4 == "No window to resize", "enlarge_horizontally plain error: " .. tostring(err4))
end
