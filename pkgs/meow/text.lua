-- meow.text: finding words, lines, brackets and other things. Nothing here moves point.
local M = {}

-- The character at pos and the position after it, or nil at the end.
local function char_after(buf, pos)
  if pos >= buf:len() then return end
  local nxt = buf:next_char(pos)
  return buf:read(pos, nxt - pos), nxt
end

-- The character before pos and its position, or nil at the start.
local function char_before(buf, pos)
  if pos <= 0 then return end
  local prev = buf:prev_char(pos)
  return buf:read(prev, pos - prev), prev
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

local function line_text(buf, line)
  local s = M.line_start(buf, line)
  return buf:read(s, M.line_end(buf, line) - s)
end

function M.indentation(buf, line)
  return M.line_start(buf, line) + #line_text(buf, line):match("^[ \t]*")
end

-- ---- searching. A query is { text, plain = bool, whole = is_word test or nil }.

-- Every match of the query in [lo, hi) as { start, finish }.
function M.matches(buf, query, lo, hi)
  local text = buf:read(lo, hi - lo)
  local out, from = {}, 1
  while from <= #text do
    local ok, s, e = pcall(string.find, text, query.text, from, query.plain)
    if not ok or not s then break end
    if e < s then -- an empty match
      from = s + 1
    else
      local bs, be = lo + s - 1, lo + e
      local before = query.whole and char_before(buf, bs)
      local after = query.whole and char_after(buf, be)
      if not (before and query.whole(before)) and not (after and query.whole(after)) then
        out[#out + 1] = { bs, be }
        from = e + 1
      else
        from = s + 1
      end
    end
  end
  return out
end

-- The n-th match after pos (before it when n < 0), or nil.
function M.find(buf, pos, query, n)
  if n > 0 then
    local m = M.matches(buf, query, pos, buf:len())[n]
    if m then return m[1], m[2] end
  else
    local all = M.matches(buf, query, 0, pos)
    local m = all[#all + n + 1]
    if m then return m[1], m[2] end
  end
end

-- ---- brackets

local PAIRS = { r = "(", s = "[", c = "{" }
local OPEN = { ["("] = true, ["["] = true, ["{"] = true }
local CLOSE = { [")"] = true, ["]"] = true, ["}"] = true }

-- The brackets around pos (of one kind when given), brackets included. Those in strings do not
-- count, except from inside the same string.
function M.around(buf, pos, kind)
  local at = pos
  while true do
    local s, e = cub.sexp.enclosing_bracket(buf, at)
    if not s then return end
    if not kind or buf:read(s, 1) == kind then return s, e + 1 end
    at = s
  end
end

-- The next bracket pair met going from pos: one that starts there, or the one around pos when
-- its end comes first. The last result says which it was: "next" or "around".
function M.next_block(buf, pos, back)
  local step = back and char_before or char_after
  while true do
    local ch, nxt = step(buf, pos)
    if not ch then return end
    local s, e = cub.sexp.string_bounds(buf, back and nxt or pos)
    if s then
      pos = back and s or e
    else
      if (back and CLOSE or OPEN)[ch] then
        local other = cub.sexp.move(buf, pos, back and -1 or 1)
        if not other then return end
        return math.min(pos, other), math.max(pos, other), "next"
      elseif (back and OPEN or CLOSE)[ch] then
        local bs, be = M.around(buf, pos)
        return bs, be, "around"
      end
      pos = nxt
    end
  end
end

-- ---- things

local function blank(buf, line) return line_text(buf, line):match("^%s*$") ~= nil end

local function paragraph(buf, pos)
  local first = buf:byte_to_line(pos)
  if blank(buf, first) then return end
  local last = first
  while first > 0 and not blank(buf, first - 1) do first = first - 1 end
  while last + 1 < buf:line_count() and not blank(buf, last + 1) do last = last + 1 end
  return M.line_start(buf, first), M.line_end(buf, last)
end

local function sentence(buf, pos)
  local ps, pe = paragraph(buf, pos)
  if not ps then return end
  local text = buf:read(ps, pe - ps)
  local s = 1
  while true do
    local _, e = text:find("[.?!][\"')%]]*%f[%s%z]", s)
    e = e or #text
    if ps + e >= pos or e == #text then return ps + s - 1, ps + e end
    s = text:find("%S", e + 1)
    if not s then return end
  end
end

-- A function or other top-level block: from the unindented line above to the end of what is
-- indented under it, with an unindented closing line ("}", ")", "end").
local function defun(buf, pos)
  local function closing(line) return line_text(buf, line):match("^[%]})]") or line_text(buf, line):match("^end%f[%W]") end
  local function starts(line)
    local text = line_text(buf, line)
    return text:match("^%S") and not text:match("^{") and not closing(line)
  end
  local first = buf:byte_to_line(pos)
  while first > 0 and not starts(first) do first = first - 1 end
  if not starts(first) then return end
  local last, line = first, first + 1
  while line < buf:line_count() and not starts(line) do
    if not blank(buf, line) then last = line end
    if closing(line) then break end
    line = line + 1
  end
  if buf:byte_to_line(pos) > last then return end
  return M.line_start(buf, first), M.line_end(buf, last)
end

M.THINGS = "r ( )  s [ ]  c { }  g string  e symbol  w window  b buffer  p paragraph  l line  d function  . sentence"

-- The thing a key names around pos: outer start and finish, inner start and finish, or nil.
function M.thing(v, pos, key)
  local buf = v.buf
  local s, e
  if PAIRS[key] then
    s, e = M.around(buf, pos, PAIRS[key])
    if s then return s, e, s + 1, e - 1 end
  elseif key == "g" then
    local closed
    s, e, closed = cub.sexp.string_bounds(buf, pos)
    if s then return s, e, s + 1, closed and e - 1 or e end
  elseif key == "e" then
    s, e = M.bounds(buf, pos, M.is_symbol(buf))
  elseif key == "w" then
    s = M.line_start(buf, v.scroll_line)
    e = M.line_end(buf, math.min(v.scroll_line + math.max(1, v:visible_lines()), buf:line_count()) - 1)
  elseif key == "b" then
    s, e = 0, buf:len()
  elseif key == "p" then
    s, e = paragraph(buf, pos)
    e = e and math.min(e + 1, buf:len()) -- as in Emacs, with its last newline
  elseif key == "l" or key == "v" then
    local line = buf:byte_to_line(pos)
    s, e = M.line_start(buf, line), M.line_end(buf, line)
    return s, math.min(e + 1, buf:len()), M.indentation(buf, line), e
  elseif key == "d" then
    s, e = defun(buf, pos)
  elseif key == "." then
    s, e = sentence(buf, pos)
  end
  return s, e, s, e
end

return M
