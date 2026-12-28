-- cmd.doc_table: editing tables in Org and Markdown. Every command leaves the table aligned.
--
-- In a table the keys of cmd.doc_edit do this instead (run is called there):
--   TAB / S-TAB       next / previous cell; after the last one a new row
--   RET               the cell below; a new row at the end of a block of rows. Before the first
--                     cell or after the last bar of a line it is an ordinary newline
--   M-Left / M-Right  move the column        M-S-Left / M-S-Right  delete / insert a column
--   M-Up / M-Down     move the row           C-c C-c               align
-- Commands
--   doc_table_delete_row   M-S-Up     delete the row (goes to the kill ring)
--   doc_table_insert_row   M-S-Down   insert a row above
--   doc_table_insert_rule  C-c -      insert a horizontal line below (Org)
--
-- In Markdown, lines of "| a | b |" without a "| --- |" line get one from any of these but RET.
-- API
--   doc_table.run(op) -> bool         runs an operation of doc.table on the table at point; false
--                                     when point is in none
--   doc_table.in_table(buf, line) -> bool
local buffer = require "buffer"
local commands = require "commands"
local doc = require "doc"
local echo = require "echo"
local edit = require "edit"
local hooks = require "hooks"
local narrow = require "narrow"
local tables = require "doc.table"
local view = require "view"

local M = {}

local BAR_LINE = "^[ \t>]*|.*|[ \t]*$"

-- The table holding `line`: { first, last (lines of its rows), markdown, prefix, formulas,
-- no_delimiter }, or nil.
local function table_at(buf, line)
  if buf.major_mode ~= "markdown-mode" and buf.major_mode ~= "org-mode" then return nil end
  -- Most lines are in no table; that much can be told without the document.
  if not buf:line_text(line):find("[|%-]") then return nil end
  local tree = doc.for_buffer(buf):tree()
  local markdown = tree.format == "markdown"
  if tree.finish_pending then tree:finish_pending() end
  local sec = tree:section_at_line(line)
  if not sec then return nil end
  local top = tree:line_start_of(sec)
  for _, b in ipairs(tree:blocks_sync(sec) or {}) do
    local first, last = top + (b.body_line or b.line), top + b.end_line - 1
    if line >= first and line <= last then
      -- Up to the bar: a bullet or quote marks, then spaces.
      local function prefix()
        local at = tree:start_of(sec) + (b.body_start or b.start) - buf:line_to_byte(first)
        return at + #buf:line_text(first):match("^[ \t]*", at + 1)
      end
      if b.kind == "table" then
        local rows_end = first + #b.rows - (markdown and 0 or 1)
        if line > rows_end then return nil end
        return { first = first, last = rows_end, markdown = markdown, prefix = prefix(), formulas = last > rows_end }
      elseif markdown and b.kind == "paragraph" then
        -- Right below a table it would not become one.
        if first > 0 and buf:line_text(first - 1):find("|", 1, true) then return nil end
        local before = prefix()
        local _, quotes = buf:line_text(first):sub(1, before):gsub(">", "")
        for l = first, last do
          local text = buf:line_text(l)
          if l == first then
            text = text:sub(before + 1)
          else
            -- A line that has left the quote or list item only continues its text.
            local own = text:match("^[ \t>]*")
            if select(2, own:gsub(">", "")) ~= quotes or #own < before then return nil end
          end
          if not text:find(BAR_LINE) then return nil end
        end
        return { first = first, last = last, markdown = true, prefix = before, no_delimiter = true }
      end
    end
  end
end

function M.in_table(buf, line) return table_at(buf, line) ~= nil end

-- Makes lines [first, last] of buf read `lines`, touching only what differs.
local function write_lines(buf, first, last, lines)
  local same = math.min(#lines, last - first + 1)
  for i = 1, same do
    local s, e = buf:line_bounds(first + i - 1)
    edit.replace_changed(buf, s, e, lines[i])
  end
  if #lines > same then
    local _, e = buf:line_bounds(first + same - 1)
    edit.insert(buf, e, "\n" .. table.concat(lines, "\n", same + 1))
  elseif first + same <= last then
    local s, _ = buf:line_bounds(first)
    local _, e = buf:line_bounds(last)
    if same > 0 then
      _, s = buf:line_bounds(first + same - 1)
    elseif last + 1 < buf:line_count() then
      e = e + 1
    end
    edit.delete(buf, s, e)
  end
end

-- Operations that would leave #+TBLFM formulas pointing at other cells.
local MOVES_CELLS = {
  insert_row = true, delete_row = true, row_up = true, row_down = true, insert_column = true,
  delete_column = true, column_left = true, column_right = true, insert_rule = true,
}

function M.run(op, at)
  local v = view.current()
  local buf = v.buf
  local pos = v:point()
  local line = buf:byte_to_line(pos)
  at = at or table_at(buf, line)
  if not at then return false end
  if buf.read_only then
    echo.error("Buffer is read-only")
    return true
  end
  local lo, hi = narrow.bounds(buf)
  local s = buf:line_bounds(at.first)
  local _, e = buf:line_bounds(at.last)
  if s < lo or e > hi then
    echo.error("Outside narrowed region")
    return true
  end
  if at.formulas and MOVES_CELLS[op] then
    echo.error("This table has formulas (#+TBLFM); cub cannot adjust them, so rows and columns stay")
    return true
  end
  local old = {}
  for l = at.first, at.last do old[#old + 1] = buf:line_text(l) end
  local t = tables.parse(old, at)
  local r, c, offset = tables.locate(t, line - at.first + 1, pos - buf:line_to_byte(line))
  local new_r, new_c = tables.ops[op](t, r, c)
  if not new_r then
    echo.error(new_c)
    return true
  end
  if op == "delete_row" then require("cmd.kill").kill(old[line - at.first + 1] .. "\n") end
  if #t.rows == 0 then
    write_lines(buf, at.first, at.last, {})
    v:set_point(math.min(s, buf:len()))
    return true
  end
  local lines, place = tables.draw(t)
  write_lines(buf, at.first, at.last, lines)
  local to_line, col, length = place(new_r, new_c)
  -- Moving a row or column takes point along in its cell; going to another cell starts it.
  local stays = op == "align" or op:find("^row_") or op:find("^column_")
  v:set_point(buf:line_to_byte(at.first + to_line - 1) + col + (stays and math.min(offset, length) or 0))
  v:ensure_visible()
  return true
end

-- RET is a newline before the first cell, after the last bar, and in lines that only look like a
-- Markdown table so far ("|x| + |y|" can be prose); TAB makes those one.
hooks.add("newline", function(_, buf, v)
  if v:selection() then return end
  local pos = v:point()
  local line = buf:byte_to_line(pos)
  local text = buf:line_text(line)
  local col = pos - buf:line_to_byte(line)
  if text:sub(col + 1):find("^[ \t]*$") then return end
  local at = table_at(buf, line)
  if not at or at.no_delimiter then return end
  if col <= (line == at.first and at.prefix or #text:match("^[ \t>]*")) then return end
  return M.run("next_row", at)
end)

local function command(name, op, description)
  commands.define(name, function()
    if not M.run(op) then echo.show("Not in a table") end
  end, description)
end

command("doc_table_delete_row", "delete_row", "Delete the table row at point")
command("doc_table_insert_row", "insert_row", "Insert a table row above point")
command("doc_table_insert_rule", "insert_rule", "Insert a horizontal line below the table row at point")

return M
