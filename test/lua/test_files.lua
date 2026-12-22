-- cmd.files: save, save as, open, revert, external changes, autosave, title, quit.
jit.off()
local H = dofile("test/lua/helpers.lua")
require("bindings").apply("cua")
local core = require "core"
local echo = require "echo"
local prompt = require "prompt"
local config = require "config"
local timer = require "timer"
local undo = require "undo"

local dir = "build/test_files_tmp"
os.execute("rm -rf " .. dir .. " && mkdir -p " .. dir)

local function slurp(path)
  local f = io.open(path, "rb")
  if not f then return nil end
  local s = f:read("*a")
  f:close()
  return s
end

-- Real typing at point (the tests keep point at the end of the text).
local function append(text) H.type(text) end

local quits = 0
local real_quit = core.sys.quit
core.sys.quit = function() quits = quits + 1 end

-- save_as through the prompt for a buffer without a path.
local buf = H.buf()
append("hello")
H.ok(buf:is_dirty(), "dirty after typing")
H.keys("C-s")
H.ok(prompt.active(), "C-s without a path opens save-as")
H.eq(H.minibuffer(), "save as: ")
local p1 = dir .. "/a.txt"
H.type(p1)
H.keys("enter")
H.eq(echo.last, "Saved " .. p1)
H.eq(echo.last_error, false)
H.eq(slurp(p1), "hello")
H.ok(not buf:is_dirty(), "clean after save")
H.eq(buf.path, p1)

-- plain save writes to the same path.
append(" world")
H.ok(buf:is_dirty())
H.keys("C-s")
H.ok(not prompt.active(), "no prompt when the buffer has a path")
H.eq(slurp(p1), "hello world")
H.ok(not buf:is_dirty())

-- save as: initial text is the current path; Escape and empty answer cancel.
H.keys("C-S-s")
H.eq(H.minibuffer(), "save as: " .. p1)
H.keys("escape")
H.eq(echo.last, "Save cancelled")
H.keys("C-S-s")
for _ = 1, #p1 do H.keys("backspace") end
H.keys("enter")
H.eq(echo.last, "Save cancelled")
H.eq(buf.path, p1)

-- save as to a new path.
H.keys("C-S-s")
for _ = 1, #p1 do H.keys("backspace") end
local p2 = dir .. "/b.txt"
H.type(p2)
H.keys("enter")
H.eq(slurp(p2), "hello world")
H.eq(buf.path, p2)

-- failure: missing directory keeps the buffer dirty and the path.
append("!")
H.keys("C-S-s")
for _ = 1, #p2 do H.keys("backspace") end
H.type(dir .. "/missing/c.txt")
H.keys("enter")
H.ok(echo.last:find("^Save failed: "), "failure message: " .. echo.last)
H.eq(echo.last_error, true)
H.ok(buf:is_dirty(), "still dirty after failed save")
H.eq(buf.path, p2)

-- quit: dirty buffer needs two consecutive quits.
H.eq(quits, 0)
H.keys("C-q")
H.eq(quits, 0)
H.eq(echo.last, "Unsaved changes! Press Ctrl+Q again to quit")
H.eq(echo.last_error, true)
H.keys("C-q")
H.eq(quits, 1)

-- another command in between cancels.
append("y")
H.keys("C-q")
H.eq(quits, 1)
append("x")
H.keys("C-q")
H.eq(quits, 1)
H.keys("C-q")
H.eq(quits, 2)

-- Escape never quits.
append("w")
H.keys("escape")
H.eq(quits, 2)

-- window close behaves like C-q.
local function close()
  local ev = core.ffi.new("CubEvent")
  ev.kind = core.EV.CLOSE
  H.dispatch(ev)
end
append("z")
close()
H.eq(quits, 2)
H.eq(echo.last, "Unsaved changes! Press Ctrl+Q again to quit")
close()
H.eq(quits, 3)

-- clean buffer quits at once.
H.keys("C-s")
H.ok(not buf:is_dirty())
H.keys("C-q")
H.eq(quits, 4)
close()
H.eq(quits, 5)

core.sys.quit = real_quit

---------------------------------------------------------------------------
-- Helpers for the Wave 4 features
---------------------------------------------------------------------------

local function sh(cmd) assert(os.execute(cmd .. " >/dev/null 2>&1"), cmd) end
local function spit(path, text)
  local f = assert(io.open(path, "wb"))
  f:write(text)
  f:close()
end
local function old(path) sh("touch -d '2001-01-01 00:00:00' " .. path) end
local function exists(path) return slurp(path) ~= nil end
local function ask(text) H.ok(prompt.active(), "a question is open"); H.eq(H.minibuffer(), text .. " (y/n): ") end

local titles = {}
local real_set_title = core.sys.set_title
core.sys.set_title = function(s) titles[#titles + 1] = s; real_set_title(s) end
local function title() return titles[#titles] end

config.autosave_idle_ms = 0
config.autosave_keystrokes = 0

---------------------------------------------------------------------------
-- open_file
---------------------------------------------------------------------------

local o1, o2 = dir .. "/o1.txt", dir .. "/o2.txt"
spit(o1, "one\n")
spit(o2, "two\n")
spit(dir .. "/other.txt", "other\n")
spit(dir .. "/caf\xc3\xa9.txt", "x")
spit(dir .. "/caf\xc3\xab.txt", "x")
sh("mkdir -p " .. dir .. "/sub")

-- the buffer is clean (path p2): the prompt starts in its directory; Tab completes
local prev_buf = buf
H.ok(not buf:is_dirty())
H.keys("C-o")
H.ok(prompt.active())
H.eq(H.minibuffer(), "open: " .. dir .. "/")
H.type("o")
H.keys("tab")
H.ok(H.completions() and H.completions():find("o1.txt", 1, true) and H.completions():find("other.txt", 1, true), "ambiguous: candidates listed")
H.type("1")
H.keys("tab")
H.eq(H.minibuffer(), "open: " .. o1, "unique match completes the name")
H.keys("enter")
H.ok(not prompt.active())
buf = H.buf()
H.ok(buf ~= prev_buf, "open_file creates a new buffer")
H.eq(prev_buf.path, p2, "previous buffer is untouched")
H.eq(buf.path, o1)
H.eq(H.text(), "one\n")
H.eq(H.point(), 0)
H.ok(not buf:is_dirty())
H.eq(echo.last, "")
H.eq(title(), "o1.txt - cub")

-- directories complete with a trailing '/', common prefixes, no match, UTF-8 safety
H.keys("C-o")
H.type("su")
H.keys("tab")
H.eq(H.minibuffer(), "open: " .. dir .. "/sub/")
H.keys("backspace backspace backspace backspace")
H.eq(H.minibuffer(), "open: " .. dir .. "/")
H.type("ot")
H.keys("tab")
H.eq(H.minibuffer(), "open: " .. dir .. "/other.txt")
H.keys("backspace")
H.type("zz")
H.keys("tab")
H.eq(H.minibuffer(), "open: " .. dir .. "/other.tx" .. "zz", "no match leaves the text")
for _ = 1, 10 do H.keys("backspace") end
H.type("caf")
H.keys("tab")
H.eq(H.minibuffer(), "open: " .. dir .. "/caf", "common prefix stays on a character boundary")
H.ok(H.completions() and H.completions():find("caf\xc3\xa9.txt", 1, true) and H.completions():find("caf\xc3\xab.txt", 1, true), "ambiguous UTF-8 candidates listed")
H.keys("escape")
H.eq(echo.last, "Open cancelled")
H.eq(buf.path, o1)
H.eq(H.text(), "one\n")

-- empty answer cancels
H.keys("C-o")
for _ = 1, #dir + 1 do H.keys("backspace") end
H.eq(H.minibuffer(), "open: ")
H.keys("enter")
H.eq(echo.last, "Open cancelled")

-- completion in a bare directory-less prompt lists the current directory
H.keys("C-o")
for _ = 1, #dir + 1 do H.keys("backspace") end
H.type("proje")
H.keys("tab")
H.eq(H.minibuffer(), "open: project.json")
H.keys("escape")

-- dirty current buffer is preserved untouched when opening another file (no Discard prompt)
H.type("X")
H.ok(buf:is_dirty())
H.eq(title(), "o1.txt * - cub")
local dirty_o1 = buf
H.keys("C-o")
H.ok(prompt.active())
H.eq(H.minibuffer(), "open: " .. dir .. "/", "no discard confirmation prompt")
H.keys("escape")
H.eq(echo.last, "Open cancelled")
H.eq(buf.path, o1)
H.ok(buf:is_dirty())

H.keys("C-o")
H.eq(H.minibuffer(), "open: " .. dir .. "/")
H.type("o2.txt")
H.keys("enter")
buf = H.buf()
H.ok(buf ~= dirty_o1, "opened o2 in a new buffer")
H.eq(buf.path, o2)
H.eq(H.text(), "two\n")
H.ok(not buf:is_dirty())
H.eq(title(), "o2.txt - cub")
H.eq(dirty_o1:text(), "Xone\n", "dirty o1 buffer preserved untouched")
H.ok(dirty_o1:is_dirty(), "dirty o1 buffer stays dirty")
H.keys("C-z")
H.eq(H.text(), "two\n", "undo history was reset")

-- opening an already-open path switches back to that buffer without reloading
H.keys("C-o")
for _ = 1, #dir + 1 do H.keys("backspace") end
H.type(o1)
H.keys("enter")
H.ok(H.buf() == dirty_o1, "switched back to existing o1 buffer")
H.eq(H.text(), "Xone\n", "existing dirty edits preserved")
H.ok(H.buf():is_dirty())
buf = H.buf()
-- save o1 back to clean "one\n" for subsequent tests
H.keys("C-z")
H.ok(not buf:is_dirty())
H.eq(H.text(), "one\n")

-- a missing file gives an empty buffer with that path
local newp = dir .. "/new.txt"
H.keys("C-o")
for _ = 1, #dir + 1 do H.keys("backspace") end
H.type(newp)
H.keys("enter")
buf = H.buf()
H.eq(echo.last, "(New file)")
H.eq(buf.path, newp)
H.eq(H.text(), "")
H.ok(not buf:is_dirty())
H.eq(buf.mtime_ns, nil)
H.type("fresh")
H.keys("C-s")
H.eq(slurp(newp), "fresh")
H.eq(echo.last, "Saved " .. newp)

-- find_file_other_window opens a file in a split window and selects it
local win_mod = require "window"
local commands_mod = require "commands"
win_mod.delete_others()
local first_win = win_mod.current()
local other_p = dir .. "/other.txt"
commands_mod.run("find_file_other_window")
H.eq(H.minibuffer(), "open: " .. dir .. "/")
H.type("other.txt")
H.keys("enter")
H.ok(#win_mod.list() == 2, "find_file_other_window splits the window")
H.ok(win_mod.current() ~= first_win, "find_file_other_window selects the new window")
H.eq(H.buf().path, other_p)
H.eq(H.text(), "other\n")
win_mod.delete_others()
first_win = win_mod.current()
-- find_file_other_window on the file already in the selected window splits into another window
commands_mod.run("find_file_other_window")
H.type("other.txt")
H.keys("enter")
H.eq(#win_mod.list(), 2, "find_file_other_window splits when target is in selected window")
H.ok(win_mod.current() ~= first_win, "find_file_other_window selects the other window")
H.eq(H.buf().path, other_p)
win_mod.delete_others()
buf = H.buf()

-- opening a directory delegates to dired.open (or reports an error while dired is a stub)
H.keys("C-o")
for _ = 1, #dir + 1 do H.keys("backspace") end
H.type(dir)
H.keys("enter")
if require("dired").open then
  local dbuf = H.buf()
  H.ok(dbuf.dired ~= nil, "opened directory in a dired buffer")
  H.ok(dbuf.dired.dir:sub(-#dir) == dir, "dired buffer lists " .. dir)
  H.ok(require("dired").entry_at(dbuf, H.point()) ~= nil, "open_file on dir places point on first entry")
  -- switch back to the file buffer for the revert tests below
  H.view():set_buffer(buf)
  require("buffer").set_current(buf)
else
  H.ok(echo.last:find("^cannot open " .. dir:gsub("%p", "%%%0") .. ": "), echo.last)
  H.eq(echo.last_error, true)
  H.eq(buf.path, newp)
  H.eq(H.text(), "fresh")
end

---------------------------------------------------------------------------
-- revert
---------------------------------------------------------------------------

H.keys("C-o")
for _ = 1, #dir + 1 do H.keys("backspace") end
H.type(o1)
H.keys("enter")
buf = H.buf()
H.eq(H.text(), "one\n")
spit(o1, "changed on disk\n")
H.keys("C-S-r")
H.eq(H.text(), "changed on disk\n")
H.eq(echo.last, "Reverted " .. o1)
H.ok(not buf:is_dirty())

-- dirty: confirm; point is kept and clamped; undo history is gone
H.keys("end")
H.type("!!")
H.eq(H.point(), #"changed on disk" + 2)
spit(o1, "short")
H.keys("C-S-r")
ask("Discard unsaved changes?")
H.type("n")
H.eq(echo.last, "Revert cancelled")
H.eq(H.text(), "changed on disk!!\n")
H.keys("C-S-r")
H.keys("escape")
H.eq(H.text(), "changed on disk!!\n")
H.keys("C-S-r")
H.type("y")
H.eq(H.text(), "short")
H.eq(H.point(), 5)
H.ok(not buf:is_dirty())
H.keys("C-z")
H.eq(H.text(), "short")

-- no path / file gone
local keep = buf.path
buf.path = nil
H.keys("C-S-r")
H.eq(echo.last, "No file to revert")
H.eq(echo.last_error, true)
buf.path = keep
sh("rm " .. o1)
H.keys("C-S-r")
H.ok(echo.last:find("^Revert failed: "), echo.last)
H.eq(H.text(), "short")
spit(o1, "one\n")
sh("touch -d '2001-01-01 00:00:00' " .. o1)
buf.mtime_ns = core.file.stat(o1).mtime_ns

---------------------------------------------------------------------------
-- external change detection
---------------------------------------------------------------------------

H.keys("C-S-r")
H.eq(H.text(), "one\n")
H.keys("C-home")
H.type("!")
sh("touch -d '2002-02-02 00:00:00' " .. o1)
H.keys("C-s")
ask("File changed on disk; overwrite?")
H.type("n")
H.eq(echo.last, "Save cancelled")
H.eq(slurp(o1), "one\n", "nothing written")
H.ok(buf:is_dirty())
H.keys("C-s")
H.keys("escape")
H.eq(echo.last, "Save cancelled", "Escape answers no")
H.eq(slurp(o1), "one\n")
H.keys("C-s")
H.type("y")
H.eq(slurp(o1), "!one\n")
H.eq(echo.last, "Saved " .. o1)
H.ok(not buf:is_dirty())
-- after the save the file is known again: no prompt
H.keys("C-home")
H.type("?")
H.keys("C-s")
H.ok(not prompt.active())
H.eq(slurp(o1), "?!one\n")
-- save as to the current path runs the same check
sh("touch -d '2003-03-03 00:00:00' " .. o1)
H.keys("C-home")
H.type("#")
H.keys("C-S-s")
H.keys("enter")
ask("File changed on disk; overwrite?")
H.type("n")
H.eq(slurp(o1), "?!one\n")
H.keys("C-s")
H.type("y")
H.eq(slurp(o1), "#?!one\n")
-- a deleted file is simply written again
sh("rm " .. o1)
H.keys("C-home")
H.type("d")
H.keys("C-s")
H.ok(not prompt.active())
H.eq(slurp(o1), "d#?!one\n")
-- a file that appeared behind the back of a new-file buffer counts as changed
local late = dir .. "/late.txt"
H.keys("C-o")
for _ = 1, #dir + 1 do H.keys("backspace") end
H.type(late)
H.keys("enter")
buf = H.buf()
H.eq(echo.last, "(New file)")
spit(late, "someone else\n")
H.type("mine")
H.keys("C-s")
ask("File changed on disk; overwrite?")
H.type("n")
H.eq(slurp(late), "someone else\n")
H.keys("C-s")
H.type("y")
H.eq(slurp(late), "mine")

---------------------------------------------------------------------------
-- autosave
---------------------------------------------------------------------------

local a1 = dir .. "/a1.txt"
local a1s = dir .. "/#a1.txt#"
spit(a1, "base\n")
H.keys("C-o")
for _ = 1, #dir + 1 do H.keys("backspace") end
H.type(a1)
H.keys("enter")
buf = H.buf()
H.eq(timer.pending(), 0, "autosave is off with idle = 0")

-- keystroke threshold
config.autosave_keystrokes = 3
H.type("ab")
H.ok(not exists(a1s), "below the threshold")
H.type("c")
H.eq(slurp(a1s), "abcbase\n")
H.eq(slurp(a1), "base\n", "the file itself is untouched")
H.ok(buf:is_dirty(), "autosave does not mark the buffer saved")
H.eq(buf.path, a1)
sh("rm " .. a1s)
H.type("de")
H.ok(not exists(a1s), "the counter restarted")
H.type("f")
H.eq(slurp(a1s), "abcdefbase\n")
-- saving deletes it and restarts the count
H.type("1")
sh("rm -f " .. a1s)
H.type("2")
H.keys("C-s")
H.ok(not exists(a1s))
H.type("34")
H.ok(not exists(a1s), "the save reset the counter")
H.type("5")
H.ok(exists(a1s))
-- a clean buffer is not autosaved
sh("rm " .. a1s)
H.keys("C-s")
config.autosave_keystrokes = 1
H.type("x")
H.keys("C-z")
sh("rm -f " .. a1s)
H.keys("C-y")
sh("rm -f " .. a1s)
H.keys("C-z")
H.ok(not buf:is_dirty())
H.ok(not exists(a1s), "clean buffers are not autosaved")
config.autosave_keystrokes = 0

-- idle timer: re-armed on every edit, writes after the quiet period
config.autosave_idle_ms = 1000
H.type("i")
H.eq(timer.pending(), 1)
H.type("dle")
H.eq(timer.pending(), 1, "re-armed, not stacked")
timer.fire(core.sys.now() + 10)
H.ok(not exists(a1s), "not due yet")
timer.fire(core.sys.now() + 5000)
H.eq(slurp(a1s), H.text())
H.ok(H.text():find("idle", 1, true))
H.eq(timer.pending(), 0)
H.ok(buf:is_dirty())
-- the timer is cancelled by a save, and a firing timer with a clean buffer writes nothing
H.type("j")
H.eq(timer.pending(), 1)
H.keys("C-s")
H.eq(timer.pending(), 0)
H.ok(not exists(a1s), "save removed the autosave")
H.type("k")
H.keys("C-z")
timer.fire(core.sys.now() + 5000)
H.ok(not exists(a1s), "undone to clean: nothing to autosave")
-- keystroke threshold stops the idle timer
config.autosave_keystrokes = 2
H.type("p")
H.eq(timer.pending(), 1)
H.type("q")
H.eq(timer.pending(), 0)
H.ok(exists(a1s))
sh("rm " .. a1s)
config.autosave_keystrokes = 0
-- buffers without a path are not autosaved
do
  local keep_path = buf.path
  buf.path = nil
  H.type("z")
  H.eq(timer.pending(), 0)
  buf.path = keep_path
end
config.autosave_idle_ms = 0

-- save as deletes the autosave of the old path
config.autosave_keystrokes = 1
H.type("w")
H.ok(exists(a1s))
local a2 = dir .. "/a2.txt"
H.keys("C-S-s")
for _ = 1, #a1 do H.keys("backspace") end
H.type(a2)
H.keys("enter")
H.ok(not exists(a1s), "old autosave removed by save as")
H.ok(not exists(dir .. "/#a2.txt#"))
H.eq(buf.path, a2)

-- a failing autosave is reported
buf.path = dir .. "/nodir/x.txt"
H.type("v")
H.ok(echo.last:find("^Autosave failed: "), echo.last)
H.eq(echo.last_error, true)
buf.path = a2
config.autosave_keystrokes = 0

-- revert removes autosave as well
H.keys("C-o")
for _ = 1, #dir + 1 do H.keys("backspace") end
H.type(o2)
H.keys("enter")
buf = H.buf()
config.autosave_keystrokes = 1
H.type("r")
H.ok(exists(dir .. "/#o2.txt#"))
config.autosave_keystrokes = 0
H.keys("C-S-r")
H.type("y")
H.ok(not exists(dir .. "/#o2.txt#"))

---------------------------------------------------------------------------
-- recovery
---------------------------------------------------------------------------

local r = dir .. "/r.txt"
local buffer_mod = require "buffer"
local function open_path(path)
  local prev = buffer_mod.find_by_path(path)
  if prev then buffer_mod.kill(prev) end
  H.keys("C-o")
  for _ = 1, #dir + 1 do H.keys("backspace") end
  H.type(path)
  H.keys("enter")
  if not prompt.active() then buf = H.buf() end
end
spit(r, "disk\n")
old(r)
spit(dir .. "/#r.txt#", "recovered\n")
open_path(r)
ask("Recover autosave?")
H.type("y")
buf = H.buf()
H.ok(not prompt.active())
H.eq(H.text(), "recovered\n")
H.ok(buf:is_dirty(), "recovered text is unsaved")
H.eq(buf.path, r)
H.eq(H.point(), 0)
H.eq(title(), "r.txt * - cub")
H.keys("C-z")
H.eq(H.text(), "disk\n", "recovery is one undoable edit")
H.ok(not buf:is_dirty())
H.keys("C-y")
H.keys("C-s")
H.eq(slurp(r), "recovered\n")
H.ok(not exists(dir .. "/#r.txt#"), "saving removes the autosave")

-- declined: text from disk, autosave kept
spit(r, "disk\n")
old(r)
spit(dir .. "/#r.txt#", "recovered\n")
open_path(r)
ask("Recover autosave?")
H.type("n")
buf = H.buf()
H.eq(H.text(), "disk\n")
H.ok(not buf:is_dirty())
H.ok(exists(dir .. "/#r.txt#"))
-- Escape declines too
open_path(r)
ask("Recover autosave?")
H.keys("escape")
buf = H.buf()
H.eq(H.text(), "disk\n")

-- an autosave older than the file is ignored
spit(r, "disk\n")
spit(dir .. "/#r.txt#", "recovered\n")
old(dir .. "/#r.txt#")
open_path(r)
H.ok(not prompt.active(), "stale autosave: no question")
H.eq(H.text(), "disk\n")
-- no autosave: no question
open_path(o2)
H.ok(not prompt.active())
-- missing file with an autosave
local gone = dir .. "/gone.txt"
spit(dir .. "/#gone.txt#", "from the crash\n")
open_path(gone)
ask("Recover autosave?")
H.type("y")
buf = H.buf()
H.eq(H.text(), "from the crash\n")
H.eq(buf.path, gone)
H.ok(buf:is_dirty())
H.keys("C-s")
H.eq(slurp(gone), "from the crash\n")
H.ok(not exists(dir .. "/#gone.txt#"))

---------------------------------------------------------------------------
-- window title
---------------------------------------------------------------------------

open_path(o2)
H.eq(title(), "o2.txt - cub")
H.type("t")
H.eq(title(), "o2.txt * - cub")
H.keys("C-z")
H.eq(title(), "o2.txt - cub", "undo to the saved state is clean")
H.type("t")
H.keys("C-s")
H.eq(title(), "o2.txt - cub")
local n_titles = #titles
H.keys("left")
H.eq(#titles, n_titles, "unchanged title is not set again")
H.keys("C-S-s")
for _ = 1, #o2 do H.keys("backspace") end
H.type(dir .. "/renamed.txt")
H.keys("enter")
H.eq(title(), "renamed.txt - cub")
-- the real ABI accepts the title
core.sys.set_title = real_set_title

os.execute("rm -rf " .. dir)
