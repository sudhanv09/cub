-- lua/things.lua, and what is built on it: C-= without a grammar and M-w without a selection.
local H = dofile("test/lua/helpers.lua")
local things = require "things"
local commands = require "commands"

local function at(what, text, pos, want, ...)
  H.set_text(text, 0)
  local s, e = things[what](H.buf(), pos, ...)
  H.eq(s and H.buf():read(s, e - s), want, what .. " at " .. pos .. " in " .. text)
end

at("symbol", "one two_x three", 5, "two_x")
at("symbol", "one two", 3, "one", nil)
at("symbol", "a  b", 2, nil)
at("symbol", "l'été", 2, "été")
at("line", "a\n  b c \nd", 4, "b c")
at("line", "a\n\nb", 2, nil)
at("paragraph", "a\n\nb\nc\n\nd", 4, "b\nc")
at("paragraph", "a\n\nb", 2, nil)
at("sentence", "One. Two two! Three", 7, "Two two!")
at("sentence", "One. Two two! Three", 16, "Three")
at("sentence", "See 1.5 now. Yes", 2, "See 1.5 now.")
at("string", 'x = "a (b" + c', 6, '"a (b"')
at("string", 'x = "a (b', 6, nil)
at("brackets", "f(a, [b], c)", 6, "[b]")
at("brackets", "f(a, [b], c)", 6, "(a, [b], c)", "(")
at("brackets", "f(a", 2, nil)
at("pair", "f(a, [b])", 6, "(a, [b])", 2)

-- Nothing reaches past a narrowed part.
H.set_text("(one two three)", 0)
require("narrow").narrow(H.buf(), 5, 8)
H.eq(select(1, things.symbol(H.buf(), 6)), 5, "symbol inside")
H.eq(things.brackets(H.buf(), 6), nil, "brackets outside")
H.eq(select(2, things.around(H.buf(), 6, 6)), 8, "around stays inside")
H.eq(things.around(H.buf(), 5, 8), nil, "nothing more to take")
require("narrow").widen(H.buf())

-- C-= grows and contract_region goes back.
local v = H.view()
local function grow(text, point, want)
  H.set_text(text, point)
  v:deactivate_mark()
  for i, w in ipairs(want) do
    H.keys("C-=")
    local s, e = v:selection()
    H.eq(H.buf():read(s, e - s), w, "step " .. i .. " in " .. text)
  end
  for i = #want - 1, 1, -1 do
    commands.run("contract_region")
    local s, e = v:selection()
    H.eq(H.buf():read(s, e - s), want[i], "back to step " .. i .. " in " .. text)
  end
  commands.run("contract_region")
  H.eq(v:selection(), nil, "back to no selection")
end
grow('call(a, "b cd") + 1\nnext\n\nend', 11,
  { "cd", "b cd", '"b cd"', 'a, "b cd"', '(a, "b cd")', 'call(a, "b cd") + 1', 'call(a, "b cd") + 1\nnext' })
grow("One two. Three four.", 10, { "Three", "Three four.", "One two. Three four." })

-- M-w without a selection: the symbol, and more each time.
local function newest() return require("core").sys.clip_get() end
H.set_text("see (one two) x", 6)
v:deactivate_mark()
H.keys("M-w")
H.eq(newest(), "one", "the symbol")
H.eq(H.echo(), "Copied symbol: one", "says what")
H.keys("M-w")
H.eq(newest(), "one two", "more")
H.keys("M-w")
H.eq(newest(), "(one two)", "and more")
H.eq(H.point(), 6, "point stays")
H.keys("C-e C-y")
H.eq(H.text(), "see (one two) x(one two)", "the last one is yanked")
H.keys("M-y")
H.ok(H.text() ~= "see (one two) xone two", "the steps before leave no entries")

H.set_text("one two", 0)
H.keys("C-space C-e M-w")
H.eq(newest(), "one two", "a selection as before")
H.keys("M-w")
H.eq(newest(), "one two", "and a second M-w does not replace it")
H.set_text("  \n", 1)
H.keys("C-a M-w")
H.eq(newest(), "one two", "nothing here")
H.eq(H.echo(), "Nothing to copy here")
