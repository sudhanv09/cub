-- org_agenda: what an Org document puts on which day. Pure: no files, no clock.
--
-- API
--   org_agenda.stamp_spans(tree, section) -> { { start, finish, kind }, ... }
--       Where Org looks for dates in a heading's own section: kind "planning", "property" or
--       "inline" (heading and body text, not comments, code or links). Offsets are relative to
--       the section, in order.
--   org_agenda.entries(tree) -> entry[]
--       Headings with a todo state or an active date, without commented and archived subtrees.
--       entry = { line, heading, todo, open, priority, title, tags, stamps }; open means a todo
--       state that is not done. stamp = { kind = "scheduled" | "deadline" | "plain", day,
--       time?, end_time?, last_day?, every?, unit?, warn?, delay? }; days are org_date day
--       numbers, times minutes into the day. tags include those of the headings above and of
--       #+filetags.
--   org_agenda.keywords(tree, NAME) -> values of its "#+NAME:" lines, not those in example blocks
--   org_agenda.file_tags(tree) -> tags   of its "#+filetags: :a:b:" lines
--   org_agenda.todo_states(tree) -> states
--       The document's todo words, from its #+TODO lines (SEQ_TODO, TYP_TODO), else TODO and
--       DONE: { words = in order, done = set, seq_of = word -> { words, typ, done = its first
--       done word } (its line), key = word -> the ASCII character of "WORD(c)", keyed = whether
--       any has one }
--   org_agenda.parse_states(values) -> states   the same from the values of such lines;
--       values.typ[i] marks those of TYP_TODO
--   org_agenda.next_state(states, word | nil, again) -> word | nil   what follows in the word's
--       line; as in Org, a TYP_TODO word goes to done unless the command is repeated
--   org_agenda.day_rows(entries, day, today) -> row[]
--       row = { entry, kind, date, time?, end_time?, days, part?, parts? } sorted for display;
--       date is the day of the stamp, days how far it lies ahead of the day shown (negative:
--       past; 0 for a repetition). As in Org, a date that
--       has passed shows today until the heading is done, a deadline shows today from 14 days
--       before (or its own "-3d"), and repeating dates show on every coming day they fall on.
--   org_agenda.todo_rows(entries) -> row[]   open headings by priority; kind and days are those
--       of the nearest deadline, else scheduled date (days counted from `today` = 0).
local doc = require "doc"
local inline = require "doc.inline"
local org_date = require "org_date"

local M = {}

local WARN_DAYS = 14
local PLANNING = { SCHEDULED = "scheduled", DEADLINE = "deadline" }
local STAMP = "()<%d%d%d%d%-%d%d%-%d%d"

function M.stamp_spans(tree, sec)
  local spans, seen = {}, {}
  local function add(start, finish, kind)
    if not seen[start] then
      seen[start] = true
      spans[#spans + 1] = { start = start, finish = finish, kind = kind }
    end
  end
  local function walk(node)
    for _, child in ipairs(node and node.children or {}) do
      if child.kind == "timestamp" then add(child.start, child.finish, "inline")
      elseif child.kind ~= "link" then walk(child) end
    end
  end
  if sec.heading then walk(doc.inline(tree, sec.heading)) end
  for _, b in ipairs(tree:blocks_sync(sec)) do
    if b.kind == "planning" or b.kind == "property" then add(b.start, b.finish, b.kind)
    elseif b.kind ~= "keyword" then walk(doc.inline(tree, b)) end
  end
  table.sort(spans, function(a, b) return a.start < b.start end)
  return spans
end

local default_states

-- "TODO(t) NEXT(n@/!) | DONE(d)" as a sequence: words, those that end it, and their keys.
local function read_sequence(states, value, typ)
  local seq, ended = { words = {}, typ = typ }, false
  for token in value:gmatch("%S+") do
    if token == "|" then
      ended = true
    else
      local word, key = token:match("^([^%(|]+)%(([^%)]*)%)")
      word = word or token:match("^([^%(|]+)") or token
      if not states.seq_of[word] then
        seq.words[#seq.words + 1] = word
        states.words[#states.words + 1] = word
        states.seq_of[word] = seq
        -- "@" and "!" ask for logging, "/" stands between them.
        key = key and key:match("^[^@!/]")
        states.key[word] = key and key:match("^[%w%p]$")
        states.keyed = states.keyed or key ~= nil
        if ended then
          states.done[word] = true
          seq.done = seq.done or word
        end
      end
    end
  end
  -- As in Org, the last word when none follows the bar.
  if not seq.done and seq.words[1] then
    seq.done = seq.words[#seq.words]
    states.done[seq.done] = true
  end
end

function M.todo_states(tree)
  local lines = { typ = {} }
  for _, sec in ipairs(tree.sections) do
    for i, value in ipairs(sec.todo_words or {}) do
      lines[#lines + 1] = value
      lines.typ[#lines] = sec.todo_words.typ[i]
    end
  end
  if not lines[1] then
    default_states = default_states or M.parse_states({ "TODO | DONE" })
    return default_states
  end
  return M.parse_states(lines)
end

function M.parse_states(lines)
  local states = { words = {}, seq_of = {}, done = {}, key = {}, keyed = false }
  for i, value in ipairs(lines) do read_sequence(states, value, lines.typ and lines.typ[i]) end
  return states
end

function M.next_state(states, word, again)
  if not word then return states.words[1] end
  local seq = states.seq_of[word]
  if seq and seq.typ and not again and not states.done[word] then return seq.done end
  local words = seq and seq.words or {}
  for i, w in ipairs(words) do
    if w == word then return words[i + 1] end
  end
end

local WARN_UNIT = { h = 0, d = 1, w = 7, m = 30.4, y = 365.25 }

-- The active date at byte `pos` of text, or nil; second value: where it ends.
local function read_stamp(text, pos, kind)
  local t, after = inline.timestamp(text, pos)
  if not t or not t.active or not org_date.valid_date(t.year, t.month, t.day) then return nil, after end
  local s = { kind = kind, day = org_date.day_number(t) }
  if t.hour then s.time = t.hour * 60 + t.minute end
  if t.end_hour then s.end_time = t.end_hour * 60 + t.end_minute end
  if t.repeat_n and t.repeat_n > 0 then s.every, s.unit = t.repeat_n, t.repeat_unit end
  local e = t.end_ts
  if kind == "plain" and e and org_date.valid_date(e.year, e.month, e.day) then
    s.last_day = org_date.day_number(e)
    if e.hour then s.end_time = e.hour * 60 + e.minute end
  end
  if kind ~= "plain" then
    local n, unit = text:sub(pos, after - 1):match(" %-%-?(%d+)([hdwmy])")
    n = n and math.floor(tonumber(n) * WARN_UNIT[unit])
    if kind == "deadline" then s.warn = n or WARN_DAYS else s.delay = n end
  end
  return s, after
end

local function stamps_of(tree, sec)
  local out = {}
  local text = sec.text
  local read_to = 1
  for _, span in ipairs(M.stamp_spans(tree, sec)) do
    if span.kind == "planning" then
      local line = text:sub(span.start + 1, span.finish)
      for key, kind in pairs(PLANNING) do
        local pos = line:match("%f[%w]" .. key .. ":%s*()<")
        out[#out + 1] = pos and read_stamp(line, pos, kind) or nil
      end
    else
      local pos = text:match(STAMP, math.max(span.start + 1, read_to))
      while pos and pos <= span.finish do
        local s, after = read_stamp(text, pos, "plain")
        out[#out + 1] = s
        read_to = after or pos + 1
        pos = text:match(STAMP, read_to)
      end
    end
  end
  return out
end

local function has_tag(h, wanted)
  for _, t in ipairs(h.tags) do
    if t == wanted then return true end
  end
  return false
end

function M.keywords(tree, name)
  local values = {}
  for _, sec in ipairs(tree.sections) do
    if sec.text:find("#+", 1, true) and sec.text:upper():find("#+" .. name .. ":", 1, true) then
      for _, b in ipairs(tree:blocks_sync(sec)) do
        if b.kind == "keyword" and b.key == name and b.value ~= "" then values[#values + 1] = b.value end
      end
    end
  end
  return values
end

function M.file_tags(tree)
  local tags = {}
  for _, value in ipairs(M.keywords(tree, "FILETAGS")) do
    for tag in value:gmatch("[^:%s]+") do tags[#tags + 1] = tag end
  end
  return tags
end

function M.entries(tree)
  local out = {}
  local above = { { level = 0, tags = M.file_tags(tree) } } -- the headings around, outermost first
  local done = M.todo_states(tree).done
  local hidden -- level of a commented or archived heading: its subtree is left out
  for _, sec in ipairs(tree.sections) do
    local h = sec.heading
    if h then
      while above[2] and above[#above].level >= h.level do above[#above] = nil end
      above[#above + 1] = h
      if hidden and h.level <= hidden then hidden = nil end
      if not hidden and (h.title == "COMMENT" or has_tag(h, "ARCHIVE")
          or sec.heading_line:sub(1, h.title_start):find("COMMENT[ \t]+$")) then
        hidden = h.level
      end
      if not hidden then
        local stamps = sec.text:find(STAMP) and stamps_of(tree, sec) or {}
        if h.todo or #stamps > 0 then
          local tags, seen = {}, {}
          for _, from in ipairs(above) do
            for _, tag in ipairs(from.tags) do
              if not seen[tag] then tags[#tags + 1], seen[tag] = tag, true end
            end
          end
          local title = h.title:gsub("<%d%d%d%d%-%d%d%-%d%d[^>]*>%-?%-?", ""):gsub("%s+", " ")
          out[#out + 1] = {
            line = tree:line_start_of(sec), heading = sec.heading_line,
            todo = h.todo, open = h.todo ~= nil and not done[h.todo], priority = h.priority,
            title = title:match("^%s*(.-)%s*$"), tags = tags, stamps = stamps,
          }
        end
      end
    end
  end
  return out
end

-- Whether a repeating date falls on `day`; its own first day does not count.
local function repeats_on(s, day)
  if not s.every or day <= s.day then return false end
  if s.unit == "d" then return (day - s.day) % s.every == 0 end
  if s.unit == "w" then return (day - s.day) % (7 * s.every) == 0 end
  if s.unit == "h" then
    -- Some repetition starts on that day.
    local from, to = (day - s.day) * 24 - math.floor((s.time or 0) / 60), 0
    to = from + 23
    return math.floor(to / s.every) * s.every >= from
  end
  local step = s.unit == "y" and 12 * s.every or s.every
  local first, now = org_date.from_day_number(s.day), org_date.from_day_number(day)
  local months = (now.year - first.year) * 12 + now.month - first.month
  -- A day past the end of its month falls into the next one.
  for k = math.floor((months - 1) / step), math.floor(months / step) do
    if k > 0 and org_date.day_number(org_date.add_months(first, k * step)) == day then return true end
  end
  return false
end

local RANK = { deadline = 2, scheduled = 4, plain = 5 }

local function rank(r)
  if r.time then return 0 end
  if r.days > 0 then return 6 end
  return RANK[r.kind] - (r.days < 0 and 1 or 0)
end

function M.day_rows(entries, day, today)
  local rows = {}
  local function add(entry, s, days, fields)
    local r = fields or {}
    r.entry, r.kind, r.date, r.days, r.order = entry, s.kind, s.day, days, #rows
    if days == 0 then r.time, r.end_time = r.time or s.time, r.end_time or s.end_time end
    rows[#rows + 1] = r
  end
  for _, entry in ipairs(entries) do
    if entry.open or not entry.todo then
      for _, s in ipairs(entry.stamps) do
        if s.last_day and s.last_day > s.day then
          if day >= s.day and day <= s.last_day then
            local parts = s.last_day - s.day + 1
            rows[#rows + 1] = {
              entry = entry, kind = s.kind, date = s.day, days = 0, order = #rows,
              part = day - s.day + 1, parts = parts,
              time = day == s.day and s.time or day == s.last_day and s.end_time or nil,
            }
          end
        elseif s.kind == "plain" then
          if day == s.day or repeats_on(s, day) then add(entry, s, 0) end
        elseif s.delay and day - s.day < s.delay then
          -- "SCHEDULED: <... -2d>" shows two days later.
        elseif day == s.day or day > today and repeats_on(s, day) then
          add(entry, s, 0)
        elseif day == today then
          local days = s.day - today
          if days < 0 or s.warn and days <= s.warn then add(entry, s, days) end
        end
      end
    end
  end
  for _, r in ipairs(rows) do r.rank = rank(r) end
  table.sort(rows, function(a, b)
    if a.rank ~= b.rank then return a.rank < b.rank end
    if a.time and a.time ~= b.time then return a.time < b.time end
    if a.days ~= b.days then return a.days < b.days end
    local pa, pb = a.entry.priority or "B", b.entry.priority or "B"
    if pa ~= pb then return pa < pb end
    return a.order < b.order
  end)
  return rows
end

function M.todo_rows(entries, today)
  local rows = {}
  for _, entry in ipairs(entries) do
    if entry.open then
      local best
      for _, s in ipairs(entry.stamps) do
        if s.kind == "deadline" or s.kind == "scheduled" and not best then best = s end
      end
      rows[#rows + 1] = {
        entry = entry, kind = best and best.kind, date = best and best.day,
        days = best and best.day - today, order = #rows,
      }
    end
  end
  table.sort(rows, function(a, b)
    local pa, pb = a.entry.priority or "B", b.entry.priority or "B"
    if pa ~= pb then return pa < pb end
    return a.order < b.order
  end)
  return rows
end

return M
