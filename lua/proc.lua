-- proc: background programs (src/api_proc.c3). Nothing here ever waits for a
-- program: output and exits arrive as PROC events on the main thread.
--
-- API
--   proc.start(opts) -> p | nil, message
--     opts.cmd        argv array, no shell; cmd[1] is looked up in PATH
--     opts.cwd        working directory (default: cub's)
--     opts.env        { NAME = "value" } added to cub's environment
--     opts.stdin      string: written, then closed; true: stays open for p:write;
--                     nil: /dev/null
--     opts.lines      true: on_stdout gets arrays of complete lines ("\r" before
--                     "\n" removed); the unfinished last line comes at the end
--     opts.on_stdout(data), opts.on_stderr(data)
--     opts.on_exit(code, signal)   once, after all output. code is the exit status,
--                     or 128 + signal; signal is 0 unless a signal ended it
--     The message names the program (or directory) and the system's reason.
--     Errors in callbacks are shown on the echo line.
--   p:write(data) -> true | nil, message     queued, never blocks
--   p.pending() -> bytes                      queued for stdin and not written yet
--   p:close_stdin()                          after what is queued
--   p:kill()          TERM to the process group, KILL after 2 s; no output
--                     callback runs afterwards, on_exit does
--   p.running         false from the moment on_exit is called
--   p.pid
--   proc.start_terminal{ cmd, cwd, env, cols, rows, scrollback, on_output, on_exit }
--                     -> p, terminal | nil, message    the program's streams are a terminal
--     (lua/terminal.lua); on_output() after some of its output went there
--   proc.run{ cmd, cwd, env, stdin } -> { code, signal, out, err } | nil, message
--     Only inside a command: yields until the program has ended. Meanwhile keys and
--     clicks are held and handled afterwards; C-g (or Escape) kills the program and
--     cancels the command (commands.QUIT). It yields, so it cannot be called from a
--     C callback (gsub, table.sort): that raises and the program is killed.
--   proc.busy() -> a proc.run is waiting
--   proc.when_idle(fn)                       runs fn once, right after the command of the
--                                            last waiting run has gone on (keyboard macros)
--   proc.wait(p, timeout_ms) -> ended        batch mode, --screen and tests only:
--     handles PROC events until p (nil: every program) has ended
--   proc.pump()                              main.lua: delivers on a PROC event
--   proc.intercept(ev) -> handled            main.lua: input during proc.run
local ffi = require "ffi"
local core = require "core"
local echo = require "echo"
local commands = require "commands"
local keymap = require "keymap"

local M = {}

local C = core.proc
local EV = core.EV
local EVENT_SIZE = ffi.sizeof("CubEvent")
-- One event delivers at most this much, so typing and drawing go on under a flood.
local EVENT_BYTES, EVENT_PIECES = 256 * 1024, 64
-- And callbacks that take time (parsing many short records) end the event early.
local EVENT_MS = 2

local jobs = {}       -- handle -> process that has not ended
local runs = {}       -- proc.run calls waiting, innermost last
local held = {}       -- input events that arrived while they waited
local CANCELLED = {}
local waiter = nil    -- proc.when_idle's function

local Process = {}
Process.__index = Process

function Process:write(data)
  if type(data) ~= "string" then error("process:write expects a string", 2) end
  if self.running and C.write(self.handle, data) then return true end
  return nil, "stdin is closed"
end

function Process:pending()
  return self.running and C.pending(self.handle) or 0
end

function Process:close_stdin()
  if self.running then C.close_stdin(self.handle) end
end

function Process:kill()
  if not self.running or self.killed then return end
  self.killed = true
  self.partial = {}
  C.kill(self.handle)
end

local function packed(what, s)
  if type(s) ~= "string" or s:find("%z") then
    error("proc.start: " .. what .. " must be a string without NUL bytes", 3)
  end
  return s .. "\0"
end

-- cmd and env as C takes them.
local function pack(opts)
  local cmd = opts.cmd
  if type(cmd) ~= "table" or cmd[1] == nil then error("proc.start: cmd must be an argv array", 3) end
  local args, env = {}, {}
  for i = 1, #cmd do args[i] = packed("cmd[" .. i .. "]", cmd[i]) end
  for name, value in pairs(opts.env or {}) do
    if type(name) ~= "string" or name == "" or name:find("=", 1, true) then
      error("proc.start: bad environment variable name", 2)
    end
    env[#env + 1] = packed("env name", name):sub(1, -2) .. "=" .. packed("env." .. name, value)
  end
  if opts.cwd ~= nil then packed("cwd", opts.cwd) end
  return table.concat(args), table.concat(env)
end

function M.start_terminal(opts)
  local args, env = pack(opts)
  local id, handle = core.term.open(args, env, opts.cwd, opts.cols, opts.rows, opts.scrollback)
  if not id then return nil, handle end
  local p = setmetatable({
    handle = handle, name = opts.cmd[1], pid = C.pid(handle), running = true, killed = false, partial = {},
    on_output = opts.on_output, on_exit = opts.on_exit,
  }, Process)
  jobs[handle] = p
  return p, id
end

function M.start(opts)
  local cmd, stdin = opts.cmd, opts.stdin
  if stdin ~= nil and stdin ~= true and type(stdin) ~= "string" then
    error("proc.start: stdin must be a string, true or nil", 2)
  end
  local args, env = pack(opts)
  local handle, message = C.start(args, env, opts.cwd, stdin ~= nil)
  if not handle then return nil, message end
  local p = setmetatable({
    handle = handle,
    name = cmd[1],
    pid = C.pid(handle),
    running = true,
    killed = false,
    lines = opts.lines,
    partial = {},     -- pieces of the unfinished line
    on_stdout = opts.on_stdout,
    on_stderr = opts.on_stderr,
    on_exit = opts.on_exit,
  }, Process)
  jobs[handle] = p
  if type(stdin) == "string" then
    C.write(handle, stdin)
    C.close_stdin(handle)
  end
  return p
end

local function call(p, fn, a, b)
  local ok, err = require("quit").call(fn, a, b)
  if not ok then echo.error(p.name .. ": " .. tostring(err)) end
end

-- The complete lines that end in `data`, or nil when none does.
local function take_lines(p, data)
  local nl = data:find("\n", 1, true)
  if not nl then
    p.partial[#p.partial + 1] = data
    return nil
  end
  local lines, from = {}, 1
  while nl do
    local line = data:sub(from, nl - 1)
    if from == 1 and p.partial[1] then
      p.partial[#p.partial + 1] = line
      line = table.concat(p.partial)
      p.partial = {}
    end
    if line:byte(-1) == 13 then line = line:sub(1, -2) end
    lines[#lines + 1] = line
    from = nl + 1
    nl = data:find("\n", from, true)
  end
  if from <= #data then p.partial = { data:sub(from) } end
  return lines
end

local function output(p, kind, data)
  if p.killed then return end
  if kind == C.STDERR then
    if p.on_stderr then call(p, p.on_stderr, data) end
  elseif p.on_stdout then
    if p.lines then data = take_lines(p, data) end
    if data then call(p, p.on_stdout, data) end
  end
end

local function ended(p, code, signal)
  p.running = false
  if not p.killed and p.on_stdout and p.partial[1] then
    local rest = table.concat(p.partial)
    p.partial = {}
    call(p, p.on_stdout, { rest })
  end
  if p.on_exit then call(p, p.on_exit, code, signal) end
end

local function release_held()
  while #runs == 0 and held[1] do
    cub_dispatch(table.remove(held, 1))
  end
end

function M.pump()
  local bytes, pieces = 0, 0
  local deadline = C.now() + EVENT_MS
  while bytes < EVENT_BYTES and pieces < EVENT_PIECES and (pieces == 0 or C.now() < deadline) do
    local handle, kind, a, b = C.next()
    if not handle then break end
    local p = jobs[handle]
    if kind == C.EXIT then
      jobs[handle] = nil
      ended(p, a, b)
    elseif kind == C.TERM then
      bytes = bytes + a
      call(p, p.on_output)
    else
      bytes = bytes + #a
      output(p, kind, a)
    end
    pieces = pieces + 1
  end
  release_held()
end

local function cancel_run()
  local run = table.remove(runs)
  run.cancelled = true
  run.process:kill()
  commands.resume(run.co, CANCELLED)
end

function M.busy() return #runs > 0 end

function M.when_idle(fn) waiter = fn end

local function forget_run(run)
  for i = #runs, 1, -1 do
    if runs[i] == run then table.remove(runs, i) end
  end
end

function M.run(opts)
  local co = commands.running()
  if not co then error("proc.run: can only be used inside a command", 2) end
  if opts.stdin == true then error("proc.run: stdin must be a string or nil", 2) end
  local out, err = {}, {}
  local run = { co = co }
  local p, message = M.start {
    cmd = opts.cmd, cwd = opts.cwd, env = opts.env, stdin = opts.stdin,
    on_stdout = function(data) out[#out + 1] = data end,
    on_stderr = function(data) err[#err + 1] = data end,
    on_exit = function(code, signal)
      if run.cancelled then return end
      forget_run(run)
      commands.resume(co, { code = code, signal = signal, out = table.concat(out), err = table.concat(err) })
      if #runs == 0 and waiter then
        local fn = waiter
        waiter = nil
        fn()
      end
    end,
  }
  if not p then return nil, message end
  run.process = p
  runs[#runs + 1] = run
  local yielded, result = pcall(coroutine.yield)
  if not yielded then
    -- Inside a C callback: the command cannot wait, so nothing may resume it later.
    forget_run(run)
    run.cancelled = true
    p:kill()
    error(result, 0)
  end
  if result == CANCELLED then error(commands.QUIT, 0) end
  return result
end

local HOLD = { [EV.KEY] = true, [EV.TEXT] = true, [EV.MOUSE_DOWN] = true, [EV.MOUSE_UP] = true }

function M.intercept(ev)
  if #runs == 0 then return false end
  local kind = ev.kind
  if kind == EV.CLOSE then
    held = {}
    while #runs > 0 do cancel_run() end
    return false
  end
  if not HOLD[kind] then return false end
  if kind == EV.KEY then
    local key = keymap.key_of(ev)
    if key == "C-g" or key == "escape" then
      held = {}
      cancel_run()
      return true
    end
  end
  local copy = ffi.new("CubEvent")
  ffi.copy(copy, ev, EVENT_SIZE)
  held[#held + 1] = copy
  echo.show("Waiting for " .. runs[#runs].process.name .. " (C-g cancels)")
  return true
end

function M.wait(p, timeout_ms)
  local function done()
    if p then return not p.running end
    return next(jobs) == nil
  end
  local deadline = timeout_ms and C.now() + timeout_ms
  while not done() do
    if C.wait(deadline and math.max(0, deadline - C.now()) or -1) then
      local ev = ffi.new("CubEvent")
      ev.kind = EV.PROC
      ev.time_ms = core.sys.now()
      cub_dispatch(ev)
    end
    if deadline and C.now() >= deadline then break end
  end
  return done()
end

return M
