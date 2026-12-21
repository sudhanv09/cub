-- init: startup. Applies config, creates the buffer and view, opens the file
-- from the command line, loads the default bindings and the user's init file.
--
-- Order
--   1. buffer.new() + view.new(buf), both current
--   2. cub_args[1]: load it; a missing file starts an empty buffer with that path and
--      echoes "(New file)"; other errors are echoed
--   3. require "bindings" (default keymap)
--   4. ~/.config/cub/init.lua, loaded with pcall, skipped when headless; errors are echoed
--   5. config.apply() under pcall, once, so the user's settings (e.g. font_path) are used and
--      the `fc-match` lookup only runs when no font is configured; invalid settings fall back to
--      their defaults (see config.lua) and a failure is echoed, never fatal
--   6. "buffer_opened" hooks run for the startup buffer (user hooks exist only now), then the
--      view is synced so the first frame has its mode line
-- Global `cub` table for user config:
--   cub.config, cub.bind(keys, cmd), cub.command(name, fn, doc), cub.hook(name, fn),
--   cub.buffer, cub.view, cub.edit, cub.echo
-- Returns a module table:
--   init.open(path)   loads path into the current buffer (same rules as step 2)
--   init.load_user(path)  runs the user init file at path with pcall; errors are echoed
local config = require "config"
local buffer = require "buffer"
local view = require "view"
local keymap = require "keymap"
local commands = require "commands"
local hooks = require "hooks"
local echo = require "echo"
local core = require "core"
local modes = require "modes"

local M = {}

function M.open(path)
  local buf = buffer.current()
  local ok, err = buf:load(path)
  if ok then return true end
  if err == "not_found" then
    buf:set_path(path)
    echo.show("(New file)")
    return true
  end
  echo.error("cannot open " .. path .. ": " .. tostring(err))
  return nil, err
end

local buf = buffer.new()
view.new(buf)

if cub_args and cub_args[1] then M.open(cub_args[1]) end

require "bindings"

cub = {
  config = config,
  vars = require "vars",
  modes = modes,
  bind = function(keys, cmd) keymap.bind(keymap.global, keys, cmd) end,
  command = commands.define,
  hook = hooks.add,
  buffer = buffer,
  view = view,
  edit = require "edit",
  echo = echo,
}

function M.load_user(path)
  local f = io.open(path, "r")
  if not f then return end
  f:close()
  local ok, err = pcall(dofile, path)
  if not ok then echo.error("init.lua: " .. tostring(err)) end
end

if not core.sys.headless() then
  local home = os.getenv("HOME")
  if home then M.load_user(home .. "/.config/cub/init.lua") end
end

local ok, err = pcall(config.apply)
if not ok then echo.error("config: " .. tostring(err)) end

hooks.run("buffer_opened", buf)
if commands.get("recover_autosave") and buf.path then
  commands.run("recover_autosave")
end
view.current():sync()

return M
