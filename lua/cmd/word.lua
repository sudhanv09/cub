-- cmd.word: word motion, word kills and case changes (D5).
-- A word is a run of characters for which config.word_char(ch) is true.
--
-- Commands (motion extends the selection when Shift is held, like cmd.basic)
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

local function move(pos)
  view.current():set_point(pos, { extend = keymap.shift_held() })
end

commands.define("forward_word", function()
  local buf = buffer.current()
  move(word_end(buf, view.current():point()))
end, "Move to the end of the next word")

commands.define("backward_word", function()
  local buf = buffer.current()
  move(word_start(buf, view.current():point()))
end, "Move to the start of the previous word")

commands.define("kill_word", function()
  local buf, v = buffer.current(), view.current()
  local pos = v:point()
  local finish = word_end(buf, pos)
  kill.kill(edit.delete(buf, pos, finish))
  v:set_point(pos)
end, "Kill to the end of the next word")

commands.define("backward_kill_word", function()
  local buf, v = buffer.current(), view.current()
  local pos = v:point()
  local start = word_start(buf, pos)
  kill.kill(edit.delete(buf, start, pos), true)
  v:set_point(start)
end, "Kill to the start of the previous word")

-- Rewrites the text from point to the end of the next word with fn(text); point moves past it.
local function change_case(fn)
  local buf, v = buffer.current(), view.current()
  local pos = v:point()
  local finish = word_end(buf, pos)
  local old = buf:read(pos, finish - pos)
  local new = fn(old)
  if new ~= old then edit.replace(buf, pos, finish, new) end
  v:set_point(finish)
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

function M.bind(map)
  for _, m in ipairs {
    { "C-right", "forward_word" }, { "C-left", "backward_word" },
  } do
    keymap.bind(map, m[1], m[2])
    keymap.bind(map, keymap.normalize("S-" .. m[1]), m[2])
  end
  keymap.bind(map, "C-delete", "kill_word")
  keymap.bind(map, "C-backspace", "backward_kill_word")
  keymap.bind(map, "M-u", "upcase_word")
  keymap.bind(map, "M-l", "downcase_word")
  keymap.bind(map, "M-c", "capitalize_word")
end

return M
