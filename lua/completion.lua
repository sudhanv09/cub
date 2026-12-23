-- completion: sources, matching styles and the completion step. No UI and no minibuffer here.
--
-- Three layers, replaceable separately:
--   sources (lua/completion_sources.lua)  what can be completed
--   styles + step (this file)             what matches, in which order
--   list UI (lua/completion_list.lua)     the candidate list above the prompt
--
-- Frozen interface (0.5.1 contract)
--   source: a table, passed as prompt.read(label, { source = src })
--     category      "command" | "variable" | "buffer" | "file" | "name"
--     boundary(input) -> n        optional; the completed field is input:sub(n + 1), the first n
--                                 bytes are its prefix. Default 0.
--     candidates(prefix, field, match) -> array of candidates, unfiltered or prefiltered
--         match(field, text) -> bool is the style being tried: a source that must match earlier
--         components itself (file names: "l/c/" -> "lua/cmd/") uses it.
--     styles        optional array of style names, default { "orderless", "partial" }
--     sort          "length" (default): shorter first, then bytewise by full text
--                   "alpha": bytewise by full text
--                   "none": source order
--     preselect     what Enter takes before Up / Down were used (the list part):
--                   nil: the first candidate once the completed field is not empty, else the
--                   typed text; "first": always the first candidate; "prompt": always the text
--     start(input, sink) -> job  sources that answer later (0.6.0), instead of candidates:
--         sink.add(items)      append candidate tables (filtered by the current field)
--         sink.reset()         forget the candidates collected so far
--         sink.done(message?)  finished; message is shown in the prompt line (not an error)
--         job.cancel()         stop the work (called on a new query and closing the prompt)
--       `query(input)` may return the part of the input the work depends on (default: the
--       whole input). A change of query cancels the job and starts it again; a change only
--       of the field (after boundary) re-filters the items already received and keeps the
--       job running. Streamed items stay in arrival order (never re-sorted), so rows above
--       the selection do not move as they arrive. They are filtered with styles (default
--       orderless, partial) and result.field. The result's prefix is empty: Enter takes the
--       candidate (the prompt's typed text is what is kept in history with remember_input).
--   candidate: { text = string, prefix = string?, low = bool?, data = any?,
--                match_text = string?, spans = { { start, finish }, ... }? }
--     match_text    text the styles match (default text; grep matches "file:line: text")
--     spans         0-based byte spans highlighted in the list (default: what the style matched)
--     text          replaces the field
--     prefix        replaces the input's prefix; default: unchanged
--     low           dropped when some matching candidate is not low (ignored extensions)
--   completion.styles[name](field, text) -> bool
--     basic, partial, substring, orderless (lua/orderless.lua)
--   completion.matches(src, input, rank?) -> result
--     rank: map of full candidate text -> number, higher = used more recently; may be nil.
--     The first style with a match wins. result = { input, prefix, field, style = name | nil,
--     items = candidates }. Items are ordered: exact field or field .. "/" first; then ranked
--     candidates, highest first (not for sort = "none"); then candidates whose text starts
--     with the field (non-empty field; case as in orderless); then src.sort. The order is
--     strict (source order breaks ties).
--   completion.spans(result, cand) -> { { start, finish }, ... }
--     What of cand.text matched, 0-based bytes, finish exclusive; called for visible rows only.
--   completion.full(result, cand) -> string        the whole input with cand inserted
--   completion.step(src, input) -> new_input, result
--     Extends the input. One item: completion.full. Several: the longest common prefix, but only when all items
--     share one prefix and the longer text still matches the field in the winning style (typed
--     text is never lost). Otherwise new_input == input. Never splits a UTF-8 character.
local orderless = require "orderless"

local M = {}

M.styles = {}

function M.styles.basic(field, text)
  return text:sub(1, #field) == field
end

local DELIMITER = "[_%-%./ ]"

-- Partial-completion: the field is cut before each delimiter; the first piece must start the
-- text, every later one (delimiter included) must occur after the previous piece. Returns
-- where the last piece ends in the text, else nil. Taking the earliest occurrence of each
-- piece is optimal, and plain finds keep every character of the field literal. When `spans`
-- is given, it receives the pieces it found.
local function partial_end(field, text, spans)
  local delim = field:find(DELIMITER)
  local first = delim and delim - 1 or #field
  if text:sub(1, first) ~= field:sub(1, first) then return nil end
  if spans and first > 0 then spans[#spans + 1] = { 0, first } end
  local pos = first
  while delim do
    local next_delim = field:find(DELIMITER, delim + 1)
    local piece = field:sub(delim, next_delim and next_delim - 1)
    local s, e = text:find(piece, pos + 1, true)
    if not e then return nil end
    if spans then spans[#spans + 1] = { s - 1, e } end
    pos, delim = e, next_delim
  end
  return pos
end

function M.styles.partial(field, text)
  return partial_end(field, text) ~= nil
end

function M.styles.substring(field, text)
  return text:find(field, 1, true) ~= nil
end

function M.styles.orderless(field, text)
  return orderless.compile(field):match(text)
end

local DEFAULT_STYLES = { "orderless", "partial" }

function M.full(result, cand)
  local prefix = cand.prefix or result.prefix
  if prefix == "" then return cand.text end
  return prefix .. cand.text
end

local function has_upper_ascii(s)
  for i = 1, #s do
    local b = s:byte(i)
    if b >= 65 and b <= 90 then return true end
  end
  return false
end

-- Prefix comparison only, folded like orderless when the field has no upper-case ASCII letter.
local function starts_with(text, field, len, fold)
  if #text < len then return false end
  if not fold then return text:sub(1, len) == field end
  for i = 1, len do
    local b = text:byte(i)
    if b >= 65 and b <= 90 then b = b + 32 end
    if b ~= field:byte(i) then return false end
  end
  return true
end

-- Sort keys: tier, inverted rank (only with rank), length (only "length"), full text (not
-- "none"), "\0", index. Sorting the key strings yields the contract order; the trailing index
-- keeps equal items in source order and gives the item back.
local function order_items(items, field, prefix, rank, sort)
  local n = #items
  local field_len = #field
  local field_slash = field .. "/"
  local fold = not has_upper_ascii(field)
  local use_rank = rank ~= nil and sort ~= "none"
  local by_length = sort == "length"
  local use_full = sort ~= "none"
  local keys, sorted = {}, {}
  local floor = math.floor
  for i = 1, n do
    local c = items[i]
    local text = c.text
    local full = text
    if use_full then
      local p = c.prefix or prefix
      if p ~= "" then full = p .. text end
    end
    local t, inv = 4, 0
    if text == field or text == field_slash then
      t = 1
    elseif use_rank and rank[full] ~= nil then
      t = 2
      inv = 4294967295 - floor(rank[full])
    elseif field_len > 0 and starts_with(text, field, field_len, fold) then
      t = 3
    end
    local header
    if by_length then
      local len = #full
      if use_rank then
        header = string.char(t,
          floor(inv / 16777216) % 256, floor(inv / 65536) % 256,
          floor(inv / 256) % 256, inv % 256,
          floor(len / 16777216) % 256, floor(len / 65536) % 256,
          floor(len / 256) % 256, len % 256)
      else
        header = string.char(t,
          floor(len / 16777216) % 256, floor(len / 65536) % 256,
          floor(len / 256) % 256, len % 256)
      end
    elseif use_rank then
      header = string.char(t,
        floor(inv / 16777216) % 256, floor(inv / 65536) % 256,
        floor(inv / 256) % 256, inv % 256)
    else
      header = string.char(t)
    end
    local suffix = string.char(0,
      floor(i / 16777216) % 256, floor(i / 65536) % 256,
      floor(i / 256) % 256, i % 256)
    if use_full then
      keys[i] = header .. full .. suffix
    else
      keys[i] = header .. suffix
    end
  end
  table.sort(keys)
  for i = 1, n do
    local k1, k2, k3, k4 = keys[i]:byte(-4, -1)
    sorted[i] = items[k1 * 16777216 + k2 * 65536 + k3 * 256 + k4]
  end
  return sorted
end

function M.matches(src, input, rank)
  local n = src.boundary and src.boundary(input) or 0
  local result = { input = input, prefix = input:sub(1, n), field = input:sub(n + 1), items = {}, source = src }
  local field = result.field
  local sort = src.sort or "length"
  for _, name in ipairs(src.styles or DEFAULT_STYLES) do
    local style = M.styles[name]
    if style then
      local matcher
      local cand_match = style
      if name == "orderless" then
        matcher = orderless.compile(field)
        cand_match = function(f, text)
          if f == field then return matcher:match(text) end
          return orderless.compile(f):match(text)
        end
      end
      local items, has_normal, has_low = {}, false, false
      for _, c in ipairs(src.candidates(result.prefix, field, cand_match)) do
        local hay = c.match_text or c.text
        local ok = matcher and matcher:match(hay) or style(field, hay)
        if ok then
          items[#items + 1] = c
          if c.low then has_low = true else has_normal = true end
        end
      end
      if has_normal and has_low then
        local j = 0
        for i = 1, #items do
          local c = items[i]
          if not c.low then j = j + 1; items[j] = c end
        end
        for i = j + 1, #items do items[i] = nil end
      end
      if #items > 0 then
        -- "source": exactly the order of the source, whatever was typed.
        result.items = sort == "source" and items or order_items(items, field, result.prefix, rank, sort)
        result.style = name
        result.matcher = matcher
        break
      end
    end
  end
  return result
end

-- Streamed source result: items are the candidates received so far, in arrival order
-- (no sorting); boundary splits input into prefix (the query) and field as for matches.
function M.stream_matches(src, input, items, rank)
  local n = src.boundary and src.boundary(input) or 0
  local result = { input = input, prefix = "", field = input:sub(n + 1), items = {}, source = src }
  local field = result.field
  for _, name in ipairs(src.styles or DEFAULT_STYLES) do
    local style = M.styles[name]
    if style then
      local matcher
      local cand_match = style
      if name == "orderless" then
        matcher = orderless.compile(field)
        cand_match = function(f, text)
          if f == field then return matcher:match(text) end
          return orderless.compile(f):match(text)
        end
      end
      local out, has_normal, has_low = {}, false, false
      for i = 1, #items do
        local c = items[i]
        local hay = c.match_text or c.text
        local ok = matcher and matcher:match(hay) or style(field, hay)
        if ok then
          out[#out + 1] = c
          if c.low then has_low = true else has_normal = true end
        end
      end
      if has_normal and has_low then
        local j = 0
        for i = 1, #out do
          local c = out[i]
          if not c.low then j = j + 1; out[j] = c end
        end
        for i = j + 1, #out do out[i] = nil end
      end
      if #out > 0 then
        result.items = out
        result.style = name
        result.matcher = matcher
        break
      end
    end
  end
  return result
end

function M.spans(result, cand)
  if cand.spans then return cand.spans end
  if result.source and result.source.spans then return result.source.spans(cand) end
  if not result.style or result.field == "" then return {} end
  local style = result.style
  if style == "orderless" then
    return result.matcher:spans(cand.text)
  elseif style == "basic" then
    return { { 0, #result.field } }
  elseif style == "substring" then
    local s, e = cand.text:find(result.field, 1, true)
    if not s then return {} end
    return { { s - 1, e } }
  elseif style == "partial" then
    local spans = {}
    if partial_end(result.field, cand.text, spans) then return spans end
    return {}
  end
  return {}
end

local function common_prefix(items)
  local first = items[1].text
  local n = #first
  for i = 2, #items do
    local s = items[i].text
    local k = 0
    while k < n and k < #s and first:byte(k + 1) == s:byte(k + 1) do k = k + 1 end
    n = k
  end
  while n > 0 do
    local b = first:byte(n + 1)
    if not b or b < 0x80 or b >= 0xC0 then break end
    n = n - 1
  end
  return first:sub(1, n)
end

function M.step(src, input)
  local result = M.matches(src, input)
  local items = result.items
  if #items == 0 then return input, result end
  if #items == 1 then return M.full(result, items[1]), result end
  local prefix = result.items[1].prefix or result.prefix
  for i = 2, #items do
    if (result.items[i].prefix or result.prefix) ~= prefix then return input, result end
  end
  local common = common_prefix(items)
  if #common < #result.field or not M.styles[result.style](result.field, common) then
    return input, result
  end
  return prefix .. common, result
end

return M
