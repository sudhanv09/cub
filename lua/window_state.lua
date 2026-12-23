-- window_state: remembered window geometry and maximized/fullscreen state.
--
-- API
--   window_state.sanitize(t) -> geom|nil   validated { width, height, maximized, fullscreen }
--   window_state.clamp(geom, sw, sh) -> geom  size limited to the screen (sw/sh > 0)
--   window_state.apply()                   restores the saved geometry on startup
--   window_state.note()                    captures the current geometry into the state table
--   window_state.attach()                  registers the on_save capture hook
--
-- Stored in the "window" state table (lua/state.lua). Headless (batch) runs never read or
-- write it. Sizes are logical window units; maximized/fullscreen are booleans.
local core = require "core"
local state = require "state"

local M = {}

local NAME = "window"
local MAX_DIM = 1000000

local function is_int(v)
  return type(v) == "number" and v == v and v ~= math.huge and v ~= -math.huge
    and v == math.floor(v)
end

-- Missing or corrupt values give nil (defaults are used).
function M.sanitize(t)
  if type(t) ~= "table" then return nil end
  local w, h = t.width, t.height
  if not is_int(w) or not is_int(h) or w <= 0 or h <= 0 or w > MAX_DIM or h > MAX_DIM then
    return nil
  end
  local fullscreen = t.fullscreen == true
  local maximized = (not fullscreen) and t.maximized == true
  return { width = w, height = h, maximized = maximized, fullscreen = fullscreen }
end

-- A saved size larger than the screen is limited to it.
function M.clamp(g, screen_w, screen_h)
  if not g then return nil end
  local w, h = g.width, g.height
  if is_int(screen_w) and screen_w > 0 and w > screen_w then w = screen_w end
  if is_int(screen_h) and screen_h > 0 and h > screen_h then h = screen_h end
  return { width = w, height = h, maximized = g.maximized, fullscreen = g.fullscreen }
end

function M.load()
  if core.sys.headless() then return nil end
  return M.sanitize(state.get(NAME))
end

function M.apply()
  if core.sys.headless() then return end
  local info = core.sys.window_info()
  if not info then return end
  local saved = M.load()
  if not saved then
    -- Even the default window is limited to the screen at the current scale.
    local g0 = M.clamp({ width = info.width, height = info.height }, info.screen_w, info.screen_h)
    if g0.width ~= info.width or g0.height ~= info.height then
      core.sys.window_resize(g0.width, g0.height)
    end
    return
  end
  local g = M.clamp(saved, info.screen_w, info.screen_h)
  core.sys.window_resize(g.width, g.height)
  if g.fullscreen or g.maximized then
    local want = g.fullscreen and core.WIN.FULLSCREEN or core.WIN.MAXIMIZED
    -- After the first frame, so the compositor has seen the restored normal size:
    -- this is the size it returns to when leaving fullscreen or maximized.
    require("timer").after(1, function() core.sys.window_set_state(want) end)
  end
end

local function capture()
  if core.sys.headless() then return end
  local info = core.sys.window_info()
  if not info then return end
  local w = info.normal_w > 0 and info.normal_w or info.width
  local h = info.normal_h > 0 and info.normal_h or info.height
  if not is_int(w) or not is_int(h) or w <= 0 or h <= 0 then return end
  local t = state.get(NAME)
  local maxed = info.state == core.WIN.MAXIMIZED
  local full = info.state == core.WIN.FULLSCREEN
  if t.width ~= w or t.height ~= h or (t.maximized == true) ~= maxed or (t.fullscreen == true) ~= full then
    t.width, t.height = w, h
    t.maximized = maxed
    t.fullscreen = full
    state.touch(NAME)
  end
end

function M.note()
  capture()
end

local attached = false

function M.attach()
  if attached then return end
  attached = true
  state.on_save(function() capture() end)
end

return M
