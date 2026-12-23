-- Theme data checks: index/file agreement, palette completeness, valid colors,
-- known syntax/face names, kind vs background brightness, fg/bg contrast.
local H = dofile("test/lua/helpers.lua")

local index = require "themes.index"

local expected = {
  ["gruber-darker"] = { "gruber-darker" },
  ["doom-one"] = { "doom-one", "doom-one-light" },
  ["catppuccin"] = {
    "catppuccin-latte",
    "catppuccin-frappe",
    "catppuccin-macchiato",
    "catppuccin-mocha",
  },
  ["gruvbox"] = {
    "gruvbox-dark-hard",
    "gruvbox-dark",
    "gruvbox-dark-soft",
    "gruvbox-light-hard",
    "gruvbox-light",
    "gruvbox-light-soft",
  },
}

local required_palette = {
  "bg", "fg", "bg_dim", "bg_line", "bg_selection", "bg_match",
  "fg_dim", "fg_bar", "border", "accent",
  "red", "orange", "yellow", "green", "cyan", "blue", "magenta",
}

local known_syntax = {}
for _, name in ipairs({
  "comment", "doc_comment", "keyword", "string", "escape", "number",
  "constant", "function", "builtin", "type", "variable", "parameter",
  "property", "operator", "punctuation", "module", "attribute", "tag",
  "label",
}) do
  known_syntax[name] = true
end

local known_faces = {}
for _, name in ipairs({
  "mode_line", "mode_line_inactive", "escape", "default", "minibuffer_prompt",
  "match", "isearch", "link", "heading", "error", "warning", "code", "shadow",
  "completions_highlight", "completion_match", "completion_annotation", "completion_key",
  "dired_directory", "dired_symlink", "dired_broken_symlink", "dired_executable",
  "dired_hidden", "dired_marked", "dired_flagged", "dired_header", "dired_details",
  "show_paren_match", "show_paren_mismatch",
  "rectangle", "wdired_edited",
  "hi_lock_1", "hi_lock_2", "hi_lock_3", "hi_lock_4",
}) do
  known_faces[name] = true
end

local function is_color(v)
  return type(v) == "number" and v % 1 == 0 and v >= 0 and v <= 0xFFFFFF
end

local function channel_lum(v)
  local c = v / 255
  if c <= 0.03928 then return c / 12.92 end
  return ((c + 0.055) / 1.055) ^ 2.4
end

local function luminance(color)
  local r = math.floor(color / 0x10000) % 256
  local g = math.floor(color / 0x100) % 256
  local b = color % 256
  return 0.2126 * channel_lum(r) + 0.7152 * channel_lum(g) + 0.0722 * channel_lum(b)
end

local function contrast(a, b)
  local la, lb = luminance(a), luminance(b)
  if la < lb then la, lb = lb, la end
  return (la + 0.05) / (lb + 0.05)
end

local function spec_value(theme_name, field, value, palette)
  if is_color(value) then return value end
  H.ok(type(value) == "string", theme_name .. ": " .. field .. " must be a color or palette name")
  local color = palette[value]
  H.ok(is_color(color), theme_name .. ": " .. field .. " refers to unknown palette name " .. value)
  return color
end

local SPEC_KEYS = { fg = true, bg = true, bold = true, italic = true, underline = true }

local function check_value(theme_name, kind, name, value, palette)
  if is_color(value) then return end
  if type(value) == "string" then
    H.ok(is_color(palette[value]),
      theme_name .. ": " .. kind .. " " .. name .. " refers to unknown palette name " .. value)
    return
  end
  H.ok(type(value) == "table", theme_name .. ": " .. kind .. " " .. name .. " has an invalid value")
  for key, v in pairs(value) do
    H.ok(SPEC_KEYS[key] ~= nil,
      theme_name .. ": " .. kind .. " " .. name .. " has unknown field " .. tostring(key))
    if key == "fg" or key == "bg" then
      spec_value(theme_name, kind .. " " .. name .. "." .. key, v, palette)
    else
      H.ok(type(v) == "boolean",
        theme_name .. ": " .. kind .. " " .. name .. "." .. key .. " must be a boolean")
    end
  end
end

local function check_names(expected_names, actual_names, label)
  local want, got = {}, {}
  for _, name in ipairs(expected_names) do want[name] = true end
  for name in pairs(actual_names) do got[name] = true end
  for name in pairs(want) do
    H.ok(got[name], label .. ": missing theme " .. name)
  end
  for name in pairs(got) do
    H.ok(want[name], label .. ": unexpected theme " .. name)
  end
end

check_names((function()
  local names = {}
  for family in pairs(expected) do names[#names + 1] = family end
  table.sort(names)
  return names
end)(), index, "themes.index")

local low_contrast = {}

for family, expected_names in pairs(expected) do
  local names = index[family]
  H.ok(type(names) == "table", "themes.index missing family " .. family)
  check_names(expected_names, (function()
    local set = {}
    for _, name in ipairs(names) do set[name] = true end
    return set
  end)(), "themes.index " .. family)

  local ok, mod = pcall(require, "themes." .. family)
  H.ok(ok, "cannot load themes." .. family .. ": " .. tostring(mod))
  H.ok(type(mod) == "table", "themes." .. family .. " does not return a table")
  check_names(names, mod, "themes." .. family)

  for _, name in ipairs(names) do
    local theme = mod[name]
    H.ok(type(theme) == "table", name .. ": not a table")
    H.ok(theme.kind == "dark" or theme.kind == "light", name .. ": invalid kind")
    local palette = theme.palette
    H.ok(type(palette) == "table", name .. ": missing palette")
    for _, key in ipairs(required_palette) do
      H.ok(palette[key] ~= nil, name .. ": missing palette." .. key)
    end
    for key, value in pairs(palette) do
      H.ok(is_color(value), name .. ": palette." .. tostring(key) .. " is not a 0xRRGGBB color")
    end

    local lum = luminance(palette.bg)
    if theme.kind == "dark" then
      H.ok(lum < 0.5, name .. ": dark theme has a light bg")
    else
      H.ok(lum > 0.5, name .. ": light theme has a dark bg")
    end
    local ratio = contrast(palette.fg, palette.bg)
    H.ok(ratio >= 4.5, string.format("%s: fg/bg contrast %.2f < 4.5", name, ratio))

    if theme.syntax ~= nil then
      H.ok(type(theme.syntax) == "table", name .. ": syntax must be a table")
      for syntax_name, spec in pairs(theme.syntax) do
        H.ok(known_syntax[syntax_name] ~= nil,
          name .. ": unknown syntax name " .. tostring(syntax_name))
        check_value(name, "syntax", syntax_name, spec, palette)
        local fg
        if type(spec) == "table" then fg = spec.fg else fg = spec end
        if fg ~= nil then
          local fg_color = spec_value(name, "syntax " .. syntax_name, fg, palette)
          local bg_color = palette.bg
          if type(spec) == "table" and spec.bg ~= nil then
            bg_color = spec_value(name, "syntax " .. syntax_name .. ".bg", spec.bg, palette)
          end
          local c = contrast(fg_color, bg_color)
          if c < 3.0 then
            low_contrast[#low_contrast + 1] = {
              theme = name, syntax = syntax_name, contrast = c,
            }
          end
        end
      end
    end

    if theme.faces ~= nil then
      H.ok(type(theme.faces) == "table", name .. ": faces must be a table")
      for face_name, spec in pairs(theme.faces) do
        H.ok(known_faces[face_name] ~= nil,
          name .. ": unknown face name " .. tostring(face_name))
        check_value(name, "face", face_name, spec, palette)
      end
    end
  end
end

table.sort(low_contrast, function(a, b)
  if a.theme ~= b.theme then return a.theme < b.theme end
  return a.syntax < b.syntax
end)
print(string.format("syntax colors below 3.0 contrast: %d", #low_contrast))
for _, row in ipairs(low_contrast) do
  print(string.format("  %s %s %.2f", row.theme, row.syntax, row.contrast))
end
