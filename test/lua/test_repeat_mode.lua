-- repeat_mode: the last key of a multi-key command repeats it until any other key.
local H = dofile("test/lua/helpers.lua")
local commands = require "commands"
local config = require "config"
local keymap = require "keymap"
local vars = require "vars"
local window = require "window"

-- Real keyboards send a printable key and then its text.
local function press(ch)
  H.keys(ch == " " and "space" or ch)
  H.type(ch)
end

window.delete_others()
H.set_text("", 0)
H.keys("C-x 3 C-x 3")
local wins = window.list()
H.eq(#wins, 3)
window.select(wins[1])

H.keys("C-x o")
H.type("o") -- the twin of C-x o
H.eq(window.current(), wins[2])
press("o")
H.eq(window.current(), wins[3])
H.eq(commands.last, "other_window", "repeat (C-x z) would repeat the same command")
press("o")
H.eq(window.current(), wins[1])
-- Any other key ends it and works normally; o is then typed.
press("x")
H.eq(H.text(), "x")
press("o")
H.eq(H.text(), "xo")
H.eq(window.current(), wins[1])
-- A bound key too.
H.keys("C-x o")
H.type("o")
H.keys("C-a")
press("o")
H.eq(H.text(), "oxo")
window.delete_others()

-- Undo: u goes on undoing.
H.set_text("", 0)
H.type("aa")
H.keys("enter")
H.type("bb")
H.keys("enter")
H.type("cc")
H.keys("C-x u")
H.type("u")
H.eq(H.text(), "aa\nbb\n")
press("u")
H.eq(H.text(), "aa\nbb")
press("u")
H.eq(H.text(), "aa\n")
press("!")
H.eq(H.text(), "aa\n!", "another key is typed")

-- Buffer cycling and text scale.
local turns = {}
for _, name in ipairs { "next_buffer", "previous_buffer" } do
  commands.define(name, function() turns[#turns + 1] = name end, "stand-in")
end
keymap.bind(keymap.global, "C-x right", "next_buffer")
H.keys("C-x right right left")
H.eq(table.concat(turns, " "), "next_buffer next_buffer previous_buffer")

local size = config.font_px
H.keys("C-x C-=")
H.eq(config.font_px, size + 2)
press("=")
press("+")
H.eq(config.font_px, size + 6)
press("-")
H.eq(config.font_px, size + 4)
press("0")
H.eq(config.font_px, size)

-- Other commands can join with a group of their own.
local resized = {}
commands.define("test_taller", function() resized[#resized + 1] = "^" end, "test")
commands.define("test_wider", function() resized[#resized + 1] = "}" end, "test")
keymap.repeat_group { ["^"] = "test_taller", ["}"] = "test_wider" }
keymap.bind(keymap.global, "C-x ^", "test_taller")
H.set_text("", 0)
H.keys("C-x")
H.type("^")
press("}")
press("^")
H.eq(table.concat(resized), "^}^")
H.eq(H.text(), "")

-- Not after a single key or M-x, not with a minibuffer open, and not when switched off.
keymap.bind(keymap.global, "f9", "test_taller")
H.keys("f9")
press("^")
H.eq(H.text(), "^")
H.set_text("", 0)
H.keys("M-x")
H.type("test_taller")
H.keys("enter")
press("}")
H.eq(H.text(), "}")
H.keys("M-x C-x u")
press("u")
H.eq(H.minibuffer(), "M-x: u", "typed into the minibuffer")
H.keys("C-g")

H.ok(vars.set("repeat_mode", false))
H.set_text("", 0)
H.keys("C-x")
H.type("^")
press("^")
H.eq(H.text(), "^")
