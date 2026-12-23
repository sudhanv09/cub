-- diff: line differences and three-way merging of text.
--
-- Lines are split after every "\n"; a last line without one is a line of its own, and the
-- empty string has no lines. Line bytes are never changed or normalized: "\r\n", a missing
-- last newline and NUL bytes are part of the lines they belong to, so joining lines (or
-- merge pieces) gives back the input bytes exactly.
--
-- API
--   diff.lines(a, b) -> hunks
--       hunks is a sorted array of { a_start, a_count, b_start, b_count }: the 1-based
--       lines a_start .. a_start + a_count - 1 of `a` are replaced by the lines
--       b_start .. b_start + b_count - 1 of `b`. A zero count is an insertion (or
--       deletion): a_start (b_start) is the line before which it happens and may be
--       one past the last line. Only differing regions are listed.
--   diff.merge(base, ours, theirs) -> pieces, conflicts
--       pieces is an array of { text = string } or { ours = string, base = string,
--       theirs = string, ours_line = n, theirs_line = n } (the 1-based line of `ours`
--       and `theirs` where that side's text starts), in order. `conflicts` is the number of conflict pieces.
--       Changes on one side only are combined; an identical change on both sides is
--       taken once and is not a conflict. Overlapping changes (or insertions at the
--       same line, or an insertion strictly inside the other side's changed lines)
--       that differ give a conflict piece holding each side's text for the region and
--       the base text it replaces. Choosing "both" for a conflict means ours .. theirs.
--       A side's last line without newline stays a line of its own when the other side
--       appends behind it.
--
-- Differences compare interned line ids (strings hashed once per distinct line). Common
-- lines at both ends are removed, then patience anchors (lines unique on both sides) split
-- the rest; small or anchorless parts use Myers. Beyond a cost limit a part becomes one
-- replacement hunk: the result is still a correct (not minimal) difference and the work
-- stays bounded.
local M = {}

local MAX_EDITS = 1000 -- Myers edit distance bound for one part
local SMALL = 32       -- ranges this small go straight to Myers
local MAX_DEPTH = 12   -- patience recursion depth before Myers takes over

-- Splits `text` into lines that include their "\n" (when present).
local function split_lines(text)
  local lines = {}
  local n = #text
  local from = 1
  while from <= n do
    local nl = string.find(text, "\n", from, true)
    if not nl then
      lines[#lines + 1] = string.sub(text, from, n)
      break
    end
    lines[#lines + 1] = string.sub(text, from, nl)
    from = nl + 1
  end
  return lines
end

-- Myers' shortest edit script on interned line arrays A and B (1-based, full arrays),
-- restricted to A[alo+1..ahi] and B[blo+1..bhi] (0-based ranges). Emits 0-based hunks into
-- `out`, or one replacement hunk for the range when the edit distance exceeds MAX_EDITS.
local function myers_range(A, B, alo, ahi, blo, bhi, out)
  local n, m = ahi - alo, bhi - blo
  if n == 0 and m == 0 then return end
  if n == 0 then out[#out + 1] = { alo, 0, blo, m } return end
  if m == 0 then out[#out + 1] = { alo, n, blo, 0 } return end
  local maxd = math.min(MAX_EDITS, n + m)
  local off = maxd + 2
  local v = {}
  for i = 1, 2 * maxd + 5 do v[i] = 0 end
  local rows = {}
  local D
  for d = 0, maxd do
    local row = {}
    local done = false
    for k = -d, d, 2 do
      local x
      if k == -d or (k ~= d and v[off + k - 1] < v[off + k + 1]) then
        x = v[off + k + 1]
      else
        x = v[off + k - 1] + 1
      end
      local y = x - k
      while x < n and y < m and A[alo + x + 1] == B[blo + y + 1] do
        x = x + 1
        y = y + 1
      end
      v[off + k] = x
      row[k + d + 1] = x
      if x >= n and y >= m then
        D = d
        done = true
        break
      end
    end
    rows[d] = row
    if done then break end
  end
  if not D then
    out[#out + 1] = { alo, n, blo, m }
    return
  end
  -- Backtrack; record each edit at its "before" coordinates in the range.
  local edits = {}
  local x, y = n, m
  for d = D, 1, -1 do
    local prev = rows[d - 1]
    local k = x - y
    local insert
    if k == -d then
      insert = true
    elseif k == d then
      insert = false
    else
      local base = d - 1 + 1
      insert = (prev[k - 1 + base] or 0) < (prev[k + 1 + base] or 0)
    end
    local pk = insert and k + 1 or k - 1
    local px = prev[pk + (d - 1) + 1] or 0
    local py = px - pk
    edits[#edits + 1] = { insert and 2 or 1, px, py }
    x, y = px, py
  end
  local has, hac, hbs, hbc
  for i = #edits, 1, -1 do
    local en = edits[i]
    local kind, bx, by = en[1], en[2], en[3]
    if has and bx == has + hac and by == hbs + hbc then
      if kind == 1 then hac = hac + 1 else hbc = hbc + 1 end
    else
      if has then out[#out + 1] = { alo + has, hac, blo + hbs, hbc } end
      has, hac, hbs, hbc = bx, 0, by, 0
      if kind == 1 then hac = 1 else hbc = 1 end
    end
  end
  if has then out[#out + 1] = { alo + has, hac, blo + hbs, hbc } end
end

-- 1-based hunks between two arrays of lines, computed with interned ids.
local function diff_hunks_lines(a_lines, b_lines)
  local n, m = #a_lines, #b_lines
  local pre = 0
  while pre < n and pre < m and a_lines[pre + 1] == b_lines[pre + 1] do pre = pre + 1 end
  local suf = 0
  while suf < n - pre and suf < m - pre and a_lines[n - suf] == b_lines[m - suf] do
    suf = suf + 1
  end
  local an, bm = n - pre - suf, m - pre - suf
  if an == 0 and bm == 0 then return {} end
  if an == 0 then return { { pre + 1, 0, pre + 1, bm } } end
  if bm == 0 then return { { pre + 1, an, pre + 1, 0 } } end

  local map, next_id = {}, 0
  local A, B = {}, {}
  for i = pre + 1, n - suf do
    local line = a_lines[i]
    local id = map[line]
    if not id then
      next_id = next_id + 1
      id = next_id
      map[line] = id
    end
    A[i] = id
  end
  for j = pre + 1, m - suf do
    local line = b_lines[j]
    local id = map[line]
    if not id then
      next_id = next_id + 1
      id = next_id
      map[line] = id
    end
    B[j] = id
  end

  local ca, cb, posB = {}, {}, {}
  local hunks = {}
  local function rec(alo, ahi, blo, bhi, depth)
    local an2, bm2 = ahi - alo, bhi - blo
    if an2 == 0 and bm2 == 0 then return end
    if an2 == 0 then hunks[#hunks + 1] = { alo, 0, blo, bm2 } return end
    if bm2 == 0 then hunks[#hunks + 1] = { alo, an2, blo, 0 } return end
    if an2 + bm2 <= SMALL or depth >= MAX_DEPTH then
      myers_range(A, B, alo, ahi, blo, bhi, hunks)
      return
    end
    local touchedA, touchedB = {}, {}
    for i = alo + 1, ahi do
      local id = A[i]
      local c = ca[id]
      if c then ca[id] = c + 1 else ca[id] = 1; touchedA[#touchedA + 1] = id end
    end
    for j = blo + 1, bhi do
      local id = B[j]
      local c = cb[id]
      if c then cb[id] = c + 1 else cb[id] = 1; touchedB[#touchedB + 1] = id end
    end
    local pairsA, pairsB, k = {}, {}, 0
    for j = blo + 1, bhi do
      local id = B[j]
      if ca[id] == 1 and cb[id] == 1 then posB[id] = j - 1 end
    end
    for i = alo + 1, ahi do
      local id = A[i]
      if ca[id] == 1 and cb[id] == 1 then
        k = k + 1
        pairsA[k] = i - 1
        pairsB[k] = posB[id]
      end
    end
    for i = 1, #touchedA do ca[touchedA[i]] = nil end
    for i = 1, #touchedB do cb[touchedB[i]] = nil end
    if k == 0 then
      myers_range(A, B, alo, ahi, blo, bhi, hunks)
      return
    end
    -- Longest increasing subsequence of the B positions of the anchors.
    local tails, tail_idx, prev = {}, {}, {}
    local len = 0
    for idx = 1, k do
      local b = pairsB[idx]
      local lo, hi = 1, len + 1
      while lo < hi do
        local mid = math.floor((lo + hi) / 2)
        if tails[mid] < b then lo = mid + 1 else hi = mid end
      end
      tails[lo] = b
      tail_idx[lo] = idx
      prev[idx] = lo > 1 and tail_idx[lo - 1] or 0
      if lo > len then len = lo end
    end
    local anchors = {}
    local cur = tail_idx[len]
    while cur > 0 do
      anchors[#anchors + 1] = cur
      cur = prev[cur]
    end
    local pa, pb = alo, blo
    for i = #anchors, 1, -1 do
      local idx = anchors[i]
      local ai, bj = pairsA[idx], pairsB[idx]
      if pa < ai or pb < bj then rec(pa, ai, pb, bj, depth + 1) end
      pa, pb = ai + 1, bj + 1
    end
    if pa < ahi or pb < bhi then rec(pa, ahi, pb, bhi, depth + 1) end
  end
  rec(pre, n - suf, pre, m - suf, 0)

  local out = {}
  for i = 1, #hunks do
    local h = hunks[i]
    out[i] = { h[1] + 1, h[2], h[3] + 1, h[4] }
  end
  return out
end

function M.lines(a, b)
  if a == b then return {} end
  return diff_hunks_lines(split_lines(a), split_lines(b))
end

-- Merging -----------------------------------------------------------------

local function concat_lines(lines, from0, to0)
  local out = {}
  for i = from0 + 1, to0 do out[#out + 1] = lines[i] end
  return table.concat(out)
end

local function to_edits(hunks)
  local out = {}
  for i = 1, #hunks do
    local h = hunks[i]
    local s = h[1] - 1
    out[i] = { s = s, e = s + h[2], bs = h[3] - 1, bc = h[4] }
  end
  return out
end

-- Text of `side_lines` over base lines [gs, ge) with `edits` (sorted, inside the range).
local function side_text(base_lines, side_lines, edits, gs, ge)
  local out = {}
  local cur = gs
  for i = 1, #edits do
    local en = edits[i]
    if en.s > cur then
      for k = cur + 1, en.s do out[#out + 1] = base_lines[k] end
    end
    for k = en.bs + 1, en.bs + en.bc do out[#out + 1] = side_lines[k] end
    cur = en.e
  end
  if cur < ge then
    for k = cur + 1, ge do out[#out + 1] = base_lines[k] end
  end
  return table.concat(out)
end

function M.merge(base, ours, theirs)
  local bl = split_lines(base)
  local ol = split_lines(ours)
  local tl = split_lines(theirs)
  local O = to_edits(diff_hunks_lines(bl, ol))
  local T = to_edits(diff_hunks_lines(bl, tl))
  local nb = #bl
  local pieces = {}
  local conflicts = 0
  local function add_text(s)
    if not s or s == "" then return end
    local last = pieces[#pieces]
    if last and last.text then
      if last.text:sub(-1) ~= "\n" then s = "\n" .. s end
      last.text = last.text .. s
    else
      pieces[#pieces + 1] = { text = s }
    end
  end
  local function add_conflict(o, b, t, o_line, t_line)
    pieces[#pieces + 1] = { ours = o, base = b, theirs = t, ours_line = o_line, theirs_line = t_line }
    conflicts = conflicts + 1
  end
  local io, it = 1, 1
  local pos = 0
  local shift_o, shift_t = 0, 0 -- lines each side gained before the current position
  while pos < nb or io <= #O or it <= #T do
    local o, t = O[io], T[it]
    local next_pos = nb
    if o and o.s < next_pos then next_pos = o.s end
    if t and t.s < next_pos then next_pos = t.s end
    if next_pos > pos then
      add_text(concat_lines(bl, pos, next_pos))
      pos = next_pos
    end
    if io > #O and it > #T then break end
    o, t = O[io], T[it]
    local oins = o and o.s == pos and o.e == pos
    local tins = t and t.s == pos and t.e == pos
    local o_line, t_line = pos + shift_o + 1, pos + shift_t + 1
    local first_o, first_t = io, it
    if oins or tins then
      local os, ts = "", ""
      if oins then io = io + 1; os = side_text(bl, ol, { o }, pos, pos) end
      if tins then it = it + 1; ts = side_text(bl, tl, { t }, pos, pos) end
      if oins and tins then
        if os == ts then add_text(os) else add_conflict(os, "", ts, o_line, t_line) end
      elseif oins then
        add_text(os)
      else
        add_text(ts)
      end
    else
      local compO, compT = {}, {}
      local gs, ge = pos, pos
      o, t = O[io], T[it]
      if o and o.s == pos and o.e > pos then
        compO[1] = o; io = io + 1
        if o.e > ge then ge = o.e end
      end
      if t and t.s == pos and t.e > pos then
        compT[1] = t; it = it + 1
        if t.e > ge then ge = t.e end
      end
      if #compO == 0 and #compT == 0 then break end
      while true do
        local moved = false
        local oo = O[io]
        if oo and oo.s < ge then
          compO[#compO + 1] = oo; io = io + 1
          if oo.e > ge then ge = oo.e end
          moved = true
        end
        local tt = T[it]
        if tt and tt.s < ge then
          compT[#compT + 1] = tt; it = it + 1
          if tt.e > ge then ge = tt.e end
          moved = true
        end
        if not moved then break end
      end
      local base_text = concat_lines(bl, gs, ge)
      local otext = #compO > 0 and side_text(bl, ol, compO, gs, ge) or nil
      local ttext = #compT > 0 and side_text(bl, tl, compT, gs, ge) or nil
      if otext and ttext then
        if otext == ttext then add_text(otext) else add_conflict(otext, base_text, ttext, o_line, t_line) end
      elseif otext then
        add_text(otext)
      else
        add_text(ttext)
      end
      pos = ge
    end
    for i = first_o, io - 1 do shift_o = shift_o + O[i].bc - (O[i].e - O[i].s) end
    for i = first_t, it - 1 do shift_t = shift_t + T[i].bc - (T[i].e - T[i].s) end
  end
  return pieces, conflicts
end

return M
