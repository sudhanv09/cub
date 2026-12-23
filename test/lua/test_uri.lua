-- text/uri-list parsing for file drops (pure platform helper).
local core = require "core"
local C = core.C
local H = dofile("test/lua/helpers.lua")
local eq = H.eq

local function parse(src)
  if src == nil then
    local rc = tonumber(C.cub_uri_list_parse(nil, 4, nil, 0))
    return nil, rc
  end
  local n = tonumber(C.cub_uri_list_parse(src, #src, nil, 0))
  if n < 0 then return nil, n end
  local out = core.ffi.new("char[?]", math.max(n, 1))
  local got = tonumber(C.cub_uri_list_parse(src, #src, out, n))
  eq(got, n, "size matches copy")
  return core.ffi.string(out, n)
end

local function list(src)
  local s = parse(src)
  if not s then return nil end
  local out = {}
  for p in s:gmatch("[^%z]+") do out[#out + 1] = p end
  return out
end

eq(parse(""), "", "empty")
eq(#list("file:///tmp/a\n"), 1)
eq(list("file:///tmp/a")[1], "/tmp/a", "single path without newline")
eq(list("file:///tmp/a\nfile:///tmp/b\n")[2], "/tmp/b", "two paths")
eq(list("file:///tmp/a\r\nfile:///tmp/b\r\n")[2], "/tmp/b", "CRLF")
eq(list("# comment\n\nfile:///tmp/a\n#file:///nope\n")[1], "/tmp/a", "comments and blanks skipped")
eq(#list("file:///tmp/a\n#c\nhttp://example.com/x\nmailto:a@b\n"), 1, "only file URIs")
eq(list("file:///tmp/with%20space.txt")[1], "/tmp/with space.txt", "percent-encoded space")
eq(list("file:///tmp/a%23b?frag")[1], "/tmp/a#b", "encoded # is part of the name; query/fragment dropped")
eq(list("file:///tmp/100%25.txt")[1], "/tmp/100%.txt", "percent is decoded once")
eq(list("file:///tmp/%C3%BCber.txt")[1], "/tmp/\195\188ber.txt", "non-ASCII percent-encoded UTF-8")
eq(list("file:///tmp/über.txt")[1], "/tmp/\195\188ber.txt", "raw UTF-8 passes through")
eq(list("file://localhost/tmp/a")[1], "/tmp/a", "localhost authority")
eq(list("FILE:///tmp/a")[1], "/tmp/a", "scheme is case-insensitive")
eq(#list("file://otherhost/tmp/a\n"), 0, "remote host ignored")
eq(list("file:///tmp/a%2Fb")[1], "/tmp/a/b", "%2F decodes to a slash")
eq(list("file:///tmp/a%zzb")[1], "/tmp/a%zzb", "invalid escape is literal")
eq(list("file:///tmp/a%2")[1], "/tmp/a%2", "short escape is literal")
eq(#list("file:///tmp/a%00b\n"), 0, "NUL cannot be in a path")
eq(#list("file:///\n"), 1, "root path")
eq(#list("file://\nfile://localhost\nfile:/tmp/a\n/tmp/a\n"), 0, "not file:// URIs")
eq(#list("file:///tmp/a\r\r\n") , 1, "extra CR trimmed")
eq(parse(nil), nil, "null input")
eq(select(2, parse(nil)) < 0, true, "null input is an error")
local out = core.ffi.new("char[64]")
local src = "file:///tmp/a\n"
eq(tonumber(C.cub_uri_list_parse(src, #src, out, 4)), 7, "small buffer still reports full size")
eq(tonumber(C.cub_uri_list_parse(src, #src, out, -1)), -7, "negative cap is invalid")
