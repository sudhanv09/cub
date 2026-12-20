jit.off()
local H = dofile("test/lua/helpers.lua")
local core = require "core"
local ffi = core.ffi
local keymap = require "keymap"
local commands = require "commands"
local echo = require "echo"

local log = {}
local function rec(name) return function(...) log[#log + 1] = name end end
local function take() local l = table.concat(log, ","); log = {}; return l end
commands.define("self_insert", function(t) log[#log + 1] = "ins:" .. t end)
commands.define("a_cmd", rec("a_cmd"))
commands.define("save", rec("save"))

local function text_event(t)
  local ev = ffi.new("CubEvent")
  ev.kind = core.EV.TEXT
  ev.text_len = #t
  ffi.copy(ev.text, t, #t)
  return ev
end
local function key(spec) H.dispatch(H.key_event(spec)) end
local function text(t) H.dispatch(text_event(t)) end

-- notation
H.eq(keymap.normalize("S-C-x"), "C-S-x")
H.eq(keymap.normalize("s-S-M-C-x"), "C-M-S-s-x")
H.eq(keymap.normalize("C-x   C-s"), "C-x C-s")
H.eq(keymap.normalize("C--"), "C--")
H.eq(keymap.normalize("-"), "-")
H.eq(keymap.normalize("f5"), "f5")
H.eq(keymap.normalize("C-x ("), "C-x (")
for _, bad in ipairs { "", "   ", "C-", "C-C-x", "A", "C-A", "foo", "f13", "C-xx", "enterx" } do
  H.ok(not pcall(keymap.normalize, bad), "should be invalid: '" .. bad .. "'")
end
H.ok(not pcall(keymap.bind, keymap.new(), "x", 42), "bad command type")

local ev = H.key_event("S-C-x")
H.eq(keymap.key_of(ev), "C-S-x")
H.eq(keymap.key_of(H.key_event("s-M-left")), "M-s-left")
H.eq(keymap.key_of(H.key_event("enter")), "enter")
local tev = text_event("a")
H.eq(keymap.key_of(tev), nil)

-- bind / unbind / nested
local m = keymap.new()
keymap.bind(m, "C-x C-s", "save")
keymap.bind(m, "C-x 4 f", "a_cmd")
keymap.bind(m, "S-C-q", "a_cmd")
keymap.push(m)
H.eq(keymap.lookup("C-x C-s"), "save")
H.eq(type(keymap.lookup("C-x")), "table")
H.eq(type(keymap.lookup("C-x 4")), "table")
H.eq(keymap.lookup("C-x 4 f"), "a_cmd")
H.eq(keymap.lookup("C-S-q"), "a_cmd")
H.eq(keymap.lookup("C-x C-z"), nil)
keymap.unbind(m, "C-x 4 f")
H.eq(keymap.lookup("C-x 4"), nil, "empty prefix pruned")
H.eq(keymap.lookup("C-x C-s"), "save", "sibling survives")
keymap.unbind(m, "C-x C-s")
H.ok(type(keymap.lookup("C-x")) ~= "table", "prefix pruned")
keymap.unbind(m, "C-x C-s") -- unbinding nothing is fine
keymap.bind(m, "C-x", "a_cmd")
keymap.bind(m, "C-x C-s", "save") -- replaces the command by a prefix
H.eq(keymap.lookup("C-x C-s"), "save")
keymap.pop(m)
H.eq(keymap.lookup("C-x C-s"), nil)

-- pending prefix, completion
local g = keymap.global
keymap.bind(g, "C-x C-s", "save")
keymap.bind(g, "C-x 4 f", "a_cmd")
keymap.bind(g, "f5", function() log[#log + 1] = "f5" end)
H.keys("C-x")
H.eq(echo.last, "C-x-")
H.eq(keymap.pending(), "C-x")
H.keys("4")  -- printable KEY while pending continues the sequence
H.eq(echo.last, "C-x 4-")
H.keys("f")
H.eq(take(), "a_cmd")
H.eq(keymap.pending(), nil)
H.eq(echo.last, "C-x 4-", "no echo change on completion")
H.keys("C-x C-s")
H.eq(take(), "save")
H.keys("f5")
H.eq(take(), "f5")

-- undefined sequence
H.keys("C-x C-y")
H.eq(echo.last, "C-x C-y is undefined")
H.eq(keymap.pending(), nil)
H.eq(take(), "")
H.keys("f9")
H.eq(echo.last, "f9 is undefined")
-- cancel
H.keys("C-x C-g")
H.eq(echo.last, "Quit")
H.eq(keymap.pending(), nil)
H.keys("C-f12")
H.eq(echo.last, "C-f12 is undefined", "cancelled prefix does not linger")
H.eq(take(), "")

-- printable KEY ignored without prefix; TEXT does the typing
key("a"); key("space"); key("S-a"); key("1"); key(".")
H.eq(take(), "")
H.eq(keymap.pending(), nil)

-- plain typing in both orders: exactly one self_insert per keystroke
text("a"); key("a")       -- X11: TEXT first
key("b"); text("b")       -- Wayland: KEY first
text("A"); key("S-a")
key("S-1"); text("!")
key("space"); text(" ")
H.eq(take(), "ins:a,ins:b,ins:A,ins:!,ins: ")

-- sequences with TEXT-first (X11) delivery
H.keys("C-x")
text("4"); key("4")
text("f"); key("f")
H.eq(take(), "a_cmd")
H.eq(keymap.pending(), nil)
text("a"); key("a") -- twin of f is gone: typing works again
H.eq(take(), "ins:a")
-- sequences with KEY-first (Wayland) delivery
H.keys("C-x"); key("4"); text("4"); key("f"); text("f")
H.eq(take(), "a_cmd")
text("z"); H.eq(take(), "ins:z", "swallow ended")

-- swallow flag expires on any other event
keymap.bind(g, "C-x s", "save")
H.keys("C-x"); key("s")   -- KEY-first, twin TEXT expected
H.eq(take(), "save")
key("f5")                  -- other event: expectation dropped
H.eq(take(), "f5")
text("s")
H.eq(take(), "ins:s")
keymap.unbind(g, "C-x s")

-- shifted symbol with a prefix (Wayland order): KEY S-9 waits for the TEXT
keymap.bind(g, "C-x (", "a_cmd")
H.keys("C-x"); key("S-9"); H.eq(keymap.pending(), "C-x"); text("(")
H.eq(take(), "a_cmd")
H.keys("C-x"); text("("); key("S-9")
H.eq(take(), "a_cmd")
keymap.unbind(g, "C-x (")
-- uppercase TEXT with a prefix is S-<letter>
keymap.bind(g, "C-x S-a", "save")
H.keys("C-x"); text("A"); key("S-a")
H.eq(take(), "save")

-- C-g with nothing pending is a normal key
keymap.bind(g, "C-g", "a_cmd")
H.keys("C-g")
H.eq(take(), "a_cmd")

-- stack: overlay, exclusive, text, default
local overlay = keymap.new()
keymap.bind(overlay, "f5", function() log[#log + 1] = "overlay-f5" end)
keymap.push(overlay)
H.keys("f5"); H.eq(take(), "overlay-f5")
H.keys("C-x C-s"); H.eq(take(), "save", "non-exclusive overlay falls through")
local seen = {}
local ex = keymap.new()
ex.exclusive = true
ex.text = function(t) seen[#seen + 1] = "text:" .. t end
ex.default = function(k) seen[#seen + 1] = "default:" .. k end
keymap.bind(ex, "enter", function() seen[#seen + 1] = "enter" end)
keymap.bind(ex, "y", function() seen[#seen + 1] = "y" end)
keymap.push(ex)
H.keys("f5"); H.eq(take(), "", "exclusive stops lookup")
H.keys("C-x"); H.eq(keymap.pending(), nil)
H.keys("enter")
text("q"); key("q")
H.keys("q")  -- printable unbound KEY: ignored, no default
key("y"); text("y")     -- bound printable key; TEXT twin swallowed
text("y"); key("y")     -- TEXT-first
H.eq(table.concat(seen, ","), "default:f5,default:C-x,enter,text:q,y,y")
keymap.pop(ex)
text("k"); H.eq(take(), "ins:k")
-- exclusive without text drops TEXT
local ex2 = keymap.new(); ex2.exclusive = true
keymap.push(ex2); text("k"); H.eq(take(), ""); keymap.pop(ex2)
-- top map text handler without exclusive
local tm = keymap.new(); local got
tm.text = function(t) got = t end
keymap.push(tm); text("é"); H.eq(got, "é"); keymap.pop(tm)
text("é"); H.eq(take(), "ins:é")
keymap.pop(overlay)
H.eq(#keymap.stack, 0)
