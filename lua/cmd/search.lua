-- cmd.search: Emacs incremental search (literal and Lua pattern) and query-replace.
--
-- Smart case: a query without an uppercase ASCII letter matches case-insensitively, one with an
-- uppercase letter matches exactly. M-c toggles that decision for the current search. Pattern
-- search uses Lua patterns matched within each line (never across newlines; the CR of a CR LF
-- line end belongs to the newline); an unfinished or malformed pattern is an error state in the
-- prompt and never raises.
--
-- A match never splits a visible character (grapheme cluster). A literal match counts only if
-- it starts and ends on a cluster boundary, unless the query itself starts with a combining
-- mark (point then stops at the boundary beyond the match). A pattern match starting inside a
-- cluster is skipped, one ending inside is extended to the cluster's end, and stepping past an
-- empty match moves by cluster.
--
-- Commands
--   isearch_forward / isearch_backward   prompt "I-search" (backward adds " backward"); typing
--                     extends the query and searches from the search start: the current match's
--                     start, or where the search began when there is no match yet (first match at
--                     or after it). Point goes to the match end (backward: match start).
--   isearch_forward_pattern / isearch_backward_pattern   the same with Lua patterns per line;
--                     label "Pattern I-search".
--   isearch_symbol_at_point   M-s .   start a forward search with the symbol at point as query
--   search            alias of isearch_forward (the 0.2 key)
--     Inside the prompt:
--       label         base label, state ("Failing ", "Wrapped ", "Failing wrapped ",
--                     "Invalid pattern") and match counter "[current/total]" appended; past 1000
--                     matches the total is shown as "1000+". Counter work is bounded per
--                     keystroke. " backward" stays at the end.
--       C-s / C-r     next match forward / backward (forward from the current match end,
--                     backward ending at or before the current match start). Switching direction
--                     first keeps the current match and moves point to its other end. With an
--                     empty query they reuse the last accepted search string.
--       DEL / backspace / delete   pop the last search state (a typed change, a yank, a
--                     direction switch or a C-s / C-r repeat), restoring point, match, query
--                     and direction.
--       C-w           yank the next word from the buffer into the query
--       C-y           yank the last kill (the clipboard text cub last set) into the query
--       M-s C-e       yank the rest of the current line into the query
--       M-%           exit and start query-replace with the current query (literal or pattern
--                     mode kept) from the current match
--       M-s o         exit and run occur on the current query
--       M-e           edit the query in place (backspace then edits text instead of popping)
--       M-c           toggle case folding for the current search
--       enter         accepts: point stays, the mark is set (inactive) where the search began,
--                     a non-empty query becomes the last search string and enters the prompt
--                     history (of the label the search started with).
--       C-g / escape  restores point, mark state and scroll; nothing is saved.
--     A search without a match fails: label "Failing I-search" (state.error = true), point
--     stays at the last match. C-s / C-r on a failing search wrap to the buffer start / end:
--     label "Wrapped I-search" (kept for the rest of the search; "Failing wrapped I-search"
--     when it fails again). A malformed pattern sets "Invalid pattern" and state.error, point
--     stays. Decor namespace "search" on the view: the current match with face isearch
--     (priority 20), other matches in the visible lines with face match (priority 10); cleared
--     at the end.
--   query_replace     prompts "Query replace" then "Query replace <from> with" (empty search text
--                     or Escape cancels silently; empty replacement allowed), then walks the
--                     matches from point (inside the active region when there is one) with the
--                     single-key prompt "Query replacing <from> with <to> (y/n/!/q)":
--                       y / space  replace this match and go on   n / DEL  skip it
--                       !  replace this and all remaining       q / RET / Escape / C-g  stop
--                       .  replace this match and stop          ,  replace and stay (the next
--                          key moves on)                         ^  go back to the previous
--                          occurrence
--                       e  edit the replacement string (prompt "Edit replacement string",
--                          prefilled) for this and following matches; RET replaces this
--                          match with it and advances, C-g resumes with the old replacement
--                     Matches are highlighted as in isearch. Case preservation (variable
--                     query_replace_preserve_case) applies when the query has no uppercase
--                     letters and case folding is on. The whole command is one undo step. At
--                     the end the echo line shows "Replaced N occurrences"; point is left after
--                     the last replacement (where it started when nothing was replaced) and the
--                     mark is inactive.
--   query_replace_pattern   C-M-%: query_replace with Lua patterns; %0..%9 in the replacement
--                     expand captures (%% is a literal %).
--   M.valid_pattern(pattern) -> bool
--   M.read_query(label, pattern_mode) -> text|nil
--                     prompt.read for a literal search string (no validation) or, with
--                     pattern_mode, a Lua pattern that keeps "Invalid pattern" as an error state
--                     in the prompt until the pattern parses or the prompt is cancelled.
--   M.line_matches(text, query, pattern_mode, symbol?) -> matches, err
--                     non-overlapping { start, finish } matches in one line; literal queries
--                     use smart case, symbol requires word boundaries, pattern_mode uses Lua
--                     patterns. Cluster rules as above (a trailing CR is not matched).
local commands = require "commands"
local prompt = require "prompt"
local view = require "view"
local edit = require "edit"
local echo = require "echo"
local decor = require "decor"
local vars = require "vars"
local config = require "config"
local core = require "core"
local timer = require "timer"

local M = {}

local NS = "search"
local last_search -- last accepted isearch string
local query_replace_impl
local run_isearch_action

local COUNT_LIMIT = 1000
local COUNT_BYTE_LIMIT = 262144
local COUNT_CHUNK = 16384
local COUNT_REJECT_LIMIT = 8000 -- candidates splitting a cluster; each costs a cluster scan
local HIGHLIGHT_LIMIT = 1000

-- Per-slice budgets for non-blocking incremental search. Small files finish inside
-- the first synchronous slice with zero timer overhead.
M.SLICE_LIT_BYTES = 2 * 1024 * 1024
M.SLICE_PAT_BYTES = 128 * 1024
M.SLICE_MS = 6

local active_isearch_job = nil

function M.is_searching()
  return active_isearch_job ~= nil
end

vars.define("query_replace_preserve_case", {
  default = true,
  type = "boolean",
  doc = "Preserve the case pattern of matched text when query-replace searches for a lowercase string.",
})

local function narrow_bounds(buf)
  local n = package.loaded.narrow
  if n and n.bounds then return n.bounds(buf) end
  return 0, buf:len()
end

---------------------------------------------------------------------------
-- Grapheme cluster boundaries
---------------------------------------------------------------------------

-- Whether byte p lies inside a cluster of buf. Two adjacent ASCII bytes always break except
-- CR LF, so plain text never reaches the C cluster scan.
local function splits(buf, p)
  if p <= 0 or p >= buf:len() then return false end
  local a, b = buf:read(p - 1, 2):byte(1, 2)
  if a < 128 and b < 128 then return a == 13 and b == 10 end
  return buf:cluster_start(p) ~= p
end

local function snap_forward(buf, p)
  if splits(buf, p) then return buf:next_char(p) end
  return p
end

local function snap_backward(buf, p)
  if splits(buf, p) then return buf:cluster_start(p) end
  return p
end

-- Lines are matched as strings; their boundaries come from a scratch buffer holding the line,
-- filled only when a boundary next to non-ASCII text is asked about.
local scratch, scratch_text

local function scratch_for(text)
  if not scratch then scratch = core.buf.new() end
  if scratch_text ~= text then
    core.buf.delete(scratch, 0, core.buf.len(scratch))
    core.buf.insert(scratch, 0, text)
    scratch_text = text
  end
  return scratch
end

local function text_splits(text, p)
  if p <= 0 or p >= #text then return false end
  local a, b = text:byte(p, p + 1)
  if a < 128 and b < 128 then return a == 13 and b == 10 end
  return core.buf.cluster_start(scratch_for(text), p) ~= p
end

-- End of the cluster holding byte p < #text.
local function text_cluster_end(text, p)
  local a, b = text:byte(p + 1, p + 2)
  if a < 128 and (not b or b < 128) then return p + ((a == 13 and b == 10) and 2 or 1) end
  return core.buf.next_char(scratch_for(text), p)
end

---------------------------------------------------------------------------
-- Literal search (bounded C buffer find, so matches may cross leaf chunks; queries from
-- the user are single-line).
---------------------------------------------------------------------------

-- A query starting with a combining mark (one that joins a preceding letter) can only match
-- inside a cluster, so its matches are taken as they are.
local function starts_with_mark(query)
  local first = query:match("^[\194-\244][\128-\191]*")
  return first ~= nil and core.text.clusters("a" .. first) == 1
end

-- For a candidate [s, f) that splits a cluster, where a forward search goes on; else nil.
local function resume_after(buf, s, f)
  if splits(buf, s) then return buf:next_char(s) end
  if splits(buf, f) then return s + 1 end
end

-- The same backwards: the new (smaller) end of the searched range.
local function resume_before(buf, s, f)
  if splits(buf, s) then return buf:cluster_start(s) + (f - s) end
  if splits(buf, f) then return buf:cluster_start(f) end
end

-- First match inside [from, stop); `whole` demands cluster boundaries. Returns its start, or
-- nil, the position reached and whether `deadline` (ms) passed while rejecting candidates.
local function lit_next(buf, query, from, stop, opts, whole, deadline)
  local qlen = #query
  while from + qlen <= stop do
    local pos = buf:find_range(query, from, stop, opts)
    if not pos then break end
    local resume = whole and resume_after(buf, pos, pos + qlen)
    if not resume then return pos end
    from = resume
    if deadline and core.sys.now() >= deadline then return nil, from, true end
  end
  return nil, from
end

-- Last match inside [lo, hi). Returns its start, or nil, the end still to be searched and
-- whether `deadline` passed. opts.backward must be set.
local function lit_prev(buf, query, lo, hi, opts, whole, deadline)
  local qlen = #query
  -- A backward find_range scans a large window per call, so after a rejected candidate
  -- search back in small growing windows.
  local from, window = lo, nil
  while lo + qlen <= hi do
    local pos = buf:find_range(query, from, hi, opts)
    if pos then
      local resume = whole and resume_before(buf, pos, pos + qlen)
      if not resume then return pos end
      hi, window = resume, math.max(256, 2 * qlen)
    elseif from == lo then
      break
    else
      hi, window = from + qlen - 1, window * 2
    end
    from = math.max(lo, hi - window)
    if deadline and core.sys.now() >= deadline then return nil, hi, true end
  end
  return nil, hi
end

---------------------------------------------------------------------------
-- Pattern matching (Lua patterns per line, cluster safe boundaries)
---------------------------------------------------------------------------

-- Syntax check for Lua patterns: pcall only reports errors reached while matching a subject,
-- so an unfinished capture after unmatched text would otherwise slip through.
local function pattern_syntax_error(pattern)
  local i, n = 1, #pattern
  local captures = 0
  while i <= n do
    local c = pattern:sub(i, i)
    if c == "%" then
      local d = pattern:sub(i + 1, i + 1)
      if d == "" then return "malformed pattern (ends with '%')" end
      if d == "b" then
        if i + 3 > n then return "malformed pattern (missing arguments to '%b')" end
        i = i + 4
      elseif d == "f" then
        if pattern:sub(i + 2, i + 2) ~= "[" then
          return "malformed pattern (missing '[' after '%f')"
        end
        i = i + 2
      else
        i = i + 2
      end
    elseif c == "[" then
      local j = i + 1
      if pattern:sub(j, j) == "^" then j = j + 1 end
      if pattern:sub(j, j) == "]" then j = j + 1 end
      local closed = false
      while j <= n do
        local d = pattern:sub(j, j)
        if d == "%" then
          if j == n then return "malformed pattern (ends with '%')" end
          j = j + 2
        elseif d == "]" then
          closed = true
          j = j + 1
          break
        else
          j = j + 1
        end
      end
      if not closed then return "malformed pattern (missing ']')" end
      i = j
    elseif c == "(" then
      captures = captures + 1
      if captures > 32 then return "too many captures" end
      i = i + 1
    elseif c == ")" then
      if captures > 0 then captures = captures - 1 end
      i = i + 1
    elseif c == "*" or c == "+" or c == "-" or c == "?" then
      i = i + 1
    else
      i = i + 1
    end
  end
  if captures ~= 0 then return "unfinished capture" end
  return nil
end

function M.valid_pattern(pattern)
  if pattern == "" then return true end
  if pattern_syntax_error(pattern) then return false end
  if not pcall(string.find, "", pattern, 1) then return false end
  return pcall(string.find, "abc 123", pattern, 1)
end

function M.read_query(label, pattern_mode)
  if not pattern_mode then return prompt.read(label) end
  local base = label
  return prompt.read(label, {
    on_change = function(text, state)
      if text ~= "" and not M.valid_pattern(text) then
        state.error = true
        state.label = "Invalid pattern"
      else
        state.error = false
        state.label = base
      end
    end,
    keys = {
      enter = function(state)
        local text = state.text
        if text ~= "" and not M.valid_pattern(text) then
          state.error = true
          state.label = "Invalid pattern"
          return
        end
        state.accept()
      end,
    },
  })
end

local function pack(...)
  return { n = select("#", ...), ... }
end

-- 0-based byte offsets in `text`: start inclusive, finish exclusive.
local function raw_line_find(text, pattern, init_off)
  local ok, res = pcall(function() return pack(string.find(text, pattern, init_off + 1)) end)
  if not ok then return nil, res end
  if res[1] == nil then return nil end
  local caps = {}
  for i = 3, res.n do caps[i - 2] = res[i] end
  return { start = res[1] - 1, finish = res[2], caps = caps }
end

local function is_cont(text, off)
  if off < 0 or off >= #text then return false end
  local b = text:byte(off + 1)
  return b >= 0x80 and b <= 0xBF
end

local function char_len_at(text, off)
  local b = text:byte(off + 1)
  if not b then return 1 end
  if b >= 0xF0 then return 4 elseif b >= 0xE0 then return 3 elseif b >= 0xC0 then return 2 end
  return 1
end

-- First acceptable match at or after init_off, and the next search offset. Matches that start
-- inside a cluster are skipped; a match ending inside one is widened to the cluster's end so
-- no edit or span splits a visible character.
local function scan_line_next(text, pattern, init_off)
  local cur = init_off
  local n = #text
  while cur <= n do
    local m, err = raw_line_find(text, pattern, cur)
    if err then return nil, nil, err end
    if not m then return nil end
    if text_splits(text, m.start) then
      cur = text_cluster_end(text, m.start)
    else
      if text_splits(text, m.finish) then m.finish = text_cluster_end(text, m.finish) end
      local next_off
      if m.finish > m.start then
        next_off = m.finish
      elseif m.start >= n then
        next_off = n + 1
      else
        next_off = text_cluster_end(text, m.start)
      end
      return m, next_off
    end
  end
  return nil
end

local function line_matches_all(text, pattern)
  local list = {}
  local cur = 0
  while cur <= #text do
    local m, next_off, err = scan_line_next(text, pattern, cur)
    if err then return nil, err end
    if not m then break end
    list[#list + 1] = m
    if not next_off or next_off <= cur then break end
    cur = next_off
  end
  return list
end

local function ascii_lower(s)
  return (s:gsub("[A-Z]", string.lower))
end

local function utf8_char_at(text, off)
  return text:sub(off + 1, off + char_len_at(text, off))
end

local function utf8_char_before(text, off)
  local p = off - 1
  while p > 0 and is_cont(text, p) do p = p - 1 end
  return text:sub(p + 1, off)
end

local function boundary_ok(text, start_off, finish_off)
  local before = start_off > 0 and utf8_char_before(text, start_off) or nil
  local after = finish_off < #text and utf8_char_at(text, finish_off) or nil
  return (not before or not config.word_char(before))
    and (not after or not config.word_char(after))
end

-- Non-overlapping matches of query in one line, as { start, finish } byte offsets (0-based,
-- finish exclusive), never splitting a cluster. Literal queries use smart case; symbol
-- matching also requires non-word characters on both sides. Pattern mode uses Lua patterns.
-- Returns list, err.
function M.line_matches(text, query, pattern_mode, symbol)
  local list = {}
  if query == "" then return list end
  if text:byte(-1) == 13 then text = text:sub(1, -2) end -- the CR of a CR LF line end
  if not pattern_mode then
    local whole = not starts_with_mark(query)
    local case_fold = not query:find("%u")
    local hay = case_fold and ascii_lower(text) or text
    local needle = case_fold and ascii_lower(query) or query
    local n = #text
    local cur = 0
    while cur <= n do
      local s, e = string.find(hay, needle, cur + 1, true)
      if not s then break end
      local start0 = s - 1
      if whole and text_splits(text, start0) then
        cur = text_cluster_end(text, start0)
      elseif whole and text_splits(text, e) then
        cur = s
      else
        if not symbol or boundary_ok(text, start0, e) then
          list[#list + 1] = { start = start0, finish = e }
        end
        if e <= cur then break end
        cur = e
      end
    end
    return list
  end
  local cur = 0
  local n = #text
  while cur <= n do
    local m, next_off, err = scan_line_next(text, query, cur)
    if err then return nil, err end
    if not m then break end
    if not symbol or boundary_ok(text, m.start, m.finish) then
      list[#list + 1] = { start = m.start, finish = m.finish }
    end
    if not next_off or next_off <= cur then break end
    cur = next_off
  end
  return list
end

-- Start and matchable text of a line: the CR of a CR LF line end belongs to the newline.
local function line_body(buf, line)
  local ls, le = buf:line_bounds(line)
  local text = buf:read(ls, le - ls)
  if text:byte(-1) == 13 and le < buf:len() then text = text:sub(1, -2) end
  return ls, text
end

-- First match per line at or after `from`, inside [lo, hi] (byte offsets). Returns
-- { start, finish, caps } or nil, err.
local function pat_find_forward(buf, pattern, from, lo, hi)
  lo = lo or 0
  local len = buf:len()
  hi = hi or len
  local pos = math.max(from or 0, lo)
  if pos > hi then return nil end
  local line_count = buf:line_count()
  if line_count == 0 then return nil end
  local line = math.min(buf:byte_to_line(math.min(pos, len)), line_count - 1)
  local pos_line = line
  while line < line_count do
    local ls = buf:line_to_byte(line)
    if ls > hi then break end
    local _, text = line_body(buf, line)
    local cur = 0
    if line == pos_line then cur = math.max(0, pos - ls) end
    while cur <= #text do
      local m, next_off, err = scan_line_next(text, pattern, cur)
      if err then return nil, err end
      if not m then break end
      local abs_start = ls + m.start
      local abs_finish = ls + m.finish
      if abs_start > hi then return nil end
      if abs_start >= lo and abs_finish <= hi then
        return { start = abs_start, finish = abs_finish, caps = m.caps }
      end
      if abs_finish > hi then
        if m.start >= #text then break end
        local nxt = text_cluster_end(text, m.start)
        if nxt <= cur then nxt = cur + 1 end
        cur = nxt
      else
        if not next_off or next_off <= cur then break end
        cur = next_off
      end
    end
    line = line + 1
    if line >= line_count then break end
    if buf:line_to_byte(line) > hi then break end
  end
  return nil
end

---------------------------------------------------------------------------
-- Match counter and highlighting
---------------------------------------------------------------------------

local function format_counter(count, more, bytes_limited, cur_idx, cur_start)
  local total
  if more then
    total = tostring(COUNT_LIMIT) .. "+"
  elseif bytes_limited then
    total = "?"
  else
    total = tostring(count)
  end
  local cur
  if cur_start == nil then
    cur = "0"
  elseif cur_idx then
    cur = tostring(cur_idx)
  elseif more then
    cur = tostring(COUNT_LIMIT) .. "+"
  else
    cur = "?"
  end
  return "[" .. cur .. "/" .. total .. "]"
end

-- Counts non-overlapping literal matches from the buffer start, capped at COUNT_LIMIT (+ one
-- look-ahead to know when the cap is exceeded) and a bounded byte scan in chunks. C buf.find
-- has no end bound, so a plain C find per match would scan a whole 10 MB buffer for a query
-- with no matches; scanning a bounded prefix in Lua keeps each keystroke's counter bounded.
local function count_literal(buf, query, case_fold, cur_start, lo, hi)
  local len = buf:len()
  lo = lo or 0
  hi = hi or len
  local scan_limit = math.min(hi, lo + COUNT_BYTE_LIMIT)
  local q = case_fold and string.lower(query) or query
  local qlen = #query
  local count, cur_idx = 0, nil
  local more, bytes_limited = false, false
  local whole = not starts_with_mark(query)
  local rejected = 0
  local base = lo
  while base < scan_limit do
    local read_len = math.min(COUNT_CHUNK + qlen - 1, hi - base)
    if read_len <= 0 then break end
    local chunk = buf:read(base, read_len)
    if case_fold then chunk = string.lower(chunk) end
    local offset = 0
    local last_end = base
    while offset < #chunk do
      local s, e = string.find(chunk, q, offset + 1, true)
      if not s then break end
      local abs_start = base + s - 1
      if abs_start >= scan_limit then
        bytes_limited = hi > scan_limit
        offset = #chunk
        break
      end
      local resume = whole and resume_after(buf, abs_start, base + e)
      if resume then
        rejected = rejected + 1
        if rejected > COUNT_REJECT_LIMIT then break end
        offset = resume - base
        last_end = resume
      else
        count = count + 1
        if count > COUNT_LIMIT then
          more = true
          count = COUNT_LIMIT
          break
        end
        if cur_start ~= nil and abs_start == cur_start then cur_idx = count end
        offset = e
        last_end = base + e
      end
    end
    if more or rejected > COUNT_REJECT_LIMIT then break end
    local chunk_end = base + #chunk
    if chunk_end >= hi then break end
    local next_base = chunk_end - (qlen - 1)
    if last_end > next_base then next_base = last_end end
    if next_base >= scan_limit then
      bytes_limited = hi > scan_limit
      break
    end
    if next_base <= base then next_base = base + 1 end
    base = next_base
  end
  if hi - lo <= COUNT_BYTE_LIMIT then bytes_limited = false end
  if rejected > COUNT_REJECT_LIMIT then bytes_limited = true end
  return count, more, cur_idx, bytes_limited
end

local function count_pattern(buf, pattern, cur_start, lo, hi)
  local line_count = buf:line_count()
  lo = lo or 0
  hi = hi or buf:len()
  local count, cur_idx = 0, nil
  local more, bytes_limited = false, false
  local scanned = 0
  local line = line_count > 0 and buf:byte_to_line(lo) or 0
  while line < line_count and count <= COUNT_LIMIT do
    local ls = buf:line_to_byte(line)
    if ls > hi then break end
    local _, text = line_body(buf, line)
    scanned = scanned + #text + 1
    local cur = 0
    while cur <= #text do
      local m, next_off, err = scan_line_next(text, pattern, cur)
      if err then return 0, false, nil, false, err end
      if not m then break end
      local abs_start = ls + m.start
      local abs_finish = ls + m.finish
      if abs_start > hi then break end
      if abs_start >= lo and abs_finish <= hi then
        count = count + 1
        if count > COUNT_LIMIT then
          more = true
          count = COUNT_LIMIT
          break
        end
        if cur_start ~= nil and abs_start == cur_start then cur_idx = count end
      end
      if not next_off or next_off <= cur then break end
      cur = next_off
    end
    if more or count > COUNT_LIMIT then break end
    if scanned >= COUNT_BYTE_LIMIT then
      bytes_limited = true
      break
    end
    line = line + 1
  end
  return count, more, cur_idx, bytes_limited
end

-- Highlights [cur_start, cur_finish) as the current match and every other non-overlapping
-- match of query in the visible lines (and inside [lo, hi) when given).
local function highlight(v, query, cur_start, cur_finish, case_fold, pattern_mode, lo, hi)
  local spans = {}
  if cur_start and cur_finish and cur_finish > cur_start then
    spans[1] = { start = cur_start, finish = cur_finish, face = "isearch", priority = 20 }
  end
  if query ~= "" then
    local buf = v.buf
    local len = buf:len()
    lo = lo or 0
    hi = hi or len
    local line_count = buf:line_count()
    if line_count > 0 then
      local first = math.min(v.scroll_line, line_count - 1)
      local last = math.min(first + math.max(v:visible_lines(), 1) - 1, line_count - 1)
      local added = 0
      if pattern_mode then
        for line = first, last do
          local ls = buf:line_to_byte(line)
          local le = select(2, buf:line_bounds(line))
          if le >= lo and ls <= hi then
            local _, text = line_body(buf, line)
            local cur = 0
            while cur <= #text do
              local m, next_off, err = scan_line_next(text, query, cur)
              if err or not m then break end
              local s, f = ls + m.start, ls + m.finish
              if s >= hi then break end
              if s >= lo and f <= hi and f > s
                  and not (cur_start and s == cur_start and f == cur_finish) then
                spans[#spans + 1] = { start = s, finish = f, face = "match", priority = 10 }
                added = added + 1
                if added >= HIGHLIGHT_LIMIT then break end
              end
              if not next_off or next_off <= cur then break end
              cur = next_off
            end
          end
          if added >= HIGHLIGHT_LIMIT then break end
        end
      else
        local from = math.max(buf:line_to_byte(first), lo)
        local _, stop = buf:line_bounds(last)
        stop = math.min(stop, hi)
        local opts = { case_fold = case_fold }
        local whole = not starts_with_mark(query)
        local deadline = core.sys.now() + M.SLICE_MS
        while from < stop do
          local pos = lit_next(buf, query, from, stop, opts, whole, deadline)
          if not pos then break end
          local finish = pos + #query
          if not (cur_start and pos == cur_start and finish == cur_finish) then
            spans[#spans + 1] = { start = pos, finish = finish, face = "match", priority = 10 }
            added = added + 1
            if added >= HIGHLIGHT_LIMIT then break end
          end
          from = finish
        end
      end
    end
  end
  decor.set(v, NS, spans)
end

---------------------------------------------------------------------------
-- isearch
---------------------------------------------------------------------------

local function char_at(buf, pos)
  return buf:read(pos, buf:next_char(pos) - pos)
end

local function word_at(buf, pos)
  return config.word_char(char_at(buf, pos))
end

local function word_before(buf, pos)
  local p = buf:prev_char(pos)
  return config.word_char(buf:read(p, pos - p))
end

-- End of the next word (skips non-word characters, then consumes the word).
local function word_end(buf, pos, hi)
  local len = hi or buf:len()
  while pos < len and not word_at(buf, pos) do pos = buf:next_char(pos) end
  while pos < len and word_at(buf, pos) do pos = buf:next_char(pos) end
  return math.min(pos, len)
end

-- Start of the previous word.
local function word_start(buf, pos, lo)
  lo = lo or 0
  while pos > lo and not word_before(buf, pos) do pos = buf:prev_char(pos) end
  while pos > lo and word_before(buf, pos) do pos = buf:prev_char(pos) end
  return math.max(pos, lo)
end

local function symbol_bounds(buf, pos)
  local lo, hi = narrow_bounds(buf)
  local function ch_at(p) return buf:read(p, buf:next_char(p) - p) end
  local start, finish = pos, pos
  if pos < hi and config.word_char(ch_at(pos)) then
    while finish < hi and config.word_char(ch_at(finish)) do finish = buf:next_char(finish) end
    while start > lo do
      local p = buf:prev_char(start)
      if not config.word_char(buf:read(p, start - p)) then break end
      start = p
    end
  else
    while start > lo do
      local p = buf:prev_char(start)
      if not config.word_char(buf:read(p, start - p)) then break end
      start = p
    end
    finish = pos
  end
  start = math.max(start, lo)
  finish = math.min(finish, hi)
  if finish > start then return start, finish end
  return nil
end

---------------------------------------------------------------------------
-- Sliced search jobs (literal and Lua pattern, forward and backward)
---------------------------------------------------------------------------

-- Each job's step() returns:
--   "done", match_or_nil, err_or_nil
--   "more"  (more bytes/lines remain; caller schedules next tick)

local function make_lit_fwd_job(buf, query, from, case_fold, lo, hi)
  local cur = math.max(from, lo)
  local stop = hi
  local qlen = #query
  local opts = { case_fold = case_fold }
  local whole = not starts_with_mark(query)
  return {
    gen = buf.gen,
    step = function()
      if qlen == 0 or cur >= stop or qlen > stop - cur then
        return "done", nil
      end
      local budget = math.max(qlen, M.SLICE_LIT_BYTES)
      local slice_end = math.min(stop, cur + budget)
      local pos, reached, timed_out =
        lit_next(buf, query, cur, slice_end, opts, whole, core.sys.now() + M.SLICE_MS)
      if pos then
        return "done", { start = pos, finish = pos + qlen }
      end
      if timed_out then
        cur = reached
        return "more"
      end
      if slice_end >= stop then
        return "done", nil
      end
      cur = math.max(reached, slice_end - (qlen - 1))
      return "more"
    end,
  }
end

local function make_lit_bwd_job(buf, query, search_lo, search_hi, case_fold)
  local qlen = #query
  local cur_hi = search_hi
  local opts = { case_fold = case_fold, backward = true }
  local whole = not starts_with_mark(query)
  return {
    gen = buf.gen,
    step = function()
      if qlen == 0 or cur_hi <= search_lo or qlen > cur_hi - search_lo then
        return "done", nil
      end
      local budget = math.max(qlen, M.SLICE_LIT_BYTES)
      local slice_lo = math.max(search_lo, cur_hi - budget)
      local pos, reached, timed_out =
        lit_prev(buf, query, slice_lo, cur_hi, opts, whole, core.sys.now() + M.SLICE_MS)
      if pos then
        return "done", { start = pos, finish = pos + qlen }
      end
      if timed_out then
        cur_hi = reached
        return "more"
      end
      if slice_lo <= search_lo then
        return "done", nil
      end
      cur_hi = math.min(reached, slice_lo + (qlen - 1))
      return "more"
    end,
  }
end

local function make_pat_fwd_job(buf, pattern, from, lo, hi)
  local len = buf:len()
  local pos = math.max(from or 0, lo)
  local line_count = buf:line_count()
  local line = (line_count > 0 and pos <= hi) and math.min(buf:byte_to_line(math.min(pos, len)), line_count - 1) or line_count
  local pos_line = line
  return {
    gen = buf.gen,
    step = function()
      if line >= line_count or pos > hi then return "done", nil end
      local t0 = core.sys.now()
      local scanned = 0
      while line < line_count do
        local ls = buf:line_to_byte(line)
        if ls > hi then return "done", nil end
        local _, text = line_body(buf, line)
        scanned = scanned + #text + 1
        local cur = (line == pos_line) and math.max(0, pos - ls) or 0
        while cur <= #text do
          local mt, next_off, err = scan_line_next(text, pattern, cur)
          if err then return "done", nil, err end
          if not mt then break end
          local abs_start = ls + mt.start
          local abs_finish = ls + mt.finish
          if abs_start > hi then return "done", nil end
          if abs_start >= lo and abs_finish <= hi then
            return "done", { start = abs_start, finish = abs_finish, caps = mt.caps }
          end
          if abs_finish > hi then
            if mt.start >= #text then break end
            local nxt = text_cluster_end(text, mt.start)
            if nxt <= cur then nxt = cur + 1 end
            cur = nxt
          else
            if not next_off or next_off <= cur then break end
            cur = next_off
          end
        end
        line = line + 1
        if line >= line_count then return "done", nil end
        if scanned >= M.SLICE_PAT_BYTES or (core.sys.now() - t0) >= M.SLICE_MS then
          return "more"
        end
      end
      return "done", nil
    end,
  }
end

local function make_pat_bwd_job(buf, pattern, mode, bound, lo, exclude_empty_at, hi)
  local line_count = buf:line_count()
  local len = buf:len()
  if bound > len + 1 then bound = len + 1 end
  local min_line = lo and buf:byte_to_line(lo) or 0
  local line = (line_count > 0 and bound >= 0)
    and math.min(buf:byte_to_line(math.max(0, math.min(bound - 1, len))), line_count - 1)
    or -1
  return {
    gen = buf.gen,
    step = function()
      if line < min_line then return "done", nil end
      local t0 = core.sys.now()
      local scanned = 0
      while line >= min_line do
        local ls = buf:line_to_byte(line)
        if not (mode == "starting_before" and ls >= bound) then
          local _, text = line_body(buf, line)
          scanned = scanned + #text + 1
          local list, err = line_matches_all(text, pattern)
          if err then return "done", nil, err end
          local best
          for i = 1, #list do
            local mt = list[i]
            local s, f = ls + mt.start, ls + mt.finish
            local ok = (mode == "starting_before") and (s < bound) or (mode == "ending_by" and f <= bound)
            if lo and s < lo then ok = false end
            if hi and f > hi then ok = false end
            if exclude_empty_at and s == exclude_empty_at and f == s then ok = false end
            if ok then best = { start = s, finish = f, caps = mt.caps } end
          end
          if best then return "done", best end
        end
        line = line - 1
        if line < min_line then return "done", nil end
        if scanned >= M.SLICE_PAT_BYTES or (core.sys.now() - t0) >= M.SLICE_MS then
          return "more"
        end
      end
      return "done", nil
    end,
  }
end

local function isearch(backward_init, pattern_mode, initial_opts)
  initial_opts = initial_opts or {}
  local v = view.current()
  local buf = v.buf
  local origin = initial_opts.origin or v:point()
  local saved = {
    mark_active = v.mark_active, scroll_line = v.scroll_line, scroll_x = v.scroll_x, follow = v.follow,
  }
  local fold = package.loaded.fold
  local saved_folds
  if fold and fold.ranges then
    local fr = fold.ranges(v)
    if fr and #fr > 0 then
      saved_folds = {}
      for i = 1, #fr do saved_folds[i] = { fr[i][1], fr[i][2] } end
    end
  end
  v:deactivate_mark()
  local query = initial_opts.query or ""
  local backward = backward_init ~= false and backward_init or false
  local m, anchor, failing, wrapped, invalid = nil, nil, false, false, false
  local searching = false
  local active_job = nil
  local case_override = nil
  local editing = false
  local pending_action = nil
  local states = {}
  local restoring, skip_push_once = false, false
  local kind_name = pattern_mode and "Pattern I-search" or "I-search"

  local function cancel_search()
    if active_job then
      if active_job.timer then timer.cancel(active_job.timer) end
      if active_isearch_job == active_job then active_isearch_job = nil end
      active_job = nil
    end
    searching = false
  end

  local function effective_fold()
    if pattern_mode then return false end
    if case_override ~= nil then return case_override end
    return not query:find("%u")
  end

  local function bounds()
    return narrow_bounds(buf)
  end

  local function job_forward_from(pos)
    local lo, hi = bounds()
    pos = math.max(pos, lo)
    if pattern_mode then
      return make_pat_fwd_job(buf, query, pos, lo, hi)
    end
    return make_lit_fwd_job(buf, query, pos, effective_fold(), lo, hi)
  end

  local function job_backward_from_anchor(anchor_pos)
    local lo, hi = bounds()
    if pattern_mode then
      return make_pat_bwd_job(buf, query, "starting_before", math.min(anchor_pos + 1, hi + 1), lo, nil, hi)
    end
    local search_hi = math.min(hi, anchor_pos + #query)
    return make_lit_bwd_job(buf, query, lo, search_hi, effective_fold())
  end

  local function job_backward_from_origin(pos)
    local lo, hi = bounds()
    pos = math.min(pos, hi)
    if pattern_mode then
      return make_pat_bwd_job(buf, query, "ending_by", pos, lo, nil, hi)
    end
    return make_lit_bwd_job(buf, query, lo, pos, effective_fold())
  end

  local function label_text()
    local base
    if invalid then
      base = "Invalid pattern"
    elseif searching then
      base = (wrapped and "Wrapped " or "") .. kind_name .. " (searching...)"
    elseif failing then
      base = (wrapped and "Failing wrapped " or "Failing ") .. kind_name
    elseif wrapped then
      base = "Wrapped " .. kind_name
    else
      base = kind_name
    end
    if not invalid and not searching and query ~= "" then
      local lo, hi = bounds()
      local cur_start = m and m.start or nil
      local count, more, cur_idx, bytes_limited, err
      if pattern_mode then
        count, more, cur_idx, bytes_limited, err = count_pattern(buf, query, cur_start, lo, hi)
      else
        count, more, cur_idx, bytes_limited = count_literal(buf, query, effective_fold(), cur_start, lo, hi)
      end
      if not err then
        base = base .. " " .. format_counter(count, more, bytes_limited, cur_idx, cur_start)
      end
    end
    if backward then base = base .. " backward" end
    return base
  end

  local function relabel(state)
    state.label = label_text()
    state.error = (not searching) and (invalid or failing)
  end

  -- `unfinished`: the search for this query was cut off, so m is not its match yet.
  local function push_state(unfinished)
    states[#states + 1] = {
      unfinished = unfinished,
      query = query, backward = backward, m = m, anchor = anchor,
      failing = failing, wrapped = wrapped, invalid = invalid,
      case_override = case_override, point = v:point(),
    }
  end

  local function show_match()
    local lo, hi = bounds()
    v:set_point(backward and snap_backward(buf, m.start) or snap_forward(buf, m.finish))
    v:ensure_visible()
    highlight(v, query, m.start, m.finish, effective_fold(), pattern_mode, lo, hi)
  end

  local function land(new_m, state)
    if new_m then
      m, anchor, failing, invalid = new_m, new_m.start, false, false
      show_match()
    else
      local lo, hi = bounds()
      m, failing = nil, true
      highlight(v, query, nil, nil, effective_fold(), pattern_mode, lo, hi)
    end
    relabel(state)
  end

  local function finish_job(pos, err, state, opts)
    if err then
      m = nil
      failing, invalid = false, true
      highlight(v, "", nil, nil, true, false)
      relabel(state)
      return
    end
    invalid = false
    if opts and opts.wrap_attempt then
      if pos then wrapped = true end
      if pos or not m then
        land(pos, state)
      else
        failing = true
        relabel(state)
      end
    elseif opts and opts.keep_m_on_fail then
      if pos or not m then
        land(pos, state)
      else
        failing = true
        relabel(state)
      end
    else
      land(pos, state)
    end
  end

  -- Finishes the running search now. For keys that act on its result: they must not see the
  -- match of the query before.
  local function settle(state)
    local job = active_job
    if not job then return end
    cancel_search()
    if not buf.alive or buf.gen ~= job.gen then return end
    local status, pos, err
    repeat status, pos, err = job.step() until status ~= "more"
    finish_job(pos, err, state, job.opts)
  end

  local function run_search(job, state, opts)
    cancel_search()
    local macro = package.loaded["cmd.macro"]
    local at_once = macro and macro.running() -- the next key of the macro follows immediately
    local status, pos, err
    repeat status, pos, err = job.step() until status ~= "more" or not at_once
    if status ~= "more" then
      finish_job(pos, err, state, opts)
      return
    end
    job.opts = opts
    active_job = job
    active_isearch_job = job
    searching = true
    relabel(state)
    local function tick()
      if active_job ~= job then return end
      job.timer = nil
      if not buf.alive or buf.gen ~= job.gen then
        cancel_search()
        return
      end
      local st, res, serr = job.step()
      if st ~= "more" then
        active_job = nil
        if active_isearch_job == job then active_isearch_job = nil end
        searching = false
        finish_job(res, serr, state, opts)
        return
      end
      job.timer = timer.after(1, tick)
    end
    job.timer = timer.after(1, tick)
  end

  local function do_search(state)
    cancel_search()
    if query == "" then
      m, anchor, failing, wrapped, invalid = nil, nil, false, false, false
      v:set_point(origin)
      v:ensure_visible()
      highlight(v, "", nil, nil, true, false)
      relabel(state)
      return
    end
    if pattern_mode and not M.valid_pattern(query) then
      m = nil
      failing, invalid = false, true
      highlight(v, "", nil, nil, true, false)
      relabel(state)
      return
    end
    local job
    if not backward then
      job = job_forward_from(anchor or origin)
    elseif anchor then
      job = job_backward_from_anchor(anchor)
    else
      job = job_backward_from_origin(origin)
    end
    run_search(job, state)
  end

  -- Whether a character typed onto the query joins its last cluster (a combining mark). The
  -- longer query can then match where the shorter one was rejected, so a cut-off search for
  -- the shorter one cannot say where the longer one starts.
  local function joins(text)
    return not pattern_mode and #text > #query and text_splits(text, #query)
      and not starts_with_mark(query)
  end

  local function on_change(text, state)
    -- A repeat (DEL returns to its match), a backward pattern and a joining character decide
    -- where the next search starts.
    if active_job and (active_job.opts or (backward and pattern_mode) or joins(text)) then
      settle(state)
    end
    local unfinished = searching
    cancel_search()
    if restoring then
      query = text
      return
    end
    if skip_push_once then
      skip_push_once = false
      query = text
      do_search(state)
      return
    end
    if text == query then
      relabel(state)
      return
    end
    push_state(unfinished)
    -- The longer query starts at or before the match of the shorter one, which would have ended
    -- at or before the origin.
    if unfinished and backward and not anchor and #text > #query then
      local start = math.min(origin, select(2, bounds())) - #query
      if start >= bounds() then anchor = start end
    end
    query = text
    do_search(state)
  end

  local function restore_state(state)
    cancel_search()
    local snap = table.remove(states)
    if not snap then return end
    restoring = true
    if state.text ~= snap.query then
      state.text = snap.query
    else
      query = snap.query
    end
    restoring = false
    backward = snap.backward
    m, anchor, failing, wrapped, invalid, case_override =
      snap.m, snap.anchor, snap.failing, snap.wrapped, snap.invalid, snap.case_override
    v:set_point(snap.point)
    v:ensure_visible()
    if snap.unfinished then
      do_search(state)
      return
    end
    local lo, hi = bounds()
    if invalid or not m then
      highlight(v, query, nil, nil, effective_fold(), pattern_mode, lo, hi)
    else
      highlight(v, query, m.start, m.finish, effective_fold(), pattern_mode, lo, hi)
    end
    relabel(state)
  end

  local function step(to_backward)
    return function(state)
      settle(state)
      local switched = to_backward ~= backward
      if query == "" then
        if last_search then
          if not switched then push_state() end
          backward = to_backward
          skip_push_once = true
          state.text = last_search
          return
        end
        if switched then
          push_state()
          backward = to_backward
        end
        relabel(state)
        return
      end
      if switched then
        push_state()
        backward = to_backward
        if m then
          failing = false
          show_match()
          relabel(state)
          return
        end
      else
        push_state()
      end
      local lo, hi = bounds()
      local job
      local opts = { keep_m_on_fail = true }
      if failing and not switched then
        opts.wrap_attempt = true
        if backward then
          if pattern_mode then
            job = make_pat_bwd_job(buf, query, "starting_before", hi + 1, lo, nil, hi)
          else
            job = make_lit_bwd_job(buf, query, lo, hi, effective_fold())
          end
        else
          job = job_forward_from(lo)
        end
      elseif backward then
        if m then
          if pattern_mode then
            local exclude = (m.finish == m.start) and m.start or nil
            job = make_pat_bwd_job(buf, query, "ending_by", m.start, lo, exclude, hi)
          else
            job = make_lit_bwd_job(buf, query, lo, math.min(hi, m.start), effective_fold())
          end
        else
          job = job_backward_from_origin(v:point())
        end
      else
        if m then
          if pattern_mode then
            local from
            if m.finish > m.start then
              from = m.finish
            elseif m.start < hi then
              from = buf:next_char(m.start)
            end
            if from then
              job = job_forward_from(from)
            else
              finish_job(nil, nil, state, opts)
              return
            end
          else
            job = job_forward_from(m.finish)
          end
        else
          job = job_forward_from(v:point())
        end
      end
      run_search(job, state, opts)
    end
  end

  local function delete_key(cmd)
    return function(state)
      if editing then
        commands.run(cmd)
      else
        restore_state(state)
      end
    end
  end

  local function yank_word(state)
    settle(state)
    local lo, hi = bounds()
    local new_query
    if backward then
      local base = v:point()
      local start = word_start(buf, base, lo)
      if start < base then
        new_query = buf:read(start, base - start) .. query
      end
    else
      local base = v:point()
      local finish = word_end(buf, base, hi)
      if finish > base then
        new_query = query .. buf:read(base, finish - base)
      end
    end
    if not new_query or new_query == query then return end
    push_state()
    skip_push_once = true
    state.text = new_query
  end

  local function yank_line(state)
    settle(state)
    local lo, hi = bounds()
    local base = v:point()
    local line = buf:byte_to_line(math.min(base, buf:len()))
    local ls, body = line_body(buf, line)
    local le = math.min(ls + #body, hi)
    ls = math.max(ls, lo)
    local new_query
    if backward then
      if base > ls then new_query = buf:read(ls, base - ls) .. query end
    else
      if base < le then new_query = query .. buf:read(base, le - base) end
    end
    if not new_query or new_query == query then return end
    push_state()
    skip_push_once = true
    state.text = new_query
  end

  local function yank_kill(state)
    settle(state)
    local text = core.sys.clip_get()
    if text == "" then return end
    push_state()
    skip_push_once = true
    state.text = query .. text
  end

  local function start_query_replace(state)
    settle(state)
    if pattern_mode and query ~= "" and not M.valid_pattern(query) then
      state.error = true
      state.label = "Invalid pattern" .. (backward and " backward" or "")
      return
    end
    pending_action = {
      kind = "query_replace",
      query = query,
      pattern_mode = pattern_mode,
      start_pos = m and m.start or v:point(),
      case_fold = case_override,
    }
    state.accept()
  end

  local function start_occur(state)
    cancel_search()
    if pattern_mode and query ~= "" and not M.valid_pattern(query) then
      state.error = true
      state.label = "Invalid pattern" .. (backward and " backward" or "")
      return
    end
    pending_action = { kind = "occur", query = query, pattern_mode = pattern_mode }
    state.accept()
  end

  local function toggle_case(state)
    settle(state)
    push_state()
    case_override = not effective_fold()
    if query == "" or pattern_mode then
      relabel(state)
      return
    end
    local job = (not backward) and job_forward_from(origin) or job_backward_from_origin(origin)
    run_search(job, state)
  end

  -- Initial search state (used by prefilled symbol search; normal searches start empty).
  local initial_label
  if query ~= "" then
    push_state() -- let DEL return to an empty search at the search origin
    local pos, err
    if pattern_mode and not M.valid_pattern(query) then
      invalid = true
    else
      local job = (not backward) and job_forward_from(origin) or job_backward_from_origin(origin)
      local st
      st, pos, err = job.step()
      while st == "more" do st, pos, err = job.step() end
      if err then invalid = true end
    end
    if not invalid and pos then
      m, anchor = pos, pos.start
      show_match()
    elseif not invalid then
      failing = true
    end
    initial_label = label_text()
  else
    initial_label = label_text()
  end

  local ok, result = pcall(prompt.read, initial_label, {
    initial = query ~= "" and query or nil,
    on_change = on_change,
    keys = {
      ["C-s"] = step(false),
      ["C-r"] = step(true),
      ["backspace"] = delete_key("delete_backward"),
      ["delete"] = delete_key("delete_forward"),
      ["C-w"] = yank_word,
      ["C-y"] = yank_kill,
      ["M-s C-e"] = yank_line,
      ["M-%"] = start_query_replace,
      ["M-s o"] = start_occur,
      ["M-e"] = function(_state) editing = true end,
      ["M-c"] = toggle_case,
      ["enter"] = function(state)
        settle(state)
        if pattern_mode and query ~= "" and not M.valid_pattern(query) then
          state.error = true
          state.label = "Invalid pattern" .. (backward and " backward" or "")
          return
        end
        state.accept()
      end,
    },
  })
  cancel_search()
  decor.clear(v, NS)
  if not ok then error(result, 0) end
  if result == nil then
    v:set_point(origin)
    if saved_folds and fold and fold.close then
      for i = 1, #saved_folds do
        local r = saved_folds[i]
        fold.close(v, r[1], r[2])
      end
      if fold.sync then fold.sync(v) end
    end
    v.mark_active = saved.mark_active
    v.scroll_line, v.scroll_x, v.follow = saved.scroll_line, saved.scroll_x, saved.follow
    return
  end
  v:set_mark(origin)
  v:deactivate_mark()
  if result ~= "" then last_search = result end
  if pending_action and run_isearch_action then run_isearch_action(pending_action) end
end

commands.define("isearch_forward", function() isearch(false, false) end, "incremental search forward")
commands.define("isearch_backward", function() isearch(true, false) end, "incremental search backward")
commands.define("search", function() isearch(false, false) end, "incremental search forward")
commands.define("isearch_forward_pattern", function() isearch(false, true) end,
  "Incremental search forward with a Lua pattern (matched per line)")
commands.define("isearch_backward_pattern", function() isearch(true, true) end,
  "Incremental search backward with a Lua pattern (matched per line)")
commands.define("isearch_symbol_at_point", function()
  local v = view.current()
  local buf = v.buf
  local s, e = symbol_bounds(buf, v:point())
  if not s then
    echo.error("No symbol at point")
    return
  end
  isearch(false, false, { query = buf:read(s, e - s), origin = s })
end, "Incremental search forward for the symbol at point")

---------------------------------------------------------------------------
-- query-replace (literal and Lua pattern)
---------------------------------------------------------------------------

-- Case pattern transfer for a lowercase query: all-caps old text upper-cases the
-- replacement, all-capitalized old words capitalize its words, other text is unchanged.
local function apply_case(replacement, matched)
  if not matched:find("%a") then return replacement end
  local all_upper = matched:find("%u") ~= nil and matched:find("%l") == nil
  local multi_upper = false
  for word in matched:gmatch("%a+") do
    if #word >= 2 and word:match("^%u+$") then multi_upper = true; break end
  end
  if all_upper and multi_upper then
    return (replacement:gsub("[a-z]", string.upper))
  end
  local any, all_capwords = false, true
  for word in matched:gmatch("%a+") do
    any = true
    if not word:match("^%u%l*$") then all_capwords = false; break end
  end
  if any and all_capwords then
    local in_word = false
    return (replacement:gsub("[%z\1-\127\194-\244][\128-\191]*", function(ch)
      if not config.word_char(ch) then
        in_word = false
        return ch
      end
      local out
      if in_word then
        out = (ch:gsub("[A-Z]", string.lower))
      else
        out = (ch:gsub("[a-z]", string.upper))
        in_word = true
      end
      return out
    end))
  end
  return replacement
end

local function expand_replacement(template, whole, caps)
  local out = {}
  local i, n = 1, #template
  while i <= n do
    local c = template:sub(i, i)
    if c == "%" and i < n then
      local d = template:sub(i + 1, i + 1)
      if d == "%" then
        out[#out + 1] = "%"
        i = i + 2
      elseif d == "0" then
        out[#out + 1] = whole
        i = i + 2
      elseif d:match("%d") then
        out[#out + 1] = caps[tonumber(d)] or ""
        i = i + 2
      else
        out[#out + 1] = c
        i = i + 1
      end
    else
      out[#out + 1] = c
      i = i + 1
    end
  end
  return table.concat(out)
end

query_replace_impl = function(pattern_mode, opts)
  local v = view.current()
  local buf = v.buf
  local sel_s, sel_e = v:selection()
  local region = sel_s ~= nil
  local origin = v:point()
  local preset_from = opts and opts.from
  local multi = opts and opts.multi
  local from, to
  if multi then
    from, to = preset_from, opts.to
  elseif preset_from then
    from = preset_from
    local label = (pattern_mode and "Query replace pattern " or "Query replace ")
      .. from .. " with"
    to = prompt.read(label)
    if to == nil then return end
  elseif pattern_mode then
    from = M.read_query("Query replace pattern", true)
    if from == nil or from == "" then return end
    to = prompt.read("Query replace pattern " .. from .. " with")
    if to == nil then return end
  else
    from = M.read_query("Query replace", false)
    if from == nil or from == "" then return end
    to = prompt.read("Query replace " .. from .. " with")
    if to == nil then return end
  end
  v:deactivate_mark()

  local nlo, nhi = narrow_bounds(buf)
  local lo, hi_marker, search_start
  if region then
    lo = math.max(sel_s, nlo)
    hi_marker = edit.marker(buf, math.min(sel_e, nhi), true)
    search_start = lo
  else
    lo = nlo
    hi_marker = edit.marker(buf, nhi, true)
    search_start = math.max(nlo, math.min((opts and opts.start_pos) or origin, nhi))
  end
  local case_fold = opts and opts.case_fold
  if case_fold == nil then case_fold = not from:find("%u") end
  local preserve = (not pattern_mode) and vars.get("query_replace_preserve_case") and case_fold
  local function upper_bound() return hi_marker and hi_marker.pos or buf:len() end
  local whole = not starts_with_mark(from)
  local function goto_pos(p) v:set_point(snap_forward(buf, p)) end

  local function find_fwd(pos, upper)
    if pattern_mode then
      return pat_find_forward(buf, from, pos, lo, upper)
    end
    local p = lit_next(buf, from, pos, upper, { case_fold = case_fold }, whole)
    if not p then return nil end
    return { start = p, finish = p + #from }
  end

  local count = 0
  local last_end
  local cur
  local history = {}
  local edit_requested = false
  -- For a multi-file replacement: whether the user ended it, and "Y".
  local stopped, rest_of_files = false, false

  local function highlight_cur()
    if not cur then return end
    local end_pos = cur.replaced and cur.new_finish or cur.finish
    highlight(v, from, cur.start, end_pos, case_fold, pattern_mode, lo, upper_bound())
  end

  local function set_current(m)
    cur = { start = m.start, finish = m.finish, caps = m.caps, replaced = false }
    if pattern_mode and m.finish == m.start and m.start < upper_bound() then
      cur.adv = buf:next_char(m.start) - m.start
    end
    goto_pos(m.finish)
    v:ensure_visible()
    highlight_cur()
  end

  local function next_pos_for_current()
    if cur.replaced then
      if pattern_mode and cur.finish == cur.start then
        if cur.adv then return cur.start + #cur.repl + cur.adv end
        return nil
      end
      return cur.start + #cur.repl
    end
    if pattern_mode and cur.finish == cur.start then
      if cur.adv then return cur.start + cur.adv end
      return nil
    end
    return cur.finish
  end

  local function make_entry()
    return {
      start = cur.start, finish = cur.finish, caps = cur.caps,
      replaced = cur.replaced, new_finish = cur.new_finish, repl = cur.repl, adv = cur.adv,
      end_pos = cur.replaced and cur.new_finish or cur.finish,
      next_pos = next_pos_for_current(),
    }
  end

  local function do_replace_current()
    if cur.replaced then return end
    local start, finish = cur.start, cur.finish
    local old_len = finish - start
    local repl
    if pattern_mode then
      local whole = buf:read(start, old_len)
      repl = expand_replacement(to, whole, cur.caps)
    else
      repl = to
      if preserve then
        repl = apply_case(to, buf:read(start, old_len))
      end
    end
    if pattern_mode and finish == start then
      if start < upper_bound() then
        cur.adv = buf:next_char(start) - start
      else
        cur.adv = nil
      end
    end
    edit.replace(buf, start, finish, repl)
    count = count + 1
    cur.replaced = true
    cur.repl = repl
    cur.new_finish = start + #repl
    last_end = cur.new_finish
    goto_pos(cur.new_finish)
  end

  local function advance_after_current(state)
    local entry = make_entry()
    history[#history + 1] = entry
    if entry.next_pos == nil then return false end
    local m, err = find_fwd(entry.next_pos, upper_bound())
    if err or not m then return false end
    set_current(m)
    return true
  end

  local function replace_all_from(pos, state)
    while pos do
      local m, err = find_fwd(pos, upper_bound())
      if err or not m then break end
      set_current(m)
      do_replace_current()
      local entry = make_entry()
      history[#history + 1] = entry
      pos = entry.next_pos
    end
    state.accept()
  end

  local function go_back(state)
    local entry = table.remove(history)
    if not entry then return end
    cur = {
      start = entry.start, finish = entry.finish, caps = entry.caps,
      replaced = entry.replaced, new_finish = entry.new_finish, repl = entry.repl,
      adv = entry.adv, stayed = false,
    }
    goto_pos(entry.end_pos)
    v:ensure_visible()
    highlight_cur()
  end

  local function on_key(key)
    return function(state)
      if key == "e" then
        edit_requested = true
        state.cancel()
        return
      end
      if not cur then state.accept(); return end
      if key == "q" or key == "." then stopped = true end
      if key == "Y" then
        rest_of_files = true
        if cur.stayed then
          local entry = make_entry()
          history[#history + 1] = entry
          cur.stayed = false
          replace_all_from(entry.next_pos, state)
          return
        end
        key = "!"
      end
      if cur.stayed then
        if key == "y" or key == "space" or key == "n" then
          local entry = make_entry()
          history[#history + 1] = entry
          cur.stayed = false
          if entry.next_pos then
            local m, err = find_fwd(entry.next_pos, upper_bound())
            if not err and m then
              set_current(m)
              return
            end
          end
          state.accept()
        elseif key == "." then
          state.accept()
        elseif key == "q" then
          state.cancel()
        elseif key == "!" then
          local entry = make_entry()
          history[#history + 1] = entry
          cur.stayed = false
          replace_all_from(entry.next_pos, state)
        elseif key == "^" then
          cur.stayed = false
          go_back(state)
        end
        return
      end
      if key == "y" or key == "space" then
        if not cur.replaced then do_replace_current() end
        if not advance_after_current(state) then state.accept() end
      elseif key == "n" then
        if not advance_after_current(state) then state.accept() end
      elseif key == "." then
        if not cur.replaced then do_replace_current() end
        state.accept()
      elseif key == "," then
        if not cur.replaced then do_replace_current() end
        cur.stayed = true
        highlight_cur()
      elseif key == "!" then
        if not cur.replaced then do_replace_current() end
        local entry = make_entry()
        history[#history + 1] = entry
        replace_all_from(entry.next_pos, state)
      elseif key == "^" then
        go_back(state)
      elseif key == "q" then
        state.cancel()
      end
    end
  end

  local first, initial_err = find_fwd(search_start, upper_bound())
  local ok, err = pcall(function()
    if initial_err or not first then return end
    set_current(first)
    local done = false
    if opts and opts.all then
      replace_all_from(first.start, { accept = function() end })
      done = true
    end
    while not done do
      edit_requested = false
      local answered = prompt.read("Query replacing " .. from .. " with " .. to
          .. (multi and " (y/n/!/Y/q)" or " (y/n/!/q)"), {
        exclusive = true,
        keys = {
          ["S-y"] = multi and on_key("Y") or nil,
          y = on_key("y"),
          ["space"] = on_key("space"),
          n = on_key("n"),
          backspace = on_key("n"),
          delete = on_key("n"),
          ["!"] = on_key("!"),
          ["."] = on_key("."),
          [","] = on_key(","),
          ["^"] = on_key("^"),
          q = on_key("q"),
          enter = on_key("q"),
          e = on_key("e"),
        },
      })
      if not edit_requested then
        done = true
        if not answered then stopped = true end -- q or C-g
      else
        local new_to = prompt.read("Edit replacement string", { initial = to })
        if new_to == nil then
          if cur then
            goto_pos(cur.replaced and cur.new_finish or cur.finish)
            highlight_cur()
          end
        else
          to = new_to
          if cur then
            if not cur.replaced then do_replace_current() end
            local entry = make_entry()
            history[#history + 1] = entry
            cur.stayed = false
            local m, merr
            if entry.next_pos then
              m, merr = find_fwd(entry.next_pos, upper_bound())
            end
            if not merr and m then
              set_current(m)
            else
              done = true
            end
          else
            done = true
          end
        end
      end
    end
  end)
  if hi_marker then edit.release(hi_marker) end
  decor.clear(v, NS)
  if not ok then error(err, 0) end
  goto_pos(last_end or origin)
  v:deactivate_mark()
  if multi then
    return { count = count, to = to, stopped = stopped, all = rest_of_files }
  end
  echo.show("Replaced " .. count .. " occurrences")
end

-- One buffer of a replacement over several, in the current view from point on.
--   opts: from, to, multi = true, all (replace without asking), case_fold (nil: smart)
-- Returns { count, to (may have been edited), stopped (q, . or C-g), all ("Y") }.
M.query_replace = query_replace_impl

run_isearch_action = function(action)
  if action.kind == "query_replace" then
    if action.query ~= "" then
      query_replace_impl(action.pattern_mode, {
        from = action.query,
        start_pos = action.start_pos,
        case_fold = action.case_fold,
      })
    else
      query_replace_impl(action.pattern_mode)
    end
  elseif action.kind == "occur" then
    commands.run("occur", action.query, action.pattern_mode)
  end
end

commands.define("query_replace", function() query_replace_impl(false) end,
  "Replace text interactively")
commands.define("query_replace_pattern", function() query_replace_impl(true) end,
  "Replace text interactively with a Lua pattern (matched per line)")

return M
