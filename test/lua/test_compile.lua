-- cmd.compile: output, places, next and previous error, run again, stop.
local H = dofile("test/lua/helpers.lua")
require("bindings").apply("emacs")
local buffer = require "buffer"
local commands = require "commands"
local core = require "core"
local decor = require "decor"
local files = require "cmd.files"
local proc = require "proc"
local window = require "window"

local dir = os.tmpname()
os.remove(dir)
assert(core.file.mkdir(dir, 448))
assert(core.file.mkdir(dir .. "/.git", 448))
assert(core.file.mkdir(dir .. "/sub", 448))
local function write(name, text)
  local f = assert(io.open(dir .. "/" .. name, "wb"))
  f:write(text)
  f:close()
end
write("a.c", "one\ntwo\nthree\n")
write("src.rs", "fn main() {}\n")
write("m.py", "x\ny\n")
write("sub/s.go", "1\n2\n3\n")
write("out.txt", table.concat({
  "a.c:2:2: error: bad",
  "  --> src.rs:1:4",
  '  File "m.py", line 2, in f',
  "lua: a.c:3: in main chunk",
  "make[1]: Entering directory '" .. dir .. "/sub'",
  "./s.go:3:1: broken",
  "make[1]: Leaving directory '" .. dir .. "/sub'",
  "nowhere.c:1:1: no such file, 12:30 is a time",
  "\27[31ma.c\27[0m:1: coloured",
  "\255\254 not text:: :5:",
}, "\n") .. "\n")

commands.run(function() files.visit(dir .. "/a.c") end)
local src = H.buf()

local function run(cmd)
  H.keys("C-c c")
  H.keys("C-a C-k")
  H.type(cmd)
  H.keys("enter")
  assert(proc.wait(nil, 5000))
  return buffer.get("*Compile*")
end
local function at(name, line, col)
  H.eq(H.buf().path, dir .. "/" .. name)
  local pos = H.point()
  H.eq(H.buf():byte_to_line(pos) + 1, line, name .. " line")
  H.eq(pos - H.buf():line_to_byte(line - 1) + 1, col, name .. " column")
end

local out = run("cat out.txt; exit 3")
H.eq(H.buf(), src, "the focus stays")
H.ok(out:text():find("a.c:2:2: error: bad", 1, true))
H.ok(out:text():find("\nCompilation failed, exit status 3\n", 1, true), out:text())
H.ok(not out:text():find("\27", 1, true), "no escapes")
H.eq(#out._links, 6, "links")
H.ok(#decor.spans(out, "compile") > 0, "coloured")

H.keys("M-g M-n")
at("a.c", 2, 2)
H.keys("M-g M-n")
at("src.rs", 1, 4)
H.keys("M-g M-n")
at("m.py", 2, 1)
H.keys("M-g M-n")
at("a.c", 3, 1)
H.keys("M-g M-n")
at("sub/s.go", 3, 1)
H.keys("M-g M-n")
at("a.c", 1, 1)
H.keys("M-g M-n")
H.eq(H.echo(), "No further place in *Compile*")
H.keys("M-g M-p")
at("sub/s.go", 3, 1)

-- The prompt has the project's last command; read-only output; g runs again.
H.keys("C-c c")
H.eq(H.minibuffer(), "Compile command: cat out.txt; exit 3")
H.keys("C-g")
for _, w in ipairs(window.list()) do
  if w.view.buf == out then window.select(w) end
end
H.eq(H.buf(), out)
local before = out:text()
H.type("x")
H.eq(out:text(), before, "read-only")
write("out.txt", "a.c:3:1: other\n")
H.keys("g")
assert(proc.wait(nil, 5000))
H.ok(out:text():find("other", 1, true) and not out:text():find("error: bad", 1, true))
H.view():set_point(0)
H.keys("n enter")
at("a.c", 3, 1)

-- No output, a last line without a newline, a command that does not exist.
out = run("true")
H.ok(out:text():find("exit status 0", 1, true))
H.keys("M-g M-n")
H.eq(H.echo(), "No further place in *Compile*")
out = run("printf 'a.c:1: tail'")
H.ok(out:text():find("a.c:1: tail\n", 1, true))
out = run("no_such_program_xyz")
H.ok(out:text():find("exit status 127", 1, true), out:text())

-- Stop ends the whole process group.
H.keys("C-c c")
H.keys("C-a C-k")
H.type("echo started; sleep 30; echo late")
H.keys("enter")
local deadline = core.sys.now() + 3000
while not out:text():find("\nstarted", 1, true) and core.sys.now() < deadline do
  proc.wait(nil, 20)
end
H.ok(out:text():find("\nstarted", 1, true), "output arrives while it runs")
commands.run("compile_stop")
assert(proc.wait(nil, 5000))
H.ok(out:text():find("Compilation stopped", 1, true), out:text())
H.ok(not out:text():find("\nlate", 1, true))
commands.run("compile_stop")
H.eq(H.echo(), "Nothing is compiling")
os.execute("rm -rf '" .. dir .. "'")
