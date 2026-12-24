-- dired_filter (/): narrows the listing while typing; Enter keeps, C-g restores; marks stay.
local H = dofile("test/lua/helpers.lua")
require("bindings").apply("emacs")
local core = require "core"
local commands = require "commands"
local dired = require "dired"

local dir = os.tmpname()
os.remove(dir)
assert(core.file.mkdir(dir, 448))
for _, name in ipairs { "apple.lua", "banana.lua", "cherry.txt" } do
  assert(io.open(dir .. "/" .. name, "w")):close()
end
require("cmd.dired").open_dir(dir)
local buf = H.buf()
assert(buf.dired, "in Dired")
local function names()
  local out = {}
  for _, e in ipairs(dired.entries(buf)) do
    if e.name ~= "." and e.name ~= ".." then out[#out + 1] = e.name end
  end
  return table.concat(out, " ")
end
local function goto_name(name)
  H.view():set_point((dired.name_range(buf, dired.line_of(buf, name))))
end
local function at() return dired.entry_at(buf).name end

goto_name("cherry.txt")
H.keys("m")
goto_name("banana.lua")
H.keys("/")
H.type("lua")
H.eq(names(), "apple.lua banana.lua", "narrowed while typing")
H.keys("C-g")
H.eq(names(), "apple.lua banana.lua cherry.txt", "C-g restores")
H.eq(at(), "banana.lua", "and point")

H.keys("/")
H.type("lua ban")
H.keys("enter")
H.eq(names(), "banana.lua", "Enter keeps, words in any order")
H.keys("g")
H.eq(names(), "banana.lua", "rereading keeps the filter")
H.keys("/")
for _ = 1, 7 do H.keys("backspace") end
H.keys("enter")
H.eq(names(), "apple.lua banana.lua cherry.txt", "empty removes")
goto_name("cherry.txt")
H.eq(dired.marked(buf)[1].name, "cherry.txt", "the mark survived")

-- With every marked file hidden, a file operation must not take the one at point instead.
H.keys("/")
H.type("lua")
H.keys("enter")
goto_name("banana.lua")
for _, cmd in ipairs { "dired_do_delete", "dired_do_kill_lines" } do
  commands.run(cmd)
  H.ok(H.echo():find("hidden (1)", 1, true), cmd .. ": " .. H.echo())
  H.eq(names(), "apple.lua banana.lua", cmd .. " did nothing")
end
H.ok(core.file.stat(dir .. "/banana.lua"), "still there")
H.keys("/")
for _ = 1, 3 do H.keys("backspace") end
H.keys("enter")

H.keys("/")
H.type("zzz")
H.eq(names(), "", "nothing matches")
H.keys("enter")
H.keys("/")
H.keys("C-g")
H.eq(names(), "", "C-g goes back to the filter there was")
os.execute("rm -rf '" .. dir .. "'")
