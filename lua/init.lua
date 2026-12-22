-- init: startup. Applies config, creates the buffer and view, opens the file
-- from the command line, loads the default bindings and the user's init file.
--
-- Order
--   1. buffer.new() + view.new(buf), both current
--   2. cub_args[1]: load it (directories are deferred until after require "bindings" so
--      dired-mode is registered); a missing file starts an empty buffer with that path and
--      echoes "(New file)"; other errors are echoed
--   3. require "bindings" (default keymap), then open deferred directory if any
--   4. ~/.config/cub/init.lua, loaded with pcall, skipped when headless; errors are echoed
--   5. config.apply() under pcall, once, so the user's settings (e.g. font_path) are used and
--      the `fc-match` lookup only runs when no font is configured; invalid settings fall back to
--      their defaults (see config.lua) and a failure is echoed, never fatal
--   6. "buffer_opened" hooks run for the startup buffer (user hooks exist only now), then the
--      view is synced so the first frame has its mode line
-- Global `cub` table for user config:
--   cub.config, cub.bind(keys, cmd), cub.command(name, fn, doc), cub.hook(name, fn),
--   cub.buffer, cub.view, cub.edit, cub.echo, cub.vars, cub.modes,
--   cub.faces, cub.decor, cub.window, cub.keymap, cub.prompt, cub.timer, cub.commands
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
  local st = core.file.stat(path)
  if st and st.is_dir then
    local dired = require "dired"
    local dbuf, err
    if dired.open then
      dbuf, err = dired.open(path)
    end
    if not dbuf then
      err = err or "is_dir"
      echo.error("cannot open " .. path .. ": " .. tostring(err))
      return nil, err
    end
    local v = view.current()
    if v then v:set_buffer(dbuf) end
    buffer.set_current(dbuf)
    if dbuf.dired and dbuf.dired.lines and dired.name_range then
      local cur_line = dbuf:byte_to_line(v and v:point() or dbuf.saved_point or 0)
      if cur_line < 2 then
        for l = 2, dbuf:line_count() - 1 do
          if dbuf.dired.lines[l] then
            local pos = dired.name_range(dbuf, l) or dbuf:line_to_byte(l)
            dbuf.saved_point = pos
            if v then v:set_point(pos) end
            break
          end
        end
      end
    end
    if buf and buf ~= dbuf and not buf.path and buf:len() == 0 and not buf:is_dirty() then
      buffer.kill(buf)
    end
    return true
  end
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

local deferred_dir
if cub_args and cub_args[1] then
  local st = core.file.stat(cub_args[1])
  if st and st.is_dir then
    deferred_dir = cub_args[1]
  else
    M.open(cub_args[1])
  end
end

require "bindings"

if deferred_dir then M.open(deferred_dir) end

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
  faces = require "faces",
  decor = require "decor",
  window = require "window",
  keymap = keymap,
  prompt = require "prompt",
  timer = require "timer",
  commands = commands,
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
config.base_font_px = config.font_px

buf = buffer.current()
hooks.run("buffer_opened", buf)
if commands.get("recover_autosave") and buf.path then
  commands.run("recover_autosave")
end
view.current():sync()

return M
