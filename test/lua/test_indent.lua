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

---------------------------------------------------------------------------
-- electric_indent_mode, indent_region, indent_rigidly
---------------------------------------------------------------------------

require("bindings").apply("emacs")
local commands = require "commands"
local modes = require "modes"
local vars = require "vars"

-- "|" in the text marks point; the result is compared the same way.
local function set(text)
  local point = text:find("|", 1, true) - 1
  H.set_text(text:sub(1, point) .. text:sub(point + 2), point)
end
local function show()
  local text, point = H.text(), H.point()
  return text:sub(1, point) .. "|" .. text:sub(point + 1)
end
local function ret(before, after, msg)
  set(before)
  H.keys("enter")
  H.eq(show(), after, msg)
end

-- RET after an opener, and between a pair.
ret("foo {|", "foo {\n  |", "deeper after an opener")
ret("  a(|", "  a(\n    |", "relative to the line")
ret("{|}", "{\n  |\n}", "split a pair")
ret("  x = [|]", "  x = [\n    |\n  ]", "split keeps the outer level")
ret("{\n  {|}\n}", "{\n  {\n    |\n  }\n}", "nested")
H.keys("C-/")
H.eq(show(), "{\n  {|}\n}", "one undo step")
ret("foo(a, |b)", "foo(a,\n  |b)", "arguments")
ret("foo(a,\n    b)|", "foo(a,\n    b)\n|", "back to the opening line's level")
ret("  if (a &&\n      b) {|", "  if (a &&\n      b) {\n    |", "continued condition")
ret("{\n  foo(a,|)", "{\n  foo(a,\n  |)", "closer goes to the opener's level")
ret("é(|)", "é(\n  |\n)", "UTF-8 before the pair")
ret("x = 1 |", "x = 1\n|", "trailing whitespace is dropped")
ret("{\n  |}", "{\n  \n|}", "closer after point")

-- Typed pairs and RET together.
H.set_text("", 0)
H.type("{")
H.keys("enter")
H.type("{")
H.keys("enter")
H.type("a")
H.eq(show(), "{\n  {\n    a|\n  }\n}", "nested typing")

-- A closer typed as the first character of a line takes its opener's level.
local function closer(before, ch, after, msg)
  set(before)
  H.type(ch)
  H.eq(show(), after, msg)
end
closer("  {\n      |", "}", "  {\n  }|", "reindent }")
closer("a(\n  b(),\n      |", ")", "a(\n  b(),\n)|", "reindent ) past a closed pair")
closer("  [\n|", "]", "  [\n  ]|", "indent ]")
closer("{\n  x |", "}", "{\n  x }|", "not first: untouched")
closer("    |", "}", "    }|", "no opener: untouched")
closer("{\n    |\n}", "}", "{\n}|\n}", "unmatched pair after")
closer("{\n  a\n    |}", "}", "{\n  a\n}|", "reindent when stepping over")
set("  {\n      |")
H.type("}")
H.keys("C-/")
H.eq(show(), "  {\n      |", "typed closer is one step")

-- Lua rules.
modes.set_major(H.buf(), "lua-mode")
ret("if x then|", "if x then\n  |", "then")
ret("for i = 1, n do|", "for i = 1, n do\n  |", "do")
ret("local function f(a)|", "local function f(a)\n  |", "function")
ret("map(function(x)|", "map(function(x)\n  |", "function in a call")
ret("repeat|", "repeat\n  |", "repeat")
ret("if x then return end|", "if x then return end\n|", "closed on the line")
ret("local f = function(a) return a end|", "local f = function(a) return a end\n|",
  "inline function")
ret("  a()|", "  a()\n  |", "plain line")
ret('  x = "then do ( {"|', '  x = "then do ( {"\n  |', "strings are ignored")
ret("  x = 1 -- then (|", "  x = 1 -- then (\n  |", "comments are ignored")
ret("  ending = do_x|", "  ending = do_x\n  |", "keywords are whole words")
ret("if x then\n  a()\n  end|", "if x then\n  a()\nend\n|", "end is reindented")
ret("if x then\n  a()\n  else|", "if x then\n  a()\nelse\n  |", "else")
ret("if x then\n  a()\n  elseif y then|", "if x then\n  a()\nelseif y then\n  |", "elseif")
ret("repeat\n  a()\n  until x|", "repeat\n  a()\nuntil x\n|", "until")
ret("do\n  if x then\n  end\n  end|", "do\n  if x then\n  end\nend\n|", "nested end")
ret("if x then|end", "if x then\n  |\nend", "split then|end")
ret("m(function()\n  end)|", "m(function()\nend)\n|", "end)")

-- indent_region uses the same rules.
local messy = "local t = {\na = 1,\n      f = function()\nif x then\ny()\n   else\nz()\nend\n"
  .. "  end,\n}\n\n      g(a,\nb)\n  h()"
local tidy = "local t = {\n  a = 1,\n  f = function()\n    if x then\n      y()\n    else\n"
  .. "      z()\n    end\n  end,\n}\n\ng(a,\n  b)\nh()"
H.set_text(messy, 0)
H.keys("C-x h C-M-\\")
H.eq(H.text(), tidy, "indent_region")
H.eq(H.selection(), nil, "region gone")
H.keys("C-/")
H.eq(H.text(), messy, "one step")
-- Only the region's lines change, based on the line above them.
H.set_text("  {\nx\n }", 4)
H.keys("C-space C-e C-M-\\")
H.eq(H.text(), "  {\n    x\n }", "relative to context")
H.set_text(" a", 0)
H.keys("C-M-\\")
H.eq(H.text(), " a", "no region")
H.eq(H.echo(), "No active region", "message")

-- Tabs.
config.indent_with_tabs = true
modes.set_major(H.buf(), "fundamental-mode")
ret("\tfoo {|", "\tfoo {\n\t\t|", "tab unit")
ret("\t{|}", "\t{\n\t\t|\n\t}", "tab split")
closer("\t{\n\t\t\t|", "}", "\t{\n\t}|", "tab closer")
H.set_text("{\na\n{\nb\n}\n}", 0)
H.keys("C-x h C-M-\\")
H.eq(H.text(), "{\n\ta\n\t{\n\t\tb\n\t}\n}", "tab region")
config.indent_with_tabs = false

-- text-mode has no rules.
modes.set_major(H.buf(), "text-mode")
ret("  a (|", "  a (\n  |", "text: copy only")
H.set_text("(\nx", 0)
H.keys("C-x h C-M-\\")
H.eq(H.text(), "(\nx", "text: indent_region leaves text alone")
modes.set_major(H.buf(), "fundamental-mode")

-- Off: RET copies the indentation and closers stay.
commands.run("electric_indent_mode")
ret("  {|", "  {\n  |", "mode off")
closer("{\n    |", "}", "{\n    }|", "mode off closer")
commands.run("electric_indent_mode")

-- Off in special buffers.
local buffer = require "buffer"
local scratch = H.buf()
local special = buffer.new("*Special*", { special = true })
H.view():set_buffer(special)
buffer.set_current(special)
H.type("{")
H.keys("enter")
H.eq(H.text(), "{\n", "special buffer")
H.view():set_buffer(scratch)
buffer.set_current(scratch)

-- indent_rigidly with a prefix.
local function rigid(text)
  H.set_text(text, 0)
  H.keys("C-x h")
end
rigid("a\n  b\n\n\tc\nd")
H.keys("C-u")
H.type("2")
H.keys("C-x tab")
H.eq(H.text(), "  a\n    b\n\n" .. string.rep(" ", vars.get("ui.tab_width") + 2) .. "c\n  d",
  "shift right")
H.keys("C-/")
H.eq(H.text(), "a\n  b\n\n\tc\nd", "one step")
rigid("    a\n  b")
H.keys("C-u")
H.type("-3")
H.keys("C-x tab")
H.eq(H.text(), " a\nb", "shift left stops at column 0")

-- Transient arrows.
rigid("a\nb")
H.keys("C-x tab")
H.eq(H.text(), "a\nb", "no initial shift")
H.keys("right right right left")
H.eq(H.text(), "  a\n  b", "columns")
H.keys("S-right")
H.eq(H.text(), "    a\n    b", "unit right")
H.keys("S-left")
H.eq(H.text(), "  a\n  b", "unit left")
H.keys("C-/")
H.eq(H.text(), "    a\n    b", "a step per shift")
rigid("a\nb")
H.keys("C-x tab right")
H.type("x")
H.eq(H.text(), "x", "typing ends it and runs normally")
H.set_text("ab\ncd", 0)
H.keys("right")
H.eq(H.point(), 1, "arrows move again")
rigid("a\nb")
H.keys("C-x tab C-g right")
H.eq(H.text(), "a\nb", "C-g ends it")
config.indent_with_tabs = true
rigid("a")
H.keys("C-x tab S-right right")
H.eq(H.text(), "\t a", "tab unit shift")
H.keys("C-g")
config.indent_with_tabs = false
