jit.off()
local H = dofile("test/lua/helpers.lua")
local commands = require "commands"
local prompt = require "prompt"
local echo = require "echo"
local keymap = require "keymap"

local result
local function ask(label, opts)
  result = "unset"
  commands.run(function() result = prompt.read(label, opts) end)
end

H.ok(not pcall(prompt.read, "x"), "read outside a command raises")
H.eq(prompt.active(), false)

-- accept
ask("Find")
H.eq(prompt.active(), true)
H.eq(H.minibuffer(), "Find: ")
H.type("abc")
H.eq(H.minibuffer(), "Find: abc")
H.keys("a")   -- stray printable KEY (no TEXT) does nothing
H.keys("f5")
H.eq(H.minibuffer(), "Find: abc")
H.keys("enter")
H.eq(result, "abc")
H.eq(prompt.active(), false)
H.eq(echo.last, "")
H.eq(#keymap.stack, 0)

-- empty accept is "" not nil
ask("E"); H.keys("enter"); H.eq(result, "")

-- cancel
ask("C"); H.type("zz"); H.keys("escape"); H.eq(result, nil)
H.eq(prompt.active(), false)
ask("C"); H.type("zz"); H.keys("C-g"); H.eq(result, nil)

-- initial text, backspace over UTF-8
ask("U", { initial = "aé" })
H.eq(H.minibuffer(), "U: aé")
H.type("€😀")
H.keys("backspace"); H.eq(H.minibuffer(), "U: aé€")
H.keys("backspace backspace"); H.eq(H.minibuffer(), "U: a")
H.keys("backspace backspace backspace"); H.eq(H.minibuffer(), "U: ")
H.keys("enter"); H.eq(result, "")
ask("U", { initial = "é" }); H.keys("enter"); H.eq(result, "é")

-- tab completion and on_change
local changes = {}
ask("Cmd", {
  complete = function(t) if t == "sa" then return "save" end return t end,
  on_change = function(t) changes[#changes + 1] = t end,
})
H.type("sa")
H.keys("tab"); H.eq(H.minibuffer(), "Cmd: save")
H.keys("tab")                      -- no change: no extra call
H.keys("backspace")
H.keys("enter")
H.eq(result, "sav")
H.eq(table.concat(changes, ","), "s,sa,save,sav")
ask("NoComplete"); H.type("x"); H.keys("tab"); H.eq(H.minibuffer(), "NoComplete: x"); H.keys("escape")

-- extra keys
local state_seen
ask("K", {
  keys = {
    ["C-u"] = function(st) st.text = "" end,
    ["f2"] = function(st) state_seen = st.text; st.accept() end,
    ["C-d"] = function(st) st.cancel() end,
    ["C-w"] = function(st) st.text = st.text .. "!" end,
  },
  on_change = function(t) changes[#changes + 1] = "k:" .. t end,
})
changes = {}
H.type("hello"); H.keys("C-u"); H.eq(H.minibuffer(), "K: ")
H.type("hi"); H.keys("C-w"); H.eq(H.minibuffer(), "K: hi!")
H.keys("f2")
H.eq(state_seen, "hi!"); H.eq(result, "hi!")
H.eq(changes[#changes - 1], "k:hi", "")
H.eq(changes[#changes], "k:hi!")
ask("K", { keys = { ["C-d"] = function(st) st.cancel() end } })
H.keys("C-d"); H.eq(result, nil); H.eq(prompt.active(), false)
-- keys may override defaults
ask("O", { keys = { enter = function(st) st.text = "over"; st.accept() end } })
H.keys("enter"); H.eq(result, "over")

-- history
ask("H"); H.type("one"); H.keys("enter")
ask("H"); H.type("two"); H.keys("enter")
ask("Other"); H.keys("up"); H.eq(H.minibuffer(), "Other: ", "history is per label"); H.keys("escape")
ask("H"); H.type("dra")
H.keys("up"); H.eq(H.minibuffer(), "H: two")
H.keys("up"); H.eq(H.minibuffer(), "H: one")
H.keys("up"); H.eq(H.minibuffer(), "H: one")
H.keys("down"); H.eq(H.minibuffer(), "H: two")
H.keys("down"); H.eq(H.minibuffer(), "H: dra")
H.keys("down"); H.eq(H.minibuffer(), "H: dra")
H.keys("up enter"); H.eq(result, "two")
ask("H"); H.keys("up"); H.eq(H.minibuffer(), "H: two", "repeat moves to the end"); H.keys("up"); H.eq(H.minibuffer(), "H: one"); H.keys("escape")
ask("H"); H.type("x"); H.keys("escape")
ask("H"); H.keys("up"); H.eq(H.minibuffer(), "H: two", "cancelled text is not remembered"); H.keys("escape")

-- yes_no
local function yn(label)
  result = "unset"
  commands.run(function() result = prompt.yes_no(label) end)
end
yn("Sure?"); H.eq(H.minibuffer(), "Sure? (y/n): "); H.eq(prompt.active(), true)
H.type("x"); H.keys("enter"); H.eq(result, "unset")
H.type("y"); H.eq(result, true); H.eq(prompt.active(), false); H.eq(echo.last, "")
yn("Sure?"); H.type("n"); H.eq(result, false)
yn("Sure?"); H.type("Y"); H.eq(result, true)
yn("Sure?"); H.keys("escape"); H.eq(result, false)
yn("Sure?"); H.keys("C-g"); H.eq(result, false)
-- both delivery orders for the answer key
yn("Sure?"); H.keys("y"); H.type("y"); H.eq(result, true)
yn("Sure?"); H.type("n"); H.keys("n"); H.eq(result, false)
H.eq(#keymap.stack, 0)
H.eq(commands.busy(), false)

-- a command that finishes after the prompt keeps running its remaining code
local order = {}
commands.run(function()
  order[#order + 1] = "before"
  local a = prompt.read("A")
  local b = prompt.read("B")
  order[#order + 1] = a .. "+" .. b
end)
H.type("1"); H.keys("enter"); H.eq(H.minibuffer(), "B: ")
H.type("2"); H.keys("enter")
H.eq(table.concat(order, ","), "before,1+2")
