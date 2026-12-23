-- mouse: clicks, multi-clicks, drags, the primary selection, scrollbars, dividers, tabs,
-- links, pointer shapes, wheel scrolling and minibuffer clicks through cub_dispatch.
local H = dofile("test/lua/helpers.lua")
local core = require "core"
local ffi = core.ffi
local window = require "window"
local view = require "view"
local buffer = require "buffer"
local mouse = require "mouse"
local commands = require "commands"
local minibuffer = require "minibuffer"
local vars = require "vars"
local echo = require "echo"
local main_buf = buffer.current()

local EV = core.EV
local MOD = core.MOD
local VIEW = core.ui.VIEW
local POINTER = core.POINTER

-- The tab bar and the divider API belong to other modules: small stand-ins.
local tabs = { y = 5, selected = {} }
-- One tab label, 10 pixels wide at (0, tabs.y), only while `tabs.shown`.
function tabs.at(x, y)
  if tabs.shown and y <= tabs.y and x < 10 then return 2 end
end
function tabs.select(i) tabs.selected[#tabs.selected + 1] = i end
package.loaded.tabs = tabs

window.ensure_layout = window.ensure_layout or function()
  for _, w in ipairs(window.list()) do
    if not w.rect then return window.layout() end
  end
end
window.divider_at = function(x, y)
  local mode_h = core.ui.metrics().mode_h
  for _, w in ipairs(window.list()) do
    local split = w.parent
    if split and split.a == w then
      local r = w.rect
      if split.dir == "right" then
        if math.abs(x - (r.x + r.w)) <= 2 and y >= r.y and y < r.y + r.h then
          return split, split.dir
        end
      elseif x >= r.x and x < r.x + r.w and y >= r.y + r.h - mode_h and y <= r.y + r.h then
        return split, split.dir
      end
    end
  end
end
window.set_ratio = function(split, ratio)
  split.ratio = math.max(0.1, math.min(0.9, ratio))
  window.layout()
end

-- A fake clock: presses are a second apart unless a test says otherwise.
local now = 0

local function event(kind, x, y, button, mods)
  local ev = ffi.new("CubEvent")
  ev.kind = kind
  ev.x = x
  ev.y = y
  ev.button = button or 0
  ev.mods = mods or 0
  ev.time_ms = now
  return ev
end

local function down(x, y, mods, after)
  now = now + (after or 1000)
  H.dispatch(event(EV.MOUSE_DOWN, x, y, 1, mods))
end
local function up(x, y) H.dispatch(event(EV.MOUSE_UP, x, y, 1)) end
local function move(x, y) H.dispatch(event(EV.MOUSE_MOVE, x, y, 1)) end
local function scroll(x, y, dy)
  local ev = event(EV.SCROLL, x, y, 0)
  ev.dy = dy
  H.dispatch(ev)
end

-- Text origin of a window's text area, matching compute_view_layout in src/ui.c3.
local function text_origin(win)
  local m = core.ui.metrics()
  local cfg = core.ui.default_config
  local r = win.rect
  local mode_line = bit.band(r.flags, VIEW.SHOW_MODE_LINE) ~= 0
  local viewport_h = r.h - (mode_line and m.mode_h or 0)
  if viewport_h < 0 then viewport_h = 0 end
  local pad_y = math.floor((viewport_h - m.line_h) / 2)
  if pad_y > cfg.pad_y then pad_y = cfg.pad_y end
  if pad_y < 0 then pad_y = 0 end
  local lines = win.view.buf:line_count()
  local gutter_digits = math.max(2, #tostring(math.max(lines, 1)))
  local gutter = bit.band(r.flags, VIEW.SHOW_GUTTER) ~= 0 and cfg.line_numbers ~= "none"
  local gutter_w = gutter and (gutter_digits + 2) * m.char_w or 0
  return r.x + gutter_w + cfg.pad_x, r.y + pad_y
end

local function click_pos(win, line, col)
  local m = core.ui.metrics()
  local tx, ty = text_origin(win)
  return tx + col * m.char_w + math.floor(m.char_w / 2),
    ty + line * m.line_h + math.floor(m.line_h / 2)
end

local function lines(n)
  local t = {}
  for i = 1, n do t[i] = "line " .. i end
  return table.concat(t, "\n")
end

H.set_text(lines(20), 0)
local w0 = window.current()
local w1 = window.split("right")
window.layout()
H.ok(window.list()[1] == w0 and window.list()[2] == w1, "two side-by-side windows")
H.ok(w1.rect.x == w0.rect.w, "right window beside the root")

-- left click in the other window selects it and places point at the clicked character
local x, y = click_pos(w1, 1, 3)
local want = core.ui.pos_at(w1.view.id, x, y)
down(x, y)
up(x, y)
H.ok(window.current() == w1, "clicked window selected")
H.ok(view.current() == w1.view, "clicked view current")
H.eq(w1.view:point(), want, "point at pos_at")
local buf = w1.view.buf
H.eq(buf:byte_to_line(w1.view:point()), 1, "point on the clicked line")
H.ok(w1.view:point() > buf:line_to_byte(1), "point past line start")
H.ok(w1.view:point() <= buf:line_to_byte(2), "point on the clicked line")

-- plain click deactivates an active mark
w1.view:set_mark(w1.view:point(), true)
H.ok(w1.view.mark_active, "mark active before plain click")
x, y = click_pos(w1, 0, 2)
want = core.ui.pos_at(w1.view.id, x, y)
down(x, y)
H.eq(w1.view.mark_active, false, "plain click deactivates mark")
H.eq(w1.view:point(), want, "plain click moves point")
H.eq(w1.view:selection(), nil, "no selection after plain click")
up(x, y)

-- click on a mode line selects without moving point
local w0_point = w0.view:point()
down(w0.rect.x + 5, w0.rect.y + w0.rect.h - 1)
up(w0.rect.x + 5, w0.rect.y + w0.rect.h - 1)
H.ok(window.current() == w0, "mode line click selects window")
H.ok(view.current() == w0.view, "mode line click selects view")
H.eq(w0.view:point(), w0_point, "mode line click keeps point")

-- the right button is ignored
H.dispatch(event(EV.MOUSE_DOWN, w1.rect.x + 20, w1.rect.y + 20, 3))
H.dispatch(event(EV.MOUSE_UP, w1.rect.x + 20, w1.rect.y + 20, 3))
H.ok(window.current() == w0, "the right button keeps selection")
H.eq(w0.view:point(), w0_point, "the right button keeps point")

-- shift+left click extends the region from the current point
local p = buf:line_to_byte(2) + 2
w0.view:set_point(p)
w0.view:deactivate_mark()
x, y = click_pos(w0, 4, 0)
want = core.ui.pos_at(w0.view.id, x, y)
down(x, y, MOD.SHIFT)
H.eq(w0.view:raw_mark(), p, "shift click marks old point")
H.eq(w0.view:point(), want, "shift click moves point")
H.ok(w0.view.mark_active, "shift click activates mark")
local sa, sb = w0.view:selection()
H.eq(sa, p, "shift selection start")
H.eq(sb, want, "shift selection end")
up(x, y)

-- drag creates a persistent region anchor..pointer, clamped to the origin window
x, y = click_pos(w0, 1, 0)
local anchor = core.ui.pos_at(w0.view.id, x, y)
down(x, y)
H.eq(w0.view:point(), anchor, "drag press places point")
-- pointer moves over the other window (middle of line 3)
local mx, my = click_pos(w1, 3, 4)
local clamped = core.ui.pos_at(w0.view.id, mx, my)
local other = core.ui.pos_at(w1.view.id, mx, my)
H.ok(clamped ~= other, "drag clamp differs from hovered window position")
H.dispatch(event(EV.MOUSE_MOVE, mx, my, 1))
H.eq(w0.view:raw_mark(), anchor, "drag mark at anchor")
H.eq(w0.view.mark_active, true, "drag mark persistent")
H.eq(w0.view:point(), clamped, "drag point clamped to origin window")
H.eq(buf:byte_to_line(w0.view:point()), 3, "drag point stays on pointer's line")
sa, sb = w0.view:selection()
H.eq(sa, math.min(anchor, clamped), "drag selection start")
H.eq(sb, math.max(anchor, clamped), "drag selection end")
-- pointer leaves the origin window entirely
H.dispatch(event(EV.MOUSE_MOVE, core.ui.metrics().fb_w + 50, -50, 1))
local clamped2 = core.ui.pos_at(w0.view.id, core.ui.metrics().fb_w + 50, -50)
H.eq(w0.view:point(), clamped2, "drag clamps outside the frame too")
up(mx, my)
local after_release = w0.view:point()
move(core.ui.metrics().fb_w + 50, core.ui.metrics().fb_h - 1)
H.eq(w0.view:point(), after_release, "release ends the drag")

-- focus out cancels an active drag; focus in does not
x, y = click_pos(w0, 1, 0)
anchor = core.ui.pos_at(w0.view.id, x, y)
down(x, y)
mx, my = click_pos(w1, 3, 4)
H.dispatch(event(EV.MOUSE_MOVE, mx, my, 1))
H.eq(w0.view.mark_active, true, "drag active before focus out")
H.dispatch(event(EV.FOCUS, 0, 0, 0))
local p_focus = w0.view:point()
H.dispatch(event(EV.MOUSE_MOVE, core.ui.metrics().fb_w + 50, -50, 1))
H.eq(w0.view:point(), p_focus, "focus out clears drag")
up(mx, my)

x, y = click_pos(w0, 0, 0)
down(x, y)
mx, my = click_pos(w1, 2, 2)
H.dispatch(event(EV.FOCUS, 0, 0, 1))
H.dispatch(event(EV.MOUSE_MOVE, mx, my, 1))
H.eq(w0.view.mark_active, true, "focus in keeps drag")
up(mx, my)

-- no region when the pointer never moves off the anchor
x, y = click_pos(w0, 0, 0)
anchor = core.ui.pos_at(w0.view.id, x, y)
down(x, y)
move(x, y)
H.eq(w0.view.mark_active, false, "no drag region without movement")
H.eq(w0.view:selection(), nil, "empty drag selection")
up(x, y)

-- wheel scrolls the hovered non-selected window, or the selected one outside windows
vars.set("smooth_scroll", false)
H.ok(window.current() == w0, "w0 selected before scrolling")
w0.view.scroll_line, w1.view.scroll_line = 0, 0
scroll(w1.rect.x + math.floor(w1.rect.w / 2), w1.rect.y + math.floor(w1.rect.h / 2), -1)
H.eq(w1.view.scroll_line, 3, "wheel scrolls hovered window")
H.eq(w0.view.scroll_line, 0, "selected window not scrolled")
w0.view.scroll_line = 10
local m = core.ui.metrics()
scroll(5, m.fb_h - 1, -1)
H.eq(w0.view.scroll_line, 13, "wheel outside windows scrolls selected window")
H.eq(w1.view.scroll_line, 3, "hovered window unchanged")
vars.set("smooth_scroll", true)

-- click in the minibuffer row positions point in the prompt text
local sel_before = window.current()
commands.run(function() minibuffer.read("Ask") end)
local s = minibuffer.active()
H.ok(s and window.minibuffer_view() == s.view, "minibuffer shown")
H.type("prompt text")
window.layout()
local mby = m.fb_h - m.echo_h
local mb_pad_y = math.floor((m.echo_h - m.line_h) / 2)
if mb_pad_y > core.ui.default_config.pad_y then mb_pad_y = core.ui.default_config.pad_y end
if mb_pad_y < 0 then mb_pad_y = 0 end
local mb_click_y = mby + mb_pad_y + math.floor(m.line_h / 2)
down(m.fb_w - 2, mb_click_y)
H.eq(s.view:point(), #"prompt text", "minibuffer click at right places point at end")
up(m.fb_w - 2, mb_click_y)
down(0, mb_click_y)
H.eq(s.view:point(), 0, "minibuffer click at left places point at start")
H.eq(window.current(), sel_before, "minibuffer click keeps selected window")
H.ok(view.current() == s.view, "minibuffer view stays current")
up(0, mb_click_y)
H.keys("escape")
H.eq(minibuffer.active(), nil, "minibuffer cancelled")

-- horizontal wheel: dx < 0 scrolls right, dx > 0 back left, within the visible lines
do
  window.delete_others()
  H.set_text("short\n" .. ("w"):rep(500) .. "\nshort", 0)
  local v = H.view()
  v:sync()
  local function hscroll(dx)
    local ev = ffi.new("CubEvent")
    ev.kind = core.EV.SCROLL
    ev.x, ev.y = 50, 20
    ev.dx = dx
    H.dispatch(ev)
  end
  hscroll(-1)
  H.eq(v.scroll_x, 3 * m.char_w, "three columns right")
  H.eq(v.scroll_line, 0, "no vertical scroll")
  hscroll(1)
  hscroll(1)
  H.eq(v.scroll_x, 0, "not left of the line start")
  hscroll(-1000)
  H.eq(v.scroll_x, 499 * m.char_w, "stops at the widest visible line")
  H.keys("right")
  H.eq(v.scroll_x, m.char_w, "point motion scrolls back to point")
end

local m = core.ui.metrics()

local function hover(px, py) H.dispatch(event(EV.MOUSE_MOVE, px, py, 0)) end
local function click(px, py, mods, after)
  down(px, py, mods, after)
  up(px, py)
end
local function middle(px, py)
  H.dispatch(event(EV.MOUSE_DOWN, px, py, 2))
  H.dispatch(event(EV.MOUSE_UP, px, py, 2))
end

-- A single window showing `text`, scrolled to the top.
local function fresh(text)
  window.delete_others()
  window.current().view:set_buffer(main_buf)
  buffer.set_current(main_buf)
  H.set_text(text, 0)
  local win = window.current()
  win.view.scroll_line, win.view.scroll_x = 0, 0
  win.view:deactivate_mark()
  window.layout()
  window.sync_all()
  return win
end

local function selected()
  local v = H.view()
  local a, b = v:selection()
  return a and v.buf:read(a, b - a)
end

-- double click selects the word, triple the line, a fourth starts over
do
  local text = "alpha beta_2  (gamma)\nsecond line here\nthird"
  local win = fresh(text)
  local bx, by = click_pos(win, 0, 7)
  click(bx, by)
  H.eq(selected(), nil)
  click(bx, by, 0, 100)
  H.eq(selected(), "beta_2", "double click")
  click(bx, by, 0, 100)
  H.eq(selected(), "alpha beta_2  (gamma)\n", "triple click takes the newline")
  click(bx, by, 0, 100)
  H.eq(selected(), nil, "fourth click is a plain one")

  -- the count starts over when too late or too far
  click(bx, by)
  click(bx, by, 0, 600)
  H.eq(selected(), nil, "too late")
  vars.set("double_click_time", 1000)
  click(bx, by, 0, 600)
  H.eq(selected(), "beta_2", "double_click_time")
  vars.reset("double_click_time")
  click(bx, by)
  click(bx + 2 * m.char_w, by, 0, 100)
  H.eq(selected(), nil, "too far")
  click(bx + 2 * m.char_w + 3, by, 0, 100)
  H.eq(selected(), "beta_2", "a few pixels are the same place")

  -- the character under the pointer, even on its far half
  local ax, ay = click_pos(win, 0, 4)
  ax = ax + math.floor(m.char_w / 2) - 1
  click(ax, ay)
  click(ax, ay, 0, 100)
  H.eq(selected(), "alpha", "last letter's right half")
  local sx, sy = click_pos(win, 0, 12)
  click(sx, sy)
  click(sx, sy, 0, 100)
  H.eq(selected(), "  ", "a run of blanks")
  local px, py = click_pos(win, 0, 14)
  click(px, py)
  click(px, py, 0, 100)
  H.eq(selected(), "(", "a punctuation character")

  -- dragging after a double click extends by words, either way
  local gx, gy = click_pos(win, 0, 17)
  local first_x, first_y = click_pos(win, 0, 1)
  click(bx, by)
  down(bx, by, 0, 100)
  move(gx, gy)
  H.eq(selected(), "beta_2  (gamma")
  H.eq(win.view:point(), 20, "point at the far end")
  move(first_x, first_y)
  H.eq(selected(), "alpha beta_2")
  H.eq(win.view:point(), 0)
  move(bx, by)
  H.eq(selected(), "beta_2", "the first word stays selected")
  move(gx, gy)
  up(gx, gy)
  H.eq(core.sys.primary_get(), "beta_2  (gamma", "released selection is primary")
  -- shift click extends what a double click selected
  local tx, ty = click_pos(win, 2, 2)
  click(tx, ty, MOD.SHIFT)
  H.eq(selected(), "beta_2  (gamma)\nsecond line here\nthi")

  -- dragging after a triple click extends by lines
  local l1x, l1y = click_pos(win, 1, 3)
  local l2x, l2y = click_pos(win, 2, 1)
  local l0x, l0y = click_pos(win, 0, 1)
  click(l1x, l1y)
  click(l1x, l1y, 0, 100)
  down(l1x, l1y, 0, 100)
  H.eq(selected(), "second line here\n")
  move(l2x, l2y)
  H.eq(selected(), "second line here\nthird")
  move(l0x, l0y)
  H.eq(selected(), "alpha beta_2  (gamma)\nsecond line here\n")
  -- released outside the window: the selection ends where the pointer was clamped
  up(-30, -30)
  H.eq(core.sys.primary_get(), selected())
  H.eq(win.view:point(), 0)
  move(l2x, l2y)
  H.eq(win.view:point(), 0, "no drag after the release")
end

-- selecting the last visible line does not move the text from under the pointer
do
  local win = fresh(lines(200))
  local v = win.view
  local row = v:visible_lines() - 1
  local bx, by = click_pos(win, row, 2)
  click(bx, by)
  click(bx, by, 0, 100)
  down(bx, by, 0, 100)
  H.eq(selected(), "line " .. row + 1 .. "\n")
  H.eq(v.scroll_line, 0)
  move(bx + m.char_w, by)
  H.eq(v.scroll_line, 0)
  up(bx + m.char_w, by)
end

-- a release that never arrives
do
  local win = fresh("one two three\nfour five six")
  local ax, ay = click_pos(win, 0, 0)
  local bx, by = click_pos(win, 0, 7)
  core.sys.primary_set("")
  down(ax, ay)
  move(bx, by)
  hover(bx + m.char_w, by)
  H.eq(core.sys.primary_get(), selected(), "a hover ends the drag")
  local point = win.view:point()
  move(ax, by + m.line_h)
  H.eq(win.view:point(), point)
  -- and the next press starts over
  down(ax, ay)
  move(bx, by)
  local cx, cy = click_pos(win, 1, 2)
  local dx, dy = click_pos(win, 1, 6)
  down(cx, cy)
  H.eq(selected(), nil)
  move(dx, dy)
  H.eq(selected(), "r fi")
  up(dx, dy)
end

-- primary selection and middle click
do
  local win = fresh("hello world\n\ntail")
  local v, buf = win.view, win.view.buf
  core.sys.primary_set("")
  core.sys.clip_set("clipboard")
  local tx, ty = click_pos(win, 2, 4)
  middle(tx, ty)
  H.eq(buf:text(), "hello world\n\ntail", "nothing selected, nothing pasted")
  H.eq(v:point(), 0, "and point stays")
  H.eq(H.echo(), "No selection is available")

  H.keys("C-a S-right S-right")
  H.eq(core.sys.primary_get(), "he", "keyboard selections are primary too")
  core.sys.primary_set("other")
  commands.run(function() end)
  H.eq(core.sys.primary_get(), "other", "an unchanged region does not take it back")
  H.keys("S-right")
  H.eq(core.sys.primary_get(), "hel")

  local ex, ey = click_pos(win, 1, 0)
  middle(ex, ey)
  H.eq(buf:text(), "hello world\nhel\ntail", "pasted at the pointer")
  H.eq(v:point(), 15)
  H.eq(v.mark_active, false)
  H.eq(v:raw_mark(), 12, "mark at the start of the paste")
  H.eq(core.sys.clip_get(), "clipboard", "the clipboard is untouched")
  commands.run("undo")
  H.eq(buf:text(), "hello world\n\ntail", "one undo step")

  buf.read_only = true
  middle(ex, ey)
  buf.read_only = false
  H.eq(buf:text(), "hello world\n\ntail")
  H.ok(echo.last_error, "read-only is reported")

  -- into another window, and into the minibuffer
  local other = window.split("right")
  window.layout()
  H.ok(window.current() == win)
  local ox, oy = click_pos(other, 2, 0)
  core.sys.primary_set("P ")
  middle(ox, oy)
  H.ok(window.current() == other, "middle click selects the window")
  H.eq(buf:text(), "hello world\n\ntP ail")
  commands.run(function() minibuffer.read("Ask") end)
  local session = minibuffer.active()
  window.layout()
  core.sys.primary_set("in prompt")
  middle(m.fb_w - 5, m.fb_h - math.floor(m.echo_h / 2))
  H.eq(session.buf:text(), "in prompt")
  H.keys("escape")
end

-- scrollbar: the thumb is dragged where it was grabbed, a press beside it pages
do
  local win = fresh(lines(200))
  local other = window.split("right")
  other.view:set_buffer(buffer.get_or_create("*short*"))
  window.layout()
  window.sync_all()
  H.ok(window.current() == win)
  window.select(other)
  window.sync_all()
  local v = win.view
  local bx, _, top, height, thumb, size = core.ui.scrollbar(v.id)
  H.eq(thumb, top)
  local grab_x, grab_y = bx + 1, thumb + 3
  down(grab_x, grab_y)
  move(grab_x, grab_y)
  H.eq(v.scroll_line, 0, "grabbing does not move")
  move(grab_x - 200, grab_y + 50)
  local _, _, _, _, now_at = core.ui.scrollbar(v.id)
  local step = math.ceil((height - size) / (200 - v:visible_lines()))
  H.ok(v.scroll_line > 0)
  H.ok(now_at >= thumb + 50 and now_at <= thumb + 50 + step, "thumb follows: " .. now_at - thumb)
  move(grab_x, grab_y + 5000)
  H.eq(v.scroll_line, 200 - v:visible_lines(), "clamped at the end")
  move(grab_x, grab_y - 5000)
  H.eq(v.scroll_line, 0)
  up(grab_x, grab_y)
  move(grab_x, grab_y + 50)
  H.eq(v.scroll_line, 0, "released")
  H.ok(window.current() == other, "scrolling does not select the window")

  local page = v:visible_lines() - 2
  click(grab_x, top + height - 2)
  H.eq(v.scroll_line, page, "below the thumb: a page down")
  window.sync_all()
  click(grab_x, top + 1)
  H.eq(v.scroll_line, 0, "above: a page up")
  -- the few pixels left of the bar grab it too
  click(bx - 3, top + height - 2)
  H.eq(v.scroll_line, page)
  hover(grab_x, grab_y)
  H.eq(mouse.pointer(), POINTER.ARROW)
end

-- split dividers
do
  local win = fresh("text")
  local right = window.split("right")
  window.layout()
  local edge = right.rect.x
  local py = right.rect.y + 40
  down(edge, py)
  move(edge + 100, py + 30)
  H.eq(right.rect.x, edge + 100, "the divider follows the pointer")
  up(edge + 100, py)
  move(edge, py)
  H.eq(right.rect.x, edge + 100, "released")
  -- grabbed two pixels off: it stays two pixels off
  edge = right.rect.x
  down(edge + 2, py)
  move(edge + 2, py)
  H.eq(right.rect.x, edge)
  move(edge - 48, py)
  H.eq(right.rect.x, edge - 50)
  up(edge - 48, py)
  H.eq(win.view:selection(), nil, "no text is selected")

  -- the mode line above a horizontal split
  window.delete_others()
  local top = window.current()
  local below = window.split("below")
  window.layout()
  window.select(below)
  local line = below.rect.y
  down(top.rect.x + 40, line - 4)
  H.ok(window.current() == top, "a mode line press selects its window")
  move(top.rect.x + 40, line - 4 + 60)
  up(top.rect.x + 40, line - 4 + 60)
  H.eq(below.rect.y, line + 60)
end

-- tabs
do
  fresh("text")
  tabs.shown = true
  click(3, 2)
  H.eq(#tabs.selected, 1)
  H.eq(tabs.selected[1], 2)
  hover(3, 2)
  H.eq(mouse.pointer(), POINTER.HAND)
  tabs.shown = false
  hover(3, 2)
  H.ok(mouse.pointer() ~= POINTER.HAND)
end

-- pointer shapes
do
  local win = fresh("some text")
  local right = window.split("right")
  window.layout()
  local tx, ty = click_pos(win, 0, 2)
  hover(tx, ty)
  H.eq(mouse.pointer(), POINTER.TEXT)
  hover(tx, win.rect.y + win.rect.h - 3)
  H.eq(mouse.pointer(), POINTER.ARROW, "mode line")
  hover(right.rect.x, ty)
  H.eq(mouse.pointer(), POINTER.RESIZE_H)
  down(right.rect.x, ty)
  move(tx, ty)
  H.eq(mouse.pointer(), POINTER.RESIZE_H, "kept while dragging")
  up(tx, ty)
  hover(tx + 20, ty)
  H.eq(mouse.pointer(), POINTER.TEXT)
  down(tx + 20, ty)
  move(tx + 40, win.rect.y + win.rect.h - 3)
  H.eq(mouse.pointer(), POINTER.TEXT, "kept while selecting")
  up(tx + 40, win.rect.y + win.rect.h - 3)
  H.eq(mouse.pointer(), POINTER.ARROW, "updated on release")
  hover(tx, m.fb_h - 2)
  H.eq(mouse.pointer(), POINTER.ARROW, "echo area")
  commands.run(function() minibuffer.read("Ask") end)
  hover(tx, m.fb_h - math.floor(m.echo_h / 2))
  H.eq(mouse.pointer(), POINTER.TEXT, "minibuffer")
  H.keys("escape")
  window.delete_others()
  window.split("below")
  window.layout()
  hover(tx, window.list()[2].rect.y - 3)
  H.eq(mouse.pointer(), POINTER.RESIZE_V)
end

-- links in *Help*
do
  local win = fresh("x")
  local help = buffer.get_or_create("*Help*", { special = true })
  require("edit").insert(help, 0, "see mouse_yank_primary here\n", { undo = false })
  help._help_links = { { start = 4, finish = 22, kind = "command", target = "mouse_yank_primary" } }
  win.view:set_buffer(help)
  buffer.set_current(help)
  window.layout()
  window.sync_all()
  local lx, ly = click_pos(win, 0, 10)
  local ox, oy = click_pos(win, 0, 1)
  hover(lx, ly)
  H.eq(mouse.pointer(), POINTER.HAND)
  hover(ox, oy)
  H.eq(mouse.pointer(), POINTER.TEXT)
  -- dragging from a link selects instead
  down(lx, ly)
  move(ox, oy)
  up(ox, oy)
  H.ok(win.view:selection(), "dragged")
  H.ok(help._help_links, "not followed")
  click(lx, ly)
  H.ok(help:text():find("mouse_yank_primary is", 1, true)
    or help:text():find("Insert the primary selection", 1, true), help:text())
end

-- the completion list overlay: hover, click, wheel, padding and a drag from text
do
  local completion_list = require "completion_list"
  local names = { "apple", "apricot", "banana", "cherry", "grape", "lemon", "melon", "peach" }
  local source = {
    category = "name",
    sort = "alpha",
    candidates = function()
      local out = {}
      for i, name in ipairs(names) do out[i] = { text = name } end
      return out
    end,
  }
  local win = fresh("text\nsecond line\nthird line\nfourth line")
  local result = "unset"
  vars.set("completion_count", 3)
  vars.set("mouse_wheel_scroll_lines", 1)
  commands.run(function() result = minibuffer.read("Pick", { source = source }) end)
  window.layout()
  window.sync_all()
  local rect = completion_list.rect()
  local st = completion_list.state()
  H.ok(rect and st, "listed without Tab")
  local m = core.ui.metrics()
  local pad = math.floor((rect.h - #st.rows * m.line_h) / 2)
  H.ok(rect.h <= math.floor((m.fb_h - m.echo_h) / 2), "at most half the space above the prompt")
  H.eq(#st.rows, 3, "completion_count rows")
  local function row_y(i)
    return rect.y + pad + (i - 0.5) * m.line_h
  end
  local function row_x()
    return rect.x + core.ui.scale_px(require("vars").get("ui.pad_x")) + m.char_w
  end
  local hover = event(EV.MOUSE_MOVE, row_x(), row_y(1), 0)
  H.dispatch(hover)
  H.eq(mouse.pointer(), POINTER.HAND, "hand over a row")
  H.dispatch(event(EV.MOUSE_MOVE, rect.x + 2, rect.y + 1, 0))
  H.eq(mouse.pointer(), POINTER.ARROW, "arrow in the padding")
  -- hover off the list, then select the first row and click the second
  H.dispatch(event(EV.MOUSE_MOVE, 5, 5, 0))
  H.keys("down")
  H.eq(H.selected(), "apple")
  local win_point = win.view:point()
  click(row_x(), row_y(2))
  H.eq(result, "apricot", "click accepts the candidate as Enter")
  H.eq(minibuffer.active(), nil, "prompt accepted")
  H.eq(completion_list.owner(), nil, "list closed")
  H.eq(window.current(), win, "selected window kept")
  H.eq(win.view:point(), win_point, "window point untouched")

  -- wheel scrolls the candidates; selection stays in the visible part; the window under it stays
  local selected_texts = {}
  commands.run(function()
    result = minibuffer.read("Pick2", {
      source = source,
      on_select = function(text) selected_texts[#selected_texts + 1] = text end,
    })
  end)
  window.layout()
  window.sync_all()
  H.eq(#selected_texts, 1)
  H.eq(selected_texts[1], "", "on_select runs once on open")
  H.keys("down")
  H.eq(#selected_texts, 2)
  H.eq(selected_texts[2], "apple")
  local vscroll = win.view.scroll_line
  scroll(row_x(), row_y(1), -1)
  H.eq(completion_list.state().first, 2, "wheel down one row")
  H.eq(completion_list.state().rows[1], "apricot")
  H.eq(H.selected(), "apricot", "selection stays inside the visible rows")
  H.eq(#selected_texts, 3, "wheel calls on_select once when the answer changes")
  H.eq(selected_texts[3], "apricot")
  H.eq(win.view.scroll_line, vscroll, "window under the list not scrolled")
  scroll(row_x(), row_y(1), 1)
  H.eq(completion_list.state().first, 1, "wheel up")
  H.eq(H.selected(), "apricot", "selection still visible")
  H.eq(#selected_texts, 3, "wheel with the answer unchanged does not call on_select")
  -- a press in the padding is swallowed
  local before = completion_list.state().first
  click(rect.x + 2, rect.y + 1)
  H.ok(minibuffer.active(), "padding click does nothing")
  H.eq(completion_list.state().first, before)
  H.eq(win.view:point(), win_point)
  -- a drag that started in the window text is not disturbed by the list
  local tx, ty = click_pos(win, 0, 1)
  local ex, ey = row_x(), row_y(2)
  local anchor = core.ui.pos_at(win.view.id, tx, ty)
  down(tx, ty)
  move(ex, ey)
  up(ex, ey)
  H.ok(minibuffer.active(), "drag over the list did not accept a candidate")
  H.ok(win.view:selection(), "the text drag selected")
  H.eq(win.view:raw_mark(), anchor)
  H.keys("C-g")
  H.eq(minibuffer.active(), nil)
end

-- wheel: lines per step, and sideways with Shift
do
  local win = fresh(lines(100) .. "\n" .. ("w"):rep(300))
  local v = win.view
  vars.set("smooth_scroll", false)
  vars.set("mouse_wheel_scroll_lines", 5)
  scroll(50, 50, -1)
  H.eq(v.scroll_line, 5)
  scroll(50, 50, 1)
  H.eq(v.scroll_line, 0)
  v.scroll_line = 90
  window.sync_all()
  local ev = event(EV.SCROLL, 50, 50, 0, MOD.SHIFT)
  ev.dy = -1
  H.dispatch(ev)
  H.eq(v.scroll_line, 90, "Shift scrolls sideways only")
  H.eq(v.scroll_x, 5 * m.char_w)
  ev = event(EV.SCROLL, 50, 50, 0, MOD.SHIFT)
  ev.dy = 1
  H.dispatch(ev)
  H.eq(v.scroll_x, 0)
  vars.reset("mouse_wheel_scroll_lines")
  vars.reset("smooth_scroll")
end

-- scrollbar drag with wrap, folds, and narrowing
do
  local fold = require "fold"
  local modes = require "modes"
  local narrow = require "narrow"

  local function drag_check(v, tag)
    v.scroll_line, v.scroll_row_byte, v.scroll_y_px = 0, 0, 0
    v.follow = false
    v:sync()
    local bx, bw, top, h, ty, th = core.ui.scrollbar(v.id)
    H.ok(bx ~= nil, tag .. " has scrollbar")
    local gx = bx + math.floor(bw / 2)
    down(gx, ty + 2)
    local prev_y = ty
    for _, frac in ipairs { 0.25, 0.5, 0.75, 1.0 } do
      local want = math.floor(top + (h - th) * frac)
      H.dispatch(event(EV.MOUSE_MOVE, gx, want + 2, 1))
      v:sync()
      local _, _, _, _, got_y = core.ui.scrollbar(v.id)
      H.ok(got_y >= prev_y, tag .. " thumb monotonic at " .. frac)
      H.ok(math.abs(got_y - want) <= 8, tag .. " thumb near want at " .. frac
        .. " (want=" .. want .. " got=" .. got_y .. ")")
      H.eq(v.scroll_row_byte, 0, tag .. " row_byte reset to 0")
      H.eq(v.scroll_y_px, 0, tag .. " y_px reset to 0")
      prev_y = got_y
    end
    up(gx, top + h)
    return prev_y, top + h - th
  end

  -- Wrapped lines: dragging to bottom reaches near end of logical lines.
  local wlines = {}
  for i = 1, 100 do wlines[i] = i .. " " .. string.rep("word ", 60) end
  local win = fresh(table.concat(wlines, "\n"))
  modes.enable_minor(win.view.buf, "visual-line-mode")
  win.view:sync()
  local got_bottom, want_bottom = drag_check(win.view, "wrap")
  H.eq(got_bottom, want_bottom, "wrap scrollbar reaches bottom")
  H.eq(win.view.scroll_line, 100 - win.view:visible_lines(), "wrap drag reaches final scroll_line")
  modes.disable_minor(win.view.buf, "visual-line-mode")

  -- Folded lines: thumb tracks smoothly without jumping backward/forward.
  local flines = {}
  for i = 1, 400 do flines[i] = "line " .. i end
  win = fresh(table.concat(flines, "\n"))
  for i = 0, 7 do fold.close(win.view, i * 40 + 1, i * 40 + 35) end
  win.view:sync()
  got_bottom, want_bottom = drag_check(win.view, "folded")
  H.eq(got_bottom, want_bottom, "folded scrollbar reaches bottom")
  fold.open_all(win.view)

  -- Narrowed buffer: scrollbar stays within narrowed line bounds.
  local b = win.view.buf
  narrow.narrow(b, b:line_to_byte(50), b:line_to_byte(200))
  win.view:sync()
  local bx, bw, top, h, ty, th = core.ui.scrollbar(win.view.id)
  H.ok(bx ~= nil, "narrowed view has scrollbar")
  local gx = bx + math.floor(bw / 2)
  down(gx, ty + 2)
  H.dispatch(event(EV.MOUSE_MOVE, gx, top + h - th + 2, 1))
  win.view:sync()
  H.ok(win.view.scroll_line >= 50 and win.view.scroll_line <= 200, "narrowed scrollbar stays in bounds")
  up(gx, top + h)
  narrow.widen(b)
end

-- resize / display scale change during an active drag cancels the drag so
-- stale old-scale grab offsets cannot jump dividers or scrollbars
do
  local win = fresh(lines(50))
  local right = window.split("right")
  window.layout()
  local before = right.rect.x
  H.dispatch(event(EV.MOUSE_DOWN, before, 40, 1))
  local rev = event(EV.RESIZE, m.fb_w, m.fb_h, 0)
  H.dispatch(rev)
  H.dispatch(event(EV.MOUSE_MOVE, before + 120, 40, 1))
  H.dispatch(event(EV.MOUSE_UP, before + 120, 40, 1))
  H.eq(right.rect.x, before, "resize mid-drag cancels active divider drag")
  window.delete_others(win)
end
