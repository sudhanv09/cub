-- completion_words: the words of the open buffers, for lua/completion_popup.lua.
--
-- API
--   words.indexed(buf) -> bool    whether buf's words are taken: not a special buffer, but
--                                 *scratch*, where code is written too
--   words.collect(first, skip) -> { cand, ... }
--                                 every distinct word of the live indexed buffers, those of
--                                 `first` before those of the other buffers (most recently
--                                 current first). A candidate is { text, folded (ASCII
--                                 lower case), rank (1 = in `first`) }, the same table on
--                                 every call; skip is left out. The array is reused by the
--                                 next call.
--   words.word_start(buf, pos) / words.word_end(buf, pos)
--                                 bounds of the word around pos, by the buffer's word_char,
--                                 looked for no further than REACH bytes from pos
--   words.near(buf, pos) -> { [word] = bytes }
--                                 distance from pos to the nearest use of each word within
--                                 NEAR bytes of it
--   words.count(text) -> n        uses of the word in the indexed text
--   words.building() -> bool      a timer is still at work on the index
--
-- A word is a run of word_char characters and '_' that does not start with a digit, 2 to 128
-- bytes long. A small buffer is indexed at once, a larger one in the background, in slices of at most SLICE seconds, from
-- buffer_opened (or from the first edit or completion that sees it). Afterwards
-- before_change / after_change take out and add back only the words the edit touches, so
-- nothing is scanned again. An edit of more than BULK bytes (a revert, a large paste), a
-- change that runs no hooks (buf:load) and a new word_char (seen by buf.gen and the
-- predicate) index the buffer anew, in the background.
local buffer = require "buffer"
local hooks = require "hooks"
local timer = require "timer"
local vars = require "vars"
require "config" -- defines word_char

local M = {}

local CHUNK = 2048
local NEAR = 8192
local BULK = 16384 -- an edit larger than this is not read in the keystroke
local STEP = 64
local SLICE = 0.0015 -- seconds; the last chunk of a slice may run past it
local PAUSE_MS = 5
local MIN_BYTES, MAX_BYTES = 2, 128
-- Far enough to see that a run is too long to be a word: a piece cut off this far from an
-- edit is over MAX_BYTES before and after it, so editing a long run costs no more than a word.
local REACH = MAX_BYTES + 1
local DEFAULT_WORD_CHAR = vars.info("word_char").default

-- buf -> { count = { [word] = n }, list = { word, ... }, slot = { [word] = index in list },
--          done = bytes indexed (ends between words), complete, gen, wc, edit }
local indexes = {}
local total = {} -- word -> uses in all buffers
local cands = {} -- word -> candidate
local epoch = 0
local collected = {} -- reused: a fresh array of 10,000 words per popup is garbage to collect
local scheduled = false

---------------------------------------------------------------------------
-- Word bounds. wc is nil for the default predicate, scanned by bytes.
---------------------------------------------------------------------------

local function custom_word_char(buf)
  local wc = vars.get("word_char", buf)
  if wc ~= DEFAULT_WORD_CHAR then return wc end
end

local function is_word_byte(b)
  return b >= 128 or (b >= 97 and b <= 122) or (b >= 65 and b <= 90)
    or (b >= 48 and b <= 57) or b == 95
end

local function word_start(buf, pos, wc, reach)
  local low = math.max(0, pos - reach)
  if wc then
    while pos > low do
      local prev = buf:prev_char(pos)
      local ch = buf:read(prev, pos - prev)
      if ch ~= "_" and not wc(ch) then break end
      pos = prev
    end
    return pos
  end
  while pos > low do
    local n = math.min(STEP, pos - low)
    local s = buf:read(pos - n, n)
    for i = n, 1, -1 do
      if not is_word_byte(s:byte(i)) then return pos - n + i end
    end
    pos = pos - n
  end
  return pos
end

local function word_end(buf, pos, wc, reach)
  local high = math.min(buf:len(), pos + reach)
  while pos < high do
    if wc then
      local nxt = buf:next_char(pos)
      local ch = buf:read(pos, nxt - pos)
      if ch ~= "_" and not wc(ch) then return pos end
      pos = nxt
    else
      local n = math.min(STEP, high - pos)
      local s = buf:read(pos, n)
      for i = 1, n do
        if not is_word_byte(s:byte(i)) then return pos + i - 1 end
      end
      pos = pos + n
    end
  end
  return pos
end

M.MAX_BYTES = MAX_BYTES -- longer words are no candidates
function M.word_start(buf, pos) return word_start(buf, pos, custom_word_char(buf), REACH) end
function M.word_end(buf, pos) return word_end(buf, pos, custom_word_char(buf), REACH) end

---------------------------------------------------------------------------
-- Counts
---------------------------------------------------------------------------

local function add(x, word)
  local n = #word
  if n < MIN_BYTES or n > MAX_BYTES then return end
  local b = word:byte(1)
  if b >= 48 and b <= 57 then return end
  local c = x.count[word]
  if c then
    x.count[word] = c + 1
  else
    x.count[word] = 1
    local i = #x.list + 1
    x.list[i], x.slot[word] = word, i
  end
  local t = total[word]
  if t then
    total[word] = t + 1
  else
    total[word] = 1
    cands[word] = { text = word, folded = word:lower(), rank = 1, seen = 0 }
  end
end

local function subtract(word, n)
  local t = total[word] - n
  if t > 0 then
    total[word] = t
  else
    total[word], cands[word] = nil, nil
  end
end

local function remove(x, word)
  local c = x.count[word]
  if not c then return end
  subtract(word, 1)
  if c > 1 then
    x.count[word] = c - 1
    return
  end
  local list, slot = x.list, x.slot
  local i, last = slot[word], list[#list]
  list[i], slot[last] = last, i
  list[#list] = nil
  slot[word], x.count[word] = nil, nil
end

-- Calls fn(x, word) for every word of text.
local function each_word(x, text, fn)
  local wc = x.wc
  if not wc then
    for word in text:gmatch("[%w_\128-\255]+") do fn(x, word) end
    return
  end
  local from = nil
  for at, ch in text:gmatch("()([%z\1-\127\194-\244][\128-\191]*)") do
    if ch == "_" or wc(ch) then
      from = from or at
    elseif from then
      fn(x, text:sub(from, at - 1))
      from = nil
    end
  end
  if from then fn(x, text:sub(from)) end
end

local function drop(buf)
  local x = indexes[buf]
  if not x then return end
  for word, n in pairs(x.count) do subtract(word, n) end
  indexes[buf] = nil
end

---------------------------------------------------------------------------
-- Background build
---------------------------------------------------------------------------

local step

local function schedule()
  if scheduled then return end
  scheduled = true
  timer.after(PAUSE_MS, step)
end

local function index_chunk(buf, x)
  local from, len = x.done, buf:len()
  local to = math.min(len, from + CHUNK)
  if to < len then to = word_end(buf, to, x.wc, len) end
  each_word(x, buf:read(from, to - from), add)
  x.done = to
  x.complete = to == len
end

function M.indexed(buf)
  return not buf.special or buf.name == "*scratch*"
end

local function start_index(buf, wc)
  drop(buf)
  local x = { count = {}, list = {}, slot = {}, done = 0, complete = false, gen = buf.gen, wc = wc }
  indexes[buf] = x
  if buf:len() <= CHUNK then index_chunk(buf, x) else schedule() end
  return x
end

-- The buffer's index, started (or started over) when needed; nil for a special buffer.
local function index_of(buf)
  if not M.indexed(buf) or not buf.alive then return nil end
  local x = indexes[buf]
  local wc = custom_word_char(buf)
  if x and x.gen == buf.gen and x.wc == wc then return x end
  return start_index(buf, wc)
end

function step()
  scheduled = false
  local deadline = os.clock() + SLICE
  local stale = {}
  for buf, x in pairs(indexes) do
    if x.gen ~= buf.gen then
      stale[#stale + 1] = buf
    else
      while not x.complete and os.clock() < deadline do index_chunk(buf, x) end
    end
  end
  for i = 1, #stale do index_of(stale[i]) end
  for _, x in pairs(indexes) do
    if not x.complete then
      schedule()
      return
    end
  end
end

---------------------------------------------------------------------------
-- Edits
---------------------------------------------------------------------------

hooks.add("before_change", function(buf, start, finish)
  local x = index_of(buf)
  if not x then return end
  x.edit = nil
  if finish - start > BULK then
    start_index(buf, x.wc)
    return
  end
  if not x.complete and start - REACH >= x.done then return end
  local s = word_start(buf, start, x.wc, REACH)
  if not x.complete and s >= x.done then return end
  local e = word_end(buf, finish, x.wc, REACH)
  if x.complete or e <= x.done then
    each_word(x, buf:read(s, e - s), remove)
    x.edit = { start = s, finish = e }
  else
    -- Partly indexed: forget the indexed part, the build comes by again.
    each_word(x, buf:read(s, x.done - s), remove)
    x.done = s
  end
end)

hooks.add("after_change", function(buf, start, new_finish, old_len)
  local x = indexes[buf]
  if not x then return end
  if new_finish - start > BULK then
    start_index(buf, x.wc)
    return
  end
  x.gen = buf.gen
  local e = x.edit
  if not e then return end
  x.edit = nil
  local delta = new_finish - start - old_len
  each_word(x, buf:read(e.start, e.finish + delta - e.start), add)
  x.done = x.done + delta
end)

hooks.add("buffer_opened", function(buf)
  if buf then index_of(buf) end
end)

hooks.add("buffer_killed", drop)

---------------------------------------------------------------------------
-- Queries
---------------------------------------------------------------------------

local function collect_buffer(x, rank, n)
  local list = x.list
  for i = 1, #list do
    local c = cands[list[i]]
    if c.seen ~= epoch then
      c.seen, c.rank = epoch, rank
      n = n + 1
      collected[n] = c
    end
  end
  return n
end

function M.collect(first, skip)
  epoch = epoch + 1
  local n = 0
  if cands[skip] then cands[skip].seen = epoch end
  local x = index_of(first)
  if x then n = collect_buffer(x, 1, n) end
  local rank = 1
  local bufs = buffer.list()
  for i = 1, #bufs do
    local b = bufs[i]
    local other = b ~= first and index_of(b)
    if other then
      rank = rank + 1
      n = collect_buffer(other, rank, n)
    end
  end
  for i = #collected, n + 1, -1 do collected[i] = nil end
  return collected
end

function M.near(buf, pos)
  local from = math.max(0, pos - NEAR)
  local text = buf:read(from, math.min(buf:len(), pos + NEAR) - from)
  local at, near = pos - from + 1, {}
  for i, word in text:gmatch("()([%w_\128-\255]+)") do
    local d = i < at and at - i - #word or i - at
    local best = near[word]
    if not best or d < best then near[word] = d end
  end
  return near
end

function M.count(word) return total[word] or 0 end

function M.building() return scheduled end

return M
