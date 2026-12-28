local H = dofile("test/lua/helpers.lua")
local core = require "core"
local init = require "init"
local config = require "config"

-- cub API
H.eq(type(cub), "table", "cub")
H.eq(cub.config, config, "cub.config")
for _, k in ipairs { "bind", "command", "hook" } do H.eq(type(cub[k]), "function", "cub." .. k) end
for _, k in ipairs { "buffer", "view", "edit", "echo", "vars" } do H.eq(type(cub[k]), "table", "cub." .. k) end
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
H.eq(H.buf().name, missing:match("[^/]+$"), "name set")
H.eq(H.text(), "", "empty")
H.eq(H.echo(), "(New file)", "echo")

-- existing file
local path = os.tmpname()
local f = assert(io.open(path, "w")); f:write("héllo\nworld\n"); f:close()
H.eq(init.open(path), true, "open existing")
H.eq(H.text(), "héllo\nworld\n", "text loaded")
H.eq(H.buf().path, path, "loaded path")
os.remove(path)

-- directory: opens in Dired with point on the first entry (when non-empty)
local prev_buf = H.buf()
local tmp_dired = os.tmpname(); os.remove(tmp_dired)
assert(os.execute("mkdir -p " .. tmp_dired .. " && touch " .. tmp_dired .. "/item.txt") == 0)
H.eq(init.open(tmp_dired), true, "dir opens in Dired")
H.ok(H.buf().dired ~= nil, "dired state set")
H.eq(H.buf().major_mode, "dired-mode", "dired-mode active")
local e0 = require("dired").entry_at(H.buf(), H.point())
H.ok(e0 ~= nil and e0.name == "item.txt", "init.open places point on first entry")
os.execute("rm -rf " .. tmp_dired)
H.view():set_buffer(prev_buf)
require("buffer").set_current(prev_buf)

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

-- B1: a user config with bad fields must not break startup; bad fields use defaults
do
  local echo = require "echo"
  local defaults = core.ui.default_config
  local up = os.tmpname()
  local f = assert(io.open(up, "w"))
  f:write([[
cub.config.ui.cursor_style = "underline"
cub.config.ui.line_numbers = "on"
cub.config.ui.tab_width = "4"
cub.config.font_px = "20"
cub.config.ui.pad_x = 0
cub.config.ui.show_scrollbar = false
]])
  f:close()
  init.load_user(up)
  os.remove(up)
  echo.clear()
  local ok, err = pcall(config.apply)
  H.ok(ok, "apply raised: " .. tostring(err))
  H.eq(config.ui.cursor_style, defaults.cursor_style, "cursor_style default")
  H.eq(config.ui.line_numbers, defaults.line_numbers, "line_numbers default")
  H.eq(config.ui.tab_width, defaults.tab_width, "tab_width default")
  H.eq(config.font_px, 20, "font_px default")
  H.eq(config.ui.pad_x, 0, "good field kept")
  H.eq(config.ui.show_scrollbar, false, "good field kept 2")
  H.eq(echo.last_error, true, "error echoed")
  H.ok(echo.last:find("tab_width", 1, true) and echo.last:find("cursor_style", 1, true), echo.last)

  config.ui.tab_width = 0
  H.ok(pcall(config.apply), "tab_width 0")
  H.eq(config.ui.tab_width, defaults.tab_width, "tab_width 0 reset")
  config.ui.pad_x = defaults.pad_x
  config.ui.show_scrollbar = defaults.show_scrollbar
end

-- Nit: startup buffer has hooks run and a synced view (mode line)
H.ok(H.view().mode_left ~= nil, "view synced at startup")
