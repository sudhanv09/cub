-- structural editing: slurp, barf, raise, split, join and transpose of expressions.
local H = dofile("test/lua/helpers.lua")
require("bindings").apply("emacs")
local commands = require "commands"
local keymap = require "keymap"
local narrow = require "narrow"
local sexp = require "cmd.sexp"

local function reset(text, point)
  H.keys("C-g")
  narrow.widen(H.buf())
  H.buf().read_only = false
  H.set_text(text, point or 0)
  H.view():deactivate_mark()
  H.buf().mark_ring = {}
  H.buf()._mark_ever_set = nil
  commands.clear_prefix_arg()
  keymap.reset()
end

-- "a |b" is the text "a b" with point before b.
local function split_mark(s)
  local at = s:find("|", 1, true)
  return s:sub(1, at - 1) .. s:sub(at + 1), at - 1
end

local function marked()
  local t, p = H.text(), H.point()
  return t:sub(1, p) .. "|" .. t:sub(p + 1)
end

local RUN = {
  slurp_forward = function() H.keys("C-)") end,
  slurp_backward = function() H.keys("C-(") end,
  barf_forward = function() H.keys("C-}") end,
  barf_backward = function() H.keys("C-{") end,
  raise_sexp = function() H.keys("C-c s r") end,
  split_sexp = function() H.keys("M-S-s") end,
  join_sexps = function() H.keys("M-S-j") end,
  transpose_sexps = function() H.keys("C-M-t") end,
}

-- One command: the text and point after it, and one undo gives the text back.
local function case(cmd, before, after, prefix)
  local text, point = split_mark(before)
  reset(text, point)
  if prefix then
    H.keys("C-u")
    H.type(tostring(prefix))
  end
  RUN[cmd]()
  local msg = cmd .. " " .. before
  H.eq(marked(), after, msg)
  if H.text() ~= text then
    H.keys("C-/")
    H.eq(H.text(), text, msg .. " (one undo)")
  end
end

-- A command that has nothing to do: a message, the text and point unchanged.
local function refuses(cmd, before, message)
  case(cmd, before, before)
  H.ok(H.echo():find(message, 1, true), cmd .. " " .. before .. ": echoed " .. H.echo())
end

for key, cmd in pairs { [")"] = "slurp_forward", ["("] = "slurp_backward", ["}"] = "barf_forward",
  ["{"] = "barf_backward", s = "split_sexp", j = "join_sexps", r = "raise_sexp" } do
  reset("")
  -- Typed, as after a prefix in the editor.
  H.keys("C-c")
  H.type("s")
  H.type(key)
  H.eq(commands.last, cmd, "C-c s " .. key)
end

case("slurp_forward", "(a| b) c", "(a| b c)")
case("slurp_forward", "(a b|) c d", "(a b| c d)", 2)
case("slurp_forward", "(a|)b", "(a| b)")
case("slurp_forward", "(|) a", "(|a)")
case("slurp_forward", "(a|) (b c) d", "(a| (b c)) d")
case("slurp_forward", "f(x|), y", "f(x|,) y")
case("slurp_forward", "(a|\n b)\n  c", "(a|\n b\n  c)")
case("slurp_forward", "[a|] {b}", "[a| {b}]")
case("slurp_forward", '"a|b" c', '"a|b c"')
case("slurp_forward", '(a|) "x ) y"', '(a| "x ) y")')
case("slurp_backward", "a (b| c)", "(a b| c)")
case("slurp_backward", "a b (|c)", "(a b |c)", 2)
case("slurp_backward", "a(b|)", "(a b|)")
case("slurp_backward", "a (|)", "(a|)")
case("slurp_backward", "a\n  (b|)", "(a\n  b|)")
case("slurp_backward", '"x y" (b|)', '("x y" b|)')
case("slurp_backward", 'a "b|c"', '"a b|c"')
case("barf_forward", "(a| b c)", "(a| b) c")
case("barf_forward", "(a| b c)", "(a|) b c", 2)
case("barf_forward", "(a b c|)", "(a) b c|", 2)
case("barf_forward", "(a|)", "() a|")
case("barf_forward", "(a b|)c", "(a) b| c")
case("barf_forward", "(a|(b))", "(a) |(b)")
case("barf_forward", "(a|\n  b)", "(a|)\n  b")
case("barf_forward", '(a| "b c")', '(a|) "b c"')
case("barf_forward", '"a| b c"', '"a| b" c')
case("barf_forward", '"a| (b c)"', '"a|" (b c)')
case("barf_backward", "(a b| c)", "a (b| c)")
case("barf_backward", "(a b c|)", "a b (c|)", 2)
case("barf_backward", "(a|)", "a (|)")
case("barf_backward", "f(a b|)", "f a (b|)")
case("barf_backward", "(a\n  b|)", "a\n  (b|)")
case("barf_backward", '"a b| c"', 'a "b| c"')
case("raise_sexp", "(a |(b c))", "|(b c)")
case("raise_sexp", "(a (b |c) d)", "(a |c d)")
case("raise_sexp", "(x (y lon|g))", "(x lon|g)")
case("raise_sexp", "(a (b |c))", "|c", 2)
case("raise_sexp", "f(|a)", "f |a")
case("raise_sexp", '(a "b| c" d)', '"b| c"')
case("raise_sexp", "(a\n |b)", "|b")
case("split_sexp", "(a | b)", "(a) | (b)")
case("split_sexp", "(a |b)", "(a) |(b)")
case("split_sexp", "[ab|cd]", "[ab]| [cd]")
case("split_sexp", "(|a)", "()| (a)")
case("split_sexp", '"ab |cd"', '"ab "| "cd"')
case("split_sexp", "((a |b))", "((a))| ((b))", 2)
case("split_sexp", "(a |\n  b)", "(a) |\n  (b)")
case("join_sexps", "(a) | (b)", "(a | b)")
case("join_sexps", "(a)| (b) (c)", "(a| b c)", 2)
case("join_sexps", "(a)|(b)", "(a| b)")
case("join_sexps", "()| (b)", "(|b)")
case("join_sexps", "[a]|\n[b]", "[a|\nb]")
case("join_sexps", '"ab "| "cd"', '"ab |cd"')
case("transpose_sexps", "(a b)| c", "c (a b)|")
case("transpose_sexps", "a |b c d", "b c a| d", 2)
case("transpose_sexps", '"x y"| z', 'z "x y"|')
case("transpose_sexps", "a\n|(b)", "(b)\na|")

-- The other direction of a negative prefix is not taken: the sign is ignored.
reset("(a) b c", 1)
H.keys("M-- M-2 C-)")
H.eq(H.text(), "(a b c)", "negative prefix repeats")

refuses("slurp_forward", "(a|)", "Nothing to slurp")
refuses("slurp_forward", "((a|) )", "Nothing to slurp")
refuses("slurp_forward", "a| b", "No brackets")
refuses("slurp_forward", "(a| b", "Unbalanced")
refuses("slurp_forward", "(a|] b", "Unbalanced")
refuses("slurp_forward", "(a|) (b", "Unbalanced")
refuses("slurp_forward", '"a| b', "Unbalanced string")
refuses("slurp_forward", '"a|" "b"', "break the string")
refuses("slurp_forward", '"a|"\nb', "span lines")
refuses("slurp_backward", "(|a)", "Nothing to slurp")
refuses("slurp_backward", '"b" "a|"', "break the string")
refuses("barf_forward", "(|)", "Nothing to barf")
refuses("barf_forward", '"|"', "Nothing to barf")
refuses("barf_forward", "a|", "No brackets")
refuses("barf_backward", "( |)", "Nothing to barf")
refuses("barf_forward", "\"a| 'b\"", "break the string")
refuses("raise_sexp", "a |b", "No brackets")
refuses("raise_sexp", "(a |)", "Nothing to raise")
refuses("split_sexp", "a| b", "No brackets")
refuses("split_sexp", '"a\\|b"', "break the string")
refuses("join_sexps", "a| b", "Nothing to join")
refuses("join_sexps", "(a)| [b]", "Nothing to join")
refuses("join_sexps", '"a"| \'b\'', "Nothing to join")
refuses("join_sexps", '"a"|\n"b"', "span lines")
for _, cmd in ipairs { "transpose_sexps", "join_sexps", "slurp_forward", "slurp_backward",
  "barf_forward", "barf_backward", "raise_sexp", "split_sexp" } do
  reset("")
  RUN[cmd]()
  H.eq(H.text(), "", cmd .. " in an empty buffer")
end

-- Narrowing is never crossed.
local function narrowed(cmd, text, from, to, point)
  reset(text, point)
  narrow.narrow(H.buf(), from, to)
  H.view():set_point(point)
  RUN[cmd]()
  H.eq(H.text(), text, cmd .. " at the narrowed edge")
end
narrowed("slurp_forward", "(a) b", 0, 3, 1)
narrowed("slurp_backward", "a (b)", 2, 5, 3)
narrowed("barf_forward", "(a b)", 1, 4, 2)
narrowed("barf_backward", "(a b)", 1, 4, 2)
narrowed("raise_sexp", "(a b)", 1, 4, 3)
narrowed("split_sexp", "(a b)", 1, 4, 2)
narrowed("join_sexps", "(a) (b)", 0, 3, 3)
narrowed("transpose_sexps", "a b", 0, 2, 1)
reset("x (a) b y", 3)
narrow.narrow(H.buf(), 2, 7)
H.view():set_point(3)
H.keys("C-)")
H.eq(H.text(), "x (a b) y", "inside the narrowed part it works")

for cmd, text in pairs { slurp_forward = "(a|) b", slurp_backward = "a (b|)", barf_forward = "(a b|)",
  barf_backward = "(a b|)", raise_sexp = "(a |b)", split_sexp = "(a |b)", join_sexps = "(a)| (b)",
  transpose_sexps = "a| b" } do
  local s, p = split_mark(text)
  reset(s, p)
  H.buf().read_only = true
  RUN[cmd]()
  H.eq(H.text(), s, cmd .. " in a read-only buffer")
end
H.buf().read_only = false

-- Random balanced text: brackets stay balanced, undo is exact, and barf takes back a slurp,
-- join a split, but for blanks.
math.randomseed(20261225)
local function pick(t) return t[math.random(#t)] end
local function random_list(depth)
  local out = {}
  for _ = 1, math.random(0, 3) do
    local r = math.random(depth < 3 and 9 or 6)
    if r <= 4 then
      out[#out + 1] = pick { "a", "bc", "é", "x_1" }
    elseif r == 5 then
      out[#out + 1] = pick { ",", "." }
    elseif r == 6 then
      out[#out + 1] = pick { '"p q"', '"( ]"', "'r'", '""' }
    else
      local b = pick { "()", "[]", "{}" }
      out[#out + 1] = b:sub(1, 1) .. random_list(depth + 1) .. b:sub(2)
    end
  end
  local s = ""
  for i, part in ipairs(out) do
    local gap = i == 1 and "" or pick { " ", " ", "\n  ", "" }
    -- An apostrophe glued to a word is part of it, not a string.
    if i > 1 and gap == "" and (part:find("^'") or s:find("'$")) then gap = " " end
    s = s .. gap .. part
  end
  return s
end

local function balanced(text)
  local bare = text:gsub('"[^"\n]*"', "_"):gsub("'[^'\n]*'", "_")
  if bare:find("[\"']") then return false end
  local rest, n = bare:gsub("[^()%[%]{}]", ""), 1
  while n > 0 do
    local a, b, c
    rest, a = rest:gsub("%(%)", "")
    rest, b = rest:gsub("%[%]", "")
    rest, c = rest:gsub("{}", "")
    n = a + b + c
  end
  return rest == ""
end

local function squeeze(s) return (s:gsub("%s", "")) end

local INVERSE = { slurp_forward = "barf_forward", slurp_backward = "barf_backward",
  split_sexp = "join_sexps" }
local done = {}
for _ = 1, os.getenv("CUB_TEST_QUICK") and 400 or 3000 do
  local text = "(" .. random_list(0) .. ") " .. random_list(0)
  local point = math.random(0, #text)
  while point < #text and text:byte(point + 1) >= 128 and text:byte(point + 1) < 192 do point = point - 1 end
  for cmd in pairs(RUN) do
    reset(text, point)
    local from = sexp.string_bounds(H.buf(), point)
    local in_string = from and from < point
    RUN[cmd]()
    local after = H.text()
    local where = cmd .. " at " .. point .. " in " .. string.format("%q", text)
    H.ok(balanced(after), where .. " left " .. string.format("%q", after))
    if after ~= text then
      done[cmd] = (done[cmd] or 0) + 1
      -- Inside a string barf goes by words, so it need not undo a slurp exactly.
      local back = not (in_string and cmd:find("slurp")) and INVERSE[cmd]
      if back then
        RUN[back]()
        H.eq(squeeze(H.text()), squeeze(text), where .. " then " .. back)
        H.keys("C-/")
      end
      H.keys("C-/")
      H.eq(H.text(), text, where .. " (undo)")
    end
  end
end
for cmd in pairs(RUN) do H.ok((done[cmd] or 0) > 5, "random rounds exercise " .. cmd) end
