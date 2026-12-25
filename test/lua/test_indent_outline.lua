-- The indent-outline package: where the lines are, and which one stands out.
local H = dofile("test/lua/helpers.lua")

for _, m in ipairs { "indent-outline", "indent-outline.needs" } do
  local path = "pkgs/" .. m:gsub("%.", "/")
  package.preload["pkgs." .. m] = loadfile(path .. ".lua") or assert(loadfile(path .. "/init.lua"))
end
H.ok(cub.use("indent-outline"), "indent-outline loads")

-- What the view shows, the current line's guides as "┃".
local function screen()
  local v = H.view()
  v:sync()
  local buf = v.buf
  local items = cub.inline.items(v, "indent_outline")
  local current = cub.faces.id("indent_outline_current")
  local out = {}
  for line = 0, buf:line_count() - 1 do
    local s, e = buf:line_bounds(line)
    local row, pos = {}, s
    for _, i in ipairs(items) do
      if i.pos >= s and i.pos <= e then
        if i.pos > pos then
          row[#row + 1] = buf:read(pos, i.pos - pos)
          pos = i.pos
        end
        if i.kind == "hide" then
          pos = i.finish
        else
          row[#row + 1] = i.face == current and i.text:gsub("│", "┃") or i.text
        end
      end
    end
    row[#row + 1] = buf:read(pos, e - pos)
    out[#out + 1] = table.concat(row)
  end
  return table.concat(out, "\n")
end

local function check(text, point, want, msg)
  H.set_text(text, point)
  H.eq(screen(), want, msg)
  H.eq(H.text(), text, "the text is left alone")
end

local code = "a\n  b\n    c\n\n    d\n  e\nf"
-- Point on the last line, under no block.
check(code, #code, "a\n│ b\n│ │ c\n│ │\n│ │ d\n│ e\nf", "a line per level, blank lines too")
-- On a line with a block below it: that block's line stands out.
check(code, 4, "a\n│ b\n│ ┃ c\n│ ┃\n│ ┃ d\n│ e\nf", "the block under point's line")
-- Inside a block: its own line, as far as the block goes.
check(code, 21, "a\n┃ b\n┃ │ c\n┃ │\n┃ │ d\n┃ e\nf", "the block around e")
-- Point on a guide: the text shows, so that the cursor is where it is.
check(code, 8, "a\n│ b\n│   c\n│ ┃\n│ ┃ d\n│ e\nf", "no line under point")
check("a\n  b\n\n  c", 6, "a\n┃ b\n\n┃ c", "nor on an empty line with point on it")

-- The same when only point moves, without a change of the text.
H.set_text("a\n  b\n  c", 9)
H.eq(screen(), "a\n┃ b\n┃ c")
H.view():set_point(2)
H.eq(screen(), "a\n  b\n┃ c", "point moved onto a guide")

-- Odd indentation, tabs, and a tab with two levels in it.
check("a\n   b\n       c", 0, "a\n┃  b\n┃  │   c", "indentation is what it is")
H.buf().locals = H.buf().locals or {}
H.buf().locals.tab_width = 4
check("a\n\tb\n\t\tc", 0, "a\n┃   b\n┃   │   c", "tabs")
check("a\n  b\n\tc", 0, "a\n┃ b\n┃ │ c", "a tab over two levels")
H.buf().locals.tab_width = nil

-- The selection shows the text itself.
H.set_text("a\n  b\n  c", 0)
H.keys("C-space C-n C-n")
H.eq(screen(), "a\n  b\n  c", "no lines in the selection, nor under point after it")
H.keys("C-g")

-- An edit is followed.
H.set_text("a\nb", 0)
H.eq(screen(), "a\nb")
require("edit").insert(H.buf(), 2, "    ")
H.eq(screen(), "a\n┃   b", "after an edit")

-- Off and on again.
cub.commands.run("indent_outline_mode")
H.eq(screen(), "a\n    b", "off")
cub.commands.run("indent_outline_mode")
H.eq(screen(), "a\n┃   b", "on")

-- Scrolled far down: what the screen is indented under is found above it.
H.set_text("a\n  b\n" .. string.rep("    c\n", 500) .. "d", 0)
H.view():set_point(H.buf():line_to_byte(400) + 4)
H.view().scroll_line = 390
H.view():sync()
local far = H.buf():line_to_byte(400)
local at = {}
for _, i in ipairs(cub.inline.items(H.view(), "indent_outline")) do
  if i.kind == "at" and i.pos >= far and i.pos < far + 6 then at[#at + 1] = i.pos - far end
end
H.eq(table.concat(at, " "), "0 2", "both levels of a line far from where they start")
