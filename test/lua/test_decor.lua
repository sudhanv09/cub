local H = dofile("test/lua/helpers.lua")
local core = require "core"
local decor = require "decor"
local faces = require "faces"
local edit = require "edit"

local lines = {}
for i = 0, 199 do lines[#lines + 1] = string.format("line %03d", i) end
H.set_text(table.concat(lines, "\n"), 0) -- every line is 9 bytes with its newline
local buf, v = H.buf(), H.view()
local function at(line, col) return line * 9 + (col or 0) end
local MATCH, ERR = faces.id("match"), faces.id("error")

local function fails(pat, fn)
  local ok, err = pcall(fn)
  H.ok(not ok, "expected error " .. pat)
  H.ok(tostring(err):match(pat), "error message: " .. tostring(err))
end

-- Capture pushes instead of calling C3.
local real_set_spans = core.ui.set_spans
local calls = {}
core.ui.set_spans = function(view_id, arr, n)
  local copy = {}
  for i = 0, n - 1 do
    local s = arr[i]
    copy[#copy + 1] = { start = tonumber(s.start), finish = tonumber(s["end"]), face = s.face, priority = s.priority }
  end
  calls[#calls + 1] = { view = view_id, n = n, spans = copy }
end
local function push()
  local before = #calls
  decor.slice_and_push(v)
  if #calls == before then return nil end
  return calls[#calls]
end
local function find(spans, start, finish)
  for i, s in ipairs(spans) do
    if s.start == start and s.finish == finish then return s, i end
  end
end

-- set / spans / namespaces / clear
decor.set(buf, "a", { { start = at(1), finish = at(1, 4), face = "match" }, { start = at(0), finish = at(0, 2), face = ERR, priority = 7 } },
  { priority = 5 })
local got = decor.spans(buf, "a")
H.eq(#got, 2, "two spans")
H.eq(got[1].start, at(0), "sorted by start"); H.eq(got[1].face, ERR, "id face"); H.eq(got[1].priority, 7, "override")
H.eq(got[2].face, MATCH, "name resolved"); H.eq(got[2].priority, nil, "namespace default")
decor.set(buf, "b", {})
H.eq(table.concat(decor.namespaces(buf), ","), "a,b", "creation order")
decor.set(buf, "a", { { start = 0, finish = 0, face = "match" } })
H.eq(#decor.spans(buf, "a"), 0, "empty span dropped")
H.eq(table.concat(decor.namespaces(buf), ","), "a,b", "reset keeps order")
fails("unknown face", function() decor.set(buf, "a", { { start = 0, finish = 1, face = "nope" } }) end)
fails("out of range", function() decor.set(buf, "a", { { start = 0, finish = buf:len() + 1, face = "match" } }) end)
fails("out of range", function() decor.set(buf, "a", { { start = 5, finish = 4, face = "match" } }) end)
fails("face id", function() decor.set(buf, "a", { { start = 0, finish = 1, face = 300 } }) end)
fails("integer", function() decor.set(buf, "a", { { start = 0.5, finish = 1, face = 1 } }) end)
decor.set(buf, "a", { { start = 0, finish = 2, face = "match" } })
fails("unknown face", function() decor.set(buf, "a", { { start = 0, finish = 1, face = "nope" } }) end)
H.eq(#decor.spans(buf, "a"), 1, "failed set keeps content")
decor.clear(buf, "b")
H.eq(table.concat(decor.namespaces(buf), ","), "a", "cleared")
H.eq(#decor.spans(buf, "b"), 0, "cleared spans")
decor.clear(buf, "a")
H.eq(#decor.namespaces(buf), 0, "all cleared")

-- replace_range: only overlapping spans go (single-line and multi-line)
decor.set(buf, "r", {
  { start = at(3), finish = at(3, 3), face = "match" },
  { start = at(3, 5), finish = at(3, 8), face = "match" },
  { start = at(4), finish = at(4, 3), face = "match" },
  { start = at(2), finish = at(5), face = "match" },
  { start = at(9), finish = at(12), face = "match" },
})
decor.replace_range(buf, "r", at(3, 4), at(4, 1), { { start = at(3, 6), finish = at(3, 7), face = "error" } })
got = decor.spans(buf, "r")
H.eq(#got, 3, "replace_range count")
H.ok(find(got, at(3), at(3, 3)), "before range kept")
H.ok(find(got, at(9), at(12)), "multi-line outside kept")
H.eq(find(got, at(3, 6), at(3, 7)).face, ERR, "new span added")
decor.clear(buf, "r")

-- slice: multi-line span from above the viewport, off-screen spans excluded
local vis = v:visible_lines()
H.ok(vis > 5 and vis < 150, "visible lines " .. vis)
v.scroll_line = 20
decor.set(buf, "s", {
  { start = at(0), finish = at(0, 4), face = "match" },             -- above
  { start = at(10), finish = at(22, 3), face = "match" },           -- multi-line into view
  { start = at(21), finish = at(21, 5), face = "error" },           -- visible
  { start = at(20 + vis + 5), finish = at(20 + vis + 5, 3), face = "match" }, -- below
  { start = at(30 + vis), finish = at(40 + vis), face = "match" },  -- multi-line below
})
local c = push()
H.ok(c, "pushed")
H.eq(c.view, v.id, "view id")
H.eq(c.n, 2, "visible spans only")
H.ok(find(c.spans, at(10), at(22, 3)), "multi-line above viewport")
H.ok(find(c.spans, at(21), at(21, 5)), "visible span")

-- memoization
H.eq(push(), nil, "unchanged: no push")
v.scroll_line = 21
H.ok(push(), "scroll pushes")
H.eq(push(), nil, "memoized again")
decor.set(buf, "s", {})
c = push()
H.eq(c.n, 0, "emptied: one empty push")
decor.set(buf, "s", {})
H.eq(push(), nil, "still empty: no push")

-- equal priorities: namespace creation order, then view namespaces; overrides
v.scroll_line = 0
decor.set(buf, "s", { { start = 0, finish = 5, face = "match" }, { start = 0, finish = 5, face = "error", priority = 3 } })
decor.set(buf, "t", { { start = 0, finish = 5, face = "error" } })
decor.set(v, "vs", { { start = 1, finish = 4, face = "link" } }, { priority = 1 })
c = push()
H.eq(c.n, 4, "four spans")
H.eq(c.spans[1].face, MATCH, "first namespace first"); H.eq(c.spans[1].priority, 0, "ns priority")
H.eq(c.spans[2].priority, 3, "span override")
H.eq(c.spans[3].face, ERR, "second namespace")
H.eq(c.spans[4].face, faces.id("link"), "view namespace last"); H.eq(c.spans[4].priority, 1, "view ns priority")
decor.set(buf, "s", { { start = 6, finish = 7, face = "match" } })
H.eq(push().spans[1].priority, 0, "priority kept across sets")
decor.set(buf, "t", { { start = 0, finish = 5, face = "error" } }, { priority = 9 })
decor.set(buf, "t", { { start = 0, finish = 5, face = "error" } })
H.eq(find(push().spans, 0, 5).priority, 9, "explicit priority kept")
decor.clear(buf, "s"); decor.clear(buf, "t"); decor.clear(v, "vs")

-- within a namespace, set order survives mixing single- and multi-line spans
decor.set(buf, "o", { { start = at(1), finish = at(3), face = "match" }, { start = at(1), finish = at(1, 4), face = "error" } })
c = push()
H.eq(c.spans[1].face, MATCH, "multi first (set order)"); H.eq(c.spans[2].face, ERR, "single second")
decor.clear(buf, "o")

-- overlap cap: 40 spans over one range keep the 32 highest priorities
local many = {}
for i = 1, 40 do
  local p = (i * 7) % 40 + 1 -- 1..40 shuffled
  many[i] = { start = at(2), finish = at(2, 6), face = "match", priority = p }
end
many[41] = { start = at(5), finish = at(5, 2), face = "error", priority = -5 }
decor.set(buf, "cap", many)
c = push()
H.eq(c.n, 33, "32 capped + 1 elsewhere")
local low = math.huge
for _, s in ipairs(c.spans) do
  if s.start == at(2) then low = math.min(low, s.priority) end
end
H.eq(low, 9, "lowest kept priority")
H.ok(find(c.spans, at(5), at(5, 2)), "non-overlapping low span kept")
-- staggered overlap: verify <= 32 covering any byte, and the kept order is collection order
many = {}
for i = 1, 60 do many[i] = { start = at(1) + i, finish = at(1) + i + 40, face = "match", priority = i % 5 } end
decor.set(buf, "cap", many)
c = push()
local events = {}
for _, s in ipairs(c.spans) do
  events[#events + 1] = { s.start, 1 }
  events[#events + 1] = { s.finish, -1 }
end
table.sort(events, function(a, b) if a[1] ~= b[1] then return a[1] < b[1] end return a[2] < b[2] end)
local depth, peak = 0, 0
for _, e in ipairs(events) do depth = depth + e[2]; peak = math.max(peak, depth) end
H.ok(peak <= 32 and peak > 20, "peak overlap " .. peak)
for i = 2, #c.spans do H.ok(c.spans[i - 1].start < c.spans[i].start, "collection order kept") end
decor.clear(buf, "cap")

-- edits: shift, drop, bucket re-key, on_invalidate
local inv = {}
decor.set(buf, "e", {
  { start = at(1, 2), finish = at(1, 5), face = "match" },
  { start = at(50, 1), finish = at(50, 4), face = "error" },
  { start = at(60), finish = at(62, 2), face = "match" },
}, { on_invalidate = function(b, s, f) inv[#inv + 1] = { b, s, f } end })
decor.set(v, "view_ns", { { start = at(50, 1), finish = at(50, 4), face = "link" } })
edit.insert(buf, at(0), "xx")
H.eq(#inv, 1, "on_invalidate called"); H.eq(inv[1][1], buf, "inv buf")
H.eq(inv[1][2], at(0), "inv start"); H.eq(inv[1][3], at(0) + 2, "inv finish")
got = decor.spans(buf, "e")
H.eq(got[1].start, at(1, 4), "insert before shifts"); H.eq(got[1].finish, at(1, 7), "finish shifted")
H.eq(decor.spans(v, "view_ns")[1].start, at(50, 1), "view namespace not shifted")
edit.insert(buf, at(1, 7), "!")
got = decor.spans(buf, "e")
H.eq(#got, 2, "insert touching drops")
H.eq(got[1].start, at(50, 4), "later span shifted by both inserts")
-- delete lines 10..19: the line-50 span is now on line 40
inv = {}
edit.delete(buf, at(10, 3), at(20, 3))
H.eq(inv[1][2], at(10, 3), "delete inv start"); H.eq(inv[1][3], at(10, 3), "delete inv finish")
got = decor.spans(buf, "e")
H.eq(got[1].start, at(40, 4), "shifted after delete")
H.eq(buf:byte_to_line(got[1].start), 40, "on line 40")
H.eq(got[2].start, at(50, 3), "multi-line shifted")
decor.clear(v, "view_ns")
v.scroll_line = 39
c = push()
H.ok(find(c.spans, at(40, 4), at(40, 7)), "re-keyed bucket found by slice")
H.ok(find(c.spans, at(50, 3), at(52, 5)), "shifted multi-line found by slice")
v.scroll_line = 49
H.eq(find(push().spans, at(40, 4), at(40, 7)), nil, "nothing left at the old line")
-- joining lines: the span moves to the line before
local ls40 = buf:line_to_byte(40)
edit.delete(buf, ls40 - 1, ls40)
got = decor.spans(buf, "e")
H.eq(buf:byte_to_line(got[1].start), 39, "joined line")
v.scroll_line = 39
H.ok(find(push().spans, got[1].start, got[1].finish), "joined line slice")
decor.clear(buf, "e")

-- one call through the real binding
core.ui.set_spans = real_set_spans
decor.set(buf, "real", { { start = 0, finish = 3, face = "match" }, { start = at(1), finish = at(5), face = "error", priority = 2 } })
v.scroll_line = 0
decor.slice_and_push(v)
decor.clear(buf, "real")
decor.slice_and_push(v)

-- forget: buffer_killed drops the buffer's namespaces; the next slice pushes 0
core.ui.set_spans = function(view_id, arr, n) calls[#calls + 1] = { view = view_id, n = n } end
decor.set(buf, "k", { { start = 0, finish = 3, face = "match" } }, { on_invalidate = function() return buf end })
decor.set(v, "kv", { { start = 0, finish = 2, face = "match" } })
H.eq(push().n, 2, "decorated before kill")
require("hooks").run("buffer_killed", buf)
H.eq(#decor.namespaces(buf), 0, "killed buffer forgotten")
H.eq(push().n, 1, "view namespace remains")
decor.forget(v)
H.eq(#decor.namespaces(v), 0, "view forgotten")
local before = #calls
decor.slice_and_push(v)
H.eq(calls[#calls].n, 0, "forgotten memo: pushes 0")
H.eq(#calls, before + 1, "one push")
core.ui.set_spans = real_set_spans

-- failed set / replace_range must not create phantom namespaces
decor.forget(buf)
fails("unknown face", function() decor.set(buf, "phantom", { { start = 0, finish = 1, face = "nope" } }) end)
fails("integer", function() decor.set(buf, "phantom_p", {}, { priority = 1.5 }) end)
fails("out of range", function() decor.replace_range(buf, "phantom_r", 0, buf:len() + 10, {}) end)
fails("unknown face", function() decor.replace_range(buf, "phantom_r2", 0, 1, { { start = 0, finish = 1, face = "nope" } }) end)
H.eq(#decor.namespaces(buf), 0, "failed calls leave no phantom namespaces")

-- decor.clear inside on_invalidate must not index nil or skip siblings
local inv_order = {}
decor.set(buf, "c1", { { start = 0, finish = 2, face = "match" } }, {
  on_invalidate = function()
    inv_order[#inv_order + 1] = "c1"
    decor.clear(buf, "c2")
    decor.clear(buf, "c1")
  end,
})
decor.set(buf, "c2", { { start = 0, finish = 2, face = "error" } }, {
  on_invalidate = function() inv_order[#inv_order + 1] = "c2" end,
})
decor.set(buf, "c3", { { start = 0, finish = 2, face = "link" } }, {
  on_invalidate = function() inv_order[#inv_order + 1] = "c3" end,
})
edit.insert(buf, 0, "!")
H.eq(table.concat(inv_order, ","), "c1,c3", "cleared sibling skipped, remaining called")
H.eq(table.concat(decor.namespaces(buf), ","), "c3", "c1 and c2 cleared")
decor.clear(buf, "c3")
