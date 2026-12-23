-- Inline text groups: following edits and undo, groups, clearing, what core shows of
-- them, vertical motion and pushing only what is near the screen.
local H = dofile("test/lua/helpers.lua")
local core = require "core"
local inline = require "inline"
local edit = require "edit"
local buffer = require "buffer"

H.set_text("alpha beta\nsecond line here\nthird", 0)
local buf, v = H.buf(), H.view()
local CELL = core.ui.metrics().char_w

local function positions(target, ns)
  local out = {}
  for i, item in ipairs(inline.items(target, ns)) do out[i] = item.pos end
  return table.concat(out, ",")
end

-- The x core shows point at pos, in cells.
local function cells(pos)
  v:set_point(pos)
  v:sync()
  return core.ui.point_x(v.id) / CELL
end

local function fails(pat, fn)
  local ok, err = pcall(fn)
  H.ok(not ok and tostring(err):match(pat), "expected error " .. pat .. ", got " .. tostring(err))
end

fails("out of range", function() inline.set(buf, "a", { { pos = buf:len() + 1, text = "x" } }) end)
fails("unknown kind", function() inline.set(buf, "a", { { pos = 0, text = "x", kind = "before" } }) end)
fails("unknown face", function() inline.set(buf, "a", { { pos = 0, text = "x", face = "no-such" } }) end)
H.eq(#inline.namespaces(buf), 0, "a rejected set leaves nothing")

-- Two groups: both widen the line, cleared one by one.
inline.set(buf, "types", { { pos = 6, text = ": T" }, { pos = 0, text = "" } })
inline.set(buf, "names", { { pos = 6, text = "n=" }, { pos = 10, text = "message", kind = "end" } })
H.eq(table.concat(inline.namespaces(buf), " "), "types names")
H.eq(positions(buf, "types"), "6", "empty texts are dropped")
H.eq(cells(5), 5, "before the items")
H.eq(cells(6), 11, "after both items at its pos")
H.eq(cells(10), 15, "a message after the line takes no width")
inline.clear(buf, "names")
H.eq(cells(6), 9)
inline.clear(buf, "types")
H.eq(cells(6), 6)
inline.clear(buf, "types")

-- A view's group shows in that view and does not follow edits.
inline.set(v, "mine", { { pos = 2, text = "[]" } })
H.eq(cells(3), 5)
edit.insert(buf, 0, "zz")
H.eq(positions(v, "mine"), "2")
edit.delete(buf, 0, 2)
inline.clear(v, "mine")

-- Items stay with their character through edits and undo.
local function reset()
  inline.set(buf, "t", { { pos = 2, text = "a" }, { pos = 6, text = "b" }, { pos = 10, text = "c", kind = "end" } })
end
reset()
edit.insert(buf, 0, "xy")
H.eq(positions(buf, "t"), "4,8,12", "insert before")
H.keys("C-/")
H.eq(H.text(), "alpha beta\nsecond line here\nthird")
H.eq(positions(buf, "t"), "2,6,10", "undo of the insert")

edit.insert(buf, 6, "new ")
H.eq(positions(buf, "t"), "2,10,14", "insert at an item's pos: it stays with its character")
edit.delete(buf, 6, 10)
H.eq(positions(buf, "t"), "2,6,10")

edit.insert(buf, 7, "q")
H.eq(positions(buf, "t"), "2,6,11", "insert after the character")
edit.delete(buf, 7, 8)

edit.delete(buf, 5, 7) -- the space and the b of beta
H.eq(positions(buf, "t"), "2,8", "deleting the character removes the item")
H.eq(cells(5), 6, "core sees it gone")
H.keys("C-/")
H.eq(positions(buf, "t"), "2,10", "undoing the deletion does not bring it back")
H.eq(cells(6), 7)

reset()
edit.replace(buf, 1, 4, "LPH")
H.eq(positions(buf, "t"), "6,10", "replaced characters lose their items")

-- Typing through the command loop: what core shows follows.
H.set_text("abcdef", 3)
inline.set(buf, "t", { { pos = 3, text = "__" } })
H.eq(cells(3), 5)
H.type("x")
H.eq(H.text(), "abcxdef")
H.eq(positions(buf, "t"), "4")
H.eq(H.point(), 4)
H.eq(core.ui.point_x(v.id) / CELL, 6, "the cursor is after the inline text")
H.keys("left")
H.eq(H.point(), 3)
H.eq(core.ui.point_x(v.id) / CELL, 3)
H.keys("right")
H.eq(H.point(), 4, "moving by character skips over it")

-- Up and down keep the visual column; columns elsewhere are the buffer's.
H.set_text("abcdefgh\nabcdefgh\nabcdefgh", 6)
inline.set(buf, "t", { { pos = 11, text = "XXX" } })
v:sync()
H.keys("down")
H.eq(H.point(), 12, "column 6 of the screen is column 3 of the text")
H.eq(buf:column(H.point(), 8), 3)
H.keys("down")
H.eq(H.point(), 24, "the goal column is kept")
H.keys("up up")
H.eq(H.point(), 6)
v:set_point(3)
H.keys("down")
H.eq(H.point(), 11, "a column inside the inline text gives its pos")

-- A tab after inline text stops where it is seen to.
H.set_text("a\tb\nabcdefghij", 0)
inline.set(buf, "t", { { pos = 1, text = "123456" } })
v:set_point(2)
v:sync()
local tab_x = core.ui.point_x(v.id) / CELL
H.eq(v:visual_column(2), tab_x, "visual column of the character after a tab")
H.keys("down")
H.eq(H.point(), 4 + tab_x, "down from after the tab")

-- Scrolling sideways counts the inline text.
H.set_text("short", 5)
inline.set(buf, "t", { { pos = 0, text = string.rep("-", 200) } })
v:sync()
H.ok(v.scroll_x > 0, "point pushed off screen by inline text is scrolled to")
inline.clear(buf, "t")
v:set_point(0)
v:sync()
H.eq(v.scroll_x, 0)

-- Only the items near the visible lines are pushed, and more as the view moves.
local lines = {}
for i = 1, 1000 do lines[i] = "line" end
H.set_text(table.concat(lines, "\n"), 0)
local real_set_inline = core.ui.set_inline
local last
core.ui.set_inline = function(id, arr, n)
  last = {}
  for i = 0, n - 1 do last[#last + 1] = tonumber(arr[i].pos) end
  real_set_inline(id, arr, n)
end
local items = {}
for i = 0, 999 do items[#items + 1] = { pos = i * 5, text = "h" } end
inline.set(buf, "t", items)
v:sync()
H.ok(#last > 0 and #last < 200, "pushed " .. #last .. " of 1000")
H.eq(last[1], 0)
v:set_point(900 * 5)
v:sync()
H.ok(#last < 200 and last[1] > 0, "pushed around the new place")
H.eq(cells(900 * 5 + 2), 3, "the item on the line scrolled to is there")
core.ui.set_inline = real_set_inline

-- Clearing the last group takes the items off the screen.
inline.clear(buf, "t")
H.eq(cells(900 * 5 + 2), 2)

-- Away to another buffer and back before anything is drawn: the items are still shown.
H.set_text("abcdef", 0)
inline.set(buf, "t", { { pos = 1, text = "__" } })
H.eq(cells(3), 5)
local away = buffer.new("inline-away")
v:set_buffer(away)
v:set_buffer(buf)
H.eq(cells(3), 5)
inline.clear(buf, "t")
buffer.kill(away)

-- A killed buffer and a reloaded one have no items left.
local other = buffer.new("inline-other")
edit.insert(other, 0, "text")
inline.set(other, "t", { { pos = 0, text = "x" } })
buffer.kill(other)
H.eq(#inline.namespaces(other), 0)

local path = "build/inline_load_test.txt"
local f = assert(io.open(path, "w"))
f:write("on disk")
f:close()
H.set_text("in memory", 0)
inline.set(buf, "t", { { pos = 3, text = "x" } })
assert(buf:load(path))
H.eq(#inline.namespaces(buf), 0, "load replaces the text the items belonged to")
os.remove(path)
