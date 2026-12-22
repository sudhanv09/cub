-- window: the window tree (splits) and the minibuffer row; owns layout and per-frame sync.
--
-- Frozen interface (Phase 2 contract; minibuffer.lua and help-mode depend on it):
--   window.init(v)                     makes view v the single root window (main.lua, after init)
--   window.current() -> win            the selected window (never the minibuffer)
--   window.list() -> win[]             leaf windows in tree order (top-left first)
--   window.select(win)                 selects win: view.set_current(win.view) and
--                                      buffer.set_current(win.view.buf), unless a minibuffer is
--                                      active (then only the selection changes)
--   window.split(dir, win?) -> new     dir = "below" | "right"; the new window shows the same
--                                      buffer at the same point/scroll; selection unchanged
--   window.delete(win?)                error "Attempt to delete minibuffer or sole ordinary window"
--                                      for the last window; selects a neighbour when win was selected
--   window.delete_others(win?)
--   window.next(win?) / window.prev(win?) -> win   cyclic in tree order
--   window.set_buffer(win, buf)        win.view:set_buffer(buf) (+ current buffer when selected)
--   window.display_buffer(buf, opts?) -> win
--       a window already showing buf is reused; otherwise with one window it splits
--       (opts.split = "below" default | "right"), with several it uses the next window after the
--       selected one. opts.select = true selects it. Records win.quit_restore so quit_window
--       can undo it.
--   window.quit_window(win?, opts?)    undoes display_buffer: deletes the window it created, or
--                                      shows its previous buffer again; opts.kill kills the buffer
--   window.balance()                   equal sizes along every split
--   window.scroll_other(lines)         scrolls the next window (C-M-v)
--   window.enlarge(lines, win?)        grow (negative shrinks) vertically by lines * line_h,
--                                      clamped to each side's minimum window size; error when
--                                      no ancestor split runs in that direction
--   window.enlarge_horizontally(cols, win?)  same horizontally by cols * char_w
--   window.shrink_if_larger(win?)      shrink the window toward its buffer's line count,
--                                      never below MIN_LINES or another window's minimum
--   window.windmove(dir, win?) -> win|nil  dir = "left"|"right"|"up"|"down"; selects the
--                                      adjacent window that way, nil when there is none
--   window.swap(win1?, win2?)          swap the displayed buffers and view states of two
--                                      windows (default: selected and next)
--   window.transpose()                 swap vertical/horizontal orientation of every split
--   window.set_next_other(v) / window.take_next_other() / window.clear_next_other()
--                                      one-shot: the next displayed buffer goes to another window
--   window.set_minibuffer(v | nil)     shows view v in the bottom row (echo row) or removes it
--   window.layout()                    recomputes rects from core.ui.metrics() and pushes
--                                      set_rect / set_views (called on split/delete/resize/minibuffer)
--   window.sync_all()                  syncs every visible view (windows + minibuffer); main.lua
--                                      calls it after every event
--   win fields: view, parent (split node or nil), quit_restore
--   window.minibuffer_view() -> v | nil   the view set_minibuffer shows
--
-- Details
--   Tree: a leaf is { view, parent }, a split { dir = "below" | "right", ratio, a, b, parent }
--   (a is the top/left part and gets floor(size * ratio) pixels). The frame is the framebuffer
--   minus the echo row; every window keeps at least MIN_LINES text lines plus its mode line
--   and MIN_COLS columns, so split errors "Window too small to split" otherwise.
--   Each window rect shows gutter, scrollbar, mode line and the current-line highlight, a left
--   divider unless it touches the left edge, and ACTIVE on the selected window (on the
--   minibuffer view instead while one is shown). win.rect is the last rect pushed.
--   split/delete/select/balance/set_minibuffer only mark the layout dirty; sync_all (or an
--   explicit layout()) recomputes it, invalidating every shown view.
--   When a buffer shown in windows is killed they show the most recent live buffer instead
--   (*scratch* when none is left).
--   quit_window on a window without a matching quit_restore shows the most recent other buffer.
--   win.deleted is true once a window left the tree.
local core = require "core"
local view = require "view"
local buffer = require "buffer"
local hooks = require "hooks"

local M = {}

local MIN_LINES = 2
local MIN_COLS = 10

local root = nil
local selected = nil
local minibuffer_view = nil
local dirty = true
local leaves = nil -- cached M.list() leaves; nil when the tree changed
local next_other = false -- one-shot other_window_prefix flag

local VIEW = core.ui.VIEW
local WINDOW_FLAGS = VIEW.SHOW_GUTTER + VIEW.SHOW_SCROLLBAR + VIEW.SHOW_MODE_LINE + VIEW.HIGHLIGHT_LINE

local function leaf(v, parent) return { view = v, parent = parent } end

function M.init(v)
  root = leaf(v)
  selected = root
  dirty = true
  leaves = nil
end

function M.current() return selected end

local function collect(node, out)
  if node.view then
    out[#out + 1] = node
  else
    collect(node.a, out)
    collect(node.b, out)
  end
  return out
end

local function leaf_list()
  if not leaves then leaves = collect(root, {}) end
  return leaves
end

function M.list()
  local out = {}
  local list = leaf_list()
  for i = 1, #list do out[i] = list[i] end
  return out
end

local function index_of(list, win)
  for i = 1, #list do
    if list[i] == win then return i end
  end
  error("window: not a live window", 3)
end

function M.next(win)
  local list = M.list()
  return list[index_of(list, win or selected) % #list + 1]
end

function M.prev(win)
  local list = M.list()
  return list[(index_of(list, win or selected) - 2) % #list + 1]
end

function M.select(win)
  if not win or win.deleted then error("window: not a live window", 2) end
  index_of(M.list(), win)
  selected = win
  dirty = true
  if not minibuffer_view then
    view.set_current(win.view)
    buffer.set_current(win.view.buf)
  end
end

local function raw_set_buffer(win, buf)
  local old = win.view.buf
  win.view:set_buffer(buf)
  if win == selected and not minibuffer_view then buffer.set_current(buf) end
  if old and old ~= buf and old.alive then hooks.run("window_buffer_hidden", old) end
end

function M.set_buffer(win, buf)
  if next_other and win == selected and not minibuffer_view then
    next_other = false
    M.display_buffer(buf, { select = true, other = true })
    return
  end
  raw_set_buffer(win, buf)
end

-- Replaces `old` by `new` in old's parent (or as the root).
local function replace(old, new)
  local p = old.parent
  new.parent = p
  if not p then
    root = new
  elseif p.a == old then
    p.a = new
  else
    p.b = new
  end
end

local function metrics_min(m)
  return MIN_LINES * m.line_h + m.mode_h, MIN_COLS * m.char_w
end

function M.split(dir, win)
  win = win or selected
  if dir ~= "below" and dir ~= "right" then error("window.split: bad direction " .. tostring(dir), 2) end
  if dirty then M.layout() end
  local m = core.ui.metrics()
  local min_h, min_w = metrics_min(m)
  local size = dir == "below" and win.rect.h or win.rect.w
  local min = dir == "below" and min_h or min_w
  local half = math.floor(size / 2)
  if half < min or size - half < min then error("Window too small to split", 2) end

  local old = win.view
  local nv = view.new(old.buf)
  nv:set_mark(old:raw_mark())
  nv:deactivate_mark()
  nv:set_point(old:point())
  nv.scroll_line, nv.scroll_x, nv.follow = old.scroll_line, old.scroll_x, old.follow
  local new = leaf(nv)
  local node = { dir = dir, ratio = 0.5 }
  replace(win, node)
  node.a, node.b = win, new
  win.parent, new.parent = node, node
  dirty = true
  leaves = nil
  return new
end

local function first_leaf(node)
  while not node.view do node = node.a end
  return node
end

local function last_leaf(node)
  while not node.view do node = node.b end
  return node
end

local function drop(win)
  local v = win.view
  local buf = v.buf
  if buf.alive then
    buf.saved_point, buf.saved_mark, buf.saved_mark_active = v:point(), v:raw_mark(), v.mark_active
  end
  v:destroy()
  win.deleted = true
  win.parent = nil
end

function M.delete(win)
  win = win or selected
  local p = win.parent
  if not p then error("Attempt to delete minibuffer or sole ordinary window", 2) end
  local hidden_buf = win.view.buf
  local sibling = p.a == win and p.b or p.a
  replace(p, sibling)
  if win == selected then
    M.select(p.a == win and first_leaf(sibling) or last_leaf(sibling))
  end
  drop(win)
  dirty = true
  leaves = nil
  if hidden_buf and hidden_buf.alive then hooks.run("window_buffer_hidden", hidden_buf) end
end

function M.delete_others(win)
  win = win or selected
  if not win or win.deleted then error("window: not a live window", 2) end
  index_of(M.list(), win)
  local hidden = {}
  for _, w in ipairs(M.list()) do
    if w ~= win then
      hidden[#hidden + 1] = w.view.buf
      drop(w)
    end
  end
  root = win
  win.parent = nil
  leaves = nil
  M.select(win)
  for i = 1, #hidden do
    if hidden[i] and hidden[i].alive then hooks.run("window_buffer_hidden", hidden[i]) end
  end
end

local function window_showing(buf, exclude)
  if selected and selected ~= exclude and selected.view.buf == buf then return selected end
  for _, w in ipairs(M.list()) do
    if w ~= exclude and w.view.buf == buf then return w end
  end
  return nil
end

-- The most recently used live non-special buffer other than `except`, preferring one not
-- already shown in another window (*scratch* when there is none). Never picks special
-- buffers such as *Buffer List*, *Help* or *Messages*.
local function other_buffer(except)
  local list = buffer.list()
  for _, b in ipairs(list) do
    if b ~= except and b.alive and not b.special and not window_showing(b) then return b end
  end
  for _, b in ipairs(list) do
    if b ~= except and b.alive and not b.special then return b end
  end
  local scratch = buffer.get("*scratch*")
  if scratch and scratch ~= except and scratch.alive then return scratch end
  return buffer.new("*scratch*")
end

function M.display_buffer(buf, opts)
  opts = opts or {}
  if next_other then
    local copy = {}
    for k, v in pairs(opts) do copy[k] = v end
    copy.other = true
    opts = copy
    next_other = false
  end
  local win = window_showing(buf, opts.other and selected or nil)
  if not win then
    local prev = selected
    if #M.list() == 1 then
      local ok, new = pcall(M.split, opts.split or "below", selected)
      if ok then
        win = new
        win.quit_restore = { kind = "window" }
      end
    end
    if not win then
      win = #M.list() == 1 and selected or M.next(selected)
      local v = win.view
      win.quit_restore = {
        kind = "buffer", buf = v.buf, point = v:point(),
        scroll_line = v.scroll_line, scroll_x = v.scroll_x,
      }
    end
    win.quit_restore.shown = buf
    win.quit_restore.selected = prev
    raw_set_buffer(win, buf)
  end
  if opts.select then M.select(win) end
  return win
end

function M.quit_window(win, opts)
  win = win or selected
  local buf = win.view.buf
  local qr = win.quit_restore
  win.quit_restore = nil
  local restored = false
  if qr and qr.shown == buf then
    if qr.kind == "window" and win.parent then
      M.delete(win)
      restored = true
    elseif qr.kind == "buffer" and qr.buf.alive then
      raw_set_buffer(win, qr.buf)
      local v = win.view
      v:set_point(qr.point)
      v.scroll_line, v.scroll_x = qr.scroll_line, qr.scroll_x
      restored = true
    end
    if restored and qr.selected ~= win and not qr.selected.deleted then M.select(qr.selected) end
  end
  if not restored then raw_set_buffer(win, other_buffer(buf)) end
  if opts and opts.kill then buffer.kill(buf) end
end

-- Leaves of node along dir: summed across splits in dir, the larger side across the others.
local function extent(node, dir)
  if node.view then return 1 end
  local a, b = extent(node.a, dir), extent(node.b, dir)
  if node.dir == dir then return a + b end
  return math.max(a, b)
end

local function balance(node)
  if node.view then return end
  local a = extent(node.a, node.dir)
  node.ratio = a / (a + extent(node.b, node.dir))
  balance(node.a)
  balance(node.b)
end

function M.balance()
  balance(root)
  dirty = true
end

function M.set_next_other(v) next_other = v and true or false end
function M.clear_next_other() next_other = false end
function M.take_next_other()
  local v = next_other
  next_other = false
  return v
end

-- Minimum pixel size of node along dir: leaves need MIN_LINES lines + mode line or
-- MIN_COLS columns; a split along dir adds its children, across it takes the larger.
local function min_size(node, m, dir)
  if node.view then
    if dir == "below" then return MIN_LINES * m.line_h + m.mode_h end
    return MIN_COLS * m.char_w
  end
  local a, b = min_size(node.a, m, dir), min_size(node.b, m, dir)
  if node.dir == dir then return a + b end
  return math.max(a, b)
end

-- First ancestor split of win whose dir matches, plus which child ("a"/"b") holds win.
local function find_split(win, dir)
  local node = win
  while node.parent do
    local p = node.parent
    if p.dir == dir then
      return p, (p.a == node) and "a" or "b"
    end
    node = p
  end
  return nil
end

local function resize_by(win, dir, delta_px, m)
  if dirty then M.layout() end
  local node, side = find_split(win, dir)
  if not node then return false, "No window to resize" end
  local total = dir == "below" and node.rect.h or node.rect.w
  local minA = min_size(node.a, m, dir)
  local minB = min_size(node.b, m, dir)
  local a = math.floor(total * node.ratio)
  local b = total - a
  local current = side == "a" and a or b
  local minBranch = side == "a" and minA or minB
  local maxBranch = total - (side == "a" and minB or minA)
  local want = current + delta_px
  if want < minBranch then want = minBranch end
  if want > maxBranch then want = maxBranch end
  if want == current then return false end
  local new_a = side == "a" and want or (total - want)
  -- Keep floor(total * ratio) == new_a for this geometry.
  node.ratio = (new_a + 0.5) / total
  dirty = true
  return true
end

local function live_win(win)
  win = win or selected
  if not win or win.deleted then error("window: not a live window", 2) end
  index_of(M.list(), win)
  return win
end

function M.enlarge(lines, win)
  win = live_win(win)
  local delta = math.floor((lines or 1) * core.ui.metrics().line_h)
  local ok, err = resize_by(win, "below", delta, core.ui.metrics())
  if not ok and err then error(err, 2) end
  return ok
end

function M.enlarge_horizontally(cols, win)
  win = live_win(win)
  local delta = math.floor((cols or 1) * core.ui.metrics().char_w)
  local ok, err = resize_by(win, "right", delta, core.ui.metrics())
  if not ok and err then error(err, 2) end
  return ok
end

function M.shrink_if_larger(win)
  win = live_win(win)
  if dirty then M.layout() end
  local m = core.ui.metrics()
  local buf = win.view.buf
  local capacity = math.max(1, math.floor((win.rect.h - m.mode_h) / m.line_h))
  local needed = math.max(1, buf:line_count())
  if capacity <= needed then return false end
  local target = math.max(MIN_LINES, needed)
  if target >= capacity then return false end
  local desired_h = target * m.line_h + m.mode_h
  local delta = desired_h - win.rect.h
  if delta >= 0 then return false end
  local ok = resize_by(win, "below", delta, m)
  return ok
end

local function choose_direction(win, dir)
  if dirty then M.layout() end
  local c = win.rect
  local best, best_score
  for _, w in ipairs(M.list()) do
    if w ~= win then
      local r = w.rect
      local gap, overlap, center_diff
      if dir == "left" then
        gap = c.x - (r.x + r.w)
        overlap = math.min(c.y + c.h, r.y + r.h) - math.max(c.y, r.y)
        center_diff = math.abs((r.y + r.h / 2) - (c.y + c.h / 2))
      elseif dir == "right" then
        gap = r.x - (c.x + c.w)
        overlap = math.min(c.y + c.h, r.y + r.h) - math.max(c.y, r.y)
        center_diff = math.abs((r.y + r.h / 2) - (c.y + c.h / 2))
      elseif dir == "up" then
        gap = c.y - (r.y + r.h)
        overlap = math.min(c.x + c.w, r.x + r.w) - math.max(c.x, r.x)
        center_diff = math.abs((r.x + r.w / 2) - (c.x + c.w / 2))
      elseif dir == "down" then
        gap = r.y - (c.y + c.h)
        overlap = math.min(c.x + c.w, r.x + r.w) - math.max(c.x, r.x)
        center_diff = math.abs((r.x + r.w / 2) - (c.x + c.w / 2))
      else
        error("window.windmove: bad direction " .. tostring(dir), 3)
      end
      if overlap > 0 and gap >= 0 then
        local score = gap * 1000000 + center_diff * 10 - overlap
        if not best_score or score < best_score then
          best, best_score = w, score
        end
      end
    end
  end
  return best
end

function M.windmove(dir, win)
  if dir ~= "left" and dir ~= "right" and dir ~= "up" and dir ~= "down" then
    error("window.windmove: bad direction " .. tostring(dir), 2)
  end
  win = live_win(win)
  local target = choose_direction(win, dir)
  if not target then return nil end
  M.select(target)
  return target
end

local function apply_view_state(v, st)
  local buf = v.buf
  local len = buf:len()
  local pt = math.max(0, math.min(st.point, len))
  pt = buf:char_to_byte(buf:char_index(pt))
  v:set_point(pt)
  v.scroll_line = math.max(0, math.min(st.scroll_line, math.max(0, buf:line_count() - 1)))
  v.scroll_x = math.max(0, st.scroll_x)
  v.follow = st.follow
end

function M.swap(win1, win2)
  win1 = live_win(win1)
  win2 = win2 or M.next(win1)
  if win2 == win1 then error("There is no other window", 2) end
  index_of(M.list(), win2)
  local v1, v2 = win1.view, win2.view
  local b1, b2 = v1.buf, v2.buf
  local st1 = { point = v1:point(), scroll_line = v1.scroll_line,
                scroll_x = v1.scroll_x, follow = v1.follow }
  local st2 = { point = v2:point(), scroll_line = v2.scroll_line,
                scroll_x = v2.scroll_x, follow = v2.follow }
  if b1 ~= b2 then
    raw_set_buffer(win1, b2)
    raw_set_buffer(win2, b1)
  end
  apply_view_state(v1, st2)
  apply_view_state(v2, st1)
  return win1, win2
end

local function transpose_node(node)
  if node.view then return end
  node.dir = node.dir == "below" and "right" or "below"
  transpose_node(node.a)
  transpose_node(node.b)
end

function M.transpose()
  if not root then return end
  transpose_node(root)
  dirty = true
end

function M.scroll_other(lines)
  local win = M.next(selected)
  if win == selected then error("There is no other window", 2) end
  local v = win.view
  v:scroll(lines)
  -- Keep point on screen, like Emacs moves window point into the scrolled text.
  local buf = v.buf
  local line = buf:byte_to_line(v:point())
  local last = v.scroll_line + math.max(1, v:visible_lines()) - 1
  if line < v.scroll_line then
    v:set_point(buf:line_to_byte(v.scroll_line))
  elseif line > last then
    v:set_point(buf:line_to_byte(math.min(last, buf:line_count() - 1)))
  end
end

function M.set_minibuffer(v)
  minibuffer_view = v
  dirty = true
end

function M.minibuffer_view() return minibuffer_view end

local function place(node, x, y, w, h, ids)
  node.rect = { x = x, y = y, w = w, h = h }
  if node.view then
    local flags = WINDOW_FLAGS
    if x > 0 then flags = flags + VIEW.DIVIDER_LEFT end
    if node == selected and not minibuffer_view then flags = flags + VIEW.ACTIVE end
    node.rect = { x = x, y = y, w = w, h = h, flags = flags }
    core.ui.set_rect(node.view.id, node.rect)
    node.view:invalidate()
    ids[#ids + 1] = node.view.id
    return
  end
  if node.dir == "below" then
    local ha = math.floor(h * node.ratio)
    place(node.a, x, y, w, ha, ids)
    place(node.b, x, y + ha, w, h - ha, ids)
  else
    local wa = math.floor(w * node.ratio)
    place(node.a, x, y, wa, h, ids)
    place(node.b, x + wa, y, w - wa, h, ids)
  end
end

function M.layout()
  local m = core.ui.metrics()
  local ids = {}
  place(root, 0, 0, m.fb_w, math.max(0, m.fb_h - m.echo_h), ids)
  if minibuffer_view then
    core.ui.set_rect(minibuffer_view.id,
      { x = 0, y = m.fb_h - m.echo_h, w = m.fb_w, h = m.echo_h, flags = VIEW.ACTIVE })
    minibuffer_view:invalidate()
    ids[#ids + 1] = minibuffer_view.id
  end
  core.ui.set_views(ids)
  dirty = false
  leaves = nil
end

function M.sync_all()
  if dirty then M.layout() end
  local list = leaf_list()
  for i = 1, #list do list[i].view:sync() end
  if minibuffer_view then minibuffer_view:sync() end
end

hooks.add("buffer_killed", function(buf)
  if not root then return end -- startup, before init
  local replacement = nil
  for _, w in ipairs(M.list()) do
    if w.view.buf == buf then
      replacement = replacement or other_buffer(buf)
      raw_set_buffer(w, replacement)
    end
  end
end)

return M
