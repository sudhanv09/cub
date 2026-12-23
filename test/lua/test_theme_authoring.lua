-- What a theme author does: palette aliases, base with another kind, lookups inside theme
-- files, checking from a script, and cub.load_init in --batch.
local H = dofile("test/lua/helpers.lua")
local core = require "core"
local ffi = require "ffi"
ffi.cdef "int setenv(const char *name, const char *value, int overwrite);"
local old_home = os.getenv("HOME")

local home = os.tmpname()
os.remove(home)
local dirs = { home, home .. "/.config", home .. "/.config/cub", home .. "/.config/cub/themes" }
for _, d in ipairs(dirs) do H.ok(core.file.mkdir(d)) end
local files = {}
local function write(name, text)
  local path = home .. "/.config/cub/" .. name
  local f = assert(io.open(path, "wb"))
  f:write(text)
  f:close()
  files[#files + 1] = path
  return path
end
local function has(text, part)
  H.ok(text:find(part, 1, true), "missing " .. part .. " in: " .. text)
end
local function find(problems, part)
  for _, p in ipairs(problems) do
    if p.message:find(part, 1, true) then return p end
  end
  local all = {}
  for _, p in ipairs(problems) do all[#all + 1] = p.message end
  error("no problem says " .. part .. ": " .. table.concat(all, "; "), 2)
end

-- Palette entries may name others, in any order, through several steps, or a name that is
-- left to be derived.
cub.themes.define("alias", {
  palette = { panel = "bg_dim", bg_dim = "base", base = "bg", bg = 0x102030, fg = 0xe0e0e0, accent = "blue" },
})
local t = cub.themes.get("alias")
H.eq(t.palette.bg_dim, 0x102030)
H.eq(t.palette.panel, 0x102030)
H.eq(t.colors.mode_line_bg, 0x102030)
H.eq(t.palette.accent, t.palette.blue, "a name of a hue the theme leaves to be derived")
H.eq(cub.echo.last_error, false, cub.echo.last)
cub.themes.define("cycle", { palette = { bg = 0, a = "b", b = "c", c = "a", d = "a", e = "nope" } })
cub.themes.get("cycle")
has(require("buffer").get("*Messages*"):text(), "palette names form a cycle: a -> b -> c -> a")
has(require("buffer").get("*Messages*"):text(), 'palette.e: unknown palette name "nope"')

-- A base of the other kind gives its hues, not its backgrounds, text shades or ui colors.
local dark = cub.themes.get("dark")
cub.themes.define("day", { base = "dark", kind = "light", palette = { bg = 0xf8f8f8, fg = 0x202020 } })
local day = cub.themes.get("day")
H.eq(day.kind, "light")
H.eq(day.palette.red, dark.palette.red)
H.eq(day.palette.blue, dark.palette.blue)
for _, key in ipairs { "bg_dim", "bg_line", "bg_selection", "bg_match", "fg_dim", "fg_bar", "border" } do
  H.ok(day.palette[key] ~= dark.palette[key], key .. " is derived anew")
end
H.eq(day.colors.echo_bg, day.palette.bg_dim, "the base's ui colors are left behind")
cub.themes.define("night", { base = "dark", kind = "dark", palette = { bg = 0 } })
H.eq(cub.themes.get("night").palette.bg_dim, dark.palette.bg_dim, "the same kind inherits them")

-- Resolved looks: through inherit and the default face.
H.ok(require("vars").set("theme", "dark"))
cub.faces.define("t_child", { inherit = "heading", italic = true })
local look = cub.faces.resolve("t_child")
H.eq(look.fg, cub.themes.get("dark").faces.heading.fg)
H.eq(look.bg, dark.colors.bg)
H.eq(look.bold, true)
H.eq(look.italic, true)
H.eq(look.underline, true)
cub.faces.define("t_child", { inverse = true })
H.eq(cub.faces.resolve("t_child").fg, dark.colors.bg)
H.eq(cub.faces.resolve("nothing"), nil)
cub.faces.reset("t_child")

-- check: a default face without a background, from the user or a theme, is no problem.
cub.faces.define("default", { fg = 0x333333 })
local low = cub.themes.check()
local by_face = {}
for _, e in ipairs(low) do by_face[e.face] = e end
H.eq(by_face.default.fg, 0x333333)
H.eq(by_face.default.bg, dark.colors.bg)
H.eq(by_face.default.stated, true)
H.eq(by_face.shadow == nil or by_face.shadow.dim, true)
H.eq(by_face.mode_line_inactive.dim, true, "dim faces are listed as dim")
cub.commands.run("check_theme")
has(cub.echo.last, "listed in *Theme Check*")
H.keys("q")
cub.faces.reset("default")
cub.themes.define("faint", { faces = { default = { fg = 0x333333 } }, syntax = { comment = 0x202020 } })
by_face = {}
for _, e in ipairs(cub.themes.check("faint")) do by_face[e.face] = e end
H.eq(by_face.default.stated, true, "another theme can be checked")
H.eq(by_face.syntax_comment.dim, true, "comments are listed as dim")
H.eq(cub.themes.current(), "dark", "checking does not switch")
local missing, message = cub.themes.check("faintt")
H.eq(missing, nil)
has(message, 'did you mean "faint"?')

-- In --batch the user's files are left alone, and reload says so.
H.eq(ffi.C.setenv("HOME", home, 1), 0)
write("init.lua", 'cub.config.theme = "uses-later"\n')
-- Runs before the files whose themes it looks up.
write("themes/a.lua", [[
local nord = cub.themes.get("nord")
return { ["uses-later"] = { palette = { bg = nord.colors.mode_line_bg, fg = nord.palette.fg } } }
]])
write("themes/nord.lua", "return { nord = { palette = { bg = 0x2e3440, fg = 0xd8dee9, bg_dim = 0x3b4252 } } }")
write("themes/zz.lua", [[
local first = cub.themes.get("uses-later")
return {
  later = { base = "nord", palette = { bg = first.colors.bg, blu = 1 }, faces = { lnk = 1 } },
}
]])
local broken = write("themes/broken.lua", "return {\n  x = { function = 1 },\n}\n")
local problems = cub.themes.reload()
find(problems, "--batch reads no user theme files: call cub.load_init() first")
has(cub.echo.last, "cub.load_init()")
H.ok(require("themes").missing("nord"), "nothing was read")

problems = cub.load_init()
H.eq(cub.themes.current(), "uses-later", "init.lua ran and the theme applies")
local used = cub.themes.get("uses-later")
H.eq(used.colors.bg, 0x3b4252, "get inside a theme file sees a later file's derived colors")
H.eq(require("vars").get("ui.colors.bg"), 0x3b4252)
H.eq(cub.themes.get("later").colors.bg, 0x3b4252, "and an earlier file's")
local p = find(problems, "expected near")
H.ok(p.file == broken and p.line == 2 and p.theme == nil, "a syntax error names file and line")
p = find(problems, 'did you mean "link"?')
H.eq(p.theme, "later")
H.eq(p.key, "faces.lnk")
H.ok(p.file:match("zz%.lua$"), p.file)
find(problems, 'unknown palette name "blu"; did you mean "blue"?')
H.eq(#cub.themes.reload(), #problems, "reload reports the same from then on")

for _, path in ipairs(files) do os.remove(path) end
for i = #dirs, 1, -1 do core.file.rmdir(dirs[i]) end
if old_home then ffi.C.setenv("HOME", old_home, 1) end
