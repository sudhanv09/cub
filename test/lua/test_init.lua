local H = dofile("test/lua/helpers.lua")
local core = require "core"
local init = require "init"
local config = require "config"

-- cub API
H.eq(type(cub), "table", "cub")
H.eq(cub.config, config, "cub.config")
for _, k in ipairs { "bind", "command", "hook" } do H.eq(type(cub[k]), "function", "cub." .. k) end
for _, k in ipairs { "buffer", "view", "edit", "echo" } do H.eq(type(cub[k]), "table", "cub." .. k) end
H.eq(type(init.open), "function", "init.open")

-- config defaults
H.eq(config.font_path, nil, "font_path")
H.eq(config.font_px, 20, "font_px")
H.ok(config.ui ~= core.ui.default_config, "ui is a copy")
H.ok(config.ui.colors ~= core.ui.default_config.colors, "colors are a copy")
H.eq(config.ui.tab_width, core.ui.default_config.tab_width, "ui values")

-- missing file: new file
local dir = os.tmpname(); os.remove(dir)
assert(core.file.stat(dir) == nil)
local missing = dir .. "-missing.txt"
H.eq(init.open(missing), true, "open missing")
H.eq(H.buf().path, missing, "path set")
H.eq(H.buf().name, missing, "name set")
H.eq(H.text(), "", "empty")
H.eq(H.echo(), "(New file)", "echo")

-- existing file
local path = os.tmpname()
local f = assert(io.open(path, "w")); f:write("héllo\nworld\n"); f:close()
H.eq(init.open(path), true, "open existing")
H.eq(H.text(), "héllo\nworld\n", "text loaded")
H.eq(H.buf().path, path, "loaded path")
os.remove(path)

-- directory: error echoed
local ok, err = init.open("/tmp")
H.eq(ok, nil, "dir fails")
H.ok(err ~= nil, "error name")
H.ok(H.echo():find("^cannot open /tmp: "), "echo: " .. H.echo())
H.eq(require("echo").last_error, true, "error flag")

-- config.apply headless pushes ui, never touches fonts
H.ok(core.sys.headless(), "headless")
local set_font = core.ui.set_font
core.ui.set_font = function() error("font touched") end
config.font_path = "/nonexistent.ttf"
local v = H.view()
v:sync()
local with_numbers = core.ui.text_width(v.id)
config.ui.line_numbers = "none"
config.apply()
local without = core.ui.text_width(v.id)
core.ui.set_font = set_font
H.ok(without > with_numbers, "text area grows without line numbers")
