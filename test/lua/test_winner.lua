local H = dofile("test/lua/helpers.lua")
local ffi = require "ffi"
local core = require "core"
local window = require "window"
local view = require "view"
local buffer = require "buffer"
local commands = require "commands"
local modes = require "modes"
local vars = require "vars"
local tabs = require "tabs"

local function lines(n)
  local t = {}
  for i = 1, n do t[i] = "line " .. i end
  return table.concat(t, "\n")
end

local function names()
  local out = {}
  for _, w in ipairs(window.list()) do out[#out + 1] = w.view.buf.name end
  return table.concat(out, " ")
end

local function sync() H.keys("C-g") end
local function undo() H.keys("C-c left") end
local function redo() H.keys("C-c right") end

local one, two, three = buffer.new("one"), buffer.new("two"), buffer.new("three")
for _, b in ipairs { one, two, three } do
  window.set_buffer(window.current(), b)
  H.set_text(lines(200), 0)
end
window.set_buffer(window.current(), one)
sync()

-- Splitting and resizing make entries; moving point does not.
H.keys("C-x 3")
window.set_buffer(window.list()[2], two)
sync()
H.keys("C-x o")
H.view():set_point(two:line_to_byte(120))
sync()
H.view().scroll_line = 110
sync()
H.eq(names(), "one two", "two windows")
local width = window.list()[1].rect.w
H.keys("C-u")
H.type("5")
H.keys("C-x }")
H.ok(window.list()[1].rect.w ~= width, "resized")
local resized = window.list()[1].rect.w
H.keys("C-x 1")
H.eq(names(), "two", "one window")

-- Undo brings back sizes, buffers, points, scroll and selection; repeating goes further.
undo()
H.eq(names(), "one two", "both windows back")
H.eq(window.list()[1].rect.w, resized, "with their sizes")
H.eq(window.current(), window.list()[2], "selection")
H.eq(H.buf(), two, "current buffer")
H.eq(H.point(), two:line_to_byte(120), "point")
H.eq(H.view().scroll_line, 110, "scroll")
undo()
H.eq(window.list()[1].rect.w, width, "before the resize")
undo()
H.eq(names(), "one one", "before the buffer switch")
undo()
H.eq(names(), "one", "before the split")
undo()
H.ok((H.echo() or ""):find("No further", 1, true), "nothing older")
H.eq(names(), "one", "unchanged")

-- Redo returns to where the undoing started; it needs an undo just before.
redo()
H.eq(names(), "two", "redo")
redo()
H.ok((H.echo() or ""):find("Previous command was not", 1, true), "redo alone is refused")
undo()
H.eq(names(), "one two", "undo again")
H.keys("C-f")
redo()
H.eq(names(), "one two", "another command ends the undo run")
undo()
H.eq(names(), "two", "undoing after it undoes the undo")

-- A killed buffer's windows are dropped, a layout with none left is skipped.
H.keys("C-x 1")
window.set_buffer(window.current(), one)
sync()
H.keys("C-x 2")
window.set_buffer(window.list()[2], three)
sync()
H.keys("C-x 1")
window.set_buffer(window.current(), two)
sync()
buffer.kill(three)
sync()
undo()
H.eq(names(), "one", "the window of the killed buffer is gone")

-- Lists that come and go leave no entry.
H.keys("C-x 1")
window.set_buffer(window.current(), one)
sync()
H.keys("C-x 3")
H.keys("C-x b tab tab")
H.ok(H.completions(), "list shown")
H.keys("C-g C-g")
H.eq(H.completions(), nil, "list gone")
H.eq(names(), "one one", "layout as before")
undo()
H.eq(names(), "one", "the split is the last entry")
redo()

local delay = vars.get("which_key_delay")
vars.set("which_key_delay", 0)
H.keys("C-x")
local ev = ffi.new("CubEvent")
ev.kind = core.EV.TIMER
ev.time_ms = core.sys.now() + 10
H.dispatch(ev)
H.ok(buffer.get("*which-key*"), "which-key shown")
H.keys("C-g")
vars.set("which_key_delay", delay)
undo()
H.eq(names(), "one", "which-key made no entry")
redo()

-- A drag with the left button makes one entry.
local function mouse(kind)
  local e = ffi.new("CubEvent")
  e.kind, e.button, e.x, e.y = kind, 1, 0, 0
  e.time_ms = core.sys.now()
  H.dispatch(e)
end
local root = window.list()[1].parent
local before = window.list()[1].rect.w
mouse(core.EV.MOUSE_DOWN)
for _, ratio in ipairs { 0.4, 0.3, 0.25 } do
  window.set_ratio(root, ratio)
  sync()
end
mouse(core.EV.MOUSE_UP)
local dragged = window.list()[1].rect.w
H.ok(dragged < before, "dragged")
undo()
H.eq(window.list()[1].rect.w, before, "one undo returns to before the drag")
redo()
H.eq(window.list()[1].rect.w, dragged, "redo")

-- Each tab has its own history.
H.keys("C-x t 2")
H.eq(#window.list(), 1, "new tab")
H.keys("C-x 2")
window.set_buffer(window.current(), two)
sync()
H.keys("C-x t o")
H.eq(#window.list(), 2, "tab 1")
undo()
H.eq(window.list()[1].rect.w, before, "tab 1 undoes its own change")
H.keys("C-x t o")
H.eq(names(), "two one", "tab 2 untouched")
undo()
H.eq(names(), "one one", "tab 2 history")
undo()
H.eq(names(), "one", "down to its first layout")
undo()
H.eq(names(), "one", "and no further")
H.keys("C-x t 1")

-- Undo while a minibuffer is open, with its list up.
H.keys("C-x 1")
sync()
H.keys("C-x 3")
H.keys("C-x b tab tab")
undo()
H.ok(H.completions(), "the list stays with the prompt")
H.eq(#window.list(), 1, "split undone")
H.keys("C-g")
H.eq(H.completions(), nil, "list closed with the prompt")
H.eq(H.minibuffer(), nil, "prompt closed")
H.eq(H.buf(), window.current().view.buf, "current buffer is the window's")

-- The history is bounded.
H.keys("C-x 3")
for i = 1, 230 do
  window.set_buffer(window.current(), i % 2 == 0 and one or two)
  sync()
end
local steps = 0
repeat
  undo()
  steps = steps + 1
until (H.echo() or ""):find("No further", 1, true) or steps > 300
H.eq(steps - 1, 199, "at most 200 layouts, one of them on screen")
H.keys("C-f")

-- winner_mode off records nothing.
commands.run("winner_mode")
H.keys("C-x 1")
undo()
H.eq(#window.list(), 1, "disabled")
H.ok(not modes.is_minor_enabled(nil, "winner_mode"), "off")
commands.run("winner_mode")
H.keys("C-g")
H.keys("C-x 3")
undo()
H.eq(#window.list(), 1, "records again")

window.delete_others(window.current())
H.eq(tabs.count(), 1, "one tab left")
H.ok(view.current() == window.current().view, "current view")
buffer.kill(one)
buffer.kill(two)
