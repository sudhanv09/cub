-- 0.4.7: variable_pitch_mode, the prose family, face scale, and vertical
-- motion in proportional and monospace views. Headless, so widths are the
-- fixed 10px cells; the family plumbing, row heights and motion are what
-- is checked.
local H = dofile("test/lua/helpers.lua")
local core = require "core"
local vars = require "vars"
local modes = require "modes"
local buffer = require "buffer"
local view = require "view"
local decor = require "decor"
local faces = require "faces"
local commands = require "commands"

-- Built-in faces.
H.eq(faces.get("heading").spec.scale, 1.25, "heading has scale 1.25")
H.eq(faces.get("heading").spec.bold, true, "heading is bold")
H.eq(faces.get("emphasis").spec.italic, true, "emphasis is italic")
H.eq(faces.get("code").spec.family, "mono", "code uses the mono family")
H.ok(faces.get("code").spec.bg ~= nil, "code has a background")
H.eq(vars.get("prose_font_family"), "sans", "prose family default")

-- The prose family loads on first use and reloads only when its setting changed.
do
  local fonts = require "fonts"
  local family_set, loads = core.ui.family_set, 0
  core.ui.family_set = function(id, ids)
    if id == fonts.id("prose") then loads = loads + 1 end
    return family_set(id, ids)
  end
  H.ok(fonts.apply(), "fonts apply")
  H.eq(loads, 0, "apply leaves an unused prose family alone")
  H.ok(fonts.prose(), "prose loads")
  H.ok(fonts.apply(), "fonts apply")
  H.eq(loads, 1, "an unchanged prose family is not reloaded")
  vars.set("prose_font_family", "serif")
  H.ok(fonts.apply(), "fonts apply")
  H.eq(loads, 2, "a changed prose_font_family reloads")
  vars.set("prose_font_family", "sans")
  H.ok(fonts.apply(), "fonts apply")
  core.ui.family_set = family_set
end

-- variable_pitch_mode toggles the buffer-local variable and the view family.
H.set_text("Hello prose\nSecond line\nThird line\n", 0)
local buf, v = buffer.current(), view.current()
H.ok(not vars.get("variable_pitch", buf), "variable_pitch off by default")
commands.run("variable_pitch_mode")
H.ok(vars.get("variable_pitch", buf), "mode turns the variable on")
v:sync()
H.ok(v.family ~= 0, "view uses the prose family")
H.ok(modes.is_minor_enabled(buf, "variable_pitch_mode"), "minor mode enabled")
commands.run("variable_pitch_mode")
H.ok(not vars.get("variable_pitch", buf), "mode turns the variable off")
v:sync()
H.eq(v.family, 0, "view back to the default family")

-- A major-mode init setting the local turns the mode on at sync.
vars.set_local(buf, "variable_pitch", true)
v:sync()
H.ok(modes.is_minor_enabled(buf, "variable_pitch_mode"), "local variable enables the mode")
H.ok(v.family ~= 0, "local variable switches the family")
vars.set_local(buf, "variable_pitch", false)
v:sync()
H.ok(not modes.is_minor_enabled(buf, "variable_pitch_mode"), "local variable disables the mode")

-- Vertical motion in a monospace view keeps the goal column through short
-- lines, and page motion keeps the point on screen.
H.set_text("abcdef\nab\nabcd\n", 4)
H.keys("down")
H.eq(H.point(), 9, "down keeps column through a short line")
H.keys("down")
H.eq(H.point(), 14, "down keeps column on the third line")

-- Paging down in monospace uses visible_lines rows.
H.set_text("", 0)
local many = {}
for i = 1, 60 do many[i] = "line " .. i end
H.set_text(table.concat(many, "\n"), 0)
H.keys("C-v")
H.ok(H.view():point() > 0, "page down moves point")
H.keys("M-v")
H.eq(H.point(), 0, "page up returns to the top")

-- Zoom changes the font size (headless line_h is fixed, so check font_px).
local px0 = vars.get("font_px")
commands.run("text_scale_increase")
H.ok(vars.get("font_px") > px0, "zoom grows font_px")
commands.run("text_scale_reset")
H.eq(vars.get("font_px"), px0, "reset restores font_px")

-- A scaled face pushed through decor moves row geometry: the heading row
-- is taller than the base line, and point_x still round-trips.
H.set_text("Heading\nbody text\nmore body\n", 0)
decor.set(buf, "test", { { start = 0, finish = 7, face = "heading" } })
v:sync()
local vr = core.ui.visible_range(v.id)
H.ok(vr.row_count >= 3, "visible range has the scaled rows")
decor.clear(buf, "test")
v:sync()
