-- smooth_scroll: frame-paced vertical pixel scrolling for wheel and touchpad events.
--
-- Variables
--   smooth_scroll        (boolean, default true)  animate vertical wheel scrolling smoothly
--   smooth_scroll_lines  (number, default 3)      lines scrolled per wheel notch (min 0.5)
--
-- API
--   smooth_scroll.wheel(v, dy)      handle vertical EV.SCROLL delta (positive dy = up)
--   smooth_scroll.cancel(v)         cancel any pending animation on view v
--   smooth_scroll.cancel_all()      cancel all animations and release the frame timer
--   smooth_scroll.active(v?) -> bool
local core = require "core"
local timer = require "timer"
local vars = require "vars"
local hooks = require "hooks"

local M = {}

local TICK_MS = 16
local EASE = 0.35

local states = setmetatable({}, { __mode = "k" }) -- view -> { rem_px, frac_px }
local fracs = setmetatable({}, { __mode = "k" })  -- view -> sub-pixel fractional remainder
local timer_handle = nil
local animating = false

local function round_away(x)
  if x >= 0 then return math.floor(x + 0.5) end
  return math.ceil(x - 0.5)
end

local function scroll_steps(delta, mult)
  local steps = -delta * mult
  if steps > 0 then return math.ceil(steps) end
  return math.floor(steps)
end

local function has_active()
  return next(states) ~= nil
end

local function stop_timer_if_idle()
  if timer_handle and not has_active() then
    local h = timer_handle
    timer_handle = nil
    timer.cancel(h)
  end
end

function M.cancel(v)
  if v then
    fracs[v] = nil
    if states[v] then
      states[v] = nil
      stop_timer_if_idle()
    end
  end
end

function M.cancel_all()
  for v in pairs(states) do states[v] = nil end
  for v in pairs(fracs) do fracs[v] = nil end
  if timer_handle then
    local h = timer_handle
    timer_handle = nil
    timer.cancel(h)
  end
end

function M.active(v)
  if v then return states[v] ~= nil end
  return has_active()
end

local is_chrome_view, cannot_scroll_vertically

local function apply_px(v, px)
  if px == 0 then return false end
  if is_chrome_view(v) or cannot_scroll_vertically(v) then
    if v and v.scroll_y_px ~= 0 then
      v.scroll_line = 0
      v.scroll_row_byte = 0
      v.scroll_y_px = 0
      v:push()
    end
    return false
  end
  local l0, r0, y0 = v.scroll_line, v.scroll_row_byte, v.scroll_y_px
  local prev = animating
  animating = true
  local ok, err = pcall(v.scroll_by_px, v, px)
  animating = prev
  if not ok then error(err, 0) end
  return v.scroll_line ~= l0 or v.scroll_row_byte ~= r0 or v.scroll_y_px ~= y0
end

local function step_view(v, st)
  local rem = st.rem_px
  if math.abs(rem) == 0 then
    states[v] = nil
    return
  end
  local step
  if math.abs(rem) <= 2 then
    step = rem
  else
    step = round_away(rem * EASE)
    if step == 0 then
      step = rem > 0 and 1 or -1
    elseif math.abs(step) < 2 then
      step = rem > 0 and 2 or -2
    end
    if math.abs(step) >= math.abs(rem) then step = rem end
  end
  local moved = apply_px(v, step)
  if not moved then
    -- Hit top or bottom clamp: stop animating so no idle timer remains.
    states[v] = nil
    return
  end
  st.rem_px = rem - step
  if st.rem_px == 0 then states[v] = nil end
end

local schedule_tick

local function tick()
  timer_handle = nil
  local list = {}
  for v in pairs(states) do list[#list + 1] = v end
  for i = 1, #list do
    local v = list[i]
    local st = states[v]
    if st then
      local ok, err = pcall(step_view, v, st)
      if not ok then
        states[v] = nil
        require("echo").error("smooth_scroll: " .. tostring(err))
      end
    end
  end
  if has_active() then schedule_tick() end
end

schedule_tick = function()
  if timer_handle or not has_active() then return end
  timer_handle = timer.after(TICK_MS, tick)
end

vars.define("smooth_scroll", {
  default = true,
  type = "boolean",
  on_change = function(val)
    if not val then M.cancel_all() end
  end,
  doc = "Animate vertical mouse/touchpad scrolling smoothly.",
})

vars.define("smooth_scroll_lines", {
  default = 3,
  type = { number = { min = 0.5 } },
  doc = "Lines scrolled per wheel notch.",
})

is_chrome_view = function(v)
  if not v or not v.buf then return true end
  local name = v.buf.name
  if type(name) == "string" and name:sub(1, 1) == " " then return true end
  local win_mod = package.loaded.window
  if win_mod and win_mod.minibuffer_view and win_mod.minibuffer_view() == v then return true end
  return false
end

cannot_scroll_vertically = function(v)
  if not v or not v.buf then return true end
  local lc = v.buf:line_count()
  if lc <= 1 then
    if not v.wrap then return true end
    v:push()
    local _, e = core.ui.visual_line_bounds(v.id, 0)
    if e >= v.buf:len() then return true end
  end
  return false
end

function M.wheel(v, dy, per_step)
  if not v or not dy or dy == 0 or is_chrome_view(v) then return end
  if cannot_scroll_vertically(v) then
    M.cancel(v)
    if v.scroll_y_px ~= 0 or v.scroll_line ~= 0 then
      v.scroll_line = 0
      v.scroll_row_byte = 0
      v.scroll_y_px = 0
      v:push()
    end
    return
  end
  local smooth_lines = vars.get("smooth_scroll_lines")
  local lines = (smooth_lines and smooth_lines ~= 3) and smooth_lines or per_step or smooth_lines or 3
  if not vars.get("smooth_scroll") then
    M.cancel(v)
    local steps = scroll_steps(dy, lines)
    if steps ~= 0 then v:scroll(steps) end
    return
  end
  local line_h = math.max(1, core.ui.metrics().line_h)
  local delta = -dy * lines * line_h
  local abs_dy = math.abs(dy)
  -- Fractional touchpad delta: apply immediate sub-line pixel offset while
  -- preserving sub-pixel remainders across slow gestures (with no timer).
  if abs_dy < 1 then
    local st = states[v]
    local frac = (fracs[v] or 0) + (st and st.frac_px or 0) + delta
    local px = frac >= 0 and math.floor(frac) or math.ceil(frac)
    M.cancel(v)
    if px ~= 0 then
      apply_px(v, px)
      frac = frac - px
    end
    if math.abs(frac) >= 1e-6 then
      fracs[v] = frac
    end
    return
  end
  -- Discrete wheel notch: accumulate target pixel offset and step smoothly.
  local st = states[v]
  if not st then
    st = { rem_px = 0, frac_px = fracs[v] or 0 }
    fracs[v] = nil
    states[v] = st
  end
  local total = st.rem_px + st.frac_px + delta
  local target = round_away(total)
  st.rem_px = target
  st.frac_px = total - target
  if st.rem_px == 0 then
    states[v] = nil
    stop_timer_if_idle()
    return
  end
  step_view(v, st)
  if has_active() then
    schedule_tick()
  else
    stop_timer_if_idle()
  end
end

hooks.add("view_set_point", function(v) M.cancel(v) end)
hooks.add("view_buffer_changed", function(v) M.cancel(v) end)
hooks.add("view_destroyed", function(v) M.cancel(v) end)
hooks.add("view_scrolled", function(v)
  if not animating then M.cancel(v) end
end)

return M
