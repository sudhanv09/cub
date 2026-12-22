-- Color themes: live switching, exact restoration, fallbacks and the init-file setting.
local H = dofile("test/lua/helpers.lua")
local core = require "core"
local config = require "config"
local faces = require "faces"
local themes = require "themes"
local vars = require "vars"

local defaults = core.ui.default_config.colors

-- Every face spec and color setting, as one comparable string.
local function look()
  local out = {}
  for _, f in ipairs(faces.list()) do
    local keys = {}
    for k in pairs(f.spec) do keys[#keys + 1] = k end
    table.sort(keys)
    local attrs = {}
    for _, k in ipairs(keys) do attrs[#attrs + 1] = k .. "=" .. tostring(f.spec[k]) end
    out[#out + 1] = f.name .. " {" .. table.concat(attrs, ",") .. "} " .. tostring(f.doc)
  end
  local names = {}
  for k in pairs(defaults) do names[#names + 1] = k end
  table.sort(names)
  for _, k in ipairs(names) do out[#out + 1] = k .. "=" .. vars.get("ui.colors." .. k) end
  return table.concat(out, "\n")
end

local function load(name)
  H.keys("M-x")
  H.type("load_theme")
  H.keys("enter")
  H.type(name)
  H.keys("enter")
end

H.eq(table.concat(themes.list(), " "), "dark high-contrast light")
local dark = look()
H.eq(vars.get("theme"), "dark")
for k, v in pairs(defaults) do H.eq(vars.get("ui.colors." .. k), v, "dark is the default look: " .. k) end

-- Completion, applied at once.
H.keys("M-x")
H.type("load_theme")
H.keys("enter")
H.type("li")
H.keys("tab enter")
H.eq(vars.get("theme"), "light")
H.eq(vars.get("ui.colors.bg"), 0xfbfbf8)
H.eq(faces.get("default").spec.bg, 0xfbfbf8)
H.eq(faces.get("default").spec.fg, vars.get("ui.colors.fg"))
H.eq(faces.get("link").spec.fg, 0x1d5cbf)
local light = look()
H.ok(light ~= dark)

load("high-contrast")
H.eq(faces.get("default").spec.bg, 0)
H.eq(faces.get("link").spec.fg, 0x6fd0ff)
load("light")
H.eq(look(), light, "a theme gives the same look each time")
load("dark")
H.eq(look(), dark, "dark restores every value")
load("high-contrast")
load("dark")
H.eq(look(), dark)

load("nonsense")
H.eq(vars.get("theme"), "dark")
H.ok(H.echo():find("Cannot load theme"), H.echo())

-- Whatever a theme leaves out is dark's.
load("light")
themes.define("mine", { colors = { bg = 0x101010 }, faces = { warning = { fg = 0x123456 } } })
load("mine")
H.eq(vars.get("ui.colors.bg"), 0x101010)
H.eq(vars.get("ui.colors.fg"), defaults.fg)
H.eq(faces.get("link").spec.fg, 0x78aae6)
H.eq(faces.get("warning").spec.fg, 0x123456)
H.eq(faces.get("dired_directory").spec.fg, 0x78aae6)
-- Redefining the current theme applies it.
themes.define("mine", { colors = { bg = 0x202020 } })
H.eq(vars.get("ui.colors.bg"), 0x202020)
H.eq(faces.get("warning").spec.fg, 0xe6b450)
load("dark")
H.eq(look(), dark)
H.ok(not pcall(themes.define, "bad", { colors = { nope = 1 } }))

-- Re-applying the configuration (text scaling does) keeps the theme's faces.
load("light")
config.apply()
H.eq(look(), light)
load("dark")

-- The init-file setting takes effect when the configuration is applied.
local init = os.tmpname()
local f = assert(io.open(init, "w"))
f:write('cub.config.theme = "light"\ncub.config.ui.colors.cursor = 0xff0000\n')
f:close()
require("init").load_user(init)
os.remove(init)
config.apply()
H.eq(vars.get("ui.colors.bg"), 0xfbfbf8)
H.eq(faces.get("default").spec.bg, 0xfbfbf8)
-- A color the user chose stays under every theme.
H.eq(vars.get("ui.colors.cursor"), 0xff0000)
load("high-contrast")
H.eq(vars.get("ui.colors.cursor"), 0xff0000)
load("dark")
H.eq(vars.get("ui.colors.cursor"), 0xff0000)
H.eq(vars.get("ui.colors.bg"), defaults.bg)
