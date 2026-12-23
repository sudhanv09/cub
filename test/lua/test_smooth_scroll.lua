-- smooth_scroll: frame-paced wheel animation, fractional touchpad deltas, cancellation, idle timers.
local H = dofile("test/lua/helpers.lua")
local core = require "core"
local ffi = core.ffi
local vars = require "vars"
local timer = require "timer"
local buffer = require "buffer"
local window = require "window"
local smooth = require "smooth_scroll"

local function lines(n)
  local t = {}
  for i = 1, n do t[i] = "line " .. i end
  return table.concat(t, "\n")
end

local function scroll_ev(dy, x, y)
  local ev = ffi.new("CubEvent")
  ev.kind = core.EV.SCROLL
  ev.x = x or 50
  ev.y = y or 50
  ev.dy = dy
  ev.time_ms = core.sys.now()
  H.dispatch(ev)
end

local function fire_all()
  local now = core.sys.now()
  local steps = 0
  while timer.pending() > 0 and steps < 200 do
    now = now + 20
    timer.fire(now)
    steps = steps + 1
  end
  return steps
end

-- Track platform timer arming (0 means WAIT_FOREVER in src/app.c3).
local last_armed = nil
local real_set_timer = core.sys.set_timer
core.sys.set_timer = function(ms)
  last_armed = ms
  real_set_timer(ms)
end

local m = core.ui.metrics()
local line_h = m.line_h

-- Defaults and validation.
H.eq(vars.get("smooth_scroll"), true, "smooth_scroll defaults to true")
H.eq(vars.get("smooth_scroll_lines"), 3, "smooth_scroll_lines defaults to 3")
local ok, err = vars.set("smooth_scroll_lines", 0.2)
H.eq(ok, nil, "rejects smooth_scroll_lines < 0.5")
H.ok(err ~= nil, "validation error returned")
H.eq(vars.get("smooth_scroll_lines"), 3, "keeps previous value on invalid set")
H.eq(timer.pending(), 0, "no timer pending when idle")

-- Discrete wheel notch down animates smoothly and lands exactly on line 3.
H.set_text(lines(200), 0)
local v = H.view()
v.scroll_line, v.scroll_y_px = 0, 0
v:sync()
scroll_ev(-1)
H.eq(v.follow, false, "wheel stops follow")
local total_after_first = v.scroll_line * line_h + v.scroll_y_px
H.ok(total_after_first > 0 and total_after_first < 3 * line_h,
  "first frame scrolled partially: " .. total_after_first)
H.eq(timer.pending(), 1, "one animation timer scheduled")
H.ok(last_armed > 0 and last_armed <= 16, "frame-paced <= 16ms: " .. tostring(last_armed))

local ticks = fire_all()
H.ok(ticks >= 1, "took multiple frames to finish: " .. ticks)
H.eq(v.scroll_line, 3, "landed on exact target line")
H.eq(v.scroll_y_px, 0, "zero residual sub-line pixel offset")
H.eq(timer.pending(), 0, "zero timers pending after reaching target")
H.eq(last_armed, 0, "platform timer cleared when idle")

-- Wheel notch up animates back to line 0.
scroll_ev(1)
H.eq(timer.pending(), 1, "timer scheduled scrolling up")
fire_all()
H.eq(v.scroll_line, 0, "scrolled back to line 0")
H.eq(v.scroll_y_px, 0, "clean pixel offset at top")
H.eq(timer.pending(), 0, "idle after scrolling up")

-- Top clamp cancels immediately without leaving a timer.
scroll_ev(1)
H.eq(v.scroll_line, 0, "clamped at top")
H.eq(v.scroll_y_px, 0, "clamped pixel offset")
H.eq(timer.pending(), 0, "no timer when already clamped at top")

-- Bottom clamp stops animation cleanly with zero idle timers.
v.scroll_line, v.scroll_y_px = 199, 0
v:push()
scroll_ev(-1)
H.eq(v.scroll_line, 199, "clamped at bottom")
H.eq(v.scroll_y_px, 0, "clamped pixel offset at bottom")
H.eq(timer.pending(), 0, "no timer when already clamped at bottom")

-- Multiple rapid notches accumulate cleanly.
v.scroll_line, v.scroll_y_px = 0, 0
v:push()
scroll_ev(-1)
scroll_ev(-1)
fire_all()
H.eq(v.scroll_line, 6, "two notches scroll 6 lines")
H.eq(v.scroll_y_px, 0, "exact line boundary after two notches")
H.eq(timer.pending(), 0, "idle after accumulated scroll")

-- Fractional touchpad delta applies immediate sub-line pixel movement.
v.scroll_line, v.scroll_y_px = 0, 0
v:push()
scroll_ev(-0.2)
local sub_px = v.scroll_line * line_h + v.scroll_y_px
H.ok(sub_px > 0 and sub_px < line_h, "fractional touchpad delta moves sub-line: " .. sub_px)
H.eq(v.scroll_y_px, sub_px, "sub-line scroll_y_px set directly")
H.eq(timer.pending(), 0, "no timer pending after touchpad delta")

-- Small touchpad deltas accumulate sub-pixel remainders accurately.
v.scroll_line, v.scroll_y_px = 0, 0
v:push()
for _ = 1, 5 do scroll_ev(-0.2) end
H.eq(v.scroll_line * line_h + v.scroll_y_px, 3 * line_h, "5 x 0.2 notches = 3 full lines")
H.eq(timer.pending(), 0, "still idle")

-- Custom smooth_scroll_lines value.
H.eq(vars.set("smooth_scroll_lines", 5), true, "set smooth_scroll_lines = 5")
v.scroll_line, v.scroll_y_px = 0, 0
v:push()
scroll_ev(-1)
fire_all()
H.eq(v.scroll_line, 5, "custom notch size of 5 lines")
H.eq(v.scroll_y_px, 0, "exact line boundary")
vars.set("smooth_scroll_lines", 3)

-- Point motion cancels active animation and clears timer.
v.scroll_line, v.scroll_y_px = 0, 0
v:push()
scroll_ev(-1)
H.eq(timer.pending(), 1, "animating before key press")
H.keys("down")
H.eq(timer.pending(), 0, "point motion cancels animation timer")
H.eq(smooth.active(v), false, "view no longer animating")
H.eq(last_armed, 0, "platform timer cleared on cancel")

-- Buffer switch cancels active animation.
v.scroll_line, v.scroll_y_px = 0, 0
v:push()
scroll_ev(-1)
H.eq(timer.pending(), 1, "animating before buffer switch")
local other = buffer.new("other")
v:set_buffer(other)
H.eq(timer.pending(), 0, "buffer change cancels animation")
v:set_buffer(buffer.current())

-- Disabling smooth_scroll mid-animation cancels it and switches to instant line steps.
v.scroll_line, v.scroll_y_px = 0, 0
v:push()
scroll_ev(-1)
H.eq(timer.pending(), 1, "animating before disabling")
vars.set("smooth_scroll", false)
H.eq(timer.pending(), 0, "disabling smooth_scroll cancels timer")
v.scroll_line, v.scroll_y_px = 0, 0
v:push()
scroll_ev(-1)
H.eq(v.scroll_line, 3, "instant scroll when disabled")
H.eq(v.scroll_y_px, 0, "no sub-line offset when disabled")
H.eq(timer.pending(), 0, "no timer when disabled")
vars.set("smooth_scroll", true)

-- Destroying an animating view cancels its animation.
local w0 = window.current()
local w1 = window.split("right")
window.layout()
H.set_text(lines(200), 0)
w1.view:set_buffer(H.buf())
w1.view.scroll_line, w1.view.scroll_y_px = 0, 0
w1.view:push()
scroll_ev(-1, w1.rect.x + math.floor(w1.rect.w / 2), w1.rect.y + math.floor(w1.rect.h / 2))
H.eq(timer.pending(), 1, "split view animating")
window.delete(w1)
H.eq(timer.pending(), 0, "destroying view cancels animation")
H.eq(last_armed, 0, "platform timer cleared after destroy")

-- M5: 1-line buffer ignores fractional touchpad scroll so scroll_y_px stays 0.
H.set_text("only one line", 0)
v = H.view()
v.wrap = false
v.scroll_line, v.scroll_y_px = 0, 0
v:sync()
smooth.wheel(v, -0.1)
v:sync()
H.eq(v.scroll_line, 0, "1-line buffer scroll_line stays 0")
H.eq(v.scroll_y_px, 0, "1-line buffer scroll_y_px stays 0 after small touchpad delta")
smooth.wheel(v, -0.16)
v:sync()
H.eq(v.scroll_y_px, 0, "1-line buffer scroll_y_px stays 0 after second delta")

-- M5: minibuffer view is never scrolled even by small fractional deltas.
H.keys("M-x")
local mv = require("view").current()
H.type("abc")
mv:sync()
smooth.wheel(mv, -0.25)
mv:sync()
H.eq(mv.scroll_y_px, 0, "minibuffer scroll_y_px stays 0")
H.keys("C-g")

-- Typing during active animation cancels animation and brings point back into view.
H.set_text(lines(200), 0)
v = H.view()
v.scroll_line, v.scroll_y_px = 0, 0
v:set_point(0)
v:sync()
smooth.wheel(v, -1)
smooth.wheel(v, -1)
smooth.wheel(v, -1)
H.ok(smooth.active(v), "animation active before typing")
H.type("Z")
v:sync()
H.eq(smooth.active(v), false, "typing cancels animation")
H.eq(v.follow, true, "typing resumes follow")
H.eq(v.scroll_line, 0, "typing brings point line back into view")

-- Sub-pixel touchpad deltas (< 1px each) accumulate across events with no timer.
H.set_text(lines(200), 0)
v = H.view()
v.scroll_line, v.scroll_y_px = 0, 0
v:sync()
for _ = 1, 10 do
  smooth.wheel(v, -0.01) -- ~0.5-0.6 px per event (< 1 px individually)
end
v:sync()
H.ok(v.scroll_line > 0 or v.scroll_y_px > 0, "sub-pixel touchpad deltas accumulate to scroll")
H.eq(smooth.active(v), false, "sub-pixel touchpad accumulation leaves no active animation")
H.eq(timer.pending(), 0, "sub-pixel touchpad accumulation schedules no timer")

core.sys.set_timer = real_set_timer
