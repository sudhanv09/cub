-- cmd.hi_lock: persistent buffer highlights (Emacs hi-lock): M-s h prefix.
--
-- Commands
--   highlight_symbol_at_point   M-s h .   highlight whole-word occurrences of the symbol at
--                                         point (literal smart case)
--   highlight_pattern           M-s h r   prompt "Highlight text" (C-u: "Highlight pattern")
--                                         for literal smart-case text or a Lua pattern per line
--   unhighlight_pattern         M-s h u   prompt "Remove highlight", completing over the
--                                         buffer's active queries, or remove all with C-u
--
-- Active patterns are buffer-local. Each new pattern takes the next rotating face from
-- hi_lock_1..hi_lock_4 (lua/faces.lua). Highlights live in decor namespace "hi_lock" on the
-- buffer; spans are computed only for the lines visible in windows showing it and are
-- refreshed by the post_event hook when the text, scroll position, window size or active
-- patterns change, so a 10 MB buffer only scans its visible lines.
local commands = require "commands"
local buffer = require "buffer"
local view = require "view"
local decor = require "decor"
local echo = require "echo"
local hooks = require "hooks"
local prompt = require "prompt"
local window = require "window"
local config = require "config"
local sources = require "completion_sources"
local search = require "cmd.search"

local M = {}

local NS = "hi_lock"
local FACE_COUNT = 4
local MAX_SPANS = 2000

-- buf -> { patterns = { query, pattern_mode, symbol, face }, next_color, gen, cache }
local states = setmetatable({}, { __mode = "k" })

local function state_of(buf)
  local st = states[buf]
  if not st then
    st = { patterns = {}, next_color = 0, gen = 0, cache = nil }
    states[buf] = st
  end
  return st
end

local function refresh(buf, st)
  if not buf.alive then
    states[buf] = nil
    return
  end
  local views = {}
  for _, w in ipairs(window.list()) do
    local v = w.view
    if v.buf == buf then views[#views + 1] = v end
  end
  if #views == 0 then
    if st.cache ~= nil then
      st.cache = nil
      decor.clear(buf, NS)
    end
    return
  end
  local parts = { tostring(buf.gen or 0), tostring(st.gen) }
  local ranges = {}
  local line_count = buf:line_count()
  for i = 1, #views do
    local v = views[i]
    local vis = math.max(v:visible_lines(), 1)
    local first = math.max(0, v.scroll_line)
    if v.follow then
      local line = buf:byte_to_line(math.min(v:point(), buf:len()))
      if line < first then
        first = line
      elseif line > first + vis - 1 then
        first = line - vis + 1
      end
    end
    local last = math.min(first + vis - 1, line_count - 1)
    parts[#parts + 1] = string.format("%s:%d:%d", tostring(v.id), first, last)
    if last >= first then ranges[#ranges + 1] = { first, last } end
  end
  local sig = table.concat(parts, "|")
  if st.cache == sig then return end
  st.cache = sig
  if #st.patterns == 0 then
    decor.clear(buf, NS)
    return
  end
  table.sort(ranges, function(a, b) return a[1] < b[1] end)
  local merged = {}
  for i = 1, #ranges do
    local r = ranges[i]
    local last = merged[#merged]
    if last and r[1] <= last[2] + 1 then
      if r[2] > last[2] then last[2] = r[2] end
    else
      merged[#merged + 1] = { r[1], r[2] }
    end
  end
  local spans = {}
  local total = 0
  for i = 1, #merged do
    local first, last = merged[i][1], merged[i][2]
    for line = first, last do
      local ls = buf:line_to_byte(line)
      local le = select(2, buf:line_bounds(line))
      local text = buf:read(ls, le - ls)
      for j = 1, #st.patterns do
        local p = st.patterns[j]
        local matches = search.line_matches(text, p.query, p.pattern_mode, p.symbol)
        if matches then
          for k = 1, #matches do
            local mt = matches[k]
            if mt.finish > mt.start then
              spans[#spans + 1] = { start = ls + mt.start, finish = ls + mt.finish, face = p.face }
              total = total + 1
              if total >= MAX_SPANS then break end
            end
          end
        end
        if total >= MAX_SPANS then break end
      end
      if total >= MAX_SPANS then break end
    end
    if total >= MAX_SPANS then break end
  end
  decor.set(buf, NS, spans)
end

hooks.add("post_event", function()
  for buf, st in pairs(states) do
    if buf.alive and #st.patterns > 0 then refresh(buf, st) end
  end
end)

hooks.add("after_change", function(buf)
  local st = states[buf]
  if st and #st.patterns > 0 then refresh(buf, st) end
end)

hooks.add("buffer_killed", function(buf)
  states[buf] = nil
end)

local function add_pattern(buf, query, pattern_mode, symbol)
  local st = state_of(buf)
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
  st.gen = st.gen + 1
  st.cache = nil
  refresh(buf, st)
  return p
end

local function symbol_bounds(buf, pos)
  local len = buf:len()
  local function ch_at(p) return buf:read(p, buf:next_char(p) - p) end
  local start, finish = pos, pos
  if pos < len and config.word_char(ch_at(pos)) then
    while finish < len and config.word_char(ch_at(finish)) do finish = buf:next_char(finish) end
    while start > 0 do
      local p = buf:prev_char(start)
      if not config.word_char(buf:read(p, start - p)) then break end
      start = p
    end
  else
    while start > 0 do
      local p = buf:prev_char(start)
      if not config.word_char(buf:read(p, start - p)) then break end
      start = p
    end
    finish = pos
  end
  if finish > start then return start, finish end
  return nil
end

commands.define("highlight_symbol_at_point", function()
  local buf, v = buffer.current(), view.current()
  local s, e = symbol_bounds(buf, v:point())
  if not s then
    echo.error("No symbol at point")
    return
  end
  local query = buf:read(s, e - s)
  add_pattern(buf, query, false, true)
  echo.show("Highlighted " .. query)
end, "Highlight whole-word occurrences of the symbol at point")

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
  local st = states[buf]
  if not st or #st.patterns == 0 then
    echo.show("No highlights to remove")
    return
  end
  if commands.prefix_arg ~= nil then
    st.patterns = {}
    st.next_color = 0
    st.gen = st.gen + 1
    st.cache = nil
    decor.clear(buf, NS)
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
      table.remove(st.patterns, i)
      st.gen = st.gen + 1
      st.cache = nil
      if #st.patterns == 0 then
        st.next_color = 0
        decor.clear(buf, NS)
      else
        refresh(buf, st)
      end
      echo.show("Removed highlight: " .. query)
      return
    end
  end
  echo.error("Not highlighted: " .. query)
end, "Remove one highlight (completing over active ones) or all with C-u")

return M
