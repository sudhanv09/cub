-- view: what is shown of a buffer: point, mark, goal column and scroll.
-- SKELETON (wave 2, slice "view"): replace the implementation, keep the API.
--
-- API
--   view.new(buf) -> v              creates the core view; v.buf, v.id
--   view.current() -> v             view.set_current(v)
--   v:point() -> pos                v:set_point(pos, opts)
--     opts.extend = true             shift-selection: activates the mark at the old point if
--                                    it is not active; without extend the mark is deactivated
--     opts.keep_goal = true          keep v.goal_col (vertical motion); otherwise it is cleared
--   v:mark() -> pos|nil             v:set_mark(pos) (activates)   v:deactivate_mark()
--   v.mark_active                   v:selection() -> start, finish | nil (nil when empty)
--   v:column(pos) -> character column of pos in its line (tabs count as one character)
--   v:pos_at_column(line, col) -> byte position, clamped to the line end
--   v.goal_col                      goal column for vertical motion (nil = use current column)
--   v.scroll_line, v.scroll_x       v:scroll(lines) (positive = down, stops following point)
--   v:visible_lines()               v:ensure_visible()   (scrolls so point is on screen)
--   v:sync()                        ensure_visible when following point, push state to core,
--                                    update the mode line ("* name" / "Ln L, Col C   N lines")
local core = require "core"
local edit = require "edit"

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
  }, View)
  v._point = edit.marker(buf, 0, false)
  v._mark = edit.marker(buf, 0, false)
  if current == nil then current = v end
  return v
end

function M.current() return current end
function M.set_current(v) current = v end

function View:point() return self._point.pos end
function View:set_point(pos, opts) self._point.pos = pos end
function View:mark() return self.mark_active and self._mark.pos or nil end
function View:set_mark(pos) self._mark.pos = pos; self.mark_active = true end
function View:deactivate_mark() self.mark_active = false end
function View:selection() return nil end
function View:column(pos) return 0 end
function View:pos_at_column(line, col) return self.buf:line_to_byte(line) end
function View:scroll(lines) end
function View:visible_lines() return core.ui.visible_lines(self.id) end
function View:ensure_visible() end

function View:sync()
  core.ui.view_set(self.id, {
    buf = self.buf.id,
    point = self._point.pos,
    mark = self._mark.pos,
    mark_active = self.mark_active,
    scroll_line = self.scroll_line,
    scroll_x = self.scroll_x,
  })
end

M.View = View
return M
