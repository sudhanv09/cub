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

-- 6. Markdown: 1 MB, 5000 headings.  Open <= 10 ms, ordinary letter and
-- Enter <= 0.1 ms average, no event or timer slice over 4 ms, and typing a
-- fence at the very top settles in slices after an under-4 ms event.
local function make_markdown(target_bytes, headings)
  local body = "Paragraph text with *bold* and [link](https://example.org) and `code` " .. string.rep("filler ", 20) .. "x.\n"
  local parts, n = {}, 0
  for h = 1, headings do
    local block = string.format("# Heading %d\n", h) .. body
    parts[#parts + 1] = block
    n = n + #block
  end
  return table.concat(parts)
end

local mdtext = make_markdown(1024 * 1024, 5000)
assert(#mdtext >= 1024 * 1024)

local mdopen = math.huge
require "doc.markdown"
for _ = 1, 7 do
  local t = os.clock()
  local mt = doc.parse(mdtext, "markdown")
  local ms = (os.clock() - t) * 1000
  if ms < mdopen then mdopen = ms end
  assert(#mt.sections == 5000, "markdown sections " .. #mt.sections)
end
assert(mdopen <= 10, string.format("markdown open over 10 ms: %.3f", mdopen))
print(string.format("markdown open 1 MB / 5000 headings: %.3f ms (best of 7)", mdopen))

local mdbuf = bufmod.new("bench.md", { hidden = true })
core.buf.insert(mdbuf.id, 0, mdtext)
local mdd = doc.for_buffer(mdbuf, { format = "markdown" })
local mdtr = mdd:tree()
if mdtr.pending_resplit then mdtr:finish_pending() end

-- gather 200 body insertion points (line start + 20), from the end backwards
local body_positions = {}
local p = 1
while #body_positions < 200 do
  local nl = mdtext:find("\n", p, true)
  if not nl then break end
  local next_nl = mdtext:find("\n", nl + 1, true)
  -- second line of each 2-line section is a paragraph body
  body_positions[#body_positions + 1] = nl + 1
  p = (next_nl and next_nl + 1) or (#mdtext + 1)
end
collectgarbage()
local md_letter_total = 0
for i = 200, 1, -1 do
  local pos = body_positions[i] + 20
  local t = os.clock()
  edit.insert(mdbuf, pos, "x")
  md_letter_total = md_letter_total + (os.clock() - t) * 1000
  if mdtr.pending_resplit then error("markdown letter scan did not settle in first slice") end
end
local md_letter = md_letter_total / 200
assert(md_letter <= 0.1, string.format("markdown letter avg over 0.1 ms: %.4f", md_letter))
print(string.format("markdown typed letter: %.4f ms/edit average (200 edits)", md_letter))

-- Enter at a body line position in 100 different sections (fresh buffer)
local enter_buf = bufmod.new("bench_enter.md", { hidden = true })
core.buf.insert(enter_buf.id, 0, mdtext)
local enter_doc = doc.for_buffer(enter_buf, { format = "markdown" })
local mdtr2 = enter_doc:tree()
if mdtr2.pending_resplit then mdtr2:finish_pending() end
local enter_positions = {}
local p2 = 1
while #enter_positions < 100 do
  local nl = mdtext:find("\n", p2, true)
  if not nl then break end
  local next_nl = mdtext:find("\n", nl + 1, true)
  enter_positions[#enter_positions + 1] = nl + 1 + 30
  p2 = (next_nl and next_nl + 1) or (#mdtext + 1)
end
collectgarbage()
local md_enter_total = 0
for i = 100, 1, -1 do
  local pos = enter_positions[i]
  local t = os.clock()
  edit.insert(enter_buf, pos, "\n")
  md_enter_total = md_enter_total + (os.clock() - t) * 1000
  if mdtr2.pending_resplit then error("markdown Enter scan did not settle in first slice") end
end
local md_enter = md_enter_total / 100
assert(md_enter <= 0.1, string.format("markdown Enter avg over 0.1 ms: %.4f", md_enter))
print(string.format("markdown Enter: %.4f ms/edit average (100 edits)", md_enter))

-- Worst case: type a fence at the very top of the 1 MB file.
local fence_buf = bufmod.new("bench2.md", { hidden = true })
core.buf.insert(fence_buf.id, 0, mdtext)
local fdoc = doc.for_buffer(fence_buf, { format = "markdown" })
local ftree = fdoc:tree()
if ftree.pending_resplit then ftree:finish_pending() end
collectgarbage()
local t_event = os.clock()
edit.insert(fence_buf, 0, "```\n")
local fence_event = (os.clock() - t_event) * 1000
assert(fence_event <= 4, string.format("markdown fence event over 4 ms: %.3f", fence_event))
local fnow = core.sys.now() + 100000
local fslices, fmax, ftotal = 0, 0, 0
while ftree.pending_resplit do
  local t = os.clock()
  timer.fire(fnow); fnow = fnow + 100000
  local ms = (os.clock() - t) * 1000
  fslices = fslices + 1; ftotal = ftotal + ms
  if ms > fmax then fmax = ms end
  assert(ms <= 4, string.format("markdown resplit slice over 4 ms: %.3f", ms))
end
assert(#ftree.sections >= 1 and ftree.sections[1].length > 1024 * 1024 - 100)
-- The merged fenced section now parses in sliced section jobs.
ftree:blocks(ftree.sections[1])
local pslices, pmax, ptotal = 0, 0, 0
while ftree.sections[1].parsing do
  local t = os.clock()
  timer.fire(fnow); fnow = fnow + 100000
  local ms = (os.clock() - t) * 1000
  pslices = pslices + 1; ptotal = ptotal + ms
  if ms > pmax then pmax = ms end
  assert(ms <= 4, string.format("markdown parse slice over 4 ms: %.3f", ms))
end
assert(ftree.sections[1].ready)
print(string.format("markdown fence at top: event %.3f ms; resplit %d slices %.3f ms max %.3f; parse %d slices %.3f ms max %.3f",
  fence_event, fslices, ftotal, fmax, pslices, ptotal, pmax))
