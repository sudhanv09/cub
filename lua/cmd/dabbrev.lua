-- cmd.dabbrev: dynamic abbreviation (Emacs dabbrev-expand / dabbrev-completion).
-- A word is a run of config.word_char characters plus '_'. The word before point is the
-- prefix being expanded; the full word around point is never offered as a candidate.
--
-- Matching: case-sensitive when the prefix has an uppercase ASCII letter, otherwise ASCII
-- case-insensitive; the candidate is inserted as found in its buffer.
--
-- Search order: current buffer backward from the word, current buffer forward past it, then
-- the other live non-special buffers in MRU order. Scanning is chunked (CHUNK bytes) with
-- overlap so words and prefixes crossing a chunk boundary are found whole. A found word is
-- always read whole, even when it crosses the scan cap.
--
-- Commands
--   dabbrev_expand      M-/      expand the word before point. Repeating the command replaces
--                                the expansion with the next distinct candidate; past the
--                                last candidate the original text comes back with a message.
--                                Any other command ends the cycle. One undo step per press.
--   dabbrev_completion  C-M-/    collect all distinct candidates and run completion.step; a
--                                single result is inserted, several open a "Dabbrev" prompt
--                                prefilled with the prefix and a completion source over the
--                                candidates.
-- Both echo a message and change nothing when there is no word before point or no candidate.
--
-- Variables
--   dabbrev_max_scan_bytes  maximum bytes read by each directional scan; applies to other
--                           buffers in dabbrev_expand and to every buffer in
--                           dabbrev_completion (0 = unlimited). Default 65536.
--
-- Registers completion.styles.dabbrev_prefix for case-aware prefix matching.
local commands = require "commands"
local buffer = require "buffer"
local view = require "view"
local edit = require "edit"
local echo = require "echo"
local vars = require "vars"
local prompt = require "prompt"
local completion = require "completion"
local hooks = require "hooks"

local M = {}

local CHUNK = 4096
local STYLE = "dabbrev_prefix"

vars.define("dabbrev_max_scan_bytes", {
  default = 65536,
  type = { integer = { min = 0 } },
  doc = "Maximum bytes read per directional dabbrev scan (0 = unlimited).",
})

local function has_upper(s)
  return s:find("[A-Z]") ~= nil
end

-- Case-aware prefix match used by dabbrev_completion and its prompt.
local function match_prefix(field, text)
  if field == "" then return true end
  if has_upper(field) then
    return text:sub(1, #field) == field
  end
  return text:sub(1, #field):lower() == field:lower()
end

completion.styles[STYLE] = match_prefix

---------------------------------------------------------------------------
-- Word characters
---------------------------------------------------------------------------

-- Default word_char predicate: ASCII alnum or '_', and any non-ASCII byte (UTF-8 char).
local function is_word_byte(b)
  return b == 95 or (b >= 48 and b <= 57) or (b >= 65 and b <= 90)
    or (b >= 97 and b <= 122) or b >= 128
end

local function word_predicate(buf)
  local wc = vars.get("word_char", buf) or vars.info("word_char").default
  local default = wc == vars.info("word_char").default
  if default then
    return nil, true
  end
  return wc, false
end

local function is_word_char(ch, wc)
  return ch == "_" or wc(ch)
end

local function narrow_bounds(buf)
  local n = package.loaded.narrow
  if n and n.bounds then return n.bounds(buf) end
  return 0, buf:len()
end

-- Start and end of the full word around point, and the prefix before point.
local function word_context(buf, point)
  local lo, len = narrow_bounds(buf)
  local wc, default = word_predicate(buf)
  local function char_at(pos)
    local nxt = buf:next_char(pos)
    return buf:read(pos, nxt - pos)
  end
  local function word_at_pos(pos)
    if default then
      local b = buf:read(pos, 1):byte()
      return is_word_byte(b)
    end
    return is_word_char(char_at(pos), wc)
  end
  local function word_before_pos(pos)
    local prev = buf:prev_char(pos)
    if prev < lo then return false end
    if default then
      local b = buf:read(prev, pos - prev):byte()
      -- The last byte is the final byte of the previous character; ASCII < 128.
      if pos - prev == 1 then return is_word_byte(b) end
      return true
    end
    return is_word_char(buf:read(prev, pos - prev), wc)
  end

  local start = point
  while start > lo and word_before_pos(start) do
    start = buf:prev_char(start)
  end
  local finish = point
  while finish < len and word_at_pos(finish) do
    finish = buf:next_char(finish)
  end
  local prefix = buf:read(start, point - start)
  return start, prefix, finish, wc, default
end

local function is_word_start(buf, pos, wc, default)
  if pos == 0 then return true end
  if default then
    return not is_word_byte(buf:read(pos - 1, 1):byte())
  end
  local prev = buf:prev_char(pos)
  return not is_word_char(buf:read(prev, pos - prev), wc)
end

local function word_finish(buf, pos, wc, default)
  local len = buf:len()
  if default then
    local p = pos
    while p < len do
      local n = math.min(CHUNK, len - p)
      local s = buf:read(p, n)
      local k = s:find("[^%w_\128-\255]")
      if k then return p + k - 1 end
      p = p + n
    end
    return len
  end
  local p = pos
  while p < len do
    local nxt = buf:next_char(p)
    if not is_word_char(buf:read(p, nxt - p), wc) then return p end
    p = nxt
  end
  return len
end

---------------------------------------------------------------------------
-- Chunked scanners
---------------------------------------------------------------------------

local Scanner = {}
Scanner.__index = Scanner

local function load_positions(self, clo, chi)
  local read_end = math.min(self.buf:len(), chi + self.needle_len - 1)
  local raw = self.buf:read(clo, read_end - clo)
  local hay = self.fold and raw:lower() or raw
  local needle = self.needle
  local limit = chi - clo -- starts strictly before chi
  local positions = {}
  local from = 1
  while true do
    local s = hay:find(needle, from, true)
    if not s then break end
    if (s - 1) < limit then positions[#positions + 1] = s end
    from = s + 1
  end
  self.positions = positions
  self.cache_lo, self.cache_hi = clo, chi
  if self.dir > 0 then self.idx = 1 else self.idx = #positions end
end

function Scanner:next_raw()
  if self.dir > 0 then
    while self.pos < self.hi do
      if not self.positions or self.pos < self.cache_lo or self.pos >= self.cache_hi then
        local clo = self.pos
        local chi = math.min(self.hi, clo + CHUNK)
        load_positions(self, clo, chi)
      end
      local positions = self.positions
      while self.idx <= #positions do
        local abs = self.cache_lo + positions[self.idx] - 1
        self.idx = self.idx + 1
        if abs >= self.pos and abs < self.cache_hi then
          if is_word_start(self.buf, abs, self.wc, self.is_default) then
            local finish = word_finish(self.buf, abs, self.wc, self.is_default)
            local word = self.buf:read(abs, finish - abs)
            self.pos = finish
            return word
          end
          self.pos = abs + 1
        end
      end
      self.positions = nil
      if self.pos < self.cache_hi then self.pos = self.cache_hi end
    end
  else
    while self.pos > self.lo do
      if not self.positions or self.pos > self.cache_hi or self.pos <= self.cache_lo then
        local chi = self.pos
        local clo = math.max(self.lo, chi - CHUNK)
        load_positions(self, clo, chi)
      end
      local positions = self.positions
      while self.idx >= 1 do
        local abs = self.cache_lo + positions[self.idx] - 1
        self.idx = self.idx - 1
        if abs < self.pos then
          if is_word_start(self.buf, abs, self.wc, self.is_default) then
            local finish = word_finish(self.buf, abs, self.wc, self.is_default)
            local word = self.buf:read(abs, finish - abs)
            self.pos = abs
            return word
          end
          self.pos = abs
        end
      end
      self.positions = nil
      if self.pos > self.cache_lo then self.pos = self.cache_lo end
    end
  end
  return nil
end

local function new_scanner(seg, needle, fold, wc, is_default)
  local s = setmetatable({
    buf = seg.buf,
    dir = seg.dir,
    lo = seg.lo,
    hi = seg.hi,
    needle = needle,
    needle_len = #needle,
    fold = fold,
    wc = wc,
    is_default = is_default,
  }, Scanner)
  s.pos = seg.dir > 0 and seg.lo or seg.hi
  return s
end

-- Segments in search order. `cap_all` caps the current buffer too (dabbrev_completion).
local function make_segments(buf, word_start, word_end, cap_all)
  local cap = vars.get("dabbrev_max_scan_bytes") or 0
  local nlo, len = narrow_bounds(buf)
  local segs = {}
  local function add(b, dir, lo, hi)
    if hi > lo then segs[#segs + 1] = { buf = b, dir = dir, lo = lo, hi = hi } end
  end
  local blo = nlo
  if cap_all and cap > 0 then blo = math.max(nlo, word_start - cap) end
  add(buf, -1, blo, word_start)
  local fhi = len
  if cap_all and cap > 0 then fhi = math.min(len, word_end + cap) end
  add(buf, 1, word_end, fhi)
  for _, b in ipairs(buffer.list()) do
    if b ~= buf and b.alive and not b.special then
      local olen = b:len()
      local ohi = olen
      if cap > 0 then ohi = math.min(olen, cap) end
      add(b, 1, 0, ohi)
    end
  end
  return segs
end

local function new_generator(segs, prefix, wc, is_default)
  local fold = not has_upper(prefix)
  local needle = fold and prefix:lower() or prefix
  return {
    segs = segs,
    index = 1,
    scanner = nil,
    prefix = prefix,
    needle = needle,
    fold = fold,
    wc = wc,
    is_default = is_default,
    seen = {},
  }
end

local function generator_next(gen)
  while true do
    if not gen.scanner then
      local seg = gen.segs[gen.index]
      if not seg then return nil end
      gen.index = gen.index + 1
      gen.scanner = new_scanner(seg, gen.needle, gen.fold, gen.wc, gen.is_default)
    end
    local word = gen.scanner:next_raw()
    if word then
      if word ~= gen.prefix and not gen.seen[word] then
        gen.seen[word] = true
        return word
      end
    else
      gen.scanner = nil
    end
  end
end

local function collect_candidates(gen)
  local out = {}
  while true do
    local w = generator_next(gen)
    if not w then break end
    out[#out + 1] = w
  end
  return out
end

---------------------------------------------------------------------------
-- Commands
---------------------------------------------------------------------------

local cycle = nil -- active dabbrev_expand cycle

hooks.add("pre_command", function(name)
  if cycle and name ~= "dabbrev_expand" then cycle = nil end
end)

local function read_only(buf)
  if buf.read_only then
    echo.error("Buffer is read-only")
    return true
  end
  return false
end

local function no_expansion(prefix)
  echo.show(string.format("No dynamic expansion for \"%s\" found", prefix))
end

local function cycle_matches(c, buf, v, point)
  return c and c.buf == buf and c.view == v
    and point == c.start + #c.current
    and buf:read(c.start, #c.current) == c.current
end

commands.define("dabbrev_expand", function()
  local buf, v = buffer.current(), view.current()
  if read_only(buf) then
    cycle = nil
    return
  end
  local point = v:point()

  if cycle_matches(cycle, buf, v, point) then
    local c = cycle
    local cand = generator_next(c.gen)
    if cand then
      if cand ~= c.current then
        edit.replace(buf, c.start, point, cand)
        v:set_point(c.start + #cand)
      end
      c.current = cand
      return
    end
    cycle = nil
    if c.current ~= c.original then
      edit.replace(buf, c.start, point, c.original)
      v:set_point(c.start + #c.original)
    end
    echo.show(string.format("No further dynamic expansion for \"%s\" found", c.original))
    return
  end
  cycle = nil

  local start, prefix, finish, wc, default = word_context(buf, point)
  if start == point then
    echo.show("No word before point")
    return
  end
  local gen = new_generator(make_segments(buf, start, finish, false), prefix, wc, default)
  local cand = generator_next(gen)
  if not cand then
    no_expansion(prefix)
    return
  end
  edit.replace(buf, start, point, cand)
  v:set_point(start + #cand)
  cycle = {
    buf = buf,
    view = v,
    start = start,
    original = prefix,
    current = cand,
    gen = gen,
  }
end, "Expand the word before point from other words in open buffers")

commands.define("dabbrev_completion", function()
  local buf, v = buffer.current(), view.current()
  if read_only(buf) then return end
  local point = v:point()
  local start, prefix, finish, wc, default = word_context(buf, point)
  if start == point then
    echo.show("No word before point")
    return
  end
  local gen = new_generator(make_segments(buf, start, finish, true), prefix, wc, default)
  local words = collect_candidates(gen)
  if #words == 0 then
    no_expansion(prefix)
    return
  end
  local cands = {}
  for i = 1, #words do cands[i] = { text = words[i] } end
  local source = {
    category = "name",
    styles = { STYLE },
    sort = "alpha",
    candidates = function() return cands end,
  }
  local completed, result = completion.step(source, prefix)
  if #result.items == 0 then
    no_expansion(prefix)
    return
  end
  if #result.items == 1 then
    if completed ~= prefix then
      edit.replace(buf, start, point, completed)
      v:set_point(start + #completed)
    end
    return
  end
  local answer = prompt.read("Dabbrev", { initial = prefix, source = source })
  if answer == nil or answer == prefix then return end
  edit.replace(buf, start, point, answer)
  v:set_point(start + #answer)
end, "Complete the word before point from all words in open buffers")

return M
