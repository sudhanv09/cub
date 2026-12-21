-- cmd.indent: auto-indent, Tab / S-Tab, save hooks.
local H = dofile("test/lua/helpers.lua")
require("bindings").apply("cua")
jit.off()
local config = require "config"
local undo = require "undo"

local function sel()
  local s, e = H.selection()
  return s and (s .. "-" .. e) or "none"
end

-- Defaults.
H.eq(config.trim_trailing_whitespace, false, "trim off by default")
H.eq(config.ensure_final_newline, false, "final newline off by default")

-- Auto-indent: spaces, tabs, mixed, none.
H.set_text("    foo", 7)
H.keys("enter")
H.eq(H.text(), "    foo\n    ", "copies spaces")
H.eq(H.point(), 12, "point after indent")
H.set_text("\t\tfoo", 5)
H.keys("enter")
H.eq(H.text(), "\t\tfoo\n\t\t", "copies tabs")
H.set_text("foo", 3)
H.keys("enter")
H.eq(H.text(), "foo\n", "no indent")
H.set_text("  \tx", 4)
H.keys("enter")
H.eq(H.text(), "  \tx\n  \t", "mixed")
-- Point inside the indentation copies only what is before it.
H.set_text("    foo", 2)
H.keys("enter")
H.eq(H.text(), "  \n  " .. "  foo", "split inside indent")
H.eq(H.point(), 5, "point inside split")
-- Replaces a selection.
H.set_text("  ab cd", 0)
H.keys("right right right S-right S-right")
H.keys("enter")
H.eq(H.text(), "  a\n  cd", "selection replaced")
-- One undo step.
H.keys("C-z")
H.eq(H.text(), "  ab cd", "undo enter")

-- Tab with spaces at various columns (width 2).
H.set_text("", 0)
H.keys("tab")
H.eq(H.text(), "  ", "col 0")
H.keys("tab")
H.eq(H.text(), "    ", "col 2")
H.set_text("a", 1)
H.keys("tab")
H.eq(H.text(), "a ", "col 1 -> 2")
H.set_text("abc", 3)
H.keys("tab")
H.eq(H.text(), "abc ", "col 3 -> 4")
-- UTF-8 columns count characters.
H.set_text("é", 2)
H.keys("tab")
H.eq(H.text(), "é ", "utf-8 column")
-- Second line column.
H.set_text("xx\nabc", 6)
H.keys("tab")
H.eq(H.text(), "xx\nabc ", "second line")
config.indent_width = 4
H.set_text("ab", 2)
H.keys("tab")
H.eq(H.text(), "ab  ", "width 4")
config.indent_width = 2

-- Tab with tabs.
config.indent_with_tabs = true
H.set_text("ab", 1)
H.keys("tab")
H.eq(H.text(), "a\tb", "tab char")
H.eq(H.point(), 2, "point after tab")
config.indent_with_tabs = false

-- Selection indent: both directions, selection kept over the same text.
H.set_text("one\ntwo\n\nfour", 1)
H.keys("S-down S-down S-down")
H.eq(sel(), "1-10", "pre selection")
H.keys("tab")
H.eq(H.text(), "  one\n  two\n\n  four", "four lines touched, empty skipped")
H.eq(sel(), "3-16", "selection kept (forward)")
H.eq(H.point(), 16, "point end")
H.keys("C-z")
H.eq(H.text(), "one\ntwo\n\nfour", "one undo step")
-- Backward.
H.set_text("one\ntwo\nthree", 10)
H.keys("S-up S-up")
H.eq(sel(), "2-10", "backward selection")
H.keys("tab")
H.eq(H.text(), "  one\n  two\n  three", "backward indent")
H.eq(H.view():mark(), 16, "mark shifted")
H.eq(H.point(), 4, "point is start")
-- Selection ending at a line start does not touch that line.
H.set_text("a\nb\nc", 0)
H.keys("S-down S-down")
H.keys("tab")
H.eq(H.text(), "  a\n  b\nc", "end at line start excluded")
H.eq(sel(), "2-8", "selection kept")
-- Selection from line start.
H.set_text("ab\ncd", 0)
H.keys("S-right S-right")
H.keys("tab")
H.eq(H.text(), "  ab\ncd", "from line start")
H.eq(sel(), "2-4", "start shifted")
-- With tabs.
config.indent_with_tabs = true
H.set_text("a\nb", 0)
H.keys("C-a")
H.keys("tab")
H.eq(H.text(), "\ta\n\tb", "tab indent lines")
config.indent_with_tabs = false

-- Dedent.
H.set_text("    foo", 6)
H.keys("S-tab")
H.eq(H.text(), "  foo", "one unit")
H.eq(H.point(), 4, "point follows")
H.keys("S-tab")
H.eq(H.text(), "foo", "to zero")
H.keys("S-tab")
H.eq(H.text(), "foo", "nothing to remove")
H.set_text(" foo", 4)
H.keys("S-tab")
H.eq(H.text(), "foo", "partial indent")
H.eq(H.point(), 3, "point after partial dedent")
H.set_text("\t\tfoo", 3)
H.keys("S-tab")
H.eq(H.text(), "\tfoo", "tab is one unit")
H.set_text("\t  x", 0)
H.keys("S-tab")
H.eq(H.text(), "  x", "tab first")
H.set_text("  a\n    b\nc", 0)
H.keys("C-a S-tab")
H.eq(H.text(), "a\n  b\nc", "selected lines")
H.eq(sel(), "0-7", "selection after dedent")
H.keys("C-z")
H.eq(H.text(), "  a\n    b\nc", "dedent undone in one step")
-- Backward selection dedent keeps direction.
H.set_text("  a\n  b", 7)
H.keys("S-up")
H.keys("S-tab")
H.eq(H.text(), "a\nb", "backward dedent")
H.eq(H.point() < H.view():mark(), true, "direction kept")

-- Save hooks.
local path = "build/test_indent_tmp.txt"
local function saved()
  local f = io.open(path, "rb")
  local s = f:read("a")
  f:close()
  return s
end
local buf = H.buf()
buf.path = nil
H.set_text("a  \n\tb\t \n\nc", 11)
buf.path = path
H.keys("C-s")
H.eq(saved(), "a  \n\tb\t \n\nc", "off: file written unchanged")
H.eq(buf:is_dirty(), false, "clean after save")

config.trim_trailing_whitespace = true
H.set_text("a  \n\tb\t \n \nc ", 11)
buf.path = path
H.keys("C-s")
H.eq(saved(), "a\n\tb\n\nc", "trimmed on disk")
H.eq(H.text(), "a\n\tb\n\nc", "trimmed in buffer")
H.eq(buf:is_dirty(), false, "clean after trimmed save")
H.eq(H.point(), 6, "point kept")
H.keys("C-z")
H.eq(H.text(), "a  \n\tb\t \n \nc ", "trim is one undo step")
config.trim_trailing_whitespace = false

config.ensure_final_newline = true
H.set_text("abc", 1)
buf.path = path
H.keys("C-s")
H.eq(saved(), "abc\n", "final newline added")
H.eq(H.point(), 1, "point untouched")
H.keys("C-z")
H.eq(H.text(), "abc", "newline undone in one step")
H.set_text("abc\n", 0)
buf.path = path
H.keys("C-s")
H.eq(saved(), "abc\n", "no second newline")
H.set_text("", 0)
buf.path = path
H.keys("C-s")
H.eq(saved(), "", "empty buffer stays empty")
config.ensure_final_newline = false

-- Settings are read at save time.
H.set_text("x ", 0)
buf.path = path
config.trim_trailing_whitespace = true
config.ensure_final_newline = true
H.keys("C-s")
H.eq(saved(), "x\n", "both")
config.trim_trailing_whitespace = false
config.ensure_final_newline = false

os.remove(path)
