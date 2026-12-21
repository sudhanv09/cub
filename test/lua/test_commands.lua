jit.off()
local H = dofile("test/lua/helpers.lua")
local commands = require "commands"
local hooks = require "hooks"
local echo = require "echo"
local undo = require "undo"
local prompt = require "prompt"
local buffer = require "buffer"
local keymap = require "keymap"

local log = {}
local function add(s) log[#log + 1] = s end
local function take() local l = table.concat(log, ","); log = {}; return l end

hooks.add("pre_command", function(n) add("pre:" .. n) end)
hooks.add("post_command", function(n) add("post:" .. n) end)
local real_done = undo.command_done
undo.command_done = function(b, n) H.ok(b == buffer.current()); add("undo:" .. n) end

commands.define("one", function(...) add("run:" .. select("#", ...) .. ":" .. tostring((...))) end, "doc")
H.eq(commands.get("one").doc, "doc")
H.eq(commands.get("nope"), nil)

commands.run("one", "x")
H.eq(take(), "pre:one,run:1:x,post:one,undo:one")
H.eq(commands.last, "one")
H.eq(commands.this, nil)
H.eq(commands.busy(), false)

-- this inside a command
commands.define("who", function() add("this=" .. commands.this) end)
commands.run("who")
H.eq(take(), "pre:who,this=who,post:who,undo:who")
H.eq(commands.last, "who")

-- function command
commands.run(function() add("anon") end)
H.eq(take(), "pre:<anonymous>,anon,post:<anonymous>,undo:<anonymous>")

-- errors are contained, completion still runs
commands.define("boom", function() error("kaboom", 0) end)
commands.run("boom")
H.eq(take(), "pre:boom,post:boom,undo:boom")
H.eq(echo.last, "kaboom")
H.eq(echo.last_error, true)
H.eq(commands.last, "boom")
commands.run("missing")
H.eq(echo.last, "unknown command: missing")
H.eq(take(), "")
-- errors in the completion steps are contained too
undo.command_done = function() error("undo broke") end
commands.run("one")
H.eq(commands.last, "one")
H.ok(echo.last:find("undo broke"))
undo.command_done = function(b, n) add("undo:" .. n) end
take()

-- nested run calls directly
commands.define("outer", function() add("o1"); commands.run("one", "n"); add("o2") end)
commands.run("outer")
H.eq(take(), "pre:outer,o1,run:1:n,o2,post:outer,undo:outer")

-- suspension in a prompt
local answer
commands.define("ask", function()
  add("asking")
  answer = prompt.read("Name")
  add("got:" .. tostring(answer))
end)
commands.run("ask")
H.eq(take(), "pre:ask,asking")
H.eq(commands.busy(), true)
H.eq(commands.this, "ask")
H.eq(commands.last, "outer")
H.eq(prompt.active(), true)
H.type("bob")
take() -- typing runs self_insert commands in the minibuffer
H.keys("enter")
H.eq(take(), "got:bob,post:ask,undo:ask")
H.eq(answer, "bob")
H.eq(commands.busy(), false)
H.eq(commands.last, "ask")
H.eq(commands.this, nil)

-- error after resuming still completes
commands.define("ask_boom", function() prompt.read("x"); error("late", 0) end)
commands.run("ask_boom"); take()
H.keys("enter")
H.eq(take(), "post:ask_boom,undo:ask_boom")
H.eq(echo.last, "late")

-- commands bound to keys get run through the loop
keymap.bind(keymap.global, "f6", "one")
H.keys("f6")
H.eq(take(), "pre:one,run:0:nil,post:one,undo:one")

-- source metadata & commands.list()
local info = commands.get("one")
H.ok(type(info.source_file) == "string" and info.source_file:find("test_commands.lua", 1, true), "source_file")
H.ok(type(info.source_line) == "number" and info.source_line > 0, "source_line")
local clist = commands.list()
H.ok(#clist > 0, "list non-empty")
for i = 2, #clist do
  H.ok(clist[i - 1] < clist[i], "list sorted")
end

-- prefix_arg helpers & frame().data
H.eq(commands.prefix_arg, nil)
H.eq(commands.numeric_prefix(), 1)
H.eq(commands.numeric_prefix(4), 4)
commands.set_prefix_arg({ 4 })
H.eq(commands.numeric_prefix(), 4)
commands.set_prefix_arg({ 16 })
H.eq(commands.numeric_prefix(), 16)
commands.set_prefix_arg("-")
H.eq(commands.numeric_prefix(), -1)
commands.set_prefix_arg(7)
H.eq(commands.numeric_prefix(), 7)
commands.clear_prefix_arg()
H.eq(commands.prefix_arg, nil)

local seen_prefix, seen_frame_data
commands.define("use_prefix", function()
  seen_prefix = commands.numeric_prefix()
  local f = commands.frame()
  H.ok(type(f) == "table" and type(f.data) == "table", "frame.data exists")
  f.data.tag = "ok"
  seen_frame_data = f.data.tag
end)
commands.set_prefix_arg(5)
commands.run("use_prefix")
H.eq(seen_prefix, 5)
H.eq(seen_frame_data, "ok")
H.eq(commands.prefix_arg, nil, "cleared after command finishes")

-- universal_argument: C-u -> {4}, C-u C-u -> {16}, digits, minus, and re-dispatch
commands.run("universal_argument")
H.eq(commands.prefix_arg[1], 4, "first universal_argument gives {4}")
H.keys("C-u")
H.eq(commands.prefix_arg[1], 16, "second C-u multiplies to {16}")
H.type("23")
H.eq(commands.prefix_arg, 23, "digits set integer prefix")
commands.define("capture_prefix", function() seen_prefix = commands.numeric_prefix() end)
keymap.bind(keymap.global, "f7", "capture_prefix")
H.keys("f7")
H.eq(seen_prefix, 23, "re-dispatched key sees prefix_arg")
H.eq(commands.prefix_arg, nil, "cleared after target command")

-- universal_argument with minus sign
commands.run("universal_argument")
H.type("-")
H.eq(commands.prefix_arg, "-", "minus sets '-'")
H.type("3")
H.eq(commands.prefix_arg, -3, "minus + digit sets negative integer")
H.keys("C-g")
H.eq(commands.prefix_arg, nil, "C-g clears prefix_arg")

-- multi-buffer undo.take_touched()
do
  local b2 = buffer.new("touched-test")
  local orig_take = undo.take_touched
  local orig_done = undo.command_done
  local done_bufs = {}
  undo.take_touched = function() return { b2 } end
  undo.command_done = function(b, n) done_bufs[#done_bufs + 1] = b end
  commands.run("one")
  H.eq(#done_bufs, 2, "command_done called for touched buffer and current buffer")
  H.eq(done_bufs[1], b2)
  H.eq(done_bufs[2], buffer.current())
  undo.take_touched = orig_take
  undo.command_done = orig_done
end

-- run_after executes queued command as a genuine top-level command preserving prefix_arg
do
  local seen_p
  commands.define("defer_target", function()
    seen_p = commands.numeric_prefix()
    add("target:" .. commands.this)
  end)
  commands.define("defer_launcher", function()
    local saved = commands.prefix_arg
    add("launch:" .. commands.this)
    commands.run_after("defer_target", saved)
  end)
  take()
  commands.set_prefix_arg(9)
  commands.run("defer_launcher")
  H.eq(take(),
    "pre:defer_launcher,launch:defer_launcher,post:defer_launcher,undo:defer_launcher," ..
    "pre:defer_target,target:defer_target,post:defer_target,undo:defer_target",
    "run_after runs target as top-level command")
  H.eq(seen_p, 9, "run_after preserved prefix_arg")
  H.eq(commands.last, "defer_target", "commands.last records target command")
  H.eq(commands.prefix_arg, nil, "prefix_arg cleared after target finishes")
end

undo.command_done = real_done
