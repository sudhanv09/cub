-- Tests for which_key: delayed *which-key* list, active maps, nested prefixes, hiding
-- on keys/C-g/mouse, exact window restoration, minibuffer support, and disabling.
local H = dofile("test/lua/helpers.lua")
jit.off()

local core = require "core"
local ffi = core.ffi
local buffer = require "buffer"
local view = require "view"
local window = require "window"
local keymap = require "keymap"
local modes = require "modes"
local timer = require "timer"
local vars = require "vars"
local commands = require "commands"
local echo = require "echo"
local which_key = require "which_key"

local function which_buf() return buffer.get("*which-key*") end

local function show_now()
  timer.fire(core.sys.now() + 2000)
end

-- Variable defaults and validation.
H.eq(vars.get("which_key_delay"), 1.0, "which_key_delay default 1.0")
H.ok(not vars.set("which_key_delay", "x"), "which_key_delay rejects a string")
H.ok(not vars.set("which_key_delay", -1), "which_key_delay rejects a negative number")
H.eq(vars.get("which_key_delay"), 1.0, "invalid assignment kept the old delay")
H.ok(vars.set("which_key_delay", false), "which_key_delay accepts false")
H.ok(vars.set("which_key_delay", 1.0), "restore the default delay")

-- 1. Show after delay, restore windows/point/scroll exactly, hide on C-g.
do
  local lines = {}
  for i = 1, 200 do lines[i] = "line " .. i end
  H.set_text(table.concat(lines, "\n"), 0)
  local v = view.current()
  local pos = v.buf:line_to_byte(50) + 4
  v:set_point(pos)
  v.scroll_line, v.scroll_x, v.follow = 47, 3, false

  local wins_before = #window.list()
  local cur_win = window.current()
  local cur_view = view.current()
  local cur_buf = buffer.current()
  H.ok(wins_before >= 1, "at least one window")

  local t0 = core.sys.now()
  H.keys("C-x")
  H.eq(keymap.pending(), "C-x", "C-x is pending")
  H.ok(timer.pending() >= 1, "which-key armed a timer")
  H.eq(which_buf(), nil, "not shown immediately")
  timer.fire(t0 + 500)
  H.eq(which_buf(), nil, "not shown before the delay elapses")
  show_now()

  local wb = which_buf()
  H.ok(wb ~= nil, "which-key shown after the delay")
  H.eq(#window.list(), wins_before + 1, "which-key opened a split window")
  H.eq(window.current(), cur_win, "selected window unchanged")
  H.eq(view.current(), cur_view, "current view unchanged")
  H.eq(buffer.current(), cur_buf, "current buffer unchanged")
  H.eq(v:point(), pos, "original point unchanged while shown")
  H.eq(v.scroll_line, 47, "original scroll_line unchanged while shown")
  H.eq(wb.special, true, "*which-key* is special")
  H.eq(wb.read_only, true, "*which-key* is read-only")
  local txt = wb:text()
  H.ok(txt:find("C-f ", 1, true), "child key shown")
  H.ok(txt:find("open_file", 1, true), "child command name shown")
  H.ok(txt:find("4%s+%+%d+ keys"), "nested prefix shown as one entry")

  H.keys("C-g")
  H.eq(which_buf(), nil, "C-g hides which-key")
  H.eq(#window.list(), wins_before, "split window removed")
  H.eq(window.current(), cur_win, "selected window restored")
  H.eq(view.current(), cur_view, "current view restored")
  H.eq(buffer.current(), cur_buf, "current buffer restored")
  H.eq(v:point(), pos, "point restored exactly")
  H.eq(v.scroll_line, 47, "scroll_line restored exactly")
  H.eq(v.scroll_x, 3, "scroll_x restored exactly")
  H.eq(v.follow, false, "follow restored exactly")
  H.eq(keymap.pending(), nil, "C-g cleared the prefix")
  H.eq(echo.last, "Quit", "C-g echoed Quit")
  H.eq(timer.pending(), 0, "timer gone after hide")
end

-- 2. Nested prefix C-x 4 shows its own children.
do
  H.keys("C-x 4")
  H.eq(keymap.pending(), "C-x 4", "C-x 4 pending")
  show_now()
  local wb = which_buf()
  H.ok(wb ~= nil, "which-key shown for C-x 4")
  local txt = wb:text()
  H.ok(txt:find("f%s+find_file_other_window"), "C-x 4 f listed")
  H.ok(txt:find("find_file_other_window", 1, true), "find_file_other_window listed")
  H.ok(txt:find("switch_to_buffer_other_window", 1, true), "switch_to_buffer_other_window listed")
  H.ok(txt:find("dired_other_window", 1, true), "dired_other_window listed")
  H.ok(not txt:find("open_file", 1, true), "C-x children are not shown for C-x 4")
  H.keys("C-g")
  H.eq(which_buf(), nil, "C-g hides C-x 4 list")
end

-- 3. A key hides the list and is still handled (never swallowed).
do
  local ran = 0
  commands.define("zz_which_key_cmd", function() ran = ran + 1 end, "Which-key test command")
  keymap.bind(keymap.global, "C-x 9", "zz_which_key_cmd")

  H.keys("C-x")
  show_now()
  H.ok(which_buf() ~= nil, "which-key shown before the key")
  H.keys("9")
  H.eq(which_buf(), nil, "next key hides which-key")
  H.eq(ran, 1, "the key ran its command")
  H.eq(keymap.pending(), nil, "prefix completed")

  keymap.unbind(keymap.global, "C-x 9")
end

-- 4. All active maps: overlay, global, mode and preset bindings are listed together.
do
  local ran = 0
  commands.define("zz_which_map_cmd", function() ran = ran + 1 end, "Which-key map command")
  keymap.bind(keymap.global, "C-x 9", "zz_which_map_cmd")
  local overlay = keymap.new()
  overlay.name = "zz-overlay"
  keymap.bind(overlay, "C-x 8 q", "zz_which_map_cmd")
  keymap.push(overlay)
  local mmap = keymap.new()
  keymap.bind(mmap, "C-x m", "zz_which_map_cmd")
  modes.define_major("zz-which-mode", { label = "ZWK", keymap = mmap, doc = "Which-key test mode." })
  local buf = buffer.current()
  modes.set_major(buf, "zz-which-mode")

  H.keys("C-x")
  show_now()
  local txt = which_buf():text()
  H.ok(txt:find("8 q", 1, true) and txt:find("zz_which_map_cmd", 1, true),
    "overlay map binding listed")
  H.ok(txt:find("m ", 1, true), "major mode map binding listed")
  H.ok(txt:find("9 ", 1, true), "global map binding listed")
  H.ok(txt:find("C-f ", 1, true), "preset binding listed")
  H.keys("C-g")
  H.eq(which_buf(), nil, "list hidden")

  keymap.pop(overlay)
  keymap.unbind(keymap.global, "C-x 9")
  modes.set_major(buf, "fundamental-mode")
end

-- 5. A mouse click hides the list.
do
  window.layout()
  H.keys("C-x")
  show_now()
  H.ok(which_buf() ~= nil, "which-key shown before click")
  local r = window.current().rect
  local ev = ffi.new("CubEvent")
  ev.kind = core.EV.MOUSE_DOWN
  ev.x = r.x + 5
  ev.y = r.y + 5
  ev.button = 1
  ev.mods = 0
  ev.time_ms = core.sys.now()
  H.dispatch(ev)
  H.eq(which_buf(), nil, "mouse click hides which-key")
  local up = ffi.new("CubEvent")
  up.kind = core.EV.MOUSE_UP
  up.x = ev.x
  up.y = ev.y
  up.button = 1
  up.mods = 0
  up.time_ms = core.sys.now()
  H.dispatch(up)
  H.keys("C-g")
end

-- 6. Works while a minibuffer is open without stealing its focus.
do
  local got
  commands.define("zz_which_prompt", function()
    got = require("prompt").read("Which prompt")
  end, "Prompt for the which-key minibuffer test")
  commands.run("zz_which_prompt")
  H.eq(H.minibuffer(), "Which prompt: ", "minibuffer open")
  H.keys("C-x")
  H.eq(keymap.pending(), "C-x", "prefix pending inside minibuffer")
  show_now()
  H.ok(which_buf() ~= nil, "which-key shown while minibuffer is open")
  H.eq(H.minibuffer(), "Which prompt: ", "minibuffer still active")
  H.eq(buffer.current().name:sub(1, 1), " ", "minibuffer buffer still current")
  H.ok(buffer.current().name:find("Minibuf", 1, true), "minibuffer buffer is current")
  H.ok(which_buf():text():find("open_file", 1, true), "global bindings listed while prompting")
  H.keys("C-g")
  H.eq(which_buf(), nil, "C-g hides the list")
  H.eq(H.minibuffer(), "Which prompt: ", "first C-g only cancelled the prefix")
  H.keys("C-g")
  H.eq(H.minibuffer(), nil, "second C-g cancelled the prompt")
  H.eq(got, nil, "prompt returned nil")
end

-- 7. which_key_delay = false disables the list.
do
  H.eq(timer.pending(), 0, "no pending timer before disable test")
  H.ok(vars.set("which_key_delay", false), "disable which-key")
  H.keys("C-x")
  H.eq(keymap.pending(), "C-x", "prefix still pending")
  H.eq(timer.pending(), 0, "no timer armed when disabled")
  timer.fire(core.sys.now() + 10000)
  H.eq(which_buf(), nil, "no list when disabled")
  H.keys("C-g")
  H.ok(vars.set("which_key_delay", 1.0), "restore delay")
end
