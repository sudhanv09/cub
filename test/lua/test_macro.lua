-- Keyboard macros: recording, replay through real input, counts, counter, aborts, undo.
local H = dofile("test/lua/helpers.lua")
local buffer = require "buffer"
local commands = require "commands"
local window = require "window"

-- Slices end by repetitions only, so a busy machine does not change the results.
require("cmd.macro").SLICE_MS = math.huge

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

-- C-g stops a running C-u 0 macro between slices, leaving the buffer cleanly undoable.
do
  local macro = require "cmd.macro"
  local timer = require "timer"
  local core = require "core"

  -- Clear path/timers left by the save test above so timer counts are exact.
  H.buf():set_path(nil)
  timer.fire(core.sys.now() + 600000)

  text_of("")
  record(function() H.type("a") end)
  H.eq(H.text(), "a")
  H.eq(macro.running(), false)
  H.eq(timer.pending(), 0)

  times(0)
  H.keys("C-x e")
  H.ok(macro.running(), "C-u 0 macro yields after first slice")
  H.eq(timer.pending(), 1, "slice timer armed for running macro")
  local after_slice1 = #H.text()
  H.ok(after_slice1 >= 2 and after_slice1 <= 1 + macro.SLICE_REPS,
    "first slice ran bounded repetitions: " .. after_slice1)

  -- Run one more slice, then cancel with C-g.
  timer.fire(core.sys.now() + 10)
  local after_slice2 = #H.text()
  H.ok(after_slice2 > after_slice1, "second slice advanced macro")
  H.ok(macro.running(), "still running before C-g")

  H.keys("C-g")
  H.eq(macro.running(), false, "C-g stopped the running macro")
  H.eq(timer.pending(), 0, "C-g cancelled the macro timer")

  -- Firing timers again does not resume the stopped macro.
  timer.fire(core.sys.now() + 10)
  H.eq(#H.text(), after_slice2, "buffer stopped growing after C-g")

  -- Every completed repetition is cleanly undoable.
  H.keys("C-/")
  H.eq(#H.text(), after_slice2 - 1, "first undo reverts one repetition")
  H.keys("C-/")
  H.eq(#H.text(), after_slice2 - 2, "second undo reverts another repetition")

  -- C-g also stops a large apply_macro_to_region_lines cleanly.
  local orig_reps = macro.SLICE_REPS
  macro.SLICE_REPS = 10
  local lines = {}
  for i = 1, 35 do lines[i] = "line" .. i end
  text_of(table.concat(lines, "\n") .. "\n", 0)
  record(function() H.type(">") end)
  text_of(table.concat(lines, "\n") .. "\n", 0)
  H.keys("C-space M-> C-x C-k r")
  H.ok(macro.running(), "apply_macro_to_region_lines yields on many lines")
  H.eq(timer.pending(), 1)
  local before_cancel = H.text()
  H.keys("C-g")
  H.eq(macro.running(), false, "C-g stopped apply_macro_to_region_lines")
  H.eq(timer.pending(), 0)
  timer.fire(core.sys.now() + 10)
  H.eq(H.text(), before_cancel, "no further lines modified after C-g")
  H.keys("C-/")
  H.ok(H.text() ~= before_cancel, "undo works after C-g on apply_macro_to_region_lines")
  macro.SLICE_REPS = orig_reps

  -- Input typed while a sliced macro runs is held and replayed in order after the macro finishes.
  local function drain_macro()
    local guard = 0
    while macro.running() do
      guard = guard + 1
      H.ok(guard < 500, "macro did not finish")
      timer.fire(core.sys.now() + 10)
    end
  end

  -- Case 1: 3000 repetitions of 'm', then typing "HELLO" while running -> 3000 'm' + "HELLO" at end.
  -- Also include the text twin "e" of C-x e to verify twin de-duplication survives slicing.
  text_of("")
  record(function() H.type("m") end)
  text_of("")
  H.keys("M-3 M-0 M-0 M-0 C-x e")
  H.type("e") -- text twin of C-x e on a real keyboard
  H.ok(macro.running(), "3000-rep macro yields")
  H.type("HELLO")
  drain_macro()
  H.eq(H.text(), string.rep("m", 3000) .. "HELLO", "queued typing lands after all 3000 reps")

  -- Case 2: 3000 repetitions, then C-x b other RET while running -> all 3000 in first buffer.
  text_of("")
  local first_buf = H.buf()
  H.keys("M-3 M-0 M-0 M-0 C-x e")
  H.ok(macro.running())
  H.keys("C-x b")
  H.type("other-queued")
  H.keys("enter")
  drain_macro()
  H.eq(#first_buf:text(), 3000, "all 3000 reps went to first buffer")
  H.eq(buffer.current().name, "other-queued", "buffer switch ran after macro finished")
  H.eq(buffer.current():text(), "", "other buffer was not edited by the macro")
  H.keys("C-x b")
  H.type(first_buf.name)
  H.keys("enter")

  -- Case 3: a half-typed C-x prefix held during the macro does not mix with macro keys,
  -- and completes after the macro ends.
  text_of("")
  H.keys("M-3 M-0 M-0 M-0 C-x e")
  H.ok(macro.running())
  H.keys("C-x")
  drain_macro()
  H.eq(#H.text(), 3000, "macro finished cleanly despite held C-x")
  H.ok(require("keymap").pending(), "C-x prefix is active after macro finished")
  H.keys("C-g")

  -- Case 4: mouse click in another window while macro runs is held until macro ends.
  window.delete_others()
  text_of("")
  local left_buf = H.buf()
  local right_buf = buffer.new("right-win-target")
  H.keys("C-x 3")
  local wins = window.list()
  H.eq(#wins, 2)
  window.select(wins[2])
  window.set_buffer(wins[2], right_buf)
  window.select(wins[1])
  window.layout()
  local r2 = wins[2].rect
  local ev_down = core.ffi.new("CubEvent")
  ev_down.kind = core.EV.MOUSE_DOWN
  ev_down.button = 1
  ev_down.x = r2.x + math.floor(r2.w / 2)
  ev_down.y = r2.y + 4
  local ev_up = core.ffi.new("CubEvent")
  ev_up.kind = core.EV.MOUSE_UP
  ev_up.button = 1
  ev_up.x = ev_down.x
  ev_up.y = ev_down.y
  H.keys("M-6 M-0 M-0 C-x e")
  H.ok(macro.running())
  cub_dispatch(ev_down)
  cub_dispatch(ev_up)
  H.eq(window.current(), wins[1], "window did not switch mid-macro")
  drain_macro()
  H.eq(#left_buf:text(), 600, "all 600 reps stayed in left window's buffer")
  H.eq(right_buf:text(), "", "right window's buffer untouched")
  H.eq(window.current(), wins[2], "queued mouse click switched to right window after macro")
  window.select(wins[1])
  window.delete_others()

  -- Case 5: C-g stops the macro and drops the queued events.
  text_of("")
  H.keys("M-3 M-0 M-0 M-0 C-x e")
  H.ok(macro.running())
  H.type("SHOULD_DROP")
  H.keys("C-x")
  H.keys("C-g")
  H.eq(macro.running(), false)
  H.ok(not require("keymap").pending(), "C-g dropped held C-x prefix")
  H.ok(H.text():find("SHOULD_DROP", 1, true) == nil, "C-g dropped held typing")
  H.ok(#H.text() >= 1 and #H.text() <= macro.SLICE_REPS,
    "only slice 1 ran before C-g: " .. #H.text())

  -- Case 6: apply_macro_to_region_lines also holds input and replays it after all lines.
  macro.SLICE_REPS = 10
  local rlines = {}
  for i = 1, 25 do rlines[i] = "r" .. i end
  text_of(table.concat(rlines, "\n") .. "\n", 0)
  record(function() H.type(">") end)
  text_of(table.concat(rlines, "\n") .. "\n", 0)
  H.keys("C-space M-> C-x C-k r")
  H.ok(macro.running())
  H.type("AFTER")
  drain_macro()
  local got_text = H.text()
  H.ok(got_text:sub(-10) == ">r25\nAFTER", "queued typing ran at restored origin after all lines: " .. got_text:sub(-20))
  H.ok(got_text:sub(1, 3) == ">r1", "all 25 lines were processed before queued typing")
  macro.SLICE_REPS = orig_reps
end
