-- config: user-facing settings. Features add their own keys with defaults.
--
-- Fields
--   font_family    "monospace"  family of the default ("mono") font family, see fonts.lua
--   font_path      nil = the regular font of font_family; else this file
--   font_bold      nil = the family's bold variant (fc-match); else this file
--   font_italic    nil = the family's italic variant (fc-match); else this file
--   fallback_fonts nil = fc-match candidates; else files tried for missing glyphs
--   font_px        number
--   keys           "emacs" | "cua" (default "emacs")
--   ui             table in core.ui.default_config shape (pad, line_numbers, cursor_style,
--                  highlight_current_line, show_scrollbar, tab_width, line_spacing,
--                  gamma_correct, colors = {...})
--   Editing (read by the command modules):
--   indent_width             2       columns per indent level
--   indent_with_tabs         false   indent with '\t' instead of spaces
--   trim_trailing_whitespace false   before_save: strip trailing spaces/tabs on every line,
--                                    or with "changed" on the lines changed (cmd/indent)
--   ensure_final_newline     false   before_save: add a final '\n' if missing
--   word_char(ch) -> bool            ch is one UTF-8 character; default: letters, digits,
--                                    '_' and any non-ASCII character
--   kill_ring_size           60
--   autosave_idle_ms         2000    autosave after this long without edits (0 = off)
--   autosave_keystrokes      300     ... or after this many edits since the last autosave
--   completion_ignored_extensions  { ".o", ".a", ".so", ".elc", ".pyc", "~" }
--                                   file name suffixes shown as low priority in completion
-- API
--   config.apply() -> pushes font and ui settings to core; a main font that fails to load
--                     keeps the previous font and size, and the error shows on the echo
--                     line. Headless: fonts are not touched, only ui is pushed. Each field
--                     is validated: an invalid one is reset to its default and all problems
--                     are reported in one echo error; the remaining fields still apply.
local core = require "core"
local echo = require "echo"
local fonts = require "fonts"
local vars = require "vars"

local d = core.ui.default_config

local function default_word_char(ch)
  return #ch > 1 or ch:find("^[%w_]$") ~= nil
end

vars.define("font_family", {
  default = "monospace",
  type = "string",
  validate = function(v)
    if v == "" then return nil, "must not be empty" end
    return true
  end,
  doc = "Font family of the default font.",
})

vars.define("font_path", {
  default = nil,
  type = { nullable = "string" },
  doc = "Regular font file (nil: the regular font of font_family).",
})

vars.define("font_bold", {
  default = nil,
  type = { nullable = "string" },
  doc = "Bold font file (nil: the family's bold variant, found with fc-match).",
})

vars.define("font_italic", {
  default = nil,
  type = { nullable = "string" },
  doc = "Italic font file (nil: the family's italic variant, found with fc-match).",
})

vars.define("fallback_fonts", {
  default = nil,
  type = { nullable = "table" },
  validate = function(v)
    if v == nil then return true end
    local n = 0
    for _ in pairs(v) do n = n + 1 end
    for i = 1, n do
      if type(v[i]) ~= "string" or v[i] == "" then return nil, "must be a list of font files" end
    end
    return true
  end,
  doc = "Font files tried in order for glyphs a font lacks (nil: fc-match candidates).",
})

vars.define("font_px", {
  default = 20,
  type = { number = { min = 0 } },
  validate = function(v)
    if v <= 0 then return nil, "must be > 0" end
    return true
  end,
  doc = "Font size in pixels.",
})

vars.define("prose_font_family", {
  default = "sans",
  type = "string",
  validate = function(v)
    if v == "" then return nil, "must not be empty" end
    return true
  end,
  doc = "Font family of the prose (variable-pitch) font.",
})

vars.define("variable_pitch", {
  default = false,
  type = "boolean",
  buffer_local = true,
  doc = "Draw the buffer in the proportional prose family (variable_pitch_mode).",
})

vars.define("keys", {
  default = "emacs",
  type = { enum = { "emacs", "cua" } },
  on_change = function(v)
    local b = package.loaded.bindings
    if b and b.active ~= v then b.apply(v) end
  end,
  doc = "Keybinding scheme ('emacs' or 'cua').",
})

vars.define("source_dir", {
  default = nil,
  type = { nullable = "string" },
  doc = "Optional root directory used to resolve built-in Lua source links in *Help*.",
})

vars.define("indent_width", {
  default = 2,
  type = { integer = { min = 1 } },
  buffer_local = true,
  doc = "Columns per indent level.",
})

vars.define("indent_with_tabs", {
  default = false,
  type = "boolean",
  buffer_local = true,
  doc = "Indent with tab characters instead of spaces.",
})

vars.define("trim_trailing_whitespace", {
  default = false,
  type = { enum = { false, true, "changed" } },
  buffer_local = true,
  doc = "Strip trailing spaces and tabs on save: true on every line, \"changed\" on the lines "
    .. "changed since the last commit (without a repository: since the file was opened).",
})

vars.define("ensure_final_newline", {
  default = false,
  type = "boolean",
  buffer_local = true,
  doc = "Ensure files end with a newline on save.",
})

vars.define("word_char", {
  default = default_word_char,
  type = "function",
  buffer_local = true,
  doc = "Predicate function(ch) -> bool identifying word characters.",
})

vars.define("kill_ring_size", {
  default = 60,
  type = { integer = { min = 1 } },
  doc = "Maximum number of entries in the kill ring.",
})

vars.define("autosave_idle_ms", {
  default = 2000,
  type = { integer = { min = 0 } },
  doc = "Autosave delay after last edit in milliseconds (0 disables).",
})

vars.define("autosave_keystrokes", {
  default = 300,
  type = { integer = { min = 0 } },
  doc = "Autosave after this many edits since last autosave (0 disables).",
})

vars.define("completion_ignored_extensions", {
  default = { ".o", ".a", ".so", ".elc", ".pyc", "~" },
  type = "table",
  doc = "File name suffixes shown as low priority in file completion.",
})

vars.define("ui.pad_x", {
  default = d.pad_x,
  type = { integer = { min = 0 } },
  doc = "Horizontal padding in pixels.",
})

vars.define("ui.pad_y", {
  default = d.pad_y,
  type = { integer = { min = 0 } },
  doc = "Vertical padding in pixels.",
})

vars.define("ui.line_numbers", {
  default = d.line_numbers,
  type = { enum = { "none", "absolute", "relative" } },
  doc = "Line number display mode ('none', 'absolute', or 'relative').",
})

vars.define("ui.cursor_style", {
  default = d.cursor_style,
  type = { enum = { "bar", "block" } },
  buffer_local = true,
  doc = "Cursor style ('bar' or 'block').",
})

vars.define("ui.highlight_current_line", {
  default = d.highlight_current_line,
  type = "boolean",
  doc = "Highlight the line containing point.",
})

vars.define("ui.show_scrollbar", {
  default = d.show_scrollbar,
  type = "boolean",
  doc = "Show the scrollbar.",
})

vars.define("ui.tab_width", {
  default = d.tab_width,
  type = { integer = { min = 1 } },
  doc = "Display width of tab characters in columns.",
})

vars.define("ui.line_spacing", {
  default = d.line_spacing,
  type = { integer = { min = 0, max = 1000 } },
  doc = "Extra pixels below every line.",
})

vars.define("ui.gamma_correct", {
  default = d.gamma_correct,
  type = "boolean",
  doc = "Blend glyph edges in linear light.",
})

-- The current theme writes these (with set_raw); any other write is the user's choice, which
-- wins over every theme.
for k, v in pairs(d.colors) do
  vars.define("ui.colors." .. k, {
    default = v,
    type = "color",
    doc = "UI color for " .. k .. ".",
    on_change = function(color) require("themes").user_color(k, color) end,
    on_reset = function() require("themes").user_color(k, nil) end,
  })
end

-- Proxy tables over vars so cub.config.* and cub.config.ui.* stay compatible with 0.2.
local raw_overrides = {}
local bad_extra = {}

local colors_proxy = setmetatable({}, {
  __index = function(_, k)
    local name = "ui.colors." .. tostring(k)
    if vars.exists(name) then return vars.get(name) end
    return nil
  end,
  __newindex = function(_, k, v)
    local name = "ui.colors." .. tostring(k)
    if vars.exists(name) then
      vars.set_raw(name, v)
      require("themes").user_color(k, v)
    else
      bad_extra[#bad_extra + 1] = name .. " = " .. tostring(v) .. " is invalid"
    end
  end,
})

local ui_proxy = setmetatable({}, {
  __index = function(_, k)
    if k == "colors" then
      if raw_overrides.colors ~= nil then return raw_overrides.colors end
      return colors_proxy
    end
    local name = "ui." .. tostring(k)
    if vars.exists(name) then return vars.get(name) end
    return nil
  end,
  __newindex = function(_, k, v)
    if k == "colors" then
      if type(v) == "table" then
        raw_overrides.colors = nil
        for ck, cv in pairs(v) do colors_proxy[ck] = cv end
      else
        raw_overrides.colors = v
      end
      return
    end
    local name = "ui." .. tostring(k)
    if vars.exists(name) then
      vars.set_raw(name, v)
    end
  end,
})

local M = {}

function M.apply()
  local bad = {}
  if raw_overrides.ui ~= nil then
    bad[#bad + 1] = "ui = " .. tostring(raw_overrides.ui) .. " is invalid"
    raw_overrides.ui = nil
  end
  if raw_overrides.colors ~= nil then
    bad[#bad + 1] = "ui.colors = " .. tostring(raw_overrides.colors) .. " is invalid"
    raw_overrides.colors = nil
  end
  for i = 1, #bad_extra do
    bad[#bad + 1] = bad_extra[i]
  end
  bad_extra = {}

  local themes = require "themes"
  local missing = themes.missing(vars.get("theme"))
  if missing then
    bad[#bad + 1] = missing
    vars.set_raw("theme", "dark")
  end

  local vbad = vars.validate_all()
  for i = 1, #vbad do bad[#bad + 1] = vbad[i] end

  if #bad > 0 then echo.error("config: " .. table.concat(bad, "; ") .. " (using defaults)") end
  local b = package.loaded.bindings
  if b and b.active ~= vars.get("keys") then b.apply(vars.get("keys")) end
  local font_ok, font_err = true, nil
  if not core.sys.headless() then
    local ok, problems = fonts.apply()
    if ok then
      core.ui.set_font_size(vars.get("font_px"))
    else
      font_ok, font_err = false, problems
    end
    if problems then echo.error("font: " .. problems) end
  else
    core.ui.set_font_size(vars.get("font_px")) -- the size in pixels follows display_scale
  end
  themes.apply(ui_proxy) -- pushes the ui settings and builds the faces
  local win = package.loaded.window
  if win and win.layout and win.current and win.current() then
    win.layout()
  else
    local v = require("view").current()
    if v then v:invalidate() end -- layout may have changed
  end
  return font_ok, font_err
end

setmetatable(M, {
  __index = function(_, k)
    if k == "ui" then
      if raw_overrides.ui ~= nil then return raw_overrides.ui end
      return ui_proxy
    end
    if vars.exists(k) then return vars.get(k) end
    return nil
  end,
  __newindex = function(t, k, v)
    if k == "ui" then
      if type(v) == "table" then
        raw_overrides.ui = nil
        for uk, uv in pairs(v) do ui_proxy[uk] = uv end
      else
        raw_overrides.ui = v
      end
      return
    end
    if k == "theme" and require("themes").applied() then
      local ok, err = vars.set(k, v)
      if not ok then echo.error(err) end
    elseif vars.exists(k) then
      vars.set_raw(k, v)
      if k == "keys" and (v == "emacs" or v == "cua") then
        local b = package.loaded.bindings
        if b and b.active ~= v then b.apply(v) end
      end
    else
      rawset(t, k, v)
    end
  end,
})

return M
