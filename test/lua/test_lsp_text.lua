-- lsp.text: positions against a slow reference, and records of edits replayed on a
-- copy of the old text.
local H = dofile("test/lua/helpers.lua")
local text = require "lsp.text"
local buffer = require "buffer"
local edit = require "edit"
local undo = require "undo"

---------------------------------------------------------------------------
-- The reference: decode the whole string, unit by unit.
---------------------------------------------------------------------------

local function unit_len(s, i)
  local c = s:byte(i)
  local n = (c >= 0xC2 and c <= 0xDF and 2) or (c >= 0xE0 and c <= 0xEF and 3) or (c >= 0xF0 and c <= 0xF4 and 4) or 1
  if n == 1 or i + n - 1 > #s then return 1 end
  local cp = c % 2 ^ (7 - n)
  for k = 1, n - 1 do
    local d = s:byte(i + k)
    if d < 0x80 or d > 0xBF then return 1 end
    cp = cp * 64 + d - 0x80
  end
  if (n == 3 and (cp < 0x800 or (cp >= 0xD800 and cp <= 0xDFFF))) or (n == 4 and (cp < 0x10000 or cp > 0x10FFFF)) then
    return 1
  end
  return n
end

-- Line starts and ends (0-based bytes; the end excludes "\n" or "\r\n").
local function lines_of(s)
  local lines, start = {}, 0
  while true do
    local nl = s:find("\n", start + 1, true)
    if not nl then
      lines[#lines + 1] = { start, #s }
      return lines
    end
    local finish = nl - 1
    if finish > start and s:byte(finish) == 13 then finish = finish - 1 end
    lines[#lines + 1] = { start, finish }
    start = nl
  end
end

local function ref_offset(s, lines, line, character, utf8)
  local l = lines[math.max(line, 0) + 1]
  if not l then return #s end
  local at, count = l[1], 0
  while at < l[2] do
    local n = unit_len(s, at + 1)
    local units = utf8 and n or (n == 4 and 2 or 1)
    if count + units > character then break end
    at, count = at + n, count + units
  end
  return at
end

local function ref_position(s, lines, pos, utf8)
  local line = #lines
  while lines[line][1] > pos do line = line - 1 end
  local at, count = lines[line][1], 0
  while at < math.min(pos, lines[line][2]) do
    local n = unit_len(s, at + 1)
    if at + n > pos then break end
    at, count = at + n, count + (utf8 and n or (n == 4 and 2 or 1))
  end
  return line - 1, count
end

---------------------------------------------------------------------------

math.randomseed(61224)

local clean = { "a", "b", "xyz", " ", "\195\169", "\230\188\162", "\240\159\152\128", "\n", "\n", "\r\n", "e\204\129" }
local dirty = { "\255", "\128", "\191", "\226", "\240\159", "\195", "\169", "\r" }
for _, piece in ipairs(clean) do dirty[#dirty + 1] = piece end

local function random_text(pieces, max)
  local t = {}
  for i = 1, math.random(0, max) do t[i] = pieces[math.random(#pieces)] end
  return table.concat(t)
end

local serial = 0
local function new_buffer(s)
  serial = serial + 1
  local buf = buffer.new("lsp-text-" .. serial)
  if s and s ~= "" then edit.insert(buf, 0, s) end
  undo.reset(buf)
  return buf
end

local function at(buf, pos, line, character, encoding, msg)
  local l, c = text.position(buf, pos, encoding)
  H.eq(l .. ":" .. c, line .. ":" .. character, msg or ("position of " .. pos))
end

-- Clamping, by hand: "a😀é\r\nzz\n"
do
  local buf = new_buffer("a\240\159\152\128\195\169\r\nzz\n")
  at(buf, 0, 0, 0)
  at(buf, 5, 0, 3)
  at(buf, 3, 0, 1, nil, "inside a character: its start")
  at(buf, 8, 0, 4, nil, "between CR and LF: the line end")
  at(buf, 9, 1, 0)
  at(buf, 1000, 2, 0)
  at(buf, -3, 0, 0)
  at(buf, 5, 0, 5, "utf-8")
  H.eq(text.offset(buf, 0, 1), 1)
  H.eq(text.offset(buf, 0, 2), 1, "inside a surrogate pair: the character's start")
  H.eq(text.offset(buf, 0, 3), 5)
  H.eq(text.offset(buf, 0, 99), 7, "past the line end: before CR LF")
  H.eq(text.offset(buf, 1, 99), 11)
  H.eq(text.offset(buf, 2, 5), 12)
  H.eq(text.offset(buf, 99, 0), 12, "past the last line: the end")
  H.eq(text.offset(buf, -1, 3), 0)
  H.eq(text.offset(buf, 0, -1), 0)
  H.eq(text.offset(buf, 0, 3, "utf-8"), 1, "inside a character in bytes")
  H.eq(text.offset(buf, 0, 99, "utf-8"), 7)
  buffer.kill(buf)
end

-- Characters after long ASCII and non-ASCII runs: the counting window and the tree
-- leaves cut sequences.
do
  local line = ("x"):rep(4094) .. ("\240\159\152\128"):rep(3000) .. ("y"):rep(5000) .. "\230\188\162z"
  local buf = new_buffer("first\n" .. line)
  at(buf, 6 + #line, 1, 4094 + 6000 + 5000 + 2)
  H.eq(text.offset(buf, 1, 4094 + 6000 + 5000 + 1), 6 + #line - 1)
  H.eq(text.offset(buf, 1, 4095), 6 + 4094, "between surrogates at the window edge")
  buffer.kill(buf)
end

-- Random text against the reference.
for round = 1, 300 do
  local s = random_text(round % 2 == 0 and dirty or clean, 40)
  local buf = new_buffer(s)
  local lines = lines_of(s)
  for _, encoding in ipairs { "utf-16", "utf-8" } do
    local utf8 = encoding == "utf-8"
    for pos = 0, #s do
      local l, c = ref_position(s, lines, pos, utf8)
      at(buf, pos, l, c, encoding, string.format("position %d of %q (%s)", pos, s, encoding))
    end
    for line = 0, #lines do
      local l = lines[line + 1]
      for character = 0, (l and l[2] - l[1] or 0) + 2 do
        H.eq(text.offset(buf, line, character, encoding), ref_offset(s, lines, line, character, utf8),
          string.format("offset %d:%d of %q (%s)", line, character, s, encoding))
      end
    end
  end
  buffer.kill(buf)
end

---------------------------------------------------------------------------
-- Records of edits
---------------------------------------------------------------------------

local function apply(s, changes, utf8)
  for _, ch in ipairs(changes) do
    local lines = lines_of(s)
    local a, b = ch.range.start, ch.range["end"]
    local from = ref_offset(s, lines, a.line, a.character, utf8)
    local to = ref_offset(s, lines, b.line, b.character, utf8)
    s = s:sub(1, from) .. ch.text .. s:sub(to + 1)
  end
  return s
end

-- A position where the clean text can be edited: between characters, not inside CR LF.
local function boundary(s, pos)
  local lines = lines_of(s)
  local l, c = ref_position(s, lines, pos, true)
  return ref_offset(s, lines, l, c, true)
end

local function fuzz(pieces, utf8, is_clean, steps)
  local encoding = utf8 and "utf-8" or "utf-16"
  local buf = new_buffer(random_text(pieces, 30))
  local w = text.watch(buf, encoding)
  local copy = buf:text()
  local lost, recorded = 0, 0
  for step = 1, steps do
    local s = buf:text()
    local function pick(from)
      local pos = math.random(from or 0, #s)
      if is_clean then pos = boundary(s, pos) end
      return pos
    end
    local kind = math.random(10)
    if kind <= 4 or #s == 0 then
      edit.insert(buf, pick(), random_text(pieces, #s > 600 and 1 or 5))
    elseif kind <= 7 then
      local from = pick()
      local to = math.min(#s, from + math.random(0, #s > 600 and 100 or 12))
      if is_clean then to = math.max(from, boundary(s, to)) end
      edit.delete(buf, from, to)
    elseif kind == 8 then
      -- typing
      local pos = pick()
      for _ = 1, math.random(2, 6) do pos = edit.insert(buf, pos, "k") end
    elseif kind == 9 then
      undo.undo(buf)
    else
      undo.redo(buf)
    end
    if math.random(3) == 1 then undo.boundary(buf) end
    if math.random(3) == 1 or step == steps then
      local changes = w:take()
      if changes then
        recorded = recorded + #changes
        copy = apply(copy, changes, utf8)
        H.eq(copy, buf:text(), string.format("replay at step %d (%s)", step, encoding))
      else
        lost = lost + 1
        copy = buf:text()
      end
    end
  end
  w:close()
  buffer.kill(buf)
  H.ok(recorded > steps / 4, "too little was replayed: " .. recorded)
  return lost
end

for _, utf8 in ipairs { false, true } do
  H.eq(fuzz(clean, utf8, true, 3000), 0, "valid text edited between characters is always recorded")
  -- Malformed bytes and edits inside characters: nil (send everything) is allowed, wrong is not.
  fuzz(dirty, utf8, false, 3000)
end

-- Edits that characters cannot express give nil, then recording goes on.
do
  local buf = new_buffer("a\240\159\152\128b\r\n")
  local w = text.watch(buf)
  edit.delete(buf, 2, 3)
  H.eq(w:take(), nil, "a deletion inside a character")
  edit.insert(buf, 0, "x")
  H.eq(#w:take(), 1)
  edit.insert(buf, buf:len() - 1, "y")
  H.eq(w:take(), nil, "an insertion between CR and LF")
  buffer.kill(buf)
  buf = new_buffer("\195x\169")
  w = text.watch(buf)
  edit.delete(buf, 1, 2)
  H.eq(w:take(), nil, "a deletion that joins stray bytes into a character")
  buffer.kill(buf)
end

local function change(c)
  return string.format("%d:%d-%d:%d %q", c.range.start.line, c.range.start.character,
    c.range["end"].line, c.range["end"].character, c.text)
end

-- Typed letters are one change, only between two takes.
do
  local buf = new_buffer("ab\n")
  local w = text.watch(buf)
  H.eq(#w:take(), 0)
  local pos = 1
  for _, letter in ipairs { "h", "\195\169", "\240\159\152\128", "!" } do pos = edit.insert(buf, pos, letter) end
  local changes = w:take()
  H.eq(#changes, 1)
  H.eq(change(changes[1]), change { range = { start = { line = 0, character = 1 }, ["end"] = { line = 0, character = 1 } }, text = "h\195\169\240\159\152\128!" })
  edit.insert(buf, pos, "z")
  changes = w:take()
  H.eq(#changes, 1)
  H.eq(changes[1].range.start.character, 6, "after a take a new change")
  edit.insert(buf, 0, "q")
  edit.insert(buf, 3, "r")
  edit.delete(buf, 3, 4)
  edit.insert(buf, 3, "s")
  H.eq(#w:take(), 4, "letters apart from each other stay apart")
  buffer.kill(buf)
end

-- Limits: 1024 changes and 1 MiB of inserted text.
do
  local buf = new_buffer()
  local w = text.watch(buf)
  local function changes(n)
    for _ = 1, n do edit.insert(buf, 0, "a") end
  end
  changes(1024)
  H.eq(#w:take(), 1024)
  changes(1025)
  H.eq(w:take(), nil, "too many changes")
  changes(1)
  H.eq(#w:take(), 1, "recording goes on")
  edit.insert(buf, 0, ("m"):rep(1024 * 1024))
  H.eq(#w:take()[1].text, 1024 * 1024)
  edit.insert(buf, 0, ("m"):rep(1024 * 1024))
  edit.insert(buf, 1024 * 1024, "n")
  H.eq(w:take(), nil, "typing past the byte limit")
  buffer.kill(buf)
end

-- Watchers are independent; closing one leaves the others; killing the buffer.
do
  local buf = new_buffer("\240\159\152\128\n")
  local a, b = text.watch(buf), text.watch(buf, "utf-8")
  edit.insert(buf, 4, "x")
  local ca = a:take()
  H.eq(ca[1].range.start.character, 2)
  edit.insert(buf, 5, "y")
  local cb = b:take()
  H.eq(#cb, 1, "b joins what it has not taken")
  H.eq(cb[1].text, "xy")
  H.eq(cb[1].range.start.character, 4)
  ca = a:take()
  H.eq(ca[1].text, "y")
  H.eq(ca[1].range.start.character, 3)
  local c = text.watch(buf)
  a:close()
  a:close()
  edit.delete(buf, 0, 4)
  H.eq(#b:take(), 1)
  H.eq(#c:take(), 1)
  H.ok(not pcall(a.take, a), "take after close")
  buffer.kill(buf)
  H.eq(b:take(), nil, "the buffer is gone")
  b:close()
  c:close()
end

-- Loading the file anew is the whole text.
do
  local dir = os.tmpname()
  os.remove(dir)
  assert(os.execute("mkdir " .. dir) == 0)
  local path = dir .. "/f.txt"
  local f = assert(io.open(path, "wb"))
  f:write("one\r\ntwo\r\n")
  f:close()
  local buf = new_buffer("old")
  local w = text.watch(buf)
  H.ok(require("core").file.load(buf.id, path))
  H.eq(w:take(), nil)
  edit.insert(buf, 4, "2")
  H.eq(change(w:take()[1]), '1:0-1:0 "2"')
  os.remove(path)
  os.remove(dir)
  buffer.kill(buf)
end

print("test_lsp_text ok")
