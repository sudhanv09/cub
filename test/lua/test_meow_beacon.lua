-- The meow package: things, blocks, keypad, own keys, grab, BEACON and number hints.
local H = dofile("test/lua/helpers.lua")

local leader_ran = 0
H.ok(cub.use("meow", {
  leader = { f = function() leader_ran = leader_ran + 1 end },
  normal = { ["S-z"] = "meow_change_save", q = false },
  cursor = { motion = "bar" },
}), "meow loads")

local v, buf = H.view(), H.buf()
local function is(name) return cub.modes.is_minor_enabled(H.buf(), "meow_" .. name .. "_mode") end
local function selected()
  local s, e = v:selection()
  return s and H.buf():read(s, e - s)
end

local function start(text, point, keys)
  H.keys("escape escape")
  H.type("G")               -- drops the grab
  H.set_text(text, point)
  H.type(keys)
end
local function check(text, point, keys, want, msg)
  start(text, point, keys)
  H.eq(selected(), want, msg or keys)
end
local function result(text, point, keys, want, msg)
  start(text, point, keys)
  H.keys("escape")
  H.eq(H.text(), want, msg or keys)
end

-- Things
check('f("a b", c)', 4, ",g", "a b", "string")
check('f("a b", c)', 4, ".g", '"a b"')
check('f(")", c)', 7, ",r", '")", c', "a bracket in a string does not count")
check("One. Two two! Three", 7, ",.", "Two two!", "sentence")
check("a = 1\nfunction f()\n  x()\n\n  y()\nend\nb = 2", 22, ",d", "function f()\n  x()\n\n  y()\nend", "function")
check("int f()\n{\n  x;\n}\n\nint g;", 12, ",d", "int f()\n{\n  x;\n}", "a brace of its own line")
check("a b c", 2, ",w", "a b c", "window")
check("one two three", 5, "[l", "one t", "[ goes back to the start")
check("one two three", 5, "]l", "wo three", "] on to the end")

check("f(ab)", 3, ".r", "(ab)")
H.eq(H.point(), 1, ". leaves point at the start")
check("  ab  c", 5, ",l", "ab  c", "a line without its indentation")

-- As in meow: d is for characters, digits with nothing to extend by do nothing.
result("one two", 0, "wd", "onetwo", "d leaves the selection alone")
start("(a) b c d", 1, ",r3")
H.type("l")
H.eq(H.point(), 3, "3 was no count")

-- Blocks
check("a (b) (c)", 0, "o", "(b)", "o takes the next block")
check("a (b) (c)", 0, "O", "a (b)", "O goes to its end")
check("a (b) (c)", 0, "O1", "a (b) (c)", "a digit takes one more")
check('a ")" (c)', 0, "o", "(c)", "strings are skipped")
check("((a) b)", 2, "oo", "((a) b)", "then the one around")

-- Joins
result("a\n\n  b", 5, "ms", "a b", "m over an empty line")
result("a\n  b", 0, "-ms", "a b", "- m joins the next line")
result("a  \n  b", 5, "mms", "a b", "m m takes the space on both sides")
result("f(\n  )", 5, "ms", "f()", "no space before a bracket")

-- Visit
start("cat dog cat dogs", 0, "vdog")
H.keys("enter")
H.eq(selected(), "dog", "visit")
H.type("n")
H.eq(H.point(), 7, "a word of the buffer matches as a whole")
start("a1 b22", 0, "vb%d+")
H.keys("enter")
H.eq(selected(), "b22", "a pattern")

-- Keys that had no test
result("one two three", 0, "wswsu", " two three", "u")
start("abc abc", 0, "")
H.type("d")
H.keys("escape")
H.type("wU")
H.eq(H.text(), "abc abc", "U undoes inside the selection")
start("a\nb\nc", 0, "X")
H.type("2")
H.keys("enter")
H.eq(selected(), "b", "X selects the line it goes to")
start("abcd", 0, "d")
H.type("'")
H.eq(H.text(), "cd", "' repeats")

-- Own keys and options
result("one two", 0, "wZx", "x two", "a key of one's own")
H.eq(cub.kill.newest(), "one", "meow_change_save keeps the text")
start("abc", 0, "q")
H.eq(H.text(), "abc", "false leaves a key without a command")
H.type("é")
H.eq(H.text(), "abc", "no character types itself in NORMAL")

-- Keypad
start("abc", 0, " f")
H.eq(leader_ran, 1, "leader key")
start("one two", 3, " xh")
H.eq(selected(), "one two", "SPC x h: C-x h is only there without Ctrl")
start("abc", 0, " mx")
H.eq(H.minibuffer() ~= nil, true, "SPC m x is M-x")
H.keys("C-g")
start("a b c d", 0, " 3mf")
H.eq(H.point(), 5, "a count: M-f three times")
start("abc", 0, " x")
H.eq(H.echo(), "Keypad: C-x C-", "SPC x shows C-x C-")
H.type(" ")
H.eq(H.echo(), "Keypad: C-x SPC ", "SPC x SPC shows literal")
H.keys("escape")
H.type("l")
H.eq(H.point(), 1, "escape leaves the keypad")
start("abc", 0, " xy")
H.type("l")
H.eq(H.point(), 1, "so does a sequence nothing is bound to")
start("abc", 0, " x")
H.keys("backspace")
H.type("f")
H.eq(leader_ran, 2, "backspace takes a key back")

-- Leader keys are the global C-c map's, whatever a mode puts on C-c.
do
  local global_ran, mode_ran = 0, 0
  cub.command("meow_test_global", function() global_ran = global_ran + 1 end)
  cub.bind("C-c t t", "meow_test_global")
  cub.bind("C-c .", "meow_test_global")
  cub.which_key.name("C-c t", "terminals")
  local map = cub.keymap.new()
  cub.keymap.bind(map, "C-c .", function() mode_ran = mode_ran + 1 end)
  cub.modes.define_minor("meow_test_mode", { keymap = map })
  start("abc", 0, "")
  cub.modes.enable_minor(cub.buffer.current(), "meow_test_mode")
  H.type(" .")
  H.eq(global_ran, 1, "SPC . is the global C-c .")
  H.type(" c.")
  H.eq(mode_ran, 1, "SPC c . is the mode's")
  H.type(" tt")
  H.eq(global_ran, 2, "SPC t t: the plain key in a leader map")
  H.type(" t")
  H.keys("backspace")
  H.type(".")
  H.eq(global_ran, 3, "backspace leaves a leader map for the start")
  cub.modes.disable_minor(cub.buffer.current(), "meow_test_mode")

  -- The keypad's list offers the leader keys, a named prefix by its name.
  local listed, show_list = {}, cub.which_key.show_list
  cub.which_key.show_list = function(_, cells)
    for _, cell in ipairs(cells) do listed[cell.key] = cell.cmd end
  end
  local after = cub.timer.after
  cub.timer.after = function(_, fn) fn() return after(60000, function() end) end
  H.type(" ")
  H.keys("escape")
  cub.which_key.show_list, cub.timer.after = show_list, after
  H.eq(listed.t, "+terminals", "a named leader map")
  H.eq(listed["."], "meow_test_global", "a leader command")
  H.eq(listed.c, "C-c", "the keypad's own c stays")
end

-- The list under C-x and after SPC m: every map's keys, open from key to key.
do
  local listed, show_list = nil, cub.which_key.show_list
  cub.which_key.show_list = function(title, cells, opts)
    listed = {}
    for _, cell in ipairs(cells) do listed[cell.key] = cell.cmd end
    show_list(title, cells, opts)
  end
  local after = cub.timer.after
  local waits = 0
  cub.timer.after = function(ms, fn)
    if ms ~= 500 then return after(ms, fn) end
    waits = waits + 1
    fn()
    return after(60000, function() end)
  end
  start("abc", 0, " x")
  H.eq(listed["s"], "save", "C-x s from the global map")
  H.eq(listed[")"], "meow_end_or_call_macro", "beside NORMAL's C-x )")
  H.keys("backspace")
  H.type("m")
  H.eq(listed["x"], "execute_extended_command", "SPC m lists the Alt keys")
  H.eq(cub.which_key.visible(), true, "still open")
  H.eq(waits, 1, "and no second wait for it")
  H.keys("escape")
  H.eq(cub.which_key.visible(), false, "escape closes it")
  cub.which_key.show_list, cub.timer.after = show_list, after
end

-- MOTION
do
  local list = cub.buffer.new("*list*", { read_only = true, special = true })
  local map = cub.keymap.new()
  local js = 0
  cub.keymap.bind(map, "j", function() js = js + 1 end)
  cub.keymap.bind(map, "x", function() js = js + 10 end)
  cub.modes.define_major("meow-test-list-mode", { keymap = map })
  cub.modes.set_major(list, "meow-test-list-mode")
  v:set_buffer(list)
  cub.buffer.set_current(list)
  H.keys("C-a")
  H.ok(is("motion"), "a list is in MOTION")
  H.type("j")
  H.eq(js, 0, "j moves")
  H.type("x")
  H.eq(js, 10, "other keys stay")
  H.type(" j")
  H.eq(js, 11, "SPC j is the list's j")
  H.ok(is("motion"), "still in MOTION")
  v:set_buffer(buf)
  cub.buffer.set_current(buf)
  H.keys("C-a")
end
H.eq(cub.vars.get("ui.cursor_style", buf), "block", "every buffer has its own cursor")
H.eq(cub.vars.get("ui.cursor_style", cub.buffer.get("*list*")), "bar", "from the options")

-- Grab
start("one two three", 0, "wG")
H.ok(is("beacon"), "point is inside the grab")
H.type("eee")
H.ok(not is("beacon"), "and outside it again")
H.type("R")
H.eq(H.text(), "three two one", "R exchanges the two")
result("one two three", 0, "wGeeeY", "three two three", "Y copies over the grab")
start("aa bb", 0, "wG")
H.type("llll")
H.type("R")
H.eq(H.text(), " bbaa", "R without a selection moves the grab here")
start("one two three", 0, "wGeez")
H.type("zz")
H.eq(selected(), "one", "z ends at the grab")

-- BEACON: what is typed goes everywhere, as one undo step.
local function beacon(text, keys, want, msg)
  start(text, 0, ",bG" .. keys)
  H.keys("escape")
  H.eq(H.text(), want, msg or keys)
  H.ok(is("beacon"), (msg or keys) .. ": still in BEACON")
  H.type("gu")
  H.eq(H.text(), text, (msg or keys) .. ": one undo step")
end

local function at(point, text, keys, want, msg)
  start(text, 0, ",bG")
  v:set_point(point)
  H.type("g" .. keys)
  H.keys("escape")
  H.eq(H.text(), want, msg or keys)
end

at(0, "a\nb\nc", "i- ", "- a\n- b\n- c", "a column of cursors")
at(2, "abcd\ne\nfghi", "iX", "abXcd\ne\nfgXhi", "short lines are left out")
at(0, "one two three", "ea!", "one! two! three!", "e then a: the end of every word")
at(13, "one two three", "bi(", "(one (two (three", "b then i: their starts")
at(0, "x y x yx", "wcz", "z y z yx", "w then c: every x that is a word")
at(0, "a,b,c", "f,a ", "a, b, c", "f")
at(0, "a,b,c", "t,a ", "a ,b ,c", "t")
at(0, "a\nb\nc\nd", "xs", "", "x then s: every line")
at(0, "a\nb\nc\nd", "xxcX", "X\nX", "groups of two lines")
at(0, "ab cd\nab ef", "LLcX", "X cd\nX ef", "a block of columns")
at(2, "  a\nb\n    c", "mi*", "  *a\n*b\n    *c", "m: every line's text")
beacon("foo bar\nbar foo\nfoo", "wcqux", "qux bar\nbar qux\nqux", "change a word")
beacon("foo bar\nbar foo\nfoo", "wa_x", "foo_x bar\nbar foo_x\nfoo_x", "append")
beacon("foo bar foo", "ws", " bar ", "kill")
H.eq(cub.kill.newest(), "foo", "only the main one is kept")

at(0, "foo x\nfoo", "tocq", "fqq x\nfqq", "cursors that touch each other")
at(0, "a\n\nb", "iq", "qa\nq\nqb", "an empty line has the first column too")

-- Editing keys inside the recording, and both events of a real key press.
start("aa bb\naa cc", 0, ",bG")
v:set_point(0)
H.type("gwc")
H.type("xyz")
H.keys("backspace C-a")
H.type("<")
H.keys("escape")
H.eq(H.text(), "<xy bb\n<xy cc", "commands are replayed as well")
start("aa bb\naa cc", 0, ",bG")
v:set_point(0)
H.type("gw")
for _, key in ipairs { "c", "o", "k" } do
  H.keys(key)
  H.type(key)
end
H.keys("escape")
H.eq(H.text(), "ok bb\nok cc", "no letter counts twice")

-- Nothing typed: the selections still go.
start("aa bb\naa cc", 0, ",bG")
v:set_point(0)
H.type("gwc")
H.keys("escape")
H.eq(H.text(), " bb\n cc", "c and nothing else")

-- Replace everywhere, F3 / F4, and only inside the grab.
start("new old old", 0, "wy")
H.type("ewyg")
v:set_point(0)
H.type("wy,bG")
v:set_point(4)
H.type("gwr")
H.eq(H.text(), "new new new", "r replaces every match")
start("a b\na b", 0, ",bG")
v:set_point(0)
H.type("gw")
H.keys("f3")
H.type("se")
H.type("aX")
H.keys("escape f4")
H.eq(H.text(), " bX\n bX", "recorded keys")
start("x x\nx x", 0, "xG")
v:set_point(0)
H.type("gwcy")
H.keys("escape")
H.eq(H.text(), "y y\nx x", "text outside the grab is left alone")

-- C-g while recording leaves the others as they were, and the editor usable.
start("aa bb\naa cc", 0, ",bG")
v:set_point(0)
H.type("gwcq")
H.keys("C-g escape")
H.eq(H.text(), "q bb\naa cc", "cancelled")
H.ok(not cub.macro.recording() and is("normal"), "back in NORMAL")

-- Many cursors: the replay goes on in slices, and keys typed meanwhile come after it.
do
  start(("word\n"):rep(3000), 0, ",bG")
  v:set_point(0)
  H.type("gwcnew")
  local t0 = os.clock()
  H.keys("escape")
  while cub.macro.running() do
    cub.timer.fire(math.huge)
  end
  H.eq(H.text(), ("new\n"):rep(3000), "3000 cursors")
  print(string.format("3000 beacon cursors: %.0f ms", (os.clock() - t0) * 1000))
end

-- Number hints
start("one two three four", 0, "w")
local items = cub.inline.items(v, "meow_hints")
local shown = {}
for _, i in ipairs(items) do
  if i.text then shown[#shown + 1] = i.text .. "@" .. i.pos end
end
H.eq(table.concat(shown, " "), "1@7 2@13 3@18", "where 1, 2 and 3 would go")
H.type("2")
H.eq(H.point(), 13, "and they do")
H.type("g")
H.eq(#(cub.inline.items(v, "meow_hints") or {}), 0, "gone with the next command")

-- Line hints stay at the start of each line, not at its end.
start("aa\nbbbb\ncccccc\nd", 0, "x")
local line_items = cub.inline.items(v, "meow_hints")
local line_shown = {}
for _, i in ipairs(line_items) do
  if i.text then line_shown[#line_shown + 1] = i.text .. "@" .. i.pos end
end
H.eq(table.concat(line_shown, " "), "1@3 2@8 3@15", "line hints at column 0 of each following line")
H.type("2")
H.eq(selected(), "aa\nbbbb\ncccccc", "and 2 still extends to the end of line 3")
