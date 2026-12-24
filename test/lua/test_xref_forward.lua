-- xref: M-, goes back through followed references, C-M-, forward again.
local H = dofile("test/lua/helpers.lua")
local buffer = require "buffer"
local commands = require "commands"
local xref = require "xref"

local a = H.buf()
H.set_text("one two three four", 0)
local function jump(pos)
  commands.run(function() xref.jump({ buf = a, pos = pos }) end)
end

H.keys("C-M-,")
H.eq(H.echo(), "Nowhere to go forward to")
jump(4)
jump(8)
H.keys("M-,")
H.eq(H.point(), 4)
H.keys("M-,")
H.eq(H.point(), 0)
H.keys("C-M-,")
H.eq(H.point(), 4, "forward")
H.keys("C-M-,")
H.eq(H.point(), 8, "forward again")
H.keys("C-M-,")
H.eq(H.point(), 8, "no further")
H.keys("M-,")
H.eq(H.point(), 4, "back after forward")
jump(14)
H.keys("C-M-,")
H.eq(H.point(), 14, "a new jump drops the way forward")
H.keys("M-,")
H.eq(H.point(), 4)

-- Across buffers; a killed buffer without a file is passed over.
local b = buffer.new("other")
require("edit").replace(b, 0, 0, "xyz", { undo = false })
commands.run(function() xref.jump({ buf = b, pos = 2 }) end)
H.keys("M-,")
H.eq(H.buf(), a)
H.keys("C-M-,")
H.eq(H.buf(), b)
H.eq(H.point(), 2)
H.keys("M-,")
buffer.kill(b)
H.keys("C-M-,")
H.eq(H.buf(), a)
H.eq(H.echo(), "Nowhere to go forward to")
