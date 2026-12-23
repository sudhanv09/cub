-- completion_list: the *Completions* window of the innermost minibuffer session.
--
-- Frozen interface (0.4.2 contract)
--   list.show(owner, result)   shows result.items in *Completions* without selecting its window;
--                              owner is the minibuffer session. Replaces a list already shown.
--   list.hide()                kills the buffer and restores the window it was shown in
--   list.owner() -> session | nil
--   list.move(delta) -> cand | nil   moves the highlight (wraps), returns the candidate
--   list.current() -> cand | nil     the highlighted candidate
--   list.at(buf, pos) -> cand, result | nil   the candidate on pos's line of the shown list
--   list.page(dir)             scrolls the list by a page (1 down, -1 up), wrapping
-- Buffer text: a header line, a blank line, then one candidate per line.
--
-- Details
--   A line is cand.text, preceded by cand.prefix when that differs from the typed prefix. The
--   buffer is read-only and the highlighted line carries the completions_highlight face. show() drops
--   the highlight; while the list is up it rewrites the buffer in place, and only when the lines
--   changed. A window split off for the list is at most half of what was split, smaller when the
--   lines need less. hide() also restores the scroll of the window the list took space from.
--   The list counts as gone (owner() == nil) once no window shows it.
local core = require "core"
local buffer = require "buffer"
local decor = require "decor"
local edit = require "edit"
local hooks = require "hooks"
local vars = require "vars"
local window = require "window"

local M = {}

local NAME = "*Completions*"
local NS = "completions"
local FIRST_LINE = 2 -- buffer line of the first candidate
-- { owner, result, buf, win, rows = lines shown, index = highlighted | nil,
--   kept = scroll state of the window the list was taken from }
local shown = nil

local function visible()
  return shown ~= nil and not shown.win.deleted and shown.win.view.buf == shown.buf
end

function M.owner()
  if visible() then return shown.owner end
end

local function same_rows(a, b)
  if #a ~= #b then return false end
  for i = 1, #a do
    if a[i] ~= b[i] then return false end
  end
  return true
end

local function fill(buf, rows)
  local text = #rows .. " possible completions:\n\n" .. table.concat(rows, "\n")
  edit.replace(buf, 0, buf:len(), text, { undo = false, force = true })
end

-- Sizes the window display_buffer split off (below its sibling) to the lines it shows.
local function fit(s)
  local win, qr = s.win, s.win.quit_restore
  local node = win.parent
  if not (qr and qr.kind == "window" and node and node.b == win and node.a.view) then return end
  if not win.rect then window.layout() end
  local m = core.ui.metrics()
  local total = node.a.rect.h + win.rect.h
  local want = (FIRST_LINE + #s.rows) * m.line_h + 2 * core.ui.scale_px(vars.get("ui.pad_y")) + m.mode_h
  local ratio = math.max(0.5, (total - want) / total)
  if ratio ~= node.ratio then
    node.ratio = ratio
    window.layout()
  end
end

local function highlight(s, index)
  s.index = index
  if not index then
    decor.clear(s.buf, NS)
    return
  end
  local start = s.buf:line_to_byte(FIRST_LINE + index - 1)
  decor.set(s.buf, NS, { { start = start, finish = start + #s.rows[index], face = "completions_highlight" } })
end

function M.show(owner, result)
  local rows = {}
  for i, c in ipairs(result.items) do
    rows[i] = c.prefix and c.prefix ~= result.prefix and c.prefix .. c.text or c.text
  end
  if visible() then
    shown.owner, shown.result = owner, result
    highlight(shown, nil)
    if same_rows(shown.rows, rows) then return end
    shown.rows = rows
    fill(shown.buf, rows)
    fit(shown)
    local view = shown.win.view
    view:set_point(0)
    view.scroll_line, view.scroll_x = 0, 0
    return
  end
  M.hide()
  -- The window display_buffer will take space from: the selected one when it is alone (split
  -- or, in a small frame, reused), else the next one (reused).
  local from = window.current()
  if #window.list() > 1 then from = window.next(from) end
  local view = from.view
  local kept = {
    win = from, buf = view.buf, point = view:point(),
    scroll_line = view.scroll_line, scroll_x = view.scroll_x, follow = view.follow,
  }
  local buf = buffer.get_or_create(NAME, { special = true, read_only = true })
  fill(buf, rows)
  shown = {
    owner = owner, result = result, buf = buf, rows = rows, kept = kept,
    win = window.display_buffer(buf),
  }
  fit(shown)
end

function M.hide()
  local s = shown
  if not s then return end
  shown = nil
  if not s.win.deleted and s.win.view.buf == s.buf then window.quit_window(s.win) end
  buffer.kill(s.buf)
  local kept = s.kept
  local view = not kept.win.deleted and kept.win.view
  if view and view.buf == kept.buf and view:point() == kept.point then
    view.scroll_line, view.scroll_x, view.follow = kept.scroll_line, kept.scroll_x, kept.follow
  end
end

function M.move(delta)
  if not visible() then return nil end
  local s = shown
  local n = #s.result.items
  local i = s.index or (delta > 0 and 0 or n + 1)
  i = (i + delta - 1) % n + 1
  highlight(s, i)
  local view = s.win.view
  view:set_point(s.buf:line_to_byte(FIRST_LINE + i - 1))
  if i == 1 then view.scroll_line = 0 end -- keep the header in sight
  return s.result.items[i]
end

function M.current()
  if visible() and shown.index then return shown.result.items[shown.index] end
  return nil
end

function M.at(buf, pos)
  if not visible() or buf ~= shown.buf then return nil end
  local cand = shown.result.items[buf:byte_to_line(pos) - FIRST_LINE + 1]
  if cand then return cand, shown.result end
end

function M.page(dir)
  if not visible() then return end
  local view = shown.win.view
  local lines = shown.buf:line_count()
  local height = view:visible_lines()
  local top = view.scroll_line
  local target
  if dir > 0 then
    target = top + height < lines and top + height or 0
  elseif top > 0 then
    target = math.max(0, top - height)
  else
    target = math.max(0, lines - height)
  end
  view:scroll(target - top)
end

-- A window switched away or closed by the user takes the list down with it.
hooks.add("window_buffer_hidden", function(buf)
  if shown and shown.buf == buf and not visible() then M.hide() end
end)

hooks.add("buffer_killed", function(buf)
  if shown and shown.buf == buf then shown = nil end
end)

return M
