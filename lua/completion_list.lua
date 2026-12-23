-- completion_list: the candidate list panel of the innermost minibuffer session.
--
-- API
--   list.show(owner, result)        shows result.items; owner is the session and its
--                                   `index` (0 = typed text, 1.. = candidate) is selected.
--                                   A result with no items hides the list.
--   list.hide()                     closes the panel and forgets the owner
--   list.owner() -> session | nil
--   list.move(delta) -> cand | nil  moves the selection through the typed text and the
--                                   candidates (wrapping), returns the selected candidate
--   list.select(index)              selects 0 (typed text) .. count, clamped
--   list.first() / list.last()      selects the first / last candidate
--   list.current() -> cand | nil    the selected candidate, nil for the typed text
--   list.page(dir)                  scrolls one page, wrapping; the selection stays visible
--   list.scroll(delta)              wheel: scrolls the candidate rows by delta; the
--                                   selection stays inside the visible rows
--   list.row_at(x, y) -> cand, result   candidate at pixel (x, y), nil in the padding
--   list.contains(x, y) -> bool     whether (x, y) is over the list rectangle
--   list.rect() -> { x, y, w, h } | nil
--   list.state() -> { index, count, first, rows, rect } | nil
--                                   rows: the visible candidate texts, without notes
--
-- The panel is one view (like the header line and the tab bar), full width directly above
-- the prompt row and painted over the bottom rows of the windows: it comes after them in
-- core.ui.set_views. It shows a hidden special buffer " *completions*" holding only the
-- visible rows; the window tree is untouched. It has no mode line, no cursor, no gutter,
-- no wrap, no whitespace marks and no fill-column ruler, and a line at its top marks it
-- off from the windows.
--
-- Height is min(number of candidates, completion_count) rows, at most half of the space
-- above the prompt row and at least one row. A row is the candidate text (cand.prefix in
-- front when it differs from the typed prefix), with control characters shown as spaces
-- and cut with "…" when wider than its room, then the note from
-- marginalia.annotate(source, cand, env). Notes start in one column: the widest visible
-- candidate plus two, at most 60 percent of the width. The selected row is highlighted
-- over the whole row; matched parts from completion.spans(result, cand) and note faces
-- use a higher priority so their foreground colours show on the selected row.
-- Scrolling keeps the selected row in sight with one row of context where possible.
-- Text, notes and spans are built only for the visible rows and only when they changed.
local core = require "core"
local buffer = require "buffer"
local decor = require "decor"
local edit = require "edit"
local marginalia = require "marginalia"
local completion = require "completion"
local vars = require "vars"
local view = require "view"
local which_key = require "which_key"
local window = require "window"

local M = {}

local NAME = " *completions*"
local NS = "completions"
local VIEW_FLAGS = core.ui.VIEW.HIDE_CURSOR + core.ui.VIEW.DIVIDER_TOP

local buf, list_view
local backdrop_buf, backdrop_view
-- { owner, result, index, first, rows_count, cols, pad, rect, last_text, last_spans,
--   visible = { candidate texts } }
local shown = nil

vars.define("completion_count", {
  default = 10,
  type = { integer = { min = 1, max = 50 } },
  doc = "Rows of the candidate list.",
  on_change = function()
    if shown then window.layout() end
  end,
})

local function active()
  if not shown or which_key.visible() then return nil end
  return shown
end

local function ensure_views()
  if buf and buf.alive and list_view then return end
  buf = buffer.new(NAME, { special = true, read_only = true })
  list_view = view.new(buf)
  list_view.wrap = false
  list_view.fill_column = 0
  list_view.show_whitespace = 0
  list_view.family = 0
  list_view.follow = false
  list_view.scroll_line, list_view.scroll_x = 0, 0
  backdrop_buf = buffer.new(" *completions-backdrop*", { special = true, read_only = true })
  backdrop_view = view.new(backdrop_buf)
  backdrop_view.wrap = false
  backdrop_view.fill_column = 0
  backdrop_view.show_whitespace = 0
  backdrop_view.family = 0
  backdrop_view.follow = false
  backdrop_view.scroll_line, backdrop_view.scroll_x = 0, 0
end

local function pad_x()
  return core.ui.scale_px(vars.get("ui.pad_x"))
end

-- The content view starts at the frame's left edge (its rect reaches pad_x past both
-- sides, like the tab bar's fill) and its text area is the full frame width.
local function columns(m)
  return math.max(1, math.ceil(m.fb_w / m.char_w))
end

-- Height rows and vertical padding of the panel for the current metrics.
local function capacity(m)
  local space = math.max(0, m.fb_h - m.echo_h)
  local half = math.floor(space / 2)
  local pad = core.ui.scale_px(vars.get("ui.pad_y"))
  local max_rows = math.floor((half - 2 * pad) / m.line_h)
  if max_rows < 1 then
    max_rows = 1
    if m.line_h + 2 * pad > half then pad = 0 end
  end
  max_rows = math.min(max_rows, vars.get("completion_count"))
  return max_rows, pad, space
end

local function clamp_first(s)
  local total, h = #s.result.items, s.rows_count
  local max_first = math.max(1, total - h + 1)
  if s.first < 1 then s.first = 1 end
  if s.first > max_first then s.first = max_first end
  if s.index > 0 then
    if h <= 1 then
      s.first = math.max(1, math.min(max_first, s.index))
    elseif s.index < s.first + 1 then
      s.first = math.max(1, math.min(max_first, s.index - 1))
    elseif s.index > s.first + h - 2 then
      s.first = math.max(1, math.min(max_first, s.index - h + 2))
    end
  end
end

local function sanitize(text)
  return (text:gsub("%c", " "))
end

local function candidate_display(result, cand)
  local prefix = cand.prefix and cand.prefix ~= result.prefix and cand.prefix or ""
  return prefix, sanitize(prefix .. cand.text)
end

local function cut(text, cols)
  if core.text.width(text) <= cols then return text, #text end
  if cols <= 1 then return "…", 0 end
  local n = core.text.fit(text, cols - 1)
  return text:sub(1, n) .. "…", n
end

local function note_text(segments)
  if not segments then return "" end
  local out = {}
  for i, seg in ipairs(segments) do out[i] = seg.text end
  return table.concat(out)
end

local function same_spans(a, b)
  if #a ~= #b then return false end
  for i = 1, #a do
    local x, y = a[i], b[i]
    if x.start ~= y.start or x.finish ~= y.finish or x.face ~= y.face
        or x.priority ~= y.priority then
      return false
    end
  end
  return true
end

local function apply_spans(s)
  local spans = {}
  for r = 1, s.rows_count do
    local info = s.row_info[r]
    local start, finish = info.start, info.finish
    spans[#spans + 1] = { start = start, finish = finish, face = "default", priority = 0 }
    if s.index == s.first + r - 1 then
      spans[#spans + 1] = { start = start, finish = finish, face = "completions_highlight", priority = 1 }
    end
    for _, sp in ipairs(info.matches) do spans[#spans + 1] = sp end
    for _, sp in ipairs(info.notes) do spans[#spans + 1] = sp end
  end
  if not same_spans(s.last_spans or {}, spans) then
    decor.set(buf, NS, spans)
    s.last_spans = spans
  end
end

-- Builds the text and the notes of the visible rows. Selection-only changes reuse it.
local function build(s)
  local cols = s.cols or columns(core.ui.metrics())
  local first, h = s.first, s.rows_count
  local items = s.result.items
  local source = s.owner.source
  local env_buf = s.owner.origin_buf or s.owner.prev_buf

  -- Widest visible candidate sets the note column.
  local displays, prefix_lens, maxw = {}, {}, 0
  for r = 1, h do
    local cand = items[first + r - 1]
    local prefix, display = candidate_display(s.result, cand)
    prefix_lens[r] = #prefix
    displays[r] = display
    local w = core.text.width(display)
    if w > maxw then maxw = w end
  end
  local note_col = math.min(maxw + 2, math.floor(cols * 0.6))
  local cand_cols = math.max(1, note_col - 2)

  local rows, visible, row_info = {}, {}, {}
  local offset = 0
  for r = 1, h do
    local cand = items[first + r - 1]
    local display = displays[r]
    local prefix_len = prefix_lens[r]
    local shown_text, cut_bytes = cut(display, cand_cols)

    local segments = marginalia.annotate(source, cand, {
      full = completion.full(s.result, cand),
      cols = math.max(0, cols - note_col),
      buf = env_buf,
    })
    local note = note_text(segments)
    local note_w = core.text.width(note)
    local pad_to_note = math.max(0, note_col - core.text.width(shown_text))
    local pad_after = math.max(0, cols - note_col - note_w)
    local row = shown_text .. string.rep(" ", pad_to_note) .. note .. string.rep(" ", pad_after)
    rows[r] = row
    visible[r] = shown_text

    local start = offset
    local finish = start + #row
    local info = { start = start, finish = finish, matches = {}, notes = {} }

    local raw_spans = completion.spans and completion.spans(s.result, cand) or {}
    for _, sp in ipairs(raw_spans) do
      local a = sp[1] + prefix_len
      local b = math.min(sp[2] + prefix_len, cut_bytes)
      if a < b and a < cut_bytes then
        info.matches[#info.matches + 1] = {
          start = start + a, finish = start + math.min(b, #shown_text),
          face = "completion_match", priority = 2,
        }
      end
    end

    if segments then
      local base = start + #shown_text + pad_to_note
      local p = 0
      for _, seg in ipairs(segments) do
        local seg_end = p + #seg.text
        if seg_end > p then
          info.notes[#info.notes + 1] = {
            start = base + p, finish = base + seg_end,
            face = seg.face or "completion_annotation", priority = 2,
          }
        end
        p = seg_end
      end
    end

    row_info[r] = info
    offset = finish + 1 -- newline between rows
  end

  local text = table.concat(rows, "\n")
  if s.last_text ~= text then
    edit.replace(buf, 0, buf:len(), text, { undo = false, force = true })
    s.last_text = text
    s.last_spans = nil -- the edit invalidates the old spans in the buffer
  end
  s.visible = visible
  s.row_info = row_info
  apply_spans(s)
end

local function notify(s)
  if s.owner and s.owner.on_selection then s.owner.on_selection(s.index) end
end

local function set_selection(s, index)
  local total = #s.result.items
  index = math.max(0, math.min(total, index))
  if index == s.index then return end
  local old_first = s.first
  s.index = index
  clamp_first(s)
  if s.first ~= old_first then build(s) else apply_spans(s) end
  notify(s)
end

function M.show(owner, result)
  if #result.items == 0 then
    M.hide()
    return
  end
  ensure_views()
  local m = core.ui.metrics()
  local max_rows, pad = capacity(m)
  local index = type(owner.index) == "number" and owner.index or 0
  index = math.max(0, math.min(#result.items, index))
  local s = shown
  if not s or s.owner ~= owner then
    s = { owner = owner, result = result, index = index, first = 1 }
    shown = s
  else
    s.result = result
    s.index = index
  end
  s.rows_count = math.min(#result.items, max_rows)
  s.cols = columns(m)
  s.pad = pad
  local height = s.rows_count * m.line_h + 2 * pad
  if not s.rect or s.rect.h ~= height then
    s.rect = nil
    window.panel_changed()
  end
  clamp_first(s)
  build(s)
end

function M.hide()
  if shown then
    shown = nil
    window.panel_changed()
  end
end

function M.owner()
  local s = active()
  return s and s.owner
end

function M.rect()
  local s = active()
  return s and s.rect
end

function M.contains(x, y)
  local s = active()
  local r = s and s.rect
  return r ~= nil and x >= r.x and x < r.x + r.w and y >= r.y and y < r.y + r.h
end

function M.row_at(x, y)
  local s = active()
  if not s or not s.rect then return nil end
  local r = s.rect
  if x < r.x or x >= r.x + r.w or y < r.y or y >= r.y + r.h then return nil end
  local top = r.y + (s.pad or 0)
  local row = math.floor((y - top) / core.ui.metrics().line_h) + 1
  if y < top or row < 1 or row > s.rows_count then return nil end
  local cand = s.result.items[s.first + row - 1]
  if cand then return cand, s.result end
end

function M.select(index)
  local s = active()
  if not s then return end
  set_selection(s, index)
end

function M.move(delta)
  local s = active()
  if not s then return nil end
  local n = #s.result.items + 1
  local i = (s.index + delta) % n
  set_selection(s, i)
  return M.current()
end

function M.first()
  local s = active()
  if not s or #s.result.items == 0 then return end
  set_selection(s, 1)
end

function M.last()
  local s = active()
  if not s then return end
  set_selection(s, #s.result.items)
end

function M.current()
  local s = active()
  if s and s.index > 0 then return s.result.items[s.index] end
  return nil
end

function M.page(dir)
  local s = active()
  if not s then return end
  local total, h = #s.result.items, s.rows_count
  if total <= h then return end
  local max_first = total - h + 1
  local old_first = s.first
  if dir > 0 then
    local next_first = s.first + h
    s.first = next_first > max_first and 1 or next_first
  elseif s.first == 1 then
    s.first = max_first
  else
    s.first = math.max(1, s.first - h)
  end
  local before = s.index
  if s.index > 0 then
    local last = s.first + h - 1
    if s.index < s.first then s.index = s.first
    elseif s.index > last then s.index = last end
  end
  if s.first ~= old_first then build(s) else apply_spans(s) end
  if s.index ~= before then notify(s) end
end

function M.scroll(delta)
  local s = active()
  if not s or delta == 0 then return end
  local total, h = #s.result.items, s.rows_count
  if total <= h then return end
  local max_first = total - h + 1
  local before = s.index
  local old_first = s.first
  s.first = math.max(1, math.min(max_first, s.first + delta))
  local last = s.first + h - 1
  if s.index > 0 then
    if s.index < s.first then s.index = s.first
    elseif s.index > last then s.index = last end
  end
  if s.first ~= old_first then build(s) else apply_spans(s) end
  if s.index ~= before then notify(s) end
end

function M.state()
  local s = active()
  if not s then return nil end
  return {
    index = s.index,
    count = #s.result.items,
    first = s.first,
    rows = s.visible,
    rect = s.rect,
  }
end

local function place(m, ids)
  local s = active()
  if not s then return end
  local max_rows, pad, space = capacity(m)
  local h = math.min(#s.result.items, max_rows)
  local cols = columns(m)
  local changed = h ~= s.rows_count or pad ~= s.pad or cols ~= s.cols
  s.rows_count, s.pad, s.cols = h, pad, cols
  if not s.first then s.first = 1 end
  clamp_first(s)
  if changed then build(s) end
  local height = h * m.line_h + 2 * pad
  if height > space then height = math.max(1, space) end
  local y = m.fb_h - m.echo_h - height
  s.rect = { x = 0, y = y, w = m.fb_w, h = height }
  local px = pad_x()
  -- C3 pads every view vertically; the backdrop fills the list rectangle (including the
  -- content view's padding strips) with the default background.
  if pad > 0 then
    local rows = math.ceil(height / m.line_h)
    local line = string.rep(" ", cols)
    local text = string.rep(line .. "\n", rows - 1) .. line
    if s.backdrop_key ~= rows .. "x" .. cols then
      s.backdrop_key = rows .. "x" .. cols
      edit.replace(backdrop_buf, 0, backdrop_buf:len(), text, { undo = false, force = true })
      decor.set(backdrop_buf, NS, { { start = 0, finish = #text, face = "default", priority = 0 } })
    end
    local bh = rows * m.line_h + 2 * pad
    core.ui.set_rect(backdrop_view.id,
      { x = -px, y = y - pad, w = m.fb_w + 2 * px, h = bh, flags = core.ui.VIEW.HIDE_CURSOR })
    backdrop_view:invalidate()
    ids[#ids + 1] = backdrop_view.id
  end
  core.ui.set_rect(list_view.id,
    { x = -px, y = y, w = m.fb_w + 2 * px, h = height, flags = VIEW_FLAGS })
  list_view:invalidate()
  ids[#ids + 1] = list_view.id
end

local function sync()
  local s = active()
  if not s or not s.rect then return end
  if s.pad and s.pad > 0 then backdrop_view:sync() end
  list_view:sync()
end

window.set_panel({
  visible = function() return active() ~= nil end,
  place = place,
  sync = sync,
})

return M
