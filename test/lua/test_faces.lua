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
  "error", "warning", "code", "emphasis", "shadow" }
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

-- set_theme: the theme's specs stand in for the defaults; a spec the user set stays.
local ml_doc = faces.get("mode_line").doc
local link_id = faces.define("link", { fg = 0x123456, underline = true }, "Custom link.")
faces.set_theme("t", { mode_line = { fg = 1, bg = 2 }, link = { fg = 3 }, nope = { fg = 4 } }, "themes/t.lua")
H.eq(faces.id("mode_line"), 1, "mode_line id preserved")
H.eq(faces.id("nope"), nil, "a theme creates no faces")
local mode_line = faces.get("mode_line")
H.eq(mode_line.spec.bg, 2, "theme spec in effect")
H.eq(mode_line.doc, ml_doc, "doc preserved")
H.eq(mode_line.theme, "t")
H.eq(mode_line.source_file, "themes/t.lua")
local link = faces.get("link")
H.eq(faces.id("link"), link_id)
H.eq(link.spec.fg, 0x123456, "the user's spec wins over the theme")
H.eq(link.theme, nil)
H.ok(link.source_file:match("test_faces%.lua$"), link.source_file)
faces.set_theme("u", {}, "themes/u.lua")
H.ok(faces.get("mode_line").theme == nil, "a face the theme leaves out has its default")
H.eq(faces.get("mode_line").spec.bg, core.ui.default_config.colors.mode_line_bg)
for _, name in ipairs { "comment", "doc_comment", "keyword", "string", "escape", "number",
                        "constant", "function", "builtin", "type", "variable", "parameter",
                        "property", "operator", "punctuation", "module", "attribute", "tag",
                        "label" } do
  H.ok(faces.get("syntax_" .. name).doc, "syntax_" .. name .. " is defined and documented")
end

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

-- Font resolution disk cache: warm start uses cached font files without running fc-match,
-- invalidates when a file disappears, and is skipped under --clean.
do
  local state = require "state"
  local tmp = os.tmpname()
  os.remove(tmp)
  assert(core.file.mkdir(tmp, 448))
  local font_file = tmp .. "/cached.ttf"
  local f = assert(io.open(font_file, "w"))
  f:write("dummy")
  f:close()

  state.enable(tmp)
  local real_popen = io.popen
  local real_load, real_set, real_fb, real_free =
    core.ui.font_load, core.ui.family_set, core.ui.family_fallbacks, core.ui.font_free
  local seen_loads, popen_calls = {}, 0
  core.ui.font_load = function(path) seen_loads[#seen_loads + 1] = path; return #seen_loads end
  core.ui.family_set = function() end
  core.ui.family_fallbacks = function() end
  core.ui.font_free = function() end
  io.popen = function(cmd)
    popen_calls = popen_calls + 1
    local out
    if cmd:find("fc%-match", 1) then
      if cmd:find("bold\t", 1, true) then
        out = "bold\t" .. font_file .. "\t0\t80\t0\tTestMono\n"
          .. "italic\t" .. font_file .. "\t0\t80\t0\tTestMono\n"
          .. "bold_italic\t" .. font_file .. "\t0\t80\t0\tTestMono\n"
      else
        out = font_file .. "\t0\t80\t0\tTestMono"
      end
    else
      out = ""
    end
    return { read = function() return out end, close = function() return true end }
  end

  -- Cold resolve populates the state table.
  config.font_family = "TestMono"
  config.font_path, config.font_bold, config.font_italic = nil, nil, nil
  H.ok(fonts.apply(), "cold font apply")
  H.ok(popen_calls > 0, "cold resolve queries fc-match")
  state.save_all()

  -- Simulate a new process: reload fonts module + state from disk; popen must not be called.
  state.reset()
  package.loaded.fonts = nil
  local fonts2 = require "fonts"
  popen_calls = 0
  seen_loads = {}
  H.ok(fonts2.apply(), "warm cached font apply")
  H.eq(popen_calls, 0, "warm cache skips fc-match")
  H.eq(seen_loads[1], font_file, "warm cache loads cached regular font")

  -- Removing the cached font file invalidates the cache and falls back to fc-match.
  os.remove(font_file)
  state.reset()
  package.loaded.fonts = nil
  local fonts3 = require "fonts"
  popen_calls = 0
  H.ok(fonts3.apply(), "missing file re-resolves")
  H.ok(popen_calls > 0, "missing cached file triggers fc-match")

  -- Restore.
  package.loaded.fonts = fonts
  io.popen = real_popen
  core.ui.font_load, core.ui.family_set, core.ui.family_fallbacks, core.ui.font_free =
    real_load, real_set, real_fb, real_free
  state.disable()
  os.remove(tmp .. "/fonts")
  core.file.rmdir(tmp)
  config.font_family = "monospace"
end
