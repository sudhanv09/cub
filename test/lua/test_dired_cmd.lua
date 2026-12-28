-- cmd.dired: dired-mode, keymap, entry points, navigation, marks, flagging/deletion,
-- file operations, view toggles, and wdired entry binding.
jit.off()
local H = dofile("test/lua/helpers.lua")
local core = require "core"
local buffer = require "buffer"
local view = require "view"
local window = require "window"
local keymap = require "keymap"
local modes = require "modes"
local commands = require "commands"
local vars = require "vars"
local echo = require "echo"
local prompt = require "prompt"
local dired = require "dired"
local cmd_dired = require "cmd.dired"

local function sh(cmd) assert(os.execute(cmd .. " >/dev/null 2>&1") == 0, cmd) end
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
local function exists(path) return core.file.lstat(path) ~= nil end

local root = "build/test_dired_cmd_tmp"
-- 11. End-to-end wdired via C-x C-q and g on vanished directory.
local wdir = root .. "/wd_smoke"
sh("mkdir -p " .. wdir)
spit(wdir .. "/before.txt", "wd")
local wbuf = cmd_dired.open_dir(wdir)
H.eq(wbuf.major_mode, "dired-mode")
H.keys("C-x C-q")
H.eq(wbuf.major_mode, "wdired-mode", "C-x C-q enters wdired-mode")
local wl = dired.line_of(wbuf, "before.txt")
local ws, we = dired.name_range(wbuf, wl)
require("edit").replace(wbuf, ws, we, "after.txt")
H.keys("C-c C-c")
H.type("y")
H.eq(wbuf.major_mode, "dired-mode", "wdired finish returns to dired-mode")
H.ok(exists(wdir .. "/after.txt") and not exists(wdir .. "/before.txt"), "wdired renamed file")

-- g on a vanished directory reports error and keeps old listing.
sh("rm -rf " .. wdir)
H.type("g")
H.eq(echo.last_error, true, "g on vanished dir reports error")
H.ok(dired.line_of(wbuf, "after.txt") ~= nil, "g on vanished dir preserves old listing")
buffer.kill(wbuf)

sh("rm -rf " .. root)
sh("mkdir -p " .. root .. "/dir_a " .. root .. "/dir_b " .. root .. "/other_dir")
spit(root .. "/alpha.txt", "alpha content\n")
spit(root .. "/beta.txt", "beta content\n")
spit(root .. "/run.sh", "#!/bin/sh\necho hi\n")
sh("chmod 755 " .. root .. "/run.sh")
spit(root .. "/old.txt~", "backup")
spit(root .. "/#auto.txt#", "autosave")
spit(root .. "/.hidden", "secret")
spit(root .. "/dir_a/inside.txt", "inside a")
sh("ln -s alpha.txt " .. root .. "/link_ok")
sh("ln -s missing_target " .. root .. "/link_bad")

-- 1. Major mode, vars, and keymap registration.
H.ok(modes.get_major("dired-mode") ~= nil, "dired-mode registered")
H.eq(modes.get_major("dired-mode").label, "Dired", "dired-mode label")
H.eq(vars.get("dired_recursive_delete"), "ask", "default dired_recursive_delete")
H.eq(vars.get("dired_kill_on_open"), false, "default dired_kill_on_open")
H.ok(commands.get("quit_window") ~= nil, "quit_window command registered")
H.eq(keymap.lookup("C-x d"), "dired", "C-x d bound to dired")
H.eq(keymap.lookup("C-x C-j"), "dired_jump", "C-x C-j bound to dired_jump")
H.eq(keymap.lookup("C-x 4 d"), "dired_other_window", "C-x 4 d bound to dired_other_window")

-- Guard outside dired buffer.
commands.run("dired_next_line")
H.eq(echo.last, "Not in a Dired buffer", "guard outside dired")

-- 2. Entry point: C-x d (prompt + open).
H.keys("C-x d")
H.ok(prompt.active(), "C-x d opens prompt")
H.type(root)
H.keys("enter")
H.ok(not prompt.active(), "prompt closed after enter")
local dbuf = H.buf()
H.ok(dbuf.dired ~= nil, "opened dired buffer")
H.eq(dbuf.major_mode, "dired-mode", "dired-mode active")
H.eq(dbuf.read_only, true, "dired buffer is read-only")
H.eq(keymap.lookup("C-x C-q"), "wdired_change_to_wdired_mode", "C-x C-q bound to wdired in dired-mode")

-- Helper: current entry name under point.
local function cur_entry()
  local e = dired.entry_at(H.buf(), H.point())
  return e
end
local function cur_name()
  local e = cur_entry()
  return e and e.name
end
local function goto_name(name)
  local line = dired.line_of(H.buf(), name)
  H.ok(line ~= nil, "entry present: " .. name)
  local s = dired.name_range(H.buf(), line)
  H.view():set_point(s)
end

-- 3. Navigation: n / p / space / S-space / < / > / j / ^ / -.
local entries = dired.entries(dbuf)
H.ok(#entries >= 8, "listing has entries")
goto_name(entries[1].name)
H.eq(cur_name(), entries[1].name)

H.type("n")
H.eq(cur_name(), entries[2].name, "n moves to next entry")
H.keys("space")
H.eq(cur_name(), entries[3].name, "SPC moves to next entry")
H.keys("S-space")
H.eq(cur_name(), entries[2].name, "S-SPC moves to previous entry")
H.keys("p")
H.eq(cur_name(), entries[1].name, "p moves to previous entry")

-- Numeric prefix on n/p.
H.keys("C-u")
H.type("3n")
H.eq(cur_name(), entries[4].name, "C-u 3 n moves 3 entries down")
H.keys("C-u")
H.type("2p")
H.eq(cur_name(), entries[2].name, "C-u 2 p moves 2 entries up")

-- Directory jumps: > and <.
goto_name(entries[1].name)
H.type(">")
H.ok(cur_entry() and (cur_entry().type == "dir" or cur_entry().target_is_dir), "> jumps to next dir")
local second_dir = cur_name()
H.type("<")
H.ok(cur_entry() and (cur_entry().type == "dir" or cur_entry().target_is_dir), "< jumps to previous dir")
H.ok(cur_name() ~= second_dir, "< moved to earlier directory")

-- Goto file: j with Tab completion.
H.type("j")
H.ok(prompt.active(), "j opens goto prompt")
H.type("alp")
H.keys("tab")
H.keys("enter")
H.eq(cur_name(), "alpha.txt", "j jumps to alpha.txt")

-- 4. Marks: m / u / DEL / U / t / * / / * * / * @ / % m / * c.
goto_name("alpha.txt")
H.type("m")
H.eq(dbuf.dired.marks["alpha.txt"], "*", "m marks alpha.txt")
H.ok(cur_name() ~= "alpha.txt", "m advances to next line")

H.keys("backspace")
H.eq(cur_name(), "alpha.txt", "DEL moves back")
H.eq(dbuf.dired.marks["alpha.txt"], nil, "DEL unmarks previous entry")

H.type("m")
goto_name("alpha.txt")
H.type("u")
H.eq(dbuf.dired.marks["alpha.txt"], nil, "u unmarks entry")

-- * / (directories)
H.type("*/")
H.eq(dbuf.dired.marks["dir_a"], "*", "* / marks dir_a")
H.eq(dbuf.dired.marks["dir_b"], "*", "* / marks dir_b")
H.eq(dbuf.dired.marks["alpha.txt"], nil, "* / does not mark regular file")

-- U (unmark all)
H.type("U")
H.eq(next(dbuf.dired.marks), nil, "U unmarks everything")

-- * * (executables)
H.type("**")
H.eq(dbuf.dired.marks["run.sh"], "*", "* * marks executable")
H.eq(dbuf.dired.marks["alpha.txt"], nil, "* * skips non-executable")
H.type("U")

-- * @ (symlinks)
H.type("*@")
H.eq(dbuf.dired.marks["link_ok"], "*", "* @ marks link_ok")
H.eq(dbuf.dired.marks["link_bad"], "*", "* @ marks link_bad")
H.eq(dbuf.dired.marks["alpha.txt"], nil, "* @ skips non-symlink")

-- t (toggle marks: keeps non-* marks untouched)
goto_name("beta.txt")
H.type("d") -- flag beta.txt with D
H.eq(dbuf.dired.marks["beta.txt"], "D", "d flags with D")
H.type("t")
H.eq(dbuf.dired.marks["link_ok"], nil, "t unmarks *")
H.eq(dbuf.dired.marks["alpha.txt"], "*", "t marks unmarked")
H.eq(dbuf.dired.marks["beta.txt"], "D", "t preserves D flag")
H.type("U")

-- % m (pattern mark)
H.type("%m")
H.ok(prompt.active(), "% m opens pattern prompt")
H.type("%.txt$")
H.keys("enter")
H.eq(dbuf.dired.marks["alpha.txt"], "*", "% m matched alpha.txt")
H.eq(dbuf.dired.marks["beta.txt"], "*", "% m matched beta.txt")
H.eq(dbuf.dired.marks["run.sh"], nil, "% m skipped run.sh")

-- * c (change marks)
H.type("*c")
H.ok(prompt.active(), "* c asks old mark")
H.type("*")
H.keys("enter")
H.ok(prompt.active(), "* c asks new mark")
H.type("D")
H.keys("enter")
H.eq(dbuf.dired.marks["alpha.txt"], "D", "* c changed * to D")
H.eq(dbuf.dired.marks["beta.txt"], "D", "* c changed * to D")
H.type("U")

-- 5. Flagging backup (~) and autosave (#) and x with no D flags.
H.type("x")
H.ok(not prompt.active(), "x with no D flags does not prompt")
H.eq(echo.last, "No files flagged for deletion", "x does not fall back to point")

H.type("~")
H.eq(dbuf.dired.marks["old.txt~"], "D", "~ flags backup file")
H.type("#")
H.eq(dbuf.dired.marks["#auto.txt#"], "D", "# flags autosave file")

-- Execute flagged delete (x) -> confirm yes.
H.type("x")
H.ok(prompt.active(), "x prompts for confirmation")
H.type("y")
H.ok(not exists(root .. "/old.txt~"), "old.txt~ deleted")
H.ok(not exists(root .. "/#auto.txt#"), "#auto.txt# deleted")
H.ok(exists(root .. "/alpha.txt"), "unflagged file preserved")

-- 6. Copy (C), Rename (R), Mkdir (+), Chmod (M), Symlink (S), Touch (T).
-- Create directory (+)
H.type("+")
H.ok(prompt.active(), "+ prompts for directory name")
H.type("created_dir")
H.keys("enter")
H.ok(exists(root .. "/created_dir"), "+ created directory")
H.eq(cur_name(), "created_dir", "+ moves point to new directory")

-- Copy single file (C)
goto_name("alpha.txt")
H.type("C")
H.ok(prompt.active(), "C prompts for destination")
H.type("alpha_copy.txt")
H.keys("enter")
H.eq(slurp(root .. "/alpha_copy.txt"), "alpha content\n", "C copied file")

-- Rename single file (R)
goto_name("alpha_copy.txt")
H.type("R")
H.ok(prompt.active(), "R prompts for destination")
H.type("alpha_moved.txt")
H.keys("enter")
H.ok(not exists(root .. "/alpha_copy.txt"), "R removed source")
H.eq(slurp(root .. "/alpha_moved.txt"), "alpha content\n", "R moved file")

-- Chmod (M)
goto_name("alpha_moved.txt")
H.type("M")
H.ok(prompt.active(), "M prompts for mode")
H.type("755")
H.keys("enter")
local st = core.file.lstat(root .. "/alpha_moved.txt")
H.eq(bit.band(st.mode, tonumber("777", 8)), tonumber("755", 8), "M changed mode to 0755")

-- Symlink (S) — verify link target
goto_name("alpha_moved.txt")
H.type("S")
H.ok(prompt.active(), "S prompts for symlink destination")
H.type("moved_link")
H.keys("enter")
local lst = core.file.lstat(root .. "/moved_link")
H.ok(lst ~= nil and lst.type == "symlink", "S created symlink")
H.eq(core.file.readlink(root .. "/moved_link"), dired.join(dbuf.dired.dir, "alpha_moved.txt"), "S symlink points to target")

-- Touch (T) — verify mtime actually advances
sh("touch -d '2001-01-01 00:00:00' " .. root .. "/alpha_moved.txt")
local old_mtime = core.file.lstat(root .. "/alpha_moved.txt").mtime_ns
goto_name("alpha_moved.txt")
H.type("T")
local new_mtime = core.file.lstat(root .. "/alpha_moved.txt").mtime_ns
H.ok(new_mtime > old_mtime, "T advanced mtime on alpha_moved.txt")

-- DWIM copy into another Dired window (C-x 4 d opens other_dir, C defaults to other_dir/).
H.keys("C-x 4 d")
H.ok(prompt.active(), "C-x 4 d opens prompt")
-- Clear initial text and enter other_dir
for _ = 1, 200 do H.keys("backspace") end
H.type(root .. "/other_dir")
H.keys("enter")
local other_win = window.current()
H.ok(H.buf().dired and H.buf().dired.dir:sub(-9) == "other_dir", "C-x 4 d opened other_dir")
H.keys("C-x o") -- back to main root dired window
H.eq(H.buf(), dbuf, "switched back to root dired window")

goto_name("alpha_moved.txt")
H.type("C")
H.ok(prompt.active(), "C opened prompt with DWIM target")
H.ok(H.minibuffer():find("other_dir/", 1, true) ~= nil, "DWIM defaulted to other dired window dir")
H.keys("enter")
H.eq(slurp(root .. "/other_dir/alpha_moved.txt"), "alpha content\n", "DWIM copy into other_dir succeeded")
window.delete(other_win)

-- Delete single file via D (fallback to entry at point).
goto_name("moved_link")
H.type("D")
H.ok(prompt.active(), "D prompts for confirmation")
H.type("y")
H.ok(not exists(root .. "/moved_link"), "D deleted entry at point")

-- Delete a file with an open visiting buffer: offers "Kill buffer of <name>, too?".
spit(root .. "/vis.txt", "visiting\n")
H.type("g")
goto_name("vis.txt")
H.keys("enter")
local vbuf = H.buf()
H.ok(vbuf.alive and vbuf.name == "vis.txt", "opened vis.txt buffer")
H.keys("C-x C-j")
goto_name("vis.txt")
H.type("D")
H.ok(prompt.active(), "D prompts delete confirmation for vis.txt")
H.type("y")
H.ok(not exists(root .. "/vis.txt"), "vis.txt deleted")
H.ok(prompt.active(), "offers to kill visiting buffer")
H.ok(H.minibuffer():find("Kill buffer of vis.txt, too?", 1, true) ~= nil, "kill visiting buffer prompt")
H.type("y")
H.ok(not vbuf.alive, "visiting buffer killed after confirming yes")

-- Delete a file with a DIRTY open visiting buffer: asks extra confirmation before killing.
spit(root .. "/dirty_vis.txt", "orig\n")
H.type("g")
goto_name("dirty_vis.txt")
H.keys("enter")
local dvbuf = H.buf()
H.type("EDITED")
H.ok(dvbuf:is_dirty(), "dirty_vis.txt buffer is dirty")
H.keys("C-x C-j")
goto_name("dirty_vis.txt")
H.type("D")
H.type("y") -- confirm delete
H.ok(not exists(root .. "/dirty_vis.txt"), "dirty_vis.txt deleted")
H.ok(prompt.active() and H.minibuffer():find("Kill buffer of dirty_vis.txt, too?", 1, true) ~= nil)
H.type("y") -- yes kill buffer
H.ok(prompt.active() and H.minibuffer():find("is modified; kill anyway?", 1, true) ~= nil, "dirty visiting buffer asks second confirmation")
H.type("n") -- decline killing dirty buffer
H.ok(dvbuf.alive and dvbuf:text():find("EDITED", 1, true) ~= nil, "declining preserves dirty visiting buffer")
buffer.kill(dvbuf)

-- Declining delete confirmation keeps file intact.
goto_name("alpha.txt")
H.type("D")
H.ok(prompt.active(), "D prompts confirmation")
H.type("n")
H.ok(exists(root .. "/alpha.txt"), "declining D keeps alpha.txt")

-- Copy directory into itself rejected cleanly before copying.
goto_name("created_dir")
H.type("C")
H.type("created_dir/inside")
H.keys("enter")
H.ok(echo.last_error and echo.last:find("into itself", 1, true) ~= nil, "copy dir into itself rejected: " .. tostring(echo.last))

-- Multi-file C and R with marks into a destination directory.
sh("mkdir -p " .. root .. "/multi_dst")
spit(root .. "/m1.txt", "1")
spit(root .. "/m2.txt", "2")
H.type("g")
goto_name("m1.txt"); H.type("m")
goto_name("m2.txt"); H.type("m")
H.type("C")
H.type("multi_dst")
H.keys("enter")
H.eq(slurp(root .. "/multi_dst/m1.txt"), "1", "multi C copied m1.txt")
H.eq(slurp(root .. "/multi_dst/m2.txt"), "2", "multi C copied m2.txt")
sh("mkdir -p " .. root .. "/multi_mv")
H.type("R")
H.type("multi_mv")
H.keys("enter")
H.ok(not exists(root .. "/m1.txt") and exists(root .. "/multi_mv/m1.txt"), "multi R moved m1.txt")
H.ok(not exists(root .. "/m2.txt") and exists(root .. "/multi_mv/m2.txt"), "multi R moved m2.txt")
H.type("U")

-- Negative prefix to m unmarks moving backward (Emacs semantics).
goto_name("alpha.txt"); H.type("m")
H.eq(dbuf.dired.marks["alpha.txt"], "*")
H.keys("C-u"); H.type("-1m")
H.eq(dbuf.dired.marks["alpha.txt"], nil, "negative prefix to m unmarks moving up")

-- Recursive directory delete policy: "ask" asks second confirmation.
vars.set("dired_recursive_delete", "ask")
goto_name("dir_a")
H.type("D")
H.ok(prompt.active(), "D prompts first confirmation for dir_a")
H.type("y")
H.ok(prompt.active(), "D asks second recursive confirmation for non-empty/dir")
H.type("n")
H.ok(exists(root .. "/dir_a"), "declining recursive confirmation keeps dir_a")

-- "always" deletes recursively after initial confirmation.
vars.set("dired_recursive_delete", "always")
goto_name("dir_a")
H.type("D")
H.type("y")
H.ok(not exists(root .. "/dir_a"), "recursive delete with always removes dir_a")
vars.set("dired_recursive_delete", "ask")

-- 7. Copy filename as kill (w and C-u w), hide lines (k), show file type (y), revert (g).
goto_name("alpha.txt")
H.type("w")
H.eq(core.sys.clip_get(), "alpha.txt", "w copies basename")
H.keys("C-u")
H.type("w")
H.ok(core.sys.clip_get():sub(-10) == "/alpha.txt", "C-u w copies full path")

H.type("y")
H.ok(echo.last:find("alpha.txt", 1, true) ~= nil, "y shows file type for alpha.txt")

H.type("k")
H.eq(dired.line_of(dbuf, "alpha.txt"), nil, "k hides line from listing")
H.type("g")
H.ok(dired.line_of(dbuf, "alpha.txt") ~= nil, "g refreshes and restores hidden line")

-- 8. View toggles: s (sort), ( (hide details), . (toggle hidden).
local sort0 = dbuf.dired.options.sort
H.type("s")
H.ok(dbuf.dired.options.sort ~= sort0, "s cycles sort order")
local hd0 = dbuf.dired.options.hide_details
H.type("(")
H.eq(dbuf.dired.options.hide_details, not hd0, "( toggles hide_details")
H.type("(")
H.eq(dbuf.dired.options.hide_details, hd0, "( toggles hide_details back")
H.ok(dired.line_of(dbuf, ".hidden") ~= nil, ".hidden shown initially")
H.type(".")
H.eq(dired.line_of(dbuf, ".hidden"), nil, ". hides dotfiles")
H.type(".")
H.ok(dired.line_of(dbuf, ".hidden") ~= nil, ". shows dotfiles again")

-- 9. Open files & dirs: RET, o, C-o, v, ^, C-x C-j (dired_jump), q (quit_window).
goto_name("alpha.txt")
H.keys("enter")
H.eq(H.buf().path, dired.join(dbuf.dired.dir, "alpha.txt"), "RET opened alpha.txt")
H.eq(H.text(), "alpha content\n", "alpha.txt loaded")

-- C-x C-j jumps back to dired with point on alpha.txt.
H.keys("C-x C-j")
H.eq(H.buf(), dbuf, "C-x C-j jumped back to dired buffer")
H.eq(cur_name(), "alpha.txt", "C-x C-j positioned point on alpha.txt")

-- v opens read-only and q restores previous writable state.
goto_name("beta.txt")
H.type("v")
local vtarget = H.buf()
H.eq(vtarget.read_only, true, "v opens file read-only")
commands.run("quit_window")
H.eq(vtarget.read_only, false, "quit_window restores writable state after v")
window.set_buffer(window.current(), dbuf)

-- C-o displays in other window without selecting it.
goto_name("beta.txt")
H.keys("C-o")
H.eq(H.buf(), dbuf, "C-o keeps dired window selected")
H.eq(#window.list(), 2, "C-o opened a second window")
window.delete_others()

-- o opens in other window and selects it.
goto_name("beta.txt")
H.type("o")
H.ok(H.buf().path and H.buf().path:sub(-8) == "beta.txt", "o selected other window with beta.txt")
window.delete_others()

-- Open subdirectory and go up (^).
H.keys("C-x C-j")
goto_name("dir_b")
H.keys("enter")
H.ok(H.buf().dired and H.buf().dired.dir:sub(-5) == "dir_b", "RET on dir opened dir_b")
H.type("^")
H.eq(H.buf(), dbuf, "^ went up to parent dired buffer")
H.eq(cur_name(), "dir_b", "^ placed point on dir_b")

-- q runs quit_window.
H.type("q")
H.ok(H.buf() ~= dbuf, "q quit dired window")

-- 10. Extra Dired commands: a, F, * ., % R, % u, % l, dired_create_empty_file.
local extra_dir = root .. "/extra"
sh("mkdir -p " .. extra_dir .. "/sub.txt")
spit(extra_dir .. "/one.lua", "return 1\n")
spit(extra_dir .. "/two.lua", "return 2\n")
spit(extra_dir .. "/note.txt", "hello\n")
spit(extra_dir .. "/NOTE.TXT", "upper\n")
spit(extra_dir .. "/notxlua", "no dot\n")
spit(extra_dir .. "/MixedCase.md", "md\n")

local ebuf = cmd_dired.open_dir(extra_dir)
H.ok(ebuf and ebuf.dired ~= nil, "opened extra dired buffer")
H.eq(keymap.lookup("a"), "dired_find_alternate_file", "a bound to dired_find_alternate_file")
H.eq(keymap.lookup("S-f"), "dired_do_find_marked_files", "F bound to dired_do_find_marked_files")
H.eq(keymap.lookup("* ."), "dired_mark_extension", "* . bound to dired_mark_extension")
H.eq(keymap.lookup("% S-r"), "dired_do_rename_regexp", "% R bound to dired_do_rename_regexp")
H.eq(keymap.lookup("% u"), "dired_upcase", "% u bound to dired_upcase")
H.eq(keymap.lookup("% l"), "dired_downcase", "% l bound to dired_downcase")

-- * . (mark extension: with and without leading dot, literal & case-sensitive, skips dirs)
H.type("*.")
H.ok(prompt.active(), "* . opens prompt")
H.type(".lua")
H.keys("enter")
H.eq(ebuf.dired.marks["one.lua"], "*", "* . marked one.lua")
H.eq(ebuf.dired.marks["two.lua"], "*", "* . marked two.lua")
H.eq(ebuf.dired.marks["notxlua"], nil, "* . treated dot literally")
H.eq(echo.last, "Marked 2 files", "* . echoed count")
H.type("U")

H.type("*.")
H.type("txt")
H.keys("enter")
H.eq(ebuf.dired.marks["note.txt"], "*", "* . without dot marked note.txt")
H.eq(ebuf.dired.marks["NOTE.TXT"], nil, "* . is case-sensitive")
H.eq(ebuf.dired.marks["sub.txt"], nil, "* . skips directory ending in .txt")
H.eq(echo.last, "Marked 1 file", "* . echoed singular count")
H.type("U")

-- F (dired_do_find_marked_files)
goto_name("one.lua")
H.type("m")
goto_name("two.lua")
H.type("m")
H.type("F")
H.ok(H.buf().path and (H.buf().path:sub(-7) == "one.lua" or H.buf().path:sub(-7) == "two.lua"),
  "F switched window to an opened marked file")
H.ok(buffer.find_by_path(dired.join(ebuf.dired.dir, "one.lua")) ~= nil, "F opened one.lua")
H.ok(buffer.find_by_path(dired.join(ebuf.dired.dir, "two.lua")) ~= nil, "F opened two.lua")
H.eq(echo.last, "Opened 2 files", "F echoed count")
window.set_buffer(window.current(), ebuf)
H.type("U")

-- % R (dired_do_rename_regexp) + hooks + invalid pattern + missing parent + no match
local hooks = require "hooks"
local before_called, after_called = 0, 0
local h_before = hooks.add("dired_before_apply", function(plan)
  before_called = before_called + #plan
end)
local h_after = hooks.add("dired_after_apply", function(res)
  after_called = after_called + #res
end)

goto_name("one.lua")
H.type("m")
goto_name("two.lua")
H.type("m")

-- Invalid pattern rejected
H.type("%R")
H.ok(prompt.active(), "% R prompts for pattern")
H.type("[invalid")
H.keys("enter")
H.type("x")
H.keys("enter")
H.ok(echo.last:find("Invalid pattern", 1, true) ~= nil, "% R rejected invalid pattern")

-- Missing parent rejected
H.type("%R")
H.type("%.lua$")
H.keys("enter")
H.type(".bak")
H.keys("enter")
H.ok(not exists(extra_dir .. "/one.lua"), "% R renamed one.lua")
H.ok(not exists(extra_dir .. "/two.lua"), "% R renamed two.lua")
H.ok(exists(extra_dir .. "/one.bak"), "% R created one.bak")
H.ok(exists(extra_dir .. "/two.bak"), "% R created two.bak")
H.eq(echo.last, "Renamed 2 entries", "% R echoed renamed count")
H.eq(before_called, 2, "% R called dired_before_apply")
H.eq(after_called, 2, "% R called dired_after_apply")

-- % R with missing parent directory in replacement
goto_name("one.bak")
H.type("U")
goto_name("one.bak")
H.type("%R")
H.type("one%.bak")
H.keys("enter")
H.type("nope/one.bak")
H.keys("enter")
H.ok(exists(extra_dir .. "/one.bak"), "% R did not move into missing parent")
H.ok(echo.last:find("parent missing", 1, true) ~= nil, "% R reported missing parent")

-- % R with no matching files
H.type("%R")
H.type("zzzzz")
H.keys("enter")
H.type("qqqqq")
H.keys("enter")
H.eq(echo.last, "No matching files", "% R reported no matching files")

-- % u (dired_upcase) and % l (dired_downcase)
goto_name("MixedCase.md")
H.type("%u")
H.ok(exists(extra_dir .. "/MIXEDCASE.MD"), "% u upcased filename")
H.eq(echo.last, "Renamed 1 entry", "% u echoed renamed count")
H.eq(before_called, 3, "% u called dired_before_apply")
H.eq(after_called, 3, "% u called dired_after_apply")

goto_name("MIXEDCASE.MD")
H.type("%u")
H.eq(echo.last, "No matching files", "% u on already-upper reports no matching files")

goto_name("MIXEDCASE.MD")
H.type("%l")
H.ok(exists(extra_dir .. "/mixedcase.md"), "% l downcased filename")
H.eq(echo.last, "Renamed 1 entry", "% l echoed renamed count")

hooks.remove("dired_before_apply", h_before)
hooks.remove("dired_after_apply", h_after)

-- dired_create_empty_file (new file + already exists error)
commands.run("dired_create_empty_file")
H.ok(prompt.active(), "dired_create_empty_file opens prompt")
for _ = 1, 200 do H.keys("backspace") end
H.type("brand_new.txt")
H.keys("enter")
H.eq(slurp(extra_dir .. "/brand_new.txt"), "", "dired_create_empty_file created empty file")
H.eq(cur_name(), "brand_new.txt", "dired_create_empty_file moved point to new file")
H.ok(echo.last:find("Created ", 1, true) ~= nil, "dired_create_empty_file echoed Created")

commands.run("dired_create_empty_file")
for _ = 1, 200 do H.keys("backspace") end
H.type("brand_new.txt")
H.keys("enter")
H.ok(echo.last:find("File already exists", 1, true) ~= nil, "dired_create_empty_file rejects existing file")

-- a (dired_find_alternate_file): kills previous dired buffer even when dired_kill_on_open is false
vars.set("dired_kill_on_open", false)
goto_name("brand_new.txt")
H.type("a")
H.ok(H.buf().path and H.buf().path:sub(-13) == "brand_new.txt", "a opened file at point")
H.ok(not ebuf.alive, "a killed previous dired buffer on file open")

local ebuf2 = cmd_dired.open_dir(extra_dir)
goto_name("sub.txt")
H.type("a")
H.ok(H.buf().dired and H.buf().dired.dir:sub(-7) == "sub.txt", "a opened subdir at point")
H.ok(not ebuf2.alive, "a killed previous dired buffer on dir open")

-- 11. End-to-end wdired via C-x C-q and g on vanished directory.
local wdir = root .. "/wd_smoke"
sh("mkdir -p " .. wdir)
spit(wdir .. "/before.txt", "wd")
local wbuf = cmd_dired.open_dir(wdir)
H.eq(wbuf.major_mode, "dired-mode")
H.keys("C-x C-q")
H.eq(wbuf.major_mode, "wdired-mode", "C-x C-q enters wdired-mode")
local wl = dired.line_of(wbuf, "before.txt")
local ws, we = dired.name_range(wbuf, wl)
require("edit").replace(wbuf, ws, we, "after.txt")
H.keys("C-c C-c")
H.type("y")
H.eq(wbuf.major_mode, "dired-mode", "wdired finish returns to dired-mode")
H.ok(exists(wdir .. "/after.txt") and not exists(wdir .. "/before.txt"), "wdired renamed file")

-- g on a vanished directory reports error and keeps old listing.
sh("rm -rf " .. wdir)
H.type("g")
H.eq(echo.last_error, true, "g on vanished dir reports error")
H.ok(dired.line_of(wbuf, "after.txt") ~= nil, "g on vanished dir preserves old listing")
buffer.kill(wbuf)

-- 12. Regression tests for 0.4.1 review fixes.
local hooks = require "hooks"
local rdir = root .. "/review_041"
sh("mkdir -p " .. rdir)

-- (a) % R collision preflight (duplicate destination rejected; swap works)
spit(rdir .. "/a.lua", "A")
spit(rdir .. "/a.txt", "T")
spit(rdir .. "/keep.bak", "KEEP")
local rbuf = cmd_dired.open_dir(rdir)
goto_name("a.lua"); H.type("m")
goto_name("a.txt"); H.type("m")
H.type("%R")
H.type("%.[^.]+$")
H.keys("enter")
H.type(".bak")
H.keys("enter")
H.eq(echo.last_error, true, "% R duplicate destination reports error")
H.ok(exists(rdir .. "/a.lua") and exists(rdir .. "/a.txt"), "% R duplicate dest renamed nothing")
H.type("U")

goto_name("a.lua"); H.type("m")
H.type("%R")
H.type("a%.lua")
H.keys("enter")
H.type("keep.bak")
H.keys("enter")
H.eq(echo.last_error, true, "% R existing non-source destination reports error")
H.ok(exists(rdir .. "/a.lua") and slurp(rdir .. "/keep.bak") == "KEEP", "% R did not overwrite")
H.type("U")

-- % R two-phase swap: a.lua <-> a.txt via replacement plan hook
local swap_hook = hooks.add("dired_before_apply", function()
  return {
    { op = "rename", from = rdir .. "/a.lua", to = rdir .. "/a.txt" },
    { op = "rename", from = rdir .. "/a.txt", to = rdir .. "/a.lua" },
  }
end)
goto_name("a.lua"); H.type("m")
H.type("%R")
H.type("a%.lua")
H.keys("enter")
H.type("unused.lua")
H.keys("enter")
hooks.remove("dired_before_apply", swap_hook)
H.eq(slurp(rdir .. "/a.lua"), "T", "% R swap moved a.txt -> a.lua")
H.eq(slurp(rdir .. "/a.txt"), "A", "% R swap moved a.lua -> a.txt")
H.type("U")

-- % R two-phase rollback: if step 2 fails after vacating to .dired-tmp-N, restore original name
spit(rdir .. "/rb1.txt", "RB1")
spit(rdir .. "/rb2.txt", "RB2")
dired.refresh(rbuf)
local rb_hook = hooks.add("dired_before_apply", function()
  return {
    { op = "rename", from = rdir .. "/rb2.txt", to = rdir .. "/no_such_dir/rb2.txt" },
    { op = "rename", from = rdir .. "/rb1.txt", to = rdir .. "/rb2.txt" },
  }
end)
goto_name("rb1.txt"); H.type("m")
H.type("%R")
H.type("rb1%.txt")
H.keys("enter")
H.type("unused.txt")
H.keys("enter")
hooks.remove("dired_before_apply", rb_hook)
H.eq(echo.last_error, true, "% R failed step 2 reports error")
H.eq(slurp(rdir .. "/rb2.txt"), "RB2", "% R restored vacated rb2.txt after step 2 failed")
H.eq(slurp(rdir .. "/rb1.txt"), "RB1", "% R kept rb1.txt intact when rb2.txt was restored")
for _, name in ipairs(core.file.list(rdir) or {}) do
  H.ok(not name:match("^%.dired%-tmp%-"), "% R left no temp file behind: " .. name)
end
H.type("U")

-- (b) create_empty_file / create_directory honour dired_before_apply replacement plans
local rep_touch = hooks.add("dired_before_apply", function()
  return { { op = "touch", from = rdir .. "/replaced.txt", to = nil } }
end)
commands.run("dired_create_empty_file")
for _ = 1, 200 do H.keys("backspace") end
H.type("original.txt")
H.keys("enter")
hooks.remove("dired_before_apply", rep_touch)
H.ok(not exists(rdir .. "/original.txt"), "create_empty_file skipped original when hook replaced plan")
H.ok(exists(rdir .. "/replaced.txt"), "create_empty_file executed replacement touch plan")

local rep_mkdir = hooks.add("dired_before_apply", function()
  return { { op = "mkdir", from = rdir .. "/replaced_dir", to = nil } }
end)
commands.run("dired_create_directory")
for _ = 1, 200 do H.keys("backspace") end
H.type("original_dir")
H.keys("enter")
hooks.remove("dired_before_apply", rep_mkdir)
H.ok(not exists(rdir .. "/original_dir"), "create_directory skipped original when hook replaced plan")
H.ok(exists(rdir .. "/replaced_dir"), "create_directory executed replacement mkdir plan")

-- (c) perform_deletes lstats e.from and re-confirms when hook changes the plan
sh("mkdir -p " .. rdir .. "/real_dir")
spit(rdir .. "/real_dir/inside.txt", "in")
spit(rdir .. "/decoy.txt", "decoy")
dired.refresh(rbuf)
vars.set("dired_recursive_delete", "ask")
local del_hook = hooks.add("dired_before_apply", function()
  -- Deliberately omit type/name to verify perform_deletes calls lstat(e.from).
  return { { op = "delete", from = rdir .. "/real_dir" } }
end)
goto_name("decoy.txt")
H.type("D")
H.type("y") -- confirm decoy.txt
H.ok(prompt.active(), "perform_deletes re-confirms when hook replaces target")
H.type("y") -- confirm real_dir
H.ok(prompt.active(), "perform_deletes prompts recursive delete from lstat(real_dir)")
H.type("y") -- confirm recursive delete
hooks.remove("dired_before_apply", del_hook)
H.ok(exists(rdir .. "/decoy.txt"), "decoy.txt untouched after plan replacement")
H.ok(not exists(rdir .. "/real_dir"), "real_dir deleted recursively after re-confirmation")

-- (d) `a` keeps dired buffer alive when shown in another window or user declines kill on marks
local other_win = window.split("right")
window.select(other_win)
window.set_buffer(other_win, rbuf)
goto_name("decoy.txt")
H.type("a")
H.ok(rbuf.alive, "a does not kill dired buffer shown in another window")
window.delete_others()
window.set_buffer(window.current(), rbuf)
goto_name("a.lua"); H.type("m")
goto_name("decoy.txt")
H.type("a")
H.ok(prompt.active(), "a prompts before killing dired buffer with marks")
H.type("n")
H.ok(rbuf.alive, "declining kill on marks keeps dired buffer alive")
H.ok(H.buf().path and H.buf().path:sub(-9) == "decoy.txt", "a still visits target file")
window.set_buffer(window.current(), rbuf)
H.type("U")

-- (e) `v` restores read_only on C-x b / C-x 0 / C-x 1 (not only q)
goto_name("decoy.txt")
H.type("v")
local vbuf = H.buf()
H.eq(vbuf.read_only, true, "v opens file read-only")
window.set_buffer(window.current(), rbuf)
H.eq(vbuf.read_only, false, "v restores read_only when switching away with set_buffer")

goto_name("decoy.txt")
H.type("v")
H.eq(vbuf.read_only, true, "v opens file read-only again")
local vw = window.split("right")
window.set_buffer(vw, rbuf)
window.select(vw)
window.delete_others(vw)
H.eq(vbuf.read_only, false, "v restores read_only when its window is closed via delete_others")
window.set_buffer(window.current(), rbuf)
buffer.kill(vbuf)

-- (f) RET reuses normalized buffer path (no duplicate buffer)
local dup_count_before = #buffer.list()
local pre_buf = buffer.new("pre-norm")
pre_buf:load(rdir .. "/./decoy.txt")
goto_name("decoy.txt")
H.keys("enter")
H.ok(H.buf() == pre_buf, "RET reuses buffer loaded via non-normalized path")
H.eq(#buffer.list(), dup_count_before + 1, "RET did not create duplicate buffer")
window.set_buffer(window.current(), rbuf)
buffer.kill(pre_buf)

-- (g) F skips directories and confirms above 10 files
sh("mkdir -p " .. rdir .. "/skipdir")
dired.refresh(rbuf)
goto_name("skipdir"); H.type("m")
goto_name("decoy.txt"); H.type("m")
H.type("F")
H.ok(dired.buffer_for(rdir .. "/skipdir") == nil, "F did not create hidden dired buffer for dir")
H.ok(echo.last:find("skipped 1 directory", 1, true) ~= nil, "F reported skipped directory: " .. tostring(echo.last))
window.set_buffer(window.current(), rbuf)
H.type("U")

for i = 1, 12 do
  spit(string.format("%s/many_%02d.txt", rdir, i), tostring(i))
end
dired.refresh(rbuf)
for i = 1, 12 do
  goto_name(string.format("many_%02d.txt", i))
  H.type("m")
end
H.type("F")
H.ok(prompt.active(), "F confirms when more than 10 files are marked")
H.type("n")
H.eq(echo.last, "Cancelled", "declining F confirmation cancels")
H.type("U")

buffer.kill(rbuf)
sh("rm -rf " .. root)
