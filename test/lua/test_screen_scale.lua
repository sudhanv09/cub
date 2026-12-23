-- 0.4.8: display scale with the real renderer. A window s times as large shows
-- the same rows, bytes and columns as at 1x, clicks hit the same characters, and
-- a live scale change leaves nothing measured at the old scale behind.
local H = dofile("test/lua/helpers.lua")
local screen = require "screen"
local commands = require "commands"
local core = require "core"
local decor = require "decor"
local faces = require "faces"
local fold = require "fold"
local buffer = require "buffer"
local view = require "view"
local window = require "window"
local tabs = require "tabs"
local vars = require "vars"

local SCALES = { 1.25, 1.5, 2 }
local W, Ht = 640, 480
local TMP = "/tmp/cub_test_screen_scale"
os.execute("rm -rf " .. TMP .. " && mkdir -p " .. TMP)

local S = screen.open { width = W, height = Ht, font_px = 16 }

-- Glyph advances are whole pixels, so a cell is s times the 1x cell only at some
-- font sizes. At any other size a row of the larger window holds a different
-- number of columns. Pick a size that scales exactly; line heights, truncated
-- too, may then differ by under a pixel.
local function metrics_at(px)
  core.ui.set_font_size(px)
  return core.ui.metrics()
end
local font_px
for tenth = 160, 600 do
  local px = tenth / 10
  local m1, exact = metrics_at(px), true
  for _, s in ipairs(SCALES) do
    local m = metrics_at(px * s)
    exact = exact and m.char_w == s * m1.char_w and math.abs(m.line_h - s * m1.line_h) < 1
  end
  if exact then
    font_px = px
    break
  end
end
H.ok(font_px, "a font size whose cell scales exactly")
vars.set("font_px", font_px)
core.ui.set_font_size(font_px)
window.layout()

-- Two tabs; folded and wrapped code with accents, CJK, emoji and whitespace marks
-- on the left; a variable pitch buffer with a heading on the right; the minibuffer.
local code = "alpha beta\nCafé e\u{0301} naïve 汉字仮名 😀 end\n"
  .. "a long line that has to wrap: the quick brown fox jumps over the lazy dog and keeps running\n"
  .. "fold head\n  hidden one\n  hidden two\nafter fold\n\ttab and trailing   \n"
local heading = "Heading 汉字 é"
local prose_text = heading .. "\n\nSome prose in a proportional family, with accents like résumé"
  .. " and enough words to wrap twice over in this pane.\n"

H.set_text(code, 0)
local code_buf = H.buf()
local left = H.view()
commands.run("visual_line_mode")
commands.run("whitespace_mode")
vars.set("fill_column", 30)
commands.run("display_fill_column_indicator_mode")
left:sync()
fold.close(left, 3, 5)
faces.define("scale_wavy", { underline = "wavy" }, "Test underline.")
decor.set(code_buf, "scale", { { start = 0, finish = 5, face = "scale_wavy" } })

commands.run("tab_new")
commands.run("tab_previous")
commands.run("split_window_right")
commands.run("other_window")
local prose = buffer.new("prose")
H.view():set_buffer(prose)
buffer.set_current(prose)
local right = H.view()
H.set_text(prose_text, 0)
commands.run("variable_pitch_mode")
commands.run("visual_line_mode")
decor.set(prose, "scale", { { start = 0, finish = #heading, face = "heading" } })
S.keys("M-x")
S.type("tabzz") -- no matching command, so the list does not cover the panes
local mini = view.current()

local function scale_to(s)
  S.set_scale(s, W * s, Ht * s)
  S.step(1000)
end

-- What must not depend on the scale: the dump without its pixel fields.
local function logical(dump)
  return (dump:gsub("^screen [^\n]*\n", "")
    :gsub(" [xyhw]=%-?%d+", "")
    :gsub(" rect=[%d,%-]+", "")
    :gsub(" text=[%d,%-]+", "")
    :gsub(" thumb=[%d+]+", "")
    :gsub(" track=[%d+]+", ""))
end

local function pixels(dump)
  local out = {}
  for line in dump:gsub("^screen [^\n]*\n", ""):gsub('"[^\n]*', ""):gmatch("[^\n]+") do
    for key, list in line:gmatch("(%a+)=([%d,%-]+)") do
      if key == "x" or key == "y" or key == "h" or key == "rect" or key == "text" then
        for n in list:gmatch("%-?%d+") do out[#out + 1] = { v = tonumber(n), line = line } end
      end
    end
  end
  return out
end

S.step(1000)
local base = S.dump()
H.ok(base:find("bar id=", 1, true) and base:find("fold=6", 1, true) and base:find("minibuffer id=", 1, true),
  "the scene has a tab bar, a fold and a minibuffer\n" .. base)
local shot1 = S.shot(TMP .. "/1.png")

for _, s in ipairs(SCALES) do
  scale_to(s)
  local d = S.dump()
  H.eq(logical(d), logical(base), "rows, bytes and columns at scale " .. s)
  -- Positions scale too. Truncated line heights and the whole-pixel advances of
  -- proportional glyphs add up to a few pixels down the screen or along a row.
  local a, b = pixels(base), pixels(d)
  H.eq(#b, #a, "pixel fields at scale " .. s)
  for i = 1, #a do
    H.ok(math.abs(b[i].v - s * a[i].v) <= 8,
      string.format("scale %s: %d is not %s * %d in %s", s, b[i].v, s, a[i].v, b[i].line))
  end
  S.shot(TMP .. "/" .. s .. ".png")
end
scale_to(1)
H.eq(S.dump(), base, "back at 1x the layout is what it was")
H.eq(S.diff(shot1, S.shot(TMP .. "/1-again.png")).diff_pixels, 0, "back at 1x the pixels are what they were")

-- Clicking a character puts point on it, in every window and at every scale.
local function cursor_of(v)
  local section = S.dump():match("id=" .. v.id .. " rect=(.-)\n%a") or ""
  local x, y, h = section:match("cursor pos=%d+ line=%d+ col=%d+ x=(%-?%d+) y=(%-?%d+) h=(%d+)")
  return tonumber(x), tonumber(y), tonumber(h)
end

local function targets(text)
  local out, at = {}, 0
  for ch in text:gmatch("[%z\1-\127\194-\244][\128-\191]*") do
    -- A combining accent is inside its cluster; folded lines are not on screen.
    local hidden = at > (text:find("fold head", 1, true) or #text) + 8
      and at < (text:find("after fold", 1, true) or 1) - 1
    -- Every accented, CJK and emoji character, the tab, and every seventh other.
    local picked = #ch > 1 or ch == "\t" or at % 7 == 0
    if ch ~= "\u{0301}" and not hidden and picked then
      -- `next`: the cluster after it, past a combining accent.
      local after = at + #ch
      if text:find("^\u{0301}", after + 1) then after = after + #"\u{0301}" end
      out[#out + 1] = { pos = at, next = after, ch = ch }
    end
    at = at + #ch
  end
  return out
end

local panes = {
  { name = "code", v = left, list = targets(code) },
  { name = "prose", v = right, list = targets(prose_text) },
  { name = "minibuffer", v = mini, list = targets("tab") },
}

for _, s in ipairs { 1, 1.25, 1.5, 2 } do
  scale_to(s)
  for _, pane in ipairs(panes) do
    -- Measure every character first: a click moves point and the current line.
    local points = {}
    for i, t in ipairs(pane.list) do
      local at = {}
      for k, pos in ipairs { t.pos, t.next } do
        pane.v:set_point(pos)
        S.step(0)
        local x, y, h = cursor_of(pane.v)
        H.ok(x, string.format("scale %s %s: no cursor at %d", s, pane.name, pos))
        at[k] = { x = x, y = y, h = h }
      end
      points[i] = at
    end
    for i, t in ipairs(pane.list) do
      local p, n = points[i][1], points[i][2]
      -- A quarter into the character; a newline or a row's last one has no
      -- neighbour to measure against.
      local dx = (n.y == p.y and n.x > p.x) and math.floor((n.x - p.x) / 4) or 1
      S.step(1000) -- not a double click
      S.click(p.x + dx, p.y + math.floor(p.h / 2))
      H.eq(pane.v:point(), t.pos,
        string.format("scale %s %s: click on %q at %d,%d", s, pane.name, t.ch, p.x + dx, p.y))
    end
  end
end
S.keys("C-g")

-- The second tab's label is hit where it is drawn.
local label_1x
for _, s in ipairs { 1, 1.25, 1.5, 2 } do
  scale_to(s)
  local y = math.floor(core.ui.metrics().line_h / 2)
  local x = 0
  while x < W * s and tabs.at(x, y) ~= 2 do x = x + 1 end
  label_1x = label_1x or x
  H.ok(math.abs(x - s * label_1x) <= 8, "scale " .. s .. ": the second tab label starts at " .. x)
  S.step(1000)
  S.click(x + 1, y)
  H.eq(tabs.index(), 2, "scale " .. s .. ": click on the tab bar")
  commands.run("tab_previous")
end

-- A live change while scrolled sideways shows what a session opened at that
-- scale shows.
window.delete_others()
local long = buffer.new("long")
H.view():set_buffer(long)
buffer.set_current(long)
H.set_text(string.rep("0123456789 汉字 ", 20), 0)
local v = H.view()
local function scrolled_dump()
  v:set_point(150)
  S.step(1000)
  return S.dump()
end
scale_to(1)
scrolled_dump()
H.ok(v.scroll_x > 0, "the long line is scrolled sideways")
scale_to(2)
local live = scrolled_dump()
S.close()
H.eq(core.ui.display_scale(), 1, "close restores scale 1")
v:set_point(0)
v.scroll_x = 0 -- a session that has not scrolled yet
S = screen.open { width = 2 * W, height = 2 * Ht, font_px = font_px, scale = 2 }
H.eq(scrolled_dump(), live, "a live change matches a session opened at 2x")
S.close()
