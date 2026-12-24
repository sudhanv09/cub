-- avy.needs: what this package expects from cub and `cub.*` does not have yet.
-- The only file here that requires cub's internal modules.
--
--   on_screen(view) -> ranges     the text a view shows, as { start, finish } per line, top first;
--                                 folded lines are left out
local core = require "core"
local fold = require "fold"

local N = {}

function N.on_screen(view)
  local buf = view.buf
  local range = core.ui.visible_range(view.id)
  local first, last = range.first_line, range.last_line
  if range.row_count == 0 then
    first, last = view.scroll_line, view.scroll_line + view:visible_lines() - 1
  end
  local out = {}
  for line = first, math.min(last, buf:line_count() - 1) do
    if not fold.is_hidden(view, line) then
      local start = buf:line_to_byte(line)
      local finish = line + 1 < buf:line_count() and buf:line_to_byte(line + 1) - 1 or buf:len()
      out[#out + 1] = { start, finish }
    end
  end
  return out
end

return N
