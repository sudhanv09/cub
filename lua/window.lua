-- window: the window tree (splits) and the minibuffer row; owns layout and per-frame sync.
--
-- Frozen interface (Phase 2 contract; minibuffer.lua and help-mode depend on it):
--   window.init(v)                     makes view v the single window of the frame on screen
--                                      (main.lua, after init)
--   window.current() -> win            the selected window (never the minibuffer)
--   window.list() -> win[]             leaf windows on screen in tree order (top-left first)
--   window.all() -> win[]              leaf windows of every frame, hidden ones included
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
--       selected one, or the selected one itself with opts.same. opts.select = true selects it.
--       Records win.quit_restore so quit_window can undo it; with opts.same quit_window undoes
--       what brought up the buffer that was there.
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
--   win fields: view, parent (split node or nil), quit_restore, rect, header
--   window.minibuffer_view() -> v | nil   the view set_minibuffer shows
--   window.ensure_layout()             layout() when the tree changed since the last one; call
--                                      before hit testing
--   window.divider_at(x, y) -> split, dir | nil
--       the split whose boundary is at (x, y): for dir "right" the divider line between the
--       columns (split.b.rect.x, with a few pixels of slack), for dir "below" the mode line
--       above split.b.rect.y
--   window.set_ratio(split, ratio) -> changed
--       gives split.a that share of split.rect, clamped to the minimum sizes of both sides;
--       false for a split no longer in the frame on screen
--
--   Frames (tabs.lua): a frame is a window tree with its selected window; one is on screen.
--   window.frame() -> frame            the one on screen (the object stays the same while shown)
--   window.new_frame() -> frame        a hidden frame of one window showing what the selected
--                                      window shows
--   window.show_frame(frame)           puts a hidden frame on screen, hiding the current one
--   window.delete_frame(frame)         releases the windows of a hidden frame
--   window.set_bar(bar)                reserves a line above the windows while bar.visible();
--                                      bar.place(width, height, ids) sets its view rects and
--                                      appends their ids, bar.sync() runs on every sync_all
--   window.add_panel(panel)            an overlay view (completion list, completion popup),
--                                      drawn after the windows: panel.visible(), panel.place(
--                                      metrics, ids) and panel.sync()
--
--   Snapshots (winner.lua), of the frame on screen:
--   window.snapshot(frame?) -> snap    tree shape, ratios, buffers, points, scroll, selection
--                                      (of the frame on screen unless one is given)
--   window.same_layout(snap) -> bool   same shape, ratios and buffers
--   window.update_snapshot(snap)       refreshes points, scroll and selection of a snap with the
--                                      same layout (no allocation)
--   window.prune(snap) -> snap | nil   without the windows of killed buffers; nil when none left
--   window.restore(snap)               rebuilds the tree, reusing windows showing the buffers
--
-- Details
--   Tree: a leaf is { view, parent }, a split { dir = "below" | "right", ratio, a, b, parent }
--   (a is the top/left part and gets floor(size * ratio) pixels). The windows fill the
--   framebuffer minus the echo row and the bar; every window keeps at least MIN_LINES text
--   lines plus its mode line (plus its header line) and MIN_COLS columns, so split errors
--   "Window too small to split" otherwise.
--   Each window shows gutter, scrollbar, mode line and the current-line highlight, a left
--   divider unless it touches the left edge, and ACTIVE on the selected window (on the
--   minibuffer view instead while one is shown). win.rect is the whole window; when its buffer
--   has a header line (header_line.lua) win.header holds the two views of the top row and
--   win.view gets the rest.
--   split/delete/select/balance/set_minibuffer only mark the layout dirty; sync_all (or an
--   explicit layout()) recomputes it, invalidating every shown view. A header line appearing
--   or going away lays out at once, so visible_lines() is right.
--   When a buffer shown in windows of any frame is killed they show the most recent live
--   buffer instead (*scratch* when none is left).
--   quit_window on a window without a matching quit_restore shows the most recent other buffer.
--   win.deleted is true once a window left the tree. Header line views exist only for windows
--   on screen.
local core = require "core"
local view = require "view"
local buffer = require "buffer"
local hooks = require "hooks"
local vars = require "vars"
local decor = require "decor"
local header_line = require "header_line"

local M = {}

local MIN_LINES = 2
local MIN_COLS = 10
local DIVIDER_SLACK = 3 -- px either side of a vertical divider that still grabs it

local frame = {} -- { root, selected } on screen
local hidden_frames = {}
local bar = nil
local bar_shown = false
local panels = {}
local minibuffer_view = nil
local dirty = true
local leaves = nil -- cached M.list() leaves; nil when the tree changed
local next_other = false -- one-shot other_window_prefix flag

local VIEW = core.ui.VIEW
local WINDOW_FLAGS = VIEW.SHOW_GUTTER + VIEW.SHOW_SCROLLBAR + VIEW.SHOW_MODE_LINE + VIEW.HIGHLIGHT_LINE

local function leaf(v, parent) return { view = v, parent = parent } end

function M.init(v)
  frame.root = leaf(v)
  frame.selected = frame.root
  dirty = true
  leaves = nil
end

-- Runs before windows are split, deleted, exchanged, given another buffer or hidden with
-- their frame: a preview (lua/preview.lua) puts the window's own view back.
local function will_change() hooks.run("windows_will_change") end

function M.current() return frame.selected end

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
  if not leaves then leaves = collect(frame.root, {}) end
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
  return list[index_of(list, win or frame.selected) % #list + 1]
end

function M.prev(win)
  local list = M.list()
  return list[(index_of(list, win or frame.selected) - 2) % #list + 1]
end

function M.select(win)
  if not win or win.deleted then error("window: not a live window", 2) end
  index_of(M.list(), win)
  frame.selected = win
  dirty = true
  if not minibuffer_view then
    view.set_current(win.view)
    buffer.set_current(win.view.buf)
  end
end

-- True when win's header line views do not match the header line of its buffer.
local function header_stale(win)
  local head = win.header
  return header_line.line(win.view.buf) ~= (head and head.text.buf)
end

local function raw_set_buffer(win, buf)
  will_change()
  local old = win.view.buf
  win.view:set_buffer(buf)
  if win == frame.selected and not minibuffer_view then buffer.set_current(buf) end
  if not dirty and win.rect and header_stale(win) then M.layout() end
  if old and old ~= buf and old.alive then hooks.run("window_buffer_hidden", old) end
end

function M.set_buffer(win, buf)
  if next_other and win == frame.selected and not minibuffer_view then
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
    frame.root = new
  elseif p.a == old then
    p.a = new
  else
    p.b = new
  end
end

-- Minimum pixel size of node along dir: leaves need MIN_LINES lines + mode line (+ header
-- line) or MIN_COLS columns; a split along dir adds its children, across it takes the larger.
local function min_size(node, m, dir)
  if node.view then
    if dir == "right" then return MIN_COLS * m.char_w end
    local header = header_line.has(node.view.buf) and m.line_h or 0
    return MIN_LINES * m.line_h + m.mode_h + header
  end
  local a, b = min_size(node.a, m, dir), min_size(node.b, m, dir)
  if node.dir == dir then return a + b end
  return math.max(a, b)
end

local function clone_view(old)
  local nv = view.new(old.buf)
  nv:set_mark(old:raw_mark())
  nv:deactivate_mark()
  nv:set_point(old:point())
  nv.scroll_line, nv.scroll_x, nv.follow = old.scroll_line, old.scroll_x, old.follow
  return nv
end

function M.split(dir, win)
  will_change()
  win = win or frame.selected
  if dir ~= "below" and dir ~= "right" then error("window.split: bad direction " .. tostring(dir), 2) end
  if dirty then M.layout() end
  local m = core.ui.metrics()
  local size = dir == "below" and win.rect.h or win.rect.w
  local min = min_size(win, m, dir)
  local half = math.floor(size / 2)
  if half < min or size - half < min then error("Window too small to split", 0) end

  local new = leaf(clone_view(win.view))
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

local function release_header(win)
  local head = win.header
  if not head then return end
  head.fill:destroy()
  head.text:destroy()
  win.header = nil
end

local function drop(win)
  release_header(win)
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
  will_change()
  win = win or frame.selected
  local p = win.parent
  if not p then error("Attempt to delete minibuffer or sole ordinary window", 0) end
  local hidden_buf = win.view.buf
  local sibling = p.a == win and p.b or p.a
  replace(p, sibling)
  if win == frame.selected then
    M.select(p.a == win and first_leaf(sibling) or last_leaf(sibling))
  end
  drop(win)
  dirty = true
  leaves = nil
  if hidden_buf and hidden_buf.alive then hooks.run("window_buffer_hidden", hidden_buf) end
end

function M.delete_others(win)
  will_change()
  win = win or frame.selected
  if not win or win.deleted then error("window: not a live window", 2) end
  index_of(M.list(), win)
  local hidden = {}
  for _, w in ipairs(M.list()) do
    if w ~= win then
      hidden[#hidden + 1] = w.view.buf
      drop(w)
    end
  end
  frame.root = win
  win.parent = nil
  leaves = nil
  M.select(win)
  for i = 1, #hidden do
    if hidden[i] and hidden[i].alive then hooks.run("window_buffer_hidden", hidden[i]) end
  end
end

local function window_showing(buf, exclude)
  local selected = frame.selected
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
  local win = window_showing(buf, opts.other and frame.selected or nil)
  if not win and opts.same and not opts.other then
    win = frame.selected
    local qr = win.quit_restore
    if qr and qr.shown == win.view.buf then qr.shown = buf end
    raw_set_buffer(win, buf)
  elseif not win then
    local prev = frame.selected
    if #M.list() == 1 then
      local ok, new = pcall(M.split, opts.split or "below", prev)
      if ok then
        win = new
        win.quit_restore = { kind = "window" }
      end
    end
    if not win then
      win = #M.list() == 1 and prev or M.next(prev)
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
  win = win or frame.selected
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
  balance(frame.root)
  dirty = true
end

function M.set_next_other(v) next_other = v and true or false end
function M.clear_next_other() next_other = false end
function M.take_next_other()
  local v = next_other
  next_other = false
  return v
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
  win = win or frame.selected
  if not win or win.deleted then error("window: not a live window", 2) end
  index_of(M.list(), win)
  return win
end

function M.enlarge(lines, win)
  win = live_win(win)
  local delta = math.floor((lines or 1) * core.ui.metrics().line_h)
  local ok, err = resize_by(win, "below", delta, core.ui.metrics())
  if not ok and err then error(err, 0) end
  return ok
end

function M.enlarge_horizontally(cols, win)
  win = live_win(win)
  local delta = math.floor((cols or 1) * core.ui.metrics().char_w)
  local ok, err = resize_by(win, "right", delta, core.ui.metrics())
  if not ok and err then error(err, 0) end
  return ok
end

function M.shrink_if_larger(win)
  win = live_win(win)
  if dirty then M.layout() end
  local m = core.ui.metrics()
  local buf = win.view.buf
  local chrome = m.mode_h + (win.header and m.line_h or 0)
  local capacity = math.max(1, math.floor((win.rect.h - chrome) / m.line_h))
  local needed = math.max(1, buf:line_count())
  if capacity <= needed then return false end
  local target = math.max(MIN_LINES, needed)
  if target >= capacity then return false end
  local desired_h = target * m.line_h + chrome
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
  pt = buf:cluster_start(pt)
  v:set_point(pt)
  v.scroll_line = math.max(0, math.min(st.scroll_line, math.max(0, buf:line_count() - 1)))
  v.scroll_x = math.max(0, st.scroll_x)
  v.follow = st.follow
end

function M.swap(win1, win2)
  will_change()
  win1 = live_win(win1)
  win2 = win2 or M.next(win1)
  if win2 == win1 then error("There is no other window", 0) end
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
  will_change()
  if not frame.root then return end
  transpose_node(frame.root)
  dirty = true
end

function M.scroll_other(lines)
  local win = M.next(frame.selected)
  if win == frame.selected then error("There is no other window", 0) end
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

-- The header line is two views: the fill one starts pad_x left of the window, so its text
-- origin is the window's left edge; the other starts its text where the window's does.
local function place_header(win, line, x, y, w, h, ids)
  local head = win.header
  if not head then
    head = { fill = view.new(header_line.fill()), text = view.new(line) }
    win.header = head
  elseif head.text.buf ~= line then
    head.text:set_buffer(line)
  end
  head.cells = nil -- the gutter padding is pushed again by the next sync
  local pad_x = core.ui.scale_px(vars.get("ui.pad_x"))
  core.ui.set_rect(head.fill.id, { x = x - pad_x, y = y, w = w + pad_x, h = h, flags = 0 })
  core.ui.set_rect(head.text.id,
    { x = x, y = y, w = w, h = h, flags = x > 0 and VIEW.DIVIDER_LEFT or 0 })
  head.fill:invalidate()
  head.text:invalidate()
  ids[#ids + 1] = head.fill.id
  ids[#ids + 1] = head.text.id
end

local function place(node, x, y, w, h, m, ids)
  node.rect = { x = x, y = y, w = w, h = h }
  if node.view then
    local flags = WINDOW_FLAGS
    if x > 0 then flags = flags + VIEW.DIVIDER_LEFT end
    if node == frame.selected and not minibuffer_view then flags = flags + VIEW.ACTIVE end
    node.rect.flags = flags
    local body = node.rect
    local line = header_line.line(node.view.buf)
    if line then
      local top = math.max(0, math.min(m.line_h, h))
      place_header(node, line, x, y, w, top, ids)
      body = { x = x, y = y + top, w = w, h = h - top, flags = flags }
    else
      release_header(node)
    end
    core.ui.set_rect(node.view.id, body)
    node.view:invalidate()
    ids[#ids + 1] = node.view.id
    return
  end
  if node.dir == "below" then
    local ha = math.floor(h * node.ratio)
    place(node.a, x, y, w, ha, m, ids)
    place(node.b, x, y + ha, w, h - ha, m, ids)
  else
    local wa = math.floor(w * node.ratio)
    place(node.a, x, y, wa, h, m, ids)
    place(node.b, x + wa, y, w - wa, h, m, ids)
  end
end

function M.layout()
  local m = core.ui.metrics()
  local ids = {}
  local height = math.max(0, m.fb_h - m.echo_h)
  local top = 0
  bar_shown = bar ~= nil and bar.visible()
  if bar_shown then
    top = math.min(m.line_h, height)
    bar.place(m.fb_w, top, ids)
  end
  place(frame.root, 0, top, m.fb_w, height - top, m, ids)
  for i = 1, #panels do
    if panels[i].visible() then panels[i].place(m, ids) end
  end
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

function M.ensure_layout()
  if dirty then M.layout() end
end

-- Columns the gutter takes in a window showing buf (render.c3 compute_view_layout).
local function gutter_cells(buf)
  if vars.get("ui.line_numbers") == "none" then return 0 end
  local digits, n = 1, buf:line_count()
  while n >= 10 do
    digits, n = digits + 1, math.floor(n / 10)
  end
  return math.max(digits, 2) + 2
end

local function sync_header(win)
  local head, v = win.header, win.view
  header_line.refresh(v.buf)
  local cells = gutter_cells(v.buf)
  if head.cells ~= cells then
    head.cells = cells
    core.ui.set_prompt(head.text.id, string.rep(" ", cells), 0)
  end
  local scroll_x = header_line.hscroll(v.buf) and v.scroll_x or 0
  if head.text.scroll_x ~= scroll_x then
    head.text.scroll_x = scroll_x
    head.text:push()
  end
  decor.slice_and_push(head.fill)
  decor.slice_and_push(head.text)
end

function M.sync_all()
  if not dirty then
    local list = leaf_list()
    for i = 1, #list do
      if header_stale(list[i]) then dirty = true end
    end
    if bar and bar.visible() ~= bar_shown then dirty = true end
  end
  if dirty then M.layout() end
  local list = leaf_list()
  for i = 1, #list do
    local win = list[i]
    win.view:sync()
    if win.header then sync_header(win) end
  end
  if bar_shown then bar.sync() end
  for i = 1, #panels do
    if panels[i].visible() then panels[i].sync() end
  end
  if minibuffer_view then minibuffer_view:sync() end
end

function M.set_bar(b)
  bar = b
  dirty = true
end

function M.add_panel(p)
  panels[#panels + 1] = p
  dirty = true
end

function M.panel_changed()
  dirty = true
end

---------------------------------------------------------------------------
-- Dividers
---------------------------------------------------------------------------

-- Returns the "right" split whose divider is at (x, y); notes a "below" one in found[1].
local function divider_search(node, x, y, mode_h, found)
  if node.view then return nil end
  local r, b = node.rect, node.b.rect
  if x >= r.x and x < r.x + r.w and y >= r.y and y < r.y + r.h then
    if node.dir == "right" then
      if math.abs(x - b.x) <= core.ui.scale_px(DIVIDER_SLACK) then return node end
    elseif y >= b.y - mode_h and y < b.y then
      found[1] = node
    end
  end
  return divider_search(node.a, x, y, mode_h, found) or divider_search(node.b, x, y, mode_h, found)
end

function M.divider_at(x, y)
  M.ensure_layout()
  local found = {}
  local split = divider_search(frame.root, x, y, core.ui.metrics().mode_h, found) or found[1]
  if split then return split, split.dir end
  return nil
end

function M.set_ratio(split, ratio)
  local node = split
  while node.parent do
    local p = node.parent
    if p.a ~= node and p.b ~= node then return false end
    node = p
  end
  if node ~= frame.root or split.view then return false end
  M.ensure_layout()
  local m = core.ui.metrics()
  local total = split.dir == "below" and split.rect.h or split.rect.w
  local min_a, min_b = min_size(split.a, m, split.dir), min_size(split.b, m, split.dir)
  if total < min_a + min_b then return false end
  local a = math.max(min_a, math.min(math.floor(total * ratio), total - min_b))
  if a == math.floor(total * split.ratio) then return false end
  -- Keep floor(total * ratio) == a for this geometry.
  split.ratio = (a + 0.5) / total
  dirty = true
  return true
end

---------------------------------------------------------------------------
-- Frames
---------------------------------------------------------------------------

function M.frame() return frame end

function M.new_frame()
  will_change()
  local l = leaf(clone_view(frame.selected.view))
  local f = { root = l, selected = l }
  hidden_frames[#hidden_frames + 1] = f
  return f
end

local function take_hidden(f)
  for i = 1, #hidden_frames do
    if hidden_frames[i] == f then return table.remove(hidden_frames, i) end
  end
  error("window: not a hidden frame", 3)
end

function M.show_frame(f)
  will_change()
  if f == frame then return end
  take_hidden(f)
  local list = leaf_list()
  for i = 1, #list do release_header(list[i]) end
  hidden_frames[#hidden_frames + 1] = frame
  frame = f
  leaves = nil
  M.select(frame.selected)
end

function M.delete_frame(f)
  will_change()
  take_hidden(f)
  local list = collect(f.root, {})
  local bufs = {}
  for i = 1, #list do
    bufs[i] = list[i].view.buf
    drop(list[i])
  end
  for i = 1, #bufs do
    if bufs[i].alive then hooks.run("window_buffer_hidden", bufs[i]) end
  end
end

function M.all()
  local out = collect(frame.root, {})
  for i = 1, #hidden_frames do collect(hidden_frames[i].root, out) end
  return out
end

---------------------------------------------------------------------------
-- Snapshots
---------------------------------------------------------------------------

local function snapshot(node, selected)
  if node.view then
    local v = node.view
    return {
      buf = v.buf, point = v:point(), scroll_line = v.scroll_line, scroll_x = v.scroll_x,
      follow = v.follow, selected = node == selected,
    }
  end
  return { dir = node.dir, ratio = node.ratio, a = snapshot(node.a, selected), b = snapshot(node.b, selected) }
end

function M.snapshot(f)
  f = f or frame
  return snapshot(f.root, f.selected)
end

local function same_layout(node, s)
  if node.view then return s.buf == node.view.buf end
  return s.dir == node.dir and s.ratio == node.ratio
    and same_layout(node.a, s.a) and same_layout(node.b, s.b)
end

function M.same_layout(s) return same_layout(frame.root, s) end

local function update_snapshot(node, s)
  if node.view then
    local v = node.view
    s.point, s.scroll_line, s.scroll_x = v:point(), v.scroll_line, v.scroll_x
    s.follow, s.selected = v.follow, node == frame.selected
    return
  end
  update_snapshot(node.a, s.a)
  update_snapshot(node.b, s.b)
end

function M.update_snapshot(s) update_snapshot(frame.root, s) end

function M.prune(s)
  if not s.dir then return s.buf.alive and s or nil end
  local a, b = M.prune(s.a), M.prune(s.b)
  if not (a and b) then return a or b end
  if a == s.a and b == s.b then return s end
  return { dir = s.dir, ratio = s.ratio, a = a, b = b }
end

local function snapshot_leaves(s, out)
  if s.dir then
    snapshot_leaves(s.a, out)
    snapshot_leaves(s.b, out)
  else
    out[#out + 1] = s
  end
  return out
end

function M.restore(s)
  will_change()
  local free = M.list()
  local wanted = snapshot_leaves(s, {})
  local wins, hidden = {}, {}
  -- A window already showing a wanted buffer keeps it (with its quit_restore and the
  -- scroll it remembers for other buffers).
  for i = 1, #wanted do
    for j = 1, #free do
      if free[j].view.buf == wanted[i].buf then
        wins[wanted[i]] = table.remove(free, j)
        break
      end
    end
  end
  for i = 1, #wanted do
    local st = wanted[i]
    if not wins[st] then
      local win = table.remove(free, 1)
      if win then
        hidden[#hidden + 1] = win.view.buf
        win.view:set_buffer(st.buf)
        win.quit_restore = nil
      else
        win = leaf(view.new(st.buf))
      end
      wins[st] = win
    end
  end
  for i = 1, #free do
    hidden[#hidden + 1] = free[i].view.buf
    drop(free[i])
  end

  local selected = nil
  local function build(node, parent)
    if node.dir then
      local split = { dir = node.dir, ratio = node.ratio, parent = parent }
      split.a, split.b = build(node.a, split), build(node.b, split)
      return split
    end
    local win = wins[node]
    win.parent = parent
    apply_view_state(win.view, node)
    if node.selected then selected = win end
    return win
  end
  frame.root = build(s, nil)
  leaves = nil
  M.select(selected or leaf_list()[1])
  for i = 1, #hidden do
    if hidden[i].alive then hooks.run("window_buffer_hidden", hidden[i]) end
  end
end

hooks.add("header_line_changed", function(buf)
  if not frame.root then return end -- startup, before init
  local list = leaf_list()
  for i = 1, #list do
    if list[i].view.buf == buf and header_stale(list[i]) then
      M.layout()
      return
    end
  end
end)

hooks.add("buffer_killed", function(buf)
  if not frame.root then return end -- startup, before init
  will_change() -- a preview in a window's place would hide the view that shows buf
  local replacement = nil
  for _, w in ipairs(M.all()) do
    if w.view.buf == buf then
      replacement = replacement or other_buffer(buf)
      raw_set_buffer(w, replacement)
    end
  end
end)

return M
