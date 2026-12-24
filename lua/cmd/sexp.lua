-- cmd.sexp: bracket- and quote-aware sexp navigation.
--
-- Brackets () [] {} nest and must match; strings are delimited by ", ' or ` with backslash
-- escapes; an apostrophe directly after a symbol character (as in don't) does not start a
-- string. A symbol is a run of config.word_char characters plus "_". String state is decided
-- by scanning the current line from its start, so strings do not span lines (a documented
-- limit: a multi-line string is not tracked across lines).
--
-- Commands
--   forward_sexp       C-M-f      move forward over one sexp (prefix N; negative backward)
--   backward_sexp      C-M-b      move backward over one sexp (prefix N; negative forward)
--   backward_up_list   C-M-u      move backward out of one level of brackets (prefix N)
--   down_list          C-M-d      move forward down one level of brackets (prefix N)
--   kill_sexp          C-M-k      kill the sexp after point (prefix N; negative backward)
--   mark_sexp          C-M-SPC    set the mark at the end of the next sexp; repeated calls
--                                 extend the region
--   slurp_forward      C-)        the brackets around point take in the next expression
--                      C-c s )
--   slurp_backward     C-(        ... take in the previous one
--                      C-c s (
--   barf_forward       C-}        ... put their last expression out
--                      C-c s }
--   barf_backward      C-{        ... put their first expression out
--                      C-c s {
--   raise_sexp         C-c s r    the expression at or after point replaces the brackets
--                                 around it
--   split_sexp         M-S-s      split the brackets or string around point in two
--                      C-c s s
--   join_sexps         M-S-j      join the two lists or strings on both sides of point
--                      C-c s j
-- These take a prefix N (repeat N times, its sign ignored), are one undo step, and keep point
-- at the same text. A string point is inside counts as the pair around it; it never comes to
-- span lines, and nothing that would end it early goes into it or out of it. Splicing (removing
-- the brackets around point) is delete_pair in cmd.text.
-- Errors echo on the echo line and leave point unchanged. At the buffer start/end with no
-- sexp to cross, motion commands stay put.
-- M.bind(map)
local commands = require "commands"
local keymap = require "keymap"
local buffer = require "buffer"
local view = require "view"
local edit = require "edit"
local config = require "config"
local kill = require "cmd.kill"
local echo = require "echo"

local M = {}

local CHUNK = 65536
local CLOSER_OF = { [40] = 41, [91] = 93, [123] = 125 } -- ( [ {
local OPENER_OF = { [41] = 40, [93] = 91, [125] = 123 } -- ) ] }

kill.kill_commands.kill_sexp = true

local function symbol_char(ch)
  return ch == "_" or config.word_char(ch)
end

-- Reads full UTF-8 characters forward from start to limit, in chunks.
local function new_char_reader(buf, start, limit)
  local r = { buf = buf, pos = start, limit = limit, chunk = "", chunk_start = start, i = 1 }
  local function refill(self)
    if self.pos >= self.limit then return false end
    local n = math.min(CHUNK, self.limit - self.pos)
    local chunk = self.buf:read(self.pos, n)
    if self.pos + n < self.limit then
      local k = #chunk
      while k > 1 and chunk:byte(k) >= 128 and chunk:byte(k) <= 191 do k = k - 1 end
      local b = chunk:byte(k)
      local expected = b >= 240 and 4 or b >= 224 and 3 or b >= 192 and 2 or 1
      if k + expected - 1 > #chunk then chunk = chunk:sub(1, k - 1) end
    end
    if #chunk == 0 then return false end
    self.chunk = chunk
    self.chunk_start = self.pos
    self.i = 1
    self.pos = self.pos + #chunk
    return true
  end
  function r:next()
    if self.i > #self.chunk then
      if not refill(self) then return nil, self.pos end
    end
    local b = self.chunk:byte(self.i)
    local len = b >= 240 and 4 or b >= 224 and 3 or b >= 192 and 2 or 1
    local ch = self.chunk:sub(self.i, self.i + len - 1)
    local abs = self.chunk_start + self.i - 1
    self.i = self.i + len
    return ch, abs
  end
  return r
end

-- Reads full UTF-8 characters backward from pos down to limit.
local function new_back_char_reader(buf, pos, limit)
  local r = { buf = buf, end_pos = pos, limit = limit or 0, chunk = "", chunk_start = 0, i = 0 }
  local function refill(self)
    if self.end_pos <= self.limit then return false end
    local n = math.min(CHUNK, self.end_pos - self.limit)
    local start = self.end_pos - n
    local chunk = self.buf:read(start, n)
    if start > self.limit then
      local k = 1
      while k <= #chunk and chunk:byte(k) >= 128 and chunk:byte(k) <= 191 do k = k + 1 end
      if k > #chunk then return false end
      if k > 1 then
        chunk = chunk:sub(k)
        start = start + k - 1
      end
    end
    if #chunk == 0 then return false end
    self.chunk = chunk
    self.chunk_start = start
    self.i = #chunk
    self.end_pos = start
    return true
  end
  function r:prev()
    if self.i < 1 then
      if not refill(self) then return nil, self.limit end
    end
    local endi = self.i
    local j = endi
    local c = self.chunk
    while j > 1 and c:byte(j) >= 128 and c:byte(j) <= 191 do j = j - 1 end
    local ch = c:sub(j, endi)
    local abs = self.chunk_start + j - 1
    self.i = j - 1
    return ch, abs
  end
  return r
end

-- True when ch is a string delimiter that opens a string at this point.
local function opens_string(ch, prev_symbol)
  if ch == '"' or ch == "`" then return true end
  if ch == "'" then return not prev_symbol end
  return false
end

local function append_interval(intervals, s, e, closed)
  intervals[#intervals + 1] = { s, e, closed }
end

-- String intervals on one line: { start, finish, closed }. Unclosed strings extend to the
-- line end and are reported closed = false.
local function line_has_quote(buf, ls, le)
  local pos = ls
  while pos < le do
    local n = math.min(CHUNK, le - pos)
    if buf:read(pos, n):find("['\"`]") then return true end
    pos = pos + n
  end
  return false
end

local function line_string_intervals(buf, line)
  local ls, le = buf:line_bounds(line)
  local intervals = {}
  if ls >= le then return intervals end
  if not line_has_quote(buf, ls, le) then return intervals end
  local r = new_char_reader(buf, ls, le)
  local delim, escaped, start_pos, prev_symbol = nil, false, nil, false
  while true do
    local ch, pos = r:next()
    if not ch then break end
    if delim then
      if escaped then
        escaped = false
      elseif ch == "\\" then
        escaped = true
      elseif ch == delim then
        append_interval(intervals, start_pos, pos + #ch, true)
        delim = nil
        escaped = false
        prev_symbol = false
      end
    elseif opens_string(ch, prev_symbol) then
      delim = ch
      escaped = false
      start_pos = pos
      prev_symbol = false
    else
      prev_symbol = symbol_char(ch)
    end
  end
  if delim then append_interval(intervals, start_pos, le, false) end
  return intervals
end

-- Forward skipping of ASCII whitespace.
local function skip_ws_forward(buf, pos)
  local _, len = buf:bounds()
  while pos < len do
    local n = math.min(CHUNK, len - pos)
    local chunk = buf:read(pos, n)
    local idx = chunk:find("[^%s]")
    if idx then return pos + idx - 1 end
    pos = pos + n
  end
  return len
end

-- Backward skipping of ASCII whitespace.
local function skip_ws_backward(buf, pos)
  local lo = buf:bounds()
  while pos > lo do
    local n = math.min(CHUNK, pos - lo)
    local start = pos - n
    local chunk = buf:read(start, n)
    local idx = chunk:match(".*()([^%s])")
    if idx then return start + idx end
    pos = start
  end
  return lo
end

local function char_before(buf, pos)
  if pos <= 0 then return nil end
  local p = buf:prev_char(pos)
  return buf:read(p, pos - p)
end

local function char_at(buf, pos)
  if pos >= buf:len() then return nil end
  local nxt = buf:next_char(pos)
  return buf:read(pos, nxt - pos)
end

-- True when the apostrophe at pos joins symbols on both sides (don't).
local function apostrophe_joinable(buf, pos)
  if buf:read(pos, 1) ~= "'" then return false end
  local prev = char_before(buf, pos)
  if not prev or not symbol_char(prev) then return false end
  local after = char_at(buf, pos + 1)
  return after ~= nil and symbol_char(after)
end

local function scan_symbol_forward(buf, pos)
  local _, limit = buf:bounds()
  local r = new_char_reader(buf, pos, limit)
  local last = pos
  while true do
    local ch, abs = r:next()
    if not ch then return last end
    if symbol_char(ch) then
      last = abs + #ch
    elseif ch == "'" and apostrophe_joinable(buf, abs) and abs + 1 <= limit then
      last = abs + 1
    else
      return last
    end
  end
end

local function scan_symbol_backward(buf, pos)
  local lo = buf:bounds()
  local r = new_back_char_reader(buf, pos, lo)
  local cur = pos
  while true do
    local ch, abs = r:prev()
    if not ch then return cur end
    if symbol_char(ch) or (ch == "'" and apostrophe_joinable(buf, abs)) then
      cur = abs
    else
      return cur
    end
  end
end

-- String intervals on line with cached last line lookup for bracket scanners.
local function bracket_in_string(buf, pos, cache)
  local line = buf:byte_to_line(pos)
  if cache.line ~= line then
    cache.line = line
    cache.intervals = line_string_intervals(buf, line)
  end
  local ivs = cache.intervals
  local lo, hi = 1, #ivs
  while lo <= hi do
    local mid = math.floor((lo + hi) / 2)
    local iv = ivs[mid]
    if pos < iv[1] then
      hi = mid - 1
    elseif pos >= iv[2] then
      lo = mid + 1
    else
      return true
    end
  end
  return false
end

local function match_forward(buf, open_pos)
  local b0 = buf:read(open_pos, 1):byte()
  local stack = { CLOSER_OF[b0] }
  local p = open_pos + 1
  local _, len = buf:bounds()
  local cache = {}
  while p < len do
    local n = math.min(CHUNK, len - p)
    local chunk = buf:read(p, n)
    local i = 1
    while i <= #chunk do
      local idx = chunk:find("[%(%)%[%]%{%}]", i)
      if not idx then break end
      local at = p + idx - 1
      if not bracket_in_string(buf, at, cache) then
        local b = chunk:byte(idx)
        if CLOSER_OF[b] then
          stack[#stack + 1] = CLOSER_OF[b]
        elseif OPENER_OF[b] then
          local expected = table.remove(stack)
          if expected ~= b then return nil, "Unbalanced parentheses" end
          if #stack == 0 then return at + 1 end
        end
      end
      i = idx + 1
    end
    p = p + n
  end
  return nil, "Unbalanced parentheses"
end

local function chunk_brackets(chunk)
  local positions = {}
  local i = 1
  while true do
    local idx = chunk:find("[%(%)%[%]%{%}]", i)
    if not idx then break end
    positions[#positions + 1] = idx
    i = idx + 1
  end
  return positions
end

local function match_backward(buf, close_pos)
  local b0 = buf:read(close_pos, 1):byte()
  local stack = { OPENER_OF[b0] }
  local p = close_pos - 1
  local lo = buf:bounds()
  local cache = {}
  while p >= lo do
    local start = math.max(lo, p + 1 - CHUNK)
    local n = p + 1 - start
    local chunk = buf:read(start, n)
    local positions = chunk_brackets(chunk)
    for j = #positions, 1, -1 do
      local idx = positions[j]
      local at = start + idx - 1
      if not bracket_in_string(buf, at, cache) then
        local b = chunk:byte(idx)
        if OPENER_OF[b] then
          stack[#stack + 1] = OPENER_OF[b]
        elseif CLOSER_OF[b] then
          local expected = table.remove(stack)
          if expected ~= b then return nil, "Unbalanced parentheses" end
          if #stack == 0 then return at end
        end
      end
    end
    p = start - 1
  end
  return nil, "Unbalanced parentheses"
end

local function find_enclosing_opener(buf, pos)
  local stack = {}
  local p = pos - 1
  local lo = buf:bounds()
  local cache = {}
  while p >= lo do
    local start = math.max(lo, p + 1 - CHUNK)
    local n = p + 1 - start
    local chunk = buf:read(start, n)
    local positions = chunk_brackets(chunk)
    for j = #positions, 1, -1 do
      local idx = positions[j]
      local at = start + idx - 1
      if not bracket_in_string(buf, at, cache) then
        local b = chunk:byte(idx)
        if OPENER_OF[b] then
          stack[#stack + 1] = OPENER_OF[b]
        elseif CLOSER_OF[b] then
          if #stack == 0 then return at end
          local expected = table.remove(stack)
          if expected ~= b then return nil, "Unbalanced parentheses" end
        end
      end
    end
    p = start - 1
  end
  -- The third result: nothing is around pos, as opposed to brackets that do not match.
  return nil, "Unbalanced parentheses", #stack == 0
end

local function find_next_opener(buf, pos)
  local _, len = buf:bounds()
  local p = pos
  local cache = {}
  while p < len do
    local n = math.min(CHUNK, len - p)
    local chunk = buf:read(p, n)
    local i = 1
    while i <= #chunk do
      local idx = chunk:find("[%(%[%{]", i)
      if not idx then break end
      local at = p + idx - 1
      if not bracket_in_string(buf, at, cache) then return at end
      i = idx + 1
    end
    p = p + n
  end
  return nil
end

local function string_at(buf, pos)
  if pos >= buf:len() then return nil end
  local line = buf:byte_to_line(pos)
  local ivs = line_string_intervals(buf, line)
  for i = 1, #ivs do
    local iv = ivs[i]
    if pos >= iv[1] and pos < iv[2] then return iv end
  end
  return nil
end

local function string_before(buf, pos)
  if pos <= 0 then return nil end
  local line = buf:byte_to_line(pos - 1)
  local ivs = line_string_intervals(buf, line)
  for i = 1, #ivs do
    local iv = ivs[i]
    if pos > iv[1] and pos <= iv[2] then return iv end
  end
  return nil
end

local function forward_one(buf, pos)
  local _, len = buf:bounds()
  if pos >= len then return len end
  local iv = string_at(buf, pos)
  if iv then
    if not iv[3] or iv[2] > len then return nil, "Unbalanced string" end
    return iv[2]
  end
  pos = skip_ws_forward(buf, pos)
  if pos >= len then return len end
  iv = string_at(buf, pos)
  if iv then
    if not iv[3] or iv[2] > len then return nil, "Unbalanced string" end
    return iv[2]
  end
  local nxt = buf:next_char(pos)
  local ch = buf:read(pos, nxt - pos)
  local b = ch:byte()
  if CLOSER_OF[b] then
    local found, err = match_forward(buf, pos)
    if not found then return nil, err end
    return found
  elseif OPENER_OF[b] then
    return nil, "Unbalanced parentheses"
  elseif symbol_char(ch) or (ch == "'" and apostrophe_joinable(buf, pos)) then
    return scan_symbol_forward(buf, pos)
  end
  return math.min(nxt, len)
end

local function backward_one(buf, pos)
  local lo = buf:bounds()
  if pos <= lo then return lo end
  local iv = string_before(buf, pos)
  if iv then
    if not iv[3] or iv[1] < lo then return nil, "Unbalanced string" end
    return iv[1]
  end
  pos = skip_ws_backward(buf, pos)
  if pos <= lo then return lo end
  iv = string_before(buf, pos)
  if iv then
    if not iv[3] or iv[1] < lo then return nil, "Unbalanced string" end
    return iv[1]
  end
  local prv = buf:prev_char(pos)
  if prv < lo then return lo end
  local ch = buf:read(prv, pos - prv)
  local b = ch:byte()
  if OPENER_OF[b] then
    local found, err = match_backward(buf, prv)
    if not found then return nil, err end
    return found
  elseif CLOSER_OF[b] then
    return nil, "Unbalanced parentheses"
  elseif symbol_char(ch) or (ch == "'" and apostrophe_joinable(buf, prv)) then
    return scan_symbol_backward(buf, pos)
  end
  return math.max(prv, lo)
end

local function move_sexps(buf, pos, delta)
  local cur = pos
  if delta > 0 then
    for _ = 1, delta do
      local np, err = forward_one(buf, cur)
      if not np then return nil, err end
      if np == cur then break end
      cur = np
    end
  elseif delta < 0 then
    for _ = 1, -delta do
      local np, err = backward_one(buf, cur)
      if not np then return nil, err end
      if np == cur then break end
      cur = np
    end
  end
  return cur
end

local function move_point(pos)
  view.current():set_point(pos, { extend = keymap.shift_held() })
end

local function ts_motion_once(buf, pos, kind)
  if not buf.treesit_lang then return nil, 0 end
  local treesit = package.loaded["treesit"]
  if not treesit then return nil, 0 end
  return treesit.node_motion(buf, pos, kind)
end

local function move_sexps_tree(buf, pos, delta)
  local kind = delta > 0 and 0 or 1
  local cur = pos
  for _ = 1, math.abs(delta) do
    local np, rc = ts_motion_once(buf, cur, kind)
    if not np then
      if rc == 2 then return nil, "Unbalanced parentheses" end
      local err
      if kind == 0 then np, err = forward_one(buf, cur) else np, err = backward_one(buf, cur) end
      if not np then return nil, err end
    end
    if np == cur then break end
    cur = np
  end
  return cur
end

commands.define("forward_sexp", function()
  local buf, v = buffer.current(), view.current()
  local n = commands.numeric_prefix(1)
  if n == 0 then return end
  local target, err = move_sexps_tree(buf, v:point(), n)
  if not target then echo.error(err or "Unbalanced parentheses"); return end
  move_point(target)
end, "Move forward over one balanced expression")

commands.define("backward_sexp", function()
  local buf, v = buffer.current(), view.current()
  local n = commands.numeric_prefix(1)
  if n == 0 then return end
  local target, err = move_sexps_tree(buf, v:point(), -n)
  if not target then echo.error(err or "Unbalanced parentheses"); return end
  move_point(target)
end, "Move backward over one balanced expression")

commands.define("backward_up_list", function()
  local buf, v = buffer.current(), view.current()
  local n = commands.numeric_prefix(1)
  if n == 0 then return end
  local cur = v:point()
  if n > 0 then
    for _ = 1, n do
      local np, rc = ts_motion_once(buf, cur, 2)
      if np then
        cur = np
      elseif rc == 2 then
        echo.error("Unbalanced parentheses")
        return
      else
        local at, err = find_enclosing_opener(buf, cur)
        if not at then echo.error(err or "Unbalanced parentheses"); return end
        cur = at
      end
    end
  else
    for _ = 1, -n do
      local at, err = find_enclosing_opener(buf, cur)
      if not at then echo.error(err or "Unbalanced parentheses"); return end
      local after, err2 = match_forward(buf, at)
      if not after then echo.error(err2 or "Unbalanced parentheses"); return end
      cur = after
    end
  end
  move_point(cur)
end, "Move backward out of one level of parentheses")

commands.define("down_list", function()
  local buf, v = buffer.current(), view.current()
  local n = commands.numeric_prefix(1)
  if n == 0 then return end
  local cur = v:point()
  if n > 0 then
    for _ = 1, n do
      local np, rc = ts_motion_once(buf, cur, 3)
      if np then
        cur = np
      elseif rc == 2 then
        echo.error("At bottom level")
        return
      else
        local at = find_next_opener(buf, cur)
        if not at then echo.error("At bottom level"); return end
        cur = at + 1
      end
    end
  else
    for _ = 1, -n do
      local at, err = find_enclosing_opener(buf, cur)
      if not at then echo.error(err or "At bottom level"); return end
      cur = at + 1
    end
  end
  move_point(cur)
end, "Move forward down one level of parentheses")

commands.define("kill_sexp", function()
  local buf, v = buffer.current(), view.current()
  local n = commands.numeric_prefix(1)
  if n == 0 then return end
  local pos = v:point()
  local target, err = move_sexps(buf, pos, n)
  if not target then echo.error(err or "Unbalanced parentheses"); return end
  if target == pos then return end
  local s, e = pos, target
  if e < s then s, e = e, s end
  local text = edit.delete(buf, s, e)
  kill.kill(text, target < pos)
  v:set_point(s)
end, "Kill the balanced expression after point")

local MARK_RING_MAX = 16

local function push_old_mark(buf, v, old_mark, pt)
  if buf._mark_ever_set or v.mark_active then
    if old_mark ~= pt then
      buf.mark_ring = buf.mark_ring or {}
      local ring = buf.mark_ring
      ring[#ring + 1] = edit.marker(buf, old_mark)
      if #ring > MARK_RING_MAX then edit.release(table.remove(ring, 1)) end
    end
  end
  buf._mark_ever_set = true
end

commands.define("mark_sexp", function()
  local buf, v = buffer.current(), view.current()
  local pos = v:point()
  local has_mark = v.mark_active or (commands.last == "mark_sexp" and buf._mark_ever_set)
  if has_mark then
    local old_mark = v:raw_mark()
    local step
    if commands.prefix_arg ~= nil then
      step = commands.numeric_prefix(1)
    else
      step = old_mark < pos and -1 or 1
    end
    if step == 0 then return end
    local target, err = move_sexps(buf, old_mark, step)
    if not target then echo.error(err or "Unbalanced parentheses"); return end
    v:set_mark(target, true)
  else
    local n = commands.numeric_prefix(1)
    if n == 0 then return end
    local target, err = move_sexps(buf, pos, n)
    if not target then echo.error(err or "Unbalanced parentheses"); return end
    push_old_mark(buf, v, v:raw_mark(), pos)
    v:set_mark(target, true)
    echo.show("Mark set")
  end
end, "Set the mark at the end of the next sexp or extend the region")

---------------------------------------------------------------------------
-- Structural editing
---------------------------------------------------------------------------

local UNBALANCED = "Unbalanced parentheses"
local NO_BRACKETS = "No brackets around point"
local QUOTES = { ['"'] = true, ["'"] = true, ["`"] = true }

-- The pair around `at` (the string it is inside, else the brackets): the positions of its two
-- characters and whether it is a string; or nil, message.
local function container(buf, at)
  local lo, hi = buf:bounds()
  local iv = string_at(buf, at)
  if iv and iv[1] < at then
    if not iv[3] then return nil, "Unbalanced string" end
    if iv[1] < lo or iv[2] > hi then return nil, NO_BRACKETS end
    return iv[1], iv[2] - 1, true
  end
  local open, err, none = find_enclosing_opener(buf, at)
  if not open then return nil, none and NO_BRACKETS or err end
  local after, err2 = match_forward(buf, open)
  if not after then return nil, err2 end
  return open, after - 1, false
end

-- Whether a space is needed between the characters on both sides of a join: `a` ends
-- something and `b` begins an expression.
local function touching(a, b)
  if not a or not b or a:find("^%s") or CLOSER_OF[a:byte()] then return false end
  return symbol_char(b) or CLOSER_OF[b:byte()] ~= nil or QUOTES[b] == true
end

-- char_before and char_at inside the shown part only.
local function visible_before(buf, pos)
  if pos > buf:bounds() then return char_before(buf, pos) end
end

local function visible_at(buf, pos)
  local _, hi = buf:bounds()
  if pos < hi then return char_at(buf, pos) end
end

-- Applies `edits` { pos, len, text, stay? }, listed from the last position to the first, and
-- returns where `pt` went. With `stay` an insertion at pt goes after it, else before it.
local function apply(buf, pt, edits)
  for _, e in ipairs(edits) do
    local pos, len, text = e[1], e[2], e[3]
    edit.replace(buf, pos, pos + len, text)
    if pt >= pos + len and (len > 0 or pt > pos or not e.stay) then
      pt = pt + #text - len
    elseif pt > pos then
      pt = pos + math.min(pt - pos, #text)
    end
  end
  return pt
end

-- Whether `text` can stand on its own: brackets match and every string is closed.
local function balanced(text)
  local stack, delim, escaped, prev_symbol = {}, nil, false, false
  for ch in text:gmatch("[%z\1-\127\194-\244][\128-\191]*") do
    local b = ch:byte()
    if delim then
      if escaped then
        escaped = false
      elseif ch == "\\" then
        escaped = true
      elseif ch == delim then
        delim = nil
      end
      prev_symbol = false
    elseif opens_string(ch, prev_symbol) then
      delim, prev_symbol = ch, false
    else
      if CLOSER_OF[b] then
        stack[#stack + 1] = CLOSER_OF[b]
      elseif OPENER_OF[b] and table.remove(stack) ~= b then
        return false
      end
      prev_symbol = symbol_char(ch)
    end
  end
  return not delim and #stack == 0
end

-- Whether `text` would end a string delimited by `quote` or escape its closing quote.
local function ends_string(text, quote)
  local bare = text:gsub("\\.", "")
  return bare:find(quote, 1, true) ~= nil or bare:find("\\", 1, true) == #bare
end

-- Each operation gets point and `at`, a position inside the pair it works on, and returns both
-- as they are afterwards; or nil, message with the text unchanged.
local ops = {}

function ops.slurp_forward(buf, pt, at)
  local open, close, str = container(buf, at)
  if not open then return nil, close end
  local _, hi = buf:bounds()
  local from = skip_ws_forward(buf, close + 1)
  if from >= hi or OPENER_OF[buf:read(from, 1):byte()] then return nil, "Nothing to slurp" end
  local to, err = forward_one(buf, close + 1)
  if not to then return nil, err end
  if str then
    if buf:byte_to_line(to) ~= buf:byte_to_line(open) then return nil, "A string cannot span lines" end
    if ends_string(buf:read(close + 1, to - close - 1), buf:read(close, 1)) then
      return nil, "That would break the string"
    end
  end
  local old
  if close == open + 1 then
    old = { close, from - close, "" }
  else
    local space = from == close + 1 and touching(char_before(buf, close), char_at(buf, from))
    old = { close, 1, space and " " or "" }
  end
  return apply(buf, pt, { { to, 0, buf:read(close, 1), stay = true }, old }), open + 1
end

function ops.slurp_backward(buf, pt, at)
  local open, close, str = container(buf, at)
  if not open then return nil, close end
  local lo = buf:bounds()
  local to = skip_ws_backward(buf, open)
  if to <= lo or CLOSER_OF[char_before(buf, to):byte()] then return nil, "Nothing to slurp" end
  local from, err = backward_one(buf, open)
  if not from then return nil, err end
  if str then
    if buf:byte_to_line(from) ~= buf:byte_to_line(open) then return nil, "A string cannot span lines" end
    if ends_string(buf:read(from, open - from), buf:read(open, 1)) then
      return nil, "That would break the string"
    end
  end
  local old
  if close == open + 1 then
    old = { to, open + 1 - to, "" }
  else
    local space = to == open and touching(char_before(buf, open), char_at(buf, open + 1))
    old = { open, 1, space and " " or "" }
  end
  local len = buf:len()
  pt = apply(buf, pt, { old, { from, 0, buf:read(open, 1) } })
  return pt, close + buf:len() - len
end

-- The last (or first) words of a string's inside that can stand outside it: its bounds.
local function string_part(buf, open, close, last)
  local inner = buf:read(open + 1, close - open - 1)
  local words = {}
  for s, e in inner:gmatch("()%S+()") do words[#words + 1] = { s, e } end
  local n = #words
  for i = 1, n do
    local s = words[last and n - i + 1 or 1][1]
    local e = words[last and n or i][2]
    local rest = last and inner:sub(1, s - 1) or inner:sub(e)
    if balanced(inner:sub(s, e - 1)) and not ends_string(rest, buf:read(open, 1)) then
      return open + s, open + e
    end
  end
  return nil, n == 0 and "Nothing to barf" or "That would break the string"
end

function ops.barf_forward(buf, pt, at)
  local open, close, str = container(buf, at)
  if not open then return nil, close end
  local from, err
  if str then
    from, err = string_part(buf, open, close, true)
  elseif skip_ws_backward(buf, close) <= open + 1 then
    err = "Nothing to barf"
  else
    from, err = backward_one(buf, close)
  end
  if not from then return nil, err end
  if from <= open then return nil, "Nothing to barf" end
  local to = math.max(open + 1, skip_ws_backward(buf, from))
  local closer = buf:read(close, 1)
  if to == from and touching(closer, visible_at(buf, from)) then closer = closer .. " " end
  local space = touching(char_before(buf, close), visible_at(buf, close + 1))
  return apply(buf, pt, { { close, 1, space and " " or "" }, { to, 0, closer, stay = to < from } }), open + 1
end

function ops.barf_backward(buf, pt, at)
  local open, close, str = container(buf, at)
  if not open then return nil, close end
  local from, to, err = skip_ws_forward(buf, open + 1), nil, nil
  if str then
    from, to = string_part(buf, open, close, false)
    if not from then return nil, to end
  elseif from >= close then
    return nil, "Nothing to barf"
  else
    to, err = forward_one(buf, open + 1)
    if not to then return nil, err end
    if to > close then return nil, "Nothing to barf" end
  end
  local rest = math.min(close, skip_ws_forward(buf, to))
  local opener = buf:read(open, 1)
  if rest == to then opener = " " .. opener end
  local space = touching(visible_before(buf, open), char_at(buf, open + 1))
  local len = buf:len()
  pt = apply(buf, pt, { { rest, 0, opener }, { open, 1, space and " " or "" } })
  return pt, close + buf:len() - len
end

function ops.raise_sexp(buf, pt)
  local _, hi = buf:bounds()
  local from
  local iv = string_at(buf, pt)
  if iv then
    from = iv[1]
  else
    from = skip_ws_forward(buf, pt)
    if from >= hi or OPENER_OF[buf:read(from, 1):byte()] then return nil, "Nothing to raise" end
    local before = from == pt and visible_before(buf, from)
    if before and symbol_char(before) and symbol_char(char_at(buf, from)) then
      from = scan_symbol_backward(buf, from)
    end
  end
  local open, err, none = find_enclosing_opener(buf, from)
  if not open then return nil, none and NO_BRACKETS or err end
  local after, err2 = match_forward(buf, open)
  if not after then return nil, err2 end
  local to, err3 = forward_one(buf, from)
  if not to then return nil, err3 end
  local lead = touching(visible_before(buf, open), char_at(buf, from)) and " " or ""
  local trail = touching(char_before(buf, to), visible_at(buf, after)) and " " or ""
  pt = apply(buf, pt, { { to, after - to, trail }, { open, from - open, lead } })
  return pt, pt
end

function ops.split_sexp(buf, _, at)
  local open, close, str = container(buf, at)
  if not open then return nil, close end
  local opener, closer = buf:read(open, 1), buf:read(close, 1)
  local left, right = at, at
  if str then
    -- The string's text stays as it is, so that joining gives it back.
    if #buf:read(open + 1, at - open - 1):match("\\*$") % 2 == 1 then
      return nil, "That would break the string"
    end
  else
    left = math.max(open + 1, skip_ws_backward(buf, at))
    right = math.min(close, skip_ws_forward(buf, at))
  end
  if left == right then
    edit.insert(buf, left, closer .. " " .. opener)
  else
    edit.insert(buf, right, opener)
    edit.insert(buf, left, closer)
  end
  -- Point ends between the two halves, where joining and a further split apply.
  return at + 1, left + 1
end

function ops.join_sexps(buf, pt, at)
  local lo, hi = buf:bounds()
  local left, right = skip_ws_backward(buf, at), skip_ws_forward(buf, at)
  if left <= lo or right >= hi then return nil, "Nothing to join" end
  local closer, opener = char_before(buf, left), char_at(buf, right)
  local a, b = string_before(buf, left), string_at(buf, right)
  local edits, after
  if a and b and a[2] == left and b[1] == right then
    if not (a[3] and b[3]) or a[1] < lo or b[2] > hi or closer ~= opener then
      return nil, "Nothing to join"
    end
    if buf:byte_to_line(left) ~= buf:byte_to_line(right) then return nil, "A string cannot span lines" end
    after = b[2]
    edits = { { left - 1, right - left + 2, "" } }
  else
    if a or b or OPENER_OF[closer:byte()] == nil or CLOSER_OF[opener:byte()] ~= closer:byte() then
      return nil, "Nothing to join"
    end
    local first, err = match_backward(buf, left - 1)
    if not first then return nil, err end
    local last, err2 = match_forward(buf, right)
    if not last then return nil, err2 end
    after = last
    if first == left - 2 or last == right + 2 then
      -- One side is empty: nothing to keep apart.
      edits = { { left - 1, right - left + 2, "" } }
    else
      local space = left == right and touching(char_before(buf, left - 1), char_at(buf, right + 1))
      edits = { { right, 1, space and " " or "" }, { left - 1, 1, "" } }
    end
  end
  local len = buf:len()
  pt = apply(buf, pt, edits)
  return pt, after + buf:len() - len
end

local function structural(name, doc)
  commands.define(name, function()
    local buf, v = buffer.current(), view.current()
    local pt = v:point()
    local at = pt
    for _ = 1, math.abs(commands.numeric_prefix(1)) do
      local np, nat = ops[name](buf, pt, at)
      if not np then echo.show(nat or UNBALANCED); break end
      pt, at = np, nat
      v:set_point(pt)
    end
  end, doc)
end

structural("slurp_forward", "Take the next expression into the brackets around point")
structural("slurp_backward", "Take the previous expression into the brackets around point")
structural("barf_forward", "Put the last expression out of the brackets around point")
structural("barf_backward", "Put the first expression out of the brackets around point")
structural("raise_sexp", "Replace the brackets around the expression at point with it")
structural("split_sexp", "Split the brackets or string around point in two")
structural("join_sexps", "Join the two lists or strings on both sides of point")

-- API for other command modules.
function M.move(buf, pos, delta)
  return move_sexps(buf, pos, delta)
end

function M.string_bounds(buf, pos)
  local iv = string_at(buf, pos)
  if not iv then return nil end
  return iv[1], iv[2], iv[3]
end

function M.enclosing_bracket(buf, pos)
  local at, err = find_enclosing_opener(buf, pos)
  if not at then return nil, err end
  local after, err2 = match_forward(buf, at)
  if not after then return nil, err2 end
  return at, after - 1
end

return M
