-- config: user-facing settings. Features add their own keys with defaults.
--
-- Fields
--   font_path      nil = first match of `fc-match monospace`
--   font_px        number
--   ui             table in core.ui.default_config shape (pad, line_numbers, cursor_style,
--                  highlight_current_line, show_scrollbar, tab_width, colors = {...})
-- API
--   config.apply() -> pushes font and ui settings to core; a font that fails to load keeps the
--                     previous font and shows the error on the echo line. Headless: the font
--                     is not touched, only ui is pushed.
local core = require "core"
local echo = require "echo"

local function deep_copy(t)
  if type(t) ~= "table" then return t end
  local c = {}
  for k, v in pairs(t) do c[k] = deep_copy(v) end
  return c
end

local M = {
  font_path = nil,
  font_px = 20,
  ui = deep_copy(core.ui.default_config),
}

local function default_font()
  local p = io.popen("fc-match -f '%{file}' monospace 2>/dev/null")
  if not p then return nil end
  local path = p:read("*l")
  p:close()
  return path
end

function M.apply()
  if not core.sys.headless() then
    local path = M.font_path or default_font()
    if not path or path == "" then
      echo.error("font: no monospace font found")
    else
      local ok, err = core.ui.set_font(path, M.font_px)
      if not ok then echo.error("font: " .. path .. ": " .. tostring(err)) end
    end
  end
  core.ui.set_config(M.ui)
end

return M
