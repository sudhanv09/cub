-- cmd.search: incremental search and query-replace.
--
-- Smart case: a query without an uppercase ASCII letter matches case-insensitively, one with an
-- uppercase letter matches exactly. Applies to both commands.
--
-- Commands
--   search         C-f   prompt "find: "; every change searches forward from where the search
--                        started, wrapping to the buffer start; a match is selected (mark at its
--                        start, point at its end); a miss shows the prompt as an error. Enter or
--                        C-f jumps to the next match after the current one, Shift+Enter to the
--                        previous one; both wrap around the buffer and then show
--                        "find: <query> (Wrapped)" on the echo line (the prompt stays open).
--                        Typing after a backward jump searches forward from that match.
--                        While searching every match in the visible lines is highlighted
--                        (core.ui.set_highlights); the highlights are cleared when the search
--                        ends. Escape / C-g end the search keeping the current match selected; when there is
--                        a match the query is added to the "find" prompt history (Up / Down).
--                        An empty query changes nothing.
--   query_replace  C-h   prompts "replace: " then "with: " (empty replacement allowed; empty
--                        search text or Escape cancels silently), then walks through the matches
--                        from point (no wrap), selecting each, with the prompt
--                        "replace? (y/n/!/q)":
--                          y  replace this match and go on     n  skip it
--                          !  replace this and all remaining   q / Escape / C-g  stop
--                        Other keys are ignored. The matches in the visible lines are
--                        highlighted. The whole command is one undo step. When it ends the echo
--                        line shows "Replaced N occurrences" (N may be 0); point is left after
--                        the last replacement (where it started when nothing was replaced) and
--                        the selection is cleared.
-- M.bind(map)
local core = require "core"
local keymap = require "keymap"
local commands = require "commands"
local prompt = require "prompt"
local buffer = require "buffer"
local view = require "view"
local edit = require "edit"
local echo = require "echo"

local M = {}

-- Case-insensitive unless the query has an uppercase letter.
local function find_opts(query, backward)
  return { case_fold = not query:find("%u"), backward = backward }
end

-- First match of `query` at or after `from`, wrapping to the buffer start.
-- Returns the match start (nil when there is none) and whether it wrapped.
local function find_forward(buf, query, from)
  local opts = find_opts(query)
  local pos = buf:find(query, from, opts)
  if pos then return pos, false end
  pos = buf:find(query, 0, opts)
  return pos, pos ~= nil
end

-- Last match of `query` starting before `from`, wrapping to the buffer end.
local function find_backward(buf, query, from)
  local opts = find_opts(query, true)
  local pos = buf:find(query, from, opts)
  if pos then return pos, false end
  pos = buf:find(query, buf:len(), opts)
  return pos, pos ~= nil
end

local function select(v, start, finish)
  v:set_point(finish)
  v:set_mark(start)
  v:sync()
end

-- Highlights every non-overlapping match of `query` in the visible lines ({} clears).
local function highlight(v, query)
  local ranges = {}
  if query ~= "" then
    local buf = v.buf
    local first = math.min(v.scroll_line, buf:line_count() - 1)
    local last = math.min(first + math.max(v:visible_lines(), 1) - 1, buf:line_count() - 1)
    local from = buf:line_to_byte(first)
    local _, stop = buf:line_bounds(last)
    local opts = find_opts(query)
    while true do
      local pos = buf:find(query, from, opts)
      if not pos or pos + #query > stop then break end
      ranges[#ranges + 1] = { pos, pos + #query }
      from = pos + #query
    end
  end
  core.ui.set_highlights(v.id, ranges)
end

commands.define("search", function()
  local buf, v = buffer.current(), view.current()
  local origin = v:point()
  local match -- start of the current match
  local query = ""

  local function goto_match(pos)
    match, origin = pos, pos
    select(v, pos, pos + #query)
  end

  local function search(from, state)
    if query == "" then
      highlight(v, "")
      return
    end
    local pos = find_forward(buf, query, from)
    if pos then goto_match(pos) else state.error = true end
    highlight(v, query)
  end

  local function jump(backward)
    return function(state)
      if not match then return end
      local pos, wrapped
      if backward then
        pos, wrapped = find_backward(buf, query, match)
      else
        pos, wrapped = find_forward(buf, query, buf:next_char(match))
      end
      if not pos then return end
      goto_match(pos)
      highlight(v, query)
      echo.show("find: " .. query .. (wrapped and " (Wrapped)" or ""))
    end
  end

  local function finish(state)
    if match then state.accept() else state.cancel() end
  end

  prompt.read("find", {
    on_change = function(text, state)
      query = text
      search(origin, state)
    end,
    keys = {
      enter = jump(false),
      ["C-f"] = jump(false),
      ["S-enter"] = jump(true),
      escape = finish,
      ["C-g"] = finish,
    },
  })
  highlight(v, "")
end, "incremental search")

commands.define("query_replace", function()
  local buf, v = buffer.current(), view.current()
  local from = prompt.read("replace")
  if from == nil or from == "" then return end
  local to = prompt.read("with")
  if to == nil then return end

  local opts = find_opts(from)
  local origin = v:point()
  local pos = origin    -- where the next search starts
  local last_end        -- end of the last replacement
  local match           -- start of the match being asked about
  local count = 0

  -- Selects the next match at or after pos; false when there is none.
  local function select_next()
    match = buf:find(from, pos, opts)
    if not match then return false end
    select(v, match, match + #from)
    highlight(v, from)
    return true
  end

  local function replace()
    edit.replace(buf, match, match + #from, to)
    count = count + 1
    pos = match + #to
    last_end = pos
    v:set_point(pos)
  end

  local function skip(state)
    pos = match + #from
    if not select_next() then state.accept() end
  end

  local function yes(state)
    replace()
    if not select_next() then state.accept() end
  end

  local function all(state)
    repeat
      replace()
      match = buf:find(from, pos, opts)
    until not match
    state.accept()
  end

  if select_next() then
    prompt.read("replace? (y/n/!/q)", {
      -- Typed characters that are not commands do not collect in the prompt.
      on_change = function(_, state) state.text = "" end,
      keys = {
        y = yes,
        n = skip,
        ["!"] = all,
        q = function(state) state.cancel() end,
      },
    })
  end
  highlight(v, "")
  v:set_point(last_end or origin)
  v:deactivate_mark()
  echo.show("Replaced " .. count .. " occurrences")
end, "replace text interactively")

function M.bind(map)
  keymap.bind(map, "C-f", "search")
  keymap.bind(map, "C-S-f", "search")
  keymap.bind(map, "C-h", "query_replace")
end

return M
