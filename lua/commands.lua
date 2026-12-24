-- commands: named commands and the command loop.
--
-- API
--   commands.define(name, fn, doc)     fn(...) runs inside a coroutine and may call prompt.read
--                                      captures source_file and source_line via debug.getinfo
--   commands.get(name) -> { name, fn, doc, source_file, source_line } | nil
--   commands.list() -> { name, ... }   sorted array of registered command names
--   commands.run(cmd, ...)             cmd = name or function (function commands are named
--                                       "<anonymous>"). Runs the pre_command hook, then the command
--                                       in a coroutine with the given arguments, and when it
--                                       finishes the post_command hook, undo.command_done on every
--                                       touched buffer (and buffer.current()), clears prefix_arg
--                                       (unless keep_prefix() was called) and commands.last = name.
--                                       Views are synced by the caller (main.lua after every
--                                       event). A command suspended in a prompt
--                                       makes run return early; those steps happen when the
--                                       prompt resumes it and it finishes (its prefix_arg is
--                                       set aside meanwhile). Called from inside a
--                                       command, run just calls the command directly (same
--                                       coroutine, no hooks, errors propagate to the caller).
--   commands.this / commands.last      name of the running (or prompt-suspended) command /
--                                       previously finished command
--   commands.prefix_arg                nil, {4}, {16}, integer, or "-". Built by the commands
--                                       universal_argument (C-u), digit_argument (bound to keys
--                                       ending in a digit) and negative_argument, which then
--                                       read further digits until another key
--   commands.set_prefix_arg(val)       sets prefix_arg
--   commands.clear_prefix_arg()        clears prefix_arg to nil
--   commands.keep_prefix()             marks current command as a prefix builder so finish()
--                                      does not clear prefix_arg
--   commands.numeric_prefix(default?)  returns integer (nil -> default or 1, {n} -> n, "-" -> -1)
--   commands.frame() -> info|nil       active command execution frame (with info.data = {})
--   commands.busy() -> bool            a command is suspended (waiting in a prompt)
--   commands.running() -> co|nil       the coroutine of the command executing right now
--   commands.run_after(cmd, prefix_arg?) queues cmd to run as a top-level command after the
--                                      current command finishes (preserving prefix_arg); used by
--                                      M-x so hooks, commands.last, undo, and lossage record cmd
--   commands.resume(co, ...)           for prompt.lua: resumes a suspended command coroutine,
--                                       passing the values back as the result of its yield
-- Errors inside a command are shown with echo.error and never propagate; the completion steps
-- still run.
--   commands.QUIT                      error value that cancels the running command: shown as
--                                       "Quit", not as an error (proc.run raises it on C-g)
-- Commands run on pooled worker coroutines (creating one per keystroke is a measurable part
-- of the keystroke cost), so a command receives at most 4 arguments.
local hooks = require "hooks"
local echo = require "echo"
local quit = require "quit"

local M = { this = nil, last = nil, prefix_arg = nil }
M.QUIT = setmetatable({}, { __tostring = function() return "Quit" end })
local registry = {}
local live = {}       -- coroutine -> info, for commands that have not finished
local waiting = 0     -- commands suspended in a prompt
local active_frame = nil

-- Resolved on first use: undo and buffer require modules that require this one.
local undo_mod, buffer_mod, core_mod, keymap_mod
local function late()
  if not undo_mod then
    undo_mod, buffer_mod = require "undo", require "buffer"
  end
end

local function late_keymap()
  if not keymap_mod then
    core_mod, keymap_mod = require "core", require "keymap"
  end
end

-- A worker runs one command per resume and reports back with DONE; a prompt inside the
-- command yields without DONE, which suspends the worker until commands.resume.
local DONE = {}
local idle = {}
local idle_info = {}

local function call(fn, n, a, b, c, d)
  if n == 0 then return pcall(fn) end
  if n == 1 then return pcall(fn, a) end
  if n == 2 then return pcall(fn, a, b) end
  if n == 3 then return pcall(fn, a, b, c) end
  return pcall(fn, a, b, c, d)
end

local function worker(fn, n, a, b, c, d)
  while true do
    local ok, err = call(fn, n, a, b, c, d)
    fn, n, a, b, c, d = coroutine.yield(DONE, ok, err)
  end
end

function M.define(name, fn, doc)
  if type(name) ~= "string" or type(fn) ~= "function" then
    error("commands.define: expects a name and a function", 2)
  end
  local dbg = debug.getinfo(2, "Sl")
  registry[name] = {
    name = name,
    fn = fn,
    doc = doc,
    source_file = dbg and dbg.source and dbg.source:gsub("^@", "") or nil,
    source_line = dbg and dbg.currentline or nil,
  }
end

function M.get(name) return registry[name] end

function M.list()
  local names = {}
  for name in pairs(registry) do names[#names + 1] = name end
  table.sort(names)
  return names
end

function M.set_prefix_arg(val) M.prefix_arg = val end
function M.clear_prefix_arg() M.prefix_arg = nil end

function M.keep_prefix()
  local co = coroutine.running()
  local info = (co and live[co]) or active_frame
  if info then info.keep_prefix = true end
end

function M.numeric_prefix(default)
  local p = M.prefix_arg
  if p == nil then return default == nil and 1 or default end
  if p == "-" then return -1 end
  if type(p) == "table" then return p[1] or 1 end
  if type(p) == "number" then return math.floor(p) end
  return default == nil and 1 or default
end

function M.frame()
  local co = coroutine.running()
  if co and live[co] then return live[co] end
  return active_frame
end

function M.busy() return waiting > 0 end

function M.running()
  local co = coroutine.running()
  if co and live[co] then return co end
  return nil
end

local function guarded(what, fn, a, b)
  local ok, err = pcall(fn, a, b)
  if not ok then echo.error(what .. ": " .. tostring(err)) end
end

local seen = {}

local function finish_undo(name)
  if undo_mod.take_touched then
    local touched = undo_mod.take_touched()
    for i = 1, #touched do
      local b = touched[i]
      if b and not seen[b] then
        seen[b] = true
        undo_mod.command_done(b, name)
      end
    end
  end
  local cur = buffer_mod.current()
  if cur and not seen[cur] then
    undo_mod.command_done(cur, name)
  end
  for b in pairs(seen) do seen[b] = nil end
end

local function finish(info)
  live[info.co] = nil
  hooks.run("post_command", info.name)
  late()
  guarded("undo", finish_undo, info.name)
  if not info.keep_prefix then M.prefix_arg = nil end
  M.last = info.name
  M.this = info.outer
  active_frame = info.outer_frame
  local next_cmd = info.next_cmd
  info.name, info.co, info.outer, info.outer_frame = nil, nil, nil, nil
  info.waiting, info.keep_prefix, info.prefix_arg, info.next_cmd = false, nil, nil, nil
  local data = info.data
  if next(data) ~= nil then
    for k in pairs(data) do data[k] = nil end
  end
  idle_info[#idle_info + 1] = info
  return next_cmd
end

local function step(info, ...)
  local was = quit.close()
  if info.waiting then
    info.waiting = false
    waiting = waiting - 1
    M.prefix_arg = info.prefix_arg
  end
  M.this = info.name
  active_frame = info
  local resumed, tag, ok, err = quit.resume(info.co, ...)
  if not resumed then
    -- The worker itself failed (not the command): drop it.
    echo.error(tostring(tag))
    local next_cmd = finish(info)
    if next_cmd then
      M.prefix_arg = next_cmd.prefix_arg
      M.run(next_cmd.cmd)
    end
  elseif tag == DONE then
    if err == M.QUIT then
      echo.show("Quit")
    elseif not ok then
      echo.error(tostring(err))
    end
    local next_cmd = finish(info)
    idle[#idle + 1] = info.co
    if next_cmd then
      M.prefix_arg = next_cmd.prefix_arg
      M.run(next_cmd.cmd)
    end
  else
    info.waiting = true
    waiting = waiting + 1
    -- The prefix belongs to the suspended command, not to keys typed into its prompt.
    info.prefix_arg, M.prefix_arg = M.prefix_arg, nil
  end
  quit.finish(was)
end

function M.run_after(cmd, prefix_arg)
  local co = coroutine.running()
  local info = (co and live[co]) or active_frame
  if info then
    info.next_cmd = { cmd = cmd, prefix_arg = prefix_arg }
  else
    M.prefix_arg = prefix_arg
    M.run(cmd)
  end
end

function M.resume(co, ...)
  local info = live[co]
  if not info or coroutine.status(co) ~= "suspended" then
    error("commands.resume: not a suspended command", 2)
  end
  step(info, ...)
end

function M.run(cmd, ...)
  local entry
  if type(cmd) == "function" then
    entry = { name = "<anonymous>", fn = cmd }
  else
    entry = registry[cmd]
  end
  if not entry then
    echo.error("unknown command: " .. tostring(cmd))
    return
  end
  if M.running() then return entry.fn(...) end
  local was = quit.close()
  local co = idle[#idle]
  if co then
    idle[#idle] = nil
  else
    co = coroutine.create(worker)
  end
  local info = idle_info[#idle_info]
  if info then
    idle_info[#idle_info] = nil
    info.name = entry.name
    info.co = co
    info.outer = M.this
    info.outer_frame = active_frame
    info.waiting = false
  else
    info = {
      name = entry.name,
      co = co,
      outer = M.this,
      outer_frame = active_frame,
      waiting = false,
      data = {},
    }
  end
  live[co] = info
  M.this = info.name
  active_frame = info
  hooks.run("pre_command", info.name)
  step(info, entry.fn, select("#", ...), ...)
  quit.finish(was)
end

---------------------------------------------------------------------------
-- Universal argument (C-u)
---------------------------------------------------------------------------

local function format_prefix(p)
  if type(p) == "table" then return "C-u (" .. tostring(p[1]) .. ")-" end
  return "C-u " .. tostring(p) .. "-"
end

local function make_key_event(key)
  late_keymap()
  local mods = 0
  local name = key
  while true do
    local m, rest = name:match("^([CMSs])%-(.+)$")
    if not m then break end
    if m == "C" then mods = bit.bor(mods, core_mod.MOD.CTRL)
    elseif m == "M" then mods = bit.bor(mods, core_mod.MOD.ALT)
    elseif m == "S" then mods = bit.bor(mods, core_mod.MOD.SHIFT)
    elseif m == "s" then mods = bit.bor(mods, core_mod.MOD.SUPER)
    end
    name = rest
  end
  local ev = core_mod.ffi.new("CubEvent")
  ev.kind = core_mod.EV.KEY
  ev.mods = mods
  local n = math.min(#name, 15)
  ev.key_len = n
  core_mod.ffi.copy(ev.key, name, n)
  return ev
end

local function make_text_event(text)
  late_keymap()
  local ev = core_mod.ffi.new("CubEvent")
  ev.kind = core_mod.EV.TEXT
  ev.mods = 0
  local n = math.min(#text, 15)
  ev.text_len = n
  core_mod.ffi.copy(ev.text, text, n)
  return ev
end

local function set_prefix(p)
  M.prefix_arg = p
  echo.show(format_prefix(p))
end

local function multiply_prefix()
  local p = M.prefix_arg
  set_prefix({ type(p) == "table" and (p[1] or 1) * 4 or 4 })
end

local function add_digit(digit)
  local p = M.prefix_arg
  if type(p) == "number" then
    set_prefix(p * 10 + (p < 0 and -digit or digit))
  elseif p == "-" then
    set_prefix(digit == 0 and "-" or -digit)
  else
    set_prefix(digit)
  end
end

-- Reads the rest of a prefix argument: digits, C-u, and "-" right after C-u. Any other
-- key is handled as usual and ends the reading.
local function read_prefix()
  local u_map = keymap_mod.new()
  u_map.exclusive = true
  u_map.direct = true

  local function finish_map()
    keymap_mod.pop(u_map)
    echo.clear()
  end

  keymap_mod.bind(u_map, "C-u", multiply_prefix)

  u_map.text = function(text)
    if text:match("^%d$") then
      add_digit(tonumber(text))
      return
    elseif text == "-" and type(M.prefix_arg) == "table" then
      set_prefix("-")
      return
    end
    finish_map()
    keymap_mod.handle(make_text_event(text))
  end

  u_map.default = function(key)
    finish_map()
    if key == "C-g" then
      M.clear_prefix_arg()
      echo.show("Quit")
      return
    end
    keymap_mod.handle(make_key_event(key))
  end

  keymap_mod.push(u_map)
end

M.define("universal_argument", function()
  late_keymap()
  M.keep_prefix()
  multiply_prefix()
  read_prefix()
end, "set or multiply the numeric prefix argument")

M.define("digit_argument", function()
  late_keymap()
  local digit = tonumber(keymap_mod.last_key():match("%d$"))
  if not digit then
    echo.error("digit_argument must be bound to a key ending in a digit")
    return
  end
  M.keep_prefix()
  add_digit(digit)
  read_prefix()
end, "Add the digit of the key pressed to the numeric prefix argument")

M.define("negative_argument", function()
  late_keymap()
  M.keep_prefix()
  local p = M.prefix_arg
  if type(p) == "number" then
    set_prefix(-p)
  elseif p == "-" then
    M.prefix_arg = nil
    echo.clear()
  else
    set_prefix("-")
  end
  read_prefix()
end, "Begin or negate a negative numeric prefix argument")

return M
