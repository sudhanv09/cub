-- save-some-buffers and quit prompts, unwritable and binary and large files, one buffer
-- per real file, autosave locations, write_region and the file name at point.
jit.off()
local H = dofile("test/lua/helpers.lua")
local core = require "core"
local ffi = core.ffi
local echo = require "echo"
local prompt = require "prompt"
local buffer = require "buffer"
local config = require "config"
local vars = require "vars"
local window = require "window"

-- These tests pin the old "ask" overwrite prompt; merging is in test_diff.
vars.set("revert_conflict", "ask")

ffi.cdef "int setenv(const char*, const char*, int); int unsetenv(const char*); unsigned int getuid(void);"
local root = ffi.C.getuid() == 0

local dir = os.getenv("PWD") .. "/build/test_file_safety_tmp"
local function sh(cmd) assert(os.execute(cmd .. " >/dev/null 2>&1") == 0, cmd) end
os.execute("chmod -R u+w " .. dir .. " 2>/dev/null; rm -rf " .. dir)
sh("mkdir -p " .. dir .. "/state " .. dir .. "/home")
local old_env = { XDG_STATE_HOME = os.getenv("XDG_STATE_HOME") or false, HOME = os.getenv("HOME") or false }
ffi.C.setenv("XDG_STATE_HOME", dir .. "/state", 1)
ffi.C.setenv("HOME", dir .. "/home", 1)
config.autosave_idle_ms = 0
config.autosave_keystrokes = 0

local function spit(path, text)
  local f = assert(io.open(path, "wb"))
  f:write(text)
  f:close()
end
local function slurp(path)
  local f = io.open(path, "rb")
  if not f then return nil end
  local s = f:read("*a")
  f:close()
  return s
end

local quits = 0
core.sys.quit = function() quits = quits + 1 end

local function open(path)
  H.keys("C-x C-f")
  H.type("/" .. path)
  H.keys("enter")
  return H.buf()
end

local function kill_all()
  for _, b in ipairs(buffer.list()) do
    if not b.special or b.dired then buffer.kill(b) end
  end
  window.delete_others()
  window.set_buffer(window.current(), buffer.get_or_create("*scratch*"))
end

-- A file opened and modified by typing "!" at its start.
local function dirty(name, text)
  local path = dir .. "/" .. name
  spit(path, text or (name .. "\n"))
  local b = open(path)
  H.type("!")
  return b, path
end

local function asks(label) H.eq(H.minibuffer(), label .. ": ") end
local function asks_save(path) asks("Save file " .. path .. "? (y, n, !, d, q)") end
local function asks_exit() asks("Modified buffers exist; exit anyway? (y/n)") end

local function close()
  local ev = ffi.new("CubEvent")
  ev.kind = core.EV.CLOSE
  H.dispatch(ev)
end

---------------------------------------------------------------------------
-- save_some_buffers
---------------------------------------------------------------------------

H.keys("C-x s")
H.eq(echo.last, "(No files need saving)")

local _, a = dirty("a")
local _, b = dirty("b")
local _, c = dirty("c")
-- Most recently current first: c, b, a.
H.keys("C-x s")
asks_save(c)
H.type("y")
asks_save(b)
H.type("n")
asks_save(a)
H.type("y")
H.ok(not prompt.active())
H.eq(slurp(c), "!c\n")
H.eq(slurp(b), "b\n")
H.eq(slurp(a), "!a\n")

-- ! saves the rest without asking
local _, a2 = dirty("a2")
H.keys("C-x s")
asks_save(a2)
H.type("!")
H.ok(not prompt.active())
H.eq(slurp(a2), "!a2\n")
H.eq(slurp(b), "!b\n")

-- q stops asking, C-g cancels; neither writes
kill_all()
local _, q1 = dirty("q1")
local _, q2 = dirty("q2")
H.keys("C-x s")
asks_save(q2)
H.type("q")
H.ok(not prompt.active())
H.keys("C-x s")
H.keys("C-g")
H.ok(not prompt.active())
H.eq(slurp(q1), "q1\n")
H.eq(slurp(q2), "q2\n")
H.eq(quits, 0)

-- a prefix argument saves everything without asking
H.keys("C-u C-x s")
H.ok(not prompt.active())
H.eq(slurp(q1), "!q1\n")
H.eq(slurp(q2), "!q2\n")

-- d shows the differences in *Diff* while the question stays open
kill_all()
local body = {}
for i = 1, 40 do body[i] = "line " .. i end
local d_buf, d = dirty("d", table.concat(body, "\n") .. "\n")
require("edit").replace(d_buf, d_buf:line_to_byte(29), d_buf:line_to_byte(30), "changed\nadded\n")
local windows = #window.list()
H.keys("C-x s")
H.type("d")
asks_save(d)
local diff = buffer.get("*Diff*")
H.ok(diff and diff.read_only)
H.eq(#window.list(), windows + 1, "the diff is in another window")
local text = diff:text()
H.ok(text:find("--- " .. d .. " (on disk)\n+++ " .. d .. " (buffer)\n", 1, true), text)
H.ok(text:find("@@ -1,4 +1,4 @@\n-line 1\n+!line 1\n line 2\n line 3\n line 4\n", 1, true), text)
H.ok(text:find("@@ -27,7 +27,8 @@\n line 27\n line 28\n line 29\n-line 30\n+changed\n+added\n line 31\n line 32\n line 33\n",
  1, true), text)
H.type("n")
H.eq(#window.list(), windows, "the window goes away with the question")

-- files too different to compare say so
require("edit").replace(d_buf, 0, d_buf:len(), string.rep("x\n", 3000))
H.keys("C-x s")
H.type("d")
H.ok(buffer.get("*Diff*"):text():find("differ too much", 1, true))
H.keys("C-g")

-- a missing final newline is part of the difference
kill_all()
local nl_buf = dirty("nl", "a\nb")
H.keys("C-x s")
H.type("d")
H.ok(buffer.get("*Diff*"):text():find("-a\n-b\n\\ No newline at end of file\n+!a\n+b\n", 1, true)
  or buffer.get("*Diff*"):text():find("-a\n+!a\n b\n\\ No newline at end of file\n", 1, true),
  buffer.get("*Diff*"):text())
H.keys("C-g")
require("edit").replace(nl_buf, 0, 1, "", { undo = false })

---------------------------------------------------------------------------
-- quit
---------------------------------------------------------------------------

kill_all()
H.keys("C-x C-c")
H.eq(quits, 1, "nothing modified: quits at once")

local _, y1 = dirty("y1")
H.keys("C-x C-c")
asks_save(y1)
H.type("y")
H.eq(slurp(y1), "!y1\n")
H.eq(quits, 2)

local n_buf, n1 = dirty("n1")
H.keys("C-x C-c")
H.type("n")
asks_exit()
H.type("n")
H.eq(echo.last, "Quit cancelled")
H.eq(quits, 2)
H.keys("C-x C-c")
H.type("n")
H.type("y")
H.eq(quits, 3)
H.eq(slurp(n1), "n1\n")

-- q: ask no more, one confirmation for what is left
local _, n2 = dirty("n2")
H.keys("C-x C-c")
asks_save(n2)
H.type("q")
asks_exit()
H.keys("C-g")
H.eq(quits, 3)
H.keys("C-x C-c")
H.type("q")
H.type("y")
H.eq(quits, 4)

-- C-g on a question cancels the quit itself
H.keys("C-x C-c")
H.keys("C-g")
H.ok(not prompt.active())
H.eq(quits, 4)

-- window close asks the same questions, once
close()
asks_save(n2)
close()
asks_save(n2)
H.type("!")
H.eq(quits, 5)
H.eq(slurp(n2), "!n2\n")
H.eq(slurp(n1), "!n1\n")
H.ok(not n_buf:is_dirty())

-- a failed save stops the quit, and buffer and disk stay as they were
kill_all()
sh("mkdir " .. dir .. "/gone")
local f_buf, f = dirty("gone/f")
sh("rm -r " .. dir .. "/gone")
H.keys("C-x C-c")
asks_save(f)
H.type("y")
H.ok(echo.last:find("^Save failed: "), echo.last)
H.ok(not prompt.active())
H.eq(quits, 5)
H.ok(f_buf:is_dirty())
H.eq(f_buf:text(), "!gone/f\n")
H.keys("C-x C-c")
H.type("!")
H.eq(quits, 5, "also under !")

-- so does refusing to overwrite a file changed on disk
kill_all()
local _, o = dirty("o")
spit(o, "theirs, longer\n")
H.keys("C-x C-c")
H.type("y")
asks("File changed on disk; overwrite? (y/n)")
H.type("n")
H.eq(quits, 5)
H.eq(slurp(o), "theirs, longer\n")

-- a modified buffer visiting nothing is only confirmed
kill_all()
window.set_buffer(window.current(), buffer.new("notes"))
H.type("keep me")
H.keys("C-x C-c")
asks_exit()
H.type("n")
H.eq(quits, 5)
buffer.kill(H.buf())

---------------------------------------------------------------------------
-- unwritable files
---------------------------------------------------------------------------

kill_all()
local ro = dir .. "/ro.txt"
spit(ro, "locked\n")
sh("chmod 444 " .. ro)
local ro_buf = open(ro)
if not root then
  H.ok(ro_buf.read_only, "a file without write permission opens read-only")
  H.type("x")
  H.eq(H.text(), "locked\n")
  H.keys("C-x C-q")
  H.type("x")
  H.eq(H.text(), "xlocked\n", "C-x C-q overrides")
  H.keys("C-x C-s")
  asks("File " .. ro .. " is write-protected; try to save anyway? (y/n)")
  H.type("n")
  H.eq(slurp(ro), "locked\n")
  H.keys("C-x C-s")
  H.type("y")
  H.eq(slurp(ro), "xlocked\n")
  -- the manual override survives a revert; saving elsewhere lifts the verdict
  H.keys("C-S-r")
  H.ok(not H.buf().read_only)
  kill_all()
  ro_buf = open(ro)
  H.ok(ro_buf.read_only)
  H.keys("C-x C-w")
  H.type("/" .. dir .. "/ro-copy.txt")
  H.keys("enter")
  H.ok(not ro_buf.read_only, "the new name is writable")
else
  H.ok(not ro_buf.read_only, "root may always write")
end

---------------------------------------------------------------------------
-- one buffer per real file
---------------------------------------------------------------------------

kill_all()
local real = dir .. "/real.txt"
spit(real, "real\n")
sh("ln -s real.txt " .. dir .. "/link.txt")
sh("ln " .. real .. " " .. dir .. "/hard.txt")
sh("mkdir " .. dir .. "/sub && ln -s sub " .. dir .. "/subln")
local link_buf = open(dir .. "/link.txt")
H.eq(open(real), link_buf, "the target of an open link is the same buffer")
H.eq(link_buf.path, dir .. "/link.txt", "the path stays as typed")
H.ok(open(dir .. "/hard.txt") ~= link_buf, "a hard link is its own file")
-- a ".." after a linked directory goes where the file system goes, not where the text does
sh("mkdir -p " .. dir .. "/deep/inner && ln -s deep/inner " .. dir .. "/dl")
spit(dir .. "/deep/x", "deep\n")
spit(dir .. "/x", "top\n")
local top = open(dir .. "/x")
local deep = open(dir .. "/dl/../x")
H.ok(deep ~= top)
H.eq(deep:text(), "deep\n")
-- files that do not exist yet, through a linked directory
local new_buf = open(dir .. "/sub/new.txt")
H.eq(open(dir .. "/subln/new.txt"), new_buf)
H.eq(buffer.find_by_path(dir .. "/./sub/new.txt"), new_buf)

---------------------------------------------------------------------------
-- autosave locations
---------------------------------------------------------------------------

kill_all()
config.autosave_keystrokes = 1
local function encoded(path) return "#" .. path:gsub("!", "!!"):gsub("/", "!") .. "#" end

vars.set("autosave_dir", dir .. "/autosaves/nested")
local as_buf, as = dirty("as")
local kept = dir .. "/autosaves/nested/" .. encoded(as)
H.eq(slurp(kept), "!as\n")
H.eq(slurp(dir .. "/#as#"), nil)
H.keys("C-x C-s")
H.eq(slurp(kept), nil, "saving removes it")

-- recovery looks in both places and takes the newer one
H.type("?")
H.eq(slurp(kept), "!?as\n")
spit(dir .. "/#as#", "older\n")
sh("touch -d '2001-01-01' " .. as)
sh("touch -d '2002-01-01' " .. dir .. "/#as#")
buffer.kill(as_buf)
open(as)
asks("Recover autosave? (y/n)")
H.type("y")
H.eq(H.text(), "!?as\n")
H.ok(H.buf():is_dirty())
vars.set("autosave_dir", nil)
H.keys("C-x C-s")
H.eq(slurp(dir .. "/#as#"), nil)

-- an unwritable directory falls back to the state directory
if not root then
  kill_all()
  sh("mkdir " .. dir .. "/sealed")
  local sealed = dir .. "/sealed/s"
  spit(sealed, "s\n")
  sh("chmod 555 " .. dir .. "/sealed")
  local s_buf = open(sealed)
  H.ok(not s_buf.read_only, "the file itself is writable")
  H.type("!")
  H.eq(H.echo(), "")
  local fallback = dir .. "/state/cub/autosave/" .. encoded(sealed)
  H.eq(slurp(fallback), "!s\n")
  H.keys("C-x C-s")
  H.ok(echo.last:find("^Save failed: "), echo.last)
  H.ok(s_buf:is_dirty())
  H.eq(slurp(sealed), "s\n")
  H.eq(slurp(fallback), "!s\n", "a failed save keeps the autosave")
  sh("touch -d '2001-01-01' " .. sealed)
  buffer.kill(s_buf)
  open(sealed)
  asks("Recover autosave? (y/n)")
  H.type("y")
  H.eq(H.text(), "!s\n")
  sh("chmod 755 " .. dir .. "/sealed")
end
config.autosave_keystrokes = 0

---------------------------------------------------------------------------
-- large and binary files
---------------------------------------------------------------------------

kill_all()
H.eq(config.large_file_warning_bytes, 50 * 1024 * 1024)
config.large_file_warning_bytes = 16
local big = dir .. "/big"
spit(big, string.rep("x", 64))
local count = #buffer.list()
open(big)
asks("File big is large (0.0 MB), really open? (y/n)")
H.type("n")
H.eq(echo.last, "Open cancelled")
H.eq(#buffer.list(), count)
open(big)
H.type("y")
H.eq(H.text(), string.rep("x", 64))
H.keys("C-S-r")
H.ok(not prompt.active(), "a visited file is not asked about again")
config.large_file_warning_bytes = 50 * 1024 * 1024

local bin = dir .. "/bin"
local bytes = "a \0\1\2  \nb \255"
spit(bin, bytes)
config.autosave_keystrokes = 1
config.trim_trailing_whitespace = true
config.ensure_final_newline = true
local bin_buf = open(bin)
H.ok(bin_buf.read_only and bin_buf.binary)
local _, right = H.mode_line()
H.ok(right:find("Binary", 1, true), right)
H.keys("C-x C-q")
H.type("Z")
H.eq(slurp(dir .. "/#bin#"), nil, "no autosave of a binary file")
H.keys("C-x C-s")
H.eq(slurp(bin), "Z" .. bytes, "saving alters nothing but the edit")
config.trim_trailing_whitespace = false
config.ensure_final_newline = false
config.autosave_keystrokes = 0
kill_all()
local plain = dir .. "/late-nul"
spit(plain, string.rep("x", 8192) .. "\0")
H.ok(not open(plain).binary, "only the first 8 KB are examined")

---------------------------------------------------------------------------
-- write_region
---------------------------------------------------------------------------

kill_all()
local function write_region(path)
  H.keys("M-x")
  H.type("write_region")
  H.keys("enter")
  H.type("/" .. path)
  H.keys("enter")
end

local src = dir .. "/src"
spit(src, "one\r\ntwo\r\n")
local w_buf = open(src)
H.keys("C-space C-n")
write_region(dir .. "/part")
H.eq(echo.last, "Wrote " .. dir .. "/part")
H.eq(slurp(dir .. "/part"), "one\r\n", "the buffer's line ending")
H.eq(w_buf.path, src)
H.ok(not w_buf:is_dirty())
H.keys("C-g")
write_region(dir .. "/part")
asks("File " .. dir .. "/part exists; overwrite? (y/n)")
H.type("n")
H.eq(echo.last, "Write cancelled")
H.eq(slurp(dir .. "/part"), "one\r\n")
H.type("!")
write_region(dir .. "/part")
H.type("y")
H.eq(slurp(dir .. "/part"), H.text():gsub("\n", "\r\n"), "no region: the whole buffer")
H.ok(w_buf:is_dirty())
H.eq(slurp(src), "one\r\ntwo\r\n")
write_region(dir .. "/missing/part")
H.ok(echo.last:find("^Write failed: "), echo.last)
write_region(dir .. "/sub")
H.ok(echo.last:find("is a directory", 1, true), echo.last)
if not root then
  sh("chmod 444 " .. dir .. "/part")
  write_region(dir .. "/part")
  H.ok(echo.last:find("write-protected", 1, true), echo.last)
  H.ok(not prompt.active())
end

---------------------------------------------------------------------------
-- the file name at point
---------------------------------------------------------------------------

kill_all()
spit(dir .. "/target", "1\n2\n3\n4\n")
spit(dir .. "/home/dotfile", "home\n")
local host = dir .. "/host"
spit(host, 'see target:3: boom\n"sub/../target".\n~/dotfile\nnothing here\n' .. dir .. "/target\n")
local host_buf = open(host)
local function at(line, col)
  window.set_buffer(window.current(), host_buf)
  H.view():set_point(host_buf:line_to_byte(line) + col)
  H.keys("C-x C-f")
end

at(0, 6)
H.eq(H.minibuffer(), "open: " .. dir .. "/", "by default only M-n offers it")
H.keys("M-n")
H.eq(H.minibuffer(), "open: " .. dir .. "/target")
H.keys("enter")
H.eq(H.buf().path, dir .. "/target")
H.eq(H.buf():byte_to_line(H.point()), 2, ":3 is the line to go to")

at(1, 1)
H.keys("M-n enter")
H.eq(H.text(), "1\n2\n3\n4\n", "quotes and the final period are not part of the name")
at(2, 9)
H.keys("M-n")
H.eq(H.minibuffer(), "open: ~/dotfile")
H.keys("enter")
H.eq(H.text(), "home\n")
at(4, 0)
H.keys("M-n")
H.eq(H.minibuffer(), "open: " .. dir .. "/target")
H.keys("escape")
at(3, 2)
H.keys("M-n")
H.eq(H.minibuffer(), "open: " .. dir .. "/", "no file at point")
H.keys("escape")
-- history comes first, the file at point after its newest entry
at(0, 6)
H.keys("M-p")
local previous = H.minibuffer()
H.ok(previous ~= "open: " .. dir .. "/target")
H.keys("M-n")
H.eq(H.minibuffer(), "open: " .. dir .. "/")
H.keys("M-n")
H.eq(H.minibuffer(), "open: " .. dir .. "/target")
H.keys("escape")

vars.set("find_file_at_point", true)
at(0, 6)
H.eq(H.minibuffer(), "open: " .. dir .. "/target")
H.keys("enter")
H.eq(H.buf():byte_to_line(H.point()), 2)
vars.set("find_file_at_point", false)

---------------------------------------------------------------------------
-- files named on the command line
---------------------------------------------------------------------------

local probe = dir .. "/probe.lua"
spit(probe, [[
jit.off()
local H = dofile("test/lua/helpers.lua")
local prompt = require "prompt"
H.ok(not prompt.active())
H.eq(H.text(), "small\n")
]])
spit(dir .. "/small", "small\n")
sh("./build/cub --batch " .. probe .. " " .. dir .. "/small")

sh("chmod -R u+w " .. dir)
os.execute("rm -rf " .. dir)
-- c3c test runs every script in one process.
for name, value in pairs(old_env) do
  if value then ffi.C.setenv(name, value, 1) else ffi.C.unsetenv(name) end
end
