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
    H.ok(tostring(serr):find("Window too small to split", 1, true), "too small error: " .. tostring(serr))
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
  local orig_set_font = core.ui.set_font
  local orig_px = config.font_px
  local orig_base = config.base_font_px
  local orig_path = config.font_path

  config.font_path = "/fake/font.ttf"
  config.font_px = 16
  config.base_font_px = 14
  core.sys.headless = function() return false end
  core.ui.set_font = function() return nil, "bad font" end

  commands.run("text_scale_increase")
  H.eq(config.font_px, 16, "zoom increase rolls back font_px on set_font failure")
  H.ok(echo.last:find("bad font", 1, true) ~= nil, "zoom failure echoes font error")

  core.ui.set_font = function() return true end
  commands.run("text_scale_increase")
  H.eq(config.font_px, 18, "zoom increase commits font_px on success")
  commands.run("text_scale_reset")
  H.eq(config.font_px, 14, "zoom reset uses configured base_font_px instead of default 20")

  core.sys.headless = orig_headless
  core.ui.set_font = orig_set_font
  config.font_px = orig_px
  config.base_font_px = orig_base
  config.font_path = orig_path
end
