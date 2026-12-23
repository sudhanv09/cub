-- Regressions from the 0.2 review (base slice): undo after trim-on-save, undo recording
-- cost, errors escaping cub_dispatch, prompt with a bad key map.
jit.off()
local H = dofile("test/lua/helpers.lua")
require("bindings").apply("cua")
local core = require "core"
local config = require "config"
local commands = require "commands"
local prompt = require "prompt"
local keymap = require "keymap"
local edit = require "edit"
local undo = require "undo"
local echo = require "echo"
local buffer = require "buffer"

-- S6: hook edits at save get their own undo step
do
  local path = os.tmpname(); os.remove(path)
  local b = H.buf()
  b.path, b.name = path, path
  H.set_text("")
  config.trim_trailing_whitespace = true
  H.type("abc  ")
  H.keys("C-s")
  H.eq(H.text(), "abc", "trimmed on save")
  H.ok(not b:is_dirty(), "clean after save")
  H.keys("C-z")
  H.eq(H.text(), "abc  ", "first undo restores the trim")
  H.keys("C-z C-z")  -- typed runs split at whitespace: "  " then "abc"
  H.eq(H.text(), "", "remaining undos remove the typed text")
  config.trim_trailing_whitespace = false
  os.remove(path)
  b.path, b.name = nil, "*scratch*"
end

-- S7: recording many small inserts in one command is linear
do
  local b = buffer.new("perf", { special = true }) -- special: without the word index of completion_words
  local t0 = os.clock()
  for i = 0, 49999 do edit.insert(b, i, "x") end
  undo.command_done(b, "other")
  H.ok(os.clock() - t0 < 0.5, "50k inserts took " .. (os.clock() - t0))
  H.eq(b:len(), 50000)
  H.eq(undo.undo(b), 0)
  H.eq(b:len(), 0, "one step")
end

-- S8: mark past the end must not escape dispatch
do
  H.set_text("hello", 0)
  commands.define("test_far_mark", function() H.view():set_mark(100) end)
  H.ok(pcall(commands.run, "test_far_mark"))
  H.eq(H.view():mark(), 5, "mark clamped")
  local v = H.view()
  v._mark.pos = 100 -- even a stale raw mark must not break dispatch
  v.mark_active = true
  H.ok(pcall(H.keys, "right"), "dispatch survives")
  v.mark_active = false
  H.set_text("", 0)
end

-- S9: invalid key in opts.keys leaves no dead prompt map
do
  local depth = #keymap.stack
  commands.run(function() prompt.read("Bad", { keys = { ["not a key!!"] = function() end } }) end)
  H.eq(echo.last_error, true, "error echoed")
  H.eq(#keymap.stack, depth, "keymap stack restored")
  H.eq(prompt.active(), false)
  H.set_text("", 0)
  H.type("ab")
  H.eq(H.text(), "ab", "typing goes to the buffer")
  H.set_text("", 0)
end
