-- main: entry module. Loads init, defines the global cub_dispatch(ev) called by
-- C3 once per normalized event (ev is a CubEvent*).
--
-- Routing: KEY/TEXT -> keymap.handle; SCROLL -> view.current():scroll(lines) with
-- lines = -dy * 3 rounded away from zero (wheel up scrolls up); RESIZE -> window.layout()
-- (new rects, every view invalidated); CLOSE -> command "quit" (core.sys.quit when
-- undefined); TIMER -> timer.fire(); MOUSE_* and FOCUS ignored. After every event every
-- visible view is synced (window.sync_all) and a redraw is requested. An error while
-- routing is shown on the echo line.
local core = require "core"
local ffi = core.ffi

require "faces" -- face ids (mode_line = 1, mode_line_inactive = 2) exist before the first frame
require "init"
require "cmd.windows"

local keymap = require "keymap"
local commands = require "commands"
local timer = require "timer"
local view = require "view"
local echo = require "echo"
local window = require "window"

window.init(view.current())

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
    window.layout()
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
  local sok, serr = pcall(window.sync_all)
  if not sok then echo.error(tostring(serr)) end
  core.ui.redraw()
end
