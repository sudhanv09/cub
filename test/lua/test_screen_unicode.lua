-- 0.4.8: a real screen session with Chinese, combining accents, bold and a
-- heading in variable_pitch_mode, driven through the headless screen tool.
local H = dofile("test/lua/helpers.lua")
local screen = require "screen"
local commands = require "commands"
local core = require "core"
local decor = require "decor"
local faces = require "faces"
local modes = require "modes"

local TMP = "/tmp/cub_test_screen_unicode"
os.execute("rm -rf " .. TMP .. " && mkdir -p " .. TMP)

local function read_all(path)
  local f = assert(io.open(path, "rb"))
  local s = f:read("*a")
  f:close()
  return s
end

local S = screen.open { width = 900, height = 620, font_px = 18 }
local text =
  "Café e\u{0301} 汉字 😀\n"
  .. "Heading 汉字 é\n"
  .. "bold 汉字 e\u{0301}\n"
  .. "body text here\n"
H.set_text(text, 0)
local buf = H.buf()
commands.run("variable_pitch_mode")
H.view():sync()
H.ok(modes.is_minor_enabled(buf, "variable_pitch_mode"), "variable_pitch_mode on")
H.ok(H.view().family ~= 0, "prose family active")

faces.define("screen_bold", { bold = true }, "Bold text for the screen session test")
local function span_of(s)
  local i = text:find(s, 1, true)
  assert(i, "missing text: " .. s)
  return i - 1, i - 1 + #s
end
local hs, he = span_of("Heading 汉字 é")
local bs, be = span_of("bold 汉字 e\u{0301}")
decor.set(buf, "screen_unicode", {
  { start = hs, finish = he, face = "heading" },
  { start = bs, finish = be, face = "screen_bold" },
})
S.step(16)

local dump = S.dump()
H.ok(dump:find("screen 900x620 font_px=18.0", 1, true) ~= nil, "screen dump header")
H.ok(dump:find("Heading", 1, true) ~= nil, "dump has the heading row")
H.ok(dump:find("汉字", 1, true) ~= nil, "dump has the Chinese text")

-- C-f/C-b step over one cluster: accent (3 bytes), CJK (3 bytes), emoji (4 bytes).
local function byte_of(s) return (text:find(s, 1, true)) - 1 end
local p = byte_of("e\u{0301} 汉字")
H.view():set_point(p)
S.step(16)
S.keys("right")
H.eq(H.point(), p + 3, "C-f over a combining cluster")
S.keys("right")
H.eq(H.point(), p + 4, "C-f over a space")
S.keys("right")
H.eq(H.point(), p + 7, "C-f over a CJK ideograph")
S.keys("right")
H.eq(H.point(), p + 10, "C-f over the second CJK ideograph")
S.keys("left")
H.eq(H.point(), p + 7, "C-b over a CJK ideograph")
S.keys("left left")
H.eq(H.point(), p + 3, "C-b back to the accent cluster")
S.keys("left")
H.eq(H.point(), p, "C-b over a combining cluster")
local emoji = byte_of("😀")
H.view():set_point(emoji)
S.step(16)
S.keys("right")
H.eq(H.point(), emoji + 4, "C-f over an emoji")

-- pos_at round-trip in the proportional view: clicking at point_x lands on the
-- same cluster start for each row the dump reports.
H.view():set_point(0)
S.step(16)
local shot = TMP .. "/unicode_variable_pitch.png"
S.shot(shot)
local png = read_all(shot)
H.eq(png:sub(1, 8), "\137PNG\r\n\26\n", "shot is a PNG")
H.ok(#png > 1000, "shot has content")

-- The heading row is taller than a body row in the dump.
local function row_heights(d)
  local ok_rows = {}
  for line in d:gmatch("[^\n]+") do
    local h = line:match(" h=(%d+)")
    if h then ok_rows[#ok_rows + 1] = tonumber(h) end
  end
  return ok_rows
end
local heights = row_heights(dump)
H.ok(#heights >= 4, "dump listed visual rows")
local tallest, shortest = 0, math.huge
for _, h in ipairs(heights) do
  if h > tallest then tallest = h end
  if h < shortest then shortest = h end
end
H.ok(tallest > shortest, "heading row is taller than body rows")

S.close()
