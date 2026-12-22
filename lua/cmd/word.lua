-- cmd.word: word motion, word kills and case changes (D5).
-- A word is a run of characters for which config.word_char(ch) is true.
-- subword_mode (buffer-local minor mode, off by default) additionally stops at camelCase
-- and PascalCase boundaries: parseHTTPResponse = parse, HTTP, Response.
--
-- Commands (motion extends the selection when Shift is held, like cmd.basic; numeric prefix
-- arguments move or transform N words, negative args reverse direction)
--   forward_word         C-right / C-S-right   to the end of the next word
--   backward_word        C-left / C-S-left     to the start of the previous word
--   kill_word            C-delete              kills to the end of the next word (kill ring)
--   backward_kill_word   C-backspace           kills to the start of the previous word
--   upcase_word          M-u                   upper-cases from point to the end of the next
--   downcase_word        M-l                   word (ASCII letters only) and moves past it
--   capitalize_word      M-c
--   subword_mode         unbound               toggle camelCase/PascalCase word boundaries
-- API
--   M.word_end(buf, pos) / M.word_start(buf, pos) / M.word_move(buf, pos, n)
-- M.bind(map)
local commands = require "commands"
local keymap = require "keymap"
local buffer = require "buffer"
local view = require "view"
local edit = require "edit"
local config = require "config"
local kill = require "cmd.kill"
local modes = require "modes"
local echo = require "echo"

local M = {}

-- The character starting at pos ("" at the end of the buffer).
local function char_at(buf, pos)
  return buf:read(pos, buf:next_char(pos) - pos)
end

local function word_at(buf, pos) return config.word_char(char_at(buf, pos)) end

local function word_before(buf, pos)
  local p = buf:prev_char(pos)
  return config.word_char(buf:read(p, pos - p))
end

local function is_upper(ch)
  if #ch ~= 1 then return false end
  local b = ch:byte()
  return b >= 65 and b <= 90
end

local function is_lower(ch)
  if #ch ~= 1 then return false end
  local b = ch:byte()
  return b >= 97 and b <= 122
end

-- True when a camelCase/PascalCase boundary lies between prev_ch and cur_ch.
local function subword_boundary(prev_ch, cur_ch, next_ch)
  if not is_upper(cur_ch) then return false end
  if not is_upper(prev_ch) then return true end
  return next_ch ~= nil and is_lower(next_ch)
end

local function narrow_bounds(buf)
  local n = package.loaded.narrow
  if n and n.bounds then return n.bounds(buf) end
  return 0, buf:len()
end

local function subword_end(buf, pos)
  local _, len = narrow_bounds(buf)
  local p = pos
  while p < len do
    local q = buf:next_char(p)
    if config.word_char(buf:read(p, q - p)) then break end
    p = q
  end
  if p >= len then return p end
  local cur_end = buf:next_char(p)
  local cur_ch = buf:read(p, cur_end - p)
  while cur_end < len do
    local next_end = buf:next_char(cur_end)
    local next_ch = buf:read(cur_end, next_end - cur_end)
    if not config.word_char(next_ch) then break end
    local after_next
    if next_end < len then
      local an = buf:next_char(next_end)
      after_next = buf:read(next_end, an - next_end)
    end
    if subword_boundary(cur_ch, next_ch, after_next) then break end
    cur_ch = next_ch
    cur_end = next_end
  end
  return math.min(cur_end, len)
end

local function subword_start(buf, pos)
  local lo, len = narrow_bounds(buf)
  local p = pos
  while p > lo do
    local q = buf:prev_char(p)
    if q < lo then p = lo; break end
    if config.word_char(buf:read(q, p - q)) then break end
    p = q
  end
  if p <= lo then return lo end
  local cur_start = buf:prev_char(p)
  if cur_start < lo then return lo end
  local cur_end = p
  local cur_ch = buf:read(cur_start, cur_end - cur_start)
  while cur_start > lo do
    local left_start = buf:prev_char(cur_start)
    if left_start < lo then break end
    local left_ch = buf:read(left_start, cur_start - left_start)
    if not config.word_char(left_ch) then break end
    local next_ch
    if cur_end < len then
      local nxt_end = buf:next_char(cur_end)
      next_ch = buf:read(cur_end, nxt_end - cur_end)
    end
    if subword_boundary(left_ch, cur_ch, next_ch) then break end
    cur_ch = left_ch
    cur_end = cur_start
    cur_start = left_start
  end
  return math.max(cur_start, lo)
end

-- End of the next word: skips non-word characters, then the word.
local function word_end(buf, pos)
  if modes.is_minor_enabled(buf, "subword_mode") then return subword_end(buf, pos) end
  local _, len = narrow_bounds(buf)
  while pos < len and not word_at(buf, pos) do pos = buf:next_char(pos) end
  while pos < len and word_at(buf, pos) do pos = buf:next_char(pos) end
  return math.min(pos, len)
end

-- Start of the previous word.
local function word_start(buf, pos)
  if modes.is_minor_enabled(buf, "subword_mode") then return subword_start(buf, pos) end
  local lo = narrow_bounds(buf)
  while pos > lo and not word_before(buf, pos) do pos = buf:prev_char(pos) end
  while pos > lo and word_before(buf, pos) do pos = buf:prev_char(pos) end
  return math.max(pos, lo)
end

-- Moves from pos by n words (positive forward, negative backward).
local function word_move(buf, pos, n)
  if n > 0 then
    for _ = 1, n do pos = word_end(buf, pos) end
  elseif n < 0 then
    for _ = 1, -n do pos = word_start(buf, pos) end
  end
  return pos
end

function M.word_end(buf, pos) return word_end(buf, pos) end
function M.word_start(buf, pos) return word_start(buf, pos) end
function M.word_move(buf, pos, n) return word_move(buf, pos, n) end

local function move(pos)
  view.current():set_point(pos, { extend = keymap.shift_held() })
end

commands.define("forward_word", function()
  local buf = buffer.current()
  local pos = view.current():point()
  move(word_move(buf, pos, commands.numeric_prefix()))
end, "Move to the end of the next word")

commands.define("backward_word", function()
  local buf = buffer.current()
  local pos = view.current():point()
  move(word_move(buf, pos, -commands.numeric_prefix()))
end, "Move to the start of the previous word")

commands.define("kill_word", function()
  local buf, v = buffer.current(), view.current()
  local pos = v:point()
  local n = commands.numeric_prefix(1)
  if n == 0 then return end
  local target = word_move(buf, pos, n)
  if target > pos then
    kill.kill(edit.delete(buf, pos, target))
    v:set_point(pos)
  elseif target < pos then
    kill.kill(edit.delete(buf, target, pos), true)
    v:set_point(target)
  end
end, "Kill to the end of the next word")

commands.define("backward_kill_word", function()
  local buf, v = buffer.current(), view.current()
  local pos = v:point()
  local n = commands.numeric_prefix(1)
  if n == 0 then return end
  local target = word_move(buf, pos, -n)
  if target < pos then
    kill.kill(edit.delete(buf, target, pos), true)
    v:set_point(target)
  elseif target > pos then
    kill.kill(edit.delete(buf, pos, target))
    v:set_point(pos)
  end
end, "Kill to the start of the previous word")

-- Rewrites the text from point to the end of the next word with fn(text); point moves past it.
local function change_case(fn)
  local buf, v = buffer.current(), view.current()
  local pos = v:point()
  local n = commands.numeric_prefix(1)
  if n == 0 then return end
  if n > 0 then
    local finish = word_move(buf, pos, n)
    local old = buf:read(pos, finish - pos)
    local new = fn(old)
    if new ~= old then edit.replace(buf, pos, finish, new) end
    v:set_point(finish)
  else
    local start = word_move(buf, pos, n)
    local old = buf:read(start, pos - start)
    local new = fn(old)
    if new ~= old then edit.replace(buf, start, pos, new) end
    v:set_point(pos)
  end
end

local function upper(s) return (s:gsub("[a-z]", string.upper)) end
local function lower(s) return (s:gsub("[A-Z]", string.lower)) end

local function capitalize(s)
  local in_word = false
  return (s:gsub("[%z\1-\127\194-\244][\128-\191]*", function(ch)
    if not config.word_char(ch) then
      in_word = false
      return nil
    end
    local out = in_word and lower(ch) or upper(ch)
    in_word = true
    return out
  end))
end

commands.define("upcase_word", function() change_case(upper) end, "Upper-case to the end of the next word")
commands.define("downcase_word", function() change_case(lower) end, "Lower-case to the end of the next word")
commands.define("capitalize_word", function() change_case(capitalize) end, "Capitalize the next word")

commands.define("subword_mode", function()
  local on = modes.toggle_minor(buffer.current(), "subword_mode")
  echo.show("subword_mode" .. (on and " enabled" or " disabled"))
end, "Toggle camelCase and PascalCase word boundaries")

modes.define_minor("subword_mode", {
  doc = "Word commands also stop at camelCase and PascalCase boundaries.",
})

return M
