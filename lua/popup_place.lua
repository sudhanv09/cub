-- popup_place: where a popup goes that hangs from a place in the text.
--
-- API
--   place.PAD_X, place.PAD_Y      padding of a popup view, logical pixels (core.ui.set_style)
--   place.place(view_id, pos, rows_wanted, cols_of, max_cols?) -> rect, rows, cols | nil
--       view_id, pos: the text view (already synced) and the byte the popup hangs from; nil
--       when its row is not on screen. The popup goes under that row, or above it when it
--       only fits (or fits better) there, its text in line with pos, inside the window.
--       rect = { x, y, w, h, under }; rows <= rows_wanted is what fits (at least 1).
--       cols_of(rows, max_cols) -> the columns those rows need; max_cols is the window's
--       width, or the given limit when that is less.
local core = require "core"

local M = { PAD_X = 6, PAD_Y = 2 }

function M.place(view_id, pos, rows_wanted, cols_of, max_cols)
  local x, y, row_h = core.ui.pos_rect(view_id, pos)
  if not x then return nil end
  local m = core.ui.metrics()
  local pad_x, pad_y = core.ui.scale_px(M.PAD_X), core.ui.scale_px(M.PAD_Y)
  local below = m.fb_h - m.echo_h - (y + row_h)
  local under = below >= rows_wanted * m.line_h + 2 * pad_y or below >= y
  local space = under and below or y
  local rows = math.max(1, math.min(rows_wanted, math.floor((space - 2 * pad_y) / m.line_h)))
  local window_cols = math.max(1, math.floor((m.fb_w - 2 * pad_x) / m.char_w))
  local cols = cols_of(rows, math.min(window_cols, max_cols or window_cols))
  local w = math.min(m.fb_w, cols * m.char_w + 2 * pad_x)
  local h = rows * m.line_h + 2 * pad_y
  return {
    x = math.max(0, math.min(x - pad_x, m.fb_w - w)),
    y = math.max(0, under and y + row_h or y - h),
    w = w, h = h, under = under,
  }, rows, cols
end

return M
