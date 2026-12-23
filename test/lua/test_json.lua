-- json: decoding, encoding and round trips.
local H = dofile("test/lua/helpers.lua")
local json = require "json"

local function decodes(input)
  local v, err = json.decode(input)
  H.ok(v ~= nil, input .. ": " .. tostring(err))
  return v
end

local function refused(input, where)
  local v, err = json.decode(input)
  H.ok(v == nil and err, "accepted " .. input)
  if where then H.ok(err:find(where, 1, true), input .. ": " .. err) end
  return err
end

-- values
H.eq(decodes("true"), true)
H.eq(decodes(" \r\n\tfalse "), false)
H.eq(decodes("null"), json.null)
local obj = decodes('{"a":[1,null,{}],"b":{"c":"d"},"":0}')
H.eq(#obj.a, 3)
H.eq(obj.a[2], json.null)
H.eq(next(obj.a[3]), nil)
H.eq(obj.b.c, "d")
H.eq(obj[""], 0)

-- numbers are doubles
for text, want in pairs {
  ["0"] = 0, ["-7"] = -7, ["12.5"] = 12.5, ["-0.25e2"] = -25, ["1E+3"] = 1000, ["5e-1"] = 0.5,
  ["9007199254740992"] = 2 ^ 53, ["123456789012345678901234567890"] = 1.2345678901234568e29,
} do
  H.eq(decodes(text), want, text)
end

-- escapes and surrogate pairs
H.eq(decodes([["\"\\\/\b\f\n\r\t"]]), "\"\\/\b\f\n\r\t")
H.eq(decodes([["a\u0041\u00e9\u6F22z"]]), "aA\195\169\230\188\162z")
H.eq(decodes([["\ud83d\ude00"]]), "\240\159\152\128")
H.eq(decodes([["\u0000"]]), "\0")
local fffd = "\239\191\189"
H.eq(decodes([["\ud800"]]), fffd, "lone high surrogate")
H.eq(decodes([["\udc00x"]]), fffd .. "x", "lone low surrogate")
H.eq(decodes([["\ud800\u0041"]]), fffd .. "A", "high surrogate before a letter")
H.eq(decodes([["\ud800\ud83d\ude00"]]), fffd .. "\240\159\152\128", "high surrogate before a pair")

-- refusals, with the position
refused("", "byte 1")
refused("[1,2", "byte 5")
refused("[1,]", "byte 4")
refused('{"a":1,}', "byte 8")
refused("{a:1}", "byte 2")
refused('{"a" 1}', "byte 6")
refused("1 2", "byte 3")
refused("{} x", "trailing")
refused("[1]]", "byte 4")
refused("tru", "byte 1")
refused("01", "byte 2")
refused("1.", "byte 3")
refused("-", "byte 2")
refused(".5")
refused("+1")
refused("1e999", "out of range")
-- exponents that tonumber gives up on
refused("[1, 6863668E450803238, 2]", "out of range at byte 5")
refused("-1.5e+99999999999999999999", "out of range")
H.eq(json.decode("[1e-450803238]")[1], 0, "far too small a number is 0")
H.eq(json.decode("[0.00e450803238]")[1], 0, "0 with a huge exponent is 0")
refused("NaN")
refused('"abc', "unterminated string at byte 1")
refused('"a\nb"', "control character")
refused('"\\x"', "invalid escape")
refused('"\\u12g4"', "byte 6")
refused("[1]\0", "trailing")
refused('[\n  1,\n  ?]', "(line 3, column 3)")

-- nesting limit instead of a stack overflow
H.ok(json.decode(("["):rep(512) .. ("]"):rep(512)))
refused(("["):rep(513) .. ("]"):rep(513), "nesting too deep at byte 513")
refused(('{"a":'):rep(100000), "nesting too deep")

-- encoding
H.eq(json.encode({}), "{}")
H.eq(json.encode(json.array({})), "[]")
H.eq(json.encode(decodes("[]")), "[]", "a decoded empty array stays one")
H.eq(json.encode(decodes("{}")), "{}")
H.eq(json.encode({ 1, "a", true, json.null }), '[1,"a",true,null]')
H.eq(json.encode({ a = { false } }), '{"a":[false]}')
H.eq(json.encode(2 ^ 53), "9007199254740992")
H.eq(json.encode(-2 ^ 53), "-9007199254740992")
H.eq(json.encode(100000000000000), "100000000000000")
H.eq(json.encode(3.0), "3")
H.eq(json.encode(0.1), "0.1")
H.eq(json.encode('a"\\\0\1\n\127'), [["a\"\\\u0000\u0001\n]] .. '\127"')
H.eq(json.encode("\195\169\240\159\152\128"), '"\195\169\240\159\152\128"')
-- malformed UTF-8: one replacement per byte
for input, count in pairs {
  ["\255"] = 1, ["\128"] = 1, ["\226\130"] = 2, ["\192\175"] = 2, ["\237\160\128"] = 3,
  ["\224\128\128"] = 3, ["\244\144\128\128"] = 4, ["\240\159\152"] = 3,
} do
  H.eq(json.encode("a" .. input .. "b"), '"a' .. fffd:rep(count) .. 'b"')
end
H.eq(json.encode("\226\195\169"), '"' .. fffd .. '\195\169"', "a valid character after a truncated one survives")

local cyclic = {}
cyclic[1] = cyclic
for name, bad in pairs {
  nan = 0 / 0, inf = 1 / 0, ["-inf"] = -1 / 0, func = print, sparse = { [1] = 1, [3] = 3 },
  mixed = { 1, a = 2 }, key = { [true] = 1 }, fraction = { [1.5] = 1 }, cycle = cyclic,
} do
  H.ok(not pcall(json.encode, bad), "encoded " .. name)
end

-- round trips of random values
math.randomseed(20261224)
local pieces = { "a", " ", '"', "\\", "/", "\n", "\t", "\0", "\31", "\195\169", "\230\188\162", "\240\159\152\128", "{", "]" }
local function random_string()
  local t = {}
  for i = 1, math.random(0, 8) do t[i] = pieces[math.random(#pieces)] end
  return table.concat(t)
end
local function random_value(depth)
  local k = math.random(1, depth < 4 and 7 or 5)
  if k == 1 then return random_string() end
  if k == 2 then return math.random(-1000000, 1000000) end
  if k == 3 then return (math.random() - 0.5) * 10 ^ math.random(-20, 20) end
  if k == 4 then return math.random() < 0.5 end
  if k == 5 then return json.null end
  local t = {}
  if k == 6 then
    for i = 1, math.random(0, 4) do t[i] = random_value(depth + 1) end
    return json.array(t)
  end
  for _ = 1, math.random(0, 4) do t[random_string()] = random_value(depth + 1) end
  return t
end
local function same(a, b)
  if type(a) ~= "table" or a == json.null then return a == b end
  if type(b) ~= "table" or getmetatable(a) ~= getmetatable(b) and next(a) == nil then return false end
  for k, v in pairs(a) do
    if not same(v, b[k]) then return false end
  end
  for k in pairs(b) do
    if a[k] == nil then return false end
  end
  return true
end
for _ = 1, 2000 do
  local v = random_value(0)
  local text = json.encode(v)
  local back = decodes(text)
  H.ok(same(v, back), "round trip of " .. text)
end

print("test_json ok")
