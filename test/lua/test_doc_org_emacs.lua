--- Stored expected output from Emacs Org 9.7; runs without Emacs.
-- The expected file was produced by scripts/org_oracle.el over the listed
-- sample and generated documents.
local doc = require "doc"
local dump = dofile("scripts/org_dump.lua")
local files = {
  "test/data/doc/sample.org",
  "test/data/doc/emacs/doc1.org",
  "test/data/doc/emacs/doc2.org",
  "test/data/doc/emacs/doc3.org",
  "test/data/doc/emacs/doc4.org",
}
local function read(path)
  local f = assert(io.open(path, "rb"))
  local s = f:read("*a")
  f:close()
  return s
end
local expected = read("test/data/doc/org_expected.txt")
local got = {}
for _, path in ipairs(files) do
  local tree = doc.parse(read(path), "org")
  for _, line in ipairs(dump.dump(tree)) do got[#got + 1] = line end
end
local got_text = table.concat(got, "\n") .. "\n"
if got_text ~= expected then
  local a, b = {}, {}
  for l in (expected .. "\n"):gmatch("(.-)\n") do a[#a + 1] = l end
  for l in (got_text .. "\n"):gmatch("(.-)\n") do b[#b + 1] = l end
  for i = 1, math.max(#a, #b) do
    if a[i] ~= b[i] then
      error(string.format("stored Org mismatch at line %d:\nexpected: %s\ngot:      %s", i, tostring(a[i]), tostring(b[i])))
    end
  end
  error("stored Org mismatch in length")
end
print("stored Emacs Org corpus: ok (" .. #files .. " documents)")
