-- view: what is shown of a buffer: point, mark, goal column and scroll.
--
-- API
--   view.new(buf) -> v              creates the core view; v.buf, v.id
--   view.current() -> v             view.set_current(v)
--   v:set_buffer(buf)               migrates markers and restores saved point/mark; scroll_line
--                                    (clamped to the line count), scroll_x and follow are those
--                                    this view last showed buf with
--   v:destroy()                     releases markers, drops the view's decorations (decor.forget)
--                                    and frees the core view
--   v:point() -> pos                v:set_point(pos, opts)
--     opts.extend = true             shift-selection: activates the mark at the old point if
--                                    it is not active; without extend a "shift" mark is
--                                    deactivated, while a persistent (true) mark stays active
--     opts.keep_goal = true          keep v.goal_col (vertical motion); otherwise it is cleared
--   v:mark() -> pos|nil             v:raw_mark() -> pos
--   v:set_mark(pos, mode?)          mode: true (persistent) or "shift" (default)
--   v:deactivate_mark()             sets mark_active = false
--   v.mark_active                   false | "shift" | true
--   v:selection() -> start, finish | nil (nil when empty)
--   v:column(pos) -> display column of pos in its line: a tab advances to the next multiple
--                    of ui.tab_width, every other character takes one column
--   v:pos_at_column(line, col) -> byte position of the character covering display column
--                    col, clamped to the line end
--   v.goal_col                      goal column for vertical motion (nil = use current column)
--   v.scroll_line, v.scroll_x       v:scroll(lines) (positive = down, stops following point)
--   v:scroll_columns(cols)          sideways (positive = right), not past the widest visible
--                                    line; stops following point
--   v:visible_lines()               cached line count from core; drops on v:invalidate()
--   v:ensure_visible()              scrolls so point is on screen
--   v:sync()                        ensure_visible when following point, push state to core,
--                                    push the view's mode line templates
--                                    (modes.mode_line_templates) and its decorations
--                                    (decor.slice_and_push, on every sync: it is memoized).
--                                    The mode line is pushed only when its templates change;
--                                    C3 expands %l (line), %c (column), %L (line count),
--                                    %p (scroll position) and %% (literal %) at draw time.
--   v.follow                        true while the view scrolls to keep point visible
--                                    (set_point resumes it, scroll() stops it)
--   v.mode_left, v.mode_right       the mode line templates of the last sync()
--   view.paint_rectangle(v)         set by cmd.rect: in a buffer with rectangle_mark the
--                                    renderer draws no region; sync calls this instead
--   v:invalidate()                  forces the next sync to redo everything (including
--                                    pushing the mode line) and drops the cached visible
--                                    line count (window resize, config change); otherwise
--                                    sync skips work when point, mark, scroll, text
--                                    (buf.gen), name, dirty state, read_only and modes.gen
--                                    are unchanged since the last sync
local core = require "core"
local edit = require "edit"
local decor = require "decor"
local modes = require "modes"
local vars = require "vars"
local faces = require "faces"

local View = {}
View.__index = View

local M = {}
local current = nil

function M.new(buf)
  local v = setmetatable({
    buf = buf,
    id = core.ui.view_new(buf.id),
    mark_active = false,
    goal_col = nil,
    goal_x = nil,
    scroll_line = 0,
    scroll_row_byte = 0,
    scroll_y_px = 0,
    scroll_x = 0,
    wrap = false,
    fill_column = 0,
    show_whitespace = 0,
    family = 0, -- 0 = default (mono); a proportional family id for prose views
    follow = true,
    _scroll = setmetatable({}, { __mode = "k" }), -- buf -> { line, row_byte, y_px, x, follow }
  }, View)
  v._point = edit.marker(buf, 0, false)
  v._mark = edit.marker(buf, 0, false)
  if current == nil then current = v end
  return v
end

function M.current() return current end
function M.set_current(v) current = v end

function View:set_buffer(buf)
  local old = self.buf
  if old then
    old.saved_point = self._point.pos
    old.saved_mark = self._mark.pos
    old.saved_mark_active = self.mark_active
    self._scroll[old] = {
      line = self.scroll_line,
      row_byte = self.scroll_row_byte,
      y_px = self.scroll_y_px,
      x = self.scroll_x,
      follow = self.follow,
    }
  end
  edit.release(self._point)
  edit.release(self._mark)
  self.buf = buf
  local len = buf:len()
  local pt = math.max(0, math.min(buf.saved_point or 0, len))
  local mk = math.max(0, math.min(buf.saved_mark or 0, len))
  self._point = edit.marker(buf, pt, false)
  self._mark = edit.marker(buf, mk, false)
  self.mark_active = buf.saved_mark_active or false
  self.goal_col = nil
  self.goal_x = nil
  local kept = self._scroll[buf]
  if kept then
    self.scroll_line = math.min(kept.line, buf:line_count() - 1)
    self.scroll_row_byte = kept.row_byte or 0
    self.scroll_y_px = kept.y_px or 0
    self.scroll_x, self.follow = kept.x, kept.follow
  else
    self.scroll_line, self.scroll_row_byte, self.scroll_y_px, self.scroll_x, self.follow = 0, 0, 0, 0, true
  end
  require("hooks").run("view_buffer_changed", self, buf, old)
  self:invalidate()
  self:push()
end

function View:destroy()
  require("hooks").run("view_destroyed", self)
  edit.release(self._point)
  edit.release(self._mark)
  decor.forget(self)
  core.ui.view_free(self.id)
end

local H_MARGIN = 24 -- px kept between point and the right edge when scrolling sideways

function View:point() return self._point.pos end

function View:set_point(pos, opts)
  opts = opts or {}
  local old = self._point.pos
  if opts.extend and not self.mark_active then
    self._mark.pos = old
    self.mark_active = "shift"
  elseif not opts.extend and self.mark_active == "shift" then
    self.mark_active = false
  end
  local lo, hi = 0, self.buf:len()
  local narrow = package.loaded.narrow
  if narrow and narrow.bounds and not opts.raw then
    lo, hi = narrow.bounds(self.buf)
  end
  local clamped = math.max(lo, math.min(pos, hi))
  self._point.pos = clamped
  if not opts.keep_goal then
    self.goal_col = nil
    self.goal_x = nil
  end
  self.follow = true
  require("hooks").run("view_set_point", self, clamped)
end

function View:mark() return self.mark_active and self._mark.pos or nil end
function View:raw_mark() return self._mark.pos end
function View:set_mark(pos, mode)
  self._mark.pos = math.max(0, math.min(pos, self.buf:len()))
  self.mark_active = (mode == true) and true or "shift"
end
function View:deactivate_mark() self.mark_active = false end

function View:selection()
  if not self.mark_active then return nil end
  local a, b = self._mark.pos, self._point.pos
  if a == b then return nil end
  if a > b then a, b = b, a end
  return a, b
end

local CHUNK = 4096

-- Calls fn(t) for every tab at t in [s, e), in order, until it returns true.
local function each_tab(buf, s, e, fn)
  while s < e do
    local chunk = buf:read(s, math.min(CHUNK, e - s))
    local i = chunk:find("\t", 1, true)
    while i do
      if fn(s + i - 1) then return end
      i = chunk:find("\t", i + 1, true)
    end
    s = s + #chunk
  end
end

local function effective_tab_width(buf)
  local tw = buf and vars.get("tab_width", buf)
  if tw then return tw end
  return vars.get("ui.tab_width") or 2
end

function View:column(pos)
  local buf = self.buf
  local start = buf:line_to_byte(buf:byte_to_line(pos))
  local width = effective_tab_width(buf)
  local col, ci = 0, buf:char_index(start) -- the character with index ci is in column col
  each_tab(buf, start, pos, function(t)
    local ti = buf:char_index(t)
    col = col + ti - ci
    col = col + width - col % width
    ci = ti + 1
  end)
  return col + buf:char_index(pos) - ci
end

function View:pos_at_column(line, col)
  local buf = self.buf
  local start, finish = buf:line_bounds(line)
  local width = effective_tab_width(buf)
  col = math.max(col, 0)
  local at, ci = 0, buf:char_index(start)
  local found
  -- `col` columns span at most `col` characters of at most 4 bytes.
  each_tab(buf, start, math.min(finish, start + 4 * col + 4), function(t)
    local ti = buf:char_index(t)
    local tab_col = at + ti - ci
    local after = tab_col + width - tab_col % width
    if col < after then
      found = col >= tab_col and t or buf:char_to_byte(ci + col - at)
      return true
    end
    at, ci = after, ti + 1
  end)
  return found or buf:char_to_byte(math.min(ci + col - at, buf:char_index(finish)))
end

function View:set_anchor(a)
  self.scroll_line = a.line or 0
  self.scroll_row_byte = a.row_byte or 0
  self.scroll_y_px = a.y_px or 0
end

function View:scroll(lines)
  self:push()
  local a = core.ui.scroll_by_rows(self.id, lines)
  self:set_anchor(a)
  self.follow = false
  require("hooks").run("view_scrolled", self, lines, 0)
end

function View:scroll_by_px(delta_px)
  self:push()
  local a = core.ui.scroll_by_px(self.id, delta_px)
  self:set_anchor(a)
  self.follow = false
  require("hooks").run("view_scrolled", self, 0, delta_px)
end

function View:visible_lines()
  if not self._visible then self._visible = core.ui.visible_lines(self.id) end
  return self._visible
end

-- Rows a page move takes in `dir` (-1 or 1) whose cumulative height fits
-- the viewport, so a tall row never scrolls past the line under it.
function View:page_rows(dir)
  return core.ui.page_rows(self.id, dir or 1)
end

function View:scroll_columns(cols)
  local char_w = core.ui.metrics().char_w
  local x = self.scroll_x + cols * char_w
  if cols > 0 then
    local buf = self.buf
    local widest = 0
    local last = math.min(self.scroll_line + self:visible_lines(), buf:line_count()) - 1
    for line = self.scroll_line, last do
      local s, e = buf:line_bounds(line)
      -- A very long line is measured in bytes rather than scanned.
      widest = math.max(widest, e - s <= CHUNK and self:column(e) or e - s)
    end
    x = math.min(x, math.max(self.scroll_x, (widest - 1) * char_w))
  end
  self.scroll_x = math.max(0, x)
  self.follow = false
end

function View:push()
  core.ui.view_set(self.id, {
    buf = self.buf.id,
    point = self._point.pos,
    mark = self._mark.pos,
    mark_active = self.mark_active and not self.buf.rectangle_mark,
    scroll_line = self.scroll_line,
    scroll_row_byte = self.scroll_row_byte,
    scroll_y_px = self.scroll_y_px,
    scroll_x = self.scroll_x,
    wrap = self.wrap,
    fill_column = self.fill_column,
    show_whitespace = self.show_whitespace,
    tab_width = vars.get("tab_width", self.buf) or 0,
    family = self:resolve_family(),
  })
end

-- The view's base family: the prose family when variable_pitch is on for the
-- buffer (minor mode or buffer-local), else the default family. Loads the
-- prose family lazily on first use; a load failure falls back to mono.
function View:resolve_family()
  local buf = self.buf
  if not buf or (type(buf.name) == "string" and buf.name:sub(1, 1) == " ") then
    self.family = 0
    return 0
  end
  local on = vars.get("variable_pitch", buf)
  if not on then
    self.family = 0
    return 0
  end
  local fonts = require "fonts"
  local rec = fonts.prose()
  self.family = rec and rec.id or 0
  return self.family
end

-- Scrolls so point is visible. Pushes the state to core (point_x reads it) and returns
-- true when the pushed state is current.
function View:ensure_visible(_line)
  self:push()
  local margin = vars.get("scroll_margin") or 0
  local conservative = vars.get("scroll_conservatively") or 10000
  local a = core.ui.ensure_visible(self.id, self._point.pos, margin, conservative)
  self:set_anchor(a)
  self:push()
  if self.wrap then
    if self.scroll_x ~= 0 then
      self.scroll_x = 0
      return false
    end
    return true
  end
  local x = core.ui.point_x(self.id)
  local right = math.max(0, core.ui.text_width(self.id) - H_MARGIN)
  local scroll_x = self.scroll_x
  if x < scroll_x then
    scroll_x = x
  elseif x > scroll_x + right then
    scroll_x = x - right
  end
  if scroll_x < 0 then scroll_x = 0 end
  if scroll_x == self.scroll_x then return true end
  self.scroll_x = scroll_x
  return false
end

function View:invalidate()
  if self._synced then self._synced.gen = false end -- never equal to buf.gen
  self._visible = nil
  self._pushed_left, self._pushed_right = nil, nil -- force the next sync to push the mode line
end

-- What the last sync showed; sync is a no-op while all of it is unchanged.
local function same_as_last(self, dirty)
  local s = self._synced
  local buf = self.buf
  local same = s ~= nil and s.gen == buf.gen and s.point == self._point.pos and s.mark == self._mark.pos
    and s.mark_active == self.mark_active and s.scroll_line == self.scroll_line
    and s.scroll_row_byte == self.scroll_row_byte and s.scroll_y_px == self.scroll_y_px
    and s.scroll_x == self.scroll_x and s.wrap == self.wrap
    and s.fill_column == self.fill_column and s.show_whitespace == self.show_whitespace
    and s.tab_width == effective_tab_width(buf)
    and s.follow == self.follow and s.name == buf.name
    and s.dirty == dirty and s.read_only == buf.read_only and s.mode_gen == modes.gen
    and s.face_gen == faces.gen()
  if not same then return false end
  local bgen, vgen = decor.generation(self)
  return s.decor_gen == bgen and s.view_decor_gen == vgen
end

function View:sync()
  require("hooks").run("view_before_sync", self)
  local buf = self.buf
  local dirty = buf:is_dirty()
  if same_as_last(self, dirty) then
    -- The rectangle also depends on state outside the memo, such as goal_col.
    if buf.rectangle_mark or self.rectangle_painted then
      M.paint_rectangle(self)
      decor.slice_and_push(self)
    end
    return
  end
  local mode_gen = modes.gen
  local left, right = modes.mode_line_templates(self)
  self.mode_left, self.mode_right = left, right

  local pos = self._point.pos
  -- Row heights and widths come from the layout spans, so core needs the current
  -- ones before it can scroll to point.
  self:push()
  decor.push_layout_spans(self)
  if self.follow and not self:ensure_visible() then self:push() end
  if buf.rectangle_mark or self.rectangle_painted then M.paint_rectangle(self) end
  decor.slice_and_push(self)
  if self._pushed_left ~= left or self._pushed_right ~= right then
    self._pushed_left, self._pushed_right = left, right
    core.ui.view_mode_line(self.id, left, right)
  end

  local s = self._synced or {}
  s.gen, s.point, s.mark, s.mark_active = buf.gen, pos, self._mark.pos, self.mark_active
  s.scroll_line, s.scroll_row_byte, s.scroll_y_px = self.scroll_line, self.scroll_row_byte, self.scroll_y_px
  s.scroll_x, s.wrap, s.fill_column, s.show_whitespace = self.scroll_x, self.wrap, self.fill_column, self.show_whitespace
  s.tab_width = effective_tab_width(buf)
  s.follow = self.follow
  s.name, s.dirty, s.read_only, s.mode_gen = buf.name, dirty, buf.read_only, mode_gen
  s.face_gen = faces.gen()
  s.decor_gen, s.view_decor_gen = decor.generation(self)
  self._synced = s
end

M.View = View
return M
