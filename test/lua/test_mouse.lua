-- mouse: clicks, drags, wheel scrolling and minibuffer clicks through cub_dispatch.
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

local EV = core.EV
local MOD = core.MOD
local VIEW = core.ui.VIEW

local function event(kind, x, y, button, mods)
  local ev = ffi.new("CubEvent")
  ev.kind = kind
  ev.x = x
  ev.y = y
  ev.button = button or 0
  ev.mods = mods or 0
  ev.time_ms = core.sys.now()
  return ev
end

local function down(x, y, mods) H.dispatch(event(EV.MOUSE_DOWN, x, y, 1, mods)) end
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
H.dispatch(event(EV.MOUSE_DOWN, x, y, 1))
H.dispatch(event(EV.MOUSE_UP, x, y, 1))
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

-- middle and right buttons are ignored
H.dispatch(event(EV.MOUSE_DOWN, w1.rect.x + 20, w1.rect.y + 20, 2))
H.dispatch(event(EV.MOUSE_DOWN, w1.rect.x + 20, w1.rect.y + 20, 3))
H.dispatch(event(EV.MOUSE_UP, w1.rect.x + 20, w1.rect.y + 20, 2))
H.dispatch(event(EV.MOUSE_UP, w1.rect.x + 20, w1.rect.y + 20, 3))
H.ok(window.current() == w0, "middle/right buttons keep selection")
H.eq(w0.view:point(), w0_point, "middle/right buttons keep point")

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
