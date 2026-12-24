-- Command line: several files, "+LINE", "file:line:col", literal paths, directories and
-- startup recovery. Each case runs a fresh editor on files on disk.
local H = dofile("test/lua/helpers.lua")

local dir = "build/test_cli_tmp"
os.execute("rm -rf " .. dir .. " && mkdir -p " .. dir .. "/sub")

local function write(path, text)
  local f = assert(io.open(path, "wb"))
  f:write(text)
  f:close()
end

local function lines(prefix, n)
  local out = {}
  for i = 1, n do out[i] = prefix .. i end
  return table.concat(out, "\n") .. "\n"
end

-- Starts cub on `args` and runs `script` in it, with H, buffer, view and `at` in scope.
local function run(args, script)
  write(dir .. "/check.lua", [[
local H = dofile("test/lua/helpers.lua")
local buffer, view = require "buffer", require "view"
local dir = "]] .. dir .. [["
local function names()
  local out = {}
  for _, b in ipairs(buffer.list()) do out[#out + 1] = b.name end
  return table.concat(out, " ")
end
-- Shows the buffer called `name` and returns point's line and display column (1-based).
local function at(name)
  local b = assert(buffer.get(name), "no buffer " .. name)
  view.current():set_buffer(b)
  buffer.set_current(b)
  local v = view.current()
  return b:byte_to_line(v:point()) + 1, v:column(v:point()) + 1
end
]] .. script)
  local quoted = {}
  for i, a in ipairs(args) do quoted[i] = "'" .. a .. "'" end
  local status = os.execute("./build/cub --batch " .. dir .. "/check.lua " .. table.concat(quoted, " "))
  H.eq(status, 0, "cub " .. table.concat(args, " "))
end

write(dir .. "/a.lua", lines("a", 3))
write(dir .. "/b.lua", lines("b", 3))
write(dir .. "/c.lua", lines("c", 80))
write(dir .. "/d.lua", lines("d", 29) .. "\t\tabcdef\n" .. lines("after", 50))

-- Every file is opened, the first is current, "+LINE" goes to the next file only.
run({ dir .. "/a.lua", dir .. "/b.lua", "+12", dir .. "/c.lua", dir .. "/d.lua:30:5" }, [[
H.eq(H.buf().name, "a.lua", "first file current")
H.eq(H.point(), 0, "a at its start")
H.eq(names(), "a.lua b.lua c.lua d.lua", "one buffer per file, in order")
H.eq(H.buf().major_mode, "lua-mode", "buffer_opened ran for the first")
H.eq(buffer.get("d.lua").major_mode, "lua-mode", "and for the others")
H.eq((at("b.lua")), 1, "+12 does not reach b")
H.eq((at("c.lua")), 12, "+12 applies to c")
local v = view.current()
H.ok(v.scroll_line <= 11 and v.scroll_line + v:visible_lines() > 11, "line 12 is on screen")
local line, col = at("d.lua")
H.eq(line, 30, "d line")
H.eq(col, 5, "d display column, tabs expanded")
H.eq(H.buf():read(H.point(), 1), "a", "column 5 is after two tabs of width 2")
]])

-- A path that exists is taken literally; "+LINE:COL"; a missing file with a suffix; a
-- directory; a repeated file.
write(dir .. "/lit:3", lines("l", 9))
run({ dir .. "/lit:3", "+2:2", dir .. "/a.lua", dir .. "/new.lua:5", dir .. "/sub", dir .. "/c.lua:7:",
  dir .. "/a.lua" }, [[
H.eq(H.buf().name, "lit:3", "literal name wins")
H.eq(H.point(), 0, "no position")
H.eq(buffer.get("new.lua:5"), nil, "suffix split off a missing file")
H.ok(buffer.get("new.lua"), "new file buffer")
H.eq((at("c.lua")), 7, "compiler location")
local line, col = at("a.lua")
H.eq(line, 2, "+2:2 line")
H.eq(col, 2, "+2:2 column")
local dired = false
for _, b in ipairs(buffer.list()) do
  if b.dired then dired = true end
end
H.ok(dired, "directory opens in Dired")
H.eq(names(), "a.lua c.lua lit:3 new.lua sub/ *Messages*", "a repeated file has one buffer")
]])

-- A directory first stays current; an out-of-range line is clamped.
run({ dir .. "/sub", "+999", dir .. "/a.lua" }, [[
H.ok(H.buf().dired, "Dired is current")
H.eq((at("a.lua")), 4, "clamped to the last line")
]])

-- Autosaves of several files are offered one after another.
for _, name in ipairs { "a.lua", "b.lua" } do
  os.execute("touch -d '2020-01-01' " .. dir .. "/" .. name)
  write(dir .. "/#" .. name .. "#", "recovered " .. name .. "\n")
end
run({ dir .. "/a.lua", dir .. "/b.lua" }, [[
H.ok(H.minibuffer():find("Recover autosave?", 1, true), "first prompt")
H.type("y")
H.ok(H.minibuffer():find("Recover autosave?", 1, true), "second prompt")
H.type("y")
H.eq(H.minibuffer(), nil, "no more prompts")
H.eq(H.buf().name, "a.lua", "first file current")
H.eq(H.text(), "recovered a.lua\n")
H.eq(buffer.get("b.lua"):text(), "recovered b.lua\n")
]])

-- What needs no window ends before there is one. No display, so that a mistake opens none.
local function cli(args, stdin)
  local p = io.popen("env -u WAYLAND_DISPLAY -u DISPLAY timeout 10 ./build/cub " .. args .. " 2>&1 "
    .. (stdin or "</dev/null") .. "; echo \"[$?]\"")
  local out = p:read("*a")
  p:close()
  return out
end
local version = io.open("project.json"):read("*a"):match('"version": "([^"]+)"')
H.eq(cli("--version"), "cub " .. version .. "\n[0]\n")
H.ok(cli("--help"):find("^usage: cub .*%[0%]\n$"), "help")
H.ok(cli("--nope"):find("unknown option %-%-nope.*%[2%]\n$"), "unknown option")
H.ok(cli("--clean --init x"):find("exclude each other.*%[2%]\n$"), "both")
H.ok(cli("--init " .. dir .. "/none.lua"):find("no file .*none.lua\n%[1%]\n$"), "missing init file")
H.ok(cli("--init " .. dir):find("no file .*%[1%]\n$"), "a folder is no init file")

os.execute("rm -rf " .. dir)
