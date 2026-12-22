-- cmd.text: whitespace, transpose, zap, case, region, cursor and window commands.
--
-- Settings
--   fill_column  (default 80)  column at which fill_paragraph wraps, counted in characters
--
-- Commands
--   back_to_indentation      M-m       move to the first non-whitespace character of the line
--   cycle_spacing            M-SPC     cycle spacing around point: one space, no horizontal
--                                      space, original spacing
--   just_one_space           unbound   replace surrounding horizontal whitespace with one space
--                                      (N spaces with a prefix; negative N also removes newlines)
--   delete_horizontal_space  M-\       delete spaces and tabs around point (prefix: before only)
--   delete_blank_lines       C-x C-o   delete blank lines around point (blank line: whitespace-only)
--   transpose_chars          C-t       transpose characters around point (prefix count; negative
--                                      back; zero swaps with the mark)
--   transpose_words          M-t       transpose words around point (prefix count; negative back;
--                                      zero swaps with the mark)
--   transpose_lines          C-x C-t   transpose lines around point (prefix count; negative back;
--                                      zero swaps with the mark)
--   zap_to_char              M-z       kill through the next occurrence of a typed character
--   zap_up_to_char           unbound   kill up to, not including, the next occurrence
--   upcase_region            C-x C-u   upper-case the active region (ASCII letters)
--   downcase_region          C-x C-l   lower-case the active region (ASCII letters)
--   sort_lines               unbound   sort the whole lines touched by the region (prefix: reverse)
--   delete_duplicate_lines   unbound   delete duplicate whole lines touched by the region
--   fill_paragraph           M-q       wrap the paragraph at or after point (or each paragraph of
--                                      the region) to fill_column characters, keeping its leading
--                                      whitespace and comment/quote marker (--, //, #, >)
--   mark_word                M-@       set the mark at the end of the next word; repeated calls
--                                      extend the region
--   mark_paragraph           M-h       select the paragraph at or after point; repeated calls
--                                      extend the region
--   quoted_insert            C-q       insert the next typed character (prefix: repeats it)
--   repeat                   C-x z     repeat the last command with its prefix argument; a
--                                      following plain z repeats again, any other command stops
--   align_regexp             unbound   pad lines of the region with spaces before the first match
--                                      of a Lua pattern so the matches line up (characters)
--   what_cursor_position     C-x =     report character, code point, UTF-8 bytes, offset, line, column
--   count_words              M-=       count lines, words and characters of the region or buffer
--   compare_windows          unbound   move point in this and the next window to the first difference
-- M.bind(map)
local commands = require "commands"
local keymap = require "keymap"
local buffer = require "buffer"
local view = require "view"
local edit = require "edit"
local config = require "config"
local vars = require "vars"
local kill = require "cmd.kill"
local echo = require "echo"
local prompt = require "prompt"
local window = require "window"
local hooks = require "hooks"
local basic = require "cmd.basic"

local M = {}

vars.define("fill_column", {
  default = 80,
  type = { integer = { min = 1 } },
  buffer_local = true,
  doc = "Column at which fill_paragraph wraps lines, counted in characters.",
})

kill.kill_commands.zap_to_char = true
kill.kill_commands.zap_up_to_char = true

local CHUNK = 65536

local function is_ws_byte(b, include_newlines)
  if b == 32 or b == 9 then return true end
  if include_newlines then return b == 10 or b == 13 end
  return false
end

-- Start of the whitespace run around pos (include_newlines controls newline/CR removal).
local function scan_ws_back(buf, pos, include_newlines)
  while pos > 0 do
    local n = math.min(CHUNK, pos)
    local chunk = buf:read(pos - n, n)
    local i = n
    while i >= 1 do
      if not is_ws_byte(chunk:byte(i), include_newlines) then return pos - n + i end
      i = i - 1
    end
    pos = pos - n
  end
  return 0
end

-- End of the whitespace run around pos.
local function scan_ws_forward(buf, pos, include_newlines)
  local len = buf:len()
  while pos < len do
    local n = math.min(CHUNK, len - pos)
    local chunk = buf:read(pos, n)
    local i = 1
    while i <= n do
      if not is_ws_byte(chunk:byte(i), include_newlines) then return pos + i - 1 end
      i = i + 1
    end
    pos = pos + n
  end
  return len
end

local function utf8_len(s)
  return select(2, s:gsub("[^\128-\191]", ""))
end

local function is_blank_line(buf, line)
  local s, e = buf:line_bounds(line)
  return not buf:read(s, e - s):find("%S")
end

-- First and last lines touched by a selection; a selection ending at the start of a line does
-- not touch that line. Returns nil without a selection.
local function touched_lines(buf, v)
  local s, e = v:selection()
  if not s then return nil end
  local first = buf:byte_to_line(s)
  local last = buf:byte_to_line(e)
  if last > first and e == buf:line_to_byte(last) then last = last - 1 end
  return first, last
end

local function adjust_boundary(buf, pos)
  pos = math.max(0, math.min(pos, buf:len()))
  while pos > 0 and pos < buf:len() do
    local b = buf:read(pos, 1):byte()
    if b >= 128 and b <= 191 then pos = pos - 1 else break end
  end
  return pos
end

local function map_pos(old, rs, re, new_text)
  local ns = rs + #new_text
  if old <= rs then return old end
  if old >= re then return old + (#new_text - (re - rs)) end
  local rel = old - rs
  if rel > #new_text then rel = #new_text end
  return rs + rel
end

-- Replaces [rs, re) with new_text and keeps point/mark (and an active region) mapped onto the
-- result. Returns true when the text changed.
local function replace_preserving(buf, v, rs, re, new_text)
  local old = buf:read(rs, re - rs)
  if old == new_text then return false end
  local old_point, old_mark, active = v:point(), v:raw_mark(), v.mark_active
  edit.replace(buf, rs, re, new_text)
  local np = adjust_boundary(buf, map_pos(old_point, rs, re, new_text))
  local nm = adjust_boundary(buf, map_pos(old_mark, rs, re, new_text))
  v:set_point(np)
  if active then
    v:set_mark(nm, active == true and true or "shift")
    v.mark_active = active
  end
  return true
end

---------------------------------------------------------------------------
-- Motion & whitespace
---------------------------------------------------------------------------

commands.define("back_to_indentation", function()
  local buf, v = buffer.current(), view.current()
  local s, e = buf:line_bounds(buf:byte_to_line(v:point()))
  local lead = buf:read(s, e - s):match("^[ \t]*")
  v:set_point(s + #lead, { extend = keymap.shift_held() })
end, "Move to the first non-whitespace character on the line")

local function apply_just_one_space(n)
  local buf, v = buffer.current(), view.current()
  local pos = v:point()
  local include_newlines = n < 0
  local count = math.abs(n)
  local start = scan_ws_back(buf, pos, include_newlines)
  local finish = scan_ws_forward(buf, pos, include_newlines)
  local new = string.rep(" ", count)
  replace_preserving(buf, v, start, finish, new)
  v:set_point(start + count)
end

commands.define("just_one_space", function()
  apply_just_one_space(commands.numeric_prefix(1))
end, "Replace surrounding whitespace with one space")

commands.define("delete_horizontal_space", function()
  local buf, v = buffer.current(), view.current()
  local pos = v:point()
  local backward_only = commands.prefix_arg ~= nil
  local start = scan_ws_back(buf, pos, false)
  local finish = backward_only and pos or scan_ws_forward(buf, pos, false)
  if finish > start then edit.delete(buf, start, finish) end
  v:set_point(start)
end, "Delete spaces and tabs around point")

local cycle_ctx = nil

local function restore_cycle_ws(buf, v, ctx)
  local start = scan_ws_back(buf, v:point(), true)
  local finish = scan_ws_forward(buf, v:point(), true)
  replace_preserving(buf, v, start, finish, ctx.ws)
  v:set_point(math.min(ctx.orig_pos, buf:len()))
end

commands.define("cycle_spacing", function()
  local buf, v = buffer.current(), view.current()
  local raw = commands.prefix_arg
  local pnum = raw == nil and nil or commands.numeric_prefix(1)
  local continue = cycle_ctx and commands.last == "cycle_spacing"
      and cycle_ctx.buf == buf and cycle_ctx.gen == buf.gen
      and (raw == nil or pnum == cycle_ctx.n)
  if not continue then
    local pos = v:point()
    local start = scan_ws_back(buf, pos, true)
    local finish = scan_ws_forward(buf, pos, true)
    cycle_ctx = {
      orig_pos = pos,
      ws = buf:read(start, finish - start),
      n = pnum or 1,
      last_action = nil,
      buf = buf,
    }
  end
  local action
  if cycle_ctx.last_action == nil then action = "just_one_space"
  elseif cycle_ctx.last_action == "just_one_space" then action = "delete_all_space"
  else action = "restore" end
  restore_cycle_ws(buf, v, cycle_ctx)
  if action == "just_one_space" then
    apply_just_one_space(cycle_ctx.n)
  elseif action == "delete_all_space" then
    local include_newlines = cycle_ctx.n < 0
    local at = v:point()
    local start = scan_ws_back(buf, at, include_newlines)
    local finish = scan_ws_forward(buf, at, include_newlines)
    if finish > start then edit.delete(buf, start, finish) end
    v:set_point(start)
  end
  cycle_ctx.last_action = action
  cycle_ctx.gen = buf.gen
end, "Cycle spacing around point: one space, no space, original spacing")

commands.define("delete_blank_lines", function()
  local buf, v = buffer.current(), view.current()
  local pos = v:point()
  local cur = buf:byte_to_line(pos)
  if is_blank_line(buf, cur) then
    local first, last = cur, cur
    while first > 0 and is_blank_line(buf, first - 1) do first = first - 1 end
    while last + 1 < buf:line_count() and is_blank_line(buf, last + 1) do last = last + 1 end
    local first_start = buf:line_to_byte(first)
    local next_line = last + 1
    if first == last then
      local end_pos = next_line < buf:line_count() and buf:line_to_byte(next_line) or buf:len()
      if end_pos > first_start then edit.delete(buf, first_start, end_pos) end
    elseif next_line < buf:line_count() then
      local keep = buf:line_text(first) .. "\n"
      edit.replace(buf, first_start, buf:line_to_byte(next_line), keep)
    elseif first_start < buf:len() then
      edit.delete(buf, first_start, buf:len())
    end
    v:set_point(math.min(first_start, buf:len()))
  else
    local first = cur + 1
    if first < buf:line_count() and is_blank_line(buf, first) then
      local last = first
      while last + 1 < buf:line_count() and is_blank_line(buf, last + 1) do last = last + 1 end
      local next_line = last + 1
      local end_pos = next_line < buf:line_count() and buf:line_to_byte(next_line) or buf:len()
      local start_pos = buf:line_to_byte(first)
      if end_pos > start_pos then edit.delete(buf, start_pos, end_pos) end
    end
    v:set_point(pos)
  end
end, "Delete blank lines around point")

---------------------------------------------------------------------------
-- Transpose
---------------------------------------------------------------------------

local function swap_regions(buf, pos1, pos2)
  local a1, b1 = pos1[1], pos1[2]
  local a2, b2 = pos2[1], pos2[2]
  if a1 > b1 then a1, b1 = b1, a1 end
  if a2 > b2 then a2, b2 = b2, a2 end
  local left_start, left_end, right_start, right_end
  if a1 <= a2 then
    left_start, left_end, right_start, right_end = a1, b1, a2, b2
  else
    left_start, left_end, right_start, right_end = a2, b2, a1, b1
  end
  if left_end > right_start then error("Don't have two things to transpose") end
  local left = buf:read(left_start, left_end - left_start)
  local mid = buf:read(left_end, right_start - left_end)
  local right = buf:read(right_start, right_end - right_start)
  local rs, re = left_start, right_end
  local new_text = right .. mid .. left
  if new_text ~= buf:read(rs, re - rs) then edit.replace(buf, rs, re, new_text) end
end

-- Moves one character (negative: backward); returns the new position.
local function char_mover(buf, pos, delta)
  if delta >= 0 then
    for _ = 1, delta do
      if pos >= buf:len() then return nil end
      pos = buf:next_char(pos)
    end
  else
    for _ = 1, -delta do
      if pos <= 0 then return nil end
      pos = buf:prev_char(pos)
    end
  end
  return pos
end

local function aux_move(buf, start, delta, mover)
  local p1 = mover(buf, start, delta)
  if not p1 then return nil end
  local p2 = mover(buf, p1, -delta)
  if not p2 then return nil end
  return p1, p2, p2
end

local function transpose_zero(buf, v, mover)
  if not (v.mark_active or buf._mark_ever_set) then
    error("No mark set in this buffer")
  end
  local old_point, old_mark = v:point(), v:raw_mark()
  local a1, a2 = aux_move(buf, old_point, 1, mover)
  local b1, b2 = aux_move(buf, old_mark, 1, mover)
  if not a1 or not b1 then error("Don't have two things to transpose") end
  swap_regions(buf, { a1, a2 }, { b1, b2 })
  v:set_point(adjust_boundary(buf, old_mark))
  v:set_mark(adjust_boundary(buf, old_point), true)
end

commands.define("transpose_chars", function()
  local buf, v = buffer.current(), view.current()
  local n = commands.numeric_prefix(1)
  local mover = char_mover
  if n == 0 then
    transpose_zero(buf, v, mover)
    return
  end
  local pos = v:point()
  -- At end of line move back before the character (Emacs transpose-chars).
  if pos > 0 and pos < buf:len() then
    local line = buf:byte_to_line(pos)
    local _, le = buf:line_bounds(line)
    if pos == le then pos = buf:prev_char(pos) end
  elseif pos == buf:len() and pos > 0 then
    pos = buf:prev_char(pos)
  end
  if n > 0 then
    local p1, p2, cur = aux_move(buf, pos, -1, mover)
    if not p1 then error("Don't have two things to transpose") end
    local q1, q2 = aux_move(buf, cur, n, mover)
    if not q1 then error("Don't have two things to transpose") end
    swap_regions(buf, { p1, p2 }, { q1, q2 })
    v:set_point(q1)
  else
    local p1, p2 = aux_move(buf, pos, -1, mover)
    if not p1 then error("Don't have two things to transpose") end
    local q1, q2 = aux_move(buf, p1, n, mover)
    if not q1 then error("Don't have two things to transpose") end
    swap_regions(buf, { p1, p2 }, { q1, q2 })
    v:set_point(q1 + math.abs(p2 - p1))
  end
end, "Transpose characters around point")

-- Generic Emacs transpose-subr for word/line movers.
local function transpose_subr(buf, v, n, mover)
  local pos = v:point()
  if n > 0 then
    local p1, p2, cur = aux_move(buf, pos, -1, mover)
    if not p1 then error("Don't have two things to transpose") end
    local q1, q2 = aux_move(buf, cur, n, mover)
    if not q1 then error("Don't have two things to transpose") end
    swap_regions(buf, { p1, p2 }, { q1, q2 })
    v:set_point(q1)
  elseif n < 0 then
    local p1, p2 = aux_move(buf, pos, -1, mover)
    if not p1 then error("Don't have two things to transpose") end
    local q1, q2 = aux_move(buf, p1, n, mover)
    if not q1 then error("Don't have two things to transpose") end
    swap_regions(buf, { p1, p2 }, { q1, q2 })
    v:set_point(q1 + (p2 - p1))
  else
    transpose_zero(buf, v, mover)
  end
end

local function word_char(ch)
  return ch == "_" or config.word_char(ch)
end

local function forward_word_pos(buf, pos)
  local len = buf:len()
  while pos < len do
    local nxt = buf:next_char(pos)
    local ch = buf:read(pos, nxt - pos)
    if word_char(ch) then break end
    pos = nxt
  end
  while pos < len do
    local nxt = buf:next_char(pos)
    local ch = buf:read(pos, nxt - pos)
    if not word_char(ch) then break end
    pos = nxt
  end
  return pos
end

local function backward_word_pos(buf, pos)
  while pos > 0 do
    local prv = buf:prev_char(pos)
    local ch = buf:read(prv, pos - prv)
    if word_char(ch) then break end
    pos = prv
  end
  while pos > 0 do
    local prv = buf:prev_char(pos)
    local ch = buf:read(prv, pos - prv)
    if not word_char(ch) then break end
    pos = prv
  end
  return pos
end

local function word_mover(buf, pos, delta)
  if delta >= 0 then
    for _ = 1, delta do pos = forward_word_pos(buf, pos) end
  else
    for _ = 1, -delta do pos = backward_word_pos(buf, pos) end
  end
  return pos
end

commands.define("transpose_words", function()
  local buf, v = buffer.current(), view.current()
  transpose_subr(buf, v, commands.numeric_prefix(1), word_mover)
end, "Transpose words around point")

local function forward_line_pos(buf, pos, count)
  if count > 0 then
    for _ = 1, count do
      local line = buf:byte_to_line(pos)
      local _, le = buf:line_bounds(line)
      if pos < le then
        -- forward-line moves to the start of the next line
        if le < buf:len() then pos = le + 1 else pos = buf:len() end
      elseif le < buf:len() then
        pos = le + 1
      else
        return buf:len(), count
      end
    end
    return pos, 0
  elseif count < 0 then
    for _ = 1, -count do
      local line = buf:byte_to_line(pos)
      local ls = buf:line_to_byte(line)
      if pos > ls then
        pos = ls
      elseif line > 0 then
        pos = buf:line_to_byte(line - 1)
      else
        return 0, count
      end
    end
    return pos, 0
  end
  return buf:line_to_byte(buf:byte_to_line(pos)), 0
end

local function line_mover(buf, pos, delta)
  if delta > 0 then
    local newpos, left = forward_line_pos(buf, pos, delta)
    -- Emacs's transpose-lines mover creates missing newlines after the last line.
    local prev = newpos > 0 and buf:read(newpos - 1, 1) or ""
    if prev ~= "\n" then left = left + 1 end
    if left > 0 then
      local add = string.rep("\n", left)
      edit.insert(buf, newpos, add)
      return newpos + #add
    end
    return newpos
  elseif delta < 0 then
    return forward_line_pos(buf, pos, delta)
  end
  return pos
end

commands.define("transpose_lines", function()
  local buf, v = buffer.current(), view.current()
  transpose_subr(buf, v, commands.numeric_prefix(1), line_mover)
end, "Transpose lines around point")

---------------------------------------------------------------------------
-- Zap
---------------------------------------------------------------------------

local function decode_key(k)
  if k == nil then return nil end
  if k == "space" then return " " end
  if k == "enter" then return "\n" end
  if k == "tab" then return "\t" end
  local up = k:match("^S%-(.)$")
  if up then return up:upper() end
  local ctrl = k:match("^C%-(.)$")
  if ctrl then return string.char(ctrl:byte() % 32) end
  return k
end

local function read_one_key()
  local seq = keymap.read_key_sequence()
  if seq == nil then return nil end
  local first = seq:match("^%S+")
  if not first then return seq end
  if seq:find(" ") then
    local last = seq:match("(%S+)$")
    return decode_key(last)
  end
  return decode_key(first)
end

local function find_nth(buf, ch, from, n, backward)
  local opts = { case_fold = not ch:find("%u"), backward = backward }
  local pos = from
  local found
  for _ = 1, math.abs(n) do
    found = buf:find(ch, pos, opts)
    if not found then return nil end
    if backward then pos = found else pos = found + #ch end
  end
  return found
end

local function same_at(buf, pos, ch, fold)
  local s = buf:read(pos, #ch)
  if #s ~= #ch then return false end
  if fold then return s:lower() == ch:lower() end
  return s == ch
end

commands.define("zap_to_char", function()
  local ch = read_one_key()
  if ch == nil or ch == "" then return end
  local n = commands.numeric_prefix(1)
  if n == 0 then return end
  local buf, v = buffer.current(), view.current()
  local pos = v:point()
  local backward = n < 0
  local fold = not ch:find("%u")
  local found = find_nth(buf, ch, pos, n, backward)
  if not found then
    echo.error("Search failed: " .. ch)
    return
  end
  local s, e, prepend
  if backward then
    s, e, prepend = found, pos, true
  else
    s, e, prepend = pos, found + #ch, false
  end
  kill.kill(edit.delete(buf, s, e), prepend)
  v:set_point(s)
end, "Kill up to and including the next occurrence of a character")

commands.define("zap_up_to_char", function()
  local ch = read_one_key()
  if ch == nil or ch == "" then return end
  local n = commands.numeric_prefix(1)
  if n == 0 then return end
  local buf, v = buffer.current(), view.current()
  local pos = v:point()
  local backward = n < 0
  local fold = not ch:find("%u")
  local from = pos
  if not backward and same_at(buf, pos, ch, fold) then from = pos + #ch end
  local found = find_nth(buf, ch, from, n, backward)
  if not found then
    echo.error("Search failed: " .. ch)
    return
  end
  local s, e, prepend
  if backward then
    s, e, prepend = found + #ch, pos, true
  else
    s, e, prepend = pos, found, false
  end
  if e > s then
    kill.kill(edit.delete(buf, s, e), prepend)
  end
  v:set_point(s)
end, "Kill up to, not including, the next occurrence of a character")

---------------------------------------------------------------------------
-- Region
---------------------------------------------------------------------------

local function case_region(fn)
  local buf, v = buffer.current(), view.current()
  local s, e = v:selection()
  if not s then
    echo.show("No active region")
    return
  end
  local old = buf:read(s, e - s)
  local new = fn(old)
  replace_preserving(buf, v, s, e, new)
end

local function upper(s) return (s:gsub("[a-z]", string.upper)) end
local function lower(s) return (s:gsub("[A-Z]", string.lower)) end

commands.define("upcase_region", function()
  case_region(upper)
end, "Upper-case the active region")

commands.define("downcase_region", function()
  case_region(lower)
end, "Lower-case the active region")

commands.define("sort_lines", function()
  local buf, v = buffer.current(), view.current()
  local first, last = touched_lines(buf, v)
  if not first then
    echo.show("No active region")
    return
  end
  if last <= first then return end
  local lines = {}
  for line = first, last do lines[#lines + 1] = buf:line_text(line) end
  table.sort(lines)
  if commands.prefix_arg ~= nil then
    local reversed = {}
    for i = #lines, 1, -1 do reversed[#reversed + 1] = lines[i] end
    lines = reversed
  end
  local start = buf:line_to_byte(first)
  local _, finish = buf:line_bounds(last)
  replace_preserving(buf, v, start, finish, table.concat(lines, "\n"))
end, "Sort the whole lines touched by the region")

commands.define("delete_duplicate_lines", function()
  local buf, v = buffer.current(), view.current()
  local first, last = touched_lines(buf, v)
  if not first then
    echo.show("No active region")
    return
  end
  local lines = {}
  for line = first, last do lines[#lines + 1] = buf:line_text(line) end
  local reverse, adjacent, keep_blanks = false, false, false
  local p = commands.prefix_arg
  if type(p) == "table" then
    local n = p[1]
    if n == 4 then reverse = true
    elseif n == 16 then adjacent = true
    elseif n == 64 then keep_blanks = true end
  end
  local keep = {}
  local count = 0
  if adjacent then
    if not reverse then
      local prev
      for i = 1, #lines do
        local line = lines[i]
        if keep_blanks and line == "" then
          keep[i] = true
        elseif prev ~= nil and line == prev then
          count = count + 1
        else
          keep[i] = true
          prev = line
        end
      end
    else
      local next_line
      for i = #lines, 1, -1 do
        local line = lines[i]
        if keep_blanks and line == "" then
          keep[i] = true
        elseif next_line ~= nil and line == next_line then
          count = count + 1
        else
          keep[i] = true
          next_line = line
        end
      end
    end
  else
    local seen = {}
    if not reverse then
      for i = 1, #lines do
        local line = lines[i]
        if keep_blanks and line == "" then
          keep[i] = true
        elseif seen[line] then
          count = count + 1
        else
          seen[line] = true
          keep[i] = true
        end
      end
    else
      for i = #lines, 1, -1 do
        local line = lines[i]
        if keep_blanks and line == "" then
          keep[i] = true
        elseif seen[line] then
          count = count + 1
        else
          seen[line] = true
          keep[i] = true
        end
      end
    end
  end
  local kept = {}
  for i = 1, #lines do
    if keep[i] then kept[#kept + 1] = lines[i] end
  end
  if count > 0 then
    local start = buf:line_to_byte(first)
    local _, finish = buf:line_bounds(last)
    replace_preserving(buf, v, start, finish, table.concat(kept, "\n"))
  end
  echo.show(string.format("Deleted %d %sduplicate line%s%s", count,
    adjacent and "adjacent " or "", count == 1 and "" or "s", reverse and " backward" or ""))
end, "Delete duplicate whole lines touched by the region")

---------------------------------------------------------------------------
-- Fill paragraph
---------------------------------------------------------------------------

local function fill_paragraph_lines(buf, v, first, last)
  local lines = {}
  for line = first, last do
    local s, e = buf:line_bounds(line)
    lines[#lines + 1] = buf:read(s, e - s)
  end
  local first_line = lines[1]
  local indent = first_line:match("^[ \t]*")
  local after_indent = first_line:sub(#indent + 1)
  local marker, marker_ws
  for _, m in ipairs { "--", "//", "#", ">" } do
    if after_indent:sub(1, #m) == m then
      marker = m
      local rest = after_indent:sub(#m + 1)
      marker_ws = rest:match("^[ \t]*") or ""
      break
    end
  end
  local prefix_parts = { indent }
  if marker then
    prefix_parts[#prefix_parts + 1] = marker
    if marker_ws ~= "" then prefix_parts[#prefix_parts + 1] = marker_ws end
  end
  local prefix = table.concat(prefix_parts)
  local words = {}
  for _, text in ipairs(lines) do
    local body = text:gsub("^[ \t]*", "")
    if marker and body:sub(1, #marker) == marker then
      body = body:sub(#marker + 1):gsub("^[ \t]*", "")
    end
    body = body:gsub("[ \t]+$", "")
    for w in body:gmatch("%S+") do words[#words + 1] = w end
  end
  if #words == 0 then return end
  local fill_column = math.max(1, vars.get("fill_column", buf) or 80)
  local out = {}
  local cur = ""
  for _, w in ipairs(words) do
    if cur == "" then
      cur = w
    elseif utf8_len(prefix .. cur .. " " .. w) <= fill_column then
      cur = cur .. " " .. w
    else
      out[#out + 1] = prefix .. cur
      cur = w
    end
  end
  if cur ~= "" then out[#out + 1] = prefix .. cur end
  local start = buf:line_to_byte(first)
  local _, finish = buf:line_bounds(last)
  replace_preserving(buf, v, start, finish, table.concat(out, "\n"))
end

commands.define("fill_paragraph", function()
  local buf, v = buffer.current(), view.current()
  local s, e = v:selection()
  if s then
    local first = buf:byte_to_line(s)
    local last = buf:byte_to_line(e)
    if last > first and e == buf:line_to_byte(last) then last = last - 1 end
    local groups = {}
    local line = first
    while line <= last do
      if not is_blank_line(buf, line) then
        local ps, pe = line, line
        while ps > 0 and not is_blank_line(buf, ps - 1) do ps = ps - 1 end
        while pe + 1 < buf:line_count() and not is_blank_line(buf, pe + 1) do pe = pe + 1 end
        groups[#groups + 1] = { ps, pe }
        line = pe + 1
      else
        line = line + 1
      end
    end
    for i = #groups, 1, -1 do
      fill_paragraph_lines(buf, v, groups[i][1], groups[i][2])
    end
    return
  end
  local line = buf:byte_to_line(v:point())
  if is_blank_line(buf, line) then
    local l = line + 1
    while l < buf:line_count() and is_blank_line(buf, l) do l = l + 1 end
    if l >= buf:line_count() then return end
    line = l
  end
  local first, last = line, line
  while first > 0 and not is_blank_line(buf, first - 1) do first = first - 1 end
  while last + 1 < buf:line_count() and not is_blank_line(buf, last + 1) do last = last + 1 end
  fill_paragraph_lines(buf, v, first, last)
end, "Wrap the paragraph at or after point to fill_column characters")

---------------------------------------------------------------------------
-- Mark word / mark paragraph
---------------------------------------------------------------------------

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

commands.define("mark_word", function()
  local buf, v = buffer.current(), view.current()
  local pos = v:point()
  local has_mark = v.mark_active or (commands.last == "mark_word" and buf._mark_ever_set)
  if has_mark then
    local old_mark = v:raw_mark()
    local step
    if commands.prefix_arg ~= nil then
      step = commands.numeric_prefix(1)
    else
      step = old_mark < pos and -1 or 1
    end
    local target = old_mark
    if step > 0 then
      for _ = 1, step do target = forward_word_pos(buf, target) end
    else
      for _ = 1, -step do target = backward_word_pos(buf, target) end
    end
    v:set_mark(target, true)
  else
    local n = commands.numeric_prefix(1)
    local target = pos
    if n >= 0 then
      for _ = 1, n do target = forward_word_pos(buf, target) end
    else
      for _ = 1, -n do target = backward_word_pos(buf, target) end
    end
    push_old_mark(buf, v, v:raw_mark(), pos)
    v:set_mark(target, true)
    echo.show("Mark set")
  end
end, "Set the mark at the end of the next word or extend the region")

-- Paragraph bounds around line or the next nonblank paragraph at/after it.
local function paragraph_after(buf, line)
  local l = line
  if l >= buf:line_count() then return nil end
  if is_blank_line(buf, l) then
    while l < buf:line_count() and is_blank_line(buf, l) do l = l + 1 end
    if l >= buf:line_count() then return nil end
  end
  local first, last = l, l
  while first > 0 and not is_blank_line(buf, first - 1) do first = first - 1 end
  while last + 1 < buf:line_count() and not is_blank_line(buf, last + 1) do last = last + 1 end
  return first, last
end

local function paragraph_end_after(buf, pos, count)
  local line = buf:byte_to_line(pos)
  local cur = pos
  for _ = 1, count do
    local first, last = paragraph_after(buf, line)
    if not first then return buf:len() end
    -- move to the end of that paragraph
    if last + 1 < buf:line_count() then
      cur = buf:line_to_byte(last + 1)
    else
      cur = buf:len()
    end
    line = buf:byte_to_line(cur)
  end
  return cur
end

commands.define("mark_paragraph", function()
  local buf, v = buffer.current(), view.current()
  local pos = v:point()
  local n = commands.numeric_prefix(1)
  if n == 0 then error("Cannot mark zero paragraphs") end
  local has_mark = v.mark_active or (commands.last == "mark_paragraph" and buf._mark_ever_set)
  if has_mark then
    local old_mark = v:raw_mark()
    local target
    if n > 0 then
      target = paragraph_end_after(buf, old_mark, n)
    else
      local line = buf:byte_to_line(old_mark)
      local cur_line = line
      for _ = 1, -n do
        local first = paragraph_after(buf, cur_line)
        if not first then break end
        if first > 0 then
          cur_line = first - 1
        else
          cur_line = 0
          break
        end
      end
      local first = paragraph_after(buf, cur_line)
      target = first and buf:line_to_byte(first) or 0
      if target > old_mark then target = buf:line_to_byte(buf:byte_to_line(old_mark)) end
    end
    v:set_mark(target, true)
  else
    local line = buf:byte_to_line(pos)
    local first, last = paragraph_after(buf, line)
    if not first then return end
    local point_pos, mark_pos
    if n > 0 then
      point_pos = buf:line_to_byte(first)
      mark_pos = paragraph_end_after(buf, point_pos, n)
    else
      mark_pos = buf:line_to_byte(first)
      local cur_line = first
      for _ = 1, -n do
        if cur_line > 0 then
          local prev_first = paragraph_after(buf, cur_line - 1)
          if prev_first then
            cur_line = prev_first
            mark_pos = buf:line_to_byte(prev_first)
          else
            break
          end
        end
      end
      point_pos = paragraph_end_after(buf, buf:line_to_byte(first), 1)
    end
    push_old_mark(buf, v, v:raw_mark(), pos)
    v:set_point(point_pos)
    v:set_mark(mark_pos, true)
    echo.show("Mark set")
  end
end, "Select the paragraph at or after point or extend the region")

---------------------------------------------------------------------------
-- Quoted insert and repeat
---------------------------------------------------------------------------

commands.define("quoted_insert", function()
  local text = read_one_key()
  if text == nil or text == "" then return end
  local n = commands.numeric_prefix(1)
  if n <= 0 then return end
  basic.insert_text(string.rep(text, n))
end, "Insert the next typed character")

local repeat_map = keymap.new()
repeat_map.name = "repeat"
keymap.bind(repeat_map, "z", "repeat")
local repeat_active = false
local last_repeat_cmd, last_repeat_prefix
local last_self_insert, self_insert_text

local function pop_repeat_map()
  if repeat_active then
    keymap.pop(repeat_map)
    repeat_active = false
  end
end

local function push_repeat_map()
  if not repeat_active then
    keymap.push(repeat_map)
    repeat_active = true
  end
end

hooks.add("pre_command", function(name)
  if repeat_active and name ~= "repeat" then pop_repeat_map() end
  if name == "self_insert" then
    self_insert_text = nil
  end
  if name ~= "repeat" and name ~= "universal_argument" then
    last_repeat_cmd = name
    local p = commands.prefix_arg
    if type(p) == "table" then
      local c = {}
      for k, val in pairs(p) do c[k] = val end
      last_repeat_prefix = c
    else
      last_repeat_prefix = p
    end
  end
end)

hooks.add("after_change", function(buf, start, finish, old_len)
  if commands.this == "self_insert" and old_len == 0 and finish > start then
    self_insert_text = buf:read(start, finish - start)
  end
end)

hooks.add("post_command", function(name)
  if name == "self_insert" and self_insert_text then
    last_self_insert = self_insert_text
    self_insert_text = nil
  end
end)

commands.define("repeat", function()
  local entry = last_repeat_cmd and commands.get(last_repeat_cmd)
  if not entry then
    echo.show("No previous command to repeat")
    return
  end
  push_repeat_map()
  local saved = commands.prefix_arg
  commands.prefix_arg = last_repeat_prefix
  local ok, err
  if last_repeat_cmd == "self_insert" and last_self_insert then
    ok, err = pcall(entry.fn, last_self_insert)
  else
    ok, err = pcall(entry.fn)
  end
  commands.prefix_arg = saved
  if not ok then error(err, 0) end
end, "Repeat the last command with its prefix argument")

---------------------------------------------------------------------------
-- Introspection, counting, alignment and window comparison
---------------------------------------------------------------------------

commands.define("align_regexp", function()
  local pattern = prompt.read("Align regexp")
  if pattern == nil then return end
  local ok, err = pcall(string.find, "", pattern)
  if not ok then
    echo.error("Malformed pattern: " .. tostring(err))
    return
  end
  local buf, v = buffer.current(), view.current()
  local first, last = touched_lines(buf, v)
  if not first then
    echo.show("No active region")
    return
  end
  local matches = {}
  local max_col = 0
  for line = first, last do
    local start = buf:line_to_byte(line)
    local _, finish = buf:line_bounds(line)
    local text = buf:read(start, finish - start)
    local ms = text:find(pattern)
    if ms then
      local col = utf8_len(text:sub(1, ms - 1))
      matches[#matches + 1] = { pos = start + ms - 1, col = col }
      if col > max_col then max_col = col end
    end
  end
  for i = #matches, 1, -1 do
    local pad = max_col - matches[i].col
    if pad > 0 then edit.insert(buf, matches[i].pos, string.rep(" ", pad)) end
  end
end, "Align the first match of a Lua pattern on each line of the region")

commands.define("what_cursor_position", function()
  local buf, v = buffer.current(), view.current()
  local pos = v:point()
  local len = buf:len()
  local line = buf:byte_to_line(pos)
  local line_start = buf:line_to_byte(line)
  local col = buf:char_index(pos) - buf:char_index(line_start) + 1
  if pos >= len then
    echo.show(string.format("End of buffer, byte offset %d, line %d, column %d", pos, line + 1, col))
    return
  end
  local nxt = buf:next_char(pos)
  local ch = buf:read(pos, nxt - pos)
  local nbytes = nxt - pos
  local b1 = ch:byte(1)
  local cp
  if nbytes == 1 then
    cp = b1
  elseif nbytes == 2 then
    cp = (b1 % 32) * 64 + (ch:byte(2) % 64)
  elseif nbytes == 3 then
    cp = (b1 % 16) * 4096 + (ch:byte(2) % 64) * 64 + (ch:byte(3) % 64)
  else
    cp = (b1 % 8) * 262144 + (ch:byte(2) % 64) * 4096
       + (ch:byte(3) % 64) * 64 + (ch:byte(4) % 64)
  end
  local hex = {}
  for i = 1, nbytes do hex[#hex + 1] = string.format("%02X", ch:byte(i)) end
  local display = ch
  if ch == "\n" then display = "\\n"
  elseif ch == "\t" then display = "\\t"
  elseif ch == "\r" then display = "\\r"
  elseif ch:byte() < 32 then display = string.format("\\x%02X", ch:byte()) end
  echo.show(string.format("Char: %s (U+%04X), %d UTF-8 byte%s (%s), byte offset %d, line %d, column %d",
    display, cp, nbytes, nbytes == 1 and "" or "s", table.concat(hex, " "), pos, line + 1, col))
end, "Report the character, bytes and position at point")

commands.define("count_words", function()
  local buf, v = buffer.current(), view.current()
  local s, e = v:selection()
  local scope = "Buffer"
  if s then
    scope = "Region"
  else
    s, e = 0, buf:len()
  end
  local chars, lines_count, words = 0, 0, 0
  local last_byte = nil
  local in_word = false
  local ascii_sym = {}
  local char_sym = {}
  local pending = ""
  local function sym_of(ch)
    local n = #ch
    if n == 1 then
      local b = ch:byte()
      local cached = ascii_sym[b]
      if cached == nil then
        cached = config.word_char(ch) and true or false
        ascii_sym[b] = cached
      end
      return cached
    end
    local cached = char_sym[ch]
    if cached == nil then
      cached = config.word_char(ch) and true or false
      char_sym[ch] = cached
    end
    return cached
  end
  local function consume(text)
    local data = pending .. text
    pending = ""
    local i = 1
    local dlen = #data
    while i <= dlen do
      local b = data:byte(i)
      local clen = 1
      if b >= 240 then clen = 4 elseif b >= 224 then clen = 3 elseif b >= 192 then clen = 2 end
      if i + clen - 1 > dlen then
        pending = data:sub(i)
        break
      end
      local ch = data:sub(i, i + clen - 1)
      if sym_of(ch) then
        if not in_word then
          words = words + 1
          in_word = true
        end
      else
        in_word = false
      end
      i = i + clen
    end
  end
  local pos = s
  while pos < e do
    local n = math.min(CHUNK, e - pos)
    local chunk = buf:read(pos, n)
    pos = pos + n
    if #chunk > 0 then last_byte = chunk:byte(#chunk) end
    chars = chars + select(2, chunk:gsub("[^\128-\191]", ""))
    lines_count = lines_count + select(2, chunk:gsub("\n", ""))
    consume(chunk)
  end
  if #pending > 0 then consume("") end
  if e > s and last_byte ~= nil and last_byte ~= 10 then lines_count = lines_count + 1 end
  echo.show(string.format("%s has %d line%s, %d word%s, and %d character%s", scope,
    lines_count, lines_count == 1 and "" or "s",
    words, words == 1 and "" or "s",
    chars, chars == 1 and "" or "s"))
end, "Count lines, words and characters of the region or buffer")

commands.define("compare_windows", function()
  local win = window.current()
  local other = window.next(win)
  if other == win or other.view == win.view then
    echo.show("There is no other window")
    return
  end
  local v1, v2 = win.view, other.view
  local b1, b2 = v1.buf, v2.buf
  local p1, p2 = v1:point(), v2:point()
  local len1, len2 = b1:len(), b2:len()
  local off = 0
  while true do
    local rem1, rem2 = len1 - (p1 + off), len2 - (p2 + off)
    if rem1 <= 0 or rem2 <= 0 then break end
    local n = math.min(CHUNK, rem1, rem2)
    local s1 = b1:read(p1 + off, n)
    local s2 = b2:read(p2 + off, n)
    if s1 ~= s2 then
      local i = 1
      while i <= n and s1:byte(i) == s2:byte(i) do i = i + 1 end
      if i <= n then
        local b = s1:byte(i)
        if b >= 128 and b <= 191 then
          local j = i
          while j > 1 and (s1:byte(j) >= 128 and s1:byte(j) <= 191) do j = j - 1 end
          off = off + (j - 1)
        else
          off = off + (i - 1)
        end
      else
        off = off + n
      end
      break
    end
    off = off + n
  end
  v1:set_point(math.min(len1, p1 + off))
  v2:set_point(math.min(len2, p2 + off))
end, "Move point in this and the next window to the first difference")

return M
