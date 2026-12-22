-- state module: named tables, lazy load, corrupt files, atomic writes, merge on write,
-- missing/read-only directories, bounds, and the quit/periodic flush hooks.
local H = dofile("test/lua/helpers.lua")
jit.off()
local core = require "core"
local state = require "state"
local hooks = require "hooks"
local echo = require "echo"

local DIR = "build/test_state_tmp"
os.execute("rm -rf " .. DIR)
assert(os.execute("mkdir -p " .. DIR) == 0 or true)

local function write_file(path, content)
  local f = assert(io.open(path, "wb"))
  f:write(content)
  f:close()
end

local function read_file(path)
  local f = io.open(path, "rb")
  if not f then return nil end
  local s = f:read("*a")
  f:close()
  return s
end

local function exists(path)
  local f = io.open(path, "rb")
  if f then f:close(); return true end
  return false
end

-- Headless batch runs must not touch state unless asked.
H.eq(state.is_enabled(), false, "state disabled in batch by default")
local t = state.get("disabled_probe")
t.x = 1
state.touch("disabled_probe")
state.save_all()
H.eq(exists(DIR .. "/disabled_probe"), false, "disabled state writes nothing")

-- Missing nested state directory is created on first save; one file per table.
state.enable(DIR .. "/missing/nested")
local a = state.get("alpha")
a.hello = "world\n\"quoted\""
a.list = { "one", "two", 3, true }
a.nested = { k = -12.5 }
state.touch("alpha")
local b = state.get("beta")
b.v = 42
state.touch("beta")
state.save_all()
H.ok(exists(DIR .. "/missing/nested/alpha"), "alpha file written")
H.ok(exists(DIR .. "/missing/nested/beta"), "beta file written")
H.eq(exists(DIR .. "/missing/nested/alpha.tmp"), false, "no temp left behind")

state.reset()
local a2 = state.get("alpha")
H.eq(a2.hello, "world\n\"quoted\"", "string escape round trip")
H.eq(a2.list[1], "one", "array element 1")
H.eq(a2.list[3], 3, "array number element")
H.eq(a2.list[4], true, "array boolean element")
H.eq(a2.nested.k, -12.5, "nested number round trip")
H.eq(state.get("beta").v, 42, "beta round trip")

-- Lazy load: a corrupt file is not touched until its table is requested.
local lazy_dir = DIR .. "/lazy"
os.execute("mkdir -p " .. lazy_dir)
write_file(lazy_dir .. "/lazy", "this is not { valid")
state.enable(lazy_dir)
local before = echo.last
H.eq(exists(lazy_dir .. "/lazy.corrupt"), false, "corrupt file untouched before get")
local lazy = state.get("lazy")
H.ok(next(lazy) == nil, "corrupt table is empty")
H.ok(exists(lazy_dir .. "/lazy.corrupt"), "corrupt file moved aside")
H.ok(echo.last ~= before and echo.last:find("corrupt", 1, true), "corrupt message echoed")

-- The state format is data, never executed as code.
local evil_dir = DIR .. "/evil"
os.execute("mkdir -p " .. evil_dir)
local marker = evil_dir .. "/executed"
write_file(evil_dir .. "/evil",
  '{["x"]=(function() local f=io.open(' .. string.format("%q", marker) ..
  ',"w") f:write("pwn") f:close() return 1 end)()}')
state.enable(evil_dir)
echo.clear()
local evil = state.get("evil")
H.ok(next(evil) == nil, "code-shaped state is rejected")
H.eq(exists(marker), false, "state file was not executed")
H.ok(exists(evil_dir .. "/evil.corrupt"), "code-shaped file moved aside")
H.ok(echo.last:find("corrupt", 1, true), "corruption message for code-shaped file")

-- Two writers: a second process adds an entry while this process holds a stale table.
local merge_dir = DIR .. "/merge"
os.execute("mkdir -p " .. merge_dir)
state.enable(merge_dir)
local shared = state.get("shared")
shared.from_parent = { n = 1 }
state.touch("shared")
local child = merge_dir .. "/writer.lua"
write_file(child, [[
local state = require "state"
state.enable("]] .. merge_dir .. [[")
local t = state.get("shared")
t.from_child = { n = 2 }
t.other = "child"
state.touch("shared")
state.save_all()
]])
local status = os.execute("./build/cub --batch " .. child)
H.eq(status, 0, "child writer exited 0")
state.save_all()
state.reset()
local merged = state.get("shared")
H.eq(merged.from_parent.n, 1, "parent entry kept")
H.eq(merged.from_child.n, 2, "child entry merged from disk")
H.eq(merged.other, "child", "child scalar preserved")

-- A conflict keeps the local value, while unrelated disk keys survive.
state.enable(merge_dir)
local conflict = state.get("conflict")
conflict.keep = "local"
state.touch("conflict")
local c2 = merge_dir .. "/conflict.lua"
write_file(c2, [[
local state = require "state"
state.enable("]] .. merge_dir .. [[")
local t = state.get("conflict")
t.keep = "disk"
t.disk_only = 7
state.touch("conflict")
state.save_all()
]])
H.eq(os.execute("./build/cub --batch " .. c2), 0, "second child writer exited 0")
state.save_all()
state.reset()
local cm = state.get("conflict")
H.eq(cm.keep, "local", "local conflict wins")
H.eq(cm.disk_only, 7, "disk-only key preserved")

-- Read-only state directory: save reports an error, keeps data, and retries later.
local ro = DIR .. "/ro"
os.execute("mkdir -p " .. ro)
H.eq(core.file.chmod(ro, tonumber("555", 8)), true, "chmod state dir 555")
state.enable(ro)
local ro_t = state.get("ro_table")
ro_t.x = 5
state.touch("ro_table")
echo.clear()
state.save_all()
H.ok(echo.last_error, "read-only save echoes an error")
H.ok(echo.last:find("ro_table", 1, true) or echo.last:find("state", 1, true), "error names state/save")
H.eq(exists(ro .. "/ro_table"), false, "nothing written to read-only dir")
H.eq(state.get("ro_table").x, 5, "data kept in memory")
H.eq(core.file.chmod(ro, tonumber("755", 8)), true, "restore dir mode")
state.save_all()
H.ok(exists(ro .. "/ro_table"), "retry after fixing permissions writes the table")

-- At most every few minutes: touch alone does not write; save_all does; the quit hook saves.
local timed = DIR .. "/timed"
os.execute("mkdir -p " .. timed)
state.enable(timed)
local pt = state.get("timed")
pt.v = 1
state.touch("timed")
H.eq(exists(timed .. "/timed"), false, "touch does not write immediately")
state.save_all()
H.eq(exists(timed .. "/timed"), true, "save_all writes")
local first = read_file(timed .. "/timed")
pt.v = 2
state.touch("timed")
hooks.run("post_command", "noop_command")
H.eq(read_file(timed .. "/timed"), first, "post_command within the interval does not rewrite")
pt.v = 3
state.touch("timed")
hooks.run("post_command", "quit")
H.ok(read_file(timed .. "/timed") ~= first, "quit hook flushes changed state")
state.reset()
H.eq(state.get("timed").v, 3, "quit wrote the latest value")

os.execute("rm -rf " .. DIR)
