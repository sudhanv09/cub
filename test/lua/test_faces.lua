local H = dofile("test/lua/helpers.lua")
local core = require "core"
local faces = require "faces"
local F = core.ui.FACE

-- Built-in ids match the faces C3 draws with.
H.eq(faces.id("mode_line"), core.ui.FACE_MODE_LINE, "mode_line id")
H.eq(faces.id("mode_line_inactive"), core.ui.FACE_MODE_LINE_INACTIVE, "mode_line_inactive id")
H.eq(faces.id("escape"), core.ui.FACE_ESCAPE, "escape id")
H.eq(faces.id("fold"), core.ui.FACE_FOLD, "fold id")
H.eq(faces.id("whitespace"), core.ui.FACE_WHITESPACE, "whitespace id")
local builtin = { "default", "minibuffer_prompt", "match", "isearch", "link", "heading",
  "error", "warning", "code", "shadow" }
for i, name in ipairs(builtin) do H.eq(faces.id(name), i + 5, "builtin id " .. name) end
H.eq(faces.id("nope"), nil, "unknown id")
H.eq(faces.get("nope"), nil, "unknown get")
local list = faces.list()
local initial_count = #list
H.ok(initial_count >= 12, "list size >= 12")
for i = 2, #list do H.ok(list[i - 1].name < list[i].name, "list sorted") end
H.ok(faces.get("error").doc ~= nil, "builtin doc")

-- Capture what reaches C3.
local pushed = {}
local real_set_face = core.ui.set_face
core.ui.set_face = function(id, f)
  pushed[#pushed + 1] = { id = id, fg = f.fg, bg = f.bg, ul_color = f.ul_color, flags = f.flags, family_id = f.family_id }
  return real_set_face(id, f)
end

-- define: flags and metadata
local base = faces.define("t_base", { fg = 0x112233, bg = 0x445566, underline = "wavy",
  ul_color = 0xff0000, extend = true }, "Base face.")
H.eq(base, initial_count + 1, "sequential id")
local p = pushed[#pushed]
H.eq(p.id, base, "pushed id")
H.eq(p.fg, 0x112233, "fg"); H.eq(p.bg, 0x445566, "bg"); H.eq(p.ul_color, 0xff0000, "ul")
H.eq(p.flags, F.HAS_FG + F.HAS_BG + F.HAS_UL_COLOR + F.WAVY + F.EXTEND, "flags")
local info = faces.get("t_base")
H.eq(info.name, "t_base", "get name"); H.eq(info.id, base, "get id"); H.eq(info.doc, "Base face.", "doc")
H.ok(info.source_file:match("test_faces%.lua$"), "source file " .. tostring(info.source_file))
H.eq(info.source_line, 32, "source line")

-- inherit: parent under own attributes, false clears inherited booleans
local child = faces.define("t_child", { inherit = "t_base", fg = 0x010101, underline = true,
  extend = false, inverse = true })
p = pushed[#pushed]
H.eq(p.id, child, "child pushed")
H.eq(p.fg, 0x010101, "own fg"); H.eq(p.bg, 0x445566, "inherited bg")
H.eq(p.flags, F.HAS_FG + F.HAS_BG + F.HAS_UL_COLOR + F.UNDERLINE + F.INVERSE, "child flags")
local grand = faces.define("t_grand", { inherit = "t_child" })
H.eq(pushed[#pushed].flags, F.HAS_FG + F.HAS_BG + F.HAS_UL_COLOR + F.UNDERLINE + F.INVERSE, "grandchild")

-- redefine keeps the id and re-pushes heirs
pushed = {}
H.eq(faces.define("t_base", { bg = 0x0a0b0c }), base, "redefine keeps id")
H.eq(#pushed, 3, "base, child and grandchild pushed")
H.eq(pushed[1].id, base, "base first")
local seen = {}
for i = 2, 3 do
  seen[pushed[i].id] = true
  H.eq(pushed[i].bg, 0x0a0b0c, "heir sees new bg")
  H.eq(pushed[i].ul_color, 0, "heir lost ul_color")
end
H.ok(seen[child] and seen[grand], "both heirs")
H.eq(faces.get("t_base").doc, nil, "doc replaced")
H.eq(#faces.list(), initial_count + 3, "redefine adds nothing")

-- errors
local function fails(pat, fn)
  local ok, err = pcall(fn)
  H.ok(not ok, "expected error " .. pat)
  H.ok(tostring(err):match(pat), "error message: " .. tostring(err))
end
fails("color", function() faces.define("t_bad", { fg = 0x1000000 }) end)
fails("color", function() faces.define("t_bad", { bg = -1 }) end)
fails("color", function() faces.define("t_bad", { fg = 1.5 }) end)
fails("unknown field", function() faces.define("t_bad", { colour = 1 }) end)
fails("wavy", function() faces.define("t_bad", { underline = "dotted" }) end)
fails("boolean", function() faces.define("t_bad", { inverse = 1 }) end)
fails("unknown inherit", function() faces.define("t_bad", { inherit = "missing" }) end)
fails("cycle", function() faces.define("t_base", { inherit = "t_grand" }) end)
fails("cycle", function() faces.define("t_self", { inherit = "t_self" }) end)
fails("spec", function() faces.define("t_bad", 3) end)
fails("name", function() faces.define("", {}) end)
H.eq(faces.id("t_bad"), nil, "failed define allocates nothing")
H.eq(faces.get("t_base").spec.inherit, nil, "failed redefine keeps old spec")

-- id limit
local last
for i = faces.list()[1] and #faces.list() + 1 or 1, 255 do last = faces.define("t_fill" .. i, {}) end
H.eq(last, 255, "last id")
fails("too many", function() faces.define("t_overflow", {}) end)
H.eq(faces.define("t_fill255", { fg = 1 }), 255, "redefine at the limit")

-- apply_theme: updates theme-derived colors, falls back for missing fields, preserves ids & docs
local ml_doc = faces.get("mode_line").doc
local err_doc = faces.get("error").doc
local def_fg = core.ui.default_config.colors.fg
local link_before = faces.define("link", { fg = 0x123456, underline = true }, "Custom link.")
local warn_before = faces.define("warning", { fg = 0x654321 }, "Custom warning.")
faces.apply_theme({ bg = 0x000000, cursor = 0x112233, echo_error_fg = 0xaa0011, match_bg = 0x223344 })
H.eq(faces.id("mode_line"), 1, "mode_line id preserved")
H.eq(faces.id("mode_line_inactive"), 2, "mode_line_inactive id preserved")
H.eq(faces.get("mode_line").doc, ml_doc, "mode_line doc preserved")
H.eq(faces.get("error").doc, err_doc, "error doc preserved")
H.eq(faces.get("default").spec.bg, 0x000000, "0x000000 theme color applied (not fallback)")
H.eq(faces.get("default").spec.fg, def_fg, "missing field falls back to default_config")
H.eq(faces.get("isearch").spec.fg, 0x000000, "isearch fg updated")
H.eq(faces.get("isearch").spec.bg, 0x112233, "isearch bg updated")
H.eq(faces.get("minibuffer_prompt").spec.fg, 0x112233, "minibuffer_prompt updated")
H.eq(faces.get("error").spec.fg, 0xaa0011, "error updated")
H.eq(faces.get("match").spec.bg, 0x223344, "match updated")
H.eq(faces.id("link"), link_before, "link id preserved")
H.eq(faces.get("link").spec.fg, 0x123456, "custom link not overwritten by apply_theme")
H.eq(faces.id("warning"), warn_before, "warning id preserved")
H.eq(faces.get("warning").spec.fg, 0x654321, "custom warning not overwritten by apply_theme")

core.ui.set_face = real_set_face

-- bold, italic and family reach C3 and inherit like the other attributes
local fonts = require "fonts"
pushed = {}
core.ui.set_face = function(id, f)
  pushed[#pushed + 1] = { flags = f.flags, family_id = f.family_id }
  return real_set_face(id, f)
end
H.eq(fonts.id("mono"), core.ui.FAMILY_DEFAULT, "mono is the default family")
local serif = fonts.define("t_serif", { family = "Noto Serif" })
faces.define("t_base", { bold = true, italic = true, family = "t_serif" })
H.eq(pushed[1].flags, F.BOLD + F.ITALIC, "bold italic")
H.eq(pushed[1].family_id, serif, "family id")
H.eq(pushed[2].family_id, serif, "heir inherits the family")
pushed = {}
faces.define("t_child", { inherit = "t_base", italic = false })
H.eq(pushed[1].flags, F.BOLD, "false clears inherited italic")
pushed = {}
faces.define("t_child", { fg = 1 })
H.eq(pushed[1].flags, F.HAS_FG, "no bold without it")
H.eq(pushed[1].family_id, 0, "no family")
core.ui.set_face = real_set_face
H.eq(faces.get("heading").spec.bold, true, "headings are bold")
fails("family", function() faces.define("t_base", { family = "t_missing" }) end)
fails("boolean", function() faces.define("t_base", { bold = "yes" }) end)
fails("family or regular", function() fonts.define("t_empty", {}) end)
fails("bad field", function() fonts.define("t_bad", { family = "x", weight = "bold" }) end)
fails("mono", function() fonts.define("mono", { family = "x" }) end)
H.eq(fonts.id("t_empty"), nil, "failed define allocates nothing")
H.eq(fonts.define("t_serif", { regular = "/some/font.ttf" }), serif, "redefine keeps the family id")

-- settings: line spacing grows every line, bad values are reset
local config = require "config"
local echo = require "echo"
local line_h = core.ui.metrics().line_h
config.ui.line_spacing = 6
config.apply()
H.eq(core.ui.metrics().line_h, line_h + 6, "ui.line_spacing is part of line_h")
config.ui.line_spacing = -1
config.fallback_fonts = { "/a.ttf", 3 }
config.ui.gamma_correct = false
config.apply()
H.eq(core.ui.metrics().line_h, line_h, "negative line_spacing resets to 0")
H.eq(config.fallback_fonts, nil, "a bad fallback list is reset")
H.ok(echo.last:find("fallback_fonts", 1, true), "and reported")
H.eq(config.ui.gamma_correct, false, "gamma correction can be turned off")

-- font settings reach core in a window: mono from font_family / font_path, fallbacks listed
local headless, load, set, fallbacks, size =
  core.sys.headless, core.ui.font_load, core.ui.family_set, core.ui.family_fallbacks, core.ui.set_font_size
local loaded, families, lists, px = {}, {}, {}, nil
core.sys.headless = function() return false end
core.ui.font_load = function(path) loaded[#loaded + 1] = path; return #loaded end
core.ui.family_set = function(id, ids) families[id] = ids end
core.ui.family_fallbacks = function(id, list) lists[id] = list or "auto" end
core.ui.set_font_size = function(v) px = v end
local free = core.ui.font_free
core.ui.font_free = function() end
config.font_path, config.font_bold, config.font_italic = "/fake/r.ttf", "/fake/b.ttf", "/fake/i.ttf"
config.fallback_fonts = { "/fake/f.ttf" }
H.ok(config.apply(), "fonts apply")
local mono = families[core.ui.FAMILY_DEFAULT]
H.eq(loaded[mono.regular], "/fake/r.ttf", "font_path is the regular file")
H.eq(loaded[mono.bold], "/fake/b.ttf", "font_bold")
H.eq(loaded[mono.italic], "/fake/i.ttf", "font_italic")
H.eq(loaded[mono.bold_italic], "/fake/b.ttf", "bold italic falls back to bold")
H.eq(lists[core.ui.FAMILY_DEFAULT][1], "/fake/f.ttf", "fallback_fonts")
H.eq(px, config.font_px, "size pushed")
core.ui.font_load = function() return nil, "not a font" end
px = nil
H.ok(not config.apply(), "a main font that cannot load fails apply")
H.eq(px, nil, "and keeps the size")
H.ok(echo.last:find("/fake/r.ttf: not a font", 1, true), "error names the file")
core.sys.headless, core.ui.font_load, core.ui.family_set, core.ui.family_fallbacks, core.ui.set_font_size =
  headless, load, set, fallbacks, size
core.ui.font_free = free

-- M-x set_font completes over the installed families and drops explicit files
local installed = fonts.installed
fonts.installed = function() return { "Alpha Mono", "Beta Mono" } end
config.font_path = "/fake/r.ttf"
H.keys("M-x")
H.type("set_font")
H.keys("enter")
H.ok(H.minibuffer():find("^Font family"), "set_font prompts")
H.type("Be")
H.keys("tab enter")
H.eq(config.font_family, "Beta Mono", "completed family is set")
H.eq(config.font_path, nil, "explicit font file is dropped")
H.eq(H.echo(), "Font family: Beta Mono")
fonts.installed = installed
config.font_family = "monospace"
