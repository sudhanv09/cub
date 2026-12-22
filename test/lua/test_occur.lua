-- cmd.occur: *Occur* (occurs), occur-mode keys and flush/keep/count line commands.
jit.off()
local H = dofile("test/lua/helpers.lua")
require("bindings").apply("emacs")
local echo = require "echo"
local prompt = require "prompt"
local decor = require "decor"
local faces = require "faces"
local buffer = require "buffer"
local view = require "view"
local window = require "window"
local keymap = require "keymap"

local main_buf = H.buf()
local MATCH = faces.id("match")

local function start_m_x(cmd, pattern_mode)
  if pattern_mode then H.keys("C-u") end
  H.keys("M-x")
  H.type(cmd)
  H.keys("enter")
  H.ok(prompt.active(), "M-x " .. cmd .. " prompt open")
  local label = ({ flush_lines = "Flush lines", keep_lines = "Keep lines",
                   count_matches = "Count matches" })[cmd]
  if pattern_mode then label = label .. " pattern" end
  H.eq(H.minibuffer(), label .. ": ")
end

local function m_x(cmd, query, pattern_mode)
  start_m_x(cmd, pattern_mode)
  H.type(query)
  H.keys("enter")
  H.ok(not prompt.active(), "M-x " .. cmd .. " prompt closed")
end

H.eq(keymap.lookup("M-s o"), "occur", "M-s o")

-- no match: stays in the source buffer, no window split, no *Occur* buffer
local wins0 = #window.list()
H.set_text("alpha\nbeta\n", 0)
H.keys("M-s o")
H.eq(H.minibuffer(), "List lines matching: ")
H.type("zzz")
H.keys("enter")
H.ok(not prompt.active())
H.eq(echo.last, "No matches")
H.eq(#window.list(), wins0, "no window opened for an empty result")
H.ok(buffer.get("*Occur*") == nil, "no *Occur* buffer for an empty result")
H.ok(buffer.current() == main_buf)

-- malformed pattern (C-u) shows an error state in the prompt and never raises
H.keys("C-u M-s o")
H.eq(H.minibuffer(), "List lines matching pattern: ")
H.type("(")
H.eq(H.minibuffer_error(), true)
H.eq(H.minibuffer(), "Invalid pattern: (")
H.keys("enter")
H.ok(prompt.active(), "enter does not accept a malformed pattern")
H.eq(H.minibuffer_error(), true)
H.keys("escape")
H.ok(not prompt.active())
H.eq(#window.list(), wins0)

-- literal queries are plain text: foo-bar, a.b and ( have no pattern meaning
local qt = "foo-bar\na.b\naxb\n(\nplain foo bar\n"
H.set_text(qt, 0)
H.keys("M-s o")
H.eq(H.minibuffer(), "List lines matching: ")
H.type("foo-bar")
H.keys("enter")
H.eq(buffer.get("*Occur*"):text(), "1:foo-bar\n", "foo-bar is literal by default")
H.keys("q")
H.keys("M-s o")
H.type("a.b")
H.keys("enter")
H.eq(buffer.get("*Occur*"):text(), "2:a.b\n", "a.b is literal by default")
H.keys("q")
H.keys("M-s o")
H.type("(")
H.eq(H.minibuffer_error(), false)
H.keys("enter")
H.eq(buffer.get("*Occur*"):text(), "4:(\n", "( is literal by default")
H.keys("q")

-- C-u makes the query a Lua pattern; g reruns in the same mode
H.set_text(qt, 0)
H.keys("C-u M-s o")
H.eq(H.minibuffer(), "List lines matching pattern: ")
H.type("a.b")
H.keys("enter")
H.eq(buffer.get("*Occur*"):text(), "2:a.b\n3:axb\n", "pattern a.b matches both lines")
H.keys("C-x o")
view.current():set_point(main_buf:len())
H.type("aXb\n")
H.keys("C-x o")
H.keys("g")
H.eq(buffer.get("*Occur*"):text(), "2:a.b\n3:axb\n6:aXb\n", "g keeps pattern mode")
H.eq(echo.last, "3 matches")
H.keys("q")
H.set_text(qt, 0)
H.keys("C-u M-s o")
H.type("foo%-bar")
H.keys("enter")
H.eq(buffer.get("*Occur*"):text(), "1:foo-bar\n", "C-u pattern escapes the hyphen")
H.keys("q")
H.set_text(qt, 0)
H.keys("C-u M-s o")
H.type("(")
H.eq(H.minibuffer(), "Invalid pattern: (")
H.eq(H.minibuffer_error(), true)
H.keys("enter")
H.ok(prompt.active())
H.keys("escape")
H.ok(not prompt.active())
H.eq(#window.list(), wins0)

-- literal smart case matches isearch: lowercase folds, uppercase is exact
H.set_text("Foo\nfoo\nFOO\n", 0)
H.keys("M-s o")
H.type("foo")
H.keys("enter")
H.eq(buffer.get("*Occur*"):text(), "1:Foo\n2:foo\n3:FOO\n")
H.keys("q")
H.keys("M-s o")
H.type("Foo")
H.keys("enter")
H.eq(buffer.get("*Occur*"):text(), "1:Foo\n")
H.keys("q")

-- occur lists `line: text` with matches highlighted
H.set_text("alpha beta\nfoo bar\nbaz foo\nqux\n", 0)
H.keys("M-s o")
H.type("foo")
H.keys("enter")
H.ok(not prompt.active())
local obuf = buffer.get("*Occur*")
H.ok(obuf ~= nil, "*Occur* exists")
H.ok(buffer.current() == obuf, "*Occur* selected")
H.eq(obuf.special, true)
H.eq(obuf.read_only, true)
H.eq(obuf.major_mode, "occur-mode")
H.eq(obuf:line_count() - 1, 2, "two entry lines (plus final newline line)")
H.eq(obuf:text(), "2:foo bar\n3:baz foo\n")
H.eq(echo.last, "2 matches")
H.eq(#window.list(), wins0 + 1, "*Occur* displayed in a split window")
H.eq(keymap.lookup("enter"), "occur_visit")
H.eq(keymap.lookup("n"), "occur_next")
H.eq(keymap.lookup("p"), "occur_prev")
H.eq(keymap.lookup("g"), "occur_rerun")
H.eq(keymap.lookup("q"), "occur_quit")
local spans = decor.spans(obuf, "occur")
H.eq(#spans, 2)
H.eq(spans[1].start, 2); H.eq(spans[1].finish, 5); H.eq(spans[1].face, MATCH)
H.eq(spans[2].start, 16); H.eq(spans[2].finish, 19); H.eq(spans[2].face, MATCH)

-- RET jumps to the match in the source buffer in another window
H.keys("enter")
H.ok(buffer.current() == main_buf, "RET selected the source buffer")
H.eq(H.point(), 11, "point at the first match")
H.eq(#window.list(), wins0 + 1, "*Occur* stays in another window")

-- n / p move between entries (and wrap)
H.keys("C-x o")
H.ok(buffer.current() == obuf, "C-x o back to *Occur*")
H.eq(H.point(), 0)
H.keys("n")
H.eq(obuf:byte_to_line(H.point()), 1, "n moves to the next entry")
H.keys("n")
H.eq(obuf:byte_to_line(H.point()), 0, "n wraps")
H.keys("p")
H.eq(obuf:byte_to_line(H.point()), 1, "p moves to the previous entry")
H.keys("p")
H.eq(obuf:byte_to_line(H.point()), 0)

-- edits above the source keep entries jumpable: markers follow the text
H.keys("C-x o")
H.ok(buffer.current() == main_buf)
view.current():set_point(0)
H.type("NEW\n")
H.keys("C-x o")
H.ok(buffer.current() == obuf)
H.keys("enter")
H.ok(buffer.current() == main_buf)
H.eq(H.point(), 15, "marker tracks the match after an edit above")
-- second entry's marker too
H.keys("C-x o")
H.keys("C-n") -- line 1 of *Occur* (0-based line index 1)
H.keys("enter")
H.eq(H.point(), 27, "second match tracked as well") -- foo in baz foo after the 4-byte line

-- g reruns with the same query/mode
H.keys("C-x o") -- source -> occur
H.ok(buffer.current() == obuf)
H.keys("g")
H.eq(obuf:text(), "3:foo bar\n4:baz foo\n", "g refreshes line numbers from the edited source")
-- add a matching line in the source, then rerun from *Occur*
H.keys("C-x o")
view.current():set_point(main_buf:len())
H.type("foo new\n")
H.keys("C-x o")
H.ok(buffer.current() == obuf)
H.keys("g")
H.eq(obuf:text(), "3:foo bar\n4:baz foo\n6:foo new\n", "g picks up new source matches")
H.eq(echo.last, "3 matches")

-- q closes the *Occur* window and restores the source window
H.keys("q")
H.ok(not prompt.active())
H.eq(#window.list(), wins0)
H.ok(buffer.current() == main_buf)
H.ok(obuf.alive, "the *Occur* buffer stays hidden")

-- UTF-8 text: highlight spans and jumps on byte offsets
H.set_text("caf\xc3\xa9\nna\xc3\xafve caf\xc3\xa9\n", 0)
H.keys("M-s o")
H.type("caf\xc3\xa9")
H.keys("enter")
local ob2 = buffer.get("*Occur*")
H.eq(ob2:text(), "1:caf\xc3\xa9\n2:na\xc3\xafve caf\xc3\xa9\n")
local sp2 = decor.spans(ob2, "occur")
H.eq(#sp2, 2)
H.eq(sp2[1].start, 2); H.eq(sp2[1].finish, 7) -- "café" is 5 bytes
H.eq(sp2[2].start, 17); H.eq(sp2[2].finish, 22)
local src_text = main_buf:text()
local first = src_text:find("caf\xc3\xa9", 1, true) - 1
local second = src_text:find("caf\xc3\xa9", first + 6, true) - 1
H.keys("enter")
H.eq(H.point(), first)
H.keys("C-x o")
H.keys("n")
H.keys("enter")
H.eq(H.point(), second)
H.keys("C-x o")
H.keys("q")

-- flush_lines: literal by default, from point to end of buffer, one undo step
local base = "alpha\nfoo bar\nbaz foo\nqux\n"
H.set_text(base, 0)
m_x("flush_lines", "foo")
H.eq(H.text(), "alpha\nqux\n")
H.eq(echo.last, "Deleted 2 matching lines")
H.keys("C-/")
H.eq(H.text(), base, "flush_lines is one undo step")
-- foo-bar is literal and deletes only its line
H.set_text(qt, 0)
m_x("flush_lines", "foo-bar")
H.eq(H.text(), "a.b\naxb\n(\nplain foo bar\n")
-- from point (only lines at or after point)
H.set_text(base, base:find("baz foo", 1, true) - 1)
m_x("flush_lines", "foo")
H.eq(H.text(), "alpha\nfoo bar\nqux\n")
-- C-u pattern: delete the line whose number is digits
H.set_text("x1\nfoo caf\xc3\xa9\nx22\n", 0)
m_x("flush_lines", "%d+", true)
H.eq(H.text(), "foo caf\xc3\xa9\n")
-- no match deletes nothing
H.set_text(base, 0)
m_x("flush_lines", "zzz")
H.eq(H.text(), base)
H.eq(echo.last, "Deleted 0 matching lines")

-- keep_lines: deletes non-matching lines, one undo step
H.set_text(base, 0)
m_x("keep_lines", "foo")
H.eq(H.text(), "foo bar\nbaz foo\n")
H.eq(echo.last, "Kept 2 matching lines")
H.keys("C-/")
H.eq(H.text(), base, "keep_lines is one undo step")

-- keep_lines with zero matches asks before deleting everything
local base2 = "alpha\nbeta\n"
H.set_text(base2, 0)
start_m_x("keep_lines")
H.type("zzz")
H.keys("enter")
H.ok(prompt.active(), "zero matches asks for confirmation")
H.eq(H.minibuffer(), "No matching lines; delete all lines? (y/n): ")
H.type("n")
H.ok(not prompt.active())
H.eq(H.text(), base2, "declined keep_lines deletes nothing")
start_m_x("keep_lines")
H.type("zzz")
H.keys("enter")
H.ok(prompt.active())
H.type("y")
H.ok(not prompt.active())
H.eq(H.text(), "", "confirmed keep_lines deletes all lines")
H.eq(echo.last, "Kept 0 matching lines")

-- malformed pattern in keep_lines never deletes everything
H.set_text(base2, 0)
start_m_x("keep_lines", true)
H.type("(")
H.eq(H.minibuffer(), "Invalid pattern: (")
H.eq(H.minibuffer_error(), true)
H.keys("enter")
H.ok(prompt.active())
H.eq(H.minibuffer_error(), true)
H.keys("escape")
H.ok(not prompt.active())
H.eq(H.text(), base2, "malformed keep_lines pattern deletes nothing")

-- active region limits flush_lines / keep_lines / count_matches
local reg = "foo one\nfoo two\nfoo three\n"
H.set_text(reg, 0)
H.keys("C-n") -- start of line 2 (byte 8)
H.keys("C-space")
H.keys("C-n") -- start of line 3 (byte 16): region covers "foo two\n"
H.eq(select(2, H.selection()), 16)
m_x("flush_lines", "foo")
H.eq(H.text(), "foo one\nfoo three\n", "flush_lines only inside the region")
H.keys("C-/")
H.eq(H.text(), reg)
H.set_text(reg, 0)
H.keys("C-n C-space C-n C-n") -- region covers lines 2 and 3
m_x("keep_lines", "two")
H.eq(H.text(), "foo one\nfoo two\n", "keep_lines only inside the region")
H.set_text(reg, 0)
H.keys("C-n C-space C-n")
m_x("count_matches", "foo")
H.eq(echo.last, "1 match")
H.eq(H.text(), reg, "count_matches does not edit")

-- count_matches: literal text, smart case, pattern with C-u, empty matches
H.set_text("foo foo\nfoofoo\nbar\n", 0)
m_x("count_matches", "foo")
H.eq(echo.last, "4 matches")
H.set_text("Foo\nfoo\nFOO\n", 0)
m_x("count_matches", "foo")
H.eq(echo.last, "3 matches", "lowercase literal folds case")
m_x("count_matches", "Foo")
H.eq(echo.last, "1 match", "uppercase literal is exact")
H.set_text("a.b\naxb\n", 0)
m_x("count_matches", "a.b")
H.eq(echo.last, "1 match", "a.b literal counts only a.b")
m_x("count_matches", "a.b", true)
H.eq(echo.last, "2 matches", "C-u pattern a.b matches both")
H.set_text("(\n", 0)
m_x("count_matches", "(")
H.eq(echo.last, "1 match", "( is literal by default")
H.set_text("ab\n", 0)
m_x("count_matches", "x*", true)
H.eq(echo.last, "3 matches", "empty pattern matches advance")
H.eq(H.text(), "ab\n")
-- pattern '.' counts whole UTF-8 characters
H.set_text("caf\xc3\xa9\n", 0)
m_x("count_matches", ".", true)
H.eq(echo.last, "4 matches")

-- RET on a line with several matches jumps to the match near point (last at line end)
H.set_text("foo x foo\n", 0)
H.keys("M-s o"); H.type("foo"); H.keys("enter")
H.keys("C-e") -- end of the entry line: nearest match is the second foo
H.keys("enter")
H.eq(H.point(), 6, "jumps to the match nearest point on the entry line")
H.keys("C-x o")
H.keys("q")

-- malformed pattern prompt for line commands: error state, never raises, no deletion
H.set_text(base, 0)
start_m_x("flush_lines", true)
H.type("[a")
H.eq(H.minibuffer(), "Invalid pattern: [a")
H.eq(H.minibuffer_error(), true)
H.keys("enter")
H.ok(prompt.active())
H.eq(H.minibuffer_error(), true)
H.keys("escape")
H.ok(not prompt.active())
H.eq(H.text(), base)
-- empty search cancels silently
start_m_x("keep_lines")
H.keys("enter")
H.ok(not prompt.active())
H.eq(H.text(), base)

---------------------------------------------------------------------------
-- Editable *Occur*
---------------------------------------------------------------------------

H.set_text("foo bar\nbaz foo\nqux foo\n", 0)
H.keys("M-s o")
H.type("foo")
H.keys("enter")
local eob = buffer.get("*Occur*")
H.eq(eob:text(), "1:foo bar\n2:baz foo\n3:qux foo\n")
H.keys("e")
H.eq(eob.major_mode, "occur-edit-mode")
H.eq(eob.read_only, false)
H.eq(keymap.lookup("C-c C-c"), "occur_apply_edits")
H.eq(keymap.lookup("C-c C-k"), "occur_abort_edits")
H.eq(keymap.lookup("enter"), "occur_edit_newline")
H.eq(view.current():point(), 2, "point moves into the text part")

-- line-number prefixes and newlines are protected through edit.protect
local occ_before = eob:text()
local occ_lines = eob:line_count()
H.keys("backspace")
H.eq(eob:text(), occ_before, "backspace at the text start cannot delete the prefix")
H.ok(echo.last and echo.last:find("read%-only") ~= nil, "protected prefix reports read-only")
H.keys("enter")
H.eq(eob:text(), occ_before, "enter does not add a line")
H.eq(eob:line_count(), occ_lines)
H.ok(echo.last and echo.last:find("Newlines are not allowed", 1, true) ~= nil)
H.keys("C-e delete")
H.eq(eob:text(), occ_before, "newline is protected")
H.eq(eob:line_count(), occ_lines)

-- edit two lines, then apply to the source as one undo step
H.keys("C-a C-f C-f")
H.type("X")
H.keys("C-e")
H.type("!")
H.keys("C-n C-e")
H.type("?")
H.eq(eob:text(), "1:Xfoo bar!\n2:baz foo?\n3:qux foo\n")
H.keys("C-c C-c")
H.ok(not prompt.active())
H.eq(eob.major_mode, "occur-mode")
H.eq(eob.read_only, true)
H.eq(main_buf:text(), "Xfoo bar!\nbaz foo?\nqux foo\n", "C-c C-c applies edited lines")
H.eq(echo.last, "Applied 2 lines")
H.keys("C-x o")
H.ok(buffer.current() == main_buf, "C-x o back to source")
H.keys("C-/")
H.eq(main_buf:text(), "foo bar\nbaz foo\nqux foo\n", "apply is one undo step")
H.ok(not main_buf:is_dirty())

-- C-c C-k discards the edits without touching the source
H.set_text("foo one\nfoo two\n", 0)
H.keys("M-s o")
H.type("foo")
H.keys("enter")
H.eq(buffer.current(), eob)
H.keys("e")
H.type("Z")
H.eq(eob:text(), "1:Zfoo one\n2:foo two\n")
H.keys("C-c C-k")
H.eq(eob.major_mode, "occur-mode")
H.eq(eob.read_only, true)
H.eq(eob:text(), "1:foo one\n2:foo two\n")
H.eq(main_buf:text(), "foo one\nfoo two\n", "abort leaves source untouched")
H.eq(echo.last, "Discarded *Occur* edits")
H.keys("q")
H.eq(#window.list(), wins0)

-- a source line changed in the meantime: apply nothing and name the line
H.set_text("foo one\nfoo two\n", 0)
H.keys("M-s o")
H.type("foo")
H.keys("enter")
local cob = buffer.get("*Occur*")
H.keys("e")
H.type("Q")
H.keys("C-x o")
H.ok(buffer.current() == main_buf, "C-x o back to source")
view.current():set_point(0)
H.type("CHANGED ")
H.keys("C-x o")
H.ok(buffer.current() == cob, "C-x o back to *Occur*")
H.eq(cob.major_mode, "occur-edit-mode")
H.keys("C-c C-c")
H.eq(main_buf:text(), "CHANGED foo one\nfoo two\n", "conflict applies nothing")
H.eq(cob:text(), "1:Qfoo one\n2:foo two\n", "occur edits stay for retry or abort")
H.ok(echo.last and echo.last:find("line 1", 1, true) ~= nil, "conflict names the line")
H.eq(cob.major_mode, "occur-edit-mode")
H.keys("C-c C-k")
H.eq(cob.major_mode, "occur-mode")
H.eq(cob:text(), "1:foo one\n2:foo two\n")
H.eq(main_buf:text(), "CHANGED foo one\nfoo two\n")
H.keys("q")
H.eq(#window.list(), wins0)

-- commands are registered with documentation
local commands = require "commands"
for _, name in ipairs { "occur", "occur_visit", "occur_next", "occur_prev", "occur_rerun",
                       "occur_quit", "occur_edit_text", "occur_apply_edits",
                       "occur_abort_edits", "occur_edit_newline", "flush_lines",
                       "keep_lines", "count_matches" } do
  local info = commands.get(name)
  H.ok(info ~= nil, name .. " defined")
  H.ok(type(info.doc) == "string" and #info.doc > 0, name .. " has a doc string")
end
for _, name in ipairs { "isearch_forward", "isearch_backward", "isearch_forward_pattern",
                       "isearch_backward_pattern", "isearch_symbol_at_point", "query_replace",
                       "query_replace_pattern" } do
  local info = commands.get(name)
  H.ok(info ~= nil, name .. " defined")
  H.ok(type(info.doc) == "string" and #info.doc > 0, name .. " has a doc string")
end
