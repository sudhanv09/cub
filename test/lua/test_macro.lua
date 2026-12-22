-- Keyboard macros: recording, replay through real input, counts, counter, aborts, undo.
local H = dofile("test/lua/helpers.lua")
local buffer = require "buffer"
local commands = require "commands"
local window = require "window"

local function text_of(s, point)
  H.set_text(s, point)
end

-- Records `body()` with f3 / f4.
local function record(body)
  H.keys("f3")
  body()
  H.keys("f4")
end

local function times(n)
  H.keys("C-u")
  H.type(tostring(n))
end

local function mode_line()
  local _, right = H.mode_line()
  return right
end

-- f3/f4 and C-x ( / C-x ): the keys that end the definition are not part of it.
text_of("a\nb\nc\nd\ne\n")
H.ok(not mode_line():find("Def"), "no Def before recording")
record(function()
  H.ok(mode_line():find("Def"), "mode line shows the definition")
  H.keys("C-a")
  H.type("- ")
  H.keys("C-n")
end)
H.ok(not mode_line():find("Def"), "Def gone after f4")
H.eq(H.text(), "- a\nb\nc\nd\ne\n")
H.keys("C-x e")
H.type("e") -- the text twin of C-x e
H.eq(H.text(), "- a\n- b\nc\nd\ne\n")
H.keys("e") -- e alone repeats
H.type("e")
H.eq(H.text(), "- a\n- b\n- c\nd\ne\n")
H.type("x") -- any other key ends the repetition and works normally
H.eq(H.text(), "- a\n- b\n- c\ndx\ne\n")
H.type("e")
H.eq(H.text(), "- a\n- b\n- c\ndxe\ne\n", "e inserts once the repeat ended")

text_of("a\nb\n")
H.keys("C-x")
H.type("(")
H.keys("C-a")
H.type("> ")
H.keys("C-n C-x")
H.type(")")
H.keys("C-x e")
H.eq(H.text(), "> a\n> b\n", "C-x ) is not part of the macro")

-- C-u N repeats; C-x ) with a prefix counts the definition as the first run.
text_of("a\nb\nc\nd\ne\n")
record(function() H.keys("C-a") H.type("+") H.keys("C-n") end)
times(3)
H.keys("C-x e")
H.eq(H.text(), "+a\n+b\n+c\n+d\ne\n")

text_of("a\nb\nc\nd\ne\n")
H.keys("f3 C-a")
H.type("=")
H.keys("C-n")
times(3)
H.keys("f4")
H.eq(H.text(), "=a\n=b\n=c\nd\ne\n")

-- C-u 0: until an error; moving past the last line is one.
text_of("a\nb\nc\nd\ne")
record(function() H.keys("C-a") H.type("*") H.keys("C-n") end)
times(0)
H.keys("C-x e")
H.eq(H.text(), "*a\n*b\n*c\n*d\n*e")

-- One undo step per repetition.
H.keys("C-/")
H.eq(H.text(), "*a\n*b\n*c\n*d\ne")
H.keys("C-/")
H.eq(H.text(), "*a\n*b\n*c\nd\ne")

-- A repetition that changes nothing ends "until an error".
text_of("abc")
record(function() H.keys("C-a") end)
times(0)
H.keys("C-x e")
H.eq(H.text(), "abc")

-- The counter: f3 inserts it while defining and while replaying, C-u N f3 starts it.
text_of("\n\n\n\n", 0)
times(7)
H.keys("f3 f3 C-n f4")
H.eq(H.text(), "7\n\n\n\n")
times(3)
H.keys("f4")
H.eq(H.text(), "7\n8\n9\n10\n")

-- A failing search stops every repetition and cancels its prompt; the rest does not run.
text_of("foo 1\nfoo 2\nfoo 3\nbar\n")
record(function()
  H.keys("C-s")
  H.type("foo")
  H.keys("enter")
  H.type("!")
end)
H.eq(H.text(), "foo! 1\nfoo 2\nfoo 3\nbar\n")
times(0)
H.keys("C-x e")
H.eq(H.text(), "foo! 1\nfoo! 2\nfoo! 3\nbar\n")
H.eq(H.minibuffer(), nil, "the failing search prompt is closed")

-- Abort in the middle of a replay: the events after the failure are not dispatched.
text_of("one two\n")
record(function()
  H.keys("C-a")
  H.type("[")
  H.keys("C-s")
  H.type("two")
  H.keys("enter")
  H.type("]")
end)
H.eq(H.text(), "[one two]\n")
text_of("one owt\nrest\n")
times(5)
H.keys("C-x e")
H.eq(H.text(), "[one owt\nrest\n")
H.eq(H.minibuffer(), nil)

-- An error during a replay stops it.
text_of("abc\n")
record(function() H.type("1") H.keys("M-x") H.type("goto_line") H.keys("enter") H.type("1") H.keys("enter") end)
H.eq(H.text(), "1abc\n")
buffer.current().read_only = true
times(3)
H.keys("C-x e")
H.eq(H.text(), "1abc\n")
H.eq(H.minibuffer(), nil, "no prompt opened after the error")
buffer.current().read_only = false

-- An undefined key stops it too.
text_of("")
H.keys("f3")
H.type("a")
H.keys("f4")
commands.define("test_ding", function() require("keymap").ding() end, "test")
require("keymap").bind(require("keymap").global, "f8", "test_ding")
text_of("")
H.keys("f3")
H.type("b")
H.keys("f8")
H.eq(H.echo():find("cancelled") ~= nil, true, "a failure cancels the definition")
times(2)
H.keys("C-x e")
H.eq(H.text(), "baa", "the previous macro is still the last one")

-- C-g cancels the definition.
H.keys("f3")
H.type("zz")
H.keys("C-g")
H.ok(not mode_line():find("Def"), "C-g ends the definition")
text_of("")
H.keys("C-x e")
H.eq(H.text(), "a")

-- Prompts with completion and buffer switching work inside a macro.
local other = buffer.new("other-target")
local first = buffer.current()
text_of("")
record(function()
  H.keys("C-x b")
  H.type("other-tar")
  H.keys("tab enter")
  H.type("o")
  H.keys("C-x b enter")
  H.type("m")
end)
H.eq(buffer.current(), first)
H.eq(first:text(), "m")
H.eq(other:text(), "o")
times(2)
H.keys("C-x e")
H.eq(first:text(), "mmm")
H.eq(other:text(), "ooo")
-- One undo step per repetition in each buffer.
H.keys("C-/")
H.eq(first:text(), "mm")

-- No recursive macro: running it while defining is an error and the definition stays.
text_of("")
record(function() H.type("k") end)
text_of("")
H.keys("f3")
H.type("q")
H.keys("C-x e")
H.eq(H.echo(), "Cannot run the last macro while defining a macro")
H.ok(mode_line():find("Def"), "still defining")
H.type("e") -- the text twin of C-x e, as from a real keyboard
H.type("e")
H.keys("f4")
H.eq(H.text(), "qe")
text_of("")
H.keys("C-x e")
H.eq(H.text(), "qe", "the refused C-x e is not in the macro")

-- Named macros, nested with their own repeat counts.
text_of("")
record(function() H.type("i") end)
H.keys("C-x C-k n")
H.type("insert_i")
H.keys("enter")
H.ok(commands.get("insert_i"), "named macro is a command")
text_of("")
record(function()
  times(3)
  H.keys("M-x")
  H.type("insert_i")
  H.keys("enter")
  H.type(";")
end)
H.eq(H.text(), "iii;")
times(2)
H.keys("C-x e")
H.eq(H.text(), "iii;iii;iii;")
H.keys("C-/")
H.eq(H.text(), "iii;iii;", "a nested run belongs to the repetition around it")

-- A name in use by a real command is refused.
H.keys("C-x C-k n")
H.type("save")
H.keys("enter")
H.ok(H.echo():find("already defined"), H.echo())

-- M-x end_kbd_macro leaves all of M-x out.
text_of("")
H.keys("f3")
H.type("z")
H.keys("M-x")
H.type("end_kbd_macro")
H.keys("enter")
text_of("")
H.keys("C-x e")
H.eq(H.text(), "z")
H.eq(H.minibuffer(), nil)

-- f4 while defining inside a search prompt keeps the search.
text_of("aXbXc")
H.keys("f3 C-a C-s")
H.type("X")
H.keys("f4")
H.keys("enter")
text_of("cXd")
H.keys("C-x e")
H.eq(H.minibuffer():find("I%-search") ~= nil, true, "replay leaves the search open")
H.keys("C-g")

-- apply_macro_to_region_lines: every line of the region once, despite inserted lines.
text_of("x\n")
record(function() H.keys("C-e enter") H.type("after") end)
text_of("one\ntwo\nthree\nfour\n", 0)
H.keys("C-space C-n C-n C-n C-x C-k r")
H.eq(H.text(), "one\nafter\ntwo\nafter\nthree\nafter\nfour\n")
H.keys("C-/")
H.eq(H.text(), "one\nafter\ntwo\nafter\nthree\nfour\n", "one undo step per line")

-- A macro that inserts a line before the next one does not loop on it.
text_of("")
record(function() H.keys("C-n C-a") H.type("new") H.keys("enter") end)
text_of("one\ntwo\nthree\n", 0)
H.keys("C-space C-n C-n C-x C-k r")
H.eq(H.text(), "one\nnew\ntwo\nnew\nthree\n")

-- Lines are taken from their start; a region starting mid-line skips that line.
text_of("")
record(function() H.type("#") end)
text_of("one\ntwo\nthree", 1)
H.keys("C-space M-> C-x C-k r")
H.eq(H.text(), "one\n#two\n#three")

-- A replay leaves the window selection as the macro did.
window.delete_others()
text_of("")
record(function() H.keys("C-x 2 C-x o") end)
window.delete_others()
H.keys("C-x e")
H.eq(#window.list(), 2)

-- Saving inside a macro: what the macro types afterwards is unsaved, and stays so after its
-- steps were merged.
do
  local path = os.tmpname()
  os.remove(path)
  H.buf():set_path(path)
  text_of("")
  record(function() H.type("a"); H.keys("C-x C-s"); H.type("b") end)
  H.keys("C-x C-s")
  H.eq(H.buf():is_dirty(), false)
  H.keys("C-x e")
  H.eq(H.text(), "abab")
  H.eq(H.buf():is_dirty(), true, "text typed after the save is unsaved")
  os.remove(path)
end

-- A repetition is one undo step in a buffer without history too.
text_of("x")
record(function() H.type("a"); H.keys("C-e"); H.type("b"); H.keys("C-a") end)
text_of("x")
H.keys("C-x e")
H.eq(H.text(), "axb")
H.keys("C-/")
H.eq(H.text(), "x")
