-- main: entry module. Loads init, defines the global cub_dispatch(ev) called by
-- C3 once per normalized event (ev is a CubEvent*).
--
-- Routing: KEY/TEXT -> keymap.handle; SCROLL -> view.current():scroll(lines) with
-- lines = -dy * 3 rounded away from zero (wheel up scrolls up); RESIZE -> redraw;
-- CLOSE -> command "quit" (core.sys.quit when undefined); TIMER -> timer.fire();
-- MOUSE_* and FOCUS ignored in 0.2. After every event the current view is synced and a
-- redraw is requested. An error while routing is shown on the echo line.
local core = require "core"
local ffi = core.ffi

require "init"

local keymap = require "keymap"
local commands = require "commands"
local timer = require "timer"
local view = require "view"
local echo = require "echo"

local EV = core.EV

local function scroll_lines(dy)
  local lines = -dy * 3
  if lines > 0 then return math.ceil(lines) end
  return math.floor(lines)
end

local function route(ev)
  local kind = ev.kind
  if kind == EV.KEY or kind == EV.TEXT then
    keymap.handle(ev)
  elseif kind == EV.SCROLL then
    local lines = scroll_lines(ev.dy)
    local v = view.current()
    if v and lines ~= 0 then v:scroll(lines) end
  elseif kind == EV.RESIZE then
    local v = view.current()
    if v then v:invalidate() end
  elseif kind == EV.CLOSE then
    if commands.get("quit") then commands.run("quit") else core.sys.quit() end
  elseif kind == EV.TIMER then
    timer.fire()
  end
end

function cub_dispatch(ev)
  ev = ffi.cast("CubEvent*", ev)
  local ok, err = pcall(route, ev)
  if not ok then echo.error(tostring(err)) end
  local v = view.current()
  if v then
    local sok, serr = pcall(v.sync, v)
    if not sok then echo.error(tostring(serr)) end
  end
  core.ui.redraw()
end
