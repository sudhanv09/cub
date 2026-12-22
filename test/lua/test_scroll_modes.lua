-- cmd.scroll_modes: scroll policy vars, recenter cycle, follow_mode, scroll_all_mode, ruler, whitespace.
local H = dofile("test/lua/helpers.lua")
local core = require "core"
local vars = require "vars"
local modes = require "modes"
local commands = require "commands"
local buffer = require "buffer"
local window = require "window"

local function lines(n)
  local t = {}
  for i = 1, n do t[i] = "line " .. i end
  return table.concat(t, "\n")
end

-- 1. Scroll policy variables (scroll_margin, scroll_conservatively)
H.eq(vars.get("scroll_margin"), 0, "scroll_margin default")
H.eq(vars.get("scroll_conservatively"), 10000, "scroll_conservatively default")
H.eq(vars.set("scroll_margin", -1), nil, "scroll_margin rejects negative")
H.eq(vars.set("scroll_conservatively", -1), nil, "scroll_conservatively rejects negative")

H.set_text(lines(200), 0)
local v = H.view()
local buf = H.buf()
local vis = v:visible_lines()
H.ok(vis >= 10, "visible_lines reasonable: " .. vis)

-- With scroll_margin = 3, moving down past bottom - 3 scrolls early.
H.eq(vars.set("scroll_margin", 3), true, "set scroll_margin = 3")
v.scroll_line = 0
v:set_point(buf:line_to_byte(vis - 2))
v:sync()
H.eq(v.scroll_line, 2, "scroll_margin keeps 3 rows below point")

-- Moving near top keeps 3 rows above point.
v.scroll_line = 20
v:set_point(buf:line_to_byte(21))
v:sync()
H.eq(v.scroll_line, 18, "scroll_margin keeps 3 rows above point")

-- scroll_conservatively = 0 recenters on jump off-screen.
H.eq(vars.set("scroll_margin", 0), true, "reset scroll_margin")
H.eq(vars.set("scroll_conservatively", 0), true, "set scroll_conservatively = 0")
v.scroll_line = 0
v:set_point(buf:line_to_byte(100))
v:sync()
H.eq(v.scroll_line, 100 - math.floor(vis / 2), "conservative=0 recenters")

-- Small scroll_conservatively = 2 steps minimally when close, recenters when far.
H.eq(vars.set("scroll_conservatively", 2), true, "set scroll_conservatively = 2")
v.scroll_line = 0
v:set_point(buf:line_to_byte(vis)) -- 1 row past bottom
v:sync()
H.eq(v.scroll_line, 1, "within conservative threshold steps minimally")
v:set_point(buf:line_to_byte(150)) -- far below
v:sync()
H.eq(v.scroll_line, 150 - math.floor(vis / 2), "beyond conservative threshold recenters")
vars.set("scroll_conservatively", 10000)

-- 2. C-l recenter cycle (center -> top -> bottom -> center)
H.set_text(lines(200), 0)
v:set_point(buf:line_to_byte(100))
v:sync()
H.keys("C-l")
H.eq(v.scroll_line, 100 - math.floor(vis / 2), "C-l 1st: center")
H.eq(v.follow, false, "C-l stops follow")
H.keys("C-l")
H.eq(v.scroll_line, 100, "C-l 2nd: top")
H.keys("C-l")
H.eq(v.scroll_line, 100 - (vis - 1), "C-l 3rd: bottom")
H.keys("C-l")
H.eq(v.scroll_line, 100 - math.floor(vis / 2), "C-l 4th: back to center")
-- Breaking the streak resets back to center.
H.keys("down")
v:set_point(buf:line_to_byte(100))
H.keys("C-l")
H.eq(v.scroll_line, 100 - math.floor(vis / 2), "C-l after other command resets to center")

-- 3. follow_mode (buffer-local, lighter " Follow")
H.set_text(lines(200), 0)
local w0 = window.current()
local w1 = window.split("right")
window.layout()
w0.view.scroll_line, w0.view.scroll_y_px = 0, 0
w1.view.scroll_line, w1.view.scroll_y_px = 0, 0
w0.view:sync()
w1.view:sync()
local vr0 = core.ui.visible_range(w0.view.id)
local step0 = vr0.row_count

commands.run("follow_mode")
H.eq(modes.is_minor_enabled(buf, "follow_mode"), true, "follow_mode enabled")
H.ok(modes.mode_line(buf):find("Follow", 1, true) ~= nil, "mode line has Follow lighter")
H.eq(w1.view.scroll_line, step0, "sibling follows right after first window with no overlap or gap")
w0.view:sync()
w1.view:sync()
local vr0_a = core.ui.visible_range(w0.view.id)
local vr1_a = core.ui.visible_range(w1.view.id)
H.eq(vr1_a.first_line, vr0_a.last_line + 1, "follow_mode zero overlap and zero gap")

-- Scrolling w0 pulls w1 along right after w0's last visible row.
w0.view:scroll(10)
H.eq(w0.view.scroll_line, 10, "w0 scrolled to 10")
H.eq(w1.view.scroll_line, 10 + step0, "w1 followed to 10 + step0")

-- Scrolling w1 pulls w0 backwards right before w1.
w1.view:scroll(5)
H.eq(w1.view.scroll_line, 15 + step0, "w1 scrolled to 15 + step0")
H.eq(w0.view.scroll_line, 15, "w0 adjusted backward to 15")

-- Other buffers are unaffected because follow_mode is buffer-local.
local other = buffer.new("other-buf")
H.eq(modes.is_minor_enabled(other, "follow_mode"), false, "follow_mode is buffer-local")

-- Syncing stays aligned.
window.sync_all()
H.eq(w0.view.scroll_line, 15, "sync keeps w0")
H.eq(w1.view.scroll_line, 15 + step0, "sync keeps w1")

-- M4: switching to w2 (C-x o) and typing keeps w2's point visible in w2.
w0.view:set_point(0)
w0.view.scroll_line = 0
w1.view:set_point(0)
window.sync_all()
H.keys("C-x o")
H.eq(window.current(), w1, "C-x o selected second window")
H.type("Z")
window.sync_all()
local w1_pt_line = buf:byte_to_line(w1.view:point())
local w1_vr = core.ui.visible_range(w1.view.id)
H.ok(w1_pt_line >= w1_vr.first_line and w1_pt_line <= w1_vr.last_line,
  "point stays visible in second window after typing Z")
H.keys("C-x o")

-- Disabling follow_mode stops syncing siblings.
commands.run("follow_mode")
H.eq(modes.is_minor_enabled(buf, "follow_mode"), false, "follow_mode disabled")
local w1_sl = w1.view.scroll_line
w0.view:scroll(7)
H.eq(w1.view.scroll_line, w1_sl, "w1 unchanged after disabling follow_mode")

-- 4. scroll_all_mode (global, lighter " ScrollAll")
window.set_buffer(w1, other)
require("edit").replace(other, 0, other:len(), lines(200), { undo = false })
w0.view.scroll_line, w0.view.scroll_y_px = 10, 0
w1.view.scroll_line, w1.view.scroll_y_px = 20, 0
w0.view:push()
w1.view:push()

commands.run("scroll_all_mode")
H.eq(modes.is_minor_enabled(nil, "scroll_all_mode"), true, "scroll_all_mode enabled globally")
H.ok(modes.mode_line(buf):find("ScrollAll", 1, true) ~= nil, "mode line has ScrollAll lighter")

w0.view:scroll(5)
H.eq(w0.view.scroll_line, 15, "w0 scrolled +5")
H.eq(w1.view.scroll_line, 25, "w1 mirrored +5")

local lh = core.ui.metrics().line_h
w1.view:scroll_by_px(lh + 5)
H.eq(w1.view.scroll_line, 26, "w1 px scroll line")
H.eq(w1.view.scroll_y_px, 5, "w1 px scroll y_px")
H.eq(w0.view.scroll_line, 16, "w0 mirrored px scroll line")
H.eq(w0.view.scroll_y_px, 5, "w0 mirrored px scroll y_px")

commands.run("scroll_all_mode")
H.eq(modes.is_minor_enabled(nil, "scroll_all_mode"), false, "scroll_all_mode disabled")
local w1_before = w1.view.scroll_line
w0.view:scroll(4)
H.eq(w1.view.scroll_line, w1_before, "w1 no longer mirrors")

window.delete_others()

-- 5. fill_column & display-fill-column-indicator-mode (buffer-local, lighter "")
v = window.current().view
buf = v.buf
H.eq(vars.get("fill_column", buf), 80, "fill_column default 80")
H.eq(v.fill_column, 0, "ruler off initially")
local ml_before = modes.mode_line(buf)
commands.run("display_fill_column_indicator_mode")
H.eq(modes.is_minor_enabled(buf, "display-fill-column-indicator-mode"), true, "ruler mode on")
H.eq(modes.mode_line(buf), ml_before, "ruler mode has empty lighter")
v:sync()
H.eq(v.fill_column, 80, "view.fill_column synced to 80")

vars.set_local(buf, "fill_column", 100)
v:sync()
H.eq(v.fill_column, 100, "buffer-local fill_column synced")
H.eq(vars.get("fill_column", other), 80, "other buffer unaffected")

commands.run("display_fill_column_indicator_mode")
v:sync()
H.eq(v.fill_column, 0, "ruler cleared when mode disabled")

-- 6. whitespace_style & whitespace-mode (buffer-local, lighter " WS")
local WS = core.ui.WS
H.eq(v.show_whitespace, 0, "whitespace off initially")
local ws_def = vars.get("whitespace_style", buf)
H.eq(ws_def[1], "tabs", "default includes tabs")
H.eq(ws_def[2], "trailing", "default includes trailing")
H.eq(vars.set("whitespace_style", { "bogus" }), nil, "rejects invalid whitespace style")
H.eq(vars.set("whitespace_style", { tabs = true }), nil, "rejects non-list table")

commands.run("whitespace_mode")
H.eq(modes.is_minor_enabled(buf, "whitespace-mode"), true, "whitespace-mode enabled")
H.ok(modes.mode_line(buf):find("WS", 1, true) ~= nil, "mode line has WS lighter")
v:sync()
H.eq(v.show_whitespace, bit.bor(WS.TABS, WS.TRAILING), "default mask is TABS|TRAILING")

vars.set_local(buf, "whitespace_style", { "spaces", "tabs" })
v:sync()
H.eq(v.show_whitespace, bit.bor(WS.SPACES, WS.TABS), "custom buffer-local mask")
H.eq(modes.is_minor_enabled(other, "whitespace-mode"), false, "whitespace-mode is buffer-local")

vars.set_local(buf, "whitespace_style", { "spaces", "tabs", "trailing" })
v:sync()
H.eq(v.show_whitespace, bit.bor(WS.SPACES, WS.TABS, WS.TRAILING), "all three flags")

commands.run("whitespace_mode")
v:sync()
H.eq(v.show_whitespace, 0, "whitespace cleared when disabled")
