-- places: next and previous error from any buffer, preview in a list.
local H = dofile("test/lua/helpers.lua")
require("bindings").apply("emacs")
local buffer = require "buffer"
local commands = require "commands"
local window = require "window"

H.keys("M-g M-n")
H.eq(H.echo(), "No list of places")
local src = H.buf()
H.set_text("hit one\nmiss\nhit two\nmiss\nhit three", 0)
commands.run("occur", "hit")
local list = buffer.get("*Occur*")
H.eq(H.buf(), list)

H.keys("n C-o")
H.eq(H.buf(), list, "preview stays in the list")
local function source_point()
  for _, w in ipairs(window.list()) do
    if w.view.buf == src then return w.view:point() end
  end
end
H.eq(source_point(), 13, "and shows the place")

-- From the source buffer, after the place shown last.
H.keys("C-x o")
H.eq(H.buf(), src)
H.keys("M-g M-n")
H.eq(H.point(), 26)
H.eq(H.buf(), src, "in the window we are in")
H.keys("M-g M-n")
H.eq(H.echo(), "No further place in *Occur*")
H.keys("M-g M-p")
H.eq(H.point(), 13)
H.keys("C-x `")
H.eq(H.point(), 26)
H.keys("C-u")
H.type("2")
H.keys("M-g M-p")
H.eq(H.point(), 0, "count")
H.keys("M-g M-p")
H.eq(H.echo(), "No previous place in *Occur*")

-- The list follows, and a list that is gone is forgotten.
H.eq(list:byte_to_line(list.saved_point), 0)
buffer.kill(list)
H.keys("M-g M-n")
H.eq(H.echo(), "No list of places")
