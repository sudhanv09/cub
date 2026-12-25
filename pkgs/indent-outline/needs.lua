-- indent-outline.needs: what this package expects from cub and `cub.*` does not have yet.
-- The only file here that requires cub's internal modules.
--
--   last_line(view) -> line       the last line the view drew, past folds; nil before the first draw
local core = require "core"

local N = {}

function N.last_line(view)
  local range = core.ui.visible_range(view.id)
  if range.row_count > 0 then return range.last_line end
end

return N
