-- The avy and ace-window packages, driven by keys.
local H = dofile("test/lua/helpers.lua")

for _, m in ipairs { "avy", "avy.needs", "avy.labels", "ace-window" } do
  local path = "pkgs/" .. m:gsub("%.", "/")
  package.preload["pkgs." .. m] = loadfile(path .. ".lua") or assert(loadfile(path .. "/init.lua"))
end
H.ok(cub.use("ace-window"), "ace-window loads before avy")
H.ok(cub.use("avy"), "avy loads")
local labels = require "avy.labels"

-- Labels: enough of them, all different, none the start of another, short ones first.
for _, keys in ipairs { "ab", "asdfghjkl" } do
  for _, count in ipairs { 1, 2, 3, 9, 10, 80, 81, 82, 1000 } do
    local names, seen = labels.make(count, keys), {}
    H.eq(#names, count, "labels")
    for i, name in ipairs(names) do
      H.ok(not seen[name], "the label " .. name .. " is there twice")
      seen[name] = true
      H.ok(i == 1 or #names[i - 1] <= #name, "short labels first")
    end
    for _, name in ipairs(names) do
      for n = 1, #name - 1 do H.ok(not seen[name:sub(1, n)], name .. " starts with another label") end
    end
  end
end

-- What the view shows: hidden text gone, labels in.
local function shown(v, line)
  local buf = v.buf
  local s = buf:line_to_byte(line)
  local e = line + 1 < buf:line_count() and buf:line_to_byte(line + 1) - 1 or buf:len()
  local out, pos = {}, s
  for _, i in ipairs(cub.inline.items(v, "avy") or {}) do
    if i.pos >= s and i.pos <= e then
      if i.pos > pos then out[#out + 1] = buf:read(pos, i.pos - pos) end
      pos = math.max(pos, i.pos)
      if i.kind == "hide" then pos = i.finish else out[#out + 1] = i.text:upper() end
    end
  end
  return table.concat(out) .. buf:read(pos, e - pos)
end

local v = H.view()
H.set_text("one two three\ntwo Tee\n", 0)
H.keys("M-g c")
H.type("t")
H.eq(shown(v, 0), "one Awo Shree", "the nearest get the first labels")
H.eq(shown(v, 1), "Dwo Fee", "a small letter finds capitals")
H.type("d")
H.eq(H.point(), 14, "jumped")
H.eq(shown(v, 1), "two Tee", "the labels are gone")
H.eq(H.text(), "one two three\ntwo Tee\n", "and no text changed")

H.keys("M-g c")
H.type("T")
H.eq(H.point(), 18, "a capital only itself, and a single place at once")
H.keys("M-g")
H.type("C")
H.type("twa")
H.eq(H.point(), 14, "two characters: nearest first")
H.keys("M-g w")
H.type("ta")
H.eq(H.point(), 18, "only words that start with it")
H.keys("M-g l")
H.type("d")
H.eq(H.point(), 0, "lines: the first is farther than the empty last one")

-- Leaving, and keys that are no label.
for _, keys in ipairs { "C-g", "escape" } do
  H.keys("M-g c")
  H.type("t")
  H.keys(keys)
  H.eq(#(cub.inline.items(v, "avy") or {}), 0, keys .. " leaves")
  H.eq(H.point(), 0, keys .. " stays")
end
H.keys("M-g c")
H.type("tz")
H.eq(H.point(), 0, "z is no label here")
H.keys("M-g c")
H.type("q")
H.type("x")
H.eq(H.text():sub(1, 1), "x", "nothing found: the next key types again")
H.keys("C-/")

-- More places than letters: labels of two letters over the text.
H.set_text(("a b "):rep(20), 0)
H.keys("M-g w")
H.type("a")
local line = shown(v, 0)
H.ok(line:match("%u%u"), "labels of two letters")
H.eq(#line, 80, "which take the place of as many characters")
H.keys("C-g")

-- A selection grows with the jump.
H.set_text("one two three", 0)
v:set_mark(0, true)
H.keys("M-g w")
H.type("ts")
local s, e = v:selection()
H.eq(H.buf():read(s, e - s), "one two ", "the selection goes along")
v:deactivate_mark()

-- The text changing under the labels.
H.keys("M-g w")
H.type("t")
cub.edit.insert(H.buf(), 0, "zz ")
H.type("a")
H.eq(#(cub.inline.items(v, "avy") or {}), 0, "labels go when the text changes")

-- Windows
local W = cub.window
H.set_text("one two\n", 0)
cub.commands.run("split_window_right")
local first, second = W.list()[1], W.list()[2]
H.keys("M-o")
H.eq(W.current(), second, "two windows: the other one")
H.keys("M-o")
H.eq(W.current(), first, "and back")
cub.commands.run("split_window_below")
H.eq(#W.list(), 3, "three windows")
H.keys("M-o")
H.type("3")
H.eq(W.current(), W.list()[3], "by its label")
H.keys("M-o C-g")
H.eq(W.current(), W.list()[3], "C-g stays")
local other = cub.buffer.new("other")
W.set_buffer(W.list()[1], other)
H.keys("M-o")
H.type("m1")
H.eq(W.list()[3].view.buf.name, "other", "m swaps")
H.eq(W.current(), W.list()[1], "and goes along")
H.keys("M-o")
H.type("x3")
H.eq(#W.list(), 2, "x closes")
cub.commands.run("split_window_below")
H.keys("M-o")
H.type("o1")
H.eq(#W.list(), 1, "o leaves one")
