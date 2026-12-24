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
--   diff.lines_steps(a, b, tick) -> hunks
--       the same, calling tick() every so often while it works; tick may yield a
--       coroutine, so a caller can cut a large comparison into short slices.
--   diff.merge(base, ours, theirs) -> pieces, conflicts
--       pieces is an array of { text = string } or { ours = string, base = string,
--       theirs = string, ours_line = n, theirs_line = n } (the 1-based line of `ours`
--       and `theirs` where that side's text starts), in order. `conflicts` is the number of conflict pieces.
--       Changes on one side only are combined; an identical change on both sides is
--       taken once and is not a conflict. Changes of the two sides that overlap or
--       merely touch (no unchanged line of `base` between them), as in diff3, and are
--       not identical give a conflict piece holding each side's text for the region and
--       the base text it replaces. Choosing "both" for a conflict means ours .. theirs.
--
local M = {}

-- Splits `text` into lines that include their "\n" (when present).
local function split_lines(text, tick)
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
    if tick and #lines % 512 == 0 then tick() end
  end
  return lines
end

-- The line difference is git's (xdiff's Myers), so that merges agree with git's: common
-- ends are trimmed, lines without a partner are set aside before the search, and changed
-- groups are slid to the position git gives them.

local LINE_MAX = 2 ^ 31
local MIN_COST = 256 -- edit cost after which the search for a middle may give up minimality
local WINDOW = 100   -- lines looked at around a line that matches very often

local function bogosqrt(n)
  local i = 1
  while n > 0 do
    n = math.floor(n / 4)
    i = i * 2
  end
  return i
end

-- Line ids of both sides and how often each id occurs on each.
local function classify(a_lines, b_lines, tick)
  local map, next_id, count_a, count_b = {}, 0, {}, {}
  local function ids(lines, count)
    local out = {}
    for i = 1, #lines do
      local line = lines[i]
      local id = map[line]
      if not id then
        next_id = next_id + 1
        id = next_id
        map[line], count_a[id], count_b[id] = id, 0, 0
      end
      out[i] = id
      count[id] = count[id] + 1
      if tick and i % 512 == 0 then tick() end
    end
    return out
  end
  return ids(a_lines, count_a), ids(b_lines, count_b), count_a, count_b
end

local DISCARD, KEEP, INVESTIGATE = 0, 1, 2

-- Whether line i, which matches many lines, sits among so many unmatched ones that it is
-- left out of the search too.
local function among_discards(action, i, first, last)
  first, last = math.max(first, i - WINDOW), math.min(last, i + WINDOW)
  local function run(step, stop)
    local discarded, often = 0, 1
    for k = i + step, stop, step do
      if action[k] == DISCARD then
        discarded = discarded + 1
      elseif action[k] == INVESTIGATE then
        often = often + 1
      else
        break
      end
    end
    return discarded, often
  end
  local d0, p0 = run(-1, first)
  if d0 == 0 then return false end
  local d1, p1 = run(1, last)
  if d1 == 0 then return false end
  return (p0 + p1) * 4 < (p0 + p1) + (d0 + d1)
end

-- The lines of [first, last] that take part in the search, 0-based, with their positions;
-- the others are marked changed.
local function candidates(ids, other_count, first, last, total, changed, tick)
  local limit = math.min(bogosqrt(total), 1024)
  local action = {}
  for i = first, last do
    local matches = other_count[ids[i]]
    action[i] = matches == 0 and DISCARD or matches >= limit and INVESTIGATE or KEEP
    if tick and i % 512 == 0 then tick() end
  end
  local lines, at, n = {}, {}, 0
  for i = first, last do
    if action[i] == KEEP or (action[i] == INVESTIGATE and not among_discards(action, i, first, last)) then
      lines[n], at[n] = ids[i], i
      n = n + 1
    else
      changed[i] = true
    end
    if tick and i % 512 == 0 then tick() end
  end
  return lines, at, n
end

-- Marks in ch1 / ch2 the lines of h1[0, n1) and h2[0, n2) that are not common.
local function search(h1, at1, n1, ch1, h2, at2, n2, ch2, tick)
  local forward, backward = {}, {}
  local mid = n2 + 1 -- shifts diagonals to array indices
  for i = 1, n1 + n2 + 3 do forward[i], backward[i] = 0, 0 end
  local max_cost = math.max(bogosqrt(n1 + n2 + 3), MIN_COST)

  -- A point both searches pass through: i1, i2, and whether each half must be minimal.
  local function split(off1, lim1, off2, lim2, minimal)
    local dmin, dmax = off1 - lim2, lim1 - off2
    local fmid, bmid = off1 - off2, lim1 - lim2
    local odd = (fmid - bmid) % 2 == 1
    local fmin, fmax, bmin, bmax = fmid, fmid, bmid, bmid
    forward[mid + fmid + 1], backward[mid + bmid + 1] = off1, lim1
    local cost = 0
    while true do
      cost = cost + 1
      if tick then tick() end
      if fmin > dmin then
        fmin = fmin - 1
        forward[mid + fmin] = -1
      else
        fmin = fmin + 1
      end
      if fmax < dmax then
        fmax = fmax + 1
        forward[mid + fmax + 2] = -1
      else
        fmax = fmax - 1
      end
      for d = fmax, fmin, -2 do
        local k = mid + d + 1
        local i1 = forward[k - 1] >= forward[k + 1] and forward[k - 1] + 1 or forward[k + 1]
        local i2 = i1 - d
        while i1 < lim1 and i2 < lim2 and h1[i1] == h2[i2] do i1, i2 = i1 + 1, i2 + 1 end
        forward[k] = i1
        if odd and bmin <= d and d <= bmax and backward[k] <= i1 then return i1, i2, true, true end
      end
      if bmin > dmin then
        bmin = bmin - 1
        backward[mid + bmin] = LINE_MAX
      else
        bmin = bmin + 1
      end
      if bmax < dmax then
        bmax = bmax + 1
        backward[mid + bmax + 2] = LINE_MAX
      else
        bmax = bmax - 1
      end
      for d = bmax, bmin, -2 do
        local k = mid + d + 1
        local i1 = backward[k - 1] < backward[k + 1] and backward[k - 1] or backward[k + 1] - 1
        local i2 = i1 - d
        while i1 > off1 and i2 > off2 and h1[i1 - 1] == h2[i2 - 1] do i1, i2 = i1 - 1, i2 - 1 end
        backward[k] = i1
        if not odd and fmin <= d and d <= fmax and i1 <= forward[k] then return i1, i2, true, true end
      end
      if not minimal and cost >= max_cost then
        -- Too different: go on from the point that got furthest.
        local fbest, fbest1 = -1, -1
        for d = fmax, fmin, -2 do
          local i1 = math.min(forward[mid + d + 1], lim1)
          local i2 = i1 - d
          if lim2 < i2 then i1, i2 = lim2 + d, lim2 end
          if fbest < i1 + i2 then fbest, fbest1 = i1 + i2, i1 end
        end
        local bbest, bbest1 = LINE_MAX, LINE_MAX
        for d = bmax, bmin, -2 do
          local i1 = math.max(off1, backward[mid + d + 1])
          local i2 = i1 - d
          if i2 < off2 then i1, i2 = off2 + d, off2 end
          if i1 + i2 < bbest then bbest, bbest1 = i1 + i2, i1 end
        end
        if (lim1 + lim2) - bbest < fbest - (off1 + off2) then
          return fbest1, fbest - fbest1, true, false
        end
        return bbest1, bbest - bbest1, false, true
      end
    end
  end

  local function compare(off1, lim1, off2, lim2, minimal)
    while off1 < lim1 and off2 < lim2 and h1[off1] == h2[off2] do
      off1, off2 = off1 + 1, off2 + 1
      if tick and off1 % 512 == 0 then tick() end
    end
    while off1 < lim1 and off2 < lim2 and h1[lim1 - 1] == h2[lim2 - 1] do
      lim1, lim2 = lim1 - 1, lim2 - 1
      if tick and lim1 % 512 == 0 then tick() end
    end
    if off1 == lim1 then
      for i = off2, lim2 - 1 do
        ch2[at2[i]] = true
        if tick and i % 512 == 0 then tick() end
      end
    elseif off2 == lim2 then
      for i = off1, lim1 - 1 do
        ch1[at1[i]] = true
        if tick and i % 512 == 0 then tick() end
      end
    else
      local i1, i2, min_low, min_high = split(off1, lim1, off2, lim2, minimal)
      compare(off1, i1, off2, i2, min_low)
      compare(i1, lim1, i2, lim2, min_high)
    end
  end
  compare(0, n1, 0, n2, false)
end

-- A group is a run of changed lines [s, e), possibly empty, between two unchanged ones.
local function first_group(changed, tick)
  local e = 1
  while changed[e] do
    e = e + 1
    if tick and e % 512 == 0 then tick() end
  end
  return { s = 1, e = e }
end

local function next_group(g, changed, n, tick)
  if g.e == n + 1 then return false end
  g.s = g.e + 1
  g.e = g.s
  while changed[g.e] do
    g.e = g.e + 1
    if tick and g.e % 512 == 0 then tick() end
  end
  return true
end

local function previous_group(g, changed, tick)
  g.e = g.s - 1
  g.s = g.e
  while changed[g.s - 1] do
    g.s = g.s - 1
    if tick and g.s % 512 == 0 then tick() end
  end
end

local function slide_down(g, ids, changed, n, tick)
  if g.e > n or ids[g.s] ~= ids[g.e] then return false end
  changed[g.s], changed[g.e] = false, true
  g.s, g.e = g.s + 1, g.e + 1
  while changed[g.e] do
    g.e = g.e + 1
    if tick and g.e % 512 == 0 then tick() end
  end
  return true
end

local function slide_up(g, ids, changed, tick)
  if g.s <= 1 or ids[g.s - 1] ~= ids[g.e - 1] then return false end
  g.s, g.e = g.s - 1, g.e - 1
  changed[g.s], changed[g.e] = true, false
  while changed[g.s - 1] do
    g.s = g.s - 1
    if tick and g.s % 512 == 0 then tick() end
  end
  return true
end

-- Slides each changed group as far down as equal lines allow, or back to where it lines
-- up with a change of the other side.
local function compact(ids, changed, n, other_changed, other_n, tick)
  local g, other = first_group(changed, tick), first_group(other_changed, tick)
  repeat
    if tick then tick() end
    if g.e > g.s then
      local size, earliest_end, matching_end
      repeat
        size, matching_end = g.e - g.s, nil
        while slide_up(g, ids, changed, tick) do previous_group(other, other_changed, tick) end
        earliest_end = g.e
        if other.e > other.s then matching_end = g.e end
        while slide_down(g, ids, changed, n, tick) do
          next_group(other, other_changed, other_n, tick)
          if other.e > other.s then matching_end = g.e end
        end
      until size == g.e - g.s
      if g.e ~= earliest_end and matching_end then
        while other.e == other.s do
          slide_up(g, ids, changed, tick)
          previous_group(other, other_changed, tick)
        end
      end
    end
    local more = next_group(g, changed, n, tick)
    if more then next_group(other, other_changed, other_n, tick) end
  until not more
end

-- 1-based hunks between two arrays of lines.
local function diff_hunks_lines(a_lines, b_lines, tick)
  local n, m = #a_lines, #b_lines
  if tick then tick() end
  local a, b, count_a, count_b = classify(a_lines, b_lines, tick)
  if tick then tick() end
  local pre = 0
  while pre < n and pre < m and a[pre + 1] == b[pre + 1] do
    pre = pre + 1
    if tick and pre % 512 == 0 then tick() end
  end
  local suf = 0
  while suf < n - pre and suf < m - pre and a[n - suf] == b[m - suf] do
    suf = suf + 1
    if tick and suf % 512 == 0 then tick() end
  end
  if tick then tick() end
  local ch1, ch2 = {}, {}
  local h1, at1, n1 = candidates(a, count_b, pre + 1, n - suf, n, ch1, tick)
  local h2, at2, n2 = candidates(b, count_a, pre + 1, m - suf, m, ch2, tick)
  if tick then tick() end
  search(h1, at1, n1, ch1, h2, at2, n2, ch2, tick)
  compact(a, ch1, n, ch2, m, tick)
  compact(b, ch2, m, ch1, n, tick)

  local out = {}
  local i, j = 1, 1
  while i <= n or j <= m do
    if ch1[i] or ch2[j] then
      local si, sj = i, j
      while ch1[i] do
        i = i + 1
        if tick and i % 512 == 0 then tick() end
      end
      while ch2[j] do
        j = j + 1
        if tick and j % 512 == 0 then tick() end
      end
      out[#out + 1] = { si, i - si, sj, j - sj }
    else
      i, j = i + 1, j + 1
    end
    if tick and i % 512 == 0 then tick() end
  end
  return out
end

function M.lines(a, b)
  if a == b then return {} end
  return diff_hunks_lines(split_lines(a), split_lines(b))
end

function M.lines_steps(a, b, tick)
  if a == b then return {} end
  tick = tick or function() end
  local al = split_lines(a, tick)
  local bl = split_lines(b, tick)
  return diff_hunks_lines(al, bl, tick)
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

-- Whether both sides made the very same changes: hunks o[from_o, to_o) and t[from_t, to_t).
local function same_changes(o, from_o, to_o, ol, t, from_t, to_t, tl)
  if to_o - from_o ~= to_t - from_t then return false end
  for k = 0, to_o - from_o - 1 do
    local x, y = o[from_o + k], t[from_t + k]
    if x.s ~= y.s or x.e ~= y.e or x.bc ~= y.bc then return false end
    for i = 1, x.bc do
      if ol[x.bs + i] ~= tl[y.bs + i] then return false end
    end
  end
  return true
end

function M.merge(base, ours, theirs)
  local bl = split_lines(base)
  local ol = split_lines(ours)
  local tl = split_lines(theirs)
  local O = to_edits(diff_hunks_lines(bl, ol))
  local T = to_edits(diff_hunks_lines(bl, tl))
  local pieces = {}
  local conflicts = 0
  local function add_text(s)
    if s == "" then return end
    local last = pieces[#pieces]
    if last and last.text then
      last.text = last.text .. s
    else
      pieces[#pieces + 1] = { text = s }
    end
  end
  local io, it = 1, 1
  local pos = 0
  local shift_o, shift_t = 0, 0 -- lines each side gained before the current position
  while O[io] or T[it] do
    -- One region: the earliest change and every change overlapping or touching it.
    local first_o, first_t = io, it
    local gs = math.min(O[io] and O[io].s or math.huge, T[it] and T[it].s or math.huge)
    local ge = gs
    local moved
    repeat
      moved = false
      while O[io] and O[io].s <= ge do
        ge, io, moved = math.max(ge, O[io].e), io + 1, true
      end
      while T[it] and T[it].s <= ge do
        ge, it, moved = math.max(ge, T[it].e), it + 1, true
      end
    until not moved
    add_text(concat_lines(bl, pos, gs))
    local in_o, in_t = {}, {}
    for i = first_o, io - 1 do in_o[#in_o + 1] = O[i] end
    for i = first_t, it - 1 do in_t[#in_t + 1] = T[i] end
    if #in_t == 0 then
      add_text(side_text(bl, ol, in_o, gs, ge))
    elseif #in_o == 0 then
      add_text(side_text(bl, tl, in_t, gs, ge))
    elseif same_changes(O, first_o, io, ol, T, first_t, it, tl) then
      add_text(side_text(bl, ol, in_o, gs, ge))
    else
      pieces[#pieces + 1] = {
        ours = side_text(bl, ol, in_o, gs, ge), base = concat_lines(bl, gs, ge),
        theirs = side_text(bl, tl, in_t, gs, ge),
        ours_line = gs + shift_o + 1, theirs_line = gs + shift_t + 1,
      }
      conflicts = conflicts + 1
    end
    for i = 1, #in_o do shift_o = shift_o + in_o[i].bc - (in_o[i].e - in_o[i].s) end
    for i = 1, #in_t do shift_t = shift_t + in_t[i].bc - (in_t[i].e - in_t[i].s) end
    pos = ge
  end
  add_text(concat_lines(bl, pos, #bl))
  return pieces, conflicts
end

return M
