-- Integration tests across 0.4.6 features: wrap + fold + narrow + smooth scroll + decor + follow.
local H = dofile("test/lua/helpers.lua")
local core = require "core"
local window = require "window"
local buffer = require "buffer"
local decor = require "decor"
local fold = require "fold"
local narrow = require "narrow"
local vars = require "vars"
local modes = require "modes"

-- 1. Fold + Narrow together: vertical motion respects both narrow bounds and closed folds.
do
  local text = table.concat({
    "outside 0",
    "fn keep() {",
    "  body 1",
    "  body 2",
    "}",
    "after fold",
    "outside 6",
  }, "\n")
  H.set_text(text, 0)
  local buf = H.buf()
  local v = H.view()
  local lo = buf:line_to_byte(1)
  local _, hi = buf:line_bounds(5)
  narrow.narrow(buf, lo, hi)
  v:set_point(lo)
  v:sync()

  -- Fold lines 1..4 inside narrowed region.
  H.keys("C-c f c")
  H.eq(#fold.ranges(v), 1, "fold closed inside narrow")
  H.keys("C-n")
  H.eq(buf:byte_to_line(H.point()), 5, "C-n skips fold and lands on line 5")
  H.keys("C-n")
  H.eq(buf:byte_to_line(H.point()), 5, "C-n stays clamped at narrow end")
  H.keys("C-p")
  H.eq(buf:byte_to_line(H.point()), 1, "C-p skips back to fold header")
  H.keys("C-p")
  H.eq(buf:byte_to_line(H.point()), 1, "C-p stays clamped at narrow start")

  -- Search inside narrowed region still opens the fold it lands in.
  H.keys("C-s")
  H.type("body 2")
  H.keys("enter")
  H.eq(buf:byte_to_line(H.point()), 3, "isearch landed on body 2")
  H.eq(#fold.ranges(v), 0, "isearch opened the fold inside narrow")

  narrow.widen(buf)
  H.ok(not narrow.active(buf), "widened")
end

-- 2. Wrap + Fold + Decor together: wrapped lines after a closed fold keep spans visible.
do
  local lines = { "header {" }
  for i = 1, 20 do lines[#lines + 1] = "  hidden line " .. i end
  lines[#lines + 1] = "}"
  lines[#lines + 1] = string.rep("word ", 40) .. "TARGET"
  H.set_text(table.concat(lines, "\n"), 0)
  local buf = H.buf()
  local v = H.view()
  modes.enable_minor(buf, "visual-line-mode")
  v:set_point(0)
  H.keys("C-c f c")
  local target_pos = buf:find("TARGET", 0)
  decor.set(buf, "integ", { { start = target_pos, finish = target_pos + 6, face = "heading" } })
  v:sync()
  local vr = core.ui.visible_range(v.id)
  H.ok(vr.last_byte >= target_pos + 6, "visible_range reaches wrapped line past fold")
  modes.disable_minor(buf, "visual-line-mode")
  decor.clear(buf, "integ")
  fold.open_all(v)
end

-- 3. Smooth scroll + wrap: fractional touchpad scrolling advances sub-row y_px cleanly.
do
  local lines = {}
  for i = 1, 30 do lines[i] = string.rep("alpha beta gamma ", 10) end
  H.set_text(table.concat(lines, "\n"), 0)
  local buf = H.buf()
  local v = H.view()
  modes.enable_minor(buf, "visual-line-mode")
  vars.set("smooth_scroll", true)
  v:sync()
  local ev = core.ffi.new("CubEvent")
  ev.kind = core.EV.SCROLL
  ev.x, ev.y, ev.dy = 100, 100, -0.2
  ev.time_ms = core.sys.now()
  H.dispatch(ev)
  H.ok(v.scroll_y_px > 0 or v.scroll_row_byte > 0 or v.scroll_line > 0, "touchpad scrolled wrapped view")
  modes.disable_minor(buf, "visual-line-mode")
end
