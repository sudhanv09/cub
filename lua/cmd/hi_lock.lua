-- cmd.hi_lock: persistent buffer highlights (Emacs hi-lock): M-s h prefix.
--
-- Commands
--   highlight_symbol_at_point   M-s h .   highlight whole-word occurrences of the symbol at
--                                         point (literal smart case)
--                                          again: stop highlighting it
--   highlight_next_occurrence   M-s h n   to the next occurrence of the symbol at point,
--   highlight_previous_occurrence M-s h p  previous one; both wrap around
--   highlight_pattern           M-s h r   prompt "Highlight text" (C-u: "Highlight pattern")
--                                         for literal smart-case text or a Lua pattern per line
--   unhighlight_pattern         M-s h u   prompt "Remove highlight", completing over the
--                                         buffer's active queries, or remove all with C-u
--
-- Active patterns are buffer-local. Each new pattern takes the next rotating face from
-- hi_lock_1..hi_lock_4 (lua/faces.lua). Highlights live in decor namespace "hi_lock" on the
-- buffer; lua/view_spans.lua computes spans for the lines visible in windows showing it.
local commands = require "commands"
local buffer = require "buffer"
local view = require "view"
local echo = require "echo"
local prompt = require "prompt"
local view_spans = require "view_spans"
local config = require "config"
local sources = require "completion_sources"
local search = require "cmd.search"

local M = {}

local FACE_COUNT = 4

-- The data of a buffer: { patterns = { query, pattern_mode, symbol, face }, next_color }
local layer = view_spans.layer("hi_lock", function(buf, st, first, last, add)
  for line = first, last do
    local ls = buf:line_to_byte(line)
    local le = select(2, buf:line_bounds(line))
    local text = buf:read(ls, le - ls)
    for j = 1, #st.patterns do
      local p = st.patterns[j]
      for _, mt in ipairs(search.line_matches(text, p.query, p.pattern_mode, p.symbol) or {}) do
        if mt.finish > mt.start and not add(ls + mt.start, ls + mt.finish, p.face) then return end
      end
    end
  end
end)

local function add_pattern(buf, query, pattern_mode, symbol)
  local st = layer:get(buf) or { patterns = {}, next_color = 0 }
  for i = 1, #st.patterns do
    if st.patterns[i].query == query then
      echo.show("Already highlighted: " .. query)
      return st.patterns[i]
    end
  end
  st.next_color = st.next_color + 1
  local face = "hi_lock_" .. tostring((st.next_color - 1) % FACE_COUNT + 1)
  local p = {
    query = query,
    pattern_mode = pattern_mode and true or false,
    symbol = symbol and true or false,
    face = face,
  }
  st.patterns[#st.patterns + 1] = p
  layer:set(buf, st)
  return p
end

local function symbol_at(buf, pos)
  local s, e = require("things").symbol(buf, pos)
  if not s then
    echo.error("No symbol at point")
    return nil
  end
  return buf:read(s, e - s), s
end

-- Takes the pattern at `i` away.
local function drop(buf, st, i)
  table.remove(st.patterns, i)
  if #st.patterns == 0 then layer:remove(buf) else layer:set(buf, st) end
end

commands.define("highlight_symbol_at_point", function()
  local buf, v = buffer.current(), view.current()
  local query = symbol_at(buf, v:point())
  if not query then return end
  local st = layer:get(buf)
  for i, p in ipairs(st and st.patterns or {}) do
    if p.symbol and p.query == query then
      drop(buf, st, i)
      echo.show("Removed highlight: " .. query)
      return
    end
  end
  add_pattern(buf, query, false, true)
  echo.show("Highlighted " .. query)
end, "Highlight whole-word occurrences of the symbol at point, or stop highlighting it")

-- The start of the occurrence of `query` after `pos` (dir -1: before), going around the
-- ends of the buffer, and whether it did.
local function step(buf, query, pos, dir)
  local first, last = buf:line_range()
  local lo, hi = buf:bounds()
  local line, wrapped = buf:byte_to_line(pos), false
  -- One round more than there are lines: the first line again, without the limit of pos.
  for _ = first, last + 1 do
    local ls = buf:line_to_byte(line)
    local text = buf:read(ls, select(2, buf:line_bounds(line)) - ls)
    local matches = search.line_matches(text, query, false, true) or {}
    for i = dir > 0 and 1 or #matches, dir > 0 and #matches or 1, dir do
      local at = ls + matches[i].start
      if at >= lo and ls + matches[i].finish <= hi and (not pos or (at - pos) * dir > 0) then
        return at, wrapped
      end
    end
    line, pos = line + dir, nil
    if line > last or line < first then
      line, wrapped = dir > 0 and first or last, true
    end
  end
end

local function occurrence(n)
  local buf, v = buffer.current(), view.current()
  local query, pos = symbol_at(buf, v:point())
  if not query then return end
  local wrapped = false
  for _ = 1, math.abs(n) do
    local at, around = step(buf, query, pos, n > 0 and 1 or -1)
    if not at then return end
    pos, wrapped = at, wrapped or around
  end
  if n == 0 then return end
  v:set_point(pos)
  v:ensure_visible()
  if wrapped then echo.show("Wrapped") end
end

commands.define("highlight_next_occurrence", function()
  occurrence(commands.numeric_prefix(1))
end, "Move to the next occurrence of the symbol at point, around the end of the buffer")

commands.define("highlight_previous_occurrence", function()
  occurrence(-commands.numeric_prefix(1))
end, "Move to the previous occurrence of the symbol at point, around the start of the buffer")

commands.define("highlight_pattern", function()
  local buf = buffer.current()
  local pattern_mode = commands.prefix_arg ~= nil
  local label = pattern_mode and "Highlight pattern" or "Highlight text"
  local query = search.read_query(label, pattern_mode)
  if query == nil or query == "" then return end
  add_pattern(buf, query, pattern_mode, false)
  echo.show("Highlighted " .. query)
end, "Highlight literal text (C-u: Lua pattern) across the buffer")

commands.define("unhighlight_pattern", function()
  local buf = buffer.current()
  local st = layer:get(buf)
  if not st then
    echo.show("No highlights to remove")
    return
  end
  if commands.prefix_arg ~= nil then
    layer:remove(buf)
    echo.show("Removed all highlights")
    return
  end
  local labels = {}
  for i = 1, #st.patterns do labels[i] = st.patterns[i].query end
  local query = prompt.read("Remove highlight", {
    source = sources.names(function() return labels end),
  })
  if query == nil or query == "" then return end
  for i = 1, #st.patterns do
    if st.patterns[i].query == query then
      drop(buf, st, i)
      echo.show("Removed highlight: " .. query)
      return
    end
  end
  echo.error("Not highlighted: " .. query)
end, "Remove one highlight (completing over active ones) or all with C-u")

return M
