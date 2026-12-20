-- commands: named commands and the command loop.
--
-- API
--   commands.define(name, fn, doc)     fn(...) runs inside a coroutine and may call prompt.read
--   commands.get(name) -> { name, fn, doc } | nil
--   commands.run(cmd, ...)             cmd = name or function (function commands are named
--                                       "<anonymous>"). Runs the pre_command hook, then the command
--                                       in a coroutine with the given arguments, and when it
--                                       finishes the post_command hook, undo.command_done(
--                                       buffer.current(), name), commands.last = name and
--                                       view.current():sync(). A command suspended in a prompt
--                                       makes run return early; those steps happen when the
--                                       prompt resumes it and it finishes. Called from inside a
--                                       command, run just calls the command directly (same
--                                       coroutine, no hooks, errors propagate to the caller).
--   commands.this / commands.last      name of the running (or prompt-suspended) command /
--                                       previously finished command
--   commands.busy() -> bool            a command is suspended (waiting in a prompt)
--   commands.running() -> co|nil       the coroutine of the command executing right now
--   commands.resume(co, ...)           for prompt.lua: resumes a suspended command coroutine,
--                                       passing the values back as the result of its yield
-- Errors inside a command are shown with echo.error and never propagate; the completion steps
-- still run.
-- Commands run on pooled worker coroutines (creating one per keystroke is a measurable part
-- of the keystroke cost), so a command receives at most 4 arguments.
local hooks = require "hooks"
local echo = require "echo"

local M = { this = nil, last = nil }
local registry = {}
local live = {}       -- coroutine -> info, for commands that have not finished
local waiting = 0     -- commands suspended in a prompt

-- Resolved on first use: undo, buffer and view require modules that require this one.
local undo_mod, buffer_mod, view_mod
local function late()
  if not undo_mod then
    undo_mod, buffer_mod, view_mod = require "undo", require "buffer", require "view"
  end
end

-- A worker runs one command per resume and reports back with DONE; a prompt inside the
-- command yields without DONE, which suspends the worker until commands.resume.
local DONE = {}
local idle = {}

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
  registry[name] = { name = name, fn = fn, doc = doc }
end

function M.get(name) return registry[name] end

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

local function sync_view()
  local v = view_mod.current()
  if v then v:sync() end
end

local function finish(info)
  live[info.co] = nil
  hooks.run("post_command", info.name)
  late()
  guarded("undo", undo_mod.command_done, buffer_mod.current(), info.name)
  M.last = info.name
  M.this = info.outer
  guarded("view", sync_view)
end

local function step(info, ...)
  if info.waiting then
    info.waiting = false
    waiting = waiting - 1
  end
  M.this = info.name
  local resumed, tag, ok, err = coroutine.resume(info.co, ...)
  if not resumed then
    -- The worker itself failed (not the command): drop it.
    echo.error(tostring(tag))
    finish(info)
  elseif tag == DONE then
    if not ok then echo.error(tostring(err)) end
    finish(info)
    idle[#idle + 1] = info.co
  else
    info.waiting = true
    waiting = waiting + 1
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
  local co = idle[#idle]
  if co then
    idle[#idle] = nil
  else
    co = coroutine.create(worker)
  end
  local info = { name = entry.name, co = co, outer = M.this, waiting = false }
  live[co] = info
  M.this = info.name
  hooks.run("pre_command", info.name)
  step(info, entry.fn, select("#", ...), ...)
end

return M
