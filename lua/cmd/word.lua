-- cmd.word: word motion, word kills and case changes (D5).
-- A word is a run of characters for which config.word_char(ch) is true.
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
-- M.bind(map)
local commands = require "commands"
local keymap = require "keymap"
local buffer = require "buffer"
local view = require "view"
local edit = require "edit"
local config = require "config"
local kill = require "cmd.kill"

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

-- End of the next word: skips non-word characters, then the word.
local function word_end(buf, pos)
  local len = buf:len()
  while pos < len and not word_at(buf, pos) do pos = buf:next_char(pos) end
  while pos < len and word_at(buf, pos) do pos = buf:next_char(pos) end
  return pos
end

-- Start of the previous word.
local function word_start(buf, pos)
  while pos > 0 and not word_before(buf, pos) do pos = buf:prev_char(pos) end
  while pos > 0 and word_before(buf, pos) do pos = buf:prev_char(pos) end
  return pos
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

return M
