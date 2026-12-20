-- main: entry module. Loads init, defines the global cub_dispatch(ev) called by
-- C3 once per normalized event (ev is a CubEvent*).
-- SKELETON (wave 2, slice "loop"): replace the implementation, keep the API.
--
-- Routing: KEY/TEXT -> keymap.handle; SCROLL -> view.current():scroll(lines);
-- RESIZE -> redraw; CLOSE -> command "quit" (or core.sys.quit if undefined);
-- TIMER -> timer.fire(); MOUSE_* and FOCUS ignored in 0.2. After every event the
-- current view is synced and a redraw is requested.
local core = require "core"
local ffi = core.ffi

require "init"

local keymap = require "keymap"
local view = require "view"

function cub_dispatch(ev)
  ev = ffi.cast("CubEvent*", ev)
  if ev.kind == core.EV.KEY or ev.kind == core.EV.TEXT then
    keymap.handle(ev)
  elseif ev.kind == core.EV.CLOSE then
    core.sys.quit()
  end
  local v = view.current()
  if v then v:sync() end
  core.ui.redraw()
end
