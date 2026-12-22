-- themes: color themes.
--
-- A theme is a table { kind, palette, syntax, faces, colors, base }, all optional; the
-- format is described in lua/themes/index.lua. `base` names a theme to start from: its
-- entries are kept unless this one names them too. A theme with neither base nor palette
-- starts from "dark". What a theme still leaves out is derived from its palette.
--
-- A name is looked up in this order: themes.define, the user's theme files
-- (~/.config/cub/themes/*.lua, or theme_dir/*.lua), the built-in families. A theme whose
-- base is its own name starts from the next one. The user files are all run at the first
-- lookup, and again on themes.reload() (load_theme, reload_init, saving one of them).
--
-- API (cub.themes)
--   themes.define(name, theme)   defines or replaces a theme
--   themes.list() -> names       sorted
--   themes.get(name?) -> { kind, palette, colors, syntax, faces } | nil, message
--                                the theme resolved: every color and face it gives (default:
--                                the current one)
--   themes.current() -> name
--   themes.reload()              reruns the user's theme files and reapplies the theme
-- Variables: theme (default "dark"), applied at once when set; theme_dir.
-- Hook theme_changed(name): after the look changed (startup, another theme, a new definition).
--
-- Precedence, lowest first: the face defaults (lua/faces.lua), what is derived from the
-- palette, the theme's syntax, faces and colors, what the user set (faces.define and
-- ui.colors.*). A color a theme states is used as written; only derived text colors are
-- moved until they read at 3:1.
--
-- For cub's own modules, not on cub.themes: themes.apply(ui) writes the theme's colors to
-- ui.colors.*, pushes `ui` to the core and sets the faces; themes.user_color(key, value)
-- records a color the user chose, which wins over every theme (nil gives it back);
-- themes.applied() is true once apply ran; themes.check() lists the faces that read below
-- 3:1; themes.missing(name) explains an unknown name.
local core = require "core"
local echo = require "echo"
local faces = require "faces"
local fonts = require "fonts"
local hooks = require "hooks"
local vars = require "vars"

local M = {}

local builtin = {} -- name -> { theme, file }: cub's own themes and the families

---------------------------------------------------------------------------
-- Colors
---------------------------------------------------------------------------

local function channels(c)
  return math.floor(c / 65536), math.floor(c / 256) % 256, c % 256
end

local function linear(v)
  v = v / 255
  return v <= 0.03928 and v / 12.92 or ((v + 0.055) / 1.055) ^ 2.4
end

local function luminance(c)
  local r, g, b = channels(c)
  return 0.2126 * linear(r) + 0.7152 * linear(g) + 0.0722 * linear(b)
end

local function contrast(a, b)
  local x, y = luminance(a), luminance(b)
  if x < y then x, y = y, x end
  return (x + 0.05) / (y + 0.05)
end

-- `a` moved the fraction t of the way to `b`.
local function mix(a, b, t)
  local ar, ag, ab = channels(a)
  local br, bg, bb = channels(b)
  local function at(x, y) return math.floor(x + (y - x) * t + 0.5) end
  return at(ar, br) * 65536 + at(ag, bg) * 256 + at(ab, bb)
end

local TEXT_CONTRAST = 3.0
local DIM_CONTRAST = 2.4 -- dimmed text that is still read, as opposed to line numbers

-- `color` as text on `bg`: moved toward `toward`, then black or white, until it reads.
local function readable(color, bg, toward, least)
  least = least or TEXT_CONTRAST
  for _, target in ipairs { toward, luminance(bg) > 0.18 and 0 or 0xffffff } do
    for step = 0, 10 do
      local c = mix(color, target, step / 10)
      if contrast(c, bg) >= least then return c end
    end
  end
  return color
end

-- A background tinted with `color` on which `fg` stays easy to read.
local function tint(color, bg, fg)
  for step = 9, 2, -1 do
    local c = mix(bg, color, step / 20)
    if contrast(fg, c) >= 4.5 then return c end
  end
  return mix(bg, color, 0.1)
end

-- `color` as a background behind `fg`: moved toward `bg` until `fg` reads on it.
local function behind(color, bg, fg)
  for step = 0, 10 do
    local c = mix(color, bg, step / 10)
    if contrast(fg, c) >= TEXT_CONTRAST then return c end
  end
  return bg
end

---------------------------------------------------------------------------
-- Derivation
---------------------------------------------------------------------------

local STANDARD = {
  "bg", "fg", "bg_dim", "bg_line", "bg_selection", "bg_match", "fg_dim", "fg_bar", "border",
  "accent", "red", "orange", "yellow", "green", "cyan", "blue", "magenta",
}

-- Fills the standard names a palette leaves out.
local function complete(p, kind)
  local like = builtin[kind].theme.palette
  for _, key in ipairs { "bg", "fg", "red", "yellow", "green", "cyan", "blue", "magenta" } do
    p[key] = p[key] or like[key]
  end
  p.orange = p.orange or mix(p.red, p.yellow, 0.5)
  p.accent = p.accent or p.yellow
  p.bg_dim = p.bg_dim or mix(p.bg, p.fg, 0.07)
  p.bg_line = p.bg_line or mix(p.bg, p.fg, 0.05)
  p.bg_selection = p.bg_selection or mix(p.bg, p.blue, 0.3)
  p.bg_match = p.bg_match or mix(p.bg, p.yellow, 0.3)
  p.fg_dim = p.fg_dim or mix(p.fg, p.bg, 0.45)
  p.fg_bar = p.fg_bar or p.fg
  p.border = p.border or mix(p.bg, p.fg, 0.2)
end

local function derive_colors(p)
  local c = {
    bg = p.bg, fg = p.fg,
    cursor = readable(p.accent, p.bg, p.fg),
    selection = behind(p.bg_selection, p.bg, p.fg),
    current_line_bg = behind(p.bg_line, p.bg, p.fg),
    gutter_fg = p.fg_dim,
    gutter_active_fg = readable(p.accent, p.bg, p.fg),
    mode_line_bg = p.bg_dim,
    mode_line_fg = readable(p.fg_bar, p.bg_dim, p.fg),
    mode_line_border = p.border,
    echo_bg = p.bg_dim,
    echo_fg = readable(p.fg_bar, p.bg_dim, p.fg),
    scrollbar_fg = p.border,
    match_bg = behind(p.bg_match, p.bg, p.fg),
  }
  c.echo_error_fg = readable(p.red, c.echo_bg, p.fg)
  return c
end

-- Every face from the final colors `c` and the palette `p`.
local function derive_faces(c, p)
  local function text(color) return readable(color, c.bg, c.fg) end
  local function on_default(color) return { fg = color, inherit = "default" } end
  local dim = readable(c.gutter_fg, c.bg, c.fg, DIM_CONTRAST)
  local function tinted(color) return { bg = tint(color, c.bg, c.fg) } end
  local red, blue, cyan, green = text(p.red), text(p.blue), text(p.cyan), text(p.green)
  local yellow, orange, magenta = text(p.yellow), text(p.orange), text(p.magenta)
  return {
    mode_line = { fg = c.mode_line_fg, bg = c.mode_line_bg },
    mode_line_inactive = { fg = c.gutter_fg, bg = c.current_line_bg },
    escape = { fg = cyan },
    default = { fg = c.fg, bg = c.bg },
    minibuffer_prompt = { fg = c.cursor },
    match = { bg = c.match_bg },
    isearch = { fg = c.bg, bg = c.cursor },
    link = { fg = blue, underline = true },
    heading = { fg = c.gutter_active_fg, underline = true, bold = true },
    error = { fg = c.echo_error_fg },
    warning = { fg = yellow },
    code = { bg = c.current_line_bg },
    shadow = { fg = dim },
    completions_highlight = { bg = c.match_bg },
    rectangle = { bg = c.selection },
    header_line = { inherit = "mode_line", extend = true },
    tab_bar = { inherit = "mode_line_inactive", extend = true },
    tab_bar_tab = { inherit = "default", bold = true },
    hi_lock_1 = tinted(p.green),
    hi_lock_2 = tinted(p.cyan),
    hi_lock_3 = tinted(p.magenta),
    hi_lock_4 = tinted(p.orange),
    show_paren_match = tinted(p.blue),
    show_paren_mismatch = tinted(p.red),
    wdired_edited = on_default(red),
    dired_directory = on_default(blue),
    dired_symlink = on_default(cyan),
    dired_broken_symlink = on_default(red),
    dired_executable = on_default(green),
    dired_hidden = on_default(dim),
    dired_marked = on_default(c.cursor),
    dired_flagged = on_default(red),
    dired_header = { fg = c.gutter_active_fg, inherit = "heading" },
    dired_details = { inherit = "shadow" },

    syntax_comment = { fg = readable(p.fg_dim, c.bg, c.fg), italic = true },
    syntax_doc_comment = { fg = text(mix(p.fg_dim, p.green, 0.5)), italic = true },
    syntax_keyword = { fg = magenta },
    syntax_string = { fg = green },
    syntax_escape = { fg = cyan },
    syntax_number = { fg = orange },
    syntax_constant = { fg = orange },
    syntax_function = { fg = blue },
    syntax_builtin = { fg = cyan },
    syntax_type = { fg = yellow },
    syntax_variable = { fg = c.fg },
    syntax_parameter = { fg = text(mix(c.fg, p.orange, 0.4)) },
    syntax_property = { fg = text(mix(c.fg, p.blue, 0.4)) },
    syntax_operator = { fg = text(p.fg_bar) },
    syntax_punctuation = { fg = text(mix(c.fg, c.bg, 0.2)) },
    syntax_module = { fg = yellow },
    syntax_attribute = { fg = orange },
    syntax_tag = { fg = red },
    syntax_label = { fg = c.cursor },
  }
end

---------------------------------------------------------------------------
-- Names and messages
---------------------------------------------------------------------------

local function sorted_keys(t)
  local keys = {}
  for k in pairs(t) do keys[#keys + 1] = k end
  table.sort(keys, function(a, b) return tostring(a) < tostring(b) end)
  return keys
end

local function distance(a, b)
  local prev, cur = {}, {}
  for j = 0, #b do prev[j] = j end
  for i = 1, #a do
    cur[0] = i
    for j = 1, #b do
      local swap = a:byte(i) == b:byte(j) and 0 or 1
      cur[j] = math.min(prev[j] + 1, cur[j - 1] + 1, prev[j - 1] + swap)
    end
    prev, cur = cur, prev
  end
  return prev[#b]
end

-- The candidate a typo of which `name` is likely to be, or nil.
local function closest(name, candidates)
  name = tostring(name)
  local best
  local limit = math.min(math.max(2, math.floor(#name / 3)), #name - 1) + 1
  for _, candidate in ipairs(candidates) do
    local d = distance(name, candidate)
    if d < limit then best, limit = candidate, d end
  end
  return best
end

local function did_you_mean(name, candidates)
  local best = closest(name, candidates)
  return best and ('; did you mean "' .. best .. '"?') or ""
end

local function show(value)
  if type(value) == "string" then return '"' .. value .. '"' end
  if type(value) == "number" then return tostring(value) end
  return "a " .. type(value)
end

local function is_color(v)
  return type(v) == "number" and v % 1 == 0 and v >= 0 and v <= 0xFFFFFF
end

---------------------------------------------------------------------------
-- Sources
---------------------------------------------------------------------------

local defined = {}   -- name -> { theme, file }, from themes.define
local user = {}      -- name -> { theme, file }, from the user's theme files
local user_files     -- path -> the table it returned; nil before the first lookup
local resolved = {}  -- name -> resolved theme
local applied = nil  -- the resolved theme last applied

local function add_family(into, family, file)
  for _, name in ipairs(sorted_keys(family)) do
    local theme = family[name]
    if type(name) == "string" and type(theme) == "table" then
      into[name] = { theme = theme, file = file }
    else
      echo.error(file .. ": " .. tostring(name) .. ": expected name = { theme }")
    end
  end
end

local function theme_dir()
  local dir = vars.get("theme_dir")
  if dir then return require("buffer").normalize_path(dir) end
  if core.sys.headless() then return nil end
  local home = os.getenv("HOME")
  return home and home .. "/.config/cub/themes"
end

local THEME_KEYS = { "base", "kind", "palette", "syntax", "faces", "colors" }

-- The family a user file returns, or nil after echoing what is wrong with it.
local function run_file(path)
  local function fail(message)
    -- Lua shortens long paths in its messages.
    local line, rest = message:match(":(%d+): (.*)")
    echo.error(line and (path .. ":" .. line .. ": " .. rest) or (path .. ": " .. message))
    return nil
  end
  local chunk, load_err = loadfile(path)
  if not chunk then return fail(load_err) end
  local ok, family = pcall(chunk)
  if not ok then return fail(tostring(family)) end
  if type(family) ~= "table" then
    return fail("must return a table of themes: return { [\"name\"] = { palette = ... } }")
  end
  for _, key in ipairs(THEME_KEYS) do
    if family[key] ~= nil and (key ~= "base" or type(family[key]) == "string") then
      return fail('returns one theme; wrap it in its name: return { ["name"] = { ... } }')
    end
  end
  return family
end

-- Runs every user theme file. A file that fails keeps what it defined before.
local function read_user_files()
  local old, dir = user_files or {}, theme_dir()
  user_files, user, resolved = {}, {}, {}
  if not dir then return end
  local names, err = core.file.list(dir)
  if not names then
    if err ~= "not_found" then echo.error("Cannot list " .. dir .. ": " .. tostring(err)) end
    return
  end
  table.sort(names)
  for _, name in ipairs(names) do
    if name:match("%.lua$") then
      local path = dir .. "/" .. name
      local family = run_file(path) or old[path]
      if family then
        user_files[path] = family
        add_family(user, family, path)
      end
    end
  end
end

local function ensure_user_files()
  if not user_files then read_user_files() end
end

local function index_family(name)
  for family, names in pairs(require "themes.index") do
    for _, n in ipairs(names) do
      if n == name then return family end
    end
  end
end

local function builtin_entry(name)
  local family = not builtin[name] and index_family(name)
  if family then
    local ok, themes = pcall(require, "themes." .. family)
    if not ok then
      echo.error("theme family " .. family .. ": " .. tostring(themes))
      return nil
    end
    add_family(builtin, themes, "lua/themes/" .. family .. ".lua")
  end
  return builtin[name]
end

-- The definitions of `name`, the one in force first.
local function entries(name)
  ensure_user_files()
  local out = {}
  for _, entry in ipairs { defined[name] or false, user[name] or false, builtin_entry(name) or false } do
    if entry then out[#out + 1] = entry end
  end
  return out
end

function M.list()
  ensure_user_files()
  local set = {}
  for _, source in ipairs { defined, user, builtin } do
    for name in pairs(source) do set[name] = true end
  end
  for _, names in pairs(require "themes.index") do
    for _, name in ipairs(names) do set[name] = true end
  end
  return sorted_keys(set)
end

function M.missing(name)
  if type(name) == "string" then
    ensure_user_files()
    if defined[name] or user[name] or builtin[name] or index_family(name) then return nil end
    return "unknown theme " .. show(name) .. did_you_mean(name, M.list())
  end
  return "theme must be a name, not " .. show(name)
end

---------------------------------------------------------------------------
-- Resolution
---------------------------------------------------------------------------

-- The definition of `name` at `level` over what it is based on; every entry remembers where
-- it was written. nil when there is none.
local function collect(name, level, seen, problems)
  local entry = entries(name)[level]
  if not entry then return nil end
  local where = entry.line and (entry.file .. ":" .. entry.line) or entry.file
  local at = where .. ': theme "' .. name .. '": '
  seen[name .. level] = true
  local theme = entry.theme
  for _, key in ipairs(sorted_keys(theme)) do
    local known = false
    for _, k in ipairs(THEME_KEYS) do known = known or k == key end
    if not known then
      problems[#problems + 1] = at .. "unknown key " .. show(key) .. did_you_mean(key, THEME_KEYS)
    end
  end

  local base = theme.base
  if base == nil and theme.palette == nil then base = "dark" end
  local out
  if base ~= nil then
    local base_level = base == name and level + 1 or 1
    if type(base) ~= "string" then
      problems[#problems + 1] = at .. "base: expected a theme name, got " .. show(base)
    elseif seen[base .. base_level] then
      problems[#problems + 1] = at .. "base: " .. show(base) .. " is based on this theme"
    else
      out = collect(base, base_level, seen, problems)
      if not out then
        problems[#problems + 1] = at .. "base: unknown theme " .. show(base)
          .. did_you_mean(base, M.list())
      end
    end
  end
  out = out or { palette = {}, syntax = {}, faces = {}, colors = {}, names = {} }
  out.file, out.line, out.names[name] = entry.file, entry.line, true

  if theme.kind ~= nil then
    if theme.kind == "dark" or theme.kind == "light" then
      out.kind = theme.kind
    else
      problems[#problems + 1] = at .. 'kind: expected "dark" or "light", got ' .. show(theme.kind)
    end
  end
  for _, section in ipairs { "palette", "syntax", "faces", "colors" } do
    local value = theme[section]
    if type(value) == "table" then
      for key, v in pairs(value) do out[section][key] = { value = v, at = at .. section .. "." .. tostring(key) } end
    elseif value ~= nil then
      problems[#problems + 1] = at .. section .. ": expected a table, got " .. show(value)
    end
  end
  return out
end

-- A palette name or 0xRRGGBB -> 0xRRGGBB, or nil and what was wrong.
local function color(value, palette)
  if is_color(value) then return value end
  if type(value) == "string" then
    if palette[value] then return palette[value] end
    local hex = value:match("^#(%x%x%x%x%x%x)$")
    if hex then return nil, "expected 0xRRGGBB or a palette name, write 0x" .. hex end
    return nil, "unknown palette name " .. show(value) .. did_you_mean(value, sorted_keys(palette))
  end
  return nil, "expected 0xRRGGBB or a palette name, got " .. show(value)
end

local ATTRIBUTES = {
  fg = "color", bg = "color", ul_color = "color", underline = "underline", inverse = "boolean",
  extend = "boolean", bold = "boolean", italic = "boolean", family = "family", inherit = "face",
}

-- A syntax or face value as a faces.define spec; a bad attribute is left out.
local function face_spec(entry, palette, known, problems)
  local value = entry.value
  if type(value) ~= "table" then
    local c, message = color(value, palette)
    if c then return { fg = c } end
    problems[#problems + 1] = entry.at .. ": " .. message
    return nil
  end
  local spec = {}
  for _, key in ipairs(sorted_keys(value)) do
    local v, kind, message = value[key], ATTRIBUTES[key], nil
    if kind == nil then
      message = "unknown attribute " .. show(key) .. did_you_mean(key, sorted_keys(ATTRIBUTES))
    elseif kind == "color" then
      spec[key], message = color(v, palette)
    elseif kind == "underline" then
      if type(v) == "boolean" or v == "wavy" then spec[key] = v
      else message = 'expected true, false or "wavy", got ' .. show(v) end
    elseif kind == "boolean" then
      if type(v) == "boolean" then spec[key] = v
      else message = "expected true or false, got " .. show(v) end
    elseif kind == "family" then
      if type(v) == "string" and fonts.id(v) then spec[key] = v
      else message = "expected a font family, got " .. show(v) end
    elseif known[v] then
      spec[key] = v
    else
      message = "unknown face " .. show(v) .. did_you_mean(v, sorted_keys(known))
    end
    if message then problems[#problems + 1] = entry.at .. "." .. tostring(key) .. ": " .. message end
  end
  return spec
end

local function resolve(name)
  if resolved[name] then return resolved[name] end
  local problems = {}
  local theme = collect(name, 1, {}, problems)
  if not theme then return nil end

  local palette = {}
  for _, key in ipairs(sorted_keys(theme.palette)) do
    local entry = theme.palette[key]
    if is_color(entry.value) then
      palette[key] = entry.value
    else
      local hex = type(entry.value) == "string" and entry.value:match("^#(%x%x%x%x%x%x)$")
      problems[#problems + 1] = entry.at .. ": expected a color 0xRRGGBB, "
        .. (hex and ("write 0x" .. hex) or ("got " .. show(entry.value)))
    end
  end
  -- A name close to a standard one that is missing is taken for a typo.
  for _, key in ipairs(sorted_keys(palette)) do
    local meant = closest(key, STANDARD)
    if meant and meant ~= key and not theme.palette[meant] and distance(key, meant) <= 1 then
      problems[#problems + 1] = theme.palette[key].at .. ": unknown palette name "
        .. show(key) .. '; did you mean "' .. meant .. '"?'
    end
  end
  local kind = theme.kind
    or ((palette.bg and luminance(palette.bg) > 0.18) and "light" or "dark")
  complete(palette, kind)

  local colors = derive_colors(palette)
  local stated = {} -- color keys the theme gives itself
  for _, key in ipairs(sorted_keys(theme.colors)) do
    local entry = theme.colors[key]
    if colors[key] == nil then
      problems[#problems + 1] = entry.at .. ": unknown color " .. show(key)
        .. did_you_mean(key, sorted_keys(colors))
    else
      local c, message = color(entry.value, palette)
      if c then
        colors[key], stated[key] = c, true
      else
        problems[#problems + 1] = entry.at .. ": " .. message
      end
    end
  end

  local derived = derive_faces(colors, palette)
  local known = {}
  for _, face in ipairs(faces.list()) do known[face.name] = true end
  for face in pairs(derived) do known[face] = true end
  local own = {} -- face -> what the theme says about it
  local syntax_names = {}
  for face in pairs(derived) do
    local syntax = face:match("^syntax_(.*)")
    if syntax then syntax_names[#syntax_names + 1] = syntax end
  end
  table.sort(syntax_names)
  local function add(face, entry)
    local spec = face_spec(entry, palette, known, problems)
    if not spec then return end
    local merged = own[face] or {}
    for k, v in pairs(spec) do merged[k] = v end
    own[face] = merged
  end
  for _, key in ipairs(sorted_keys(theme.syntax)) do
    local entry = theme.syntax[key]
    if derived["syntax_" .. tostring(key)] then
      add("syntax_" .. key, entry)
    else
      problems[#problems + 1] = entry.at .. ": unknown syntax name " .. show(key)
        .. did_you_mean(key, syntax_names)
    end
  end
  for _, key in ipairs(sorted_keys(theme.faces)) do
    local entry = theme.faces[key]
    if known[key] then
      add(key, entry)
    else
      problems[#problems + 1] = entry.at .. ": unknown face " .. show(key)
        .. did_you_mean(key, sorted_keys(known))
    end
  end

  local out = {
    kind = kind, palette = palette, colors = colors, own = own, stated = stated,
    names = theme.names, file = theme.file, line = theme.line, problems = problems,
  }
  resolved[name] = out
  return out
end

-- Echoes what is wrong with a theme; the first problem stays on the echo line.
local function report(theme)
  local problems = theme.problems
  for i = #problems, 2, -1 do echo.error(problems[i]) end
  if problems[1] then
    local more = #problems > 1 and (" (" .. (#problems - 1) .. " more in *Messages*)") or ""
    echo.error(problems[1] .. more)
  end
end

-- Faces meant to be dim: low contrast is their point.
local DIM = {
  shadow = true, mode_line_inactive = true, dired_hidden = true, dired_details = true,
  syntax_comment = true, syntax_doc_comment = true,
}

-- The face attributes that show a ui color.
local SHOWS = {
  fg = { default = "fg" },
  bg = { default = "bg", isearch = "fg" },
  cursor = { isearch = "bg", minibuffer_prompt = "fg" },
  selection = { rectangle = "bg" },
  current_line_bg = { code = "bg", mode_line_inactive = "bg" },
  gutter_fg = { shadow = "fg", mode_line_inactive = "fg" },
  gutter_active_fg = { heading = "fg" },
  mode_line_fg = { mode_line = "fg" },
  mode_line_bg = { mode_line = "bg" },
  echo_error_fg = { error = "fg" },
  match_bg = { match = "bg", completions_highlight = "bg" },
}

-- The faces whose foreground the theme states, itself or through a color.
local function stated_text(theme)
  local out = {}
  for face, own in pairs(theme.own) do out[face] = own.fg ~= nil or nil end
  for key in pairs(theme.stated) do
    for face, attr in pairs(SHOWS[key] or {}) do
      if attr == "fg" then out[face] = true end
    end
  end
  return out
end

local function attribute(specs, spec, key)
  local depth = 0
  while spec and depth < 16 do
    if spec[key] ~= nil then return spec[key] end
    spec, depth = specs[spec.inherit], depth + 1
  end
end

-- A derived foreground may not read on the background its face has: one the theme states, or
-- one inherited from a face that is dim. A foreground the theme states is left as written.
local function keep_readable(specs, theme, colors)
  local stated = stated_text(theme)
  for face, spec in pairs(specs) do
    if not stated[face] and not DIM[face] and not spec.inverse then
      local fg = attribute(specs, spec, "fg") or colors.fg
      local good = readable(fg, attribute(specs, spec, "bg") or colors.bg, colors.fg)
      if good ~= fg then spec.fg = good end
    end
  end
end

-- Every face of `theme` over the colors in effect, `own_colors` the ones the user chose.
local function face_specs(theme, colors, own_colors)
  local specs = derive_faces(colors, theme.palette)
  for face, own in pairs(theme.own) do
    local spec = specs[face] or {}
    for k, v in pairs(own) do spec[k] = v end
    specs[face] = spec
  end
  keep_readable(specs, theme, colors)
  for key, value in pairs(own_colors) do
    for face, attr in pairs(SHOWS[key] or {}) do specs[face][attr] = value end
  end
  return specs
end

local function copy(t)
  local out = {}
  for k, v in pairs(t) do out[k] = type(v) == "table" and copy(v) or v end
  return out
end

function M.current() return vars.get("theme") end

function M.get(name)
  name = name or M.current()
  local theme = resolve(name)
  if not theme then return nil, M.missing(name) end
  report(theme)
  local syntax, rest = {}, {}
  for face, spec in pairs(face_specs(theme, theme.colors, {})) do
    local key = face:match("^syntax_(.*)")
    if key then syntax[key] = spec else rest[face] = spec end
  end
  return {
    kind = theme.kind, palette = copy(theme.palette), colors = copy(theme.colors),
    syntax = syntax, faces = rest,
  }
end

---------------------------------------------------------------------------
-- Applying
---------------------------------------------------------------------------

local chosen = {} -- color key -> the value the user set

function M.applied() return applied ~= nil end

function M.apply(ui)
  local name = M.current()
  local theme = resolve(name) or resolve("dark")
  local colors = {}
  for key, value in pairs(theme.colors) do
    colors[key] = chosen[key] or value
    vars.set_raw("ui.colors." .. key, colors[key])
  end
  core.ui.set_config(ui)
  faces.set_theme(name, face_specs(theme, colors, chosen), theme.file, theme.line)
  local changed = applied ~= theme
  applied = theme
  report(theme)
  if changed then hooks.run("theme_changed", name) end
end

local function refresh()
  if not applied then return end -- config.apply does it at startup
  M.apply(require("config").ui) -- config requires this module
  core.ui.redraw()
end

function M.user_color(key, value)
  if value ~= nil and not is_color(value) then return end -- config.apply reports it
  chosen[key] = value
  refresh()
end

-- The faces as drawn that read below 3:1, worst first: { face, ratio, fg, bg, stated },
-- stated when the text color is one the theme or the user gave. Dim faces are not listed.
function M.check()
  local stated = stated_text(applied)
  local specs = {}
  for _, face in ipairs(faces.list()) do specs[face.name] = face.spec end
  local default = specs.default
  local low = {}
  for name, spec in pairs(specs) do
    if not DIM[name] then
      local fg = attribute(specs, spec, "fg") or default.fg
      local bg = attribute(specs, spec, "bg") or default.bg
      local ratio = contrast(fg, bg)
      if ratio < TEXT_CONTRAST then
        low[#low + 1] = {
          face = name, ratio = ratio, fg = fg, bg = bg,
          stated = stated[name] or faces.get(name).theme == nil,
        }
      end
    end
  end
  table.sort(low, function(a, b)
    if a.ratio ~= b.ratio then return a.ratio < b.ratio end
    return a.face < b.face
  end)
  return low
end

function M.define(name, theme)
  if type(name) ~= "string" or name == "" then
    error("themes.define: name must be a non-empty string", 2)
  end
  if type(theme) ~= "table" then error("themes.define " .. name .. ": expected a theme table", 2) end
  local info = debug.getinfo(2, "Sl")
  -- Like faces.define: a call from cub's own modules defines a default, which the user's
  -- files and init.lua override.
  local into = info.source:sub(1, 5) == "@lua/" and builtin or defined
  into[name] = { theme = theme, file = info.source:gsub("^@", ""), line = info.currentline }
  resolved = {}
  if applied and applied.names[name] or M.current() == name then refresh() end
end

function M.reload()
  read_user_files()
  refresh()
end

-- A saved theme file is reread once the command that saved it is done, so that its errors are
-- not covered by "Saved".
local saved = false

hooks.add("after_save", function(buf)
  local dir = theme_dir()
  if not dir or not buf.path then return end
  if buf.path:sub(1, #dir + 1) == dir .. "/" and buf.path:match("%.lua$") then
    saved = true
    return
  end
  for path in pairs(user_files or {}) do -- reached through a symlink
    if require("buffer").find_by_path(path) == buf then saved = true end
  end
end)

hooks.add("post_command", function()
  if not saved then return end
  saved = false
  M.reload()
end)

---------------------------------------------------------------------------
-- The built-in themes
---------------------------------------------------------------------------

M.define("dark", {
  kind = "dark",
  palette = {
    bg = 0x1e1e24, fg = 0xf0f0f5, bg_dim = 0x2a2a34, bg_line = 0x26262e,
    bg_selection = 0x3e4a66, bg_match = 0x54482c, fg_dim = 0x626476, fg_bar = 0xd7dae4,
    border = 0x3a3c4a, accent = 0xebbe64, red = 0xe67878, orange = 0xd19a66,
    yellow = 0xe6b450, green = 0x98c379, cyan = 0x56b6c2, blue = 0x78aae6,
    magenta = 0xc678dd,
    cream = 0xdcd2b4, ash = 0xb9bcc8, iron = 0x4e5264, olive = 0x3a4a1f, navy = 0x1f3a4a,
    plum = 0x4a1f3a, umber = 0x4a3a1f, slate = 0x45607a, maroon = 0x8c3636,
  },
  colors = { gutter_active_fg = "cream", echo_bg = "bg", echo_fg = "ash", scrollbar_fg = "iron" },
  faces = {
    hi_lock_1 = { bg = "olive" }, hi_lock_2 = { bg = "navy" },
    hi_lock_3 = { bg = "plum" }, hi_lock_4 = { bg = "umber" },
    show_paren_match = { bg = "slate" }, show_paren_mismatch = { bg = "maroon" },
  },
})

M.define("light", {
  kind = "light",
  palette = {
    bg = 0xfbfbf8, fg = 0x22242c, bg_dim = 0xdadbe3, bg_line = 0xefefea,
    bg_selection = 0xc6d6f5, bg_match = 0xf5e2a0, fg_dim = 0x83858f, fg_bar = 0x1c1e26,
    border = 0xb4b6c4, accent = 0x8a5a00, red = 0xb3261e, orange = 0x9a4a00,
    yellow = 0x8a5a00, green = 0x376f1c, cyan = 0x0b7280, blue = 0x1d5cbf,
    magenta = 0x8a2da5,
    umber = 0x5a4a14, ash = 0x44475a, lime = 0xd3e8b0, sky = 0xb9dff0, rose = 0xf3c6e0,
    sand = 0xf6d9a6, ice = 0xb6d3f2, pink = 0xf2b4b4,
  },
  colors = { gutter_active_fg = "umber", echo_bg = "bg", echo_fg = "ash" },
  faces = {
    hi_lock_1 = { bg = "lime" }, hi_lock_2 = { bg = "sky" },
    hi_lock_3 = { bg = "rose" }, hi_lock_4 = { bg = "sand" },
    show_paren_match = { bg = "ice" }, show_paren_mismatch = { bg = "pink" },
  },
})

M.define("high-contrast", {
  kind = "dark",
  palette = {
    bg = 0x000000, fg = 0xffffff, bg_dim = 0x262626, bg_line = 0x1c1c1c,
    bg_selection = 0x1f4fbf, bg_match = 0x7a5a00, fg_dim = 0xbdbdbd, fg_bar = 0xffffff,
    border = 0xd0d0d0, accent = 0xffff00, red = 0xff6060, orange = 0xffa040,
    yellow = 0xffc400, green = 0x60ff60, cyan = 0x00ffff, blue = 0x6fd0ff,
    magenta = 0xff80ff,
    moss = 0x2f6000, petrol = 0x005a80, wine = 0x80005a, bronze = 0x7a4a00,
    cobalt = 0x005fd7, crimson = 0xc00000,
  },
  colors = {
    mode_line_bg = "fg", mode_line_fg = "bg", mode_line_border = "fg",
    echo_bg = "bg", echo_fg = "fg",
  },
  faces = {
    hi_lock_1 = { bg = "moss" }, hi_lock_2 = { bg = "petrol" },
    hi_lock_3 = { bg = "wine" }, hi_lock_4 = { bg = "bronze" },
    show_paren_match = { bg = "cobalt" }, show_paren_mismatch = { bg = "crimson" },
  },
})

vars.define("theme", {
  default = "dark",
  type = "string",
  validate = function(name)
    local message = M.missing(name)
    if message then return nil, message end
    return true
  end,
  on_change = refresh,
  doc = "Color theme (see load_theme and themes.define).",
})

vars.define("theme_dir", {
  default = nil,
  type = { nullable = "string" },
  doc = "Directory of the user's theme files; nil is ~/.config/cub/themes (none headless).",
  on_change = function()
    user_files = nil
    resolved = {}
  end,
})

return M
