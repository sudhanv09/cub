-- Markdown typing benchmark: a letter typed in a 1 MB Markdown file with doc-model
-- colours on (the no-tree-sitter fallback).  Run from repo root:
--   ./build/cub --batch bench/markdown_typing.lua
local H = dofile("test/lua/helpers.lua")
local core = require "core"
local modes = require "modes"
local buffer = require "buffer"
local view = require "view"
local treesit = require "treesit"

local function make_md(target_bytes, headings)
  local parts, n = { "Preamble paragraph with *em* and `code`.\n\n" }, 0
  local unit = "Paragraph text with **bold**, *italic*, ~~strike~~ and [link](https://example.org).\n\n"
  for h = 1, headings do
    local block = string.format("## Heading %d\n\n%s", h, unit:rep(3))
    parts[#parts + 1] = block
    n = n + #block
  end
  return table.concat(parts)
end

local text = make_md(1024 * 1024, 5000)
assert(#text >= 1024 * 1024)

local b = buffer.new("bench.md")
view.current():set_buffer(b)
buffer.set_current(b)
modes.set_major(b, "markdown-mode")
H.set_text(text, 0)
if b.treesit_lang then treesit.detach(b) end
local line = b:byte_to_line(math.floor(b:len() / 2))
view.current():set_point(b:line_to_byte(line) + 4)
view.current():sync()

local N = 300
local t0 = core.sys.now()
for _ = 1, N do H.type("a") end
local dt = core.sys.now() - t0
local avg_ms = dt / N
print(string.format("markdown typing on 1 MB (%d headings, doc model): %.3f ms/keystroke (%d keystrokes in %.1f ms)",
  5000, avg_ms, N, dt))
assert(avg_ms < 1.0, "typing in a 1 MB Markdown file exceeds 1 ms per keystroke")
