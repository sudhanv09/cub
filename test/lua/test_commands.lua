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
undo.command_done = real_done
