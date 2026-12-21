local H = dofile("test/lua/helpers.lua")
local core = require "core"
local v = H.view()

-- set_point clamping
H.set_text("hello\nworld", 0)
v:set_point(100); H.eq(H.point(), 11, "clamp high")
v:set_point(-5); H.eq(H.point(), 0, "clamp low")

-- extend semantics
v:set_point(2)
H.eq(v.mark_active, false, "no mark")
v:set_point(4, { extend = true })
H.eq(v:mark(), 2, "mark at old point")
local a, b = H.selection(); H.eq(a, 2, "sel start"); H.eq(b, 4, "sel end")
v:set_point(5, { extend = true })
H.eq(v:mark(), 2, "mark kept while extending")
v:set_point(0, { extend = true })
a, b = H.selection(); H.eq(a, 0, "reverse start"); H.eq(b, 2, "reverse end")
v:set_point(3)
H.eq(v.mark_active, false, "cancelled")
H.eq(H.selection(), nil, "no selection")
v:set_point(3, { extend = true })
H.eq(H.selection(), nil, "empty selection")
v:set_mark(1); v:set_point(1)
H.eq(v.mark_active, false, "plain move deactivates")
v:set_mark(1)
v:deactivate_mark()
H.eq(v:mark(), nil, "deactivated")

-- goal column
v.goal_col = 7
v:set_point(1, { keep_goal = true }); H.eq(v.goal_col, 7, "goal kept")
v:set_point(1); H.eq(v.goal_col, nil, "goal cleared")

-- column / pos_at_column
H.set_text("aé\tz\nxy\n\nlast", 0)
H.eq(v:column(0), 0, "col 0")
H.eq(v:column(1), 1, "col after a")
H.eq(v:column(3), 2, "col after é")
H.eq(v:column(4), 3, "col after tab")
H.eq(v:column(5), 4, "col at end of line")
H.eq(v:column(7), 1, "second line")
H.eq(v:pos_at_column(0, 2), 3, "pos after é")
H.eq(v:pos_at_column(0, 3), 4, "pos after tab")
H.eq(v:pos_at_column(0, 99), 5, "clamped to line end")
H.eq(v:pos_at_column(1, 1), 7, "line 1 col 1")
H.eq(v:pos_at_column(1, 50), 8, "line 1 clamp")
H.eq(v:pos_at_column(2, 5), 9, "empty line")
H.eq(v:pos_at_column(3, 99), H.buf():len(), "last line clamp")

-- scroll
local lines = {}
for i = 1, 200 do lines[i] = "line " .. i end
H.set_text(table.concat(lines, "\n"), 0)
v.scroll_line = 0
v:scroll(10); H.eq(v.scroll_line, 10, "scroll down")
H.eq(v.follow, false, "scroll stops follow")
v:scroll(-50); H.eq(v.scroll_line, 0, "clamp top")
v:scroll(1000); H.eq(v.scroll_line, 199, "clamp bottom")
v:set_point(0); H.eq(v.follow, true, "set_point resumes follow")

-- ensure_visible vertical
v.scroll_line = 0
v:set_point(0)
local vis = v:visible_lines()
H.ok(vis > 5 and vis < 200, "visible lines " .. vis)
v:ensure_visible(); H.eq(v.scroll_line, 0, "already visible")
v:set_point(H.buf():line_to_byte(vis + 20))
v:ensure_visible()
H.eq(v.scroll_line, vis + 20 - vis + 1, "scrolled down so point is last row")
v:set_point(H.buf():line_to_byte(3))
v:ensure_visible(); H.eq(v.scroll_line, 3, "scrolled up to point")

-- sync follows point; scrolled-away view does not follow
v:set_point(H.buf():line_to_byte(150))
v:sync()
H.ok(v.scroll_line <= 150 and v.scroll_line + vis > 150, "sync follows")
v:scroll(-20)
local sl = v.scroll_line
v:sync(); H.eq(v.scroll_line, sl, "no follow after scroll")

-- ensure_visible horizontal
H.set_text(string.rep("x", 300), 0)
v.scroll_line, v.scroll_x = 0, 0
v:set_point(300)
v:ensure_visible()
H.ok(v.scroll_x > 0, "scrolled right")
local width = core.ui.text_width(v.id)
local px = core.ui.point_x(v.id)
H.ok(px >= v.scroll_x and px <= v.scroll_x + width, "point within text area")
v:set_point(0)
v:ensure_visible(); H.eq(v.scroll_x, 0, "scroll back")

-- sync mode line
H.set_text("one\ntwo\nthree", 5)
v:sync()
local l, r = H.mode_line()
H.eq(l, "  " .. H.buf().name, "clean left")
H.eq(r, "Ln 2, Col 2   3 lines   (Fundamental)", "right")
local buf = H.buf()
local orig = buf.is_dirty
buf.is_dirty = function() return true end
v:sync()
H.eq(H.mode_line(), "* " .. buf.name, "dirty left")
buf.is_dirty = orig

-- mode line is pushed only when its templates change
H.set_text("one\ntwo\nthree", 0)
require("window").layout()
v:sync()
do
  local real_mode_line = core.ui.view_mode_line
  local calls = 0
  core.ui.view_mode_line = function(...) calls = calls + 1; return real_mode_line(...) end
  local ok, err = pcall(function()
    H.keys("right")
    H.keys("down")
    H.eq(calls, 0, "pure motion does not push the mode line")
    H.type("x")
    H.eq(calls, 1, "becoming dirty pushes the mode line once")
  end)
  core.ui.view_mode_line = real_mode_line
  if not ok then error(err, 0) end
end

-- a buffer name containing % is escaped in the mode line template
do
  local buffer = require "buffer"
  local named = buffer.new("50% done")
  v:set_buffer(named)
  buffer.set_current(named)
  v:sync()
  H.eq(v.mode_left, "  50%% done", "template escapes percent")
  H.eq(v.mode_right, "Ln %l, Col %c   %L lines   (Fundamental)", "template keeps format codes")
  local left, right = H.mode_line()
  H.eq(left, "  50% done", "expanded left")
  H.eq(right, "Ln 1, Col 1   1 lines   (Fundamental)", "expanded right")
end
