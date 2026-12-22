local H = dofile("test/lua/helpers.lua")
local core = require "core"
local window = require "window"
local view = require "view"
local buffer = require "buffer"
local commands = require "commands"
local config = require "config"
local header_line = require "header_line"
local tabs = require "tabs"

local m = core.ui.metrics()
local FH = m.fb_h - m.echo_h

local function lines(n)
  local t = {}
  for i = 1, n do t[i] = "line " .. i end
  return table.concat(t, "\n")
end

local function sync() H.keys("C-g") end

local a, b = buffer.new("a"), buffer.new("b")
for _, buf in ipairs { b, a } do
  window.set_buffer(window.current(), buf)
  H.set_text(lines(300), 0)
end
sync()
local win = window.current()
local visible = win.view:visible_lines()

-- Setting a header takes a line from the text of the windows showing the buffer.
header_line.set(a, "Title\tof a")
H.eq(header_line.text(a), "Title of a", "control characters are spaces")
H.ok(win.header, "header views")
H.eq(win.rect.h, FH, "the window keeps its size")
H.eq(win.view:visible_lines(), visible - 1, "one line fewer at once")
sync()
H.eq(header_line.line(a):text(), "Title of a\n", "drawn line")
H.eq(#window.list(), 1, "no window of its own")
H.ok(view.current() == win.view and H.buf() == a, "never current")

-- Point stays visible above the mode line.
H.keys("M->")
H.ok(a:byte_to_line(H.point()) < win.view.scroll_line + win.view:visible_lines(), "point visible")
H.keys("M-<")

-- Every window showing the buffer has it; others do not.
H.keys("C-x 3")
local other = window.list()[2]
H.ok(other.header, "a split copies the header")
window.set_buffer(other, b)
H.eq(other.header, nil, "gone with another buffer")
H.eq(other.view:visible_lines(), visible, "full height again")
other.view:set_buffer(a) -- not through window: picked up by the next sync
sync()
H.ok(other.header, "back")
H.eq(win.view:visible_lines(), visible - 1, "both windows")

-- A function source is read on every sync; spans are clipped to the text.
local n, spans = 0, { { start = 0, finish = 999, face = "error" } }
header_line.set(a, function(buf)
  H.eq(buf, a, "called with the buffer")
  return "count " .. n, spans
end)
H.eq(header_line.text(a), "count 0", "read on set")
n = 1
sync()
H.eq(header_line.text(a), "count 1", "read on sync")
H.eq(header_line.line(a):text(), "count 1\n", "and drawn")
header_line.set(a, function() error("boom") end)
sync()
H.ok(header_line.text(a):find("boom", 1, true), "an error is shown in the line")
H.ok(not pcall(header_line.set, a, 3), "only strings and functions")

-- Removing restores the text height.
header_line.set(a, nil)
H.eq(win.header, nil, "removed")
H.eq(other.header, nil, "from both")
H.eq(win.view:visible_lines(), visible, "height back")
H.eq(header_line.text(a), nil, "no text")

-- Sizes and minimum sizes count it.
H.keys("C-x 1")
header_line.set(a, "h")
local two = 2 * m.line_h + m.mode_h
local function fill_splits()
  local count = 0
  while count < 40 and pcall(window.split, "below") do count = count + 1 end
  sync()
  return count
end
fill_splits()
for _, w in ipairs(window.list()) do
  H.ok(w.rect.h >= two + m.line_h, "a window keeps header, two lines and mode line")
end
H.keys("C-x 1")
for _ = 1, 40 do H.keys("C-x }") end
H.keys("C-x 2")
local upper = window.current()
for _ = 1, 40 do
  local ok = pcall(window.enlarge, -1)
  if not ok then break end
end
sync()
H.eq(upper.rect.h, two + m.line_h, "shrunk to the minimum with its header")
H.eq(upper.view:visible_lines() >= 1, true, "still shows text")
H.keys("C-x 1")
local short = buffer.new("short")
window.set_buffer(window.current(), short)
header_line.set(short, "s")
H.keys("C-x 2 C-x -")
H.eq(window.current().rect.h, two + m.line_h, "shrink to fit counts it")
H.keys("C-x 1")
header_line.set(short, nil)

-- A tiny frame.
local px = config.font_px
window.set_buffer(window.current(), a)
H.keys("C-x 2 C-x 3")
config.font_px = 96
H.ok(config.apply(), "huge font")
window.layout()
sync()
for _, w in ipairs(window.list()) do H.ok(w.rect.h >= 0, "no negative size") end
config.font_px = px
H.ok(config.apply(), "font restored")
window.layout()
H.keys("C-x 1")

-- Hidden tabs hold no header views and get them again when shown.
H.keys("C-x t 2")
window.set_buffer(window.current(), b)
sync()
H.eq(window.current().header, nil, "tab 2 shows b")
H.eq(window.all()[2].header, nil, "tab 1 released its header views")
header_line.set(a, "changed while hidden")
H.keys("C-x t o")
H.ok(window.current().header, "header back")
H.eq(header_line.text(a), "changed while hidden", "new text")
H.keys("C-x t o")
header_line.set(a, nil)
H.keys("C-x t o")
H.eq(window.current().header, nil, "removed while hidden")
H.keys("C-x t 1")
H.eq(tabs.count(), 1, "one tab")

-- A killed buffer takes its header line with it.
header_line.set(a, "bye")
local line = header_line.line(a)
buffer.kill(a)
sync()
H.eq(line.alive, false, "hidden buffer killed")
H.eq(header_line.text(a), nil, "forgotten")
H.eq(window.current().header, nil, "views released")

-- *Buffer List* keeps its column titles in the header line.
commands.run("list_buffers")
sync()
local menu = buffer.current()
H.ok(header_line.text(menu):match("^DMR  Buffer%s+Size  Mode%s+Path$"), "column titles")
H.ok(window.current().header, "shown")
H.ok(not menu:line_text(0):find("DMR", 1, true), "not in the text")
H.eq(menu._menu_entries[menu:byte_to_line(H.point())].alive, true, "point starts on a buffer")
H.eq(menu:byte_to_line(H.point()), 0, "the first one")
H.ok(header_line.hscroll(menu), "titles scroll with their columns")
H.keys("q")
H.keys("C-x 1")

-- Dired names the directory; the listing is as before.
local dir = os.tmpname()
os.remove(dir)
assert(os.execute("mkdir -p " .. dir .. "/sub") == 0)
local dbuf = assert(require("dired").open(dir))
window.set_buffer(window.current(), dbuf)
sync()
H.eq(header_line.text(dbuf), dbuf.dired.dir, "directory in the header line")
H.ok(dbuf:line_text(0):find(dir:match("[^/]+$"), 1, true), "and still in the text")
H.ok(not header_line.hscroll(dbuf), "a path stays put")
local ffi = require "ffi"
pcall(ffi.cdef, "int setenv(const char *name, const char *value, int overwrite);")
local home = os.getenv("HOME")
ffi.C.setenv("HOME", dbuf.dired.dir:match("^(.*)/"), 1)
dbuf.dired.header_dir = nil
sync()
H.eq(header_line.text(dbuf), "~/" .. dir:match("[^/]+$"), "home written ~")
ffi.C.setenv("HOME", home, 1)
buffer.kill(dbuf)
buffer.kill(b)
buffer.kill(short)
os.execute("rm -rf " .. dir)
sync()
H.eq(window.current().header, nil, "no header left")
