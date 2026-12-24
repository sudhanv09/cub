-- lsp_definition (M-.) without a language server: rg in the project.
local H = dofile("test/lua/helpers.lua")
local core = require "core"
local proc = require "proc"
local files = require "cmd.files"
local commands = require "commands"
cub.config.lsp_servers = { ["text-mode"] = false, ["lua-mode"] = false }

if os.execute("command -v rg >/dev/null 2>&1") ~= 0 then return end

local dir = os.tmpname()
os.remove(dir)
assert(core.file.mkdir(dir, 448))
assert(core.file.mkdir(dir .. "/.git", 448))
local function write(name, text)
  local f = assert(io.open(dir .. "/" .. name, "wb"))
  f:write(text)
  f:close()
end
write("def.lua", "-- function once\nlocal M = {}\nfunction M.once(a)\nend\nfunction twice() end\n")
write("def.c", "int twice(int x)\n{\n  return twice(x);\n}\n")
write("use.lua", "once()\ntwice()\nnowhere_else = lonely\n")

local function open(name, at)
  commands.run(function() files.visit(dir .. "/" .. name) end)
  H.view():set_point((H.text():find(at, 1, true)) - 1)
end
local function finish() assert(proc.wait(nil, 5000)) end

open("use.lua", "once")
H.keys("M-.")
finish()
H.eq(H.buf().path, dir .. "/def.lua", "one definition is gone to, the comment is not one")
H.eq(H.point(), H.text():find("once(a)", 1, true) - 1)
H.keys("M-,")
H.eq(H.buf().path, dir .. "/use.lua", "M-, comes back")

open("use.lua", "twice")
H.keys("M-.")
finish()
local rows = H.completions()
H.ok(rows, "several definitions are listed")
H.ok(rows:find("function twice", 1, true) < rows:find("return twice", 1, true), rows)
H.ok(rows:find("int twice", 1, true) < rows:find("return twice", 1, true), rows)
H.keys("C-g")

open("use.lua", "lonely")
H.keys("M-.")
finish()
H.eq(H.point(), H.text():find("lonely", 1, true) - 1, "the only use is where point is")
H.eq(H.minibuffer(), nil)

H.set_text("zzz_unwritten", 0)
H.keys("M-.")
finish()
H.eq(H.echo(), "No definition found: zzz_unwritten")
H.set_text("   ", 0)
H.keys("M-.")
H.eq(H.echo(), "No symbol at point")
H.set_text("", 0)
H.keys("M-.")
H.eq(H.echo(), "No symbol at point")
os.execute("rm -rf '" .. dir .. "'")
