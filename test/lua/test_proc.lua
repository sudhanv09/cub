-- Background programs: lua/proc.lua over src/api_proc.c3.
local H = dofile("test/lua/helpers.lua")
local core = require "core"
local ffi = core.ffi
local proc = require "proc"
local echo = require "echo"
local commands = require "commands"

ffi.cdef "int usleep(unsigned int usec); int getpid(void);"
local function sleep(ms) ffi.C.usleep(ms * 1000) end

local tmp = os.tmpname()
os.remove(tmp)
assert(core.file.mkdir(tmp, 448))

local function sh(script, opts)
  opts = opts or {}
  opts.cmd = { "sh", "-c", script }
  return opts
end

-- Starts a program collecting its output, not yet waiting for it.
local function start(opts)
  local r = { out = {}, err = {}, exits = 0 }
  local on_stdout, on_exit = opts.on_stdout, opts.on_exit
  opts.on_stdout = function(d)
    r.out[#r.out + 1] = opts.lines and table.concat(d, "|") or d
    if on_stdout then on_stdout(d) end
  end
  opts.on_stderr = function(d) r.err[#r.err + 1] = d end
  opts.on_exit = function(code, signal)
    r.exits, r.code, r.signal = r.exits + 1, code, signal
    if on_exit then on_exit(code, signal) end
  end
  r.p = assert(proc.start(opts))
  return r
end

local function finish(r, ms)
  H.ok(proc.wait(r.p, ms or 5000), "program did not end: " .. r.p.name)
  H.eq(r.exits, 1, "on_exit calls")
  H.eq(r.p.running, false)
  r.stdout, r.stderr = table.concat(r.out), table.concat(r.err)
  return r
end

local function run(opts) return finish(start(opts)) end

local function read_file(path)
  local f = io.open(path, "r")
  if not f then return nil end
  local s = f:read("*a")
  f:close()
  return s
end

-- A process that is gone, or dead and waiting for a parent that is not us.
local function gone(pid)
  local stat = read_file("/proc/" .. pid .. "/stat")
  return stat == nil or stat:match("%) (%a)") == "Z"
end

local function eventually(cond, ms)
  for _ = 1, ms / 5 do
    if cond() then return true end
    sleep(5)
  end
  return cond()
end

local function open_fds()
  return #core.file.list("/proc/self/fd")
end

local function children()
  local pid = ffi.C.getpid()
  return (read_file("/proc/self/task/" .. pid .. "/children"):gsub("%s+$", ""))
end

-- output, exit code, stderr apart
do
  local r = run(sh("echo out; echo err >&2; exit 3"))
  H.eq(r.stdout, "out\n")
  H.eq(r.stderr, "err\n")
  H.eq(r.code, 3)
  H.eq(r.signal, 0)
end

local baseline_fds = open_fds()

-- the program's surroundings: own process group, only 0..2 open, default SIGPIPE, no stdin
do
  local r = run(sh("read -r a b c d pgrp rest < /proc/$$/stat; test $pgrp = $$ && echo own"))
  H.eq(r.stdout, "own\n", "process group")
  r = run { cmd = { "ls", "/proc/self/fd" } }
  H.eq(r.stdout, "0\n1\n2\n3\n", "inherited descriptors (3 is ls itself)")
  r = run(sh("yes | head -n 1"))
  H.eq(r.stderr, "", "SIGPIPE is default in the child")
  r = run { cmd = { "cat" } }
  H.eq(r.stdout, "")
  H.eq(r.code, 0)
end

-- stdin: a string larger than every buffer comes back whole
do
  local block = {}
  for i = 0, 255 do block[#block + 1] = string.char(i) end
  local data = table.concat(block):rep(5 * 4096)
  local r = run { cmd = { "cat" }, stdin = data }
  H.eq(#r.stdout, #data)
  H.ok(r.stdout == data, "5 MB through cat differs")
  H.eq(run({ cmd = { "cat" }, stdin = "" }).stdout, "")
end

-- stdin kept open: write, close_stdin, and both after the end
do
  local r = start { cmd = { "cat" }, stdin = true }
  H.eq(r.p:write("one "), true)
  H.ok(not proc.wait(r.p, 50), "cat ended with stdin open")
  H.eq(r.p:write("two"), true)
  r.p:close_stdin()
  H.eq(r.p:write("late"), nil)
  finish(r)
  H.eq(r.stdout, "one two")
  H.eq(r.p:write("x"), nil)
  r.p:close_stdin()
  r.p:kill()

  local other = run { cmd = { "true" } }
  H.ok(other.p.handle ~= r.p.handle, "handle reused at once")
end

-- writing to a program that does not read neither blocks nor fails; EPIPE is quiet
do
  local r = start { cmd = { "sleep", "30" }, stdin = true }
  local before = proc.wait(r.p, 0)
  H.eq(before, false)
  H.eq(r.p:write(("x"):rep(5e6)), true)
  r.p:kill()
  finish(r)
  H.eq(r.signal, 15)

  r = start(sh("exec <&-; sleep 0.2; echo ok", { stdin = true }))
  sleep(50)
  r.p:write(("x"):rep(1e6))
  finish(r)
  H.eq(r.stdout, "ok\n")
  H.eq(r.code, 0)
end

-- a flood: the program is held back while nothing is taken, pieces are bounded
do
  local function rss() return tonumber(read_file("/proc/self/status"):match("VmRSS:%s+(%d+)")) end
  collectgarbage("collect")
  local total, biggest = 0, 0
  local r = { exits = 0 }
  r.p = assert(proc.start {
    cmd = { "head", "-c", "50000000", "/dev/zero" },
    on_stdout = function(d)
      total = total + #d
      biggest = math.max(biggest, #d)
    end,
    on_exit = function(code) r.exits, r.code = r.exits + 1, code end,
  })
  local before = rss()
  sleep(200)
  H.ok(rss() - before < 4096, "memory grew " .. (rss() - before) .. " kB while nothing was taken")
  H.ok(not gone(r.p.pid), "the program was not held back")
  local events = 0
  local hooks = require "hooks"
  local seen, most = 0, 0
  local count = hooks.add("post_event", function()
    events = events + 1
    most = math.max(most, total - seen)
    seen = total
  end)
  H.ok(proc.wait(r.p, 20000), "flood did not end")
  hooks.remove("post_event", count)
  H.eq(total, 50000000)
  H.eq(r.code, 0)
  H.ok(biggest <= 64 * 1024, "piece of " .. biggest)
  H.ok(most <= 320 * 1024, "one event delivered " .. most)
  H.ok(events > 100, "events: " .. events)
end

-- lines
do
  local r = run(sh([[printf 'a\r\n\nbb'; sleep 0.05; printf 'b\r'; sleep 0.05; printf '\ncc\rc\nlast\r']],
    { lines = true }))
  H.eq(table.concat(r.out, "|"), "a||bbb|cc\rc|last\r")
  local n, long = 0, nil
  r = run(sh("head -c 300000 /dev/zero | tr '\\0' y; echo; printf z", {
    lines = true,
    on_stdout = function(lines)
      for _, line in ipairs(lines) do
        n = n + 1
        long = long or line
      end
    end,
  }))
  H.eq(n, 2)
  H.ok(long == ("y"):rep(300000), "long line")
  H.eq(#run({ cmd = { "true" }, lines = true }).out, 0)
end

-- NUL bytes both ways
do
  local r = run { cmd = { "cat" }, stdin = "a\0b\0\n\0" }
  H.eq(r.stdout, "a\0b\0\n\0")
  r = run { cmd = { "printf", "x\\0y\\n" }, lines = true }
  H.eq(r.stdout, "x\0y")
end

-- programs that cannot be started
do
  local p, message = proc.start { cmd = { "cub-no-such-program" } }
  H.eq(p, nil)
  H.ok(message:find("cub-no-such-program", 1, true) and message:find("No such file"), message)
  p, message = proc.start { cmd = { "true" }, cwd = tmp .. "/missing" }
  H.eq(p, nil)
  H.ok(message:find(tmp .. "/missing", 1, true) and message:find("No such file"), message)
  p, message = proc.start { cmd = { tmp } }
  H.eq(p, nil)
  H.ok(message:find("Permission denied"), message)
  H.ok(not pcall(proc.start, { cmd = {} }))
  H.ok(not pcall(proc.start, { cmd = { "a\0b" } }))
end

-- environment, directory, PATH
do
  local r = run(sh('echo "$CUB_A/$CUB_B/$HOME"; pwd', { cwd = tmp, env = { CUB_A = "1=2", CUB_B = "", HOME = "/h" } }))
  H.eq(r.stdout, "1=2///h\n" .. core.file.realpath(tmp) .. "\n")
  H.ok(run(sh("echo \"$PATH\"")).stdout ~= "\n", "environment inherited")
  -- relative program names are resolved in cwd
  local f = assert(io.open(tmp .. "/prog", "w"))
  f:write("#!/bin/sh\necho here\n")
  f:close()
  assert(core.file.chmod(tmp .. "/prog", 493))
  H.eq(run({ cmd = { "./prog" }, cwd = tmp }).stdout, "here\n")
end

-- ended by a signal
do
  local r = run(sh("kill -KILL $$"))
  H.eq(r.signal, 9)
  H.eq(r.code, 137)
end

-- kill takes the whole group
do
  local child
  local r = start(sh("sleep 30 & echo $!; wait", {
    on_stdout = function(d) child = tonumber(d) end,
  }))
  H.ok(eventually(function()
    proc.wait(r.p, 0)
    return child ~= nil
  end, 2000), "no child")
  H.ok(not gone(child))
  r.p:kill()
  r.p:kill()
  finish(r, 1000)
  H.eq(r.signal, 15)
  H.ok(eventually(function() return gone(r.p.pid) and gone(child) end, 1000), "still alive")
end

-- KILL after 2 s for what ignores TERM: the program, or only its child
do
  local r = start(sh("trap '' TERM; echo ready; sleep 30"))
  H.ok(eventually(function()
    proc.wait(r.p, 0)
    return r.out[1] ~= nil
  end, 2000))
  local child
  local s = start(sh("(trap '' TERM; exec sleep 30) >/dev/null 2>&1 & echo $!; wait", {
    on_stdout = function(d) child = tonumber(d) end,
  }))
  H.ok(eventually(function()
    proc.wait(s.p, 0)
    return child ~= nil
  end, 2000))
  sleep(50)
  local t = core.proc.now()
  r.p:kill()
  s.p:kill()
  H.ok(core.proc.now() - t < 100, "kill blocked")
  finish(s, 1000)
  H.eq(s.signal, 15)
  H.ok(not gone(child), "the child ignores TERM")
  finish(r, 4000)
  H.eq(r.signal, 9)
  H.ok(core.proc.now() - t > 1500, "killed too early")
  H.ok(eventually(function() return gone(child) end, 1000), "child survived")
end

-- kill inside a callback: nothing more arrives, on_exit does
do
  local pieces = 0
  local r
  r = start { cmd = { "yes" }, lines = true, on_stdout = function()
    pieces = pieces + 1
    r.p:kill()
  end }
  finish(r)
  H.eq(pieces, 1)

  -- and with output already pending
  r = start(sh("printf partial; printf oops >&2", { lines = true }))
  sleep(100)
  r.p:kill()
  finish(r)
  H.eq(#r.out, 0)
  H.eq(#r.err, 0)
end

-- starting inside on_exit
do
  local second
  run(sh("echo 1", { on_exit = function() second = start(sh("echo 2")) end }))
  finish(second)
  H.eq(second.stdout, "2\n")
end

-- many programs: no descriptor or zombie is left
do
  for i = 1, 100 do
    H.eq(run({ cmd = { "echo", tostring(i) } }).stdout, i .. "\n")
  end
  local all = {}
  for i = 1, 20 do all[i] = start(sh("echo " .. i .. "; echo e" .. i .. " >&2", { stdin = "in" })) end
  H.ok(proc.wait(nil, 5000))
  for i, r in ipairs(all) do
    finish(r)
    H.eq(r.stdout, i .. "\n")
    H.eq(r.stderr, "e" .. i .. "\n")
  end
  for _ = 1, 20 do H.eq(proc.start { cmd = { "cub-no-such-program" } }, nil) end
  H.eq(open_fds(), baseline_fds, "descriptors")
  H.eq(children(), "", "zombies")
end

-- a grandchild that keeps the pipes does not delay the exit
do
  local t = core.proc.now()
  local r = run(sh("sleep 3 & echo hi"))
  H.ok(core.proc.now() - t < 1500, "waited for the grandchild")
  H.eq(r.stdout, "hi\n")
  -- nor one that never stops writing
  t = core.proc.now()
  r = run(sh("yes & sleep 0.05"))
  H.ok(core.proc.now() - t < 1500, "waited for the writer")
  -- and what the program wrote is complete even when it is taken late
  r = start(sh("sleep 3 & head -c 40000 /dev/zero"))
  sleep(400)
  finish(r)
  H.eq(#r.stdout, 40000)
  H.eq(open_fds(), baseline_fds, "descriptors")
end

-- an error in a callback is shown and the rest goes on
do
  local r = run(sh("echo a", { on_stdout = function() error("boom-out") end }))
  H.ok(echo.last:find("boom%-out"), echo.last)
  H.eq(r.code, 0)
  run(sh("true", { on_exit = function() error("boom-exit") end }))
  H.ok(echo.last:find("boom%-exit"), echo.last)
  H.eq(run(sh("echo b")).stdout, "b\n")
end

-- proc.run
do
  local result, message
  commands.run(function() result = proc.run(sh("cat; echo e >&2; exit 2", { stdin = "in" })) end)
  H.ok(commands.busy() and result == nil, "run did not yield")
  H.ok(proc.wait(nil, 5000))
  H.ok(not commands.busy())
  H.eq(result.out, "in")
  H.eq(result.err, "e\n")
  H.eq(result.code, 2)
  H.eq(result.signal, 0)

  commands.run(function() result, message = proc.run { cmd = { "cub-no-such-program" } } end)
  H.ok(not commands.busy() and result == nil and message:find("No such file"), message)
  H.ok(not pcall(proc.run, { cmd = { "true" } }), "outside a command")

  -- keys typed meanwhile are handled afterwards, in order
  H.set_text("")
  commands.run(function()
    proc.run(sh("sleep 0.1"))
    require("edit").insert(H.buf(), 0, "first ")
    H.view():set_point(6)
  end)
  H.type("ab")
  H.keys("C-b")
  H.type("c")
  H.eq(H.text(), "")
  H.ok(echo.last:find("C%-g cancels"), echo.last)
  H.ok(proc.wait(nil, 5000))
  H.eq(H.text(), "first acb")

  -- C-g kills the program and cancels the command
  local after, posted = false, 0
  local hooks = require "hooks"
  local count = hooks.add("post_command", function() posted = posted + 1 end)
  local pidfile = tmp .. "/pid"
  commands.run(function()
    proc.run(sh("echo $$ > " .. pidfile .. "; exec sleep 30"))
    after = true
  end)
  H.ok(eventually(function() return (read_file(pidfile) or ""):find("\n") ~= nil end, 2000))
  H.type("zz")
  H.keys("C-g")
  hooks.remove("post_command", count)
  H.eq(echo.last, "Quit")
  H.ok(not echo.last_error)
  H.ok(not commands.busy())
  H.ok(not after, "the command went on")
  H.eq(posted, 1)
  H.ok(proc.wait(nil, 1000))
  H.ok(eventually(function() return gone(tonumber(read_file(pidfile))) end, 1000))
  H.eq(H.text(), "first acb", "held keys are dropped")
  H.type("!")
  H.ok(H.text():find("!", 1, true), "input works again")
end

-- a start at the descriptor limit: with room for the pipes and no more, the
-- program starts and runs, it is not started and then killed
do
  ffi.cdef [[
    typedef struct { unsigned long cur, max; } cub_test_rlimit;
    int getrlimit(int resource, cub_test_rlimit* limit);
    int setrlimit(int resource, const cub_test_rlimit* limit);
    int open(const char* path, int flags, ...);
    int close(int fd);
  ]]
  local NOFILE = 7
  run { cmd = { "true" } } -- the reader thread's pipes exist from here on
  local saved, low = ffi.new("cub_test_rlimit"), ffi.new("cub_test_rlimit")
  assert(ffi.C.getrlimit(NOFILE, saved) == 0)
  low.cur, low.max = 256, saved.max
  assert(ffi.C.setrlimit(NOFILE, low) == 0)
  local fds = {}
  while true do
    local fd = ffi.C.open("/dev/null", 0)
    if fd < 0 then break end
    fds[#fds + 1] = fd
  end
  for _ = 1, 4 do ffi.C.close(table.remove(fds)) end -- stdout and stderr, two ends each
  local marker = tmp .. "/at-limit"
  local code
  local p, message = proc.start(sh(": > " .. marker, { on_exit = function(c) code = c end }))
  for _, fd in ipairs(fds) do ffi.C.close(fd) end
  assert(ffi.C.setrlimit(NOFILE, saved) == 0)
  H.ok(p, message)
  H.ok(proc.wait(p, 5000))
  H.eq(code, 0)
  H.ok(read_file(marker), "the program did not run")
end

-- a proc.run that cannot yield (inside a C callback) leaves nothing behind
do
  local marker = tmp .. "/uncancelled"
  commands.run(function()
    ("x"):gsub("x", function() proc.run(sh("sleep 0.3; touch " .. marker)) end)
  end)
  H.ok(echo.last_error and echo.last:find("yield", 1, true), echo.last)
  H.ok(not commands.busy())
  local answer = false
  commands.run(function() answer = require("prompt").read("Save as") end)
  H.ok(proc.wait(nil, 3000))
  H.eq(answer, false, "the prompt was answered by the program")
  H.type("name")
  H.keys("enter")
  H.eq(answer, "name", "typed keys were held")
  H.ok(not read_file(marker), "the program was not killed")
end

-- keyboard macros wait for proc.run
do
  local keymap = require "keymap"
  local macro = require "cmd.macro"
  local undo = require "undo"
  macro.SLICE_MS = math.huge -- slices end by repetitions only
  commands.define("test_run_insert", function()
    proc.run { cmd = { "true" } }
    require("edit").insert(H.buf(), H.point(), "R")
    H.view():set_point(H.point() + 1)
  end)
  keymap.bind(keymap.global, "f9", "test_run_insert")
  local function idle()
    H.ok(proc.wait(nil, 5000), "programs did not end")
    H.ok(not macro.running() and not commands.busy(), "the replay did not finish")
  end
  local function record(body)
    H.keys("f3")
    body()
    H.keys("f4")
  end
  local function fresh(text)
    H.set_text(text or "")
    undo.reset(H.buf())
  end

  fresh()
  record(function()
    H.keys("f9")
    idle()
    H.type("x")
  end)
  H.eq(H.text(), "Rx")

  fresh()
  H.keys("C-x e")
  H.ok(macro.running(), "the replay goes on during a run")
  H.type("z") -- held: typed after the replay
  idle()
  H.eq(H.text(), "Rxz")

  -- one undo step per repetition
  fresh()
  H.keys("C-u")
  H.type("3")
  H.keys("C-x e")
  idle()
  H.eq(H.text(), "RxRxRx")
  H.keys("C-/")
  H.eq(H.text(), "RxRx", "undo takes a whole repetition")

  -- a named macro replayed inside another
  H.keys("C-x C-k n")
  H.type("with-run")
  H.keys("enter")
  keymap.bind(keymap.global, "f10", "with-run")
  fresh()
  record(function()
    H.keys("f10")
    idle()
    H.type("y")
  end)
  H.eq(H.text(), "Rxy")
  fresh()
  H.keys("C-x e")
  idle()
  H.eq(H.text(), "Rxy", "nested replay")

  -- every line of a region
  fresh("")
  record(function()
    H.keys("f9")
    idle()
  end)
  fresh("a\nb\nc\n")
  H.keys("C-space M-> C-x C-k r")
  idle()
  H.eq(H.text(), "Ra\nRb\nRc\n")

  -- until an error
  fresh("")
  record(function()
    H.keys("f9")
    idle()
    H.keys("C-f")
  end)
  fresh("abcdefgh")
  H.keys("C-u")
  H.type("0")
  H.keys("C-x e")
  idle()
  H.eq(H.text(), "RaRbRcRdReRfRgRhR")

  -- C-g ends the program, the command and the replay
  local pidfile = tmp .. "/macro-pid"
  local slow = false
  commands.define("test_run_slow", function()
    if slow then proc.run(sh("echo $$ > " .. pidfile .. "; exec sleep 30")) end
  end)
  keymap.bind(keymap.global, "f8", "test_run_slow")
  os.remove(pidfile)
  slow = false
  fresh()
  record(function() H.keys("f8") H.type("q") end)
  slow = true
  fresh()
  H.keys("C-u")
  H.type("2")
  H.keys("C-x e")
  H.ok(eventually(function() return (read_file(pidfile) or ""):find("\n") ~= nil end, 2000))
  H.type("w")
  H.keys("C-g")
  H.ok(not macro.running() and not commands.busy(), "C-g left the replay")
  idle()
  H.ok(eventually(function() return gone(tonumber(read_file(pidfile))) end, 1000))
  H.eq(H.text(), "", "the rest of the macro ran")
  H.type("!")
  H.eq(H.text(), "!", "input works again")
end

-- a silent program causes no wakeups
do
  local function switches()
    local n, main = 0, tostring(ffi.C.getpid())
    for _, tid in ipairs(core.file.list("/proc/self/task")) do
      tid = tid:gsub("/$", "")
      if tid ~= main then
        local status = read_file("/proc/self/task/" .. tid .. "/status")
        n = n + tonumber(status:match("\nvoluntary_ctxt_switches:%s+(%d+)"))
      end
    end
    return n
  end
  local r = start { cmd = { "sleep", "5" } }
  sleep(100)
  local before = switches()
  sleep(500)
  H.eq(switches() - before, 0, "wakeups while silent")
  r.p:kill()
  finish(r)
end

-- the screen driver delivers as the window does
do
  local S = require("screen").open {}
  local r = start(sh("echo screen"))
  H.ok(eventually(function()
    S.step(16)
    return r.exits == 1
  end, 2000))
  H.eq(table.concat(r.out), "screen\n")
  S.close()
end

H.eq(children(), "", "zombies")
os.execute("rm -rf " .. tmp)
