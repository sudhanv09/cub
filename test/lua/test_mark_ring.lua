-- Global mark ring (C-x C-SPC), M-, across buffers, and matching_bracket on C-].
local H = dofile("test/lua/helpers.lua")
local buffer = require "buffer"
local edit = require "edit"

local function make(name, text)
  local b = buffer.new(name)
  edit.insert(b, 0, text, { undo = false })
  return b
end

local function show(b)
  H.view():set_buffer(b)
  buffer.set_current(b)
end

local function at(b, pos, what)
  H.ok(H.buf() == b, what .. ": buffer is " .. H.buf().name)
  H.eq(H.point(), pos, what .. ": point")
end

H.keys("C-x C-space")
H.eq(H.echo(), "No global mark set")

local a = make("a", "0123456789")
local b = make("b", "0123456789")
local c = make("c", "0123456789")

-- A mark in a buffer other than the newest global entry's is also pushed there.
show(a)
H.view():set_point(1)
H.keys("C-space")
H.view():set_point(2)
H.keys("C-space") -- same buffer: the global ring keeps position 1
show(b)
H.view():set_point(3)
H.keys("C-space")
show(c)
H.view():set_point(4)
H.keys("C-space C-g")
show(a)
H.view():set_point(9)

-- Newest first, rotating.
H.keys("C-x C-space")
at(c, 4, "newest")
H.keys("C-x C-space")
at(b, 3, "then b")
H.keys("C-x C-space")
at(a, 1, "then a, at its first mark")
H.keys("C-x C-space")
at(c, 4, "and c again: the ring rotates")
H.keys("C-x C-space C-x C-space")
at(a, 1, "round to a")

-- Entries follow edits, and killed buffers leave the ring.
edit.insert(c, 0, "__")
buffer.kill(b)
H.keys("C-x C-space")
at(c, 6, "c moved with the text")
H.keys("C-x C-space")
at(a, 1, "b was skipped")

-- M-, returns through the current buffer's marks, then to other buffers.
local d = make("d", "one\ntwo\nthree")
local e = make("e", "alpha\nbeta")
show(d)
H.view():set_point(4)
H.keys("M->")
show(e)
H.view():set_point(6)
H.keys("M-<")
H.keys("M-,")
at(e, 6, "back within e")
H.keys("M-,")
at(d, 4, "then to the other buffer")

-- A jump with the region active keeps the region and pushes nothing.
H.set_text("abc\ndef", 1)
H.keys("C-space M->")
local s, f = H.selection()
H.eq(s, 1, "region start")
H.eq(f, 7, "region end")

-- matching_bracket.
H.set_text("(a[b]c)", 0)
H.keys("C-]")
H.eq(H.point(), 6, "to the closing bracket")
H.keys("M-,")
H.eq(H.point(), 0, "a bracket jump is recorded")
