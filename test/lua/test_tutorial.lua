-- Tests for cmd.tutorial: C-h t tutorial content, CUA and rebound keys, modified tutorial
-- confirmation, writable buffer, and the initial *scratch* text/mode.
local H = dofile("test/lua/helpers.lua")
jit.off()

local core = require "core"
local buffer = require "buffer"
local view = require "view"
local window = require "window"
local keymap = require "keymap"
local vars = require "vars"
local commands = require "commands"
local echo = require "echo"
local bindings = require "bindings"
local tutorial = require "cmd.tutorial"

local function close_tutorial()
  local tut = buffer.get("*Tutorial*")
  if not tut then return end
  for _, w in ipairs(window.list()) do
    if not w.deleted and w.view.buf == tut then
      window.quit_window(w)
      break
    end
  end
  if tut.alive then buffer.kill(tut) end
end

-- 1. Batch mode keeps the initial *scratch* empty, and C-h t is bound.
H.eq(H.buf().name, "*scratch*", "startup buffer is *scratch*")
H.eq(H.text(), "", "batch startup *scratch* is empty")
H.eq(H.buf():is_dirty(), false, "startup *scratch* is clean")
H.eq(keymap.lookup("C-h t"), "help_with_tutorial", "C-h t bound in emacs preset")

-- 2. The tutorial text is built with the active keymap and is a fresh, writable buffer.
H.keys("C-h t")
local tut = buffer.current()
H.eq(tut.name, "*Tutorial*", "C-h t opens *Tutorial*")
H.eq(tut.read_only, false, "*Tutorial* is writable")
H.eq(tut:is_dirty(), false, "fresh *Tutorial* is clean")
H.eq(view.current():point(), 0, "fresh *Tutorial* point at start")
local text1 = tut:text()
local line_count = select(2, text1:gsub("\n", ""))
H.ok(line_count >= 100 and line_count <= 150, "tutorial is about 120 lines: " .. line_count)
for _, heading in ipairs { "Moving around", "Marking a region", "Killing and yanking", "Undo",
  "Searching", "Files and completion", "Buffers", "Windows", "Commands with M-x", "Help with C-h" } do
  H.ok(text1:find(heading, 1, true), "tutorial has section: " .. heading)
end
for _, key in ipairs { "C-x C-f", "C-x C-s", "C-w", "M-w", "C-y", "C-/", "C-s", "C-h k", "C-h f", "M-x" } do
  H.ok(text1:find(key, 1, true), "emacs tutorial mentions key: " .. key)
end
H.ok(text1:find("Practice line:", 1, true), "tutorial has lines to practise on")

-- Typing into the tutorial makes it dirty and is a real edit (writable).
H.type("X")
H.eq(tut:text():sub(1, 1), "X", "typing edits the tutorial buffer")
H.eq(tut:is_dirty(), true, "edited tutorial is dirty")

-- 3. Reopening a changed tutorial confirms; no keeps it, yes makes a fresh copy.
H.keys("C-h t")
H.ok(H.minibuffer() and H.minibuffer():find("Discard changes to *Tutorial*?", 1, true),
  "modified tutorial prompts before replacing: " .. tostring(H.minibuffer()))
H.type("n")
H.eq(H.minibuffer(), nil, "prompt closed")
H.eq(buffer.current(), tut, "*Tutorial* shown after declining")
H.ok(tut:text():sub(1, 1) == "X", "declining kept the edited tutorial")
H.eq(tut:is_dirty(), true, "declining left it dirty")

H.keys("C-h t")
H.ok(H.minibuffer() and H.minibuffer():find("Discard changes to *Tutorial*?", 1, true),
  "modified tutorial prompts again")
H.type("y")
H.eq(H.minibuffer(), nil, "prompt closed after yes")
H.eq(buffer.current(), tut, "*Tutorial* still current")
H.ok(tut:text():sub(1, 1) ~= "X", "yes replaced the edited tutorial")
H.eq(tut:is_dirty(), false, "fresh copy is clean")
H.eq(view.current():point(), 0, "fresh copy point reset to 0")
H.eq(tut.read_only, false, "fresh copy is writable")
local fresh1 = tut:text()

-- 4. CUA preset: key names are looked up from the active keymap.
bindings.apply("cua")
H.eq(keymap.lookup("C-h t"), nil, "C-h t is not bound by the CUA preset")
commands.run("help_with_tutorial")
H.eq(buffer.current(), tut, "tutorial reopened under CUA")
local cua_text = tut:text()
H.ok(cua_text:find("Open a file with C-o", 1, true), "CUA open_file is C-o")
H.ok(cua_text:find("Paste the most recent kill with C-v", 1, true), "CUA paste is C-v")
H.ok(cua_text:find("Undo the last edit with C-z", 1, true), "CUA undo is C-z")
H.ok(cua_text:find("Search forward as you type with C-f", 1, true), "CUA search is C-f")
H.ok(cua_text:find("Replace text interactively with C-h", 1, true), "CUA query_replace is C-h")
H.ok(cua_text:find("C-a selects the whole buffer", 1, true), "CUA select_all is C-a")
H.ok(not cua_text:find("C-x C-f", 1, true), "CUA tutorial does not use emacs open key")
H.ok(not cua_text:find("C-x C-s", 1, true), "CUA tutorial does not use emacs save key")
H.ok(not cua_text:find("C-x 2", 1, true), "CUA tutorial does not use emacs split key")

-- 5. User rebindings are reflected when the tutorial opens.
bindings.apply("emacs")
keymap.bind(keymap.global, "f6", "open_file")
keymap.bind(keymap.global, "f7", "help_with_tutorial")
commands.run("help_with_tutorial")
local rebind_text = tut:text()
H.ok(rebind_text:find("Open a file with f6", 1, true), "rebound open_file shown as f6")
H.ok(rebind_text:find("Opening the tutorial again with f7", 1, true),
  "rebound help_with_tutorial shown as f7")
keymap.unbind(keymap.global, "f6")
keymap.unbind(keymap.global, "f7")

-- Clean up the tutorial window and buffer so the scratch comes back.
close_tutorial()
if H.buf() ~= buffer.get("*scratch*") then
  local scratch = buffer.get("*scratch*")
  view.current():set_buffer(scratch)
  buffer.set_current(scratch)
end

-- 6. initial_scratch_message changes or disables the text built for a fresh scratch.
local default_scratch = tutorial.scratch_text()
H.ok(type(default_scratch) == "string" and #default_scratch > 0, "default scratch text exists")
for _, key in ipairs { "M-x", "C-x C-f", "C-h t", "M-:", "C-x C-e" } do
  H.ok(default_scratch:find(key, 1, true), "scratch text mentions " .. key)
end
for line in default_scratch:gmatch("[^\n]+") do
  H.ok(line:sub(1, 2) == "--", "scratch text line is a Lua comment: " .. line)
end
H.ok(default_scratch:sub(-1) == "\n", "scratch text ends with a newline")

H.ok(vars.set("initial_scratch_message", "-- custom scratch"), "custom message accepted")
H.eq(tutorial.scratch_text(), "-- custom scratch", "custom message returned")
H.ok(vars.set("initial_scratch_message", false), "false disables the message")
H.eq(tutorial.scratch_text(), nil, "false gives no scratch text")
H.ok(vars.set("initial_scratch_message", ""), "empty string disables the message")
H.eq(tutorial.scratch_text(), nil, "empty string gives no scratch text")
H.ok(vars.set("initial_scratch_message", nil), "nil disables the message")
H.eq(tutorial.scratch_text(), nil, "nil gives no scratch text")
local ok_num, err_num = vars.set("initial_scratch_message", 42)
H.ok(not ok_num, "number is rejected")
H.ok(err_num and err_num:find("string", 1, true), "bad message type reported: " .. tostring(err_num))
H.ok(vars.reset("initial_scratch_message"), "reset restores the default")
H.eq(tutorial.scratch_text(), default_scratch, "default restored")

-- 7. init_scratch leaves batch buffers alone, fills an untouched scratch with Lua mode
--    (clean, so no dirty mark), and skips non-scratch buffers.
local scratch = buffer.get("*scratch*")
view.current():set_buffer(scratch)
buffer.set_current(scratch)
H.eq(tutorial.init_scratch(scratch), false, "headless init_scratch is a no-op")
H.eq(scratch:text(), "", "headless scratch stays empty")

local real_headless = core.sys.headless
core.sys.headless = function() return false end

H.eq(tutorial.init_scratch(scratch), true, "init_scratch fills the startup scratch")
H.eq(scratch:text(), default_scratch, "scratch has the built text")
H.eq(scratch.major_mode, "lua-mode", "scratch is in lua-mode")
H.eq(scratch:is_dirty(), false, "scratch with initial text is not dirty")
H.eq(tutorial.init_scratch(scratch), false, "a non-empty scratch is not touched again")

-- C-x C-e works on Lua typed after the comment lines.
view.current():set_point(scratch:len())
H.type("1 + 2")
H.keys("C-x C-e")
H.eq(echo.last, "3", "C-x C-e evaluates typed Lua in scratch")

-- Disabling the message leaves an empty scratch in lua-mode.
H.set_text("", 0)
H.ok(vars.set("initial_scratch_message", false), "disable message")
H.eq(tutorial.init_scratch(scratch), true, "init_scratch still prepares scratch")
H.eq(scratch:text(), "", "disabled message leaves scratch empty")
H.eq(scratch.major_mode, "lua-mode", "disabled message still sets lua-mode")
H.ok(vars.reset("initial_scratch_message"), "reset message")

-- A file buffer is not a scratch buffer and is left alone.
local file_buf = buffer.new("notes.txt", { path = "/tmp/notes.txt" })
H.eq(tutorial.init_scratch(file_buf), false, "init_scratch skips file buffers")
H.eq(file_buf:text(), "", "file buffer untouched")
H.eq(file_buf.major_mode, nil, "file buffer mode untouched")
buffer.kill(file_buf)

core.sys.headless = real_headless
H.set_text("", 0)
