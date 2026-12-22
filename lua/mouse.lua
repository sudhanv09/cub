-- mouse: pointer events for windows and the minibuffer row.
--
-- API
--   mouse.handle(ev)                handles MOUSE_DOWN, MOUSE_UP, MOUSE_MOVE, SCROLL and FOCUS
--   mouse.window_at(x, y) -> target, part
--       target is a window (a leaf of window.list()), "minibuffer" (the bottom row while a
--       minibuffer is shown), or nil; part is "text" or "mode_line". The mode line is the
--       bottom core.ui.metrics().mode_h pixels of a window rect. Layout is refreshed first.
--
-- Behaviour
--   Left press in a window's text selects that window (window.select, so an active
--   minibuffer stays current and only the selected window changes), deactivates the mark,
--   places point at core.ui.pos_at and remembers the press as a drag anchor. Left press on
--   a mode line only selects the window. Left press in the minibuffer row while a minibuffer
--   is active places point in the minibuffer view. Shift+left press extends the region from
--   the current point to the click. Middle and right buttons are ignored.
--   With the left button held after a press in text, pointer motion sets a persistent mark
--   at the anchor (only once the pointer leaves the anchor position) and moves point to
--   pos_at of the same view, clamped to that view's rect when the pointer leaves it.
--   Left release ends the drag; a FOCUS event with button == 0 (focus out) clears it too.
--   SCROLL scrolls the window under the pointer (not the selected one) by -dy * 3 lines and
--   -dx * 3 columns (positive dy is up, positive dx is left), rounded away from zero; with
--   no window under the pointer it scrolls the selected window. Keymap state is left
--   untouched.
local core = require "core"
local window = require "window"
local view = require "view"
local smooth_scroll = require "smooth_scroll"

local M = {}

local EV = core.EV
local MOD_SHIFT = core.MOD.SHIFT
local SHOW_MODE_LINE = core.ui.VIEW.SHOW_MODE_LINE
local band = bit.band

-- Active left-button drag: { view, anchor, win?, minibuffer? }.
local drag = nil

-- Lines (or columns) to scroll for a wheel delta.
local function scroll_steps(delta)
  local steps = -delta * 3
  if steps > 0 then return math.ceil(steps) end
  return math.floor(steps)
end

local function ensure_layout(m)
  local area = 0
  local complete = true
  for _, win in ipairs(window.list()) do
    local r = win.rect
    if not r then
      complete = false
      break
    end
    area = area + r.w * r.h
  end
  if not complete or area ~= m.fb_w * math.max(0, m.fb_h - m.echo_h) then window.layout() end
end

function M.window_at(x, y)
  local m = core.ui.metrics()
  ensure_layout(m)
  if window.minibuffer_view() then
    local my = m.fb_h - m.echo_h
    if x >= 0 and x < m.fb_w and y >= my and y < my + m.echo_h then
      return "minibuffer", "text"
    end
  end
  for _, win in ipairs(window.list()) do
    local r = win.rect
    if x >= r.x and x < r.x + r.w and y >= r.y and y < r.y + r.h then
      if band(r.flags, SHOW_MODE_LINE) ~= 0 and y >= r.y + r.h - m.mode_h then
        return win, "mode_line"
      end
      return win, "text"
    end
  end
  return nil, nil
end

-- Sets point for a press at (x, y) in v and returns the position the drag anchors at.
local function press_view(v, x, y, mods)
  local pos = core.ui.pos_at(v.id, x, y)
  if band(mods, MOD_SHIFT) ~= 0 then
    local anchor = v.mark_active and v:raw_mark() or v:point()
    v:set_point(pos, { extend = true })
    return anchor
  end
  v:deactivate_mark()
  v:set_point(pos)
  return pos
end

local function drag_alive()
  if not drag then return false end
  if drag.minibuffer then
    if window.minibuffer_view() ~= drag.view then
      drag = nil
      return false
    end
  elseif drag.win.deleted then
    drag = nil
    return false
  end
  return true
end

local function press(ev)
  local target, part = M.window_at(ev.x, ev.y)
  if target == "minibuffer" then
    local mbv = window.minibuffer_view()
    if part == "text" and mbv then
      local anchor = press_view(mbv, ev.x, ev.y, ev.mods)
      drag = { view = mbv, anchor = anchor, minibuffer = true }
      return
    end
  elseif target then
    window.select(target)
    if part == "text" then
      local anchor = press_view(target.view, ev.x, ev.y, ev.mods)
      drag = { view = target.view, anchor = anchor, win = target }
      return
    end
  end
  drag = nil
end

local function move(ev)
  if ev.button ~= 1 or not drag_alive() then return end
  local v = drag.view
  local pos = core.ui.pos_at(v.id, ev.x, ev.y)
  if pos ~= drag.anchor then v:set_mark(drag.anchor, true) end
  v:set_point(pos)
end

local function scroll(ev)
  local target = M.window_at(ev.x, ev.y)
  local v
  if target and target ~= "minibuffer" then
    v = target.view
  else
    local win = window.current()
    v = win and win.view or view.current()
  end
  if not v then return end
  local cols = scroll_steps(ev.dx)
  if ev.dy ~= 0 then smooth_scroll.wheel(v, ev.dy) end
  if cols ~= 0 then v:scroll_columns(cols) end
end

function M.handle(ev)
  local kind = ev.kind
  if kind == EV.MOUSE_DOWN then
    if ev.button == 1 then press(ev) end
  elseif kind == EV.MOUSE_UP then
    if ev.button == 1 then drag = nil end
  elseif kind == EV.MOUSE_MOVE then
    move(ev)
  elseif kind == EV.SCROLL then
    scroll(ev)
  elseif kind == EV.FOCUS then
    if ev.button == 0 then drag = nil end
  end
end

return M
