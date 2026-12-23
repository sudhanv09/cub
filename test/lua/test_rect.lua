-- Rectangles: tabs, short and empty lines, UTF-8, and rectangle mark mode.
local H = dofile("test/lua/helpers.lua")
local buffer = require "buffer"
local decor = require "decor"
local modes = require "modes"
local vars = require "vars"

H.ok(vars.set("ui.tab_width", 4))

-- Byte position of (line, column) counted in characters, from 0.
local function at(line, col)
  local buf = H.buf()
  local pos = buf:line_to_byte(line)
  for _ = 1, col do pos = buf:next_char(pos) end
  return pos
end

-- Sets the text, the mark at (l1, c1) and point at (l2, c2).
local function rect(text, l1, c1, l2, c2)
  H.set_text(text)
  H.view():set_mark(at(l1, c1), true)
  H.view():set_point(at(l2, c2))
end

local source = "abcdef\nab\n\nαβγδε\n\tx\nwxyz\n"

-- kill_rectangle and yank_rectangle: short, empty, UTF-8 lines and a tab across both edges.
rect(source, 0, 1, 5, 3)
H.keys("C-x r k")
H.eq(H.text(), "adef\na\n\nαδε\n  x\nwz\n")
H.eq(H.point(), at(5, 1))
H.set_text("")
H.keys("C-x r y")
H.eq(H.text(), "bc\nb \n  \nβγ\n  \nxy")
H.eq(H.point(), H.buf():len())
H.eq(H.view():raw_mark(), 0)
H.keys("C-/")
H.eq(H.text(), "", "yanking a rectangle is one undo step")

-- Yanking into text pads short lines only up to the column.
rect("abc\nz\n\nq\n", 0, 0, 1, 1)
H.keys("C-x r M-w")
H.eq(H.text(), "abc\nz\n\nq\n", "copying changes nothing")
H.view():set_point(at(2, 0))
H.set_text("1234\n\n", 3)
H.keys("C-x r y")
H.eq(H.text(), "123a4\n   z\n")

-- delete_rectangle: a tab across one edge keeps what lies outside as spaces.
rect("a\tz\nmnop\n", 0, 0, 1, 2)
H.keys("C-x r d")
H.eq(H.text(), "  z\nop\n")
H.keys("C-/")
H.eq(H.text(), "a\tz\nmnop\n")

-- Mixed line endings: stepping from '\r' in a CRLF cluster must not cross the line end.
H.set_text("abc\r\ndefg\nghi\n", 0)
H.view():set_mark(H.buf():at_column(0, 1, 4), true)
H.view():set_point(H.buf():at_column(1, 4, 4))
H.keys("C-x r d")
H.eq(H.text(), "a\r\nd\nghi\n")
H.eq(H.buf():line_count(), 4, "rectangle delete must not merge CRLF lines")

-- open_rectangle leaves lines that end at or before its left edge alone.
rect("abcd\nab\n\nx\ty", 0, 2, 3, 2)
H.eq(H.view():column(at(3, 2)), 4)
H.keys("C-x r o")
H.eq(H.text(), "ab  cd\nab\n\nx     y")
H.eq(H.point(), 2)

-- clear_rectangle writes no trailing blanks.
rect("abcdef\nabc\n\nab\tz\n", 0, 1, 3, 3)
H.keys("C-x r c")
H.eq(H.text(), "a   ef\na\n\na   z\n")

-- string_rectangle pads short lines; point ends after the last string.
rect("aaaa\nb\n\ncccc", 0, 1, 3, 3)
H.keys("C-x r t")
H.type("XY-")
H.keys("enter")
H.eq(H.text(), "aXY-a\nbXY-\n XY-\ncXY-c")
H.eq(H.point(), at(3, 4))
H.keys("C-/")
H.eq(H.text(), "aaaa\nb\n\ncccc")
rect("aaaa\nbbbb", 0, 0, 1, 2)
H.keys("C-x r t")
H.keys("enter")
H.eq(H.text(), "XY-aa\nXY-bb", "empty input repeats the last string")

-- A wide character column: UTF-8 counts one column each.
rect("éééé\nü", 0, 1, 1, 1)
H.view():set_mark(at(0, 3), true)
H.keys("C-x r d")
H.eq(H.text(), "éé\nü")

-- rectangle_number_lines.
rect("a\nbb\n\nc", 0, 0, 3, 0)
H.keys("C-x r S-n")
H.eq(H.text(), "1 a\n2 bb\n3 \n4 c")
H.keys("C-/")
H.eq(H.text(), "a\nbb\n\nc")
rect("a\nbb", 0, 0, 1, 0)
H.keys("C-u C-x r S-n C-a C-k")
H.type("9")
H.keys("enter enter")
H.eq(H.text(), " 9 a\n10 bb")
rect("a\nb", 0, 0, 1, 0)
H.keys("C-u C-x r S-n enter C-a C-k")
H.type("[%03d] ")
H.keys("enter")
H.eq(H.text(), "[001] a\n[002] b")
rect("a\nb", 0, 0, 1, 0)
H.keys("C-u C-x r S-n enter C-a C-k")
H.type("%d %d")
H.keys("enter")
H.eq(H.text(), "a\nb", "a bad format changes nothing")
H.ok(H.echo():find("Bad format"), H.echo())

-- No mark, no rectangle.
local fresh = buffer.new("fresh")
H.view():set_buffer(fresh)
buffer.set_current(fresh)
H.keys("C-x r k")
H.eq(H.echo(), "The mark is not set now")

-- Rectangle mark mode: the column survives short lines and the highlight is the rectangle.
local function highlighted()
  local out = {}
  for _, s in ipairs(decor.spans(H.view(), "rectangle") or {}) do
    out[#out + 1] = H.buf():read(s.start, s.finish - s.start)
  end
  return table.concat(out, "|")
end
H.set_text("abcdef\nx\nabcdef", 1)
H.keys("C-x space C-f C-f C-f C-n C-n")
H.ok(modes.is_minor_enabled(H.buf(), "rectangle_mark_mode"))
H.ok(select(2, H.mode_line()):find("Rect"))
H.eq(highlighted(), "bcd|bcd")
H.eq(H.point(), at(2, 4))
H.keys("C-w")
H.eq(H.text(), "aef\nx\naef")
H.ok(not H.view().mark_active)
H.ok(not modes.is_minor_enabled(H.buf(), "rectangle_mark_mode"), "the mode ends with the mark")
H.eq(highlighted(), "")
-- C-y yanks what C-w killed as a rectangle.
H.view():set_point(at(0, 1))
H.keys("C-y")
H.eq(H.text(), "abcdef\nx   \nabcdef")
H.keys("C-/")
H.eq(H.text(), "aef\nx\naef")

-- M-w copies it; yank_pop takes the older entry back as plain text and returns again.
H.set_text("123\n456", 0)
H.keys("C-space C-f C-f C-f M-w")
H.set_text("abc\ndef", 1)
H.keys("C-x space C-n C-f M-w")
H.eq(H.text(), "abc\ndef")
H.set_text("..\n..", 1)
H.keys("C-y")
H.eq(H.text(), ".b.\n.e.")
H.keys("M-y")
H.eq(H.text(), ".123.\n..")
H.keys("M-y")
while H.text() ~= ".b.\n.e." do H.keys("M-y") end

-- C-y over an active rectangle replaces it.
H.set_text("abc\ndef", 0)
H.keys("C-x space C-n C-f C-y")
H.eq(H.text(), "bbc\neef")

-- DEL deletes the rectangle, typing replaces it, C-t is string_rectangle.
H.set_text("abc\ndef", 1)
H.keys("C-x space C-n C-f backspace")
H.eq(H.text(), "ac\ndf")
H.set_text("abc\ndef", 1)
H.keys("C-x space C-n C-f")
H.type("(")
H.eq(H.text(), "ac\nd(f", "the rectangle goes, then ( is typed at point, not around the region")
H.set_text("abc\ndef", 1)
H.keys("C-x space C-n C-f C-t")
H.type("-")
H.keys("enter")
H.eq(H.text(), "a-c\nd-f")

-- C-g leaves the mode; C-x SPC toggles it keeping the region.
H.set_text("abc\ndef", 0)
H.keys("C-x space C-g")
H.ok(not modes.is_minor_enabled(H.buf(), "rectangle_mark_mode"))
H.keys("C-space C-n C-f C-x space")
H.ok(modes.is_minor_enabled(H.buf(), "rectangle_mark_mode"))
H.keys("C-x space")
H.ok(not modes.is_minor_enabled(H.buf(), "rectangle_mark_mode"))
H.ok(H.view().mark_active)
H.eq(highlighted(), "")
