-- cmd.search: Emacs incremental search and query-replace.
--
-- Smart case: a query without an uppercase ASCII letter matches case-insensitively, one with an
-- uppercase letter matches exactly. Applies to both commands.
--
-- Commands
--   isearch_forward   prompt "I-search"; typing extends the query and searches from the search
--                     start: the current match's start, or where the search began when there is
--                     no match yet (first match at or after it). Point goes to the match end.
--   isearch_backward  prompt "I-search backward"; typing searches for the last match starting at
--                     or before the current match's start (no match yet: the last match ending at
--                     or before where the search began). Point goes to the match start.
--   search            alias of isearch_forward (the 0.2 key)
--     Inside the prompt:
--       C-s / C-r     next match forward / backward (forward from the current match end,
--                     backward ending at or before the current match start). Switching direction
--                     first keeps the current match and moves point to its other end. With an
--                     empty query they reuse the last accepted search string.
--       A search without a match fails: label "Failing I-search" (state.error = true), point
--       stays at the last match. C-s / C-r on a failing search wrap to the buffer start / end:
--       label "Wrapped I-search" (kept for the rest of the search). " backward" is appended to
--       the label for backward searches.
--       enter         accepts: point stays, the mark is set (inactive) where the search began,
--                     a non-empty query becomes the last search string and enters the prompt
--                     history (of the label the search started with).
--       C-g / escape  restores point, mark state and scroll; nothing is saved.
--     The mark is inactive during the search; the view scrolls to show the match. Decor
--     namespace "search" on the view: the current match with face isearch (priority 20), the
--     other matches in the visible lines with face match (priority 10); cleared at the end.
--   query_replace     prompts "Query replace" then "Query replace <from> with" (empty search text
--                     or Escape cancels silently; empty replacement allowed), then walks the
--                     matches from point (no wrap) with the single-key prompt
--                     "Query replacing <from> with <to> (y/n/!/q)", point at each match end:
--                       y  replace this match and go on     n  skip it
--                       !  replace this and all remaining   q / Escape / C-g  stop
--                     Other keys are ignored. Matches are highlighted as in isearch. The whole
--                     command is one undo step. At the end the echo line shows
--                     "Replaced N occurrences"; point is left after the last replacement (where
--                     it started when nothing was replaced) and the mark is inactive.
-- M.bind(map)
local keymap = require "keymap"
local commands = require "commands"
local prompt = require "prompt"
local view = require "view"
local edit = require "edit"
local echo = require "echo"
local decor = require "decor"

local M = {}

local NS = "search"
local last_search -- last accepted isearch string

local function find_opts(query, backward)
  return { case_fold = not query:find("%u"), backward = backward }
end

local function find_forward(buf, query, from)
  if from > buf:len() then return nil end
  return buf:find(query, from, find_opts(query))
end

-- Last match starting before `before`.
local function find_starting_before(buf, query, before)
  if before < 1 then return nil end
  return buf:find(query, before, find_opts(query, true))
end

-- Last match ending at or before `pos`.
local function find_ending_by(buf, query, pos)
  return find_starting_before(buf, query, pos - #query + 1)
end

-- Highlights [cur, cur + #query) as the current match (cur may be nil) and every other
-- non-overlapping match of query in the visible lines.
local function highlight(v, query, cur)
  local spans = {}
  if cur then spans[1] = { start = cur, finish = cur + #query, face = "isearch", priority = 20 } end
  if query ~= "" then
    local buf = v.buf
    local first = math.min(v.scroll_line, buf:line_count() - 1)
    local last = math.min(first + math.max(v:visible_lines(), 1) - 1, buf:line_count() - 1)
    local from = buf:line_to_byte(first)
    local _, stop = buf:line_bounds(last)
    local opts = find_opts(query)
    while from < stop do
      local pos = buf:find(query, from, opts)
      if not pos or pos + #query > stop then break end
      if pos ~= cur then spans[#spans + 1] = { start = pos, finish = pos + #query, face = "match", priority = 10 } end
      from = pos + #query
    end
  end
  decor.set(v, NS, spans)
end

local function isearch(backward)
  local v = view.current()
  local buf = v.buf
  local origin = v:point()
  local saved = {
    mark_active = v.mark_active, scroll_line = v.scroll_line, scroll_x = v.scroll_x, follow = v.follow,
  }
  v:deactivate_mark()
  local query = ""
  local ms             -- start of the current match (valid for query) or nil
  local anchor         -- start of the last successful match: typing searches from here
  local failing, wrapped = false, false

  local function relabel(state)
    local label
    if failing then
      label = wrapped and "Failing wrapped I-search" or "Failing I-search"
    else
      label = wrapped and "Wrapped I-search" or "I-search"
    end
    state.label = backward and label .. " backward" or label
    state.error = failing
  end

  local function show_match()
    v:set_point(backward and ms or ms + #query)
    v:ensure_visible()
    highlight(v, query, ms)
  end

  -- pos: the new match start or nil (search failed; point stays).
  local function land(pos, state)
    if pos then
      ms, anchor, failing = pos, pos, false
      show_match()
    else
      ms, failing = nil, true
      highlight(v, query, nil)
    end
    relabel(state)
  end

  local function on_change(text, state)
    query = text
    if query == "" then
      ms, anchor, failing, wrapped = nil, nil, false, false
      v:set_point(origin)
      v:ensure_visible()
      highlight(v, "", nil)
      relabel(state)
      return
    end
    local pos
    if not backward then
      pos = find_forward(buf, query, anchor or origin)
    elseif anchor then
      pos = find_starting_before(buf, query, anchor + 1)
    else
      pos = find_ending_by(buf, query, origin)
    end
    land(pos, state)
  end

  local function step(to_backward)
    return function(state)
      local switched = to_backward ~= backward
      backward = to_backward
      if query == "" then
        if last_search then state.text = last_search else relabel(state) end
        return
      end
      if switched and ms then
        show_match()
        relabel(state)
        return
      end
      local pos
      if failing and not switched then
        pos = backward and find_starting_before(buf, query, buf:len() + 1) or find_forward(buf, query, 0)
        if pos then wrapped = true end
      elseif backward then
        pos = find_ending_by(buf, query, ms or v:point())
      else
        pos = find_forward(buf, query, ms and ms + #query or v:point())
      end
      if pos or not ms then
        land(pos, state)
      else
        failing = true -- the current match stays
        relabel(state)
      end
    end
  end

  local result = prompt.read(backward and "I-search backward" or "I-search", {
    on_change = on_change,
    keys = {
      ["C-s"] = step(false),
      ["C-r"] = step(true),
    },
  })
  decor.clear(v, NS)
  if result == nil then
    v:set_point(origin)
    v.mark_active = saved.mark_active
    v.scroll_line, v.scroll_x, v.follow = saved.scroll_line, saved.scroll_x, saved.follow
    return
  end
  v:set_mark(origin)
  v:deactivate_mark()
  if result ~= "" then last_search = result end
end

commands.define("isearch_forward", function() isearch(false) end, "incremental search forward")
commands.define("isearch_backward", function() isearch(true) end, "incremental search backward")
commands.define("search", function() isearch(false) end, "incremental search forward")

commands.define("query_replace", function()
  local v = view.current()
  local buf = v.buf
  local from = prompt.read("Query replace")
  if from == nil or from == "" then return end
  local to = prompt.read("Query replace " .. from .. " with")
  if to == nil then return end

  local opts = find_opts(from)
  local origin = v:point()
  local pos = origin    -- where the next search starts
  local last_end        -- end of the last replacement
  local match           -- start of the match being asked about
  local count = 0
  v:deactivate_mark()

  -- Moves to the next match at or after pos; false when there is none.
  local function next_match()
    match = buf:find(from, pos, opts)
    if not match then return false end
    v:set_point(match + #from)
    v:ensure_visible()
    highlight(v, from, match)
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
    if not next_match() then state.accept() end
  end

  local function yes(state)
    replace()
    if not next_match() then state.accept() end
  end

  local function all(state)
    repeat
      replace()
      match = buf:find(from, pos, opts)
    until not match
    state.accept()
  end

  if next_match() then
    prompt.read("Query replacing " .. from .. " with " .. to .. " (y/n/!/q)", {
      exclusive = true,
      -- Without single-key support typed characters must not collect in the prompt.
      on_change = function(_, state) state.text = "" end,
      keys = {
        y = yes,
        n = skip,
        ["!"] = all,
        q = function(state) state.cancel() end,
      },
    })
  end
  decor.clear(v, NS)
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
