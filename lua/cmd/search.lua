-- cmd.search: incremental search (0.1 behavior).
-- Wave 4 (D8) adds backward search, smart case, highlights and query-replace here.
--
-- Commands
--   search  C-f   prompt "find: "; every change searches forward from where the search
--                 started, wrapping to the buffer start; a match is selected (mark at its
--                 start, point at its end); a miss shows the prompt as an error. Enter or C-f
--                 jumps to the next match after the current one; Escape / C-g end the search
--                 keeping the current match selected. An empty query changes nothing.
-- M.bind(map)
local keymap = require "keymap"
local commands = require "commands"
local prompt = require "prompt"
local buffer = require "buffer"
local view = require "view"

local M = {}

-- First match of `query` at or after `from`, wrapping to the buffer start.
local function find(buf, query, from)
  return buf:find(query, from) or buf:find(query, 0)
end

local function select(v, start, finish)
  v:set_point(finish)
  v:set_mark(start)
  v:sync()
end

commands.define("search", function()
  local buf, v = buffer.current(), view.current()
  local origin = v:point()
  local match -- start of the current match
  local query = ""

  local function search(from, state)
    if query == "" then return end
    local pos = find(buf, query, from)
    if not pos then
      state.error = true
      return
    end
    match, origin = pos, pos
    select(v, pos, pos + #query)
  end

  prompt.read("find", {
    on_change = function(text, state)
      query = text
      search(origin, state)
    end,
    keys = {
      enter = function(state)
        if match then search(buf:next_char(match), state) end
      end,
      ["C-f"] = function(state)
        if match then search(buf:next_char(match), state) end
      end,
    },
  })
end, "incremental search")

function M.bind(map)
  keymap.bind(map, "C-f", "search")
end

return M
