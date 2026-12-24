-- org_table_compare.lua: compare table commands with Emacs Org 9.7 on random tables: the text and
-- the cell point ends in. Both sides align after each command (Emacs does not after all of them).
-- Run from the repo root:  ./build/cub --batch scripts/org_table_compare.lua
-- Environment: COUNT (default 400), SEED (default 1, not 0).
local H = dofile("test/lua/helpers.lua")
local modes = require "modes"
local view = require "view"
local doc_table = require "cmd.doc_table"
local tables = require "doc.table"

local COUNT = tonumber(os.getenv("COUNT") or "400")
local seed = tonumber(os.getenv("SEED") or "1")
local function rnd(m)
  seed = seed * 48271 % 2147483647
  return seed % m
end

local CELLS = { "", "", "a", "word", "two words", "é日本", "12", "3.5", "-7", "1e5", "0x1F", "12%", ">3", "x+y",
  "<r>", "<c>", "<l5>", "TODO", "*bold*", "=a+b=", "nan", "12 cm", "- ", "+", "👍 ok", "2026-12-24" }
local OPS = { "align", "next_cell", "previous_cell", "next_row", "insert_row", "delete_row", "row_up", "row_down",
  "insert_column", "delete_column", "column_left", "column_right", "insert_rule" }

local function random_table()
  local columns, indent = 1 + rnd(4), ({ "", "", "  " })[rnd(3) + 1]
  local lines, data = {}, false
  local n = 1 + rnd(6)
  for i = 1, n do
    if rnd(4) == 0 and (data or i < n) then
      lines[#lines + 1] = indent .. ({ "|-", "|---+---|", "|--" })[rnd(3) + 1]
    else
      data = true
      local cells = {}
      for c = 1, math.max(1, columns - (rnd(5) == 0 and 1 or 0)) do
        cells[c] = string.rep(" ", rnd(3)) .. CELLS[rnd(#CELLS) + 1] .. string.rep(" ", rnd(3))
        -- A line that starts with "|-" is a rule for Emacs whatever follows; cub keeps the data.
        if c == 1 and cells[c]:find("^%-") then cells[c] = " " .. cells[c] end
      end
      lines[#lines + 1] = indent .. "|" .. table.concat(cells, "|") .. (rnd(6) == 0 and cells[#cells]:find("%S") and "" or "|")
    end
  end
  return lines, columns
end

local tmp = os.tmpname()
os.remove(tmp)
os.execute("mkdir -p '" .. tmp .. "'")
local cases = {}
for i = 1, COUNT do
  local lines, columns = random_table()
  local before = rnd(3) == 0 and "Text\n" or ""
  local after = ({ "", "\n", "\nText after\n", "\n\n* Heading\n" })[rnd(4) + 1]
  local case = {
    text = before .. table.concat(lines, "\n") .. after, op = OPS[rnd(#OPS) + 1],
    line = rnd(#lines) + 1 + (before ~= "" and 1 or 0), cell = rnd(columns) + 1, path = string.format("%s/%05d.org", tmp, i),
    first = before ~= "" and 2 or 1,
  }
  -- On a rule Emacs takes a nearby row's column, and it empties a table when its only column is
  -- deleted; cub refuses both.
  local on_rule = lines[case.line - case.first + 1]:find("^%s*|%-")
  if case.op:find("column") and (on_rule or case.op == "delete_column" and columns == 1) then case.op = "align" end
  local f = assert(io.open(case.path, "wb"))
  f:write(case.text)
  f:close()
  cases[i] = case
end
-- When Emacs crashes on a case, it goes on with the next one.
local where, answered, crashed = {}, 0, 0
while answered < COUNT do
  local manifest = assert(io.open(tmp .. "/manifest", "w"))
  for i = answered + 1, COUNT do
    local c = cases[i]
    manifest:write(c.path, "\t", c.op, "\t", c.line, "\t", c.cell, "\n")
  end
  manifest:close()
  os.execute(string.format("emacs --batch -Q -l scripts/org_table_oracle.el -- '%s/manifest' '%s/out' >/dev/null 2>'%s/err'",
    tmp, tmp, tmp))
  local f = io.open(tmp .. "/out", "rb")
  for line in (f and f:read("*a") or ""):gmatch("[^\n]+") do
    local path, rest = line:match("^(.-)\t(.*)$")
    where[path] = rest
    answered = answered + 1
  end
  if f then f:close() end
  os.remove(tmp .. "/out")
  if answered < COUNT then
    answered, crashed = answered + 1, crashed + 1
    if crashed > 20 then error("Emacs does not run: see " .. tmp .. "/err", 0) end
  end
end

local buf = H.buf()
modes.set_major(buf, "org-mode")
local bad = 0
for i, c in ipairs(cases) do if where[c.path] then
  H.set_text(c.text, 0)
  local v = view.current()
  -- Put point into the wanted cell of the aligned table, as the other side does.
  v:set_point(buf:line_to_byte(c.line - 1))
  doc_table.run("align")
  local function parsed()
    local lines, l = {}, c.first - 1
    while l < buf:line_count() and buf:line_text(l):find("^%s*|") do
      lines[#lines + 1] = buf:line_text(l)
      l = l + 1
    end
    return tables.parse(lines, { prefix = #(lines[1] or ""):match("^%s*") })
  end
  local t = parsed()
  local _, place = tables.draw(t)
  local r = c.line - c.first + 1
  local _, col = place(r, math.min(c.cell, t.columns))
  v:set_point(buf:line_to_byte(c.line - 1) + col)
  doc_table.run(c.op)
  local text = H.text()
  local f = assert(io.open(c.path, "rb"))
  local want = f:read("*a")
  f:close()
  local line = buf:byte_to_line(v:point())
  local got_where = (line + 1) .. "\t0"
  if buf:line_text(line):find("^%s*|[^-]") then
    local pt = parsed()
    local _, pc = tables.locate(pt, line - c.first + 2, v:point() - buf:line_to_byte(line))
    got_where = (line + 1) .. "\t" .. pc
  end
  -- After a deletion, and on a rule, Emacs leaves point where the text happened to be.
  local place_ok = c.op:find("^delete") or c.op == "insert_rule" or where[c.path] == "error" or c.cell > t.columns
    or where[c.path]:find("\t0$") or where[c.path] == got_where
  -- The final newline Emacs adds when it touches the end of the buffer is not compared.
  -- The only column again (seen once the table is parsed), and a rule after an unfinished last
  -- line, which Emacs puts on that same line.
  local known = c.op == "delete_column" and t.columns == 1 or c.op:find("column") and c.cell > t.columns
    or c.op == "insert_rule" and r == #t.rows and not c.text:find("\n$") and buf:line_count() == c.first + #t.rows
  if not known and (text:gsub("\n$", "") ~= want:gsub("\n$", "") or not place_ok) then
    bad = bad + 1
    if bad <= 6 then
      print(string.format("DIFFERS %d %s line %d cell %d\n%s\nemacs (%s):\n%s\ncub (%s):\n%s\n----", i, c.op, c.line, c.cell,
        c.text, (tostring(where[c.path]):gsub("\t", " ")), want, (got_where:gsub("\t", " ")), text))
    end
  end
end end
print(string.format("table operations: %d of %d as in Emacs%s", COUNT - crashed - bad, COUNT - crashed,
  crashed > 0 and " (Emacs crashed on " .. crashed .. ")" or ""))
os.execute("rm -rf '" .. tmp .. "'")
if bad > 0 then error("tables differ from Emacs", 0) end
