-- search_lines, search_lines_all, and the preview of switch_to_buffer and goto_line.
jit.off()
local H = dofile("test/lua/helpers.lua")
local buffer = require "buffer"
local fold = require "fold"
local narrow = require "narrow"
local window = require "window"

local own = H.buf()
local v = H.view()
local function shown() return window.current().view end

local lines = {}
for i = 1, 200 do lines[i] = "line " .. i end
lines[10], lines[20], lines[150] = "\tsame needle", "\tsame needle", "needle first"
lines[30] = ""
local text = table.concat(lines, "\n")
local function at(line) return own:line_to_byte(line - 1) end

-- Cancel: nothing of the window's own view changes, folds and scroll included.
H.set_text(text, 0)
v:set_point(at(100))
v:set_mark(at(90), true)
fold.close(v, 119, 124)
v.scroll_line, v.scroll_x, v.follow = 95, 0, false
H.keys("M-s l")
H.eq(shown():point(), at(100), "starts at the current line")
H.type("needle")
H.eq(H.completions(), "needle first\n same needle\n same needle", "order: from the current line on, then from the top")
H.eq(shown():point(), at(150), "shows the first match")
H.keys("C-g")
H.ok(shown() == v and H.view() == v, "own view is back")
H.eq(v:point(), at(100), "point kept")
H.eq(v:mark(), at(90), "mark kept")
H.eq(v.scroll_line, 95, "scroll kept")
H.eq(v.follow, false, "follow kept")
H.eq(#fold.ranges(v), 1, "fold kept")
fold.open_all(v)
v:deactivate_mark()

-- Lines with the same text are different places.
v:set_point(0)
H.keys("M-s l")
H.type("same")
H.eq(shown():point(), at(10) + 1, "first of two equal lines")
H.keys("down")
H.eq(shown():point(), at(20) + 1, "second of two equal lines")
H.keys("enter")
H.eq(v:point(), at(20) + 1, "Enter goes to the second")
H.eq(v:raw_mark(), 0, "mark at the old point")

-- History keeps the query, not the line.
H.keys("M-s l M-p")
H.eq(H.minibuffer(), "search lines: same", "history")
-- The typed text itself, or no match, goes nowhere.
H.keys("M-enter")
H.eq(v:point(), at(20) + 1, "typed text goes nowhere")
H.keys("M-s l")
H.type("nothing like this")
H.ok(shown() == v, "no match shows the own view")
H.keys("enter")
H.eq(v:point(), at(20) + 1, "no match goes nowhere")

-- A narrowed buffer offers only its visible part.
narrow.narrow(own, at(5), at(8))
H.keys("M-s l")
H.type("line")
H.eq(H.completions(), "line 5\nline 6\nline 7", "narrowed")
H.keys("C-g")
narrow.widen(own)

-- Another buffer: previewed without switching, then entered.
local other = buffer.new("other.txt")
require("edit").insert(other, 0, "alpha\nbeta zebra\n\255bad zebra", { undo = false })
buffer.set_current(own)
v:set_point(at(3))
require("commands").run("search_lines_all")
H.type("zebra")
H.ok(shown().buf == other, "other buffer shown")
H.eq(shown():point(), 11, "at the match")
H.keys("down")
H.eq(shown():point(), 22, "line with invalid UTF-8")
H.keys("C-g")
H.ok(H.buf() == own and shown() == v and v.buf == own, "cancel stays")
H.eq(v:point(), at(3), "point kept across buffers")
H.ok(buffer.list()[1] == own, "still the most recent buffer")
require("commands").run("search_lines_all")
H.type("zebra")
H.keys("enter")
H.ok(H.buf() == other and v.buf == other, "Enter switches")
H.eq(v:point(), 11, "and goes to the match")

-- switch_to_buffer
H.keys("C-x b")
H.type(own.name)
H.ok(shown().buf == own, "buffer previewed")
H.keys("C-g")
H.ok(H.buf() == other and shown() == v and v.buf == other, "buffer preview cancelled")
H.keys("C-x b")
H.type(own.name)
H.keys("enter")
H.ok(H.buf() == own and shown() == v, "buffer switched")
H.eq(v:point(), at(3), "point of the buffer kept")

-- goto_line
H.keys("M-g g")
H.type("120")
H.eq(shown():point(), at(120), "line previewed")
H.eq(v:point(), at(3), "own point untouched")
H.keys("backspace backspace backspace")
H.ok(shown() == v, "no number shows the own view")
H.type("77")
H.keys("enter")
H.eq(v:point(), at(77), "goes to the line")

-- The window layout changes under an open preview.
local commands = require "commands"
for _, change in ipairs({
  function() window.split("below") end,
  function() window.delete_others() end,
  function() commands.run("tab_new") end,
}) do
  v = H.view()
  local p = v:point()
  H.keys("M-g g")
  H.type("150")
  H.ok(shown() ~= v, "previewing")
  change()
  H.keys("C-g")
  H.eq(H.minibuffer(), nil, "prompt closes")
  H.eq(v:point(), p, "point kept")
  H.ok(H.view() == shown(), "current view is the window's")
end

-- The window's own buffer is killed while another one is previewed in its place.
do
  local doomed = buffer.new("doomed.txt")
  local peeked = buffer.new("peeked.txt")
  window.current().view:set_buffer(doomed)
  window.select(window.current())
  H.keys("C-x b")
  H.type("peeked.txt")
  H.eq(shown().buf, peeked, "previewing")
  buffer.kill(doomed)
  H.keys("C-g")
  H.ok(shown().buf.alive, "no dead buffer in the window")
  window.current().view:set_buffer(own)
  window.select(window.current())
  buffer.kill(peeked)
end

-- Long runs of blank lines are passed once, not once per line.
do
  H.set_text("first\n" .. string.rep("\n", 40000) .. "last", 0)
  local t = os.clock()
  H.keys("M-s l")
  H.ok(os.clock() - t < 0.5, "M-s l took " .. (os.clock() - t))
  H.eq(H.completions(), "first\nlast")
  H.keys("C-g")
end

-- Empty buffer
H.set_text("", 0)
H.keys("M-s l")
H.eq(H.minibuffer(), nil, "no prompt without lines")
print("ok")
