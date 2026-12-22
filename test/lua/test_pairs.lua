-- cmd.pairs: auto pairs, show_paren_mode.
local H = dofile("test/lua/helpers.lua")
jit.off()
local commands = require "commands"
local decor = require "decor"
local faces = require "faces"
local modes = require "modes"
local vars = require "vars"

local function typed(start, point, text, want, want_point, msg)
  H.set_text(start, point)
  H.type(text)
  H.eq(H.text(), want, msg)
  H.eq(H.point(), want_point, msg .. " (point)")
end

-- Openers insert their closer with point between.
for open, close in pairs({ ["("] = ")", ["["] = "]", ["{"] = "}", ['"'] = '"', ["'"] = "'",
    ["`"] = "`" }) do
  typed("", 0, open, open .. close, 1, "pair " .. open)
  -- A closer already after point is stepped over.
  typed("", 0, open .. close, open .. close, 2, "step over " .. close)
  -- Backspace between an empty pair deletes both.
  H.set_text("", 0)
  H.type(open)
  H.keys("backspace")
  H.eq(H.text(), "", "delete pair " .. open)
end
typed("", 0, "foo(bar)", "foo(bar)", 8, "call")
typed("", 0, "([{}])", "([{}])", 6, "nested")
typed("", 0, ")", ")", 1, "lone closer")

-- DEL deletes one character unless the pair around point is empty.
H.set_text("(a)", 2)
H.keys("backspace")
H.eq(H.text(), "()", "inside")
H.set_text("(]", 1)
H.keys("backspace")
H.eq(H.text(), "]", "not a pair")
H.set_text("é()é", 3)
H.keys("backspace")
H.eq(H.text(), "éé", "pair between UTF-8")
H.eq(H.point(), 2, "point")

-- No pairing when it would get in the way.
typed("foo", 0, "(", "(foo", 1, "before a word")
typed("foo", 0, '"', '"foo', 1, "quote before a word")
typed("don", 3, "'t", "don't", 5, "apostrophe")
typed("é", 2, "'", "é'", 3, "quote after UTF-8 letter")
typed("é", 0, "(", "(é", 1, "before UTF-8 letter")
typed("é ", 3, "(", "é ()", 4, "after UTF-8 and space")
typed(")", 0, "(", "()", 1, "unbalanced closer on the line")
typed("a) ]", 0, "(", "(a) ]", 1, "before a word")
typed(" x)", 0, "(", "( x)", 1, "closer further on")
typed("()", 1, "(", "(())", 2, "balanced line pairs")
typed(") ", 2, "(", ") ()", 3, "stray closer before point")
typed(')\n', 2, "(", ")\n()", 3, "stray closer on another line")
typed('"abc', 4, '"', '"abc"', 5, "odd quotes")
typed('"a ', 3, '"', '"a "', 4, "odd quotes after space")
typed('"" ', 3, '"', '"" ""', 4, "even quotes")
typed('"a\\', 3, '"', '"a\\"', 4, "escaped quote")
typed('"a\\"', 3, '"', '"a\\""', 4, "escaped quote is not stepped over")

-- Region wrap keeps the text; point ends after the closer.
H.set_text("abc def", 0)
H.keys("C-space C-f C-f C-f")
H.type("(")
H.eq(H.text(), "(abc) def", "wrap")
H.eq(H.point(), 5, "after closer")
H.eq(H.selection(), nil, "region gone")
H.keys("C-/")
H.eq(H.text(), "abc def", "wrap is one step")
H.set_text("abc", 3)
H.keys("C-space C-a")
H.type('"')
H.eq(H.text(), '"abc"', "wrap with mark after point")
H.eq(H.point(), 5, "after closer")
-- A closer replaces the region.
H.set_text("abc", 0)
H.keys("C-space C-e")
H.type(")")
H.eq(H.text(), ")", "closer replaces")

-- C-u N.
H.set_text("", 0)
H.keys("C-u")
H.type("3")
H.type("(")
H.eq(H.text(), "((()))", "C-u 3 (")
H.eq(H.point(), 3, "between")
H.keys("C-/")
H.eq(H.text(), "", "one step")
H.set_text("", 0)
H.type("ab")
H.keys("C-u")
H.type("3")
H.type("x")
H.eq(H.text(), "abxxx", "C-u 3 x")
H.keys("C-/")
H.eq(H.text(), "ab", "prefixed insert is its own step")
H.set_text("", 0)
H.keys("C-u")
H.type("0")
H.type("(")
H.eq(H.text(), "", "C-u 0")
H.set_text("))", 0)
H.keys("C-u")
H.type("3")
H.type(")")
H.eq(H.text(), ")))", "steps over two, inserts one")
H.eq(H.point(), 3, "point")
H.set_text("ab", 0)
H.keys("C-space C-e")
H.keys("C-u")
H.type("2")
H.type("(")
H.eq(H.text(), "((ab))", "C-u wrap")
H.eq(H.point(), 6, "after closers")

-- Undo: pairs stay in the run of typed text.
H.set_text("", 0)
H.type("(")
H.keys("C-/")
H.eq(H.text(), "", "both characters")
H.set_text("", 0)
H.type("foo(bar)")
H.keys("C-/")
H.eq(H.text(), "", "one run")
H.eq(H.point(), 0, "point")

-- Only typed characters pair.
typed("", 0, "", "", 0, "nothing")
H.set_text("", 0)
commands.run("self_insert", "(x")
H.eq(H.text(), "(x", "multi-character text is literal")
H.set_text("(", 0)
H.keys("C-k C-y C-y")
H.eq(H.text(), "((", "paste does not pair")

-- Off in the minibuffer.
H.keys("M-x")
H.type("(")
H.eq(H.minibuffer(), "M-x: (", "minibuffer")
H.keys("C-g")

-- Off in read-only and special buffers.
local buffer, view = require "buffer", require "view"
local scratch = H.buf()
local special = buffer.new("*Special*", { special = true })
H.view():set_buffer(special)
buffer.set_current(special)
H.type("(")
H.eq(H.text(), "(", "special buffer")
H.view():set_buffer(scratch)
buffer.set_current(scratch)
H.set_text("()", 1)
scratch.read_only = true
H.keys("backspace")
H.type("[")
H.eq(H.text(), "()", "read-only")
scratch.read_only = false

-- Per mode pairs.
modes.set_major(H.buf(), "text-mode")
typed("", 0, "'", "'", 1, "no apostrophe pairs in text")
typed("", 0, "(", "()", 1, "text parens")
modes.set_major(H.buf(), "lua-mode")
typed("", 0, "`", "`", 1, "no backtick pairs in lua")
typed("", 0, "'", "''", 1, "lua quotes")
modes.set_major(H.buf(), "fundamental-mode")

commands.run("electric_pair_mode")
typed("", 0, "(", "(", 1, "mode off")
H.set_text("()", 1)
H.keys("backspace")
H.eq(H.text(), ")", "mode off: plain delete")
commands.run("electric_pair_mode")
typed("", 0, "(", "()", 1, "mode on again")

---------------------------------------------------------------------------
-- show_paren_mode
---------------------------------------------------------------------------

local match, mismatch = faces.id("show_paren_match"), faces.id("show_paren_mismatch")

local function shown(view_)
  local out = {}
  for _, s in ipairs(decor.spans(view_ or H.view(), "show_paren")) do
    H.eq(s.finish, s.start + 1, "one byte")
    out[#out + 1] = s.start .. (s.face == match and "=" or s.face == mismatch and "!" or "?")
  end
  return table.concat(out, " ")
end

-- Places point with real key events so that post_event runs.
local function at(text, point)
  H.set_text(text, 0)
  H.keys("C-a")
  for _ = 1, point do H.keys("C-f") end
end

at("(a[b]) x", 0)
H.eq(shown(), "0= 5=", "on an opener")
at("(a[b]) x", 6)
H.eq(shown(), "0= 5=", "after a closer")
at("(a[b]) x", 2)
H.eq(shown(), "2= 4=", "inner")
H.keys("C-f")
H.eq(shown(), "", "cleared when point moves away")
at("é(é)", 1)
H.eq(shown(), "2= 5=", "UTF-8")
at("(a] b", 0)
H.eq(shown(), "0! 2!", "mismatched kind")
at("{a)", 3)
H.eq(shown(), "0! 2!", "mismatched backwards")
at("(a", 0)
H.eq(shown(), "0!", "unmatched opener")
at("a)", 2)
H.eq(shown(), "1!", "unmatched closer")

vars.set("show_paren_max_distance", 4)
at("(aaaaaaaa)", 0)
H.eq(shown(), "", "partner beyond the cap")
at("(aaa)", 0)
H.eq(shown(), "0= 4=", "partner within the cap")
vars.set("show_paren_max_distance", 32768)

-- Recomputed when the buffer changes.
at("(a)", 1)
H.type("(")
H.eq(H.text(), "((a)", "no closer before an unbalanced one")
H.eq(shown(), "", "point after the new opener")
H.keys("C-b C-b")
H.eq(shown(), "0!", "recomputed after the edit")

-- Only the current view carries highlights.
at("(a)", 0)
local first = H.view()
H.keys("C-x 2 C-x o")
H.eq(shown(first), "", "cleared in the other view")
H.eq(shown(), "0= 2=", "current view")
H.keys("C-x 1")

commands.run("show_paren_mode")
H.eq(shown(), "", "off clears")
at("(a)", 0)
H.eq(shown(), "", "off")
commands.run("show_paren_mode")
H.keys("C-f C-b")
H.eq(shown(), "0= 2=", "on again")

-- show_paren_mode echoes an opener that is above the view.
do
  local echo = require "echo"
  H.set_text("  if x then f(\n" .. ("y\n"):rep(200) .. ")", 0)
  H.keys("M->")
  H.eq(H.echo(), "Matches: if x then f(")
  echo.show("other")
  modes.update_mode_line() -- the highlight is computed again at the same position
  H.keys("C-f")
  H.eq(H.echo(), "other", "once per position")
  H.set_text("(\n)", 0)
  echo.show("other")
  H.view().scroll_line = 0
  H.keys("M->")
  H.ok(not tostring(H.echo()):find("Matches"), "a visible opener is not echoed")
end
