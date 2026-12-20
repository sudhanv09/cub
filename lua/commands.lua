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
local hooks = require "hooks"
local echo = require "echo"

local M = { this = nil, last = nil }
local registry = {}
local live = {}       -- coroutine -> info, for commands that have not finished
local waiting = 0     -- commands suspended in a prompt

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

local function guarded(what, fn, ...)
  local ok, err = pcall(fn, ...)
  if not ok then echo.error(what .. ": " .. tostring(err)) end
end

local function finish(info)
  live[info.co] = nil
  hooks.run("post_command", info.name)
  guarded("undo", function()
    require("undo").command_done(require("buffer").current(), info.name)
  end)
  M.last = info.name
  M.this = info.outer
  guarded("view", function()
    local v = require("view").current()
    if v then v:sync() end
  end)
end

local function step(info, ...)
  if info.waiting then
    info.waiting = false
    waiting = waiting - 1
  end
  M.this = info.name
  local ok, err = coroutine.resume(info.co, ...)
  if not ok then echo.error(tostring(err)) end
  if coroutine.status(info.co) == "dead" then
    finish(info)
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
  local info = { name = entry.name, co = coroutine.create(entry.fn), outer = M.this, waiting = false }
  live[info.co] = info
  M.this = info.name
  hooks.run("pre_command", info.name)
  step(info, ...)
end

return M
