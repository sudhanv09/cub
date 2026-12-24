-- things: where the word, string, brackets ... at a position begin and end. Nothing here moves
-- point. All results are byte positions start, finish (exclusive), or nil when there is none; they
-- never leave the part of the buffer that is shown (buf:bounds()).
--
-- API
--   things.symbol(buf, pos)      a run of config.word_char characters around pos or ending at it
--   things.line(buf, pos)        the text of the line, without its indentation and newline
--   things.sentence(buf, pos)    to the next . ? or !, inside the paragraph
--   things.paragraph(buf, pos)   lines up to the next blank ones; nil on a blank line
--   things.string(buf, pos)      a string pos is in, quotes included; only closed ones
--   things.brackets(buf, pos, open?)   the brackets around pos, included; `open` asks for a kind.
--                                nil, message when they do not match
--   things.pair(buf, pos, levels?)     what the pair commands act on: the empty pair around pos,
--                                the string pos is in, the brackets that start at pos, else those
--                                around it; `levels` > 1 goes that many pairs out. nil, message?
--   things.around(buf, s, e)     the smallest of all these that holds [s, e) and more, the insides
--                                of strings and brackets among them, and its name
--   things.pairs_of(buf)         the language's opener -> closer table
local config = require "config"
local modes = require "modes"
local sexp = require "cmd.sexp"
local vars = require "vars"

local M = {}

local BRACKETS = { ["("] = ")", ["["] = "]", ["{"] = "}" }
M.BRACKETS = BRACKETS

function M.pairs_of(buf)
  local spec = modes.get_major(buf.major_mode)
  return spec and spec.pairs or vars.get("electric_pairs", buf)
end

function M.symbol(buf, pos)
  local lo, hi = buf:bounds()
  local s, e = pos, pos
  while e < hi do
    local nxt = buf:next_char(e)
    if not config.word_char(buf:read(e, nxt - e)) then break end
    e = nxt
  end
  while s > lo do
    local prev = buf:prev_char(s)
    if not config.word_char(buf:read(prev, s - prev)) then break end
    s = prev
  end
  if s < e then return s, e end
end

local function clip(buf, s, e)
  local lo, hi = buf:bounds()
  s, e = math.max(s, lo), math.min(e, hi)
  if s < e then return s, e end
end

function M.line(buf, pos)
  local line = buf:byte_to_line(pos)
  local s, e = buf:line_bounds(line)
  local text = buf:read(s, e - s)
  return clip(buf, s + #text:match("^%s*"), s + #text:gsub("%s+$", ""))
end

local function blank(buf, line) return buf:line_text(line):match("^%s*$") ~= nil end

function M.paragraph(buf, pos)
  local first = buf:byte_to_line(pos)
  if blank(buf, first) then return end
  local last = first
  local top, bottom = buf:line_range()
  while first > top and not blank(buf, first - 1) do first = first - 1 end
  while last < bottom and not blank(buf, last + 1) do last = last + 1 end
  local s = buf:line_bounds(first)
  local _, e = buf:line_bounds(last)
  return clip(buf, s, e)
end

function M.sentence(buf, pos)
  local ps, pe = M.paragraph(buf, pos)
  if not ps then return end
  local text = buf:read(ps, pe - ps)
  local from = text:find("%S") or 1
  while from do
    local _, to = text:find("[.?!][\"')%]]*%f[%s%z]", from)
    to = to or #text
    if ps + to >= pos or to == #text then return ps + from - 1, ps + to end
    from = text:find("%S", to + 1)
  end
end

function M.string(buf, pos)
  local s, e, closed = sexp.string_bounds(buf, pos)
  local lo, hi = buf:bounds()
  if s and closed and s >= lo and e <= hi then return s, e end
end

local function closes(buf, open_pos, close_pos)
  local open = buf:read(open_pos, 1)
  return (M.pairs_of(buf)[open] or BRACKETS[open]) == buf:read(close_pos, 1)
end

function M.brackets(buf, pos, open)
  local lo, hi = buf:bounds()
  while true do
    local s, last = sexp.enclosing_bracket(buf, pos)
    if not s then return nil, last end
    if s < lo or last >= hi or not closes(buf, s, last) then return end
    if not open or buf:read(s, 1) == open then return s, last + 1 end
    pos = s
  end
end

function M.pair(buf, pos, levels)
  local lo, hi = buf:bounds()
  local function first()
    if pos > lo and pos < hi and closes(buf, pos - 1, pos) then return pos - 1, pos + 1 end
    local s, e = M.string(buf, pos)
    if s then return s, e end
    local ch = pos < hi and buf:read(pos, 1)
    if ch and (M.pairs_of(buf)[ch] or BRACKETS[ch]) then
      local after, err = sexp.move(buf, pos, 1)
      if err then return nil, err end
      if after and after > pos + 1 and after <= hi and closes(buf, pos, after - 1) then return pos, after end
    end
    s, e = M.brackets(buf, pos)
    return s, s and e -- brackets that do not match elsewhere are no error here
  end
  local s, e = first()
  for _ = 2, levels or 1 do
    if not s then break end
    s, e = M.brackets(buf, s)
    if not s then return end
  end
  return s, e
end

function M.around(buf, s, e)
  local best_s, best_e, name
  local function try(what, a, b)
    if a and b and a <= s and b >= e and b - a > e - s and (not best_s or b - a < best_e - best_s) then
      best_s, best_e, name = a, b, what
    end
  end
  try("symbol", M.symbol(buf, s))
  local ss, se = M.string(buf, s)
  if ss then
    try("text in quotes", ss + 1, se - 1)
    try("string", ss, se)
  end
  local at = s
  while true do -- brackets that hold s but not e do not count
    local bs, be = M.brackets(buf, at)
    if not bs then break end
    try("text in brackets", bs + 1, be - 1)
    try("brackets", bs, be)
    if best_s and bs <= best_s then break end
    at = bs
  end
  try("line", M.line(buf, s))
  try("sentence", M.sentence(buf, s))
  try("paragraph", M.paragraph(buf, s))
  try("buffer", buf:bounds())
  return best_s, best_e, name
end

return M
