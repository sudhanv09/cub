-- config: user-facing settings. Features add their own keys with defaults.
-- SKELETON (wave 2, slice "view"): replace the implementation, keep the API.
--
-- Fields
--   font_path      nil = first match of `fc-match monospace`
--   font_px        number
--   ui             table in core.ui.default_config shape (pad, line_numbers, cursor_style,
--                  highlight_current_line, show_scrollbar, tab_width, colors = {...})
-- API
--   config.apply() -> pushes font and ui settings to core; a font that fails to load keeps the
--                     previous font and shows the error on the echo line
local core = require "core"

local M = {
  font_path = nil,
  font_px = 20,
  ui = {},
}

function M.apply()
  core.ui.set_config(M.ui)
end

return M
