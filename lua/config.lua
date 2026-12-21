-- config: user-facing settings. Features add their own keys with defaults.
--
-- Fields
--   font_path      nil = first match of `fc-match monospace`
--   font_px        number
--   keys           "emacs" | "cua" (default "emacs")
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
--                     is not touched, only ui is pushed. Each field is validated: an invalid one
--                     is reset to its default and all problems are reported in one echo error;
--                     the remaining fields still apply.
local core = require "core"
local echo = require "echo"
local vars = require "vars"

local d = core.ui.default_config

local function default_word_char(ch)
  return #ch > 1 or ch:find("^[%w_]$") ~= nil
end

vars.define("font_path", {
  default = nil,
  type = { nullable = "string" },
  doc = "Font file path (nil uses first match of fc-match monospace).",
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

vars.define("keys", {
  default = "emacs",
  type = { enum = { "emacs", "cua" } },
  on_change = function(v)
    local b = package.loaded.bindings
    if b and b.active ~= v then b.apply(v) end
  end,
  doc = "Keybinding scheme ('emacs' or 'cua').",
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
  type = "boolean",
  buffer_local = true,
  doc = "Strip trailing spaces and tabs on save.",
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

for k, v in pairs(d.colors) do
  vars.define("ui.colors." .. k, {
    default = v,
    type = "color",
    doc = "UI color for " .. k .. ".",
  })
end

local function default_font()
  local p = io.popen("fc-match -f '%{file}' monospace 2>/dev/null")
  if not p then return nil end
  local path = p:read("*l")
  p:close()
  return path
end

-- Proxy tables over vars so cub.config.* and cub.config.ui.* stay compatible with 0.2.
local raw_overrides = {}
local bad_extra = {}

local colors_proxy = setmetatable({}, {
  __index = function(_, k)
    local name = "ui.colors." .. tostring(k)
    if vars.info(name) then return vars.get(name) end
    return nil
  end,
  __newindex = function(_, k, v)
    local name = "ui.colors." .. tostring(k)
    if vars.info(name) then
      vars.set_raw(name, v)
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
    if vars.info(name) then return vars.get(name) end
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
    if vars.info(name) then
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

  local vbad = vars.validate_all()
  for i = 1, #vbad do bad[#bad + 1] = vbad[i] end

  if #bad > 0 then echo.error("config: " .. table.concat(bad, "; ") .. " (using defaults)") end
  local b = package.loaded.bindings
  if b and b.active ~= vars.get("keys") then b.apply(vars.get("keys")) end
  if not core.sys.headless() then
    local path = vars.get("font_path") or default_font()
    if not path or path == "" then
      echo.error("font: no monospace font found")
    else
      local ok, err = core.ui.set_font(path, vars.get("font_px"))
      if not ok then echo.error("font: " .. path .. ": " .. tostring(err)) end
    end
  end
  core.ui.set_config(ui_proxy)
  local faces = package.loaded.faces
  if faces and faces.define then
    faces.define("mode_line", { fg = colors_proxy.mode_line_fg, bg = colors_proxy.mode_line_bg },
      "Mode line of the selected window.")
    faces.define("mode_line_inactive", { fg = colors_proxy.gutter_fg, bg = colors_proxy.current_line_bg },
      "Mode line of the other windows.")
    faces.define("default", { fg = colors_proxy.fg, bg = colors_proxy.bg },
      "Plain text colors.")
    faces.define("minibuffer_prompt", { fg = colors_proxy.cursor },
      "Prompt text in front of minibuffer input.")
    faces.define("match", { bg = colors_proxy.match_bg },
      "Search matches other than the current one.")
    faces.define("isearch", { fg = colors_proxy.bg, bg = colors_proxy.cursor },
      "Current incremental search match.")
    faces.define("heading", { fg = colors_proxy.gutter_active_fg, underline = true },
      "Section headings, e.g. in *Help*.")
    faces.define("error", { fg = colors_proxy.echo_error_fg },
      "Error messages.")
    faces.define("code", { bg = colors_proxy.current_line_bg },
      "Inline code and key names in documentation.")
    faces.define("shadow", { fg = colors_proxy.gutter_fg },
      "Dimmed, less important text.")
  end
  local win = package.loaded.window
  if win and win.layout and win.current and win.current() then
    win.layout()
  else
    local v = require("view").current()
    if v then v:invalidate() end -- layout may have changed
  end
end

setmetatable(M, {
  __index = function(_, k)
    if k == "ui" then
      if raw_overrides.ui ~= nil then return raw_overrides.ui end
      return ui_proxy
    end
    if vars.info(k) then return vars.get(k) end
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
    if vars.info(k) then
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
