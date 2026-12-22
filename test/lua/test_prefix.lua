-- M-0..M-9 and M-- build the numeric prefix argument.
local H = dofile("test/lua/helpers.lua")
local commands = require "commands"

H.set_text(("x"):rep(400), 0)
H.keys("M-5")
H.eq(H.echo(), "C-u 5-")
H.keys("C-f")
H.eq(H.point(), 5, "M-5 C-f")
H.keys("C-f")
H.eq(H.point(), 6, "the argument is used once")

-- Further digits, plain or with Meta.
H.keys("M-1")
H.type("2")
H.keys("C-f")
H.eq(H.point(), 18, "M-1 2")
H.keys("M-1 M-0 C-f")
H.eq(H.point(), 28, "M-1 M-0")

-- Negative arguments.
H.keys("M-- C-f")
H.eq(H.point(), 27, "M-- is -1")
H.keys("M-- M-3 C-f")
H.eq(H.point(), 24, "M-- M-3")
H.keys("M--")
H.type("4")
H.keys("C-b")
H.eq(H.point(), 28, "M-- 4")
H.keys("M-2 M-- C-f")
H.eq(H.point(), 26, "M-- negates a number")
H.keys("C-u M-7 C-f")
H.eq(H.point(), 33, "a digit after C-u replaces the 4")

-- C-g cancels; typing after it is plain.
H.keys("M-5 C-g")
H.eq(commands.prefix_arg, nil)
H.keys("C-f")
H.eq(H.point(), 34)
