-- config: user-facing settings. Features add their own keys with defaults.
--
-- Fields
--   font_path      nil = first match of `fc-match monospace`
--   font_px        number
--   ui             table in core.ui.default_config shape (pad, line_numbers, cursor_style,
--                  highlight_current_line, show_scrollbar, tab_width, colors = {...})
--   Editing (read by the command modules):
--   indent_width             2       columns per indent level
--   indent_with_tabs         false   indent with '\t' instead of spaces
--   trim_trailing_whitespace false   before_save: strip trailing spaces/tabs on every line
--   ensure_final_newline     false   before_save: add a final '\n' if missing
--   word_char(ch) -> bool            ch is one UTF-8 character; default: letters, digits,
--                                    '_' and any non-ASCII character
--   kill_ring_size           60
--   autosave_idle_ms         2000    autosave after this long without edits (0 = off)
--   autosave_keystrokes      300     ... or after this many edits since the last autosave
-- API
--   config.apply() -> pushes font and ui settings to core; a font that fails to load keeps the
--                     previous font and shows the error on the echo line. Headless: the font
--                     is not touched, only ui is pushed. Each font/ui field is validated: an
--                     invalid one (wrong type, unknown enum value, tab_width < 1, ...) is reset
--                     to its default and all problems are reported in one echo error; the
--                     remaining fields still apply.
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
  indent_width = 2,
  indent_with_tabs = false,
  trim_trailing_whitespace = false,
  ensure_final_newline = false,
  word_char = function(ch)
    return #ch > 1 or ch:find("^[%w_]$") ~= nil
  end,
  kill_ring_size = 60,
  autosave_idle_ms = 2000,
  autosave_keystrokes = 300,
  ui = deep_copy(core.ui.default_config),
}

local function default_font()
  local p = io.popen("fc-match -f '%{file}' monospace 2>/dev/null")
  if not p then return nil end
  local path = p:read("*l")
  p:close()
  return path
end

local function is_int(v, min) return type(v) == "number" and v == math.floor(v) and v >= min and v < 2 ^ 31 end

local UI_CHECK = {
  pad_x = function(v) return is_int(v, 0) end,
  pad_y = function(v) return is_int(v, 0) end,
  line_numbers = function(v) return v == "none" or v == "absolute" or v == "relative" end,
  cursor_style = function(v) return v == "bar" or v == "block" end,
  highlight_current_line = function(v) return type(v) == "boolean" end,
  show_scrollbar = function(v) return type(v) == "boolean" end,
  tab_width = function(v) return is_int(v, 1) end,
}

-- Resets invalid font/ui fields to their defaults; returns the problems found.
local function validate()
  local bad = {}
  local function reset(name, v, default)
    bad[#bad + 1] = name .. " = " .. tostring(v) .. " is invalid"
    return default
  end
  if M.font_path ~= nil and type(M.font_path) ~= "string" then M.font_path = reset("font_path", M.font_path, nil) end
  if not is_int(M.font_px, 1) then M.font_px = reset("font_px", M.font_px, 20) end
  local d = core.ui.default_config
  if type(M.ui) ~= "table" then M.ui = reset("ui", M.ui, deep_copy(d)) end
  for k, ok in pairs(UI_CHECK) do
    local v = M.ui[k]
    if v ~= nil and not ok(v) then M.ui[k] = reset("ui." .. k, v, d[k]) end
  end
  if M.ui.colors ~= nil and type(M.ui.colors) ~= "table" then
    M.ui.colors = reset("ui.colors", M.ui.colors, deep_copy(d.colors))
  end
  for k, v in pairs(M.ui.colors or {}) do
    if d.colors[k] == nil or type(v) ~= "number" or v ~= math.floor(v) or v < 0 or v >= 2 ^ 32 then
      bad[#bad + 1] = "ui.colors." .. tostring(k) .. " = " .. tostring(v) .. " is invalid"
      M.ui.colors[k] = d.colors[k]
    end
  end
  return bad
end

function M.apply()
  local bad = validate()
  if #bad > 0 then echo.error("config: " .. table.concat(bad, "; ") .. " (using defaults)") end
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
  local v = require("view").current()
  if v then v:invalidate() end -- layout may have changed
end

return M
