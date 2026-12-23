-- Tests for file drops through the real dispatch path: cub_sys_drop_put feeds the
-- platform drop queue, cub_dispatch routes EV_DROP to init.open_dropped.
local H = dofile("test/lua/helpers.lua")
local core = require "core"
local ffi = core.ffi
local buffer = require "buffer"
local commands = require "commands"
local echo = require "echo"
local prompt = require "prompt"
local config = require "config"

local root = "build/drop_test_tmp"
os.execute("rm -rf " .. root .. " && mkdir -p " .. root .. "/dir\\ with\\ space")
local cwd = io.popen("pwd"):read("*l")
local base = cwd .. "/" .. root

local function spit(path, text)
  local f = assert(io.open(path, "wb")); f:write(text); f:close()
end
local function exists(path)
  local f = io.open(path, "rb"); if f then f:close(); return true end; return false
end
local function uri(path)
  local enc = path:gsub("([^%w%-%._~/])", function(c)
    return string.format("%%%02X", string.byte(c))
  end)
  return "file://" .. enc
end
local function find(path) return buffer.find_by_path(path) end
local function drop(paths_or_uris, raw)
  local data = raw or table.concat(paths_or_uris, "\r\n") .. "\r\n"
  core.sys.drop_put(data)
  local ev = ffi.new("CubEvent")
  ev.kind = core.EV.DROP
  H.dispatch(ev)
end

local function buffers()
  local n = 0
  for _, b in ipairs(buffer.list()) do if b.alive then n = n + 1 end end
  return n
end

-- a name with spaces, '#', '%' and non-ASCII letters, plus another file
local weird = base .. "/sp ace #pct% é.txt"
spit(weird, "weird\n")
local second = base .. "/second.txt"
spit(second, "second\n")

-- 1. Several files at once, percent-encoded and non-ASCII on the wire.
drop({ uri(weird), uri(second) })
H.ok(find(weird), "percent-encoded path with space, #, % and UTF-8 opened")
H.eq(find(weird):text(), "weird\n")
H.ok(find(second), "second dropped file opened")
H.eq(find(second):text(), "second\n")
H.ok(not prompt.active(), "no prompt for ordinary drops")

-- 2. A directory opens in Dired.
local dir = base .. "/dir with space"
spit(dir .. "/inside.txt", "inside\n")
drop({ uri(dir) })
local db = buffer.current()
H.ok(db and db.dired, "dropped directory opens in Dired")
H.eq(db.major_mode, "dired-mode", "Dired major mode")

-- 3. Missing file follows the command-line path: empty buffer, "(New file)".
local missing = base .. "/does not exist.txt"
drop({ uri(missing) })
H.ok(find(missing), "missing file creates a buffer with that path")
H.eq(find(missing):text(), "")
H.eq(echo.last, "(New file)")

-- 4. A file over the large-file limit asks; no opens until answered, n cancels, y opens.
local large = base .. "/large.txt"
spit(large, "1234567890")
local old_limit = config.large_file_warning_bytes
config.large_file_warning_bytes = 4
drop({ uri(large) })
H.ok(prompt.active(), "large file asks before opening")
H.ok(H.minibuffer():find("File large.txt is large"), "large-file prompt names the file")
H.ok(not find(large), "large file not opened while asking")
H.keys("n")
H.eq(find(large), nil, "declining the large-file prompt does not open it")
H.eq(echo.last, "Open cancelled")

drop({ uri(large) })
H.ok(prompt.active(), "large file asks again")
H.keys("y")
H.ok(find(large), "accepting the large-file prompt opens it")
H.eq(find(large):text(), "1234567890")
config.large_file_warning_bytes = old_limit

-- 5. A drop while M-x is open leaves the prompt untouched and opens afterwards,
-- both when cancelled and when a command is chosen and run.
local mxfile = base .. "/after_mx.txt"
spit(mxfile, "mx\n")
commands.run("execute_extended_command")
H.eq(H.minibuffer(), "M-x: ", "M-x prompt open")
drop({ uri(mxfile) })
H.eq(H.minibuffer(), "M-x: ", "drop did not disturb the M-x prompt")
H.ok(not find(mxfile), "drop waits while M-x is open")
H.keys("escape")
H.ok(not prompt.active(), "M-x cancelled")
H.ok(find(mxfile), "queued drop opens after M-x is cancelled")

local mxran = false
commands.define("test_drop_mx_noop", function() mxran = true end, "noop for drop test")
local mxfile2 = base .. "/after_mx_accept.txt"
spit(mxfile2, "mx2\n")
commands.run("execute_extended_command")
drop({ uri(mxfile2) })
H.ok(not find(mxfile2), "drop waits while M-x is open before accept")
H.type("test_drop_mx_noop")
H.keys("enter")
H.ok(mxran, "chosen M-x command ran")
H.ok(not prompt.active(), "M-x completed")
H.ok(find(mxfile2), "queued drop opens after M-x runs a command")

-- A subsequent queued drop still works after an accepted M-x drop.
local mxfile3 = base .. "/after_mx_second.txt"
spit(mxfile3, "mx3\n")
commands.run("execute_extended_command")
drop({ uri(mxfile3) })
H.keys("C-g")
H.ok(find(mxfile3), "subsequent queued drop opens after C-g")

-- 6. A drop while the save question is open leaves it untouched and opens afterwards.
local dirty = base .. "/dirty.txt"
spit(dirty, "clean\n")
drop({ uri(dirty) })
H.ok(find(dirty), "dirty test file opened")
H.eq(buffer.current(), find(dirty), "dropped file becomes current")
H.type("x")
H.ok(find(dirty):is_dirty(), "buffer is dirty")
local savefile = base .. "/after_save.txt"
spit(savefile, "save\n")
commands.run("save_some_buffers")
H.ok(prompt.active(), "save question open")
local save_prompt = H.minibuffer()
H.ok(save_prompt:find("Save file"), "save prompt shown")
drop({ uri(savefile) })
H.eq(H.minibuffer(), save_prompt, "drop did not disturb the save question")
H.ok(not find(savefile), "drop waits while the save question is open")
H.keys("n")
H.ok(not prompt.active(), "save question answered")
H.ok(find(savefile), "queued drop opens after the save question")

-- 7. Empty list does nothing.
local before = buffers()
drop({}, "")
H.eq(buffers(), before, "empty drop list opens nothing")
H.ok(not prompt.active(), "empty drop leaves no prompt")

os.execute("rm -rf " .. root)
