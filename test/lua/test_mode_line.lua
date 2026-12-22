-- Mode line segments: read-only, scroll position, region size, tab columns and segments
-- registered by other modules.
local H = dofile("test/lua/helpers.lua")
local modes = require "modes"
local echo = require "echo"
local window = require "window"

local function mode_line()
  H.view():sync()
  return H.mode_line()
end

local function lines(n)
  local out = {}
  for i = 1, n do out[i] = "line" .. i end
  return table.concat(out, "\n")
end

-- Status flags.
H.set_text("abc", 0)
local buf = H.buf()
H.eq((mode_line()), "  " .. buf.name, "clean")
buf.read_only = true
H.eq((mode_line()), "%% " .. buf.name, "read-only")
buf.read_only = false
H.type("x")
H.eq((mode_line()), "* " .. buf.name, "modified")
H.keys("C-x C-q")
H.eq((mode_line()), "%* " .. buf.name, "read-only and modified")
H.keys("C-x C-q")

-- Scroll position follows the view without a new template.
H.set_text(lines(200), 0)
window.layout()
local v = H.view()
local function position()
  local _, right = mode_line()
  return right:match("^Ln %d+, Col %d+   (%S+)")
end
H.eq(position(), "Top")
local template = v.mode_right
v:scroll(100)
local percent = position()
H.ok(percent:match("^%d+%%$"), "percentage in the middle: " .. percent)
H.ok(math.abs(tonumber(percent:sub(1, -2)) - 50) <= 3, "about half is above: " .. percent)
H.eq(v.mode_right, template, "the template does not change while scrolling")
H.keys("M->")
H.eq(position(), "Bot")
H.set_text("a\nb", 0)
H.eq(position(), "All")

-- %c is the display column.
H.set_text("\t\tx", 2)
local _, right = mode_line()
H.ok(right:find("Col 5 ", 1, true), "two tabs of width 2: " .. right)

-- Active region size.
H.set_text("aé b\ncd\nef", 0)
H.keys("C-space C-f C-f")
_, right = mode_line()
H.ok(right:find("2 chars", 1, true) and not right:find("lines,", 1, true), right)
H.keys("C-n")
_, right = mode_line()
H.ok(right:find("2 lines, 7 chars", 1, true), right)
H.keys("C-g")
_, right = mode_line()
H.ok(not right:find("chars", 1, true), "no region: " .. right)

-- Registered segments are ordered, joined, and may be absent; a raising one is left out.
local state = "Def"
local calls = 0
modes.define_segment("test_macro", "right", 45, function() return state end)
modes.define_segment("test_broken", "left", 15, function()
  calls = calls + 1
  error("boom")
end)
modes.define_segment("test_name", "left", 15, function(view) return "<" .. view.buf.name .. ">" end)
H.set_text("abc", 0)
local left
left, right = mode_line()
H.eq(left, "  <" .. H.buf().name .. "> " .. H.buf().name, "left side around the broken segment")
H.eq(right, "Ln 1, Col 1   All   1 lines   Def   (Fundamental)", "placed by order")
H.ok(echo.last:find("test_broken", 1, true) and echo.last_error, "reported: " .. tostring(echo.last))
echo.clear()
state = nil
modes.update_mode_line()
left, right = mode_line()
H.eq(right, "Ln 1, Col 1   All   1 lines   (Fundamental)", "a segment returning nil takes no room")
H.ok(calls > 1, "broken segment retried")
H.ok(echo.last ~= nil and not echo.last:find("test_broken", 1, true), "but reported once")

-- Redefining replaces.
modes.define_segment("test_name", "right", 95, function() return "end%%" end)
left, right = mode_line()
H.eq(left, "  " .. H.buf().name)
H.ok(right:find("(Fundamental)   end%", 1, true), right)
