-- doc.table: Org and Markdown tables as rows of cells: read, change, draw aligned. Pure.
--
-- API
--   T.parse(lines, opts) -> t
--       lines of the table without line ends. opts = { markdown, prefix (length of what stands
--       before the first row: a list bullet, quote marks), no_delimiter (Markdown: the lines have
--       no "| --- |" line yet; drawing adds it) }.
--       t = { rows, columns, markdown, align (Markdown) }; a row is { cell, ... } or { rule = true }.
--       The delimiter line of Markdown is not a row.
--   T.locate(t, line, col) -> r, c, offset   the cell at byte `col` of line `line` (1-based) as
--       parsed, and the offset into its text
--   T.draw(t) -> lines, place   place(r, c) -> line, byte column of the cell's text, its length
--   T.ops[name](t, r, c) -> r, c | nil, reason   changes t, returns the cell to go to:
--       align, next_cell, previous_cell, next_row, insert_row, delete_row, row_up, row_down,
--       insert_column, delete_column, column_left, column_right, insert_rule
--
-- Nothing in a cell is ever dropped: rows longer than the header get columns, and only a line
-- that starts with "|-" and holds nothing but rule characters is a rule.
local core = require "core"

local M = {}

-- The cells of a line behind its prefix: { text, start (byte offset of the text), left (offset of
-- the cell behind its bar) }.
local function split(line, from, markdown)
  local bars = {}
  local i = from + 1
  while i <= #line do
    local b = line:byte(i)
    if b == 92 and markdown then i = i + 1 -- an escaped bar belongs to the text
    elseif b == 124 then bars[#bars + 1] = i end
    i = i + 1
  end
  local cells = {}
  local function add(left, right)
    local lead, text = line:sub(left + 1, right):match("^([ \t]*)(.-)[ \t\r]*$")
    if text == "" then lead = lead:sub(1, 1) end
    cells[#cells + 1] = { text = text, start = left + #lead, left = left }
  end
  local leading = bars[1] and bars[1] == line:find("%S", from + 1)
  local left = leading and bars[1] or from
  for k = leading and 2 or 1, #bars do
    add(left, bars[k] - 1)
    left = bars[k]
  end
  if line:find("%S", left + 1) or #cells == 0 then add(left, #line) end
  return cells
end

local function is_rule(line) return line:find("^[ \t]*|%-[%-+|: \t\r]*$") ~= nil end

local function delimiter_align(line, from)
  local align = {}
  for i, cell in ipairs(split(line, from, true)) do
    local left, right = cell.text:find("^:") ~= nil, cell.text:find(":$") ~= nil
    align[i] = left and right and "center" or left and "left" or right and "right" or "none"
  end
  return align
end

function M.parse(lines, opts)
  local t = { rows = {}, columns = 1, markdown = opts.markdown, prefixes = {}, found = {}, row_of = {} }
  local delimiter = opts.markdown and not opts.no_delimiter and 2 or nil
  if opts.markdown then t.align = {} end
  local rule_columns = 1
  for i, line in ipairs(lines) do
    local from = i == 1 and opts.prefix or #line:match(opts.markdown and "^[ \t>]*" or "^[ \t]*")
    if i == delimiter then
      t.align = delimiter_align(line, from)
      t.delimiter_prefix = line:sub(1, from)
      t.columns = math.max(t.columns, #t.align)
      t.row_of[i] = 1
    else
      local r = #t.rows + 1
      t.row_of[i] = r
      t.prefixes[r] = line:sub(1, from)
      if not opts.markdown and is_rule(line) then
        local _, joints = line:gsub("[%d%-: \t]*[+|]", "")
        t.rows[r] = { rule = true }
        rule_columns = math.max(rule_columns, joints - (line:find("[+|][ \t\r]*$") and 1 or 0))
      else
        local cells = split(line, from, opts.markdown)
        local row = {}
        for c, cell in ipairs(cells) do row[c] = cell.text end
        t.rows[r], t.found[i] = row, cells
        t.columns = math.max(t.columns, #row)
      end
    end
  end
  -- Rules only say how many columns there are when nothing else does.
  if not next(t.found) then t.columns = rule_columns end
  for _, row in ipairs(t.rows) do
    if not row.rule then
      for c = #row + 1, t.columns do row[c] = "" end
    end
  end
  return t
end

function M.locate(t, line, col)
  local r = t.row_of[line]
  local cells = t.found[line]
  if not cells then return r, 1, 0 end
  local c = 1
  for i, cell in ipairs(cells) do
    if col >= cell.left then c = i end
  end
  return r, c, math.max(0, math.min(col - cells[c].start, #cells[c].text))
end

---------------------------------------------------------------------------
-- Drawing
---------------------------------------------------------------------------

local function is_number(s)
  s = s:lower()
  return s:find("^[<>]?[%-+^.%d]*%d[%-+^.%dedx()%%:]*$") ~= nil
    or s:find("^[<>]?[%-+]?0x[%x.]+$") ~= nil
    or s:find("^[<>]?[%-+]?%d+#[%w.]+$") ~= nil
    or s == "nan" or s:find("^[%-+u]?inf$") ~= nil
end

local COOKIE = { l = "left", r = "right", c = "center" }

-- Org: right when at least half of a column's cells are numbers, unless a <l>, <r> or <c> says.
local function org_align(t, c)
  local filled, numbers = 0, 0
  for _, row in ipairs(t.rows) do
    local cell = row[c]
    if cell and cell ~= "" then
      local cookie = cell:match("^<([lrc])%d*>$")
      if cookie then return COOKIE[cookie] end
      filled = filled + 1
      if is_number(cell) then numbers = numbers + 1 end
    end
  end
  return filled > 0 and numbers * 2 >= filled and "right" or "left"
end

function M.draw(t)
  local width, align = {}, {}
  for c = 1, t.columns do
    local w = t.markdown and 3 or 1
    for _, row in ipairs(t.rows) do
      if not row.rule then w = math.max(w, core.text.width(row[c])) end
    end
    width[c] = w
    align[c] = t.markdown and (t.align[c] or "none") or org_align(t, c)
  end
  local lines, starts, line_of = {}, {}, {}
  local last_prefix = t.prefixes[#t.prefixes] or ""
  if t.markdown and #t.prefixes == 1 then last_prefix = t.delimiter_prefix or last_prefix:gsub("[^ \t>]", " ") end
  for r, row in ipairs(t.rows) do
    -- A row keeps the prefix of its place, not of its text: the first one may hold a bullet.
    local prefix = t.prefixes[r] or last_prefix
    local parts, at = { prefix, "|" }, #prefix + 1
    starts[r] = {}
    for c = 1, t.columns do
      if row.rule then
        parts[#parts + 1] = string.rep("-", width[c] + 2) .. (c < t.columns and "+" or "|")
      else
        local space = width[c] - core.text.width(row[c])
        local before = align[c] == "right" and space or align[c] == "center" and math.floor(space / 2) or 0
        parts[#parts + 1] = string.rep(" ", before + 1) .. row[c] .. string.rep(" ", space - before + 1) .. "|"
        -- An empty cell is typed into from its left.
        starts[r][c] = at + 1 + (row[c] ~= "" and before or 0)
        at = at + #parts[#parts]
      end
    end
    lines[#lines + 1] = table.concat(parts)
    line_of[r] = #lines
    if t.markdown and r == 1 then
      local marks = { t.delimiter_prefix or (prefix:gsub("[^ \t>]", " ")), "|" }
      for c = 1, t.columns do
        local a = align[c]
        marks[#marks + 1] = " " .. ((a == "left" or a == "center") and ":" or "-")
          .. string.rep("-", width[c] - 2) .. ((a == "right" or a == "center") and ":" or "-") .. " |"
      end
      lines[#lines + 1] = table.concat(marks)
    end
  end
  return lines, function(r, c)
    local row = t.rows[r]
    if row.rule then return line_of[r], #(t.prefixes[r] or last_prefix) + 1, 0 end
    return line_of[r], starts[r][c], #row[c]
  end
end

---------------------------------------------------------------------------
-- Changes
---------------------------------------------------------------------------

local function blank_row(t)
  local row = {}
  for c = 1, t.columns do row[c] = "" end
  return row
end

local function data_row(t, from, step)
  local r = from + step
  while t.rows[r] and t.rows[r].rule do r = r + step end
  return t.rows[r] and r or nil
end

local function move_row(t, r, c, step)
  if not t.rows[r + step] then return nil, "The row cannot go further" end
  t.rows[r], t.rows[r + step] = t.rows[r + step], t.rows[r]
  return r + step, c
end

local function move_column(t, r, c, step)
  local to = c + step
  if t.rows[r].rule then return nil, "Not in a cell" end
  if to < 1 or to > t.columns then return nil, "The column cannot go further" end
  for _, row in ipairs(t.rows) do
    if not row.rule then row[c], row[to] = row[to], row[c] end
  end
  if t.align then t.align[c], t.align[to] = t.align[to] or "none", t.align[c] or "none" end
  return r, to
end

local ops = {}
M.ops = ops

function ops.align(_, r, c) return r, c end

function ops.next_cell(t, r, c)
  if not t.rows[r].rule and c < t.columns then return r, c + 1 end
  local below = data_row(t, r, 1)
  if below then return below, 1 end
  table.insert(t.rows, r + 1, blank_row(t))
  return r + 1, 1
end

function ops.previous_cell(t, r, c)
  if not t.rows[r].rule and c > 1 then return r, c - 1 end
  local above = data_row(t, r, -1)
  if not above then return nil, "This is the first cell" end
  return above, t.columns
end

function ops.next_row(t, r, c)
  local below = t.rows[r + 1]
  if not below or below.rule then table.insert(t.rows, r + 1, blank_row(t)) end
  return r + 1, c
end

function ops.insert_row(t, r)
  -- Above the header of Markdown there is no place for a row.
  if t.markdown and r == 1 then r = 2 end
  table.insert(t.rows, r, blank_row(t))
  return r, 1
end

function ops.delete_row(t, r, c)
  if t.markdown and r == 1 then return nil, "The header row cannot be deleted" end
  table.remove(t.rows, r)
  return math.min(r, #t.rows), c
end

function ops.row_up(t, r, c) return move_row(t, r, c, -1) end
function ops.row_down(t, r, c) return move_row(t, r, c, 1) end
function ops.column_left(t, r, c) return move_column(t, r, c, -1) end
function ops.column_right(t, r, c) return move_column(t, r, c, 1) end

function ops.insert_column(t, r, c)
  for _, row in ipairs(t.rows) do
    if not row.rule then table.insert(row, c, "") end
  end
  if t.align then
    for i = #t.align + 1, c - 1 do t.align[i] = "none" end
    table.insert(t.align, c, "none")
  end
  t.columns = t.columns + 1
  return r, c
end

function ops.delete_column(t, r, c)
  if t.rows[r].rule then return nil, "Not in a cell" end
  if t.columns == 1 then return nil, "The only column cannot be deleted" end
  for _, row in ipairs(t.rows) do
    if not row.rule then table.remove(row, c) end
  end
  if t.align then table.remove(t.align, c) end
  t.columns = t.columns - 1
  return r, math.min(c, t.columns)
end

function ops.insert_rule(t, r, c)
  if t.markdown then return nil, "Markdown tables have one line under the header, no others" end
  table.insert(t.rows, r + 1, { rule = true })
  return r, c
end

return M
