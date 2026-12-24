-- merge_mode: conflict markers coloured, moved between and resolved.
local H = dofile("test/lua/helpers.lua")
require("bindings").apply("emacs")
local core = require "core"
local commands = require "commands"
local files = require "cmd.files"
local modes = require "modes"
local decor = require "decor"
local narrow = require "narrow"

local two = "a\n<<<<<<< HEAD\nmine\n=======\nyours\n>>>>>>> br\nb\n"
  .. "<<<<<<< HEAD\nm2\n||||||| base\nold\n=======\ny2\n>>>>>>> br\nz\n"
local path = os.tmpname()
local function open(text)
  local f = assert(io.open(path, "wb"))
  f:write(text)
  f:close()
  local buffer = require "buffer"
  if buffer.find_by_path(path) then buffer.kill(buffer.find_by_path(path)) end
  commands.run(function() files.visit(path) end)
end
local function on() return modes.is_minor_enabled(H.buf(), "merge_mode") end

open("plain\n=======\ntitle\n>>>>>>> quoted\n")
H.ok(not on(), "no conflict, no mode")
open(two)
H.ok(on(), "on by itself")
H.ok(#decor.spans(H.buf(), "merge") >= 10, "coloured")

H.keys("C-c ^ n")
H.eq(H.point(), 2)
H.keys("C-c ^ n")
local second = two:find("<<<<<<< HEAD\nm2", 1, true) - 1
H.eq(H.point(), second)
H.keys("C-c ^ n")
H.eq(H.echo(), "No next conflict")
H.keys("C-c ^ p")
H.eq(H.point(), 2)

local rest = two:sub(second + 1)
local function keep(key, want)
  H.view():set_point(2)
  H.keys("C-c ^ " .. key)
  H.eq(H.text(), "a\n" .. want .. "b\n" .. rest, "keep " .. key)
  H.keys("C-x u")
  H.eq(H.text(), two, "one undo step " .. key)
end
keep("m", "mine\n")
keep("o", "yours\n")
keep("a", "mine\nyours\n")
H.view():set_point(2)
H.keys("C-c ^ b")
H.eq(H.text(), two, "no base part")
H.view():set_point(second + 20)
H.keys("C-c ^ b")
H.eq(H.text(), two:sub(1, second) .. "old\nz\n", "base, from inside the conflict")
H.keys("C-x u")
H.view():set_point(0)
H.keys("C-c ^ m")
H.eq(H.echo(), "No conflict at point")

H.buf().read_only = true
H.view():set_point(2)
H.keys("C-c ^ m")
H.eq(H.text(), two, "read-only")
H.buf().read_only = false

narrow.narrow(H.buf(), second, #two)
H.view():set_point(second)
H.keys("C-c ^ p")
H.eq(H.point(), second, "narrowed: nothing before")
narrow.widen(H.buf())

-- Nested and unfinished conflicts are left alone.
for _, broken in ipairs {
  "<<<<<<< a\n<<<<<<< b\n1\n=======\n2\n>>>>>>> b\n=======\n3\n>>>>>>> a\n",
  "<<<<<<< a\n1\n=======\n2\n",
  "<<<<<<< a\n1\n>>>>>>> a\n",
  "<<<<<<< a\n1\n=======\n2\n=======\n>>>>>>> a\n",
  "<<<<<<< a\n1\n=======\n2\n||||||| x\n3\n>>>>>>> a\n",
} do
  open(broken)
  if not on() then commands.run("merge_mode") end
  H.view():set_point(0)
  H.keys("C-c ^ m")
  H.eq(H.text(), broken, "unchanged")
  H.ok(H.echo():find("nothing changed", 1, true), H.echo())
end

-- jj's markers: coloured, not resolved.
local jj = "<<<<<<< conflict 1 of 1\n%%%%%%% diff from base to side #1\n-old\n+new\n"
  .. "+++++++ side #2\nother\n>>>>>>> conflict 1 of 1 ends\n"
open(jj)
H.ok(on(), "jj conflict")
H.eq(#decor.spans(H.buf(), "merge"), 6)
H.keys("C-c ^ m")
H.eq(H.text(), jj)
H.ok(H.echo():find("jj resolve", 1, true), H.echo())

-- A ======= line in the text does not make it Git's.
local titled = jj:gsub("other\n", "Title\n=======\nother\n")
open(titled)
H.keys("C-c ^ m")
H.eq(H.text(), titled)
H.ok(H.echo():find("jj resolve", 1, true), H.echo())
-- And a ------- underline does not make Git's jj's.
open("<<<<<<< a\nTitle\n-------\n=======\nx\n>>>>>>> b\n")
H.view():set_point(0)
H.keys("C-c ^ m")
H.eq(H.text(), "Title\n-------\n")

open("")
H.ok(not on(), "empty file")
os.remove(path)
