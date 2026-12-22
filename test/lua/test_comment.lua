-- cmd.comment: comment_dwim, comment_line.
local H = dofile("test/lua/helpers.lua")
jit.off()
local modes = require "modes"

modes.set_major(H.buf(), "lua-mode")

local pad = string.rep(" ", 29) -- "abc" plus this reaches comment_column

-- Region: comments at the common indentation, skips blank lines, and toggles back.
local code = "  if x then\n\n    y = 1\n  end\n"
H.set_text(code, 0)
H.keys("C-x h M-;")
H.eq(H.text(), "  -- if x then\n\n  --   y = 1\n  -- end\n", "comment region")
H.eq(H.selection(), nil, "region gone")
H.keys("C-x h M-;")
H.eq(H.text(), code, "round trip")
H.keys("C-/")
H.eq(H.text(), "  -- if x then\n\n  --   y = 1\n  -- end\n", "one undo step")
-- A region that is only partly commented gets commented again.
H.set_text("-- a\nb", 0)
H.keys("C-x h M-;")
H.eq(H.text(), "-- -- a\n-- b", "mixed region")
H.keys("C-x h M-;")
H.eq(H.text(), "-- a\nb", "mixed round trip")
-- A selection ending at a line start leaves that line alone.
H.set_text("a\nb\n", 0)
H.keys("C-space C-n M-;")
H.eq(H.text(), "-- a\nb\n", "line boundary")
-- Repeated comment characters belong to the opener.
H.set_text("--- doc\n--x", 0)
H.keys("C-x h M-;")
H.eq(H.text(), "doc\nx", "uncomment without space and with ---")

-- A blank line gets a comment start.
H.set_text("a\n\nb", 2)
H.keys("M-;")
H.eq(H.text(), "a\n-- \nb", "empty line")
H.eq(H.point(), 5, "after the comment start")
H.set_text("  ", 2)
H.keys("M-;")
H.eq(H.text(), "  -- ", "indented blank line")

-- Code gets an end-of-line comment at comment_column; an existing one is jumped to.
H.set_text("abc  ", 1)
H.keys("M-;")
H.eq(H.text(), "abc" .. pad .. "-- ", "added")
H.eq(H.point(), #H.text(), "point in comment")
H.keys("C-a M-;")
H.eq(H.text(), "abc" .. pad .. "-- ", "not added twice")
H.eq(H.point(), #H.text(), "jumped")
H.set_text(string.rep("é", 40), 0)
H.keys("M-;")
H.eq(H.text(), string.rep("é", 40) .. " -- ", "long line gets one space")
H.set_text('s = "a -- b" .. c', 0)
H.keys("M-;")
H.eq(H.text(), 's = "a -- b" .. c' .. string.rep(" ", 15) .. "-- ", "-- inside a string")
H.set_text("x = 1 --old", 0)
H.keys("M-;")
H.eq(H.point(), 8, "comment without space")

-- comment_line toggles the line and moves to the next one.
H.set_text("  a\n  b\n  c", 3)
H.keys("C-x C-;")
H.eq(H.text(), "  -- a\n  b\n  c", "comment line")
H.eq(H.point(), 9, "next line's indentation")
H.keys("C-p C-x C-;")
H.eq(H.text(), "  a\n  b\n  c", "uncomment line")
H.set_text("a\nb\nc", 0)
H.keys("C-u")
H.type("2")
H.keys("C-x C-;")
H.eq(H.text(), "-- a\n-- b\nc", "two lines")
H.eq(H.point(), 10, "after them")
H.set_text("a\n\nb", 2)
H.keys("C-x C-;")
H.eq(H.text(), "a\n\nb", "blank line")
H.eq(H.point(), 3, "moves on")

modes.set_major(H.buf(), "c3-mode")
H.set_text("int x;\n  x = 1;", 0)
H.keys("C-x h M-;")
H.eq(H.text(), "// int x;\n//   x = 1;", "c3")
H.keys("C-x h M-;")
H.eq(H.text(), "int x;\n  x = 1;", "c3 round trip")

-- Modes with a comment end wrap each line.
modes.define_major("block-mode", { comment_start = "/*", comment_end = "*/" })
modes.set_major(H.buf(), "block-mode")
H.set_text("a\n  b", 0)
H.keys("C-x h M-;")
H.eq(H.text(), "/* a */\n/*   b */", "block comments")
H.keys("C-x h M-;")
H.eq(H.text(), "a\n  b", "block round trip")
H.set_text("", 0)
H.keys("M-;")
H.eq(H.text(), "/*  */", "empty block comment")
H.eq(H.point(), 3, "between")

-- No comment syntax: a message, nothing changes.
modes.set_major(H.buf(), "text-mode")
H.set_text("abc", 1)
H.keys("M-;")
H.eq(H.text(), "abc", "unchanged")
H.eq(H.echo(), "No comment syntax in text-mode", "message")
H.keys("C-x C-;")
H.eq(H.text(), "abc", "unchanged by comment_line")
H.eq(H.point(), 1, "point stays")

modes.set_major(H.buf(), "lua-mode")
H.set_text("a", 0)
H.buf().read_only = true
H.keys("M-;")
H.eq(H.text(), "a", "read-only")
H.buf().read_only = false
