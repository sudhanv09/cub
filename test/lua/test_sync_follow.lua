-- View:sync keeps point visible when row geometry changes, and an unchanged
-- view does nothing per redisplay.
local H = dofile("test/lua/helpers.lua")
local core = require "core"
local screen = require "screen"
local buffer = require "buffer"
local view = require "view"
local decor = require "decor"
local faces = require "faces"

local S = screen.open { width = 500, height = 360, font_px = 16 }
faces.define("tall3x", { scale = 3.0 })
faces.define("dyn", { fg = 0x88ccff })

H.set_text(string.rep("0123456789\n", 30), 0)
local buf, v = buffer.current(), view.current()
local line13 = buf:line_to_byte(12)

local function visible(what)
  local cursor = S.dump():match("  cursor [^\n]+")
  H.ok(cursor and cursor:find(" y=", 1, true), what .. ": " .. tostring(cursor))
end

local function reset()
  decor.clear(buf, "t")
  faces.define("dyn", { fg = 0x88ccff })
  v:set_point(0)
  v:sync()
end

-- Point and the spans change before the same redisplay.
v:sync()
decor.set(buf, "t", { { start = 0, finish = line13, face = "tall3x" } })
v:set_point(line13)
v:sync()
visible("spans and point")

-- Only the spans change.
reset()
v:set_point(line13)
v:sync()
decor.set(buf, "t", { { start = 0, finish = line13, face = "tall3x" } })
v:sync()
visible("decor.set alone")

-- Only a face changes.
reset()
decor.set(buf, "t", { { start = 0, finish = line13, face = "dyn" } })
v:set_point(line13)
v:sync()
faces.define("dyn", { fg = 0x88ccff, scale = 3.0 })
v:sync()
visible("faces.define alone")

-- Horizontal: a scaled span ahead of point on a long line.
reset()
H.set_text(string.rep("abcdefghij", 20), 45)
v:sync()
decor.set(buf, "t", { { start = 0, finish = 45, face = "tall3x" } })
v:sync()
local x = tonumber(S.dump():match("  cursor [^\n]- x=(%-?%d+)"))
H.ok(x and x >= 0 and x < 500, "scaled text scrolls sideways to point, x=" .. tostring(x))

-- An unchanged view pushes nothing and allocates nothing.
v:sync()
local pushes, saved = 0, {}
for _, name in ipairs({ "view_set", "set_layout_spans", "set_spans", "ensure_visible", "view_mode_line" }) do
  saved[name] = core.ui[name]
  core.ui[name] = function(...)
    pushes = pushes + 1
    return saved[name](...)
  end
end
v:sync()
H.eq(pushes, 0, "calls into core from an unchanged view")
for name, fn in pairs(saved) do core.ui[name] = fn end

jit.off()
v:sync()
collectgarbage()
collectgarbage("stop")
local before = collectgarbage("count")
for _ = 1, 1000 do v:sync() end
local grown = (collectgarbage("count") - before) * 1024
collectgarbage("restart")
jit.on()
H.ok(grown < 1000, "1000 syncs of an unchanged view allocated " .. grown .. " bytes")
S.close()
