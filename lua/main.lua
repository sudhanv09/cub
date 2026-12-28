-- main: entry module. Loads init, defines the global cub_dispatch(ev) called by
-- C3 once per normalized event (ev is a CubEvent*).
--
-- Routing: KEY/TEXT -> keymap.handle; MOUSE_DOWN/UP/MOVE, SCROLL and FOCUS -> mouse.handle
-- (click/select/drag, wheel scrolling and focus-out drag cancellation, see mouse.lua), except
-- a hover (MOUSE_MOVE with no button), which goes to mouse.hover and nothing else;
-- RESIZE -> window.layout() (new rects, every view invalidated); CLOSE -> command "quit"
-- (state.save_all then core.sys.quit when undefined); TIMER -> timer.fire(); PROC -> proc.pump().
-- While a command waits in proc.run, proc.intercept holds input. After every event every visible
-- view is synced (window.sync_all) and a redraw is requested. An error while routing is
-- shown on the echo line. The pre_event hook runs before routing, post_event
-- between routing and syncing.
local core = require "core"
local ffi = core.ffi

-- Git tells its commit editor which repository it is committing to. Every git started from here
-- would work on that one, whatever directory it runs in.
ffi.cdef "int unsetenv(const char *name);"
for _, name in ipairs {
  "GIT_DIR", "GIT_WORK_TREE", "GIT_INDEX_FILE", "GIT_COMMON_DIR", "GIT_OBJECT_DIRECTORY",
  "GIT_ALTERNATE_OBJECT_DIRECTORIES", "GIT_PREFIX", "GIT_IMPLICIT_WORK_TREE",
} do
  ffi.C.unsetenv(name)
end

require "faces" -- face ids (mode_line = 1, mode_line_inactive = 2) exist before the first frame
local init = require "init"
require "cmd.windows"
local state = require "state"
state.attach()
local config = require "config"
local window_state = require "window_state"
window_state.attach()

local keymap = require "keymap"
local commands = require "commands"
local timer = require "timer"
local view = require "view"
local echo = require "echo"
local window = require "window"
local mouse = require "mouse"
local hooks = require "hooks"
local proc = require "proc"

-- Not view.current(): a startup prompt (recover autosave) makes that the minibuffer view.
window.init(init.view)
window_state.apply()

local EV = core.EV
local applied_scale = core.ui.display_scale()

local function sync_display_scale()
  local s = core.ui.display_scale()
  if s == applied_scale then return end
  view.rescale(s / applied_scale)
  applied_scale = s
  local ok, err = pcall(config.apply)
  if not ok then echo.error(tostring(err)) end
end

local function route(ev)
  local kind = ev.kind
  if kind == EV.KEY or kind == EV.TEXT then
    keymap.handle(ev)
  elseif kind == EV.MOUSE_DOWN or kind == EV.MOUSE_UP or kind == EV.MOUSE_MOVE
      or kind == EV.SCROLL or kind == EV.FOCUS then
    mouse.handle(ev)
  elseif kind == EV.RESIZE then
    mouse.cancel()
    sync_display_scale()
    window_state.note()
    window.layout()
  elseif kind == EV.DROP then
    local data = core.sys.drop_get()
    if data ~= "" then
      local paths = {}
      for p in data:gmatch("[^%z]+") do paths[#paths + 1] = p end
      init.open_dropped(paths)
    end
  elseif kind == EV.CLOSE then
    if commands.get("quit") then
      commands.run("quit")
    else
      state.save_all()
      core.sys.quit()
    end
  elseif kind == EV.TIMER then
    timer.fire()
  elseif kind == EV.PROC then
    proc.pump()
  end
end

function cub_dispatch(ev)
  ev = ffi.cast("CubEvent*", ev)
  if ev.kind == EV.MOUSE_MOVE and ev.button == 0 then
    -- Only the pointer shape follows a hover: no hooks, sync or redraw per motion.
    local ok, err = pcall(mouse.hover, ev)
    if not ok then echo.error(tostring(err)) end
    return
  end
  local macro = package.loaded["cmd.macro"]
  if macro and macro.intercept and macro.intercept(ev) then
    return
  end
  if proc.intercept(ev) then
    local sok, serr = pcall(window.sync_all)
    if not sok then echo.error(tostring(serr)) end
    core.ui.redraw()
    return
  end
  hooks.run("pre_event", ev)
  local ok, err = pcall(route, ev)
  if not ok then echo.error(tostring(err)) end
  hooks.run("post_event")
  local sok, serr = pcall(window.sync_all)
  if not sok then echo.error(tostring(serr)) end
  core.ui.redraw()
end
