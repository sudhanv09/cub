-- Unicode grapheme clusters and display cells: motion, deletion, columns,
-- rectangles, what-cursor-position, and a random command oracle.
local H = dofile("test/lua/helpers.lua")
local buffer = require "buffer"
local vars = require "vars"

H.ok(vars.set("ui.tab_width", 4))

local FAMILY = "👨‍👩‍👧‍👦"
local FLAG1 = "🇺🇸"
local FLAG2 = "🇫🇷"
local ACCENT = "e\u{0301}"
local HANGUL = "\u{1100}\u{1161}\u{11A8}"
local CONJ = "\u{0915}\u{094D}\u{0937}"

-- Byte end of the n-th cluster from the start.
local function after(text, n)
  local buf = H.buf()
  H.set_text(text, 0)
  local pos = 0
  for _ = 1, n do pos = buf:next_char(pos) end
  return pos
end

-- Motion and deletion over one cluster each.
local function cluster_steps(text, nclusters, label)
  H.set_text(text, 0)
  local buf = H.buf()
  local want = { 0 }
  local pos = 0
  for _ = 1, nclusters do
    pos = buf:next_char(pos)
    want[#want + 1] = pos
  end
  H.eq(pos, buf:len(), label .. ": forward walk length")
  for i = 1, nclusters do
    H.keys("C-f")
    H.eq(H.point(), want[i + 1] or want[#want], label .. ": C-f " .. i)
  end
  for i = nclusters, 1, -1 do
    H.keys("C-b")
    H.eq(H.point(), want[i], label .. ": C-b " .. i)
  end
  H.eq(buf:prev_char(0), 0, label .. ": prev at start")
  H.eq(buf:prev_char(buf:len()), want[nclusters], label .. ": prev at end")
  H.eq(buf:prev_char(want[nclusters] - 1), want[nclusters - 1] or 0, label .. ": prev inside the last cluster")
end

cluster_steps("a" .. FAMILY .. "b", 3, "family")
cluster_steps("a" .. FLAG1 .. FLAG2 .. "b", 4, "flags")
cluster_steps("a" .. ACCENT .. "b", 3, "accent")
cluster_steps("a" .. HANGUL .. "b", 3, "hangul")
cluster_steps("a" .. CONJ .. "b", 3, "indic")
cluster_steps("a汉字b", 4, "cjk")
cluster_steps("a" .. ACCENT .. "e\u{0301}x", 4, "two accents")

-- Backspace and delete move one cluster.
H.set_text("a" .. FAMILY .. "b", 1)
H.keys("C-f")
H.eq(H.point(), 1 + #FAMILY, "point after family")
H.eq(#FAMILY, 25, "family byte length")
H.keys("backspace")
H.eq(H.text(), "ab", "backspace removes the family emoji")
H.set_text("a" .. FAMILY .. "b", 1)
H.keys("delete")
H.eq(H.text(), "ab", "delete removes the family emoji")

H.set_text(FLAG1 .. FLAG2, 0)
H.keys("C-d")
H.eq(H.text(), FLAG2, "C-d removes one flag")
H.keys("C-f")
H.keys("backspace")
H.eq(H.text(), "", "backspace removes the second flag")

H.set_text(ACCENT .. "x", 0)
H.keys("C-d")
H.eq(H.text(), "x", "C-d removes base and mark together")
H.set_text("x" .. ACCENT, 1 + #ACCENT)
H.keys("backspace")
H.eq(H.text(), "x", "backspace removes base and mark together")

H.set_text(HANGUL .. "x", 0)
H.keys("C-d")
H.eq(H.text(), "x", "C-d removes the Hangul syllable")
H.set_text("x" .. HANGUL, 1 + #HANGUL)
H.keys("backspace")
H.eq(H.text(), "x", "backspace removes the Hangul syllable")

H.set_text("汉" .. CONJ .. "字", 0)
H.keys("C-d")
H.eq(H.text(), CONJ .. "字", "C-d removes one CJK ideograph")
H.keys("C-d")
H.eq(H.text(), "字", "C-d removes the Indic conjunct")
H.keys("C-f backspace")
H.eq(H.text(), "", "backspace removes the last CJK ideograph")

-- Display columns: CJK and emoji take two cells, marks none, tabs stop at 4.
H.set_text("a" .. FAMILY .. "b", 0)
H.eq(H.view():column(1), 1)
H.eq(H.view():column(1 + #FAMILY), 3, "family emoji is two cells")
H.eq(H.view():column(2), 1, "inside the family emoji reports its start")
H.set_text(ACCENT .. "汉\tx", 0)
H.eq(H.view():column(0), 0)
H.eq(H.view():column(#ACCENT), 1, "base with mark is one cell")
H.eq(H.view():column(1), 0, "mid mark reports the cluster start")
H.eq(H.view():column(2), 0, "mid mark reports the cluster start")
H.eq(H.view():column(#ACCENT + 3), 3, "CJK is two cells")
H.eq(H.view():column(#ACCENT + 1), 1, "mid CJK reports its start")
H.eq(H.view():column(#ACCENT + 2), 1, "mid CJK reports its start")
H.eq(H.view():column(#ACCENT + 4), 4, "tab to the next stop")
H.eq(H.view():column(H.buf():len()), 5)

-- pos_at_column agrees, including inside wide characters and tabs.
H.set_text("\t汉a\nx字y\n", 0)
local buf = H.buf()
local v = H.view()
H.eq(v:column(0), 0)
H.eq(v:column(1), 4, "tab from column 0")
H.eq(v:column(4), 6, "after CJK")
H.eq(v:column(5), 7, "line end")
H.eq(v:pos_at_column(0, 2), 0, "inside tab")
H.eq(v:pos_at_column(0, 4), 1, "CJK start")
H.eq(v:pos_at_column(0, 5), 1, "second cell of CJK")
H.eq(v:pos_at_column(0, 6), 4)
H.eq(v:pos_at_column(0, 7), 5, "line end")
local l1 = buf:line_to_byte(1)
H.eq(v:pos_at_column(1, 1), l1 + 1, "after x")
H.eq(v:pos_at_column(1, 2), l1 + 1, "inside CJK")
H.eq(v:pos_at_column(1, 3), l1 + 4, "after CJK")
local _, l1_end = buf:line_bounds(1)
H.eq(v:pos_at_column(1, 99), l1_end, "past short line")

-- Mode line %c uses the display column.
H.set_text("\t汉x", #"\t汉")
v:sync()
local _, right = H.mode_line()
H.ok(right:find("Col 7 ", 1, true), "mode line column on CJK: " .. tostring(right))

-- Rectangles on lines mixing CJK, tabs and ASCII.
local function rect(text, l1, c1, l2, c2)
  H.set_text(text, 0)
  local b = H.buf()
  v:set_mark(b:at_column(l1, c1, 4), true)
  v:set_point(b:at_column(l2, c2, 4))
end

rect("a汉字b\nx\t字y\nabc\n", 0, 1, 2, 3)
H.keys("C-x r d")
H.eq(H.text(), "a字b\nx 字y\na\n", "delete columns 1..3 across CJK and a tab")
H.keys("C-/")
H.eq(H.text(), "a汉字b\nx\t字y\nabc\n")

-- A rectangle edge inside a wide character comes from the goal column of
-- vertical motion; the half outside the rectangle becomes a space.
H.set_text("ab\n汉字\n", 0)
v:set_mark(0, true)
v:set_point(buf:line_to_byte(1))
v.goal_col = 1
buf.rectangle_mark = true
H.keys("C-x r d")
H.eq(H.text(), "b\n 字\n", "deleting half of a wide character leaves a space")
buf.rectangle_mark = false

rect("a汉b\nx字y\n", 0, 1, 1, 3)
H.keys("C-x r k")
H.eq(H.text(), "ab\nxy\n", "kill rectangle of whole wide characters")
H.set_text("11\n22\n", 0)
v:set_point(0)
H.keys("C-x r y")
H.eq(H.text(), "汉11\n字22\n", "yank rectangle puts wide text at the column")
H.keys("C-/")
H.eq(H.text(), "11\n22\n", "yanking is one undo step")

rect("a汉\tb\nx字\tz\n", 0, 1, 1, 3)
H.keys("C-x r M-w")
H.eq(H.text(), "a汉\tb\nx字\tz\n", "copying a wide rectangle changes nothing")
H.eq(v:column(H.buf():at_column(0, 3, 4)), 3, "rectangle right edge column")

rect("a汉字b\nx字y\n", 0, 1, 1, 3)
H.keys("C-x r c")
H.eq(H.text(), "a  字b\nx  y\n", "clear rectangle replaces whole wide characters with spaces")

-- What cursor position reports the cluster and its display column.
H.set_text(ACCENT .. "x", 0)
H.keys("C-x =")
H.ok(H.echo():find("Char: " .. ACCENT, 1, true) ~= nil, "cluster text: " .. tostring(H.echo()))
H.ok(H.echo():find("U%+0065") ~= nil, "first code point")
H.ok(H.echo():find("3 UTF%-8 bytes") ~= nil and H.echo():find("65 CC 81") ~= nil, "cluster bytes")
H.ok(H.echo():find("column 1") ~= nil, "display column")
H.set_text("a" .. FAMILY, 1)
H.keys("C-x =")
H.ok(H.echo():find("U%+1F468") ~= nil and H.echo():find("25 UTF%-8 bytes") ~= nil, "family cluster at cursor")

-- What cursor position survives malformed UTF-8 bytes.
H.set_text("\x80\xE2\xF0", 0)
for pos = 0, 2 do
  H.view():set_point(pos)
  H.keys("C-x =")
  H.ok(H.echo():find("U%+FFFD") ~= nil, "malformed byte reports replacement: " .. tostring(H.echo()))
end
H.set_text("\xE2\x82x", 0)
H.keys("C-x =")
H.ok(H.echo():find("U%+FFFD") ~= nil and H.echo():find("1 UTF%-8 byte") ~= nil, "truncated lead reports one byte: " .. tostring(H.echo()))

-- Random typing/motion/deletion against a reference list of clusters.
math.randomseed(20260101)
local alphabet = { "a", "b", " ", "é", ACCENT, "😀", FAMILY, FLAG1, HANGUL, CONJ, "汉", "\n", "\t", "x" }
H.set_text("", 0)
local ref = {}
local at = 1
local function byte_of(index)
  local n = 0
  for i = 1, index - 1 do n = n + #ref[i] end
  return n
end
local function check(step)
  H.eq(H.text(), table.concat(ref), "step " .. step .. ": text")
  H.eq(H.point(), byte_of(at), "step " .. step .. ": point")
end
for step = 1, 300 do
  local r = math.random(100)
  if r <= 45 then
    local ch = alphabet[math.random(#alphabet)]
    H.type(ch)
    table.insert(ref, at, ch)
    at = at + 1
  elseif r <= 55 then
    H.keys("left")
    at = math.max(1, at - 1)
  elseif r <= 65 then
    H.keys("right")
    at = math.min(#ref + 1, at + 1)
  elseif r <= 80 then
    H.keys("backspace")
    if at > 1 then table.remove(ref, at - 1); at = at - 1 end
  else
    H.keys("delete")
    if at <= #ref then table.remove(ref, at) end
  end
  check(step)
end
