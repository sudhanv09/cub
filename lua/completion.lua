-- completion: sources, matching styles and the completion step. No UI and no minibuffer here.
--
-- Three layers, replaceable separately:
--   sources (lua/completion_sources.lua)  what can be completed
--   styles + step (this file)             what matches, what TAB inserts
--   list UI (lua/completion_list.lua)     the *Completions* window
--
-- Frozen interface (0.5.1 contract)
--   source: a table, passed as prompt.read(label, { source = src })
--     category      "command" | "variable" | "buffer" | "file" | "name"
--     boundary(input) -> n        optional; the completed field is input:sub(n + 1), the first n
--                                 bytes are its prefix. Default 0.
--     candidates(prefix, field, match) -> array of candidates, unfiltered or prefiltered
--         match(field, text) -> bool is the style being tried: a source that must match earlier
--         components itself (file names: "l/c/" -> "lua/cmd/") uses it.
--     words         true: identifiers without spaces; SPC completes a word, "?" lists
--     styles        optional array of style names, default { "orderless", "partial" }
--     sort          "length" (default): shorter first, then bytewise by full text
--                   "alpha": bytewise by full text
--                   "none": source order
--     preselect     what Enter takes before Up / Down were used (the list part):
--                   nil: the first candidate once the completed field is not empty, else the
--                   typed text; "first": always the first candidate; "prompt": always the text
--   candidate: { text = string, prefix = string?, low = bool?, data = any? }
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
--     with the field (non-empty field); then src.sort. The order is strict (source order
--     breaks ties).
--   completion.spans(result, cand) -> { { start, finish }, ... }
--     What of cand.text matched, 0-based bytes, finish exclusive; called for visible rows only.
--   completion.full(result, cand) -> string        the whole input with cand inserted
--   completion.step(src, input) -> new_input, result
--     TAB. One item: completion.full. Several: the longest common prefix, but only when all items
--     share one prefix and the longer text still matches the field in the winning style (typed
--     text is never lost). Otherwise new_input == input. Never splits a UTF-8 character.
--   completion.word_step(src, input) -> new_input, result
--     SPC of `words` sources: like step, but extends the field by at most one word (through the
--     next "_", "-" or "."); when nothing can be added, tries input .. "_".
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

function M.matches(src, input, rank)
  local n = src.boundary and src.boundary(input) or 0
  local result = { input = input, prefix = input:sub(1, n), field = input:sub(n + 1), items = {} }
  local field = result.field
  local field_slash = field .. "/"
  local field_len = #field
  local sort = src.sort or "length"
  local use_rank = rank ~= nil and sort ~= "none"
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
        local ok = matcher and matcher:match(c.text) or style(field, c.text)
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
        local alpha = sort == "alpha"
        local by_length = sort == "length"
        local need_full = alpha or by_length or use_rank
        local n = #items
        local full, tier, rnk = {}, {}, {}
        for i = 1, n do
          local c = items[i]
          local f = c.text
          if need_full then
            local prefix = c.prefix or result.prefix
            if prefix ~= "" then f = prefix .. c.text end
            full[i] = f
          end
          local t = 4
          if c.text == field or c.text == field_slash then
            t = 1
          elseif use_rank and rank[f] ~= nil then
            t = 2
            rnk[i] = rank[f]
          elseif field_len > 0 and c.text:find(field, 1, true) == 1 then
            t = 3
          end
          tier[i] = t
        end
        local sorted = {}
        if not use_rank and sort == "none" then
          local k = 0
          for pass = 1, 3 do
            local want = pass == 1 and 1 or (pass == 2 and 3 or 4)
            for i = 1, n do
              if tier[i] == want then
                k = k + 1
                sorted[k] = items[i]
              end
            end
          end
        elseif not use_rank then
          -- Sort key strings: Lua's string sort is faster than a Lua comparator, and the
          -- mapping restores the candidates (and source order for duplicate keys).
          local keys, by_key = {}, {}
          for i = 1, n do
            local f = full[i]
            local key
            if by_length then
              local len = #f
              key = string.char(tier[i], math.floor(len / 16777216) % 256,
                math.floor(len / 65536) % 256, math.floor(len / 256) % 256, len % 256) .. f
            else
              key = string.char(tier[i]) .. f
            end
            keys[i] = key
            local v = by_key[key]
            if v == nil then
              by_key[key] = i
            elseif type(v) == "number" then
              by_key[key] = { [0] = 1, v, i }
            else
              v[#v + 1] = i
            end
          end
          table.sort(keys)
          for i = 1, n do
            local key = keys[i]
            local v = by_key[key]
            if type(v) == "number" then
              sorted[i] = items[v]
              by_key[key] = nil
            else
              local p = v[0]
              sorted[i] = items[v[p]]
              v[0] = p + 1
            end
          end
        else
          local order, lens = {}, by_length and {} or nil
          for i = 1, n do
            order[i] = i
            if lens then lens[i] = #full[i] end
          end
          table.sort(order, function(a, b)
            local ta, tb = tier[a], tier[b]
            if ta ~= tb then return ta < tb end
            if ta == 2 then
              local ra, rb = rnk[a], rnk[b]
              if ra ~= rb then return ra > rb end
            end
            if lens then
              local la, lb = lens[a], lens[b]
              if la ~= lb then return la < lb end
            end
            if alpha or by_length then
              local fa, fb = full[a], full[b]
              if fa ~= fb then return fa < fb end
            end
            return a < b
          end)
          for i = 1, n do sorted[i] = items[order[i]] end
        end
        result.items, result.style = sorted, name
        result.matcher = matcher
        break
      end
    end
  end
  return result
end

function M.spans(result, cand)
  if not result.style or result.field == "" then return {} end
  local style = result.style
  if style == "orderless" then
    local matcher = result.matcher or orderless.compile(result.field)
    return matcher:spans(cand.text)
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
  local prefix = items[1].prefix or result.prefix
  for i = 2, #items do
    if (items[i].prefix or result.prefix) ~= prefix then return input, result end
  end
  local common = common_prefix(items)
  if #common < #result.field or not M.styles[result.style](result.field, common) then
    return input, result
  end
  return prefix .. common, result
end

-- Where the match of `field` ends inside `text`, a field completed from it.
local function match_end(style, field, text)
  if style == "partial" then return partial_end(field, text) end
  if style == "substring" then
    local _, e = text:find(field, 1, true)
    return e
  end
  if style == "orderless" then
    local spans = orderless.compile(field):spans(text)
    local finish = 0
    for i = 1, #spans do
      if spans[i][2] > finish then finish = spans[i][2] end
    end
    return finish
  end
  return #field
end

function M.word_step(src, input)
  local completed, result = M.step(src, input)
  if #result.items == 0 then return input, result end
  if completed == input then
    local extended = input .. "_"
    if #M.matches(src, extended).items > 0 then return extended, result end
    return input, result
  end
  local prefix = result.items[1].prefix or result.prefix
  local field = completed:sub(#prefix + 1)
  local delim = field:find("[_%-%.]", match_end(result.style, result.field, field) + 1)
  if delim then completed = prefix .. field:sub(1, delim) end
  return completed, result
end

return M
