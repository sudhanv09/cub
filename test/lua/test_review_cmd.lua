-- Regression tests for the 0.2 review of the command modules.
jit.off()
local H = dofile("test/lua/helpers.lua")
require("bindings").apply("cua")
local core = require "core"
local echo = require "echo"
local prompt = require "prompt"
local config = require "config"
local timer = require "timer"
local keymap = require "keymap"

local dir = "build/test_review_cmd_tmp"
os.execute("rm -rf " .. dir .. " && mkdir -p " .. dir)
local function slurp(path)
  local f = io.open(path, "rb"); if not f then return nil end
  local s = f:read("*a"); f:close(); return s
end
local function spit(path, s)
  local f = assert(io.open(path, "wb")); f:write(s); f:close()
end
local function old(path) os.execute("touch -d '2000-01-01' '" .. path .. "'") end
local function open_path(path)
  H.keys("C-o")
  while prompt.active() and not H.minibuffer():match("^open: ") do H.type("y") end
  for _ = 1, 200 do H.keys("backspace") end
  H.type(path)
  H.keys("enter")
end
local function valid_utf8(s)
  local i = 1
  while i <= #s do
    local c = s:byte(i)
    local n = c < 0x80 and 1 or (c >= 0xC2 and c < 0xE0) and 2 or (c >= 0xE0 and c < 0xF0) and 3 or (c >= 0xF0 and c < 0xF5) and 4 or nil
    if not n then return false end
    for k = 1, n - 1 do
      local b = s:byte(i + k)
      if not b or b < 0x80 or b >= 0xC0 then return false end
    end
    i = i + n
  end
  return true
end
local buf = H.buf()
config.autosave_idle_ms = 0
config.autosave_keystrokes = 0

-- S1: declined recovery keeps the autosave
local rec = dir .. "/rec.txt"
spit(rec, "disk\n"); old(rec)
spit(dir .. "/#rec.txt#", "PRECIOUS")
open_path(rec)
H.ok(prompt.active(), "recover question")
H.keys("escape")
H.ok(echo.last:find("kept"), "hint echoed")
config.autosave_idle_ms = 1000
config.autosave_keystrokes = 1
H.type("z")
H.eq(slurp(dir .. "/#rec.txt#"), "PRECIOUS", "declined autosave not overwritten")
H.keys("C-s")
H.type("q")
H.ok(slurp(dir .. "/#rec.txt#") ~= "PRECIOUS", "autosave works again after save")
config.autosave_idle_ms = 0
config.autosave_keystrokes = 0
H.keys("C-s")

-- S2/S3: keystroke autosave runs after the command, mode 0600
local m = dir .. "/m.txt"
spit(m, "one\ntwo\nthree\n")
os.execute("chmod 600 " .. m)
open_path(m)
H.view():set_point(0)
config.autosave_keystrokes = 2
H.type("X")
H.keys("M-down")
H.eq(slurp(dir .. "/#m.txt#"), H.text(), "autosave holds the finished command")
H.ok(slurp(dir .. "/#m.txt#"):find("two"), "contains two")
H.eq(string.format("%o", core.file.stat(dir .. "/#m.txt#").mode % 512), "600")
config.autosave_keystrokes = 0
H.keys("C-s")

-- S4: mark ring follows edits
H.set_text("ab\ncd", 1)
H.keys("C-end C-home")
H.keys("C-a delete")
H.type("é")
H.keys("M-, M-,")
H.type("x")
H.ok(valid_utf8(H.text()), "valid utf-8 after jump back: " .. H.text())

-- S5: revert snaps to a character start
local rv = dir .. "/rv.txt"
spit(rv, "aaaa")
open_path(rv)
H.view():set_point(2)
spit(rv, "€€")
H.keys("C-S-r")
H.type("x")
H.ok(valid_utf8(H.text()), "valid utf-8 after revert")
H.keys("C-S-s"); for _ = 1, 100 do H.keys("backspace") end; H.type(dir .. "/rv2.txt"); H.keys("enter")

-- S11: shifted variants
H.set_text("", 0)
H.type("ab")
H.keys("S-backspace"); H.eq(H.text(), "a")
H.keys("left S-delete"); H.eq(H.text(), "")
H.keys("S-enter"); H.eq(H.text(), "\n")
H.set_text("hello", 0)
H.keys("C-S-a C-S-c"); H.eq(H.text(), "hello")
H.keys("C-S-x"); H.eq(H.text(), "")
H.keys("C-S-v"); H.eq(H.text(), "hello")
H.keys("C-z"); H.keys("C-S-y"); H.eq(H.text(), "hello", "C-S-y redoes")
H.keys("C-S-f"); H.ok(prompt.active(), "C-S-f opens find")
H.keys("C-S-g")
while prompt.active() do H.keys("escape") end
local quits = 0
local rq = core.sys.quit
core.sys.quit = function() quits = quits + 1 end
for _, b in ipairs(require("buffer").list()) do
  if b ~= H.buf() and b.alive and not b.special then require("buffer").kill(b) end
end
H.set_text("clean", 0)
H.keys("C-S-q")
H.eq(quits, 1, "C-S-q quits")
core.sys.quit = rq
for _, k in ipairs { "S-enter", "S-backspace", "S-delete", "C-S-a", "C-S-c", "C-S-v", "C-S-x", "C-S-f", "C-S-q", "C-S-g", "C-S-y" } do
  H.ok(keymap.lookup(k), k .. " bound")
end

-- 7a: query_replace point
H.set_text("x1 x2", 0)
H.keys("C-h"); H.type("x"); H.keys("enter"); H.type("y"); H.keys("enter")
H.type("y"); H.type("n")
H.eq(H.text(), "y1 x2")
H.eq(H.point(), 1)

-- 7b: join_line strips trailing whitespace
H.set_text("ab  \n  cd", 0)
H.keys("C-j")
H.eq(H.text(), "ab cd")

-- 7c: matching bracket across chunks
local big = "(" .. string.rep("x", 200000) .. ")" 
H.set_text(big, 0)
H.keys("C-]"); H.eq(H.point(), #big - 1)
H.keys("C-]"); H.eq(H.point(), 0)
H.set_text("a(b[c]d)e", 8)
H.keys("C-]"); H.eq(H.point(), 1)

-- 7d: find history
H.set_text("alpha beta", 0)
H.keys("C-f"); H.type("beta"); H.keys("enter"); H.view():set_point(0)
H.keys("C-f"); H.keys("up")
H.eq(H.minibuffer(), "I-search [1/1]: beta", "history recalls the query")
H.keys("escape")

os.execute("rm -rf " .. dir)
