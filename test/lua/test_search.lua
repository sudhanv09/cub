-- cmd.search: incremental search.
jit.off()
local H = dofile("test/lua/helpers.lua")
local echo = require "echo"
local prompt = require "prompt"

local function sel()
  local s, e = H.selection()
  return s, e
end

H.set_text("one two three two one", 0)
H.keys("C-f")
H.ok(prompt.active())
H.eq(echo.last, "find: ")
H.type("t")
H.eq(echo.last, "find: t")
do local s, e = sel(); H.eq(s, 4); H.eq(e, 5) end
H.type("w")
do local s, e = sel(); H.eq(s, 4); H.eq(e, 6) end
H.type("o")
do local s, e = sel(); H.eq(s, 4); H.eq(e, 7) end
H.eq(H.point(), 7)

-- a miss shows the prompt as an error and keeps the last match
H.type("x")
H.eq(echo.last, "find: twox")
H.eq(echo.last_error, true)
do local s, e = sel(); H.eq(s, 4); H.eq(e, 7) end
H.keys("backspace")
H.eq(echo.last_error, false)

-- next match, then wrap around
H.keys("enter")
do local s, e = sel(); H.eq(s, 14); H.eq(e, 17) end
H.ok(prompt.active(), "Enter keeps searching")
H.keys("C-f")
do local s, e = sel(); H.eq(s, 4); H.eq(e, 7) end

-- Escape ends keeping the match selected, and clears the echo
H.keys("escape")
H.ok(not prompt.active())
H.eq(echo.last, "")
do local s, e = sel(); H.eq(s, 4); H.eq(e, 7) end

-- empty query: no selection change
H.set_text("abc", 1)
H.keys("C-f enter escape")
H.eq(H.selection(), nil)
H.eq(H.point(), 1)

-- search from the middle wraps to earlier matches
H.set_text("foo bar foo baz", 8)
H.keys("C-f")
H.type("bar")
do local s, e = sel(); H.eq(s, 4); H.eq(e, 7) end
H.keys("C-g")
H.eq(echo.last, "")
H.set_text("foo bar foo baz", 8)
H.keys("C-f")
H.type("foo")
do local s, e = sel(); H.eq(s, 8); H.eq(e, 11) end
H.keys("enter")
do local s, e = sel(); H.eq(s, 0); H.eq(e, 3) end
H.keys("escape")

-- matches across a leaf boundary
local chunk = string.rep("a", 2040)
H.set_text(chunk .. "needle" .. string.rep("b", 3000), 0)
H.keys("C-f")
H.type("needle")
do local s, e = sel(); H.eq(s, 2040); H.eq(e, 2046) end
H.keys("escape")
H.set_text(string.rep("a", 2046) .. "XY" .. string.rep("b", 3000), 0)
H.keys("C-f")
H.type("aXY")
do local s, e = sel(); H.eq(s, 2045); H.eq(e, 2048) end
H.keys("escape")

-- UTF-8 query
H.set_text("caf\xc3\xa9 na\xc3\xafve \xe2\x82\xac5", 0)
H.keys("C-f")
H.type("\xc3\xaf")
do local s, e = sel(); H.eq(s, 8); H.eq(e, 10) end
H.keys("escape")
H.keys("C-f")
H.type("\xe2\x82\xac5")
do local s, e = sel(); H.eq(s, 13); H.eq(e, 17) end
H.keys("escape")
