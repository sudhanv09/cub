-- Random editing of Unicode text. After every step point and mark sit on a grapheme cluster
-- boundary (never between CR and LF), edits cut only at boundaries, the command changes only
-- what it is meant to change and no Lua error reaches the echo area; undoing everything gives
-- the original bytes back. Searches and replaces are compared with a brute-force oracle.
-- A failing trial is shrunk and printed with its seed.
local H = dofile("test/lua/helpers.lua")
require("bindings").apply("emacs")
local core = require "core"
local commands = require "commands"
local prompt = require "prompt"
local edit = require "edit"
local undo = require "undo"
local decor = require "decor"
local echo = require "echo"
local vars = require "vars"
local config = require "config"
local kill = require "cmd.kill"

vars.set("query_replace_preserve_case", false)

local SEED, TRIALS, STEPS = 20261223, 80, 40

-- Park-Miller: the same stream on every run and every replay.
local state = SEED
local function random(n)
  state = (state * 48271) % 2147483647
  return state % n + 1
end
local function pick(list) return list[random(#list)] end

local MARK = "\204\129" -- combining acute
local ATOMS = {
  "a", "b", "e", "e", "A", "x", "foo", "bar", " ", " ", " ", "\t", ".", ",",
  "\n", "\n", "\r\n",
  MARK, "\204\163", "e" .. MARK, "\195\169",
  "\230\177\137", "\229\173\151", -- CJK
  "\240\159\145\169", "\240\159\145\141\240\159\143\189", "\226\128\141", -- emoji, skin tone, ZWJ
  "\240\159\145\168\226\128\141\240\159\145\169\226\128\141\240\159\145\167",
  "\240\159\135\166", "\240\159\135\167", "\240\159\135\166\240\159\135\167", -- regional indicators
  "\234\176\128", "\225\132\128", "\225\133\161", "\225\134\168", -- Hangul syllable and jamo
  "\255", "\128", "\228\184", -- malformed
}
local TYPED = { "a", "e", " ", MARK, "\230\177\137", "\226\128\141", "\240\159\135\166" }

local function random_text()
  local out = {}
  for i = 1, 5 + random(60) do out[i] = pick(ATOMS) end
  return out
end

---------------------------------------------------------------------------
-- Cluster helpers (the buffer's segmentation is the reference)
---------------------------------------------------------------------------

local function boundary(buf, p)
  return p <= 0 or p >= buf:len() or buf:cluster_start(p) == p
end

local function fold(s) return (s:gsub("[A-Z]", string.lower)) end

local function starts_with_mark(q)
  local first = q:match("^[\194-\244][\128-\191]*")
  return first ~= nil and core.text.clusters("a" .. first) == 1
end

-- Start offsets of every literal match of q that may stand.
local function matches(buf, q)
  local text, needle = buf:text(), q
  if not q:find("%u") then text, needle = fold(text), fold(q) end
  local out, from, whole = {}, 1, not starts_with_mark(q)
  while true do
    local s = text:find(needle, from, true)
    if not s then return out end
    local i = s - 1
    if not whole or (boundary(buf, i) and boundary(buf, i + #q)) then out[#out + 1] = i end
    from = s + 1
  end
end

local function snap(buf, p, forward)
  if boundary(buf, p) then return p end
  return forward and buf:next_char(p) or buf:cluster_start(p)
end

-- A query cut from the text (whole codepoints, one line).
local function query_at(text, a, b)
  local cps = {}
  for cp in text:gmatch("[%z\1-\127\194-\244]?[\128-\191]*") do
    if cp ~= "" then cps[#cps + 1] = cp end
  end
  local i = a % math.max(#cps, 1) + 1
  local q = table.concat(cps, "", i, math.min(#cps, i + b - 1))
  q = q:match("^[^\r\n]*")
  if q == "" or not pcall(core.text.clusters, q) then return "e" end
  return q
end

---------------------------------------------------------------------------
-- Watching edits
---------------------------------------------------------------------------

local target -- the edited buffer
local violation -- first broken rule of the running step
local undoing = false
local seams = {} -- positions where an edit of this step joined old and new text

local function fail(msg) violation = violation or msg end

local raw_insert, raw_delete = edit.insert, edit.delete
-- A position left inside a cluster by an earlier join is not the next command's fault. It
-- moves with later edits, as the point or mark there does.
local exempt = {}
local function shift(at, removed, added)
  local moved = {}
  for p in pairs(exempt) do
    if p < at then
      moved[p] = true
    elseif p >= at + removed then
      moved[p - removed + added] = true
      if p == at then moved[p] = true end
    else
      moved[at] = true
    end
  end
  exempt = moved
end
local function may_cut(buf, p) return boundary(buf, p) or exempt[p] or seams[p] end

edit.insert = function(buf, pos, text, opts)
  if buf ~= target then return raw_insert(buf, pos, text, opts) end
  if not undoing and not may_cut(buf, pos) then fail("insert inside a cluster at " .. pos) end
  local r = raw_insert(buf, pos, text, opts)
  shift(pos, 0, #text)
  seams[pos], seams[pos + #text] = true, true
  return r
end
edit.delete = function(buf, s, e, opts)
  if buf ~= target then return raw_delete(buf, s, e, opts) end
  if not undoing and s < e and not (may_cut(buf, s) and may_cut(buf, e)) then
    fail("delete cuts a cluster: " .. s .. ".." .. e)
  end
  local r = raw_delete(buf, s, e, opts)
  if s < e then shift(s, e - s, 0) end
  if s < e then seams[s] = true end
  return r
end

local raw_echo_error = echo.error
echo.error = function(msg)
  local text = tostring(msg)
  if text:find("attempt to ") or text:find("bad argument") or text:find("out of range") or text:find("buf%.") then
    fail("Lua error: " .. tostring(msg))
  end
  return raw_echo_error(msg)
end

---------------------------------------------------------------------------
-- Operations
---------------------------------------------------------------------------

local function keys(...)
  for _, k in ipairs({ ... }) do H.keys(k) end
end

local function close_prompts()
  local n = 0
  while prompt.active() and n < 4 do
    H.keys("C-g")
    n = n + 1
  end
end

local function unchanged(old, new)
  if old ~= new then fail("text changed") end
end

-- new is old with one contiguous piece removed, next to `at` when given.
local function removed_piece(old, new, at)
  local k = #old - #new
  if k < 0 then return fail("deletion added text") end
  if k == 0 then return unchanged(old, new) end
  if at then
    if not (new == old:sub(1, at) .. old:sub(at + k + 1)
        or (at >= k and new == old:sub(1, at - k) .. old:sub(at + 1))) then
      fail("deleted something not next to point " .. at)
    end
    return
  end
  local p = 0
  while p < #new and old:byte(p + 1) == new:byte(p + 1) do p = p + 1 end
  if old:sub(p + k + 1) ~= new:sub(p + 1) then fail("more than one piece deleted") end
end

local function sorted_bytes(s)
  local t = { s:byte(1, -1) }
  table.sort(t)
  return table.concat(t, ",")
end

local function non_space(s) return (s:gsub("[ \t\r\n]", "")) end

-- Whole lines before the first and after the last affected line are untouched.
local function outside_lines(old, new, from, to)
  local head = old:sub(1, from):match("^(.*\n)") or ""
  local tail = old:sub(to + 1):match("\n(.*)$") or ""
  if new:sub(1, #head) ~= head then fail("text before the edited lines changed") end
  if tail ~= "" and new:sub(-#tail) ~= tail then fail("text after the edited lines changed") end
end

local function check_spans(v, q)
  if starts_with_mark(q) then return end
  local buf = v.buf
  for _, s in ipairs(decor.spans(v, "search")) do
    if not (boundary(buf, s.start) and boundary(buf, s.finish)) then
      fail("highlight splits a cluster: " .. s.start .. ".." .. s.finish)
    end
  end
end

local OPS = {}
local function op(name, weight, make, run)
  for _ = 1, weight do OPS[#OPS + 1] = { name = name, make = make, run = run } end
end
local function none() return {} end

local MOTIONS = {
  "C-f", "C-b", "C-n", "C-p", "C-a", "C-e", "M-f", "M-b", "M-<", "M->", "M-m", "C-v", "M-v",
}
op("motion", 8, function() return { key = pick(MOTIONS) } end, function(a, buf, old)
  keys(a.key)
  unchanged(old, buf:text())
end)

op("mark", 3, none, function(_, buf, old)
  keys("C-space")
  unchanged(old, buf:text())
end)

op("type", 3, function() return { text = pick(TYPED) } end, function(a, buf, old)
  H.view().mark_active = false
  local p = H.point()
  H.type(a.text)
  if buf:text() ~= old:sub(1, p) .. a.text .. old:sub(p + 1) then fail("typing changed other text") end
end)

local DELETES = { "backspace", "C-d", "M-d", "M-backspace", "C-k", "C-S-backspace" }
op("delete", 6, function() return { key = pick(DELETES) } end, function(a, buf, old)
  H.view().mark_active = false
  local p = H.point()
  keys(a.key)
  removed_piece(old, buf:text(), a.key ~= "C-S-backspace" and p or nil)
end)

op("kill_region", 3, function() return { key = pick({ "C-w", "M-w" }) } end, function(a, buf, old)
  local v = H.view()
  local s, e = v:point(), v:raw_mark()
  if not e then return end
  if s > e then s, e = e, s end
  v.mark_active = true
  keys(a.key)
  if a.key == "M-w" then return unchanged(old, buf:text()) end
  if buf:text() ~= old:sub(1, s) .. old:sub(e + 1) then fail("C-w removed something else") end
end)

op("yank", 4, function() return { pop = random(3) == 1 } end, function(a, buf, old)
  H.view().mark_active = false
  local p = H.point()
  keys("C-y")
  local new = buf:text()
  if new:sub(1, p) ~= old:sub(1, p) or new:sub(#new - (#old - p) + 1) ~= old:sub(p + 1) then
    fail("yank changed other text")
  end
  if a.pop then
    undoing = true -- popping removes exactly what was inserted, wherever that joined
    keys("M-y")
  end
end)

op("rectangle", 4, function()
  return { key = pick({ "k", "d", "y", "o", "c", "t", "M-w" }) }
end, function(a, buf, old)
  local v = H.view()
  local s, e = v:point(), v:raw_mark() or v:point()
  if s > e then s, e = e, s end
  keys("C-x r " .. a.key)
  if a.key == "t" then
    H.type("-")
    keys("enter")
  end
  if a.key == "M-w" then return unchanged(old, buf:text()) end
  if a.key == "y" then
    if buf:text():sub(1, s) ~= old:sub(1, s) and H.point() > 0 then
      outside_lines(old, buf:text(), v:point() < s and v:point() or s, #old)
    end
    return
  end
  outside_lines(old, buf:text(), s, e)
end)

op("fill", 2, none, function(_, buf, old)
  H.view().mark_active = false
  keys("M-q")
  -- Fill also removes the comment prefixes it joins over; "-" is the one the texts can grow.
  local function words(s) return (non_space(s):gsub("%-", "")) end
  if words(old) ~= words(buf:text()) then fail("fill changed more than white space") end
end)

op("transpose", 4, function() return { key = pick({ "C-t", "M-t", "C-x C-t" }) } end, function(a, buf, old)
  H.view().mark_active = false
  keys(a.key)
  local new = buf:text()
  -- Transposing lines may add the missing final newline.
  if a.key == "C-x C-t" then new, old = non_space(new), non_space(old) end
  if sorted_bytes(old) ~= sorted_bytes(new) then fail(a.key .. " lost or added bytes") end
end)

local LINE_KEYS = { "M-up", "M-down", "M-^", "M-\\", "C-x C-o", "C-o", "duplicate_line" }
op("lines", 5, function() return { key = pick(LINE_KEYS) } end, function(a, buf, old)
  H.view().mark_active = false
  if a.key == "duplicate_line" then
    -- Point moves to the same place in the copy, inside a cluster if it was there.
    local inside = not boundary(buf, H.point())
    commands.run(a.key)
    if inside then exempt[H.point()] = true end
    return
  end
  keys(a.key)
  local new = buf:text()
  if a.key == "M-up" or a.key == "M-down" then
    if sorted_bytes(old) ~= sorted_bytes(new) then fail(a.key .. " lost or added bytes") end
  elseif non_space(old) ~= non_space(new) then
    fail(a.key .. " changed more than white space")
  end
end)

local function make_query()
  return { at = random(1000), len = random(4) }
end

op("isearch", 6, function()
  local a = make_query()
  a.backward = random(2) == 1
  return a
end, function(a, buf, old)
  if old == "" then return end
  local q = query_at(old, a.at, a.len)
  local p = H.point()
  local want = p
  for _, i in ipairs(matches(buf, q)) do
    if a.backward then
      if i + #q <= p then want = snap(buf, i, false) end
    elseif i >= p then
      want = snap(buf, i + #q, true)
      break
    end
  end
  local v = H.view()
  v.mark_active = false
  core.sys.clip_set(q)
  keys(a.backward and "C-r" or "C-s", "C-y")
  check_spans(v, q)
  keys("enter")
  if H.point() ~= want then
    fail(string.format("search %q from %d landed at %d, expected %d", q, p, H.point(), want))
  end
  unchanged(old, buf:text())
end)

op("pattern_search", 3, function()
  return { key = pick({ "C-M-s", "C-M-r" }), pattern = pick({ ".", "%a+", "%s", "e.", "x*", "[^ ]", ".." }),
    again = random(4) }
end, function(a, buf, old)
  local v = H.view()
  v.mark_active = false
  keys(a.key)
  H.type(a.pattern)
  check_spans(v, a.pattern)
  for i = 1, a.again do
    keys(i % 3 == 0 and "C-r" or "C-s")
    check_spans(v, a.pattern)
  end
  keys("enter")
  unchanged(old, buf:text())
end)

op("replace", 3, make_query, function(a, buf, old)
  if old == "" then return end
  local q = query_at(old, a.at, a.len)
  local p = H.point()
  H.view().mark_active = false
  -- A query starting with a combining mark replaces inside clusters by design.
  if starts_with_mark(q) then undoing = true end
  local out, last = {}, 0
  for _, i in ipairs(matches(buf, q)) do
    if i >= p and i >= last then
      out[#out + 1] = old:sub(last + 1, i) .. "x"
      last = i + #q
    end
  end
  out[#out + 1] = old:sub(last + 1)
  keys("M-%")
  core.sys.clip_set(q)
  keys("C-y", "enter")
  H.type("x")
  keys("enter")
  if prompt.active() then H.type("!") end
  -- A replaced mark can regroup what follows; only whole-cluster queries are predicted.
  if not starts_with_mark(q) and not q:find("\240\159\135") and buf:text() ~= table.concat(out) then
    fail(string.format("replacing %q from %d gave %q", q, p, buf:text()))
  end
end)

op("replace_dot", 1, none, function(_, buf, old)
  H.view().mark_active = false
  local p = H.point()
  local i = boundary(buf, p) and p or buf:next_char(p)
  local out = { old:sub(1, i) }
  while i < #old do
    local j = buf:next_char(i)
    local c = old:sub(i + 1, j)
    -- A mark with no base of its own (after a tab, say) joins the "x" replacing what was
    -- before it, and replacing it then would split that new character.
    local joins = out[#out] == "x" and core.text.clusters("x" .. c) == 1
    out[#out + 1] = (c == "\n" or c == "\r\n" or joins) and c or "x"
    i = j
  end
  keys("C-M-%")
  H.type(".")
  keys("enter")
  H.type("x")
  keys("enter")
  if prompt.active() then H.type("!") end
  if buf:text() ~= table.concat(out) then fail("replacing every cluster gave " .. string.format("%q", buf:text())) end
end)

op("undo", 4, function() return { key = pick({ "C-/", "C-/", "C-?" }) } end, function(a)
  H.view().mark_active = false
  undoing = true
  keys(a.key)
end)

---------------------------------------------------------------------------
-- Trials
---------------------------------------------------------------------------

-- Point and mark positions left inside a cluster by a join are tolerated where they are; a
-- command moving there on its own is not.
local function check_positions(buf, before)
  local v = H.view()
  local now = {}
  for name, p in pairs({ point = v:point(), mark = v:raw_mark() }) do
    if not boundary(buf, p) then
      -- Undo only shifts the mark, which can leave it inside a cluster it restores.
      if seams[p] or before[p] or (undoing and name == "mark") then
        now[p] = true
      else
        fail(name .. " inside a cluster at " .. p)
      end
    end
  end
  return now
end

-- Runs a script; returns the message of the first broken rule and its step.
local function run(atoms, script)
  close_prompts()
  local buf = H.buf()
  target = nil
  local original = table.concat(atoms)
  H.set_text(original, 0)
  H.view().mark_active = false
  H.view():set_mark(0)
  H.view():deactivate_mark()
  -- A one-entry kill ring, so a replay yanks what the first run did.
  local size = config.kill_ring_size
  config.kill_ring_size, commands.last = 1, nil
  kill.kill("k" .. MARK)
  config.kill_ring_size = size
  target = buf
  exempt = {}
  local ever = {} -- positions tolerated at any time: undo may bring them back
  for i, step in ipairs(script) do
    violation, undoing, seams = nil, false, {}
    local ok, err = pcall(step.op.run, step.args, buf, buf:text())
    close_prompts()
    if not ok then fail("Lua error: " .. tostring(err)) end
    exempt = check_positions(buf, undoing and ever or exempt)
    for p in pairs(exempt) do ever[p] = true end
    if violation then return violation, i end
  end
  violation, undoing = nil, true
  local guard = 0
  while undo.undo(buf) do
    guard = guard + 1
    if guard > 10000 then return "undo never ends", #script end
  end
  if buf:text() ~= original then return string.format("undoing everything gave %q", buf:text()), #script end
  return violation, #script
end

local function describe(script)
  local out = {}
  for i, step in ipairs(script) do
    local args = {}
    for k, v in pairs(step.args) do args[#args + 1] = k .. "=" .. (type(v) == "string" and string.format("%q", v) or tostring(v)) end
    out[i] = step.op.name .. "(" .. table.concat(args, ", ") .. ")"
  end
  return table.concat(out, " ")
end

-- Removes steps, then atoms, while the script still fails.
local function shrink(atoms, script)
  local function without(list, from, n)
    local out = {}
    for i, v in ipairs(list) do
      if i < from or i >= from + n then out[#out + 1] = v end
    end
    return out
  end
  local function reduce(list, still_fails)
    local n = math.max(1, math.floor(#list / 2))
    while n >= 1 do
      local i = 1
      while i <= #list do
        local candidate = without(list, i, n)
        if still_fails(candidate) then list = candidate else i = i + n end
      end
      n = math.floor(n / 2)
    end
    return list
  end
  script = reduce(script, function(s) return run(atoms, s) ~= nil end)
  atoms = reduce(atoms, function(a) return run(a, script) ~= nil end)
  return atoms, script
end

for trial = 1, TRIALS do
  state = (SEED + trial * 7919) % 2147483647
  local atoms, script = random_text(), {}
  for i = 1, STEPS do
    local o = pick(OPS)
    script[i] = { op = o, args = o.make() }
  end
  local msg, at = run(atoms, script)
  if msg then
    for i = #script, at + 1, -1 do script[i] = nil end
    atoms, script = shrink(atoms, script)
    local final = run(atoms, script)
    error(string.format("seed %d trial %d: %s\n  text: %q\n  steps: %s", SEED, trial, final or msg,
      table.concat(atoms), describe(script)), 0)
  end
end
close_prompts()
edit.insert, edit.delete, echo.error = raw_insert, raw_delete, raw_echo_error
