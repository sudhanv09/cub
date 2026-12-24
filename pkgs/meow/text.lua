-- meow.text: finding characters, words, lines and pairs. Nothing here moves point.
local M = {}

-- The character at pos and the position after it, or nil at the end.
local function char_after(buf, pos)
  local len = buf:len()
  if pos >= len then return end
  local ch = buf:read(pos, math.min(4, len - pos)):match("^[%z\1-\127\194-\244][\128-\191]*")
  if not ch then return buf:read(pos, 1), pos + 1 end
  return ch, pos + #ch
end

-- The character before pos and its position, or nil at the start.
local function char_before(buf, pos)
  if pos <= 0 then return end
  local s = math.max(0, pos - 4)
  local ch = buf:read(s, pos - s):match("[%z\1-\127\194-\244][\128-\191]*$") or buf:read(pos - 1, 1)
  return ch, pos - #ch
end

M.char_after, M.char_before = char_after, char_before

function M.is_word(buf)
  local word_char = cub.vars.get("word_char", buf)
  return function(ch) return word_char(ch) end
end

-- Symbols differ from words where a language allows more in a name: "-" in most, "_" always.
function M.is_symbol(buf)
  local word_char = cub.vars.get("word_char", buf)
  return function(ch) return ch == "_" or ch == "-" or word_char(ch) end
end

local function skip(buf, pos, step, test, want)
  while true do
    local ch, nxt = step(buf, pos)
    if not ch or (test(ch) and true or false) ~= want then return pos end
    pos = nxt
  end
end

-- n words on from pos (back when n < 0): their end, or start going back.
function M.move(buf, pos, n, test)
  local step = n < 0 and char_before or char_after
  for _ = 1, math.abs(n) do
    local first = skip(buf, pos, step, test, false)
    if not step(buf, first) then break end -- no word is left
    pos = skip(buf, first, step, test, true)
  end
  return pos
end

-- The word around pos, or ending at it: start, finish, or nil.
function M.bounds(buf, pos, test)
  local s = skip(buf, pos, char_before, test, true)
  local e = skip(buf, pos, char_after, test, true)
  if s < e then return s, e end
end

function M.line_start(buf, line) return buf:line_to_byte(line) end

-- Before the line's newline.
function M.line_end(buf, line)
  if line + 1 >= buf:line_count() then return buf:len() end
  return buf:line_to_byte(line + 1) - 1
end

-- The n-th `needle` after pos (before it when n < 0): start, finish, or nil.
function M.find(buf, pos, needle, n, accept)
  local text = buf:text()
  if n > 0 then
    local from = pos + 1
    while true do
      local s, e = text:find(needle, from, true)
      if not s then return end
      if not accept or accept(s - 1, e) then
        n = n - 1
        if n == 0 then return s - 1, e end
      end
      from = s + 1
    end
  end
  local before, from = {}, 1
  while true do
    local s, e = text:find(needle, from, true)
    if not s or e > pos then break end
    if not accept or accept(s - 1, e) then before[#before + 1] = s - 1 end
    from = s + 1
  end
  local s = before[#before + n + 1]
  if s then return s, s + #needle end
end

local PAIRS = { r = { "(", ")" }, s = { "[", "]" }, c = { "{", "}" } }

-- The pair around pos, brackets included. Brackets in strings and comments count like others.
local function pair(buf, pos, open, close)
  local text = buf:text()
  local depth, s = 0, nil
  for i = pos, 1, -1 do
    local ch = text:sub(i, i)
    if ch == close then depth = depth + 1
    elseif ch == open then
      if depth == 0 then s = i break end
      depth = depth - 1
    end
  end
  if not s then return end
  depth = 0
  for i = pos + 1, #text do
    local ch = text:sub(i, i)
    if ch == open then depth = depth + 1
    elseif ch == close then
      if depth == 0 then return s - 1, i end
      depth = depth - 1
    end
  end
end

local function paragraph(buf, pos)
  local function blank(line)
    local s = M.line_start(buf, line)
    return buf:read(s, M.line_end(buf, line) - s):match("^%s*$") ~= nil
  end
  local first = buf:byte_to_line(pos)
  if blank(first) then return end
  local last = first
  while first > 0 and not blank(first - 1) do first = first - 1 end
  while last + 1 < buf:line_count() and not blank(last + 1) do last = last + 1 end
  return M.line_start(buf, first), M.line_end(buf, last)
end

-- The thing a key names around pos: outer start and finish, inner start and finish, or nil.
function M.thing(buf, pos, key)
  if PAIRS[key] then
    local s, e = pair(buf, pos, PAIRS[key][1], PAIRS[key][2])
    if s then return s, e, s + 1, e - 1 end
  elseif key == "e" then
    local s, e = M.bounds(buf, pos, M.is_symbol(buf))
    return s, e, s, e
  elseif key == "p" then
    local s, e = paragraph(buf, pos)
    return s, e, s, e
  elseif key == "l" then
    local line = buf:byte_to_line(pos)
    local s, e = M.line_start(buf, line), M.line_end(buf, line)
    return s, math.min(e + 1, buf:len()), s, e
  elseif key == "b" then
    return 0, buf:len(), 0, buf:len()
  end
end

return M
