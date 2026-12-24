-- doc parse/slice/edit benchmark. Run from repo root after `c3c build`:
--   ./build/cub --batch bench/doc.lua
local doc = require "doc"

local function make_org(target_bytes, headings)
  local parts, n = { "#+TITLE: Bench\n" }, 0
  for h = 1, headings do
    local s = string.format("* Heading %d :tag:\n", h)
    local body = ("Paragraph text with *bold* and /italic/ and [[https://example.org][a link]] "):rep(4) .. "\n"
    local block = s .. body
    n = n + #block
    parts[#parts + 1] = block
    if n >= target_bytes then break end
  end
  local out = table.concat(parts)
  while #out < target_bytes do out = out .. out end
  return out:sub(1, target_bytes)
end

local text = make_org(1024 * 1024, 5000)
local reps = 5
local best = math.huge
for _ = 1, reps do
  local t = os.clock()
  local tree = doc.parse(text, "org")
  local ms = (os.clock() - t) * 1000
  if ms < best then best = ms end
  assert(#tree.blocks > 0)
end
print(string.format("1 MB Org parse: %.3f ms (best of %d)", best, reps))

local job = doc.parse_sliced(text, "org", {})
local slices, max_slice, total = 0, 0, 0
while not job.done do
  local t = os.clock()
  job:step(4)
  local ms = (os.clock() - t) * 1000
  slices = slices + 1
  total = total + ms
  if ms > max_slice then max_slice = ms end
end
print(string.format("sliced parse: %.3f ms total, %d slices, max %.3f ms", total, slices, max_slice))

-- one typed letter in the middle of the file
local bufmod = require "buffer"
local b = bufmod.new("bench.org", { hidden = true })
local core = require "core"
local cbuf = core.buf
cbuf.insert(b.id, 0, text)
local d = doc.for_buffer(b)
d:tree()
local pos = math.floor(#text / 2)
local N = 100
local t = os.clock()
for i = 1, N do
  require("edit").insert(b, pos, "x")
  -- for_buffer currently reparses on demand when the tree is asked for
  d:tree()
end
local ms = (os.clock() - t) * 1000 / N
print(string.format("typed letter (full reparse fallback): %.3f ms/edit average over %d", ms, N))
