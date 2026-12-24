-- doc benchmark (Org sections). Run from repo root after `c3c build`:
--   ./build/cub --batch bench/doc.lua
local doc = require "doc"
local core = require "core"
local edit = require "edit"
local bufmod = require "buffer"
local timer = require "timer"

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

-- 1. open (split only; no bodies parsed)
local best = math.huge
for _ = 1, 7 do
  local t = os.clock()
  local tree = doc.parse(text, "org")
  local ms = (os.clock() - t) * 1000
  if ms < best then best = ms end
  assert(#tree.sections == 5001, "sections " .. #tree.sections)
end
print(string.format("open 1 MB / %d headings: %.3f ms (best of 7)", 5000, best))

-- 2. sliced all-section parse: measure each event slice with a 2 ms budget
local job = doc.parse_sliced(text, "org", {})
local slices, max_step, total = 0, 0, 0
while not job.done do
  local t = os.clock()
  job:step(2)
  local ms = (os.clock() - t) * 1000
  slices = slices + 1
  total = total + ms
  if ms > max_step then max_step = ms end
end
print(string.format("sliced parse: %.3f ms total, %d events, max event %.3f ms", total, slices, max_step))

-- 3. one typed letter, including parsing its section again
local b = bufmod.new("bench.org", { hidden = true })
core.buf.insert(b.id, 0, text)
local d = doc.for_buffer(b)
local tree = d:tree()
local pos = math.floor(#text / 2)
local N = 200
local t0 = os.clock()
for _ = 1, N do
  edit.insert(b, pos, "x")
  tree = d:tree()
  local sec = tree:section_at(pos)
  tree:blocks(sec) -- small section parses synchronously here
end
print(string.format("typed letter incl. section parse: %.4f ms/edit average (%d edits)", (os.clock() - t0) * 1000 / N, N))

-- 4. Enter and heading-line deletion
local function fresh_buf()
  local bb = bufmod.new("bench2.org", { hidden = true })
  core.buf.insert(bb.id, 0, text)
  local dd = doc.for_buffer(bb)
  dd:tree()
  return bb, dd
end
local bb1, dd1 = fresh_buf()
local N2 = 100
local pos2 = math.floor(#text / 3)
t0 = os.clock()
for _ = 1, N2 do
  edit.insert(bb1, pos2, "\n")
  local tr = dd1:tree()
  local sec = tr:section_at(pos2)
  tr:blocks(sec)
end
print(string.format("Enter incl. section parse: %.4f ms/edit average (%d)", (os.clock() - t0) * 1000 / N2, N2))

local bb2, dd2 = fresh_buf()
local N3 = 50
-- locate a heading line range near the middle
local tr2 = dd2:tree()
local target_sec = tr2:section_at(math.floor(#text / 2))
local hs = tr2:start_of(target_sec)
local he = hs + target_sec.heading_bytes
t0 = os.clock()
for i = 1, N3 do
  -- insert a heading line, then time deleting it
  edit.insert(bb2, hs, "* Temp\n")
  local tr = dd2:tree()
  local sec = tr:section_at(hs)
  tr:blocks(sec)
  local tdel = os.clock()
  edit.delete(bb2, hs, hs + 7)
  tr = dd2:tree()
  sec = tr:section_at(hs)
  tr:blocks(sec)
  -- accumulate only deletion time outside loop? measured below simply overwritten
  if i == N3 then end
end
print(string.format("heading delete + parse (%.0f cycles, incl. untimed setup): see per-delete below", N3))
-- clean per-delete measurement
local bb3, dd3 = fresh_buf()
local tr3 = dd3:tree()
local ts3 = tr3:section_at(math.floor(#text / 2))
local hs3 = tr3:start_of(ts3)
edit.insert(bb3, hs3, "* Temp\n")
dd3:tree()
local tdel0 = os.clock()
for _ = 1, N3 do
  edit.delete(bb3, hs3, hs3 + 7)
  local tr = dd3:tree()
  local sec = tr:section_at(hs3)
  tr:blocks(sec)
  edit.insert(bb3, hs3, "* Temp\n")
  dd3:tree()
end
print(string.format("heading delete incl. section parse: %.4f ms average (%d)", (os.clock() - tdel0) * 1000 / N3, N3))

-- 5. a single 2 MB section: timer slices and a typed letter must be <= 4 ms
local bigparts = { "* Big\n" }
local blen = #bigparts[1]
local bi = 0
local bigunit = "A paragraph line with *bold* and a link https://example.org/x.\n"
while blen < 2 * 1024 * 1024 do
  bi = bi + 1
  local l = bi .. " " .. bigunit
  bigparts[#bigparts + 1] = l
  blen = blen + #l
end
local bigtext = table.concat(bigparts)
local bb = bufmod.new("big.org", { hidden = true })
core.buf.insert(bb.id, 0, bigtext)
local dbig = doc.for_buffer(bb)
local btree = dbig:tree()
local bsec = btree.sections[1]
assert(bsec.length > 2 * 1024 * 1024)
local prev, stale = btree:blocks(bsec)
assert(prev == nil and bsec.parsing and not bsec.ready)
local tslices, tmax, ttotal = 0, 0, 0
local now = core.sys.now()
while bsec.parsing do
  local t = os.clock()
  timer.fire(now + 100000)
  local ms = (os.clock() - t) * 1000
  tslices = tslices + 1
  ttotal = ttotal + ms
  if ms > tmax then tmax = ms end
  assert(ms <= 4, "timer slice over 4 ms: " .. ms)
end
assert(bsec.ready and #bsec.blocks > 0)
local oldblocks = bsec.blocks
print(string.format("2 MB single section parsed: %.3f ms total, %d timer slices, max %.3f ms",
  ttotal, tslices, tmax))

local bpos = math.floor(#bigtext / 2)
local tedit = os.clock()
edit.insert(bb, bpos, "x")
local edit_ms = (os.clock() - tedit) * 1000
assert(edit_ms <= 4, "letter event over 4 ms: " .. edit_ms)
local tedge = dbig:tree()
local nsec = tedge:section_at(bpos)
local pblocks, pstale = tedge:blocks(nsec)
assert(pblocks == oldblocks and pstale == true and nsec.parsing, "previous blocks + flag after edit")
print(string.format("letter typed in 2 MB section: %.3f ms event", edit_ms))
local rslices, rmax, rtotal = 0, 0, 0
now = core.sys.now()
while nsec.parsing do
  local t = os.clock()
  timer.fire(now + 100000)
  local ms = (os.clock() - t) * 1000
  rslices = rslices + 1
  rtotal = rtotal + ms
  if ms > rmax then rmax = ms end
  assert(ms <= 4, "reparse timer slice over 4 ms: " .. ms)
end
assert(nsec.ready and nsec.blocks ~= nil)
print(string.format("2 MB section reparse after letter: %.3f ms total, %d slices, max %.3f ms",
  rtotal, rslices, rmax))
