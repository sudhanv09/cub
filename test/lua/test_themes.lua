-- Color themes: every theme's contrast and exact restoration, precedence, the authoring API,
-- user theme files, errors, and live preview.
local H = dofile("test/lua/helpers.lua")
local core = require "core"
local buffer = require "buffer"
local commands = require "commands"
local config = require "config"
local faces = require "faces"
local hooks = require "hooks"
local themes = require "themes"
local vars = require "vars"

local defaults = core.ui.default_config.colors

local dir = os.tmpname()
os.remove(dir)
H.ok(core.file.mkdir(dir))
local written = {}
local function write(name, text)
  local path = dir .. "/" .. name
  local f = assert(io.open(path, "wb"))
  f:write(text)
  f:close()
  written[path] = true
  return path
end

local messages = {}
do
  local echo = require "echo"
  local show = echo.show
  echo.show = function(text, is_error)
    if is_error then messages[#messages + 1] = text end
    return show(text, is_error)
  end
end
local function errors()
  local text = table.concat(messages, "\n")
  messages = {}
  return text
end
local function has(text, part)
  H.ok(text:find(part, 1, true), "missing " .. part .. " in: " .. text)
end

-- Every face spec and color setting, as one comparable string.
local function look()
  local out = {}
  for _, f in ipairs(faces.list()) do
    local keys = {}
    for k in pairs(f.spec) do keys[#keys + 1] = k end
    table.sort(keys)
    local attrs = {}
    for _, k in ipairs(keys) do attrs[#attrs + 1] = k .. "=" .. tostring(f.spec[k]) end
    out[#out + 1] = f.name .. " {" .. table.concat(attrs, ",") .. "} " .. tostring(f.doc)
  end
  local names = {}
  for k in pairs(defaults) do names[#names + 1] = k end
  table.sort(names)
  for _, k in ipairs(names) do out[#out + 1] = k .. "=" .. vars.get("ui.colors." .. k) end
  return table.concat(out, "\n")
end

local function load(name)
  H.ok(vars.set("theme", name))
end

local function channel(v)
  v = v / 255
  return v <= 0.03928 and v / 12.92 or ((v + 0.055) / 1.055) ^ 2.4
end
local function luminance(c)
  return 0.2126 * channel(math.floor(c / 65536)) + 0.7152 * channel(math.floor(c / 256) % 256)
    + 0.0722 * channel(c % 256)
end
local function contrast(a, b)
  local x, y = luminance(a), luminance(b)
  if x < y then x, y = y, x end
  return (x + 0.05) / (y + 0.05)
end

-- What C3 draws a face's text with, through inherit and the default face.
local function drawn(face, key)
  local spec = faces.get(face).spec
  while spec do
    if spec[key] then return spec[key] end
    spec = spec.inherit and faces.get(spec.inherit).spec
  end
  return faces.get("default").spec[key]
end

local DIM = {
  shadow = true, mode_line_inactive = true, dired_hidden = true, dired_details = true,
  syntax_comment = true, syntax_doc_comment = true, dired_vcs_untracked = true, dired_vcs_ignored = true,
  org_tag = true, org_strike = true, org_block_marker = true, org_comment = true,
  org_done_heading = true, notes_id = true,
}

-- Distance in CIE Lab, for backgrounds that must be told apart at a glance.
local function lab(c)
  local r, g, b = channel(math.floor(c / 65536)), channel(math.floor(c / 256) % 256), channel(c % 256)
  local function f(t) return t > 0.008856 and t ^ (1 / 3) or 7.787 * t + 16 / 116 end
  local x = f((0.4124 * r + 0.3576 * g + 0.1805 * b) / 0.95047)
  local y = f(0.2126 * r + 0.7152 * g + 0.0722 * b)
  local z = f((0.0193 * r + 0.1192 * g + 0.9505 * b) / 1.08883)
  return 116 * y - 16, 500 * (x - y), 200 * (y - z)
end
local function distance(a, b)
  local l1, a1, b1 = lab(a)
  local l2, a2, b2 = lab(b)
  return math.sqrt((l1 - l2) ^ 2 + (a1 - a2) ^ 2 + (b1 - b2) ^ 2)
end

-- Dark is what cub looks like without a theme.
local dark = look()
H.eq(vars.get("theme"), "dark")
for k, v in pairs(defaults) do H.eq(vars.get("ui.colors." .. k), v, "dark is the default look: " .. k) end
H.eq(faces.get("hi_lock_1").spec.bg, 0x3a4a1f)
H.eq(faces.get("show_paren_match").spec.bg, 0x45607a)

-- Every theme: no complaints, the same look each time, dark restored after. Colors a theme
-- states are its own business (listed); what is derived reads at 3:1.
local names = themes.list()
H.eq(#names, 16, table.concat(names, " "))
errors()
local looks = {}
local stated_low = {}
for _, name in ipairs(names) do
  load(name)
  looks[name] = look()
  for _, e in ipairs(themes.check()) do
    if not e.dim then
      H.ok(e.stated, string.format("%s: derived %s has contrast %.2f", name, e.face, e.ratio))
      stated_low[#stated_low + 1] = string.format("  %s %s %.2f", name, e.face, e.ratio)
    end
  end
  local current, other = drawn("isearch", "bg"), drawn("match", "bg")
  local region = vars.get("ui.colors.selection")
  for _, p in ipairs { { "isearch and match", current, other }, { "isearch and the region", current, region },
                       { "match and the region", other, region } } do
    local d = distance(p[2], p[3])
    H.ok(d >= 8, string.format("%s: %s differ by only %.1f", name, p[1], d))
  end
  for _, face in ipairs { "completion_match", "completion_annotation", "completion_key" } do
    local c = contrast(drawn(face, "fg"), drawn("completions_highlight", "bg"))
    H.ok(c >= 3.0, string.format("%s: %s on the selected row has contrast %.2f", name, face, c))
  end
end
print("colors the themes state below 3:1:\n" .. table.concat(stated_low, "\n"))
H.eq(errors(), "", "the built-in themes are free of mistakes")
for _, name in ipairs(names) do
  local theme = themes.get(name)
  themes.define("derived", { kind = theme.kind, palette = theme.palette })
  load("derived")
  for _, f in ipairs(faces.list()) do
    if not DIM[f.name] then
      local c = contrast(drawn(f.name, "fg"), drawn(f.name, "bg"))
      H.ok(c >= 3.0, string.format("derived from %s: %s has contrast %.2f", name, f.name, c))
    end
  end
  for _, face in ipairs { "completion_match", "completion_annotation", "completion_key" } do
    local c = contrast(drawn(face, "fg"), drawn("completions_highlight", "bg"))
    H.ok(c >= 3.0, string.format("derived from %s: %s on the selected row has contrast %.2f",
      name, face, c))
  end
  for _, p in ipairs { { "mode_line_fg", "mode_line_bg" }, { "echo_fg", "echo_bg" },
                       { "echo_error_fg", "echo_bg" }, { "gutter_active_fg", "bg" } } do
    local c = contrast(vars.get("ui.colors." .. p[1]), vars.get("ui.colors." .. p[2]))
    H.ok(c >= 3.0, string.format("derived from %s: %s on %s has contrast %.2f", name, p[1], p[2], c))
  end
end
for i = #names, 1, -1 do
  load(names[i])
  H.eq(look(), looks[names[i]], names[i] .. " looks the same every time")
end
load("dark")
H.eq(look(), dark, "dark restores every value")

local start = core.sys.now()
for _ = 1, 5 do
  for _, name in ipairs(names) do load(name) end
end
print(string.format("theme switch: %.2f ms", (core.sys.now() - start) / (5 * #names)))
load("dark")

-- Precedence: dark defaults < derivation < the theme's entries < what the user set.
themes.define("layers", {
  palette = { bg = 0x101010, fg = 0xeeeeee, blue = 0x3399ff, green = 0x33cc33 },
  syntax = { keyword = { fg = "green", italic = true } },
  faces = { link = { underline = false }, warning = "blue" },
  colors = { gutter_fg = 0x777777 },
})
load("layers")
H.eq(faces.get("default").spec.bg, 0x101010, "derived from the palette")
H.eq(faces.get("link").spec.fg, 0x3399ff, "derived")
H.eq(faces.get("link").spec.underline, false, "a theme entry changes what it names")
H.eq(faces.get("warning").spec.fg, 0x3399ff, "the theme's face over the derived one")
H.eq(faces.get("syntax_keyword").spec.fg, 0x33cc33)
H.eq(faces.get("syntax_keyword").spec.italic, true)
H.eq(vars.get("ui.colors.gutter_fg"), 0x777777, "the theme's color over the derived one")
H.eq(faces.get("shadow").spec.fg, 0x777777, "faces follow the colors in effect")
H.eq(errors(), "")

-- The user's face and color win, whether set before or after the theme was loaded.
local init = write("init.lua", [[
cub.faces.define("warning", { fg = 0x00ff00 }, "Mine.")
cub.faces.define("dired_directory", { fg = 0xff00ff })
cub.config.ui.colors.cursor = 0xff0000
cub.config.ui.colors.match_bg = ]] .. defaults.match_bg .. "\n")
require("init").load_user(init)
config.apply()
local function mine(where)
  H.eq(faces.get("warning").spec.fg, 0x00ff00, where .. ": face")
  H.eq(faces.get("dired_directory").spec.fg, 0xff00ff, where .. ": face")
  H.eq(vars.get("ui.colors.cursor"), 0xff0000, where .. ": color")
  H.eq(vars.get("ui.colors.match_bg"), defaults.match_bg, where .. ": a color equal to dark's")
  H.eq(faces.get("minibuffer_prompt").spec.fg, 0xff0000, where .. ": faces use the color")
end
mine("after init")
for _, name in ipairs { "light", "gruvbox-dark", "dark", "catppuccin-latte" } do
  load(name)
  mine(name)
end
require("init").load_user(init)
config.apply()
mine("after reload_init")
H.eq(faces.get("warning").theme, nil)
H.ok(faces.get("warning").source_file:match("init%.lua$"), faces.get("warning").source_file)
H.eq(faces.get("warning").doc, "Mine.")
commands.run("describe_face", "warning")
has(H.text(), "init.lua")
commands.run("describe_face", "link")
has(H.text(), "Set by theme:    catppuccin-latte")
H.keys("q")
-- Set after the theme as well.
load("gruvbox-light")
cub.faces.define("shadow", { fg = 0x010203 })
load("doom-one")
H.eq(faces.get("shadow").spec.fg, 0x010203)
-- A color set at run time applies at once and stays.
config.ui.colors.echo_error_fg = 0x123456
H.eq(faces.get("error").spec.fg, 0x123456)
load("dark")
H.eq(vars.get("ui.colors.echo_error_fg"), 0x123456)

-- Handing a value back: the theme decides again.
load("light")
H.ok(vars.reset("ui.colors.cursor"))
H.eq(vars.get("ui.colors.cursor"), themes.get("light").colors.cursor)
H.eq(faces.get("minibuffer_prompt").spec.fg, themes.get("light").faces.minibuffer_prompt.fg)
cub.faces.reset("warning")
H.eq(faces.get("warning").spec.fg, themes.get("light").faces.warning.fg)
H.eq(faces.get("warning").theme, "light")
load("dark")
H.eq(vars.get("ui.colors.cursor"), defaults.cursor)
H.eq(faces.get("warning").spec.fg, 0xe6b450)

-- What a theme states is used as written, however it reads; a foreground derived for a
-- background it states is made to read.
themes.define("stated", {
  palette = { bg = 0xffffff, fg = 0x202020, pale = 0xeeeeee },
  syntax = { string = "pale" },
  faces = { link = "pale", code = { bg = 0x101010 } },
  colors = { mode_line_fg = 0x777777, mode_line_bg = 0x808080 },
})
load("stated")
H.eq(faces.get("syntax_string").spec.fg, 0xeeeeee)
H.eq(faces.get("link").spec.fg, 0xeeeeee)
H.eq(faces.get("mode_line").spec.fg, 0x777777)
H.ok(contrast(drawn("code", "fg"), 0x101010) >= 3.0, "code gets a foreground for its background")
H.eq(faces.get("code").spec.bg, 0x101010)
commands.run("check_theme")
H.eq(buffer.current().name, "*Theme Check*")
has(H.text(), "syntax_string")
has(H.text(), "0xeeeeee on 0xffffff")
H.keys("q")
H.ok(not buffer.get("*Theme Check*"))
load("dark")
H.ok(vars.reset("ui.colors.echo_error_fg"))
H.eq(faces.get("error").spec.fg, themes.get("dark").faces.error.fg)
commands.run("check_theme")
H.eq(H.echo(), "Theme dark: only dim faces read below 3:1, listed in *Theme Check* (q closes it)")
has(H.text(), "0x1e1e24   dim")
H.keys("q")

-- The authoring API: cub.themes and cub.hook need no require.
for _, name in ipairs { "define", "list", "get", "current", "reload" } do
  H.ok(cub.themes[name], "cub.themes." .. name)
end
H.eq(cub.themes.apply, nil)
H.eq(cub.themes.user_color, nil)
local changes = {}
cub.hook("theme_changed", function(name) changes[#changes + 1] = name end)
cub.themes.define("mine", { base = "gruvbox-dark", palette = { bg = 0x101010 } })
load("mine")
H.eq(cub.themes.current(), "mine")
H.eq(table.concat(changes, " "), "mine")
config.apply()
H.eq(#changes, 1, "applying the same theme again is not a change")
local base, got = cub.themes.get("gruvbox-dark"), cub.themes.get()
H.eq(got.palette.bg, 0x101010)
H.eq(got.palette.fg, base.palette.fg)
H.eq(got.kind, "dark")
H.eq(got.colors.bg, 0x101010)
H.eq(got.syntax.keyword.fg, base.syntax.keyword.fg)
H.eq(got.faces.default.bg, 0x101010)
got.palette.bg = 0
H.eq(cub.themes.get("mine").palette.bg, 0x101010, "get returns a copy")
cub.themes.define("copy", cub.themes.get("light"))
H.eq(cub.themes.get("copy").faces.link.fg, cub.themes.get("light").faces.link.fg)
-- Redefining the current theme applies it.
cub.themes.define("mine", { base = "gruvbox-dark", palette = { bg = 0x202020 } })
H.eq(vars.get("ui.colors.bg"), 0x202020)
H.eq(table.concat(changes, " "), "mine mine")
-- Colors and faces only: the rest is dark's.
cub.themes.define("old", { colors = { bg = 0x000010 }, faces = { code = { bg = 0x333333 } } })
load("old")
H.eq(vars.get("ui.colors.bg"), 0x000010)
H.eq(vars.get("ui.colors.gutter_fg"), defaults.gutter_fg)
H.eq(faces.get("code").spec.bg, 0x333333)
H.eq(faces.get("link").spec.fg, 0x78aae6)
H.eq(faces.get("hi_lock_2").spec.bg, 0x1f3a4a)
-- A theme based on its own name starts from the one it replaces.
cub.themes.define("light", { base = "light", palette = { bg = 0xffffff } })
load("light")
H.eq(vars.get("ui.colors.bg"), 0xffffff)
H.eq(vars.get("ui.colors.fg"), 0x22242c)
H.eq(errors(), "")

-- Mistakes: each is named with file, theme, key and a suggestion; the rest still applies.
cub.themes.define("typos", {
  pallete = {},
  palette = { bg = 0x101010, bg_selction = 0x222222, fg = "#eeeeee" },
  syntax = { keywrd = 0x112233, string = "gren" },
  faces = { dired_directry = 0x445566, link = { fg = 0x66ccff, bolt = true }, warning = 0xffaa00 },
  colors = { curser = 0x111111, echo_fg = true },
})
load("typos")
local report = errors()
has(report, "test_themes.lua:")
has(report, 'theme "typos": unknown key "pallete"; did you mean "palette"?')
has(report, 'palette.bg_selction: unknown palette name "bg_selction"; did you mean "bg_selection"?')
has(report, "palette.fg: expected a color 0xRRGGBB or a palette name, write 0xeeeeee")
has(report, 'syntax.keywrd: unknown syntax name "keywrd"; did you mean "keyword"?')
has(report, 'syntax.string: unknown palette name "gren"; did you mean "green"?')
has(report, 'faces.dired_directry: unknown face "dired_directry"; did you mean "dired_directory"?')
has(report, 'faces.link.bolt: unknown attribute "bolt"; did you mean "bold"?')
has(report, 'colors.curser: unknown color "curser"; did you mean "cursor"?')
has(report, "colors.echo_fg: expected 0xRRGGBB or a palette name, got a boolean")
H.eq(vars.get("ui.colors.bg"), 0x101010, "the good entries apply")
H.eq(faces.get("warning").spec.fg, 0xffaa00, "and the good face")
H.eq(faces.get("link").spec.fg, 0x66ccff)
cub.themes.define("orphan", { base = "gruvbox-drak", palette = { bg = 0 } })
load("orphan")
has(errors(), 'base: unknown theme "gruvbox-drak"; did you mean "gruvbox-dark"?')
cub.themes.define("loop", { base = "pool" })
cub.themes.define("pool", { base = "loop" })
load("loop")
has(errors(), "is based on this theme")
local ok, err = vars.set("theme", "gruvbox-drak")
H.ok(not ok)
has(err, 'did you mean "gruvbox-dark"?')
H.eq(vars.get("theme"), "loop", "an unknown name leaves the theme")
load("dark")

-- User theme files. A built-in family file works unchanged under another name.
H.ok(vars.set("theme_dir", dir))
os.remove(init)
local f = assert(io.open("lua/themes/gruvbox.lua", "rb"))
local gruvbox = f:read("*a")
f:close()
local builtin = themes.get("gruvbox-dark")
local same = write("unchanged-copy.lua", gruvbox)
themes.reload()
errors()
local again = themes.get("gruvbox-dark")
for k, v in pairs(builtin.colors) do H.eq(again.colors[k], v, k) end
for face, spec in pairs(builtin.faces) do
  for k, v in pairs(spec) do H.eq(again.faces[face][k], v, face .. "." .. k) end
end
H.eq(errors(), "", "a built-in family file works unchanged as a user file")
os.remove(same)
local copied = write("own.lua", (gruvbox:gsub('%["gruvbox%-', '["own-')))
themes.reload()
H.ok(not themes.missing("own-dark"), "the copied family's themes are known")
local own = themes.get("own-dark")
for _, part in ipairs { "palette", "colors" } do
  for k, v in pairs(builtin[part]) do H.eq(own[part][k], v, part .. "." .. k) end
end
for face, spec in pairs(builtin.faces) do
  for k, v in pairs(spec) do H.eq(own.faces[face][k], v, face .. "." .. k) end
end
H.eq(errors(), "")
-- A user file wins over a built-in of the same name.
write("own.lua", "return { ['gruvbox-dark'] = { palette = { bg = 0x010203, fg = 0xfefefe } } }")
themes.reload()
load("gruvbox-dark")
H.eq(vars.get("ui.colors.bg"), 0x010203)

-- Saving the open theme file applies it.
H.keys("C-x C-f C-a C-k")
H.type(copied)
H.keys("enter")
require("edit").replace(buffer.current(), 0, buffer.current():len(),
  "return { ['gruvbox-dark'] = { palette = { bg = 0x0a0b0c, fg = 0xfefefe } } }\n")
H.keys("C-x C-s")
H.eq(vars.get("ui.colors.bg"), 0x0a0b0c)

-- A broken file is reported with its line and changes nothing.
errors()
require("edit").replace(buffer.current(), 0, buffer.current():len(),
  "return {\n  ['gruvbox-dark'] = {\n    palette = { bg = = 1 },\n  },\n}\n")
H.keys("C-x C-s")
has(errors(), copied .. ":3: ")
H.eq(vars.get("ui.colors.bg"), 0x0a0b0c)
H.eq(vars.get("theme"), "gruvbox-dark")
write("boom.lua", "local x\nreturn x.y\n")
write("bare.lua", "return { palette = { bg = 0 } }")
themes.reload()
report = errors()
has(report, "boom.lua:2: ")
has(report, "bare.lua: returns one theme")
H.eq(vars.get("ui.colors.bg"), 0x0a0b0c)
for path in pairs(written) do os.remove(path) end
core.file.rmdir(dir)
themes.reload()
load("dark")
H.eq(vars.get("ui.colors.bg"), defaults.bg, "without the file the built-ins are back")

-- load_theme previews the name Enter would take; C-g brings the previous one back.
load("light")
H.keys("M-x")
H.type("load_theme")
H.keys("enter")
H.eq(vars.get("theme"), "light", "the prompt opens on the theme before")
H.type("gruvbox-lig")
H.eq(vars.get("theme"), "gruvbox-light", "typing previews the first match")
H.keys("down")
H.eq(vars.get("theme"), "gruvbox-light-hard", "Down previews the next theme")
H.keys("up")
H.eq(vars.get("theme"), "gruvbox-light", "Up returns to the first match")
H.keys("up")
H.eq(vars.get("theme"), "light", "Up back to the typed text shows the old theme")
H.type("x")
H.eq(vars.get("theme"), "light", "no match shows the old theme")
H.keys("C-g")
H.eq(vars.get("theme"), "light")
H.eq(vars.get("ui.colors.bg"), 0xffffff)
H.keys("M-x")
H.type("load_theme")
H.keys("enter")
H.type("doom-one-li")
H.eq(vars.get("theme"), "doom-one-light", "typing previews the first match")
H.keys("tab")
H.eq(vars.get("theme"), "doom-one-light", "completing to a name previews")
H.keys("enter")
H.eq(vars.get("theme"), "doom-one-light")
has(H.echo(), "put cub.config.theme = \"doom-one-light\" in init.lua")
H.keys("M-x")
H.type("load_theme")
H.keys("enter")
H.type("dark")
H.keys("enter")
H.eq(H.echo(), "Theme dark", "the hint is said once")
H.keys("M-x")
H.type("load_theme")
H.keys("enter")
H.type("nothing")
H.keys("enter")
H.eq(vars.get("theme"), "dark")
has(H.echo(), 'unknown theme "nothing"')

-- The init-file setting applies when the configuration is, before the first frame.
config.theme = "gruvbox-light"
H.eq(vars.get("theme"), "gruvbox-light")
load("dark")
vars.set_raw("theme", "gruvbx-light")
config.apply()
H.eq(vars.get("theme"), "dark")
has(H.echo(), 'unknown theme "gruvbx-light"; did you mean "gruvbox-light"?')
