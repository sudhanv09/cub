-- autorevert: reloading files changed on disk, and the question before the first edit of a
-- clean buffer whose file changed.
jit.off()
local H = dofile("test/lua/helpers.lua")
local core = require "core"
local ffi = core.ffi
local echo = require "echo"
local prompt = require "prompt"
local buffer = require "buffer"
local config = require "config"
local vars = require "vars"
local timer = require "timer"
local window = require "window"

-- These tests pin the old autorevert behaviour; merging is in test_diff.
vars.set("revert_conflict", "ask")

local dir = os.getenv("PWD") .. "/build/test_autorevert_tmp"
local function sh(cmd) assert(os.execute(cmd .. " >/dev/null 2>&1") == 0, cmd) end
os.execute("rm -rf " .. dir)
sh("mkdir -p " .. dir)
config.autosave_idle_ms = 0
config.autosave_keystrokes = 0

local function spit(path, text)
  local f = assert(io.open(path, "wb"))
  f:write(text)
  f:close()
end
local function slurp(path)
  local f = assert(io.open(path, "rb"))
  local s = f:read("*a")
  f:close()
  return s
end
-- Writes `text` with a modification time no earlier write of this test has.
local stamp = 0
local function change(path, text)
  spit(path, text)
  stamp = stamp + 1
  sh(string.format("touch -d '2001-01-01 00:00:%02d' %s", stamp, path))
end

local function focus(on)
  local ev = ffi.new("CubEvent")
  ev.kind = core.EV.FOCUS
  ev.button = on and 1 or 0
  H.dispatch(ev)
end

local function open(path)
  H.keys("C-x C-f")
  H.type("/" .. path)
  H.keys("enter")
  return H.buf()
end

local function where(v, pos)
  local buf = v.buf
  local line = buf:byte_to_line(pos)
  return line .. ":" .. buf:char_index(pos) - buf:char_index(buf:line_to_byte(line))
end

H.eq(timer.pending(), 0, "a headless run has no focus: no timer")

local a = dir .. "/a"
local lines = {}
for i = 1, 200 do lines[i] = "line " .. i end
change(a, table.concat(lines, "\n") .. "\n")
local buf = open(a)
H.eq(timer.pending(), 0)
focus(true)
H.eq(timer.pending(), 1)
focus(false)
H.eq(timer.pending(), 0, "nothing wakes an unfocused editor")

-- reload on focus-in: point, mark and scroll keep their line and column
local v = H.view()
v:set_point(buf:line_to_byte(99) + 3)
v:set_mark(buf:line_to_byte(150) + 5, true)
v.scroll_line = 95
v.follow = false
H.keys("C-x 2")
local other = window.list()[2].view
other:set_point(buf:line_to_byte(10) + 2)
lines[1] = "a longer first line, wörds"
lines[100] = "línë 100"
lines[150] = "x"
table.insert(lines, 2, "inserted")
local after = table.concat(lines, "\n") .. "\n"
change(a, after)
H.eq(buf:text():sub(1, 6), "line 1", "not reloaded while unfocused")
focus(true)
H.eq(buf:text(), after)
H.eq(echo.last, "Reverted " .. a)
H.ok(not buf:is_dirty())
H.eq(where(v, v:point()), "99:3")
H.eq(where(v, v:raw_mark()), "150:1", "the column is clamped to the line")
H.ok(v.mark_active == true)
H.eq(v.scroll_line, 95)
H.eq(v.follow, false)
H.eq(where(other, other:point()), "10:2")
H.keys("C-x 1")

-- the reload is one undoable step
H.keys("C-g")
H.keys("C-/")
H.eq(H.text():sub(1, 13), "line 1\nline 2")
H.ok(buf:is_dirty())
H.keys("C-?")
H.eq(H.text(), after)
H.ok(not buf:is_dirty())

-- and on the timer, for a file replaced by rename
change(dir .. "/a.new", "renamed over\n")
sh("mv " .. dir .. "/a.new " .. a)
timer.fire(core.sys.now() + 100000)
H.eq(buf:text(), "renamed over\n")
H.eq(timer.pending(), 1, "re-armed")

-- a change of size alone counts
spit(a, "renamed over, more\n")
sh(string.format("touch -d '2001-01-01 00:00:%02d' %s", stamp, a))
focus(true)
H.eq(buf:text(), "renamed over, more\n")

-- a modified buffer is never touched
H.view():set_point(0)
H.type("mine")
change(a, "theirs\n")
focus(true)
H.eq(buf:text(), "minerenamed over, more\n")
H.keys("C-/")

-- a deleted file only gives a message, once
focus(true)
H.eq(buf:text(), "theirs\n")
sh("rm " .. a)
focus(true)
H.eq(echo.last, "File " .. a .. " was deleted on disk")
H.eq(buf:text(), "theirs\n")
echo.show("")
focus(true)
H.eq(echo.last, "")
change(a, "back\n")
focus(true)
H.eq(buf:text(), "back\n")

-- turned off, nothing reloads
H.keys("M-x")
H.type("auto_revert_mode")
H.keys("enter")
H.eq(vars.get("auto_revert_mode"), false)
H.eq(timer.pending(), 0)
change(a, "while off\n")
focus(true)
H.eq(buf:text(), "back\n")
vars.set("auto_revert_mode", true)
focus(true)
H.eq(buf:text(), "while off\n")

-- nothing is reloaded under an open question
H.keys("C-x C-f")
change(a, "during the prompt\n")
focus(true)
H.eq(buf:text(), "while off\n")
H.keys("C-g")
focus(true)
H.eq(buf:text(), "during the prompt\n")

-- line endings, a symlinked file, a new file that appears
change(a, "crlf\r\nfile\r\n")
focus(true)
H.eq(buf:text(), "crlf\nfile\n")
H.ok(core.buf.crlf(buf.id))
sh("ln -s a " .. dir .. "/link")
buffer.kill(buf)
local link = open(dir .. "/link")
change(a, "through the link\n")
focus(true)
H.eq(link:text(), "through the link\n")
local fresh = open(dir .. "/fresh")
H.eq(fresh:text(), "")
change(dir .. "/fresh", "now it exists\n")
focus(true)
H.eq(fresh:text(), "now it exists\n")

-- Dired listings follow their directory
H.keys("C-x C-f")
H.type("/" .. dir)
H.keys("enter")
local listing = H.buf()
H.ok(listing.dired)
H.ok(not listing:text():find("late-entry", 1, true))
spit(dir .. "/late-entry", "")
sh("touch -d '2003-01-01' " .. dir)
focus(true)
H.ok(listing:text():find("late-entry", 1, true), listing:text())
focus(false)

---------------------------------------------------------------------------
-- editing a file that changed on disk
---------------------------------------------------------------------------

vars.set("auto_revert_mode", false)
local question
local function asks(name)
  question = name .. " changed on disk; really edit the buffer? (y, n, r): "
  H.eq(H.minibuffer(), question)
end

local s = dir .. "/s"
change(s, "base\n")
local sb = open(s)
change(s, "newer\n")
H.view():set_point(0)
H.type("x")
asks("s")
H.eq(sb:text(), "base\n", "nothing changes before the answer")
H.type("n")
H.ok(not prompt.active())
H.eq(sb:text(), "base\n")
H.eq(echo.last, "Edit cancelled: file changed on disk")
H.ok(not sb:is_dirty())
-- asked again, since the edit did not happen; other keys are ignored
H.keys("delete")
asks("s")
H.type("zz")
asks("s")
H.keys("C-g")
H.eq(sb:text(), "base\n")
-- y edits, and is asked once per state of the file
H.type("x")
H.type("y")
H.eq(sb:text(), "xbase\n")
H.eq(H.buf(), sb)
H.type("!")
H.ok(not prompt.active(), "a modified buffer is not checked")
H.keys("C-/")
H.ok(not sb:is_dirty())
H.type("q")
H.ok(not prompt.active(), "already answered for this file")
H.eq(sb:text(), "qbase\n")
H.keys("C-/")
change(s, "newest\n")
H.keys("delete")
asks("s")
-- r reverts instead, undoably
H.type("r")
H.eq(sb:text(), "newest\n")
H.eq(echo.last, "Buffer reverted from disk")
H.ok(not sb:is_dirty())
H.keys("C-/")
H.eq(sb:text(), "base\n")
H.keys("C-?")
H.eq(sb:text(), "newest\n")

-- undo from a saved buffer is an edit too, and cancelling keeps the history whole
H.view():set_point(0)
H.type("1")
H.keys("C-x C-s")
change(s, "outside\n")
H.keys("C-/")
asks("s")
H.type("n")
H.eq(sb:text(), "1newest\n")
H.keys("C-/")
H.type("y")
H.eq(sb:text(), "newest\n")
H.keys("C-?")
H.eq(sb:text(), "1newest\n")

-- save hooks editing a file the user agreed to overwrite do not ask again
change(s, "trailing   \n")
sh("touch -d '2004-01-01' " .. s)
buffer.kill(sb)
sb = open(s)
config.trim_trailing_whitespace = true
change(s, "other\n")
H.keys("C-x C-s")
H.type("y")
H.ok(not prompt.active())
H.eq(slurp(s), "trailing\n")
config.trim_trailing_whitespace = false

os.execute("rm -rf " .. dir)
