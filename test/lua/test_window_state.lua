-- Remembered window geometry: validation, clamping and batch isolation.
local core = require "core"
local H = dofile("test/lua/helpers.lua")
local eq = H.eq
local state = require "state"
local ws = require "window_state"

-- Valid and missing fields.
eq(ws.sanitize(nil), nil, "nil")
eq(ws.sanitize({}), nil, "missing")
eq(ws.sanitize("nope"), nil, "not a table")
eq(ws.sanitize({ width = 800 }), nil, "missing height")
local g = ws.sanitize({ width = 900, height = 600 })
eq(g.width, 900); eq(g.height, 600)
eq(g.maximized, false); eq(g.fullscreen, false)

g = ws.sanitize({ width = 800, height = 500, maximized = true })
eq(g.maximized, true); eq(g.fullscreen, false)
g = ws.sanitize({ width = 800, height = 500, fullscreen = true })
eq(g.fullscreen, true); eq(g.maximized, false)
g = ws.sanitize({ width = 800, height = 500, maximized = true, fullscreen = true })
eq(g.fullscreen, true); eq(g.maximized, false, "fullscreen wins")
eq(ws.sanitize({ width = 800, height = 500, maximized = "yes" }).maximized, false, "non-boolean flag")

-- Corrupt values are rejected.
for _, bad in ipairs {
  { width = 0, height = 600 }, { width = -10, height = 600 },
  { width = 900, height = 0 }, { width = "900", height = 600 },
  { width = 900.5, height = 600 }, { width = math.huge, height = 600 },
  { width = 0 / 0, height = 600 }, { width = 2000000, height = 600 },
} do
  eq(ws.sanitize(bad), nil, "corrupt geometry")
end

-- A saved size larger than the screen is limited.
local c = ws.clamp({ width = 2000, height = 1500, maximized = true }, 1280, 800)
eq(c.width, 1280); eq(c.height, 800); eq(c.maximized, true)
c = ws.clamp({ width = 900, height = 600 }, 1280, 800)
eq(c.width, 900); eq(c.height, 600, "smaller size unchanged")
c = ws.clamp({ width = 2000, height = 1500 }, 0, 0)
eq(c.width, 2000); eq(c.height, 1500, "unknown screen screen_w/h does not clamp")
c = ws.clamp({ width = 2000, height = 1500 }, -1, nil)
eq(c.width, 2000); eq(c.height, 1500, "invalid screen size does not clamp")
eq(ws.clamp(nil, 100, 100), nil, "no geometry")

-- Batch runs never read or write the window state, even with state forced on.
local src = state.dir
state.set_dir("build/test_window_state_tmp")
os.execute("rm -rf build/test_window_state_tmp && mkdir -p build/test_window_state_tmp")
state.enable("build/test_window_state_tmp")
ws.attach()
ws.note()
state.touch("window")
-- A corrupt or arbitrary file on disk is not read by a headless run.
local f = assert(io.open("build/test_window_state_tmp/window", "w"))
f:write("{ this is not valid")
f:close()
eq(ws.load(), nil, "headless load ignores the state file")
ws.note()
state.save_all()
state.reset()
-- load() again still nil in batch
eq(ws.load(), nil)
state.disable()
state.set_dir(src)
os.execute("rm -rf build/test_window_state_tmp")
