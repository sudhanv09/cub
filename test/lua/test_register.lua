-- Registers and bookmarks.
local H = dofile("test/lua/helpers.lua")
local core = require "core"
local buffer = require "buffer"
local vars = require "vars"
local window = require "window"

local dir = os.tmpname()
os.remove(dir)
H.ok(core.file.mkdir(dir))
local paths = {}
local function path(name)
  local p = dir .. "/" .. name
  paths[#paths + 1] = p
  return p
end
local function write(p, text)
  local f = assert(io.open(p, "wb"))
  f:write(text)
  f:close()
end
local function read(p)
  local f = io.open(p, "rb")
  if not f then return nil end
  local text = f:read("*a")
  f:close()
  return text
end
local function reg(keys, name)
  H.keys(keys)
  H.type(name)
end
local function visit(p)
  H.keys("C-x C-f C-a C-k")
  H.type(p)
  H.keys("enter")
end

-- Point registers follow edits and switch buffers.
local home = buffer.current()
H.set_text("one two three\n", 4)
reg("C-x r space", "a")
H.view():set_point(0)
H.type("zero ")
reg("C-x r j", "a")
H.eq(H.point(), 9, "the register moved with the insertion")
local other = buffer.new("other")
H.keys("C-x b")
H.type("other")
H.keys("enter")
reg("C-x r j", "a")
H.eq(buffer.current(), home)
H.eq(H.point(), 9)

-- A killed buffer that visited a file is visited again on request; one without is gone.
local file = path("file.txt")
write(file, "alpha\nbeta\n")
visit(file)
H.view():set_point(8)
reg("C-x r space", "f")
buffer.kill(buffer.current())
reg("C-x r j", "f")
H.type("y")
H.eq(buffer.current().path, file)
H.eq(H.point(), 8)
buffer.kill(buffer.current())
local scratch = buffer.new("gone")
window.set_buffer(window.current(), scratch)
reg("C-x r space", "g")
buffer.kill(scratch)
reg("C-x r j", "g")
H.eq(H.echo(), "The register's buffer was killed")

reg("C-x r j", "Q")
H.eq(H.echo(), "Register Q is empty")

-- Text: s copies, C-u s also deletes, i inserts with point after and mark before.
window.set_buffer(window.current(), home)
H.set_text("hello world\n", 0)
H.keys("C-space C-e")
reg("C-x r s", "t")
H.set_text("[]", 1)
reg("C-x r i", "t")
H.eq(H.text(), "[hello world]")
H.eq(H.point(), 12)
H.eq(H.view():raw_mark(), 1)
H.set_text("cut me", 0)
H.keys("C-space C-f C-f C-f C-u")
reg("C-x r s", "u")
H.eq(H.text(), " me")
reg("C-x r i", "u")
H.eq(H.text(), "cut me")
reg("C-x r j", "u")
H.ok(H.echo():find("position"), H.echo())

-- Numbers: from the prefix, from the text at point, incremented.
H.set_text("41 rest", 0)
reg("C-x r n", "k")
H.eq(H.point(), 2, "point moves past the number")
reg("C-x r +", "k")
H.set_text("", 0)
reg("C-x r i", "k")
H.eq(H.text(), "42")
H.keys("C-u")
H.type("10")
reg("C-x r +", "k")
H.keys("C-u")
H.type("5")
reg("C-x r n", "m")
H.set_text("", 0)
reg("C-x r i", "k")
H.type(" ")
reg("C-x r i", "m")
H.eq(H.text(), "52 5")

-- + appends the region to a text or empty register.
H.set_text("abcd", 0)
H.keys("C-space C-f")
reg("C-x r +", "p")
H.keys("C-space C-f")
reg("C-x r +", "p")
H.set_text("", 0)
reg("C-x r i", "p")
H.eq(H.text(), "ab")

-- A rectangle register.
H.set_text("abc\ndef\n", 1)
H.keys("C-x space C-n C-f")
reg("C-x r s", "R")
H.set_text("..\n..\n", 1)
reg("C-x r i", "R")
H.eq(H.text(), ".b.\n.e.\n")

-- Window layouts.
window.delete_others()
H.set_text("home text\n", 3)
H.keys("C-x 2 C-x o C-x b")
H.type("other")
H.keys("enter")
H.keys("C-x 3")
local third = buffer.new("third")
H.keys("C-x o C-x b")
H.type("third")
H.keys("enter")
reg("C-x r w", "v")
local function shown()
  local names = {}
  for _, w in ipairs(window.list()) do names[#names + 1] = w.view.buf.name end
  return table.concat(names, ",")
end
local layout = shown()
H.eq(layout, home.name .. ",other,third")
H.keys("C-x 1")
H.eq(#window.list(), 1)
reg("C-x r j", "v")
H.eq(shown(), layout)
H.eq(window.current().view.buf, third, "the selected window is restored")
window.select(window.list()[1])
H.eq(H.point(), 3)
H.keys("C-x 1")
buffer.kill(third)
reg("C-x r j", "v")
H.eq(shown(), home.name .. ",other", "the window of a killed buffer is left out")
H.keys("C-x 1")

require("commands").run("list_registers")
local listing = H.text()
H.ok(listing:find("SPC") == nil, "no register named SPC yet")
H.ok(listing:find("k  number 52", 1, true), listing)
H.ok(listing:find("v  window layout", 1, true), listing)
H.keys("q")
H.ok(not buffer.get("*Registers*"), "q closes the list")
H.keys("C-x 1")

-- Bookmarks. Headless runs keep them in memory until a file is named.
H.eq(vars.get("bookmark_file"), nil)
local marks = path("state/cub/bookmarks")
paths[#paths + 1] = dir .. "/state/cub"
paths[#paths + 1] = dir .. "/state"
H.ok(vars.set("bookmark_file", marks))
local book = path("book.txt")
write(book, "intro\nchapter one\n\tindented target line\nthe end\n")
visit(book)
local target = H.text():find("target", 1, true) - 1
H.view():set_point(target)
H.keys("C-x r m")
H.type("spot")
H.keys("enter")
H.eq(H.echo(), "Bookmark spot set")
H.ok(read(marks):find("spot\t" .. book, 1, true), "saved at once")
H.ok(read(marks):find("\\tindented", 1, true), "tabs are escaped")

-- The text moved: the surroundings find it again, also in a fresh buffer.
H.view():set_point(0)
H.type("new first line\nand another\n")
H.keys("C-x C-s")
buffer.kill(buffer.current())
H.keys("C-x r b")
H.type("spot")
H.keys("enter")
H.eq(buffer.current().path, book)
H.eq(H.point(), H.text():find("target", 1, true) - 1)

-- Part of the context changed: one side still finds it.
local pos = H.text():find("\tindented", 1, true) - 1
require("edit").replace(buffer.current(), pos, pos + #"\tindented", "changed")
H.view():set_point(0)
H.keys("C-x r b")
H.type("spot")
H.keys("enter")
H.eq(H.point(), H.text():find("target", 1, true) - 1)
H.keys("C-/")

-- The list: rename, delete, refresh, jump.
H.view():set_point(0)
H.keys("C-x r m")
H.keys("enter")
H.ok(read(marks):find("book.txt\t", 1, true), "the default name is the buffer's")
H.keys("C-x r m")
H.type("extra")
H.keys("enter")
H.keys("C-x r l")
H.eq(buffer.current().name, "*Bookmark List*")
local function row(name)
  local text = H.text()
  H.view():set_point((assert(text:find("\n. " .. name))))
end
row("extra")
H.keys("d")
H.ok(H.text():find("\nD extra"), "d flags")
row("extra")
H.keys("u")
H.ok(not H.text():find("\nD "), "u unflags")
row("extra")
H.keys("d")
H.ok(read(marks):find("extra\t", 1, true), "flagging deletes nothing")
H.keys("x")
H.ok(not read(marks):find("extra\t", 1, true), "x deletes the flagged")
H.ok(not H.text():find("extra"))
row("spot")
H.keys("r C-a C-k")
H.type("renamed")
H.keys("enter")
H.ok(read(marks):find("renamed\t", 1, true))
H.ok(not read(marks):find("spot\t", 1, true))
-- Another session added a line: g shows it.
write(marks, read(marks) .. "zz\t" .. file .. "\t2\tpha\tal\n")
H.keys("g")
H.ok(H.text():find("\n  zz"), "g rereads the file")
row("zz")
H.keys("enter")
H.ok(not buffer.get("*Bookmark List*"), "RET closes the list")
H.eq(buffer.current().path, file)
H.eq(H.point(), 2)

-- The file is data: nothing in it runs, and one that cannot be read is left as it is.
local good = read(marks)
write(marks, "os.exit(1)\n")
H.keys("C-x r m")
H.type("nope")
H.keys("enter")
H.ok(H.echo():find("Cannot read bookmarks"), H.echo())
H.eq(read(marks), "os.exit(1)\n")
write(marks, good)

-- A write that fails is reported and the old file stays.
H.ok(core.file.chmod(dir .. "/state/cub", 320)) -- 0500
H.keys("C-x r m")
H.type("unsaved")
H.keys("enter")
H.ok(H.echo():find("Cannot save bookmarks"), H.echo())
H.eq(read(marks), good)
H.ok(core.file.chmod(dir .. "/state/cub", 448))
H.keys("C-x r m")
H.type("later")
H.keys("enter")
H.ok(read(marks):find("unsaved\t", 1, true), "the unsaved bookmark is written with the next one")
H.ok(read(marks):find("later\t", 1, true))

for i = #paths, 1, -1 do
  if not os.remove(paths[i]) then core.file.rmdir(paths[i]) end
end
core.file.rmdir(dir .. "/state/cub")
core.file.rmdir(dir .. "/state")
core.file.rmdir(dir)
