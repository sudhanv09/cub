jit.off()
local H = dofile("test/lua/helpers.lua")
local core = require "core"
local ffi = core.ffi
local keymap = require "keymap"
require("bindings").apply("cua")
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
H.eq(echo.last, "", "prefix echo clears once command runs")
H.eq(keymap.pending(), nil)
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

-- Shifted Ctrl/Alt symbol resolution (US shift table)
H.eq(keymap.normalize("M-S-,"), "M-<")
H.eq(keymap.normalize("M-S-."), "M->")
H.eq(keymap.normalize("M-S-5"), "M-%")
H.eq(keymap.normalize("C-S--"), "C-_")
H.eq(keymap.normalize("M-S-1"), "M-!")
H.eq(keymap.normalize("M-S-2"), "M-@")
H.eq(keymap.normalize("M-S-3"), "M-#")
H.eq(keymap.normalize("M-S-4"), "M-$")
H.eq(keymap.normalize("M-S-6"), "M-^")
H.eq(keymap.normalize("M-S-7"), "M-&")
H.eq(keymap.normalize("M-S-8"), "M-*")
H.eq(keymap.normalize("M-S-9"), "M-(")
H.eq(keymap.normalize("M-S-0"), "M-)")
H.eq(keymap.normalize("M-S-="), "M-+")
H.eq(keymap.normalize("M-S-["), "M-{")
H.eq(keymap.normalize("M-S-]"), "M-}")
H.eq(keymap.normalize("M-S-\\"), "M-|")
H.eq(keymap.normalize("M-S-;"), "M-:")
H.eq(keymap.normalize("M-S-'"), 'M-"')
H.eq(keymap.normalize("M-S-/"), "M-?")
H.eq(keymap.normalize("M-S-`"), "M-~")
H.eq(keymap.normalize("M-<"), "M-<")
H.eq(keymap.normalize("C-_"), "C-_")
H.eq(keymap.normalize("C-S-a"), "C-S-a", "letters keep S- modifier")
H.eq(keymap.normalize("S-9"), "S-9", "bare S- without C/M stays S-9")

H.eq(keymap.key_of(H.key_event("M-S-,")), "M-<")
H.eq(keymap.key_of(H.key_event("M-S-.")), "M->")
H.eq(keymap.key_of(H.key_event("M-S-5")), "M-%")
H.eq(keymap.key_of(H.key_event("C-S--")), "C-_")
H.eq(keymap.key_of(H.key_event("C-S-a")), "C-S-a")

-- Binding with M-< matches arriving M-S-, event
commands.define("beg_buf", rec("beg_buf"))
keymap.bind(g, "M-<", "beg_buf")
H.keys("M-S-,")
H.eq(take(), "beg_buf")
keymap.unbind(g, "M-<")

-- Layered lookup & shadowing (overlay > minor > major > global)
local modes = require "modes"
local buffer = require "buffer"
local test_buf = buffer.new("layered.test")
buffer.set_current(test_buf)

local major_map = keymap.new()
local minor_map = keymap.new()
local ov_map = keymap.new()
ov_map.name = "test-overlay"

commands.define("from_global", rec("global"))
commands.define("from_major", rec("major"))
commands.define("from_minor", rec("minor"))
commands.define("from_overlay", rec("overlay"))

keymap.bind(g, "f6", "from_global")
keymap.bind(g, "C-c a", "from_global")
keymap.bind(g, "C-c b", "from_global")
keymap.bind(major_map, "f6", "from_major")
keymap.bind(major_map, "C-c a", "from_major")
keymap.bind(minor_map, "f6", "from_minor")
keymap.bind(minor_map, "C-c", "from_minor") -- leaf shadows C-c a / C-c b prefix in lower layers!
keymap.bind(ov_map, "f6", "from_overlay")

modes.define_major("layer-major-mode", { label = "LM", keymap = major_map })
modes.define_minor("layer-minor-mode", { lighter = "lm", keymap = minor_map })

modes.set_major(test_buf, "layer-major-mode")
H.keys("f6")
H.eq(take(), "major")

modes.enable_minor(test_buf, "layer-minor-mode")
H.keys("f6")
H.eq(take(), "minor")

keymap.push(ov_map)
H.keys("f6")
H.eq(take(), "overlay")

-- active_bindings & where_is respect shadowing (including prefix vs leaf collision)
local active = keymap.active_bindings(test_buf)
local by_key = {}
for _, b in ipairs(active) do by_key[b.keys] = b end
H.eq(by_key["f6"].cmd, "from_overlay")
H.eq(by_key["f6"].source, "test-overlay")
H.eq(by_key["C-c"].cmd, "from_minor")
H.eq(by_key["C-c"].source, "layer-minor-mode")
H.eq(by_key["C-c a"], nil, "prefix shadowed by higher-priority leaf C-c")
H.eq(by_key["C-c b"], nil, "prefix shadowed by higher-priority leaf C-c")

H.eq(table.concat(keymap.where_is("from_overlay", test_buf), ","), "f6")
H.eq(table.concat(keymap.where_is("from_major", test_buf), ","), "", "major completely shadowed")
H.eq(table.concat(keymap.where_is("from_global", test_buf), ","), "", "global f6 and C-c * shadowed")

-- Clean up layered test state
keymap.pop(ov_map)
modes.disable_minor(test_buf, "layer-minor-mode")
modes.set_major(test_buf, "fundamental-mode")
keymap.unbind(g, "f6")
keymap.unbind(g, "C-c a")
keymap.unbind(g, "C-c b")

-- Prefix shadowing leaf in lower layer: higher map has C-x C-s, lower has C-x
local leaf_low = keymap.new()
local pfx_high = keymap.new()
keymap.bind(leaf_low, "C-k", "from_global")
keymap.bind(pfx_high, "C-k a", "from_overlay")
modes.define_major("pfx-test-major", { label = "PM", keymap = leaf_low })
modes.set_major(test_buf, "pfx-test-major")
keymap.push(pfx_high)
local pfx_active = {}
for _, b in ipairs(keymap.active_bindings(test_buf)) do pfx_active[b.keys] = b end
H.eq(pfx_active["C-k"], nil, "lower leaf shadowed by higher prefix map")
H.eq(pfx_active["C-k a"].cmd, "from_overlay")
keymap.pop(pfx_high)
modes.set_major(test_buf, "fundamental-mode")

-- read_key_sequence: single key, multi-key prefix, shifted key, unbound key, C-g as first key, KEY/TEXT dedup
H.ok(not pcall(keymap.read_key_sequence), "read_key_sequence must run inside a command")

local rks_result
commands.define("capture_key", function()
  local seq, binding, owner = keymap.read_key_sequence()
  rks_result = { seq = seq, binding = binding, owner = owner }
end)

-- Multi-key prefix C-x C-s (does NOT execute save)
rks_result = nil
commands.run("capture_key")
H.eq(commands.busy(), true)
H.keys("C-x")
H.eq(commands.busy(), true)
H.eq(echo.last, "C-x-")
H.keys("C-s")
H.eq(commands.busy(), false)
H.eq(rks_result.seq, "C-x C-s")
H.eq(rks_result.binding, "save")
H.eq(rks_result.owner, "global")
H.eq(take(), "", "read_key_sequence must not execute binding")

-- C-g as first key cancels read_key_sequence
rks_result = nil
commands.run("capture_key")
H.keys("C-g")
H.eq(echo.last, "Quit")
H.eq(rks_result.seq, nil)
H.eq(rks_result.binding, nil)
H.eq(rks_result.owner, nil)

-- C-g mid-prefix cancels read_key_sequence
rks_result = nil
commands.run("capture_key")
H.keys("C-x C-g")
H.eq(echo.last, "Quit")
H.eq(rks_result.seq, nil)
H.eq(rks_result.binding, nil)

-- Shifted key M-S-, resolved to M-<
keymap.bind(g, "M-<", "beg_buf")
rks_result = nil
commands.run("capture_key")
H.keys("M-S-,")
H.eq(rks_result.seq, "M-<")
H.eq(rks_result.binding, "beg_buf")
keymap.unbind(g, "M-<")

-- Unbound key
rks_result = nil
commands.run("capture_key")
H.keys("f9")
H.eq(rks_result.seq, "f9")
H.eq(rks_result.binding, nil)
H.eq(rks_result.owner, "global")

-- KEY/TEXT twin dedup (Wayland order: KEY first then TEXT)
rks_result = nil
commands.run("capture_key")
key("z"); text("z")
H.eq(rks_result.seq, "z")
H.eq(take(), "", "TEXT twin swallowed after read_key_sequence")

-- KEY/TEXT twin dedup (X11 order: TEXT first then KEY)
rks_result = nil
commands.run("capture_key")
text("w"); key("w")
H.eq(rks_result.seq, "w")
H.eq(take(), "", "KEY twin swallowed after read_key_sequence")

-- clear_prefix
H.keys("C-x")
H.eq(keymap.pending(), "C-x")
keymap.clear_prefix()
H.eq(keymap.pending(), nil)

-- Lossage ring: chronological order and 100-entry cap
keymap.reset()
for i = 1, 120 do
  local ch = string.char(97 + ((i - 1) % 26))
  text(ch)
end
local loss = keymap.lossage()
H.eq(#loss, 100, "lossage capped at 100 entries")
-- Item 21 (oldest kept) is 97 + (20 % 26) = 97 + 20 = 'u'
-- Item 120 (newest) is 97 + (119 % 26) = 97 + 15 = 'p'
H.eq(loss[1].key, string.char(97 + (20 % 26)), "oldest kept entry")
H.eq(loss[1].cmd, "self_insert")
H.eq(loss[100].key, string.char(97 + (119 % 26)), "newest entry")
H.eq(loss[100].cmd, "self_insert")

-- keymap.global survives preset switches via bindings.apply
keymap.bind(keymap.global, "f11", "save")
require("bindings").apply("emacs")
H.eq(keymap.lookup("f11"), "save", "user binding in keymap.global survives emacs preset")
require("bindings").apply("cua")
H.eq(keymap.lookup("f11"), "save", "user binding in keymap.global survives cua preset")
keymap.unbind(keymap.global, "f11")
