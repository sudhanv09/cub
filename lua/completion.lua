-- completion: sources, matching styles and the completion step. No UI and no minibuffer here.
--
-- Three layers, replaceable separately:
--   sources (lua/completion_sources.lua)  what can be completed
--   styles + step (this file)             what matches, what TAB inserts
--   list UI (lua/completion_list.lua)     the *Completions* window
--
-- Frozen interface (0.4.2 contract)
--   source: a table, passed as prompt.read(label, { source = src })
--     category      "command" | "variable" | "buffer" | "file" | "name"
--     boundary(input) -> n        optional; the completed field is input:sub(n + 1), the first n
--                                 bytes are its prefix. Default 0.
--     candidates(prefix, field, match) -> array of candidates, unfiltered or prefiltered
--         match(field, text) -> bool is the style being tried: a source that must match earlier
--         components itself (file names: "l/c/" -> "lua/cmd/") uses it.
--     words         true: identifiers without spaces; SPC completes a word, "?" lists
--     styles        optional array of style names, default { "basic", "partial" }
--   candidate: { text = string, prefix = string?, low = bool?, data = any? }
--     text          replaces the field
--     prefix        replaces the input's prefix; default: unchanged
--     low           dropped when some matching candidate is not low (ignored extensions)
--   completion.styles[name](field, text) -> bool
--   completion.matches(src, input) -> result
--     The first style with a match wins. result = { input, prefix, field, style = name | nil,
--     items = candidates sorted by completion.full, bytewise }.
--   completion.full(result, cand) -> string        the whole input with cand inserted
--   completion.step(src, input) -> new_input, result
--     TAB. One item: completion.full. Several: the longest common prefix, but only when all items
--     share one prefix and the longer text still matches the field in the winning style (typed
--     text is never lost). Otherwise new_input == input. Never splits a UTF-8 character.
--   completion.word_step(src, input) -> new_input, result
--     SPC of `words` sources: like step, but extends the field by at most one word (through the
--     next "_", "-" or "."); when nothing can be added, tries input .. "_".
local M = {}

M.styles = {}

function M.styles.basic(field, text)
  return text:sub(1, #field) == field
end

local DELIMITER = "[_%-%./ ]"

-- Partial-completion: the field is cut before each delimiter; the first piece must start the
-- text, every later one (delimiter included) must occur after the previous piece. Returns
-- where the last piece ends in the text, else nil. Taking the earliest occurrence of each
-- piece is optimal, and plain finds keep every character of the field literal.
local function partial_end(field, text)
  local delim = field:find(DELIMITER)
  local first = delim and delim - 1 or #field
  if text:sub(1, first) ~= field:sub(1, first) then return nil end
  local pos = first
  while delim do
    local next_delim = field:find(DELIMITER, delim + 1)
    local _, e = text:find(field:sub(delim, next_delim and next_delim - 1), pos + 1, true)
    if not e then return nil end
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

local DEFAULT_STYLES = { "basic", "partial" }

function M.full(result, cand)
  return (cand.prefix or result.prefix) .. cand.text
end

function M.matches(src, input)
  local n = src.boundary and src.boundary(input) or 0
  local result = { input = input, prefix = input:sub(1, n), field = input:sub(n + 1), items = {} }
  for _, name in ipairs(src.styles or DEFAULT_STYLES) do
    local match = M.styles[name]
    if match then
      local items, has_normal = {}, false
      for _, c in ipairs(src.candidates(result.prefix, result.field, match)) do
        if match(result.field, c.text) then
          items[#items + 1] = c
          has_normal = has_normal or not c.low
        end
      end
      if has_normal then
        local kept = {}
        for _, c in ipairs(items) do
          if not c.low then kept[#kept + 1] = c end
        end
        items = kept
      end
      if #items > 0 then
        table.sort(items, function(a, b)
          if a.prefix == b.prefix then return a.text < b.text end
          return M.full(result, a) < M.full(result, b)
        end)
        result.items, result.style = items, name
        break
      end
    end
  end
  return result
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
