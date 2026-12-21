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

local function sh(cmd) assert(os.execute(cmd .. " >/dev/null 2>&1"), cmd) end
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

-- Symlink (S)
goto_name("alpha_moved.txt")
H.type("S")
H.ok(prompt.active(), "S prompts for symlink destination")
H.type("moved_link")
H.keys("enter")
local lst = core.file.lstat(root .. "/moved_link")
H.ok(lst ~= nil and lst.type == "symlink", "S created symlink")

-- Touch (T)
goto_name("alpha_moved.txt")
H.type("T")
H.ok(echo.last ~= "", "T echoed result")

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

-- v opens read-only.
goto_name("beta.txt")
H.type("v")
H.eq(H.buf().read_only, true, "v opens file read-only")
H.keys("C-x C-j")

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

sh("rm -rf " .. root)
