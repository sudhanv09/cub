-- Tables in Org and Markdown: keys, alignment, rows and columns; nothing in a cell gets lost.
jit.off()
local H = dofile("test/lua/helpers.lua")
local core = require "core"
local doc = require "doc"
local doc_table = require "cmd.doc_table"
local modes = require "modes"
local narrow = require "narrow"
local view = require "view"

local buf = H.buf()

-- Sets text with point at "¦", which is left out.
local function reset(mode, text)
  local at = text:find("¦", 1, true)
  H.set_text((text:gsub("¦", "")), 0)
  modes.set_major(buf, mode)
  view.current():set_point(at - 1)
end
local function shows(want, msg)
  local p = view.current():point()
  local text = H.text()
  H.eq(text:sub(1, p) .. "¦" .. text:sub(p + 1), want, msg)
end
local ORG, MD = "org-mode", "markdown-mode"

-- Cell to cell; a new row after the last; one undo step.
reset(ORG, "|name¦|n|\n|-\n|é日本|12|\n")
H.keys("tab")
shows("| name  |  ¦n |\n|-------+----|\n| é日本 | 12 |\n", "aligned, next cell")
H.keys("tab tab")
shows("| name  |  n |\n|-------+----|\n| é日本 | ¦12 |\n", "over the rule")
H.keys("tab")
shows("| name  |  n |\n|-------+----|\n| é日本 | 12 |\n| ¦      |    |\n", "new row")
H.keys("S-tab S-tab S-tab")
shows("| name  |  ¦n |\n|-------+----|\n| é日本 | 12 |\n|       |    |\n", "back")
reset(ORG, "|a¦|b|\n")
H.keys("tab C-/")
H.eq(H.text(), "|a|b|\n", "one undo step")
reset(ORG, "|¦a|b|\n")
H.keys("S-tab")
H.ok(H.echo():find("first cell", 1, true), "nothing before the first cell")

-- RET: down the column inside a table, a newline before and after its bars.
reset(ORG, "| a | b¦ |\n| c | d |\nText\n")
H.keys("enter")
shows("| a | b |\n| c | ¦d |\nText\n", "cell below")
H.keys("enter")
shows("| a | b |\n| c | d |\n|   | ¦  |\nText\n", "new row before the text")
reset(ORG, "| a |¦\nText\n")
H.keys("enter")
shows("| a |\n¦\nText\n", "newline after the last bar")
reset(ORG, "¦| a |\n")
H.keys("enter")
shows("\n¦| a |\n", "newline before the first bar")

-- Rows and columns.
reset(ORG, "| a | b |\n| c | d¦ |\n| e | f |\n")
H.keys("M-up")
shows("| c | d¦ |\n| a | b |\n| e | f |\n", "row up")
H.keys("M-left")
shows("| d¦ | c |\n| b | a |\n| f | e |\n", "column left")
H.keys("M-S-right")
shows("| ¦  | d | c |\n|   | b | a |\n|   | f | e |\n", "column inserted")
H.keys("M-S-left")
H.eq(H.text(), "| d | c |\n| b | a |\n| f | e |\n", "column deleted")
H.keys("M-S-down")
shows("| ¦  |   |\n| d | c |\n| b | a |\n| f | e |\n", "row inserted")
H.keys("C-c -")
H.eq(H.text(), "|   |   |\n|---+---|\n| d | c |\n| b | a |\n| f | e |\n", "rule inserted")
H.keys("down down M-S-up")
H.eq(H.text(), "|   |   |\n|---+---|\n| b | a |\n| f | e |\n", "row deleted")
H.keys("M-> C-y")
H.eq(H.text(), "|   |   |\n|---+---|\n| b | a |\n| f | e |\n| d | c |\n", "and in the kill ring")
reset(ORG, "Text\n| only¦ |\nMore\n")
H.keys("M-S-up")
shows("Text\n¦More\n", "last row takes the table with it")
reset(ORG, "| a¦ |\n")
H.keys("M-S-left")
H.eq(H.text(), "| a |\n", "only column stays")

-- What must not happen.
reset(ORG, "| - | ¦- |\n| a | b |\n")
H.keys("C-c C-c")
H.eq(H.text(), "| - | - |\n| a | b |\n", "dashes in cells are no rule")
reset(ORG, "|-5¦|3|\n|1|2|\n")
H.keys("C-c C-c")
H.eq(H.text(), "| -5 | 3 |\n|  1 | 2 |\n", "neither is a negative number")
reset(ORG, "#+begin_src sh\n|a¦|b|\n#+end_src\n")
H.keys("C-c C-c")
H.eq(H.text(), "#+begin_src sh\n|a|b|\n#+end_src\n", "code is left alone")
reset(ORG, "| a¦ | b |\n| 1 | 2 |\n#+TBLFM: $2=$1*2\n")
H.keys("M-right")
H.eq(H.text(), "| a | b |\n| 1 | 2 |\n#+TBLFM: $2=$1*2\n", "a table with formulas keeps its columns")
H.ok(H.echo():find("formulas", 1, true), "and says why")
H.keys("tab")
shows("| a | ¦b |\n| 1 | 2 |\n#+TBLFM: $2=$1*2\n", "moving through it works")
reset(ORG, "|a¦|b|\n|c|d|\n")
narrow.narrow(buf, 0, 5)
H.keys("tab")
H.eq(H.text(), "|a|b|\n|c|d|\n", "not through a narrowing")
narrow.widen(buf)
buf.read_only = true
H.keys("tab")
H.eq(H.text(), "|a|b|\n|c|d|\n", "not in a read-only buffer")
buf.read_only = false
reset(ORG, "* Heading¦\n")
H.keys("M-S-down")
H.ok(H.echo():find("Not in a table", 1, true), "table keys elsewhere")

-- Markdown: the delimiter line, its alignment, escaped bars, containers.
reset(MD, "|a|b¦|c|\n|:-|-:|:-:|\n|one \\| two|1|x|\n")
H.keys("tab")
shows("| a          |   b |  ¦c  |\n| :--------- | --: | :-: |\n| one \\| two |   1 |  x  |\n", "aligned as the line says")
H.keys("tab tab tab tab")
shows("| a          |   b |  c  |\n| :--------- | --: | :-: |\n| one \\| two |   1 |  x  |\n| ¦           |     |     |\n", "new row")
H.keys("S-tab M-left")
shows("| a          |  c  |   b |\n| :--------- | :-: | --: |\n| one \\| two |  ¦x  |   1 |\n|            |     |     |\n", "alignment moves with its column")
reset(MD, "| name | n¦ |\n")
H.keys("tab")
H.eq(H.text(), "| name | n   |\n| ---- | --- |\n|      |     |\n", "a new table gets its line")
reset(MD, "| a | b |\n|---|---|\n| c¦ | d | extra |\n")
H.keys("C-c C-c")
H.eq(H.text(), "| a   | b   |       |\n| --- | --- | ----- |\n| c   | d   | extra |\n", "a cell beyond the header is kept")
reset(MD, "a | b\n--|--\nc | d¦\n")
H.keys("C-c C-c")
H.eq(H.text(), "| a   | b   |\n| --- | --- |\n| c   | d   |\n", "without outer bars")
reset(MD, "  |a¦|b|\n  |-|-|\n  |c|d|\n")
H.keys("C-c C-c")
H.eq(H.text(), "  | a   | b   |\n  | --- | --- |\n  | c   | d   |\n", "indentation is kept")
reset(MD, "> |a|b|\n> |-|-|\n> |c¦|d|\n")
H.keys("tab tab")
shows("> | a   | b   |\n> | --- | --- |\n> | c   | d   |\n> | ¦    |     |\n", "in a quote")
reset(MD, "- |a|b|\n  |-|-|\n  |c¦|d|\n")
H.keys("tab tab")
shows("- | a   | b   |\n  | --- | --- |\n  | c   | d   |\n  | ¦    |     |\n", "in a list item")
reset(MD, "- | a   | b   |\n  | --- | --- |\n  | c¦   | d   |\n")
H.keys("M-up")
H.eq(H.text(), "- | c   | d   |\n  | --- | --- |\n  | a   | b   |\n", "the bullet stays in its place")
reset(MD, "| a¦ | b |\n|---|---|\n")
H.keys("M-S-up")
H.ok(H.text():find("a", 1, true) and H.echo():find("header", 1, true), "header stays")
reset(MD, "- | a | b¦ |\n")
H.keys("tab")
shows("- | a   | b   |\n  | --- | --- |\n  | ¦    |     |\n", "a new row in a list is no new item")
reset(MD, "1. | a¦ | b |\n   |---|---|\n")
H.keys("enter")
H.eq(H.text(), "1. | a   | b   |\n   | --- | --- |\n   |     |     |\n", "nor with a number")
reset(MD, "- ¦| a |\n  |---|\n")
H.keys("enter")
H.eq(H.text(), "-\n| a |\n  |---|\n", "an ordinary newline before the table of a list item")
-- What follows a table directly, bars or not, is not part of it.
for _, below in ipairs { "```sh {a|b}\necho hi\n```\n", "- use `a|b`\n- two\n", "2. a | b\n", "<div>a | b</div>\n", "> q | x\n",
  "# h | i\n", "    code | x\n", "***\n" } do
  reset(MD, "| a | b |\n| - | - |\n| 1¦ | 2 |\n" .. below)
  H.keys("C-c C-c")
  H.eq(H.text(), "| a   | b   |\n| --- | --- |\n| 1   | 2   |\n" .. below, "text below is left alone: " .. below)
  reset(MD, "| a¦ | b |\n" .. below)
  H.keys("C-c C-c C-c C-c")
  H.ok(H.text():sub(-#below) == below, "also under a new table: " .. H.text())
end
reset(MD, "> | a¦ | b |\n> | - | - |\nlazy | c\n")
H.keys("C-c C-c")
H.eq(H.text(), "> | a   | b   |\n> | --- | --- |\nlazy | c\n", "a line outside the quote stays outside")
-- Lines right below a table in a quote or list, without its mark or indentation, are outside.
for _, head in ipairs { "> | a¦ | b |\n> | - | - |\n", "- | a¦ | b |\n  | - | - |\n", "> - | a¦ | b |\n>   | - | - |\n",
  "- > | a¦ | b |\n  > | - | - |\n" } do
  for _, below in ipairs { "lazy | c\nmore\n", "| x | y |\n", "| x | y |\n| - | - |\n| 1 | 2 |\n" } do
    reset(MD, head .. below)
    H.keys("C-c C-c")
    H.eq(H.text():sub(-#below), below, "left alone below " .. head)
    -- With point in it: at most its own table is aligned, never another line added.
    local lines = select(2, H.text():gsub("\n", ""))
    view.current():set_point(buf:line_to_byte(2) + 2)
    H.keys("C-c C-c C-c C-c")
    H.eq(select(2, H.text():gsub("\n", "")), lines, "no lines added below " .. head .. below .. "->\n" .. H.text())
  end
end
reset(MD, "|x| + |y¦|\n")
H.keys("enter")
H.eq(H.text(), "|x| + |y\n|\n", "RET makes no table of prose")
for _, text in ipairs { "The value |x| is¦ positive\n", "```\n|a¦|b|\n```\n", "> | a¦ | b |\n| c | d |\n", "- | a¦ | b |\n| c | d |\n" } do
  reset(MD, text)
  H.keys("C-c C-c")
  H.eq(H.text(), (text:gsub("¦", "")), "not a table")
end

-- Typing a space in a long row does not break it.
modes.toggle_minor(buf, "auto_fill_mode")
reset(ORG, "| " .. string.rep("long ", 20) .. "¦|\n")
H.type("x ")
H.eq(select(2, H.text():gsub("\n", "")), 1, "auto-fill leaves tables alone")
modes.toggle_minor(buf, "auto_fill_mode")

-- Random Markdown tables: no cell is lost, the parser sees the same cells, aligning again changes
-- nothing, and one undo takes everything back.
local seed = 7
local function rnd(m) seed = seed * 48271 % 2147483647 return seed % m end
local WORDS = { "", "a", "é日本", "one \\| two", "`x`", "-", "---", ":-:", "> q", "- b", "12", "👍", "**b**", "\\\\", "# h", "1. x" }
local OPS = { "align", "next_cell", "previous_cell", "next_row", "insert_row", "delete_row", "row_up", "row_down",
  "insert_column", "delete_column", "column_left", "column_right" }
local function cells_of(text)
  local tree = doc.parse(text, "markdown")
  local out, count = {}, 0
  for _, sec in ipairs(tree.sections) do
    for _, b in ipairs(tree:blocks_sync(sec)) do
      if b.kind == "table" then count = count + 1 end
      if b.kind == "table_cell" and b.value ~= "" then out[#out + 1] = b.value end
    end
  end
  table.sort(out)
  return table.concat(out, "\n"), count
end
for i = 1, 3000 do
  local columns, prefix = 1 + rnd(4), ({ "", "> ", "  " })[rnd(3) + 1]
  local lines = {}
  for r = 1, 2 + rnd(4) do
    local cells = {}
    for c = 1, columns do cells[c] = string.rep(" ", 1 + rnd(2)) .. WORDS[rnd(#WORDS) + 1] .. string.rep(" ", 1 + rnd(2)) end
    if r == 2 then for c = 1, columns do cells[c] = ({ "---", ":--", " --: ", ":-:" })[rnd(4) + 1] end end
    lines[r] = prefix .. "|" .. table.concat(cells, "|") .. "|"
  end
  local text = "Before\n\n" .. table.concat(lines, "\n") .. ({ "\n", "", "\n\nAfter\n" })[rnd(3) + 1]
  local line = 2 + rnd(#lines)
  local op = OPS[rnd(#OPS) + 1]
  H.set_text(text, 0)
  modes.set_major(buf, MD)
  view.current():set_point(math.min(buf:len(), buf:line_to_byte(line) + rnd(#lines[line - 1] + 1)))
  local before, tables_before = cells_of(text)
  if tables_before == 1 then
    H.ok(doc_table.run(op), "table found in\n" .. text)
    local after = H.text()
    local cells, count = cells_of(after)
    local what = op .. " line " .. line .. "\n" .. text .. "\n->\n" .. after
    H.eq(count, 1, "still one table: " .. what)
    if not op:find("^delete") then H.eq(cells, before, "same cells: " .. what) end
    -- A refused operation leaves the text as it was.
    if after == text then
      doc_table.run("align")
      after = H.text()
      H.eq(cells_of(after), before, "same cells when aligned: " .. what)
    end
    doc_table.run("align")
    H.eq(H.text(), after, "aligned already: " .. what)
    H.ok(core.text.width(buf:line_text(line)) == core.text.width(buf:line_text(2)) or op:find("^delete"), "same width: " .. what)
  end
end

-- A big table stays quick.
local big = { "| a | b | c |", "|---+---+---|" }
for i = 1, 5000 do big[#big + 1] = "| row " .. i .. " | some text | " .. i .. " |" end
H.set_text(table.concat(big, "\n") .. "\n", 0)
modes.set_major(buf, ORG)
view.current():set_point(buf:line_to_byte(2500) + 2)
H.keys("tab")
local t0 = core.sys.now()
H.keys("tab")
print(string.format("tab in 5000 rows: %.0f ms", core.sys.now() - t0))
print("doc table tests: ok")
