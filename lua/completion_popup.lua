-- completion_popup: a completion list at the cursor, updated as you type.
--
-- API
--   popup.register(name, source)    adds (or replaces) a source:
--       { priority = 0,             higher is listed first among equally good matches
--         range = function(buf, pos) -> start, length
--                                   the range [start, pos) being completed, or nil when the
--                                   source has nothing here. `length` is what is held against
--                                   completion_popup_min_length, default the characters in the
--                                   range. Must be cheap: it runs on every letter.
--         candidates = function(buf, start, pos, done, ctx)
--                                   returns an array of candidates at once, or nil and calls
--                                   done(items, incomplete, more) later; with `more` it will
--                                   call again, each time with everything so far.
--         keep = true,              a slow source: a request stays good while the field only
--                                   grows, and its whole answer is filtered again instead of
--                                   asking again. After an answer with `incomplete` a longer
--                                   field asks again (ctx.incomplete).
--         supersedes = "words",     candidates of that source which this one's answer also
--                                   offers are dropped
--         cancel = function()       the popup closed: a pending answer is of no use
--         select = function(cand, ready)
--                                   cand was selected: may set cand.doc later, then call ready()
--         accept = function(at, cand)
--                                   inserts cand instead of the plain replacement of
--                                   [at.start, at.point) in at.buf, shown by at.view
--       }
--   candidate: { text,              what is shown, and inserted unless the source accepts
--                match?,            what is matched instead of text
--                kind?, detail?,    columns beside the text
--                deprecated?,       dimmed
--                preselect?, order?,  first among equally good matches; then by `order`
--                from?,             byte where its field starts, when before the source's
--                doc?,              shown beside the list after a short rest
--                commit?,           characters that take it and are then typed
--              }
--       The popup keeps fields of its own on the candidate tables. An answer that comes after
--       point or the text left the field is dropped. A late answer joins without moving the
--       selection or the rows above it.
--   popup.state() -> { index, first, count, rows, rect, doc } | nil
--                                   what is on screen: index 0 = nothing selected, rows the
--                                   visible lines, doc = { text, rect } of the documentation
--   popup.contains(x, y) -> bool    popup.row_at(x, y) -> candidate number | nil
--   popup.scroll(delta)             wheel: scrolls the rows
--   popup.forget()                  forgets which words were used recently
--
-- Commands
--   complete_at_point           C-M-i   opens the popup at any word length
--   completion_popup_next       down, C-n  (the keys below exist only while the popup is open)
--   completion_popup_previous   up, C-p
--   completion_popup_accept     tab (selected, else first); enter only with a selection
--   completion_popup_commit     the selected candidate's commit characters
--   completion_popup_close      escape, C-g; stays closed until the next word
--
-- Typing opens it once the word before point has completion_popup_min_length characters;
-- every further letter and Backspace update it in the same event. It never opens by itself in
-- read-only or special buffers (*scratch* is no special one here), prompts, prose modes,
-- rectangle mark mode, or while a keyboard macro is defined or run.
--
-- Order: how the field matches (completion_rank), source priority, the source's preselect and
-- order, how recently a word was used, the distance to it in the buffer, the buffer it is
-- from, length and bytes. Only the rows that were looked at are sorted, and a further letter
-- filters the previous matches only.
--
-- The popup is one view over the windows (window.add_panel, placed by popup_place) showing a
-- hidden buffer with the visible rows; the documentation of the selected candidate is a
-- second one beside it, when there is room.
local core = require "core"
local buffer = require "buffer"
local commands = require "commands"
local completion_list = require "completion_list"
local decor = require "decor"
local echo = require "echo"
local edit = require "edit"
local faces = require "faces"
local hooks = require "hooks"
local keymap = require "keymap"
local minibuffer = require "minibuffer"
local popup_place = require "popup_place"
local rank = require "completion_rank"
local timer = require "timer"
local vars = require "vars"
local view = require "view"
local which_key = require "which_key"
local window = require "window"
local words = require "completion_words"

local M = {}

local ROWS = 10
local MAX_COLS = 60
local DETAIL_COLS = 80 -- the widest popup whose candidates have details
local DOC_MS = 150 -- the rest on a candidate before its documentation shows
local DOC_COLS, DOC_MIN_COLS, DOC_LINES = 60, 24, 14
local NAME = " *popup*"
local NS = "popup"
local PROSE = { ["text-mode"] = true, ["markdown-mode"] = true }
local VIEW = core.ui.VIEW
local VIEW_FLAGS = VIEW.HIDE_CURSOR + VIEW.OPAQUE

vars.define("completion_popup", {
  default = true,
  type = "boolean",
  buffer_local = true,
  doc = "Show completions at the cursor while typing.",
})

vars.define("completion_popup_min_length", {
  default = 3,
  type = { integer = { min = 1 } },
  buffer_local = true,
  doc = "Length of the word before point at which typing opens the completion popup.",
})

local sources = {} -- by priority, highest first
local by_name = {}
local ran = nil -- the command of this event, when it decides what happens to the popup
-- { buf, view, win, gen, point, low, finish, manual, anchor,
--   states = { [name] = { name, priority, source, start, field, items, request,
--                         all, asked, incomplete, offered } },
--   sorted = the first candidates in order, count, index, first, rows, rect, visible, dirty,
--   rested = the candidate whose documentation may show }
local session = nil
local dismissed = nil -- { buf, start, typed }: the word Escape was pressed on
local shown = false -- the popup has candidates: it is a panel and its keys are bound
local pop_buf, pop_view
local doc_buf, doc_view
local doc_shown = false
local rest_timer
local epoch = 0
local recent, uses = {}, 0 -- word -> when it was last used

function M.forget() recent, uses = {}, 0 end

local function used(word)
  uses = uses + 1
  recent[word] = uses
end

function M.register(name, source)
  for i = #sources, 1, -1 do
    if sources[i].name == name then table.remove(sources, i) end
  end
  local entry = { name = name }
  for k, v in pairs(source) do entry[k] = v end
  entry.priority = entry.priority or 0
  local i = 1
  while sources[i] and sources[i].priority >= entry.priority do i = i + 1 end
  table.insert(sources, i, entry)
  by_name[name] = entry
end

---------------------------------------------------------------------------
-- Keys
---------------------------------------------------------------------------

local map = keymap.new()
map.name = "completion-popup"
for key, cmd in pairs {
  down = "completion_popup_next", ["C-n"] = "completion_popup_next",
  up = "completion_popup_previous", ["C-p"] = "completion_popup_previous",
  tab = "completion_popup_accept",
  escape = "completion_popup_close", ["C-g"] = "completion_popup_close",
} do
  keymap.bind(map, key, cmd)
end
local enter_bound = false
local commit_keys = {} -- the keys bound for the selected candidate's commit characters

local function doc_text()
  local s = session
  if not s or not shown or s.index == 0 then return nil end
  local cand = s.sorted[s.index]
  if cand == s.rested and cand.doc and cand.doc ~= "" then return cand.doc end
end

-- Enter is an ordinary new line until a candidate is selected; only a selected candidate has
-- commit characters.
local function bind_selection(cand)
  if (cand ~= nil) ~= enter_bound then
    enter_bound = cand ~= nil
    if enter_bound then
      keymap.bind(map, "enter", "completion_popup_accept")
    else
      keymap.unbind(map, "enter")
    end
  end
  for i = #commit_keys, 1, -1 do
    keymap.unbind(map, commit_keys[i])
    commit_keys[i] = nil
  end
  if cand and cand.commit then
    for _, ch in ipairs(cand.commit) do
      if #ch == 1 and ch:find("^%p") then
        keymap.bind(map, ch, "completion_popup_commit")
        commit_keys[#commit_keys + 1] = ch
      end
    end
  end
end

local function present()
  local want = session ~= nil and session.count > 0
  bind_selection(want and session.index > 0 and session.sorted[session.index] or nil)
  if want ~= shown then
    shown = want
    if want then keymap.push(map) else keymap.pop(map) end
    window.panel_changed()
  end
  local doc = doc_text() ~= nil
  if doc ~= doc_shown then
    doc_shown = doc
    window.panel_changed()
  end
end

local forget_listing -- of the files source

local function close()
  local s = session
  session = nil
  timer.cancel(rest_timer)
  if s then
    for name in pairs(s.states) do
      local source = by_name[name]
      if source.cancel then source.cancel() end
    end
  end
  forget_listing()
  present()
end

---------------------------------------------------------------------------
-- Matching and order
---------------------------------------------------------------------------

-- The words around the one being typed, read once for it when the first candidate matches.
local near_buf, near_low, near_words
local function near_of(buf, low)
  if near_buf ~= buf or near_low ~= low then
    near_buf, near_low, near_words = buf, low, words.near(buf, low)
  end
  return near_words
end

-- Appends to `out` (which may be `items`) the candidates of state `st` that match its field.
local function filter(s, st, items, out)
  local field = st.field
  local matcher = rank.compile(field)
  local n = #out
  if out == items then n = 0 end
  local near
  for i = 1, #items do
    local c = items[i]
    local text = c.match or c.text
    -- A word typed in full is no completion of itself; a source that inserts more is.
    if st.source.accept or text ~= field then
      local folded = c.folded
      if not folded then
        folded = text:lower()
        c.folded = folded
      end
      local m = matcher
      if c.from and c.from < st.start then m = rank.compile(s.buf:read(c.from, st.start - c.from) .. field) end
      local tier = m:tier(text, folded)
      if tier then
        near = near or near_of(s.buf, s.low)
        c.tier, c.state = tier, st
        c.recent, c.dist = recent[text] or 0, near[text] or math.huge
        n = n + 1
        out[n] = c
      end
    end
  end
  if out == items then
    for i = #out, n + 1, -1 do out[i] = nil end
  end
  return out
end

local function less(a, b)
  if a.tier ~= b.tier then return a.tier < b.tier end
  local p, q = a.state.priority, b.state.priority
  if p ~= q then return p > q end
  if a.preselect ~= b.preselect then return a.preselect == true end
  local o, u = a.order, b.order
  if o ~= u and o and u then return o < u end
  if a.recent ~= b.recent then return a.recent > b.recent end
  if a.dist ~= b.dist then return a.dist < b.dist end
  local r, t = a.rank or 1, b.rank or 1
  if r ~= t then return r < t end
  local x, y = a.text, b.text
  if #x ~= #y then return #x < #y end
  return x < y
end

-- Extends session.sorted to the first `k` candidates.
local function sort_to(s, k)
  local sorted = s.sorted
  local need = math.min(k, s.count) - #sorted
  if need <= 0 then return end
  epoch = epoch + 1
  for i = 1, #sorted do sorted[i].taken = epoch end
  local best, n = {}, 0
  local all = need > 4 * ROWS
  for _, st in pairs(s.states) do
    local items = st.items
    for i = 1, #items do
      local c = items[i]
      if c.taken ~= epoch then
        if all then
          n = n + 1
          best[n] = c
        elseif n < need or less(c, best[n]) then
          if n < need then n = n + 1 end
          local j = n
          while j > 1 and less(c, best[j - 1]) do
            best[j] = best[j - 1]
            j = j - 1
          end
          best[j] = c
        end
      end
    end
  end
  if all then table.sort(best, less) end
  local at = #sorted
  for i = 1, need do sorted[at + i] = best[i] end
end

-- Drops what a source's answer offers from the source it supersedes.
local function supersede(s)
  for _, st in pairs(s.states) do
    local other = st.source.supersedes and s.states[st.source.supersedes]
    local offered = st.offered
    if other and offered then
      local items, n = other.items, 0
      for i = 1, #items do
        local c = items[i]
        if not offered[c.match or c.text] then
          n = n + 1
          items[n] = c
        end
      end
      for i = #items, n + 1, -1 do items[i] = nil end
    end
  end
end

local function count(s)
  local n = 0
  for _, st in pairs(s.states) do n = n + #st.items end
  s.count = n
end

-- The column the popup is under: where the word of the first source with a match starts.
local function anchor(s)
  for i = 1, #sources do
    local st = s.states[sources[i].name]
    if st and #st.items > 0 then return st.start end
  end
end

---------------------------------------------------------------------------
-- Sources
---------------------------------------------------------------------------

-- Takes the whole answer of a slow source.
local function answered(s, st, items, incomplete)
  st.all, st.incomplete = items, incomplete
  if st.source.supersedes then
    local offered = {}
    for i = 1, #items do offered[items[i].match or items[i].text] = true end
    st.offered = offered
  end
  st.items = filter(s, st, items, {})
end

-- The rows down to the selected one stay where they are when an answer joins: a row whose
-- candidate the answer has again, or supersedes, becomes the new one.
local function keep_rows(s, st)
  local sorted = s.sorted
  for i = #sorted, s.index + 1, -1 do sorted[i] = nil end
  if #sorted == 0 then return end
  local items = st.items
  local by_text = {}
  for i = #items, 1, -1 do by_text[items[i].match or items[i].text] = items[i] end
  for i = 1, #sorted do
    local row = sorted[i]
    local of = row.state.name
    if of == st.name or of == st.source.supersedes then
      local text = row.match or row.text
      local now = by_text[text]
      if now then
        sorted[i], by_text[text] = now, nil
      elseif of == st.name then
        items[#items + 1] = row
      end
    end
  end
end

local function late(st, items, incomplete)
  local s = session
  if not s or s.states[st.name] ~= st or s.buf.gen ~= s.gen or s.view:point() ~= s.point then
    return
  end
  local had = s.count
  if st.source.keep then
    answered(s, st, items, incomplete)
  else
    filter(s, st, items, st.items)
  end
  keep_rows(s, st)
  supersede(s)
  count(s)
  if had == 0 then s.anchor = anchor(s) end
  s.dirty = true
  present()
end

local function request(s, st, incomplete)
  local token = {}
  st.request, st.asked = token, st.field
  local answer, partly, returned = nil, false, false
  local function done(items, partial, more)
    if st.request ~= token then return end
    if not more then st.request = nil end
    if returned then late(st, items, partial) else answer, partly = items, partial end
  end
  local items = st.source.candidates(s.buf, st.start, s.point, done, { incomplete = incomplete })
  returned = true
  if items then st.request = nil end
  items = items or answer
  if not items then return end
  if st.source.keep then
    answered(s, st, items, partly)
  else
    filter(s, st, items, st.items)
  end
end

local function starts_with(s, prefix) return s:sub(1, #prefix) == prefix end

-- The state of `source` for this update, from the one before when its matches still hold.
local function state_for(s, old, source, start)
  local field = s.buf:read(start, s.point - start)
  local st = old and old.states[source.name]
  if st and st.start == start then
    if source.keep then
      st.field = field
      if st.all then st.items = filter(s, st, st.all, {}) end
      s.states[source.name] = st
      if not starts_with(field, st.asked) or (st.incomplete and field ~= st.asked) then
        request(s, st, st.incomplete)
      end
      return
    elseif not st.request and starts_with(field, st.field) then
      st.field = field
      s.states[source.name] = st
      filter(s, st, st.items, st.items)
      return
    end
  end
  st = {
    name = source.name, priority = source.priority, source = source,
    start = start, field = field, items = {},
  }
  s.states[source.name] = st
  request(s, st)
end

---------------------------------------------------------------------------
-- State
---------------------------------------------------------------------------

local function allowed(buf)
  if not words.indexed(buf) or buf.read_only or buf.rectangle_mark or PROSE[buf.major_mode]
    or minibuffer.depth() > 0 then
    return false
  end
  local macro = package.loaded["cmd.macro"]
  return not (macro and (macro.recording() or macro.running()))
end

local function characters(buf, start, pos)
  if start == pos then return 0 end
  local s = buf:read(start, pos - start)
  local n = #s
  for i = 1, #s do
    local b = s:byte(i)
    if b >= 0x80 and b < 0xC0 then n = n - 1 end
  end
  return n
end

-- Brings the popup up to date with point. `open` allows a popup that is not there yet.
local function update(open, manual)
  local buf, v = buffer.current(), view.current()
  local point = v:point()
  local old = session
  if old and (old.buf ~= buf or old.view ~= v) then old = nil end
  if not old and not open then return close() end
  manual = manual or (old ~= nil and old.manual)
  if not allowed(buf) or not (manual or vars.get("completion_popup", buf)) then return close() end
  local min = manual and 0 or vars.get("completion_popup_min_length", buf)
  local active, ranges = {}, {}
  local low = point
  for i = 1, #sources do
    local source = sources[i]
    local start, length = source.range(buf, point)
    if start and (length or characters(buf, start, point)) >= min then
      active[#active + 1], ranges[#ranges + 1] = source, start
      if start < low then low = start end
    end
  end
  if #active == 0 then return close() end
  if dismissed then
    if dismissed.buf == buf and dismissed.start == words.word_start(buf, point) then
      return close()
    end
    dismissed = nil
  end

  local s = {
    buf = buf, view = v, win = window.current(), gen = buf.gen, point = point,
    low = low, finish = words.word_end(buf, point), manual = manual,
    states = {}, sorted = {}, count = 0, index = 0, first = 1, dirty = true,
    visible = {},
  }
  session = s
  timer.cancel(rest_timer)
  for i = 1, #active do state_for(s, old, active[i], ranges[i]) end
  supersede(s)
  count(s)
  s.anchor = anchor(s)
  present()
end

local TYPING = { self_insert = true, delete_backward = true }

hooks.add("post_command", function(name)
  if TYPING[name] then
    ran = name
  elseif name:sub(1, 17) ~= "completion_popup_" then
    forget_listing()
    near_buf, near_words = nil, nil
  end
end)

-- A word ended by the character just typed counts as used.
local function note_used()
  local buf, point = buffer.current(), view.current():point()
  if point < 2 then return end
  local b = buf:read(point - 1, 1):byte()
  if not b or b >= 128 or (b >= 97 and b <= 122) or (b >= 65 and b <= 90)
    or (b >= 48 and b <= 57) or b == 95 then return end
  local start = words.word_start(buf, point - 1)
  if point - 1 - start > 1 then used(buf:read(start, point - 1 - start)) end
end

hooks.add("post_event", function()
  local cmd = ran
  ran = nil
  if cmd == "self_insert" then note_used() end
  if cmd then
    update(cmd == "self_insert", false)
  end
  if dismissed then
    local buf = buffer.current()
    local point = view.current():point()
    if dismissed.buf ~= buf or dismissed.start ~= words.word_start(buf, point)
      or (dismissed.typed and point == dismissed.start) then
      dismissed = nil
    end
  end
  local s = session
  if not s then return end
  local win = window.current()
  if win ~= s.win or win.view ~= s.view or s.view.buf ~= s.buf or view.current() ~= s.view then
    close()
  elseif s.buf.gen ~= s.gen or not allowed(s.buf) then -- recording, read-only, rectangle mark
    close()
  else
    local point = s.view:point()
    if point == s.point then return end
    -- Moving inside the word narrows or widens the field; leaving it ends the popup.
    if point > s.low and point <= s.finish then update(false, false) else close() end
  end
end)

hooks.add("pre_event", function(ev)
  if session and ev.kind == core.EV.FOCUS and ev.button == 0 then close() end
end)

---------------------------------------------------------------------------
-- Selection and taking
---------------------------------------------------------------------------

local function rested(s, cand)
  if session == s and s.index > 0 and s.sorted[s.index] == cand then
    s.rested = cand
    present()
  end
end

local function select_row(index)
  local s = session
  s.index = index
  timer.cancel(rest_timer)
  if index > 0 then
    local h = s.rows or ROWS
    if index < s.first then s.first = index end
    if index > s.first + h - 1 then s.first = index - h + 1 end
    sort_to(s, index)
    local cand = s.sorted[index]
    local select = cand.state.source.select
    if select then
      select(cand, function()
        if session == s and s.rested == cand then
          present()
          window.panel_changed()
        end
      end)
    end
    rest_timer = timer.after(DOC_MS, function() rested(s, cand) end)
  end
  s.dirty = true
  present()
end

local function move(delta)
  local s = session
  if s and s.count > 0 then select_row((s.index + delta) % (s.count + 1)) end
end

commands.define("completion_popup_next", function() move(1) end,
  "Select the next completion")
commands.define("completion_popup_previous", function() move(-1) end,
  "Select the previous completion")

-- Takes candidate number `index`, else the selected one, else the first.
local function accept(index)
  local s = session
  if not s or s.count == 0 then return end
  index = index or math.max(1, s.index)
  sort_to(s, index)
  local cand = s.sorted[index]
  if not cand then return end
  local st = cand.state
  local at = { buf = s.buf, view = s.view, start = cand.from or st.start, point = s.point }
  close()
  used(cand.match or cand.text)
  if st.source.accept then
    st.source.accept(at, cand)
  else
    edit.replace(at.buf, at.start, at.point, cand.text)
    at.view:set_point(at.start + #cand.text)
  end
end

commands.define("completion_popup_accept", accept, "Replace the word before point with the completion")

commands.define("completion_popup_commit", function()
  local ch = keymap.last_key()
  accept()
  commands.run("self_insert", ch)
  ran = "self_insert"
end, "Take the selected completion and type the character pressed")

commands.define("completion_popup_close", function()
  local s = session
  if not s then return end
  local start = words.word_start(s.buf, s.point)
  dismissed = { buf = s.buf, start = start, typed = s.point > start }
  close()
end, "Close the completion popup until the next word")

commands.define("complete_at_point", function()
  dismissed = nil
  if not allowed(buffer.current()) then
    echo.show("No completion here")
    return
  end
  update(true, true)
  if not session or session.count == 0 then echo.show("No completions") end
end, "Complete the word before point in a popup at the cursor")

---------------------------------------------------------------------------
-- Built-in sources
---------------------------------------------------------------------------

M.register("words", {
  range = function(buf, pos)
    local start = words.word_start(buf, pos)
    if start == pos or pos - start > words.MAX_BYTES then return nil end
    local first = buf:read(start, 1):byte()
    if first >= 48 and first <= 57 then return nil end
    return start
  end,
  candidates = function(buf, start, pos)
    -- The word at point is no completion of itself unless it is used elsewhere too.
    local word = buf:read(start, words.word_end(buf, pos) - start)
    return words.collect(buf, words.count(word) == 1 and word or nil)
  end,
})

local PATH_SCAN = 512
local PATH_DELIMITER = {}
for c in (" \t\n\r\"'`()[]{}<>=,;|"):gmatch(".") do PATH_DELIMITER[c:byte()] = true end

-- The path before pos as directory part (with its last "/") and where the name part starts.
-- Reads a short slice first so ordinary typing without "/" does not read 512 bytes or
-- query line bounds (newlines are already in PATH_DELIMITER).
local function path_before(buf, pos)
  if pos == 0 then return nil end
  local limit = math.max(0, pos - PATH_SCAN)
  local from = math.max(limit, pos - 64)
  local head = buf:read(from, pos - from)
  local slash
  local i = #head
  while i > 0 do
    local b = head:byte(i)
    if PATH_DELIMITER[b] then break end
    if b == 47 and not slash then slash = i end
    i = i - 1
  end
  if i == 0 and from > limit then
    from = limit
    head = buf:read(from, pos - from)
    slash = nil
    i = #head
    while i > 0 do
      local b = head:byte(i)
      if PATH_DELIMITER[b] then break end
      if b == 47 and not slash then slash = i end
      i = i - 1
    end
  end
  if not slash then return nil end
  local dir = head:sub(i + 1, slash)
  -- Comments and URLs are not paths.
  if dir:sub(1, 2) == "//" or dir:find("://", 1, true) then return nil end
  return dir, from + slash, #head - i
end

local listing = nil -- { buf, start, dir, items }

function forget_listing() listing = nil end

M.register("files", {
  priority = 10,
  range = function(buf, pos)
    local dir, start, length = path_before(buf, pos)
    if dir then return start, length end
  end,
  candidates = function(buf, start, pos)
    local dir = path_before(buf, pos)
    if listing and listing.buf == buf and listing.start == start and listing.dir == dir then
      return listing.items
    end
    local full = dir:gsub("^~/", function() return (os.getenv("HOME") or "~") .. "/" end)
    if full:sub(1, 1) ~= "/" then full = (buf.path and buf.path:match("^.*/") or "./") .. full end
    local items = {}
    for i, name in ipairs(core.file.list(full) or {}) do
      items[i] = { text = name, rank = name:sub(1, 1) == "." and 2 or 1 }
    end
    listing = { buf = buf, start = start, dir = dir, items = items }
    return items
  end,
})

---------------------------------------------------------------------------
-- The panel
---------------------------------------------------------------------------

local function panel_view(name)
  local buf = buffer.new(name, { special = true, read_only = true })
  local v = view.new(buf)
  v.wrap = false
  v.fill_column = 0
  v.show_whitespace = 0
  v.family = 0
  v.follow = false
  return buf, v
end

local function ensure_view()
  if not pop_view then pop_buf, pop_view = panel_view(NAME) end
end

local function show_view(v, rect)
  core.ui.set_style(v.id, faces.id("completion_popup"),
    core.ui.scale_px(popup_place.PAD_X), core.ui.scale_px(popup_place.PAD_Y))
  core.ui.set_rect(v.id, { x = rect.x, y = rect.y, w = rect.w, h = rect.h, flags = VIEW_FLAGS })
  v:invalidate()
  v:sync()
end

-- What matched of `cand` in the text shown.
local function match_spans(s, cand)
  local st = cand.state
  local field = st.field
  if cand.from and cand.from < st.start then
    field = s.buf:read(cand.from, st.start - cand.from) .. field
  end
  if field == "" then return {} end
  local m = rank.compile(field)
  local match = cand.match
  if match and match ~= cand.text then
    local at = cand.text:find(match, 1, true)
    if at then
      local spans = m:spans(match, cand.folded)
      for _, sp in ipairs(spans) do sp[1], sp[2] = sp[1] + at - 1, sp[2] + at - 1 end
      return spans
    end
    return m:spans(cand.text, cand.text:lower())
  end
  return m:spans(cand.text, cand.folded)
end

local function apply_spans(s, rows)
  local spans = {}
  local function span(start, finish, face, priority)
    if finish > start then
      spans[#spans + 1] = { start = start, finish = finish, face = face, priority = priority }
    end
  end
  for r = 1, #rows do
    local row = rows[r]
    if s.index == s.first + r - 1 then span(row.start, row.finish, "completions_highlight", 1) end
    if row.cand.deprecated then
      span(row.start, row.start + row.bytes, "completion_annotation", 2)
    else
      for _, sp in ipairs(match_spans(s, row.cand)) do
        if sp[2] <= row.bytes then
          span(row.start + sp[1], row.start + sp[2], "completion_match", 2)
        end
      end
    end
    span(row.notes, row.finish, "completion_annotation", 2)
  end
  decor.set(pop_buf, NS, spans)
end

local function pad(text, cols)
  return text .. string.rep(" ", cols - core.text.width(text))
end

-- Fills the hidden buffer with the visible rows: text, kind and detail in columns. Returns
-- their width.
local function build(s, max_cols)
  sort_to(s, s.first + s.rows - 1)
  local sanitize, shorten = completion_list.sanitize, completion_list.cut
  local texts, details = {}, {}
  local text_cols, kind_cols, detail_cols = 0, 0, 0
  for r = 1, s.rows do
    local c = s.sorted[s.first + r - 1]
    texts[r] = sanitize(c.text)
    text_cols = math.max(text_cols, core.text.width(texts[r]) + 1)
    if c.kind then kind_cols = math.max(kind_cols, #c.kind + 1) end
    if c.detail and c.detail ~= "" then
      details[r] = sanitize(c.detail)
      detail_cols = math.max(detail_cols, core.text.width(details[r]) + 1)
    end
  end
  max_cols = math.min(max_cols, detail_cols > 0 and DETAIL_COLS or MAX_COLS)
  text_cols = math.min(text_cols, max_cols - kind_cols)
  detail_cols = math.max(0, math.min(detail_cols, max_cols - text_cols - kind_cols))
  local cols = text_cols + kind_cols + detail_cols
  local lines, rows, offset = {}, {}, 0
  for r = 1, s.rows do
    local cand = s.sorted[s.first + r - 1]
    -- The column after the text is its margin, so a text as wide as the column fits.
    local text, bytes = shorten(texts[r], text_cols)
    local line = pad(text, text_cols)
    local notes = #line
    if kind_cols > 0 then line = line .. pad(cand.kind or "", kind_cols) end
    if detail_cols > 0 then
      line = line .. pad(details[r] and shorten(details[r], detail_cols - 1) or "", detail_cols)
    end
    lines[r] = line
    s.visible[r] = line:gsub("%s+$", "")
    rows[r] = {
      start = offset, finish = offset + #line, bytes = bytes, notes = offset + notes, cand = cand,
    }
    offset = offset + #line + 1
  end
  for r = #s.visible, s.rows + 1, -1 do s.visible[r] = nil end
  local text = table.concat(lines, "\n")
  if pop_buf:len() ~= #text or pop_buf:text() ~= text then
    edit.replace(pop_buf, 0, pop_buf:len(), text, { undo = false, force = true })
  end
  apply_spans(s, rows)
  return cols
end

local function sync()
  local s = session
  if not s or s.count == 0 then return end
  -- Fills the buffer for as many rows as fit.
  local function cols_of(rows, max_cols)
    if rows ~= s.rows then
      s.rows, s.dirty = rows, true
      s.first = math.max(1, math.min(s.first, s.count - rows + 1))
      if s.index > s.first + rows - 1 then s.first = s.index - rows + 1 end
    end
    if s.dirty or s.max_cols ~= max_cols then
      s.dirty, s.max_cols = false, max_cols
      s.cols = build(s, max_cols)
    end
    return s.cols
  end
  local rect = popup_place.place(s.view.id, s.anchor, math.min(ROWS, s.count), cols_of, MAX_COLS)
  if not rect then
    close()
    core.ui.set_rect(pop_view.id, { x = 0, y = 0, w = 0, h = 0, flags = VIEW_FLAGS })
    return
  end
  s.rect = rect
  show_view(pop_view, rect)
end

window.add_panel({
  visible = function() return shown and not which_key.visible() end,
  place = function(_, ids)
    ensure_view()
    ids[#ids + 1] = pop_view.id
  end,
  sync = sync,
})

-- Wraps `text` at spaces into at most `lines` lines of `cols` columns; returns them and the
-- widest one's columns.
local function wrap(text, cols, lines)
  local out, widest = {}, 0
  for line in (text .. "\n"):gmatch("([^\n]*)\n") do
    line = completion_list.sanitize(line)
    repeat
      local head = line
      if core.text.width(line) > cols then
        head = line:sub(1, core.text.fit(line, cols))
        head = head:match("^(.*%S)%s") or head
      end
      out[#out + 1] = head
      widest = math.max(widest, core.text.width(head))
      line = line:sub(#head + 1):gsub("^%s+", "")
    until line == "" or #out >= lines
    if #out >= lines then break end
  end
  return out, widest
end

-- The documentation beside the list: right of it when there is room, else left, and only on
-- the side of the word the list is on.
local function sync_doc()
  local s, doc = session, doc_text()
  if not doc then return end
  s.doc = nil
  local m = core.ui.metrics()
  local list = s.rect
  local pad_x, pad_y = core.ui.scale_px(popup_place.PAD_X), core.ui.scale_px(popup_place.PAD_Y)
  local gap = pad_x
  local right = m.fb_w - list.x - list.w - gap
  local left = list.x - gap
  local function columns(room) return math.floor((room - 2 * pad_x) / m.char_w) end
  local on_right = columns(right) >= DOC_MIN_COLS or right >= left
  local cols = math.min(DOC_COLS, columns(on_right and right or left))
  local room = list.under and m.fb_h - m.echo_h - list.y or list.y + list.h
  local fit = math.min(DOC_LINES, math.floor((room - 2 * pad_y) / m.line_h))
  if cols < DOC_MIN_COLS or fit < 1 then
    core.ui.set_rect(doc_view.id, { x = 0, y = 0, w = 0, h = 0, flags = VIEW_FLAGS })
    return
  end
  local lines, widest = wrap(doc, cols, fit)
  local text = table.concat(lines, "\n")
  if doc_buf:len() ~= #text or doc_buf:text() ~= text then
    edit.replace(doc_buf, 0, doc_buf:len(), text, { undo = false, force = true })
  end
  local w, h = widest * m.char_w + 2 * pad_x, #lines * m.line_h + 2 * pad_y
  local rect = {
    x = on_right and list.x + list.w + gap or list.x - gap - w,
    y = list.under and list.y or list.y + list.h - h,
    w = w, h = h,
  }
  s.doc = { text = text, rect = rect }
  show_view(doc_view, rect)
end

window.add_panel({
  visible = function() return doc_shown and not which_key.visible() end,
  place = function(_, ids)
    if not doc_view then doc_buf, doc_view = panel_view(" *popup doc*") end
    ids[#ids + 1] = doc_view.id
  end,
  sync = sync_doc,
})

local function on_screen()
  local s = session
  if s and s.rect and shown and not which_key.visible() then return s end
end

local function inside(r, x, y)
  return x >= r.x and x < r.x + r.w and y >= r.y and y < r.y + r.h
end

function M.contains(x, y)
  local s = on_screen()
  if not s then return false end
  return inside(s.rect, x, y) or (doc_text() ~= nil and s.doc ~= nil and inside(s.doc.rect, x, y))
end

function M.row_at(x, y)
  local s = on_screen()
  if not s or not inside(s.rect, x, y) then return nil end
  local pad = core.ui.scale_px(popup_place.PAD_Y)
  local row = math.floor((y - s.rect.y - pad) / core.ui.metrics().line_h) + 1
  if row >= 1 and row <= s.rows then return s.first + row - 1 end
end

function M.scroll(delta)
  local s = on_screen()
  if not s or s.count <= s.rows then return end
  s.first = math.max(1, math.min(s.count - s.rows + 1, s.first + delta))
  if s.index > 0 then
    s.index = math.max(s.first, math.min(s.index, s.first + s.rows - 1))
  end
  s.dirty = true
end

function M.state()
  local s = on_screen()
  if not s then return nil end
  return {
    index = s.index, first = s.first, count = s.count, rows = s.visible, rect = s.rect,
    doc = doc_text() and s.doc or nil,
  }
end

return M
