-- init: startup. Applies config, creates the buffer and view, opens the files
-- from the command line, loads the default bindings and the user's init file.
--
-- Command line: files and directories, in order. "+LINE[:COL]" positions the next file. A
-- path that does not exist but ends in ":LINE[:COL]" names that position in the file before
-- the suffix. LINE and COL are 1-based (COL is a display column) and clamped. "-" is the text
-- piped into cub, and after "--" everything is a file. src/cli.c3 has the options; what they
-- say is in cub_options: { clean = bool, init = path?, piped = text? }.
--
-- Order
--   1. buffer.new() + view.new(buf), both current
--   2. require "bindings" (default keymap; registers dired-mode)
--   3. every argument is opened in its own buffer (the startup buffer takes the first file);
--      a missing file starts an empty buffer with that path and echoes "(New file)"; other
--      errors are echoed and leave no buffer. Large files wait for step 6, where they are
--      asked about
--   4. ~/.config/cub/init.lua, loaded with pcall, skipped when headless; errors are echoed
--   5. config.apply() under pcall, once, so the user's settings (e.g. font_path) are used and
--      the `fc-match` lookup only runs when no font is configured; invalid settings fall back to
--      their defaults (see config.lua) and a failure is echoed, never fatal
--   6. "buffer_opened" hooks run for the opened buffers, or the startup buffer (user hooks
--      exist only now); recover_autosave and the positions are applied, leaving the first
--      file current; then the view is synced so the first frame has its mode line
-- Global `cub` table for user config:
--   cub.config, cub.bind(keys, cmd), cub.command(name, fn, doc), cub.hook(name, fn),
--   cub.buffer, cub.view, cub.edit, cub.echo, cub.vars, cub.modes,
--   cub.faces, cub.themes, cub.decor, cub.window, cub.keymap, cub.prompt, cub.timer, cub.commands,
--   cub.hooks, cub.undo, cub.inline, cub.macro, cub.kill, cub.sexp, cub.which_key, cub.sources
--   cub.use(name, opts), cub.packages   see packages.lua
--   cub.load_init()   loads the user's init file and themes in --batch
-- Returns a module table:
--   init.view         the view created at startup
--   init.open(path)   loads path into the current buffer (same rules as step 3)
--   init.user_file()      the user's init file, or nil and why there is none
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
require "treesit"

local M = {}

-- What theme authors use; the rest of the module serves cub.
local function theme_api()
  local themes = require "themes"
  return {
    define = themes.define, list = themes.list, get = themes.get,
    current = themes.current, reload = themes.reload, check = themes.check,
  }
end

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
    buf:visit_new(path)
    echo.show("(New file)")
    return true
  end
  echo.error("cannot open " .. path .. ": " .. tostring(err))
  return nil, err
end

-- The command line as { path, line?, col? } per file, in order; piped text has .piped.
local function parse_args(args)
  local files = {}
  local line, col
  local literal = false
  for i = 1, #args do
    local arg = args[i]
    local l, c = arg:match("^%+(%d+):?(%d*)$")
    if literal or (arg == "-" and cub_options.piped) then
      files[#files + 1] = { path = arg, piped = not literal, line = line, col = col }
      line, col = nil, nil
    elseif arg == "--" then
      literal = true
    elseif l then
      line, col = tonumber(l), tonumber(c)
    elseif arg ~= "" then
      local path = arg
      if not core.file.stat(arg) then
        local p, pl, pc = arg:match("^(.-):(%d+):(%d+):?$")
        if not p then p, pl = arg:match("^(.-):(%d+):?$") end
        if p and p ~= "" then
          path, line, col = p, tonumber(pl), tonumber(pc)
        end
      end
      files[#files + 1] = { path = path, line = line, col = col }
      line, col = nil, nil
    end
  end
  return files
end

local function show(buf)
  view.current():set_buffer(buf)
  buffer.set_current(buf)
end

-- The buffer of the piped text. It counts as unchanged: only edits are asked about on quitting.
local function open_piped()
  local buf = buffer.get("*stdin*")
  if buf then return buf end
  buf = buffer.new("*stdin*", { special = false })
  show(buf)
  if cub_options.piped ~= "" then require("edit").insert(buf, 0, cub_options.piped) end
  require("undo").reset(buf)
  view.current():set_point(0)
  return buf
end

-- Opens `files`, one buffer each, and returns those opened as { buf, line, col }, and the
-- files large enough to be asked about once a prompt can be shown.
local function open_files(files)
  local startup = buffer.current()
  local opened, by_buf, large = {}, {}, {}
  for _, file in ipairs(files) do
    local buf
    if file.piped then buf = open_piped() else buf = buffer.find_by_path(file.path) end
    if not buf and buffer.large_file(file.path) then
      large[#large + 1] = file
    elseif not buf then
      local st = core.file.stat(file.path)
      local target
      if not (st and st.is_dir) then
        target = (startup.alive and not startup.path) and startup or buffer.new()
        show(target)
      end
      if M.open(file.path) then
        buf = buffer.current()
      elseif target and target ~= startup then
        buffer.kill(target)
      end
    end
    if buf then
      local entry = by_buf[buf]
      if not entry then
        entry = { buf = buf }
        by_buf[buf] = entry
        opened[#opened + 1] = entry
      end
      if file.line then entry.line, entry.col = file.line, file.col end
    end
  end
  return opened, large
end

local function goto_position(line, col)
  local buf, v = buffer.current(), view.current()
  local l = math.max(1, math.min(line, buf:line_count())) - 1
  v:set_point(v:pos_at_column(l, (col or 1) - 1))
  v.scroll_line = math.max(0, l - math.floor(v:visible_lines() / 2))
end

M.view = view.new(buffer.new())

require "bindings"

local opened, large = open_files(parse_args(cub_args or {}))

cub = {
  config = config,
  vars = require "vars",
  modes = modes,
  bind = function(keys, cmd) keymap.bind(keymap.global, keys, cmd) end,
  command = commands.define,
  hook = hooks.add,
  use = require("packages").use,
  packages = require "packages",
  buffer = buffer,
  view = view,
  edit = require "edit",
  echo = echo,
  faces = require "faces",
  themes = theme_api(),
  decor = require "decor",
  window = require "window",
  keymap = keymap,
  prompt = require "prompt",
  timer = require "timer",
  commands = commands,
  hooks = hooks,
  undo = require "undo",
  inline = require "inline",
  macro = require "cmd.macro",
  kill = require "cmd.kill",
  terminal = require "terminal",
  sexp = require "cmd.sexp",
  which_key = require "which_key",
  sources = require "completion_sources",
}

function M.user_file()
  if cub_options.clean then return nil, "cub was started with --clean" end
  if cub_options.init then return buffer.normalize_path(cub_options.init) end
  local home = os.getenv("HOME")
  if not home then return nil, "HOME is not set" end
  return home .. "/.config/cub/init.lua"
end

-- Runs the user init file at `path` if there is one; returns the error message when it fails.
function M.load_user(path)
  local f = io.open(path, "r")
  if not f then return end
  f:close()
  local chunk, err = loadfile(path)
  local ok = chunk ~= nil
  if ok then ok, err = require("quit").call(chunk) end
  if not ok then
    echo.error("init.lua: " .. tostring(err))
    return tostring(err)
  end
end

-- For --batch scripts, which skip the user's files: runs ~/.config/cub/init.lua, applies the
-- configuration and reads the theme files. Returns the problems, as cub.themes.reload() does.
function cub.load_init()
  local path, why = M.user_file()
  if not path then return { { message = why } } end
  local themes = require "themes"
  themes.use_user_files()
  local err = M.load_user(path)
  local ok, apply_err = pcall(config.apply)
  if not ok then echo.error("config: " .. tostring(apply_err)) end
  local problems = themes.reload()
  if err then table.insert(problems, 1, { file = path, message = err }) end
  return problems
end

if cub_options.init or not core.sys.headless() then
  local path = M.user_file()
  if path then M.load_user(path) end
end

local ok, err = pcall(config.apply)
if not ok then echo.error("config: " .. tostring(err)) end
config.base_font_px = config.font_px
require("cmd.tutorial").init_scratch(buffer.current())

-- Walking backwards leaves the first file current and the buffer list in command-line order.
if #opened == 0 then
  hooks.run("buffer_opened", buffer.current())
else
  for i = #opened, 1, -1 do
    show(opened[i].buf)
    hooks.run("buffer_opened", opened[i].buf)
  end
end
if #opened > 0 or #large > 0 then
  -- One command, so a prompt (autosave recovery, large file) suspends the remaining files
  -- with it.
  commands.run(function()
    for i = #opened, 1, -1 do
      local file = opened[i]
      show(file.buf)
      if file.buf.path then commands.run("recover_autosave") end
      if file.line then goto_position(file.line, file.col) end
    end
    local files_cmd = require "cmd.files"
    for i = #large, 1, -1 do
      local file = large[i]
      if files_cmd.visit(file.path) and file.line then goto_position(file.line, file.col) end
    end
  end)
end
view.current():sync()

-- Opens paths dropped on the window: the same path as files opened from the command line
-- (directories go to Dired, large files ask first). While a prompt or command is active the
-- paths stay queued and open as soon as it finishes, however it ends (including M-x).
local dropped_pending = {}
local draining_dropped = false

local function open_dropped_now(paths)
  local files_cmd = require "cmd.files"
  for i = 1, #paths do
    files_cmd.visit(paths[i])
  end
end

local function drain_dropped()
  if draining_dropped or #dropped_pending == 0 then return end
  if commands.busy() or require("minibuffer").active() ~= nil then return end
  draining_dropped = true
  local list = dropped_pending
  dropped_pending = {}
  local ok, err = pcall(commands.run, function() open_dropped_now(list) end)
  draining_dropped = false
  if not ok then echo.error(tostring(err)) end
end

hooks.add("post_command", drain_dropped)
hooks.add("post_event", drain_dropped)

function M.open_dropped(paths)
  if not paths or #paths == 0 then return end
  for i = 1, #paths do dropped_pending[#dropped_pending + 1] = paths[i] end
  drain_dropped()
end

return M
