-- themes: named color themes.
--
-- API
--   themes.define(name, spec)   spec = { colors = { <ui.colors key> = 0xRRGGBB, ... },
--                                        faces = { <face name> = faces.define spec, ... } };
--                                both optional. A color or face a theme leaves out is that of
--                                the built-in "dark". Redefining the current theme applies it.
--   themes.list() -> names      sorted
--   themes.apply(ui)            called by config.apply: writes the theme's colors to the
--                                ui.colors.* variables, pushes `ui` to the core and rebuilds
--                                the faces
-- Variable theme (default "dark"): the current theme; vars.set applies it at once. Built in:
-- "dark" (the default look), "light", "high-contrast".
-- A ui.colors.* variable or cub.config.ui.colors.* field the user set keeps its value under
-- every theme.
local core = require "core"
local faces = require "faces"
local vars = require "vars"

local M = {}

local registry = {}
local defaults = core.ui.default_config.colors
local written = {}  -- color key -> the value a theme last wrote to ui.colors.<key>
for key, value in pairs(defaults) do written[key] = value end
local replaced = {} -- face name -> the record a theme's spec replaced

local function current()
  return registry[vars.get("theme")] or registry.dark
end

local function apply_colors(theme)
  for key, base in pairs(defaults) do
    local name = "ui.colors." .. key
    if vars.get(name) == written[key] then -- else the user chose it
      local value = theme.colors[key] or base
      vars.set(name, value)
      written[key] = value
    end
  end
end

function M.apply(ui)
  local theme = current()
  apply_colors(theme)
  core.ui.set_config(ui)
  for name, face in pairs(replaced) do faces.define(name, face.spec, face.doc) end
  replaced = {}
  faces.apply_theme(ui.colors)
  for name, spec in pairs(theme.faces) do
    local face = faces.get(name)
    replaced[name] = face
    faces.define(name, spec, face and face.doc)
  end
end

local function refresh()
  M.apply(require("config").ui) -- config requires this module
  core.ui.redraw()
end

function M.define(name, spec)
  if type(name) ~= "string" or name == "" then
    error("themes.define: name must be a non-empty string", 2)
  end
  if type(spec) ~= "table" then error("themes.define: spec must be a table", 2) end
  local colors = spec.colors or {}
  for key, value in pairs(colors) do
    if defaults[key] == nil then error("themes.define " .. name .. ": unknown color " .. key, 2) end
    if type(value) ~= "number" or value % 1 ~= 0 or value < 0 or value > 0xFFFFFF then
      error("themes.define " .. name .. ": " .. key .. " must be a color 0..0xFFFFFF", 2)
    end
  end
  local redefined = registry[name] ~= nil and vars.get("theme") == name
  registry[name] = { colors = colors, faces = spec.faces or {} }
  if redefined then refresh() end
end

function M.list()
  local names = {}
  for name in pairs(registry) do names[#names + 1] = name end
  table.sort(names)
  return names
end

M.define("dark", { colors = defaults })

M.define("light", {
  colors = {
    bg = 0xfbfbf8, fg = 0x22242c, cursor = 0x8a5a00, selection = 0xc6d6f5,
    current_line_bg = 0xefefea, gutter_fg = 0x83858f, gutter_active_fg = 0x5a4a14,
    mode_line_bg = 0xdadbe3, mode_line_fg = 0x1c1e26, mode_line_border = 0xb4b6c4,
    echo_bg = 0xfbfbf8, echo_fg = 0x44475a, echo_error_fg = 0xb3261e,
    scrollbar_fg = 0xb4b6c4, match_bg = 0xf5e2a0,
  },
  faces = {
    link = { fg = 0x1d5cbf, underline = true },
    warning = { fg = 0x8a5a00 },
    show_paren_match = { bg = 0xb6d3f2 },
    show_paren_mismatch = { bg = 0xf2b4b4 },
    wdired_edited = { fg = 0xb3261e, inherit = "default" },
    dired_directory = { fg = 0x1d5cbf, inherit = "default" },
    dired_symlink = { fg = 0x0b7280, inherit = "default" },
    dired_broken_symlink = { fg = 0xb3261e, inherit = "default" },
    dired_executable = { fg = 0x376f1c, inherit = "default" },
    dired_hidden = { fg = 0x83858f, inherit = "default" },
    dired_marked = { fg = 0x8a5a00, inherit = "default" },
    dired_flagged = { fg = 0xb3261e, inherit = "default" },
    dired_header = { fg = 0x5a4a14, inherit = "heading" },
    hi_lock_1 = { bg = 0xd3e8b0 },
    hi_lock_2 = { bg = 0xb9dff0 },
    hi_lock_3 = { bg = 0xf3c6e0 },
    hi_lock_4 = { bg = 0xf6d9a6 },
    rectangle = { bg = 0xc6d6f5 },
  },
})

M.define("high-contrast", {
  colors = {
    bg = 0x000000, fg = 0xffffff, cursor = 0xffff00, selection = 0x1f4fbf,
    current_line_bg = 0x1c1c1c, gutter_fg = 0xbdbdbd, gutter_active_fg = 0xffff00,
    mode_line_bg = 0xffffff, mode_line_fg = 0x000000, mode_line_border = 0xffffff,
    echo_bg = 0x000000, echo_fg = 0xffffff, echo_error_fg = 0xff6060,
    scrollbar_fg = 0xd0d0d0, match_bg = 0x7a5a00,
  },
  faces = {
    link = { fg = 0x6fd0ff, underline = true },
    warning = { fg = 0xffc400 },
    show_paren_match = { bg = 0x005fd7 },
    show_paren_mismatch = { bg = 0xc00000 },
    wdired_edited = { fg = 0xff6060, inherit = "default" },
    dired_directory = { fg = 0x6fd0ff, inherit = "default" },
    dired_symlink = { fg = 0x00ffff, inherit = "default" },
    dired_broken_symlink = { fg = 0xff6060, inherit = "default" },
    dired_executable = { fg = 0x60ff60, inherit = "default" },
    dired_hidden = { fg = 0xbdbdbd, inherit = "default" },
    dired_marked = { fg = 0xffff00, inherit = "default" },
    dired_flagged = { fg = 0xff6060, inherit = "default" },
    dired_header = { fg = 0xffff00, inherit = "heading" },
    hi_lock_1 = { bg = 0x2f6000 },
    hi_lock_2 = { bg = 0x005a80 },
    hi_lock_3 = { bg = 0x80005a },
    hi_lock_4 = { bg = 0x7a4a00 },
    rectangle = { bg = 0x1f4fbf },
  },
})

vars.define("theme", {
  default = "dark",
  type = "string",
  validate = function(name)
    if registry[name] then return true end
    return nil, "unknown theme"
  end,
  on_change = refresh,
  doc = "Color theme (see load_theme and themes.define).",
})

return M
