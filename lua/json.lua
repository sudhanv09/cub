-- json: JSON text <-> Lua values, pure LuaJIT.
--
--   json.decode(string) -> value | nil, message
--       objects and arrays become tables, numbers doubles, null json.null, "[]" a
--       table marked as an array. The message names what is wrong and where (byte,
--       line, column; 1-based, in bytes). Refused: anything but one JSON value and
--       white space, numbers too large for a double, more than 512 nested levels.
--       A lone surrogate escape becomes U+FFFD; other bytes of strings pass as they are.
--   json.encode(value) -> string
--       a table with keys 1..n is an array, one with string keys an object; {} is
--       "{}" and json.array({}) "[]". Malformed UTF-8 becomes U+FFFD (one per byte).
--       Integers up to 2^53 have no exponent or ".0". Raises on NaN, infinity, a
--       function or other such value, mixed or sparse tables, and nesting past 512.
--   json.valid_utf8(s, bad?) -> s with every byte of malformed UTF-8 replaced by
--                    `bad` (default U+FFFD); s itself when there is none
--   json.null        the value of null
--   json.array(t)    marks t so that it encodes as "[]" when empty; returns t
local ffi = require "ffi"
local bit = require "bit"

local byte, char, sub, format, concat = string.byte, string.char, string.sub, string.format, table.concat
local floor, huge = math.floor, math.huge
local band, bor, rshift, lshift = bit.band, bit.bor, bit.rshift, bit.lshift

local MAX_DEPTH = 512

local M = {}
M.null = setmetatable({}, { __tostring = function() return "null" end })

local ARRAY = {}
function M.array(t) return setmetatable(t, ARRAY) end

local function utf8_char(cp)
  if cp < 0x80 then return char(cp) end
  if cp < 0x800 then return char(bor(0xC0, rshift(cp, 6)), bor(0x80, band(cp, 63))) end
  if cp < 0x10000 then
    return char(bor(0xE0, rshift(cp, 12)), bor(0x80, band(rshift(cp, 6), 63)), bor(0x80, band(cp, 63)))
  end
  return char(bor(0xF0, rshift(cp, 18)), bor(0x80, band(rshift(cp, 12), 63)),
    bor(0x80, band(rshift(cp, 6), 63)), bor(0x80, band(cp, 63)))
end

local REPLACEMENT = utf8_char(0xFFFD)

---------------------------------------------------------------------------
-- Decoding. `s` is the input, `p` its bytes (p[n] is the terminating NUL, which
-- no rule accepts, so scans need no bound check); indices into p are 0-based.
---------------------------------------------------------------------------

local s, p, n

local function fail(i, what)
  error({ at = i, what = what }, 0)
end

local function unexpected(i, wanted)
  if i >= n then fail(i, "unexpected end of input, expected " .. wanted) end
  fail(i, "expected " .. wanted)
end

local function skip(i)
  local c = p[i]
  while c == 32 or c == 10 or c == 13 or c == 9 do
    i = i + 1
    c = p[i]
  end
  return i, c
end

local ESCAPES = { [34] = '"', [92] = "\\", [47] = "/", [98] = "\b", [102] = "\f", [110] = "\n", [114] = "\r", [116] = "\t" }

local function hex4(i)
  local v = 0
  for k = i, i + 3 do
    local c = p[k]
    local d
    if c >= 48 and c <= 57 then
      d = c - 48
    else
      c = bor(c, 32)
      if c < 97 or c > 102 then fail(k, "expected four hex digits after \\u") end
      d = c - 87
    end
    v = v * 16 + d
  end
  return v
end

-- The escape whose backslash is at i -> its text, the index after it.
local function escape(i)
  local c = p[i + 1]
  if c ~= 117 then
    local e = ESCAPES[c]
    if not e then fail(i, "invalid escape") end
    return e, i + 2
  end
  local cp = hex4(i + 2)
  i = i + 6
  if cp >= 0xD800 and cp <= 0xDFFF then
    if cp < 0xDC00 and p[i] == 92 and p[i + 1] == 117 then
      local low = hex4(i + 2)
      if low >= 0xDC00 and low <= 0xDFFF then
        return utf8_char(0x10000 + lshift(cp - 0xD800, 10) + (low - 0xDC00)), i + 6
      end
    end
    return REPLACEMENT, i
  end
  return utf8_char(cp), i
end

-- The string whose first byte after the quote is at i -> value, index after it.
local function str(i)
  local open, run, parts, count = i - 1, i, nil, 0
  while true do
    local c = p[i]
    if c == 34 then
      local last = sub(s, run + 1, i)
      if not parts then return last, i + 1 end
      parts[count + 1] = last
      return concat(parts), i + 1
    elseif c == 92 then
      parts = parts or {}
      local piece = sub(s, run + 1, i)
      local e
      e, i = escape(i)
      parts[count + 1], parts[count + 2] = piece, e
      count = count + 2
      run = i
    elseif c < 32 then
      if i >= n then fail(open, "unterminated string") end
      fail(i, "control character in string")
    else
      i = i + 1
    end
  end
end

local function digits(i)
  local c = p[i]
  if c < 48 or c > 57 then unexpected(i, "a digit") end
  repeat
    i = i + 1
    c = p[i]
  until c < 48 or c > 57
  return i, c
end

local function number(i)
  local start, negative = i, false
  if p[i] == 45 then
    negative = true
    i = i + 1
  end
  local c, v = p[i], 0
  if c == 48 then
    i = i + 1
    c = p[i]
  elseif c >= 49 and c <= 57 then
    repeat
      v = v * 10 + (c - 48)
      i = i + 1
      c = p[i]
    until c < 48 or c > 57
  else
    unexpected(i, "a digit")
  end
  -- Short integers are exact as accumulated; the rest goes through tonumber.
  if c ~= 46 and c ~= 101 and c ~= 69 and i - start <= 15 then
    return negative and -v or v, i
  end
  if c == 46 then i, c = digits(i + 1) end
  if c == 101 or c == 69 then
    i = i + 1
    if p[i] == 43 or p[i] == 45 then i = i + 1 end
    i = digits(i)
  end
  local digits_text = sub(s, start + 1, i)
  v = tonumber(digits_text)
  -- LuaJIT gives nil for exponents beyond about a million: 0 or out of range.
  if not v and (digits_text:find("[eE]%-") or not digits_text:find("^%-?[0.]*[1-9]")) then v = 0 end
  if not v or v == huge or v == -huge then fail(start, "number out of range") end
  return v, i
end

local value

local function object(i, depth)
  local t = {}
  local c
  i, c = skip(i)
  if c == 125 then return t, i + 1 end
  while true do
    if c ~= 34 then unexpected(i, "a string key") end
    local key, v
    key, i = str(i + 1)
    i, c = skip(i)
    if c ~= 58 then unexpected(i, "':'") end
    v, i = value(i + 1, depth)
    t[key] = v
    i, c = skip(i)
    if c == 125 then return t, i + 1 end
    if c ~= 44 then unexpected(i, "',' or '}'") end
    i, c = skip(i + 1)
  end
end

local function array(i, depth)
  local t = {}
  local c
  i, c = skip(i)
  if c == 93 then return M.array(t), i + 1 end
  local k = 0
  while true do
    k = k + 1
    t[k], i = value(i, depth)
    i, c = skip(i)
    if c == 93 then return t, i + 1 end
    if c ~= 44 then unexpected(i, "',' or ']'") end
    i = i + 1
  end
end

function value(i, depth)
  local c
  i, c = skip(i)
  if c == 34 then return str(i + 1) end
  if c == 123 or c == 91 then
    if depth == MAX_DEPTH then fail(i, "nesting too deep") end
    if c == 123 then return object(i + 1, depth + 1) end
    return array(i + 1, depth + 1)
  end
  if c == 45 or (c >= 48 and c <= 57) then return number(i) end
  if c == 116 and sub(s, i + 1, i + 4) == "true" then return true, i + 4 end
  if c == 102 and sub(s, i + 1, i + 5) == "false" then return false, i + 5 end
  if c == 110 and sub(s, i + 1, i + 4) == "null" then return M.null, i + 4 end
  unexpected(i, "a value")
end

local function document()
  local v, i = value(0, 0)
  i = skip(i)
  if i < n then fail(i, "trailing characters after the value") end
  return v
end

function M.decode(input)
  s, p, n = input, ffi.cast("const uint8_t*", input), #input
  local ok, result = pcall(document)
  s, p = nil, nil
  if ok then return result end
  if type(result) ~= "table" then error(result, 0) end
  local line, start = 1, 0
  local nl = input:find("\n", 1, true)
  while nl and nl <= result.at do
    line, start = line + 1, nl
    nl = input:find("\n", nl + 1, true)
  end
  return nil, format("json: %s at byte %d (line %d, column %d)", result.what, result.at + 1, line, result.at - start + 1)
end

---------------------------------------------------------------------------
-- Encoding
---------------------------------------------------------------------------

-- s with every byte of malformed UTF-8 replaced by `bad`, from the first high byte at i.
local function replace_bad(str_, i, bad)
  local q, len = ffi.cast("const uint8_t*", str_), #str_
  local parts, run = nil, 0
  -- q[len] is NUL, which no continuation test accepts.
  while i < len do
    local c = q[i]
    local size = 1
    if c >= 0x80 then
      local c1 = q[i + 1]
      size = 0
      if c >= 0xC2 and c <= 0xDF then
        if band(c1, 0xC0) == 0x80 then size = 2 end
      elseif c >= 0xE0 and c <= 0xEF then
        if band(c1, 0xC0) == 0x80 and (c ~= 0xE0 or c1 >= 0xA0) and (c ~= 0xED or c1 < 0xA0)
          and band(q[i + 2], 0xC0) == 0x80 then
          size = 3
        end
      elseif c >= 0xF0 and c <= 0xF4 then
        if band(c1, 0xC0) == 0x80 and (c ~= 0xF0 or c1 >= 0x90) and (c ~= 0xF4 or c1 < 0x90)
          and band(q[i + 2], 0xC0) == 0x80 and band(q[i + 3], 0xC0) == 0x80 then
          size = 4
        end
      end
    end
    if size == 0 then
      parts = parts or {}
      parts[#parts + 1] = sub(str_, run + 1, i)
      parts[#parts + 1] = bad
      i = i + 1
      run = i
    else
      i = i + size
    end
  end
  if not parts then return str_ end
  parts[#parts + 1] = sub(str_, run + 1)
  return concat(parts)
end

function M.valid_utf8(v, bad)
  local high = v:find("[\128-\255]")
  if high then return replace_bad(v, high - 1, bad or REPLACEMENT) end
  return v
end

local QUOTED = { ['"'] = '\\"', ["\\"] = "\\\\", ["\b"] = "\\b", ["\f"] = "\\f", ["\n"] = "\\n", ["\r"] = "\\r", ["\t"] = "\\t" }
for c = 0, 31 do
  QUOTED[char(c)] = QUOTED[char(c)] or format("\\u%04x", c)
end

local function quote(v)
  v = M.valid_utf8(v)
  if v:find('[%z\1-\31"\\]') then v = v:gsub('[%z\1-\31"\\]', QUOTED) end
  return '"' .. v .. '"'
end

local function encode_number(v)
  if v ~= v or v == huge or v == -huge then error("json: cannot encode " .. tostring(v), 0) end
  if v == floor(v) and v >= -2 ^ 53 and v <= 2 ^ 53 then return format("%.0f", v) end
  local short = format("%.14g", v)
  if tonumber(short) == v then return short end
  return format("%.17g", v)
end

local function encode(v, out, depth)
  local kind = type(v)
  if kind == "string" then
    out[#out + 1] = quote(v)
  elseif kind == "number" then
    out[#out + 1] = encode_number(v)
  elseif kind == "boolean" then
    out[#out + 1] = v and "true" or "false"
  elseif v == M.null then
    out[#out + 1] = "null"
  elseif kind == "table" then
    if depth == MAX_DEPTH then error("json: nesting too deep", 0) end
    local count, max, strings = 0, 0, false
    for k in pairs(v) do
      if type(k) == "string" then
        strings = true
      elseif type(k) == "number" and k >= 1 and k == floor(k) then
        count = count + 1
        if k > max then max = k end
      else
        error("json: cannot encode a table with a key " .. tostring(k), 0)
      end
    end
    if count > 0 then
      if strings or count ~= max then error("json: cannot encode a sparse or mixed table", 0) end
      out[#out + 1] = "["
      for k = 1, max do
        if k > 1 then out[#out + 1] = "," end
        encode(v[k], out, depth + 1)
      end
      out[#out + 1] = "]"
    elseif not strings then
      out[#out + 1] = getmetatable(v) == ARRAY and "[]" or "{}"
    else
      local sep = "{"
      for k, item in pairs(v) do
        out[#out + 1] = sep
        out[#out + 1] = quote(k)
        out[#out + 1] = ":"
        encode(item, out, depth + 1)
        sep = ","
      end
      out[#out + 1] = "}"
    end
  else
    error("json: cannot encode a " .. kind, 0)
  end
end

function M.encode(v)
  local out = {}
  encode(v, out, 0)
  return concat(out)
end

return M
