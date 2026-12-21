-- view: what is shown of a buffer: point, mark, goal column and scroll.
--
-- API
--   view.new(buf) -> v              creates the core view; v.buf, v.id
--   view.current() -> v             view.set_current(v)
--   v:set_buffer(buf)               migrates markers and restores saved point/mark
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
--   v:column(pos) -> character column of pos in its line (tabs count as one character)
--   v:pos_at_column(line, col) -> byte position, clamped to the line end
--   v.goal_col                      goal column for vertical motion (nil = use current column)
--   v.scroll_line, v.scroll_x       v:scroll(lines) (positive = down, stops following point)
--   v:visible_lines()               cached line count from core; drops on v:invalidate()
--   v:ensure_visible()              scrolls so point is on screen
--   v:sync()                        ensure_visible when following point, push state to core,
--                                    push the view's mode line templates ("* name" /
--                                    "Ln %l, Col %c   %L lines   (Mode)") and its decorations
--                                    (decor.slice_and_push, on every sync: it is memoized).
--                                    The mode line is pushed only when its templates change;
--                                    C3 expands %l (line), %c (column), %L (line count) and
--                                    %% (literal %) at draw time.
--   v.follow                        true while the view scrolls to keep point visible
--                                    (set_point resumes it, scroll() stops it)
--   v.mode_left, v.mode_right       the mode line templates of the last sync()
--   v:invalidate()                  forces the next sync to redo everything (including
--                                    pushing the mode line) and drops the cached visible
--                                    line count (window resize, config change); otherwise
--                                    sync skips work when point, mark, scroll, text
--                                    (buf.gen), name, dirty state and modes.gen are
--                                    unchanged since the last sync
local core = require "core"
local edit = require "edit"
local decor = require "decor"
local modes = require "modes"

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
    scroll_line = 0,
    scroll_x = 0,
    follow = true,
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
  self.scroll_line = 0
  self.scroll_x = 0
  self.follow = true
  self:invalidate()
  self:push()
end

function View:destroy()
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
  self._point.pos = math.max(0, math.min(pos, self.buf:len()))
  if not opts.keep_goal then self.goal_col = nil end
  self.follow = true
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

function View:column(pos)
  local buf = self.buf
  local line_start = buf:line_to_byte(buf:byte_to_line(pos))
  return buf:char_index(pos) - buf:char_index(line_start)
end

function View:pos_at_column(line, col)
  local buf = self.buf
  local start, finish = buf:line_bounds(line)
  local first = buf:char_index(start)
  col = math.min(math.max(col, 0), buf:char_index(finish) - first)
  return buf:char_to_byte(first + col)
end

function View:scroll(lines)
  local max = self.buf:line_count() - 1
  self.scroll_line = math.max(0, math.min(self.scroll_line + lines, max))
  self.follow = false
end

function View:visible_lines()
  if not self._visible then self._visible = core.ui.visible_lines(self.id) end
  return self._visible
end

function View:push()
  core.ui.view_set(self.id, {
    buf = self.buf.id,
    point = self._point.pos,
    mark = self._mark.pos,
    mark_active = self.mark_active,
    scroll_line = self.scroll_line,
    scroll_x = self.scroll_x,
  })
end

-- Scrolls so point is visible. Pushes the state to core (point_x reads it) and returns
-- true when the pushed state is current. `line` is point's line when already known.
function View:ensure_visible(line)
  line = line or self.buf:byte_to_line(self._point.pos)
  local visible = math.max(1, self:visible_lines())
  if line < self.scroll_line then
    self.scroll_line = line
  elseif line > self.scroll_line + visible - 1 then
    self.scroll_line = line - visible + 1
  end
  self:push()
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
  return s ~= nil and s.gen == buf.gen and s.point == self._point.pos and s.mark == self._mark.pos
    and s.mark_active == self.mark_active and s.scroll_line == self.scroll_line
    and s.scroll_x == self.scroll_x and s.follow == self.follow and s.name == buf.name
    and s.dirty == dirty and s.mode_gen == modes.gen
end

function View:sync()
  local buf = self.buf
  local dirty = buf:is_dirty()
  if same_as_last(self, dirty) then
    decor.slice_and_push(self)
    return
  end
  local prev = self._synced
  local mode_gen = modes.gen
  local mode, mode_changed
  if prev and prev.mode_gen == mode_gen and prev.mode_buf == buf and prev.mode then
    mode = prev.mode
  else
    mode = modes.mode_line(buf)
    mode_changed = true
  end

  local left, right
  if prev and prev.left and prev.name == buf.name and prev.dirty == dirty then
    left = prev.left
  else
    left = (dirty and "* " or "  ") .. buf.name:gsub("%%", "%%%%")
  end
  if prev and prev.right and not mode_changed then
    right = prev.right
  else
    right = "Ln %l, Col %c   %L lines   " .. mode
  end
  self.mode_left, self.mode_right = left, right

  local pos = self._point.pos
  local pushed = self.follow and self:ensure_visible()
  if not pushed then self:push() end
  decor.slice_and_push(self)
  if self._pushed_left ~= left or self._pushed_right ~= right then
    self._pushed_left, self._pushed_right = left, right
    core.ui.view_mode_line(self.id, left, right)
  end

  local s = prev or {}
  s.gen, s.point, s.mark, s.mark_active = buf.gen, pos, self._mark.pos, self.mark_active
  s.scroll_line, s.scroll_x, s.follow = self.scroll_line, self.scroll_x, self.follow
  s.name, s.dirty, s.mode, s.mode_gen, s.mode_buf = buf.name, dirty, mode, mode_gen, buf
  s.left, s.right = left, right
  self._synced = s
end

M.View = View
return M
