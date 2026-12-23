-- CRLF files are edited with "\n" and written back with "\r\n"; mixed files stay byte-exact.
jit.off()
local H = dofile("test/lua/helpers.lua")
local core = require "core"
local commands = require "commands"
local config = require "config"
local prompt = require "prompt"

local dir = "build/test_crlf_tmp"
os.execute("rm -rf " .. dir .. " && mkdir -p " .. dir)

local function write(path, text)
  local f = assert(io.open(path, "wb"))
  f:write(text)
  f:close()
end

local function slurp(path)
  local f = io.open(path, "rb")
  if not f then return nil end
  local text = f:read("*a")
  f:close()
  return text
end

local function open(path)
  H.keys("C-x C-f")
  local mb = require("minibuffer").active()
  mb.state.text = path
  H.keys("M-enter")
  return H.buf()
end

local function shows_crlf()
  local _, right = H.mode_line()
  return right:find("CRLF", 1, true) ~= nil
end

-- Load, edit and save.
local path = dir .. "/dos.txt"
write(path, "one\r\ntwo\r\n\r\nlast")
local buf = open(path)
H.eq(H.text(), "one\ntwo\n\nlast", "held with \\n")
H.ok(core.buf.crlf(buf.id), "marked CRLF")
H.ok(shows_crlf(), "mode line names CRLF")
H.ok(not buf:is_dirty(), "clean after load")
H.keys("C-e")
H.type("!")
H.keys("enter")
H.keys("C-x C-s")
H.eq(slurp(path), "one!\r\n\r\ntwo\r\n\r\nlast", "written with \\r\\n")
H.ok(not buf:is_dirty(), "clean after save")
H.type("?")
H.keys("C-x C-s")
H.ok(not prompt.active(), "the recorded mtime is that of the written file")
H.eq(slurp(path), "one!\r\n?\r\ntwo\r\n\r\nlast")

-- A literal "\r" at the end of a line survives the round trip.
local cr = dir .. "/cr.txt"
write(cr, "a\r\r\nb\rc\r\n")
open(cr)
H.eq(H.text(), "a\r\nb\rc\n", "one '\\r' per line ending is removed")
H.keys("C-e")
H.type("x")
H.keys("backspace C-x C-s")
H.eq(slurp(cr), "a\r\r\nb\rc\r\n", "written back")

-- Mixed endings and LF files are byte-exact.
for name, bytes in pairs {
  mixed = "a\r\nb\nc\r\n", mixed_first_lf = "a\nb\r\n", lf = "a\nb\n", bare_cr = "a\rb\r",
} do
  local p = dir .. "/" .. name
  write(p, bytes)
  local b = open(p)
  H.eq(H.text(), bytes, name .. " loaded as is")
  H.ok(not core.buf.crlf(b.id), name .. " is not CRLF")
  H.ok(not shows_crlf(), name .. " mode line")
  H.type("z")
  H.keys("C-x C-s")
  H.eq(slurp(p), "z" .. bytes, name .. " saved")
end

-- Revert detects the endings anew.
local r = dir .. "/revert.txt"
write(r, "a\r\nb\r\n")
buf = open(r)
H.type("q")
write(r, "c\nd\n")
commands.run("revert")
H.type("y")
H.eq(H.text(), "c\nd\n", "reverted")
H.ok(not buf:is_dirty(), "clean after revert")
H.ok(not core.buf.crlf(buf.id), "now LF")
write(r, "e\r\nf\r\n")
commands.run("revert")
H.eq(H.text(), "e\nf\n", "reverted to CRLF file")
H.ok(core.buf.crlf(buf.id), "CRLF again")

-- A mixed CRLF line: vertical motion onto it must not land between '\r' and '\n'.
H.set_text("x\n\r\ny\n", 0)
H.keys("C-n")
H.eq(H.point(), 2, "vertical motion onto an empty mixed CRLF line")
H.eq(H.buf():cluster_start(H.point()), H.point(), "point on a cluster boundary")
H.eq(H.view():pos_at_column(1, 0), 2, "pos_at_column before CRLF")
H.type("Z")
H.eq(H.text(), "x\nZ\r\ny\n", "typing stays before CRLF")

-- Autosave keeps the endings; recovery reads them back.
config.autosave_keystrokes = 1
local a = dir .. "/auto.txt"
write(a, "a\r\nb\r\n")
open(a)
H.type("x")
H.eq(slurp(dir .. "/#auto.txt#"), "xa\r\nb\r\n", "autosave written as CRLF")
config.autosave_keystrokes = 0

local function recover(name, file_bytes, autosave_bytes)
  local p = dir .. "/" .. name
  if file_bytes then
    write(p, file_bytes)
    os.execute("touch -d '2020-01-01' " .. p)
  end
  write(dir .. "/#" .. name .. "#", autosave_bytes)
  open(p)
  H.ok(prompt.active(), name .. ": recovery offered")
  H.type("y")
  return H.buf()
end

buf = recover("rec.txt", "old\r\n", "new\r\nlines\r\n")
H.eq(H.text(), "new\nlines\n", "CRLF autosave recovered with \\n")
H.ok(core.buf.crlf(buf.id) and buf:is_dirty(), "CRLF and dirty")
H.keys("C-x C-s")
H.eq(slurp(dir .. "/rec.txt"), "new\r\nlines\r\n")

buf = recover("lf.rec", "old\n", "new\r\nlines\r\n")
H.eq(H.text(), "new\r\nlines\r\n", "the '\\r' of an LF file's autosave are text")
H.ok(not core.buf.crlf(buf.id), "stays LF")

buf = recover("gone.txt", nil, "back\r\n")
H.eq(H.text(), "back\n", "missing file: text from the autosave")
H.ok(core.buf.crlf(buf.id), "and its line endings")

os.execute("rm -rf " .. dir)
