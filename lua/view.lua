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
--                    of ui.tab_width, a wide character takes two cells, a combining mark none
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
local inline = require "inline"
local modes = require "modes"
local vars = require "vars"
local faces = require "faces"
local hooks = require "hooks"

local View = {}
View.__index = View

local M = {}
local current = nil

local alive = setmetatable({}, { __mode = "k" }) -- every view, for M.rescale

-- A display scale change: the pixel offsets the views keep grow with the text, so
-- each view goes on showing the same part of it.
function M.rescale(factor)
  local function px(n) return n and math.floor(n * factor + 0.5) end
  for v in pairs(alive) do
    v.scroll_x, v.scroll_y_px, v.goal_x = px(v.scroll_x), px(v.scroll_y_px), px(v.goal_x)
    for _, kept in pairs(v._scroll) do
      kept.x, kept.y_px = px(kept.x), px(kept.y_px)
    end
    v:invalidate()
  end
end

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
    wrap_column = 0,
    show_whitespace = 0,
    family = 0, -- 0 = default (mono); a proportional family id for prose views
    follow = true,
    _scroll = setmetatable({}, { __mode = "k" }), -- buf -> { line, row_byte, y_px, x, follow }
  }, View)
  v._point = edit.marker(buf, 0, false)
  v._mark = edit.marker(buf, 0, false)
  alive[v] = true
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
  hooks.run("view_buffer_changed", self, buf, old)
  self:invalidate()
  self:push()
end

function View:destroy()
  alive[self] = nil
  hooks.run("view_destroyed", self)
  edit.release(self._point)
  edit.release(self._mark)
  decor.forget(self)
  inline.forget(self)
  core.ui.view_free(self.id)
end

local H_MARGIN = 24 -- px kept between point and the right edge when scrolling sideways

function View:point() return self._point.pos end

function View:set_point(pos, opts)
  local old = self._point.pos
  local extend = opts and opts.extend
  if extend and not self.mark_active then
    self._mark.pos = old
    self.mark_active = "shift"
  elseif not extend and self.mark_active == "shift" then
    self.mark_active = false
  end
  local lo, hi = 0, self.buf:len()
  local narrow = package.loaded.narrow
  if narrow and narrow.bounds and not (opts and opts.raw) then
    lo, hi = narrow.bounds(self.buf)
  end
  local clamped = math.max(lo, math.min(pos, hi))
  self._point.pos = clamped
  if not (opts and opts.keep_goal) then
    self.goal_col = nil
    self.goal_x = nil
  end
  self.follow = true
  hooks.run("view_set_point", self, clamped)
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

local function effective_tab_width(buf)
  local tw = buf and vars.get("tab_width", buf)
  if tw then return tw end
  return vars.get("ui.tab_width") or 2
end

function View:column(pos)
  return self.buf:column(pos, effective_tab_width(self.buf))
end

function View:pos_at_column(line, col)
  return self.buf:at_column(line, math.max(col, 0), effective_tab_width(self.buf))
end

-- Display columns for text starting at column col (tabs stop from the line start).
local function advance(col, text, tw)
  local pad = col % tw
  return col - pad + core.text.width(string.rep(" ", pad) .. text, tw)
end

local function fit(col, text, goal, tw)
  local pad = col % tw
  return math.max(0, core.text.fit(string.rep(" ", pad) .. text, goal - col + pad, tw) - pad)
end

-- The column vertical motion keeps: what is seen, so inline text before pos counts and hidden
-- text does not. A rectangle is made of the buffer's columns.
function View:visual_column(pos)
  local buf = self.buf
  if buf.rectangle_mark or not inline.has_any(self) then return self:column(pos) end
  local ls, le = buf:line_bounds(buf:byte_to_line(pos))
  local items = inline.line_items(self, ls, le)
  if not items then return self:column(pos) end
  local tw = effective_tab_width(buf)
  local col, at = 0, ls
  for _, s in ipairs(items) do
    if s.pos > pos then break end
    if s.pos > at then
      col = advance(col, buf:read(at, s.pos - at), tw)
      at = s.pos
    end
    if s.finish then at = math.max(at, s.finish) else col = col + s.width end
  end
  if pos <= at then return col end
  return advance(col, buf:read(at, pos - at), tw)
end

-- The inverse; a column inside an inline text gives its pos, one where text is hidden the
-- character after it.
function View:pos_at_visual_column(line, goal)
  local buf = self.buf
  if buf.rectangle_mark or not inline.has_any(self) then return self:pos_at_column(line, goal) end
  local ls, le = buf:line_bounds(line)
  local items = inline.line_items(self, ls, le)
  if not items then return self:pos_at_column(line, goal) end
  if goal <= 0 then return ls end
  local tw = effective_tab_width(buf)
  local col, at = 0, ls
  for _, s in ipairs(items) do
    if s.pos > at then
      local text = buf:read(at, s.pos - at)
      local before = advance(col, text, tw)
      if goal < before then return at + fit(col, text, goal, tw) end
      col, at = before, s.pos
    end
    if s.finish then
      at = math.max(at, s.finish)
    else
      if goal < col + s.width then return s.pos end
      col = col + s.width
    end
  end
  if at >= le then return le end
  return at + fit(col, buf:read(at, le - at), goal, tw)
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
  hooks.run("view_scrolled", self, lines, 0)
end

function View:scroll_by_px(delta_px)
  self:push()
  local a = core.ui.scroll_by_px(self.id, delta_px)
  self:set_anchor(a)
  self.follow = false
  hooks.run("view_scrolled", self, 0, delta_px)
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
      widest = math.max(widest, e - s <= CHUNK and self:visual_column(e) or e - s)
    end
    x = math.min(x, math.max(self.scroll_x, (widest - 1) * char_w))
  end
  self.scroll_x = math.max(0, x)
  self.follow = false
end

function View:push()
  local st = self._push_state
  if not st then
    st = {}
    self._push_state = st
  end
  local buf = self.buf
  st.buf = buf.id
  st.point = self._point.pos
  st.mark = self._mark.pos
  st.mark_active = self.mark_active and not buf.rectangle_mark
  st.scroll_line = self.scroll_line
  st.scroll_row_byte = self.scroll_row_byte
  st.scroll_y_px = self.scroll_y_px
  st.scroll_x = self.scroll_x
  st.wrap = self.wrap
  st.fill_column = self.fill_column
  st.wrap_column = self.wrap_column
  st.show_whitespace = self.show_whitespace
  st.tab_width = vars.get("tab_width", buf) or 0
  st.family = self:resolve_family()
  st.cursor_style = vars.get("ui.cursor_style", buf)
  core.ui.view_set(self.id, st)
  self._pushed_gen = buf.gen
  self._pushed_scroll_line = self.scroll_line
  self._pushed_scroll_row_byte = self.scroll_row_byte
  self._pushed_scroll_y_px = self.scroll_y_px
  self._pushed_wrap = self.wrap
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
function View:ensure_visible(_line, already_pushed)
  if not already_pushed then self:push() end
  local margin = vars.get("scroll_margin", self.buf) or 0
  local conservative = vars.get("scroll_conservatively") or 10000
  local a = core.ui.ensure_visible(self.id, self._point.pos, margin, conservative)
  local line = a.line or 0
  local row_byte = a.row_byte or 0
  local y_px = a.y_px or 0
  if line ~= self.scroll_line or row_byte ~= self.scroll_row_byte or y_px ~= self.scroll_y_px then
    self.scroll_line, self.scroll_row_byte, self.scroll_y_px = line, row_byte, y_px
    self:push()
  end
  if self.wrap then
    if self.scroll_x ~= 0 then
      self.scroll_x = 0
      return false
    end
    return true
  end
  local x = core.ui.point_x(self.id)
  local right = math.max(0, core.ui.text_width(self.id) - core.ui.scale_px(H_MARGIN))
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
    and s.fill_column == self.fill_column and s.wrap_column == self.wrap_column and s.show_whitespace == self.show_whitespace
    and s.tab_width == effective_tab_width(buf)
    and s.cursor_style == vars.get("ui.cursor_style", buf)
    and s.follow == self.follow and s.name == buf.name
    and s.dirty == dirty and s.read_only == buf.read_only and s.mode_gen == modes.gen
    and s.face_gen == faces.gen()
  if not same then return false end
  local bgen, vgen = decor.generation(self)
  if s.decor_gen ~= bgen or s.view_decor_gen ~= vgen then return false end
  bgen, vgen = inline.generation(self)
  return s.inline_gen == bgen and s.view_inline_gen == vgen
end

function View:sync()
  hooks.run("view_before_sync", self)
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
  local pos = self._point.pos
  local crlf = core.buf.crlf(buf.id)
  local prev = self._synced
  local left, right
  -- Skip rebuilding the mode-line templates when no custom segments exist and none of the
  -- built-in segments' inputs changed (C3 expands %l/%c/%L/%p at draw time).
  if prev and prev.buf == buf and self._pushed_left ~= nil and not modes.has_custom_segments()
    and prev.name == buf.name and prev.dirty == dirty and prev.read_only == buf.read_only
    and prev.mode_gen == mode_gen and prev.crlf == crlf
    and not prev.mark_active and not self.mark_active then
    left, right = self.mode_left, self.mode_right
  else
    left, right = modes.mode_line_templates(self)
    self.mode_left, self.mode_right = left, right
  end

  -- Row heights and widths come from the layout spans, so core needs the current
  -- ones before it can scroll to point.
  self:push()
  decor.push_layout_spans(self)
  if self.follow and not self:ensure_visible(nil, true) then self:push() end
  if buf.rectangle_mark or self.rectangle_painted then M.paint_rectangle(self) end
  hooks.run("view_before_decor", self)
  decor.slice_and_push(self)
  -- Inline text is pushed for the lines on screen; it moves text, so point may need
  -- scrolling to again, to other lines.
  if inline.push(self) and self.follow and not self:ensure_visible() then
    self:push()
    inline.push(self)
  end
  if self._pushed_left ~= left or self._pushed_right ~= right then
    self._pushed_left, self._pushed_right = left, right
    core.ui.view_mode_line(self.id, left, right)
  end

  local s = prev or {}
  s.buf = buf
  s.gen, s.point, s.mark, s.mark_active = buf.gen, pos, self._mark.pos, self.mark_active
  s.scroll_line, s.scroll_row_byte, s.scroll_y_px = self.scroll_line, self.scroll_row_byte, self.scroll_y_px
  s.scroll_x, s.wrap, s.fill_column, s.show_whitespace = self.scroll_x, self.wrap, self.fill_column, self.show_whitespace
  s.wrap_column = self.wrap_column
  s.tab_width = effective_tab_width(buf)
  s.cursor_style = vars.get("ui.cursor_style", buf)
  s.follow = self.follow
  s.name, s.dirty, s.read_only, s.mode_gen, s.crlf = buf.name, dirty, buf.read_only, mode_gen, crlf
  s.face_gen = faces.gen()
  s.decor_gen, s.view_decor_gen = decor.generation(self)
  s.inline_gen, s.view_inline_gen = inline.generation(self)
  self._synced = s
end

M.View = View
return M
