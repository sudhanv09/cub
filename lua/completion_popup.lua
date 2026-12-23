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
--         candidates = function(buf, start, pos, done)
--                                   returns an array of { text, ... } at once, or nil and calls
--                                   done(items) later. A late answer joins without moving the
--                                   selection or the rows above it; when point or the text has
--                                   changed meanwhile it is dropped. The popup keeps fields
--                                   of its own on the candidate tables.
--       }
--   popup.state() -> { index, first, count, rows, rect } | nil
--                                   what is on screen: index 0 = nothing selected, rows the
--                                   visible candidate texts
--   popup.contains(x, y) -> bool    popup.row_at(x, y) -> candidate number | nil
--   popup.scroll(delta)             wheel: scrolls the rows
--
-- Commands
--   complete_at_point           C-M-i   opens the popup at any word length
--   completion_popup_next       down, C-n  (the keys below exist only while the popup is open)
--   completion_popup_previous   up, C-p
--   completion_popup_accept     tab (selected, else first); enter only with a selection
--   completion_popup_close      escape, C-g; stays closed until the next word
--
-- Typing opens it once the word before point has completion_popup_min_length characters;
-- every further letter and Backspace update it in the same event. It never opens by itself in
-- read-only or special buffers, prompts, prose modes, rectangle mark mode, or while a
-- keyboard macro is defined or run. Matching is orderless's literal style on the one word
-- before point (words starting with it first), then source priority, the buffer the word is
-- from, length and bytes. Only the rows that were looked at are sorted, and a further letter
-- filters the previous matches only.
--
-- The popup is one view over the windows (window.add_panel) showing a hidden buffer with the
-- visible rows.
local core = require "core"
local buffer = require "buffer"
local commands = require "commands"
local completion_list = require "completion_list"
local decor = require "decor"
local echo = require "echo"
local edit = require "edit"
local hooks = require "hooks"
local keymap = require "keymap"
local minibuffer = require "minibuffer"
local orderless = require "orderless"
local vars = require "vars"
local view = require "view"
local which_key = require "which_key"
local window = require "window"
local words = require "completion_words"

local M = {}

local ROWS = 10
local MAX_COLS = 60
local NAME = " *popup*"
local NS = "popup"
local PROSE = { ["text-mode"] = true, ["markdown-mode"] = true }
local VIEW = core.ui.VIEW
local VIEW_FLAGS = VIEW.HIDE_CURSOR + VIEW.DIVIDER_TOP + VIEW.DIVIDER_LEFT + VIEW.OPAQUE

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
local ran = nil -- the command of this event, when it decides what happens to the popup
-- { buf, view, win, gen, point, low, finish, manual, anchor,
--   states = { [name] = { priority, start, field, items, request } },
--   sorted = the first candidates in order, count, index, first, rows, rect, visible, dirty }
local session = nil
local dismissed = nil -- { buf, start, typed }: the word Escape was pressed on
local shown = false -- the popup has candidates: it is a panel and its keys are bound
local pop_buf, pop_view
local epoch = 0

function M.register(name, source)
  for i = #sources, 1, -1 do
    if sources[i].name == name then table.remove(sources, i) end
  end
  local entry = {
    name = name, priority = source.priority or 0,
    range = source.range, candidates = source.candidates,
  }
  local i = 1
  while sources[i] and sources[i].priority >= entry.priority do i = i + 1 end
  table.insert(sources, i, entry)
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

-- Enter is an ordinary new line until a candidate is selected.
local function bind_enter(on)
  if on == enter_bound then return end
  enter_bound = on
  if on then
    keymap.bind(map, "enter", "completion_popup_accept")
  else
    keymap.unbind(map, "enter")
  end
end

local function present()
  local want = session ~= nil and session.count > 0
  bind_enter(want and session.index > 0)
  if want == shown then return end
  shown = want
  if want then keymap.push(map) else keymap.pop(map) end
  window.panel_changed()
end

local forget_listing -- of the files source

local function close()
  session = nil
  forget_listing()
  present()
end

---------------------------------------------------------------------------
-- Matching and order
---------------------------------------------------------------------------

local function has_upper(s) return s:find("[A-Z]") ~= nil end

-- Appends to `out` (which may be `items`) the candidates of state `st` that match its field.
local function filter(st, items, out)
  local field = st.field
  local matcher, sensitive
  if field ~= "" then
    matcher = orderless.compile("=" .. field)
    sensitive = has_upper(field)
  end
  local n = #out
  if out == items then n = 0 end
  for i = 1, #items do
    local c = items[i]
    local text = c.text
    if text ~= field then
      local subject = text
      if matcher and not sensitive then
        subject = c.folded
        if not subject then
          subject = text:lower()
          c.folded = subject
        end
      end
      if not matcher or matcher:match(subject) then
        c.tier = (not matcher or subject:find(field, 1, true) == 1) and 0 or 1
        c.state = st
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
  local r, s = a.rank or 1, b.rank or 1
  if r ~= s then return r < s end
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

local function late(s, st, items)
  if session ~= s or s.states[st.name] ~= st
    or s.buf.gen ~= s.gen or s.view:point() ~= s.point then
    return
  end
  local had = s.count
  filter(st, items, st.items)
  count(s)
  -- The selected row and those above it stay; the rest is ordered anew.
  for i = #s.sorted, s.index + 1, -1 do s.sorted[i] = nil end
  if had == 0 then s.anchor = anchor(s) end
  s.dirty = true
  present()
end

local function request(s, source, st)
  local token = {}
  st.request = token
  local answer, returned = nil, false
  local function done(items)
    if st.request ~= token then return end
    st.request = nil
    if returned then late(s, st, items) else answer = items end
  end
  local items = source.candidates(s.buf, st.start, s.point, done) or answer
  returned = true
  if items then
    st.request = nil
    filter(st, items, st.items)
  end
end

---------------------------------------------------------------------------
-- State
---------------------------------------------------------------------------

local function allowed(buf)
  if buf.special or buf.read_only or buf.rectangle_mark or PROSE[buf.major_mode]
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
  for i = 1, #active do
    local source, start = active[i], ranges[i]
    local field = buf:read(start, point - start)
    local prev = old and old.states[source.name]
    local st
    if prev and prev.start == start and not prev.request
      and field:sub(1, #prev.field) == prev.field then
      st = prev
      st.field = field
      s.states[source.name] = st
      filter(st, st.items, st.items)
    else
      st = {
        name = source.name, priority = source.priority, start = start, field = field, items = {},
      }
      s.states[source.name] = st
      request(s, source, st)
    end
  end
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
  end
end)

hooks.add("post_event", function()
  local cmd = ran
  ran = nil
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
  elseif s.buf.gen ~= s.gen then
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

local function select_row(index)
  local s = session
  s.index = index
  if index > 0 then
    local h = s.rows or ROWS
    if index < s.first then s.first = index end
    if index > s.first + h - 1 then s.first = index - h + 1 end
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
commands.define("completion_popup_accept", function(index)
  local s = session
  if not s or s.count == 0 then return end
  index = index or math.max(1, s.index)
  sort_to(s, index)
  local cand = s.sorted[index]
  if not cand then return end
  local start = cand.state.start
  close()
  edit.replace(s.buf, start, s.point, cand.text)
  s.view:set_point(start + #cand.text)
end, "Replace the word before point with the completion")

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
    if start == pos then return nil end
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
local function path_before(buf, pos)
  local line_start = buf:line_bounds(buf:byte_to_line(pos))
  local from = math.max(line_start, pos - PATH_SCAN)
  local head = buf:read(from, pos - from)
  local slash
  local i = #head
  while i > 0 do
    local b = head:byte(i)
    if PATH_DELIMITER[b] then break end
    if b == 47 and not slash then slash = i end
    i = i - 1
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

local function ensure_view()
  if pop_view then return end
  pop_buf = buffer.new(NAME, { special = true, read_only = true })
  pop_view = view.new(pop_buf)
  pop_view.wrap = false
  pop_view.fill_column = 0
  pop_view.show_whitespace = 0
  pop_view.family = 0
  pop_view.follow = false
end

-- The first value in [lo, hi) for which test holds, else hi.
local function first_where(lo, hi, test)
  while lo < hi do
    local mid = math.floor((lo + hi) / 2)
    if test(mid) then hi = mid else lo = mid + 1 end
  end
  return lo
end

-- Pixel position of the text at `pos` in the window: left and top of its row; nil when it is
-- not on screen. Core maps pixels to positions, so the way back is a search.
local function locate(v, rect, pos, m)
  local id, left = v.id, rect.x - 1 -- left of the text: pos_at gives the row's first byte
  local pos_at = core.ui.pos_at
  local top, bottom = rect.y, rect.y + rect.h
  if pos < pos_at(id, left, top) then return nil end
  local after = first_where(top, bottom, function(y) return pos_at(id, left, y) > pos end)
  local row = pos_at(id, left, after - 1)
  local y = first_where(top, after, function(py) return pos_at(id, left, py) >= row end)
  local right = rect.x + rect.w
  if pos_at(id, right, y + 1) < pos then return nil end
  local half = math.floor(m.char_w / 2)
  local x
  if pos == row then
    x = first_where(rect.x, right, function(px) return pos_at(id, px, y + 1) > row end) - half
  else
    x = first_where(rect.x, right, function(px) return pos_at(id, px, y + 1) >= pos end) + half
  end
  return x, y
end

local function apply_spans(s, rows)
  local spans = {}
  for r = 1, #rows do
    local row = rows[r]
    if s.index == s.first + r - 1 then
      spans[#spans + 1] = {
        start = row.start, finish = row.finish, face = "completions_highlight", priority = 1,
      }
    end
    local field = row.cand.state.field
    if field ~= "" then
      for _, sp in ipairs(orderless.compile("=" .. field):spans(row.cand.text)) do
        if sp[2] <= row.bytes then
          spans[#spans + 1] = {
            start = row.start + sp[1], finish = row.start + sp[2],
            face = "completion_match", priority = 2,
          }
        end
      end
    end
  end
  decor.set(pop_buf, NS, spans)
end

-- Fills the hidden buffer with the visible rows; returns their width in columns.
local function build(s, max_cols)
  sort_to(s, s.first + s.rows - 1)
  local displays, cols = {}, 0
  for r = 1, s.rows do
    local display = completion_list.sanitize(s.sorted[s.first + r - 1].text)
    displays[r] = display
    cols = math.max(cols, core.text.width(display) + 1)
  end
  cols = math.min(cols, max_cols)
  local lines, rows, offset = {}, {}, 0
  for r = 1, s.rows do
    local shown_text, bytes = completion_list.cut(displays[r], cols)
    local line = shown_text .. string.rep(" ", cols - core.text.width(shown_text))
    lines[r], s.visible[r] = line, shown_text
    rows[r] = {
      start = offset, finish = offset + #line, bytes = bytes,
      cand = s.sorted[s.first + r - 1],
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
  local m = core.ui.metrics()
  local x, y = locate(s.view, s.win.rect, s.anchor, m)
  if not x then
    close()
    core.ui.set_rect(pop_view.id, { x = 0, y = 0, w = 0, h = 0, flags = VIEW_FLAGS })
    return
  end
  local pad_x = core.ui.scale_px(vars.get("ui.pad_x"))
  local pad_y = core.ui.scale_px(vars.get("ui.pad_y"))
  local below = m.fb_h - m.echo_h - (y + m.line_h)
  local rows = math.min(ROWS, s.count)
  -- Under the word unless it only fits (or fits better) above it.
  local under = below >= rows * m.line_h + 2 * pad_y or below >= y
  local space = under and below or y
  rows = math.max(1, math.min(rows, math.floor((space - 2 * pad_y) / m.line_h)))
  if rows ~= s.rows then
    s.rows, s.dirty = rows, true
    s.first = math.max(1, math.min(s.first, s.count - rows + 1))
    if s.index > s.first + rows - 1 then s.first = s.index - rows + 1 end
  end
  local max_cols = math.max(1, math.min(MAX_COLS, math.floor((m.fb_w - 2 * pad_x) / m.char_w)))
  if s.dirty or s.max_cols ~= max_cols then
    s.dirty, s.max_cols = false, max_cols
    s.cols = build(s, max_cols)
  end
  local w = math.min(m.fb_w, s.cols * m.char_w + 2 * pad_x)
  local h = rows * m.line_h + 2 * pad_y
  local rect = {
    x = math.max(0, math.min(x - pad_x, m.fb_w - w)),
    y = math.max(0, under and y + m.line_h or y - h),
    w = w, h = h,
  }
  s.rect = rect
  core.ui.set_rect(pop_view.id,
    { x = rect.x, y = rect.y, w = w, h = h, flags = VIEW_FLAGS })
  pop_view:invalidate()
  pop_view:sync()
end

window.add_panel({
  visible = function() return shown and not which_key.visible() end,
  place = function(_, ids)
    ensure_view()
    ids[#ids + 1] = pop_view.id
  end,
  sync = sync,
})

local function on_screen()
  local s = session
  if s and s.rect and shown and not which_key.visible() then return s end
end

function M.contains(x, y)
  local s = on_screen()
  if not s then return false end
  local r = s.rect
  return x >= r.x and x < r.x + r.w and y >= r.y and y < r.y + r.h
end

function M.row_at(x, y)
  if not M.contains(x, y) then return nil end
  local s = session
  local pad = core.ui.scale_px(vars.get("ui.pad_y"))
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
  }
end

return M
