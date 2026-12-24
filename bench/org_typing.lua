-- Org-mode typing benchmark: a letter typed in a 1 MB Org file with colours on.
-- Run from the repo root after `c3c build`:
--   ./build/cub --batch bench/org_typing.lua
local H = dofile("test/lua/helpers.lua")
local core = require "core"
local modes = require "modes"

local function make_org(target_bytes, headings)
  local unit = "Paragraph text with *bold* and /italic/ and [[https://example.org][a link]] "
  local body = unit:rep(4):sub(1, 205) .. "\n"
  local parts, n = { "#+TITLE: Bench\n" }, 0
  for h = 1, headings do
    local block = string.format("* Heading %d :tag:\n", h) .. body
    parts[#parts + 1] = block
    n = n + #block
  end
  return table.concat(parts)
end

local text = make_org(1024 * 1024, 5000)
assert(#text >= 1024 * 1024)

local buf, v = H.buf(), H.view()
buf.name = "bench.org"
modes.set_major(buf, "org-mode")
H.set_text(text, 0)
-- Put point in the middle of the first heading body so the view is warm.
local line = buf:byte_to_line(math.floor(buf:len() / 2))
v:set_point(buf:line_to_byte(line) + 4)
v:sync()

local N = 300
local t0 = core.sys.now()
for _ = 1, N do H.type("a") end
local dt = core.sys.now() - t0
local avg_ms = dt / N
print(string.format("org typing on 1 MB (%d headings): %.3f ms/keystroke (%d keystrokes in %.1f ms)",
  5000, avg_ms, N, dt))
assert(avg_ms < 1.0, "typing in a 1 MB Org file exceeds 1 ms per keystroke")
