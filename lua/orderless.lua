-- orderless: words in any order. No UI and no minibuffer here.
--
-- Frozen interface (0.5.1 contract)
--   orderless.compile(field) -> matcher      the last field is cached, so calling it once per
--                                            candidate costs one comparison
--   matcher:match(text) -> bool              every word of the field matches, in any order
--   matcher:spans(text) -> { { start, finish }, ... }   what matched, 0-based byte offsets with
--                                            finish exclusive, sorted and merged; words that
--                                            exclude ("!") give none
-- Words are split at spaces; "\ " is a literal space. An empty field matches everything.
-- The first character of a word selects how it matches; alone, or anywhere else, it is literal:
--   (none), =   the word occurs in the text
--   ^           the text starts with it
--   ,           its characters start words of the text, in order ("ffo" -> find_file_other)
--   ~           its characters occur in order, with gaps
--   !           the rest of the word (which may start with ^ , ~ =) does not match
-- Case matters only when some word contains an upper-case ASCII letter.
local M = {}

local Matcher = {}
Matcher.__index = Matcher

local DELIMITER = {
  [32] = true, [45] = true, [46] = true, [47] = true, [58] = true, [95] = true,
}

local function char_len(b)
  if b < 0x80 then return 1 end
  if b >= 0xF0 then return 4 end
  if b >= 0xE0 then return 3 end
  if b >= 0xC0 then return 2 end
  return 1
end

local function char_at(s, i)
  local b = s:byte(i)
  if not b then return nil end
  local len = char_len(b)
  if i + len - 1 > #s then len = 1 end
  return s:sub(i, i + len - 1), i + len
end

local function split_words(field)
  local words, word = {}, nil
  local i, len = 1, #field
  while i <= len do
    local b = field:byte(i)
    if b == 92 and i < len and field:byte(i + 1) == 32 then
      word = word or {}
      word[#word + 1] = " "
      i = i + 2
    elseif b == 32 then
      if word then
        words[#words + 1] = table.concat(word)
        word = nil
      end
      i = i + 1
    else
      word = word or {}
      word[#word + 1] = field:sub(i, i)
      i = i + 1
    end
  end
  if word then words[#words + 1] = table.concat(word) end
  return words
end

local function compile_word(word)
  local neg = false
  if word:byte(1) == 33 and #word > 1 then
    neg = true
    word = word:sub(2)
  end
  local kind, text
  local n = #word
  local b = word:byte(1)
  if n == 1 then
    kind, text = "literal", word
  elseif b == 61 then
    kind, text = "literal", word:sub(2)
  elseif b == 94 then
    kind, text = "prefix", word:sub(2)
  elseif b == 44 then
    kind, text = "initialism", word:sub(2)
  elseif b == 126 then
    kind, text = "subsequence", word:sub(2)
  else
    kind, text = "literal", word
  end
  return { neg = neg, kind = kind, text = text }
end

local function is_word_start(s, p)
  return p == 1 or DELIMITER[s:byte(p - 1)] == true
end

local function match_initialism(word, s)
  local p, slen = 1, #s
  local wi, wlen = 1, #word
  while wi <= wlen do
    local wc, wnext = char_at(word, wi)
    local found = false
    while p <= slen do
      if is_word_start(s, p) then
        local sc, snext = char_at(s, p)
        if sc == wc then
          found = true
          p = snext
          break
        end
      end
      p = p + 1
    end
    if not found then return false end
    wi = wnext
  end
  return true
end

local function match_subsequence(word, s)
  local p, slen = 1, #s
  local wi, wlen = 1, #word
  while wi <= wlen do
    local wc, wnext = char_at(word, wi)
    local found = false
    while p <= slen do
      local sc, snext = char_at(s, p)
      if sc == wc then
        found = true
        p = snext
        break
      end
      p = snext
    end
    if not found then return false end
    wi = wnext
  end
  return true
end

local function spans_initialism(word, s, out)
  local p, slen = 1, #s
  local wi, wlen = 1, #word
  while wi <= wlen do
    local wc, wnext = char_at(word, wi)
    local found = false
    while p <= slen do
      if is_word_start(s, p) then
        local sc, snext = char_at(s, p)
        if sc == wc then
          out[#out + 1] = { p - 1, snext - 1 }
          found = true
          p = snext
          break
        end
      end
      p = p + 1
    end
    if not found then return false end
    wi = wnext
  end
  return true
end

local function spans_subsequence(word, s, out)
  local p, slen = 1, #s
  local wi, wlen = 1, #word
  while wi <= wlen do
    local wc, wnext = char_at(word, wi)
    local found = false
    while p <= slen do
      local sc, snext = char_at(s, p)
      if sc == wc then
        out[#out + 1] = { p - 1, snext - 1 }
        found = true
        p = snext
        break
      end
      p = snext
    end
    if not found then return false end
    wi = wnext
  end
  return true
end

local function word_matches(w, s)
  local kind = w.kind
  if kind == "literal" then
    return s:find(w.text, 1, true) ~= nil
  elseif kind == "prefix" then
    local t = w.text
    return s:sub(1, #t) == t
  elseif kind == "initialism" then
    return match_initialism(w.text, s)
  end
  return match_subsequence(w.text, s)
end

function Matcher:match(text)
  local words = self.words
  if #words == 0 then return true end
  local s = self.sensitive and text or text:lower()
  for i = 1, #words do
    local w = words[i]
    local ok = word_matches(w, s)
    if w.neg then ok = not ok end
    if not ok then return false end
  end
  return true
end

function Matcher:spans(text)
  local words = self.words
  if #words == 0 then return {} end
  local s = self.sensitive and text or text:lower()
  for i = 1, #words do
    local w = words[i]
    local ok = word_matches(w, s)
    if w.neg then ok = not ok end
    if not ok then return {} end
  end
  local out = {}
  for i = 1, #words do
    local w = words[i]
    if not w.neg then
      local kind = w.kind
      if kind == "literal" then
        local a, b = s:find(w.text, 1, true)
        if a then out[#out + 1] = { a - 1, b } end
      elseif kind == "prefix" then
        out[#out + 1] = { 0, #w.text }
      elseif kind == "initialism" then
        spans_initialism(w.text, s, out)
      else
        spans_subsequence(w.text, s, out)
      end
    end
  end
  if #out <= 1 then return out end
  table.sort(out, function(a, b)
    if a[1] == b[1] then return a[2] < b[2] end
    return a[1] < b[1]
  end)
  local merged = {}
  for i = 1, #out do
    local s0, f0 = out[i][1], out[i][2]
    local last = merged[#merged]
    if last and s0 <= last[2] then
      if f0 > last[2] then last[2] = f0 end
    elseif f0 > s0 then
      merged[#merged + 1] = { s0, f0 }
    end
  end
  return merged
end

local cached_field, cached_matcher

function M.compile(field)
  if cached_field == field and cached_matcher then return cached_matcher end
  local raw = split_words(field)
  local words = {}
  for i = 1, #raw do words[i] = compile_word(raw[i]) end
  local sensitive = false
  for i = 1, #field do
    local b = field:byte(i)
    if b >= 65 and b <= 90 then
      sensitive = true
      break
    end
  end
  cached_field, cached_matcher = field, setmetatable({ words = words, sensitive = sensitive }, Matcher)
  return cached_matcher
end

return M
