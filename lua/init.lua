-- init: startup. Applies config, creates the buffer and view, opens the file
-- from the command line, loads the default bindings and the user's init file.
-- SKELETON (wave 2, slice "view"): replace the implementation, keep the API.
--
-- Order
--   1. config.apply()
--   2. buffer.new() + view.new(buf), both current
--   3. cub_args[1]: load it; a missing file starts an empty buffer with that path and
--      echoes "(New file)"; other errors are echoed
--   4. require "bindings" (default keymap)
--   5. ~/.config/cub/init.lua, loaded with pcall, skipped when headless; errors are echoed
-- Global `cub` table for user config:
--   cub.config, cub.bind(keys, cmd), cub.command(name, fn, doc), cub.hook(name, fn),
--   cub.buffer, cub.view, cub.edit, cub.echo
local config = require "config"
local buffer = require "buffer"
local view = require "view"
local keymap = require "keymap"
local commands = require "commands"
local hooks = require "hooks"

config.apply()
local buf = buffer.new()
view.new(buf)

require "bindings"

cub = {
  config = config,
  bind = function(keys, cmd) keymap.bind(keymap.global, keys, cmd) end,
  command = commands.define,
  hook = hooks.add,
  buffer = buffer,
  view = view,
  edit = require "edit",
  echo = require "echo",
}
