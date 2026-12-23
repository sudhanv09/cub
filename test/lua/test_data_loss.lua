-- Commands that write, rename or delete files must not lose anything.
jit.off()
local H = dofile("test/lua/helpers.lua")
local core = require "core"
local echo = require "echo"
local prompt = require "prompt"
local buffer = require "buffer"
local commands = require "commands"
local config = require "config"
local window = require "window"

config.autosave_idle_ms = 0
config.autosave_keystrokes = 0

local dir
do
  local p = assert(io.popen("mktemp -d /tmp/cub-data-loss.XXXXXX"))
  dir = assert(p:read("*l"))
  p:close()
end

local function sh(cmd) assert(os.execute("cd " .. dir .. " && " .. cmd) == 0, cmd) end
local function spit(name, text)
  local f = assert(io.open(dir .. "/" .. name, "wb"))
  f:write(text)
  f:close()
end
local function slurp(name)
  local f = io.open(dir .. "/" .. name, "rb")
  if not f then return nil end
  local s = f:read("*a")
  f:close()
  return s
end
local function kind(name)
  local st = core.file.lstat(dir .. "/" .. name)
  return st and st.type
end

local function reset()
  while prompt.active() do H.keys("C-g") end
  for _, b in ipairs(buffer.list()) do
    if not b.special or b.dired then buffer.kill(b) end
  end
  window.delete_others()
  window.set_buffer(window.current(), buffer.get_or_create("*scratch*"))
  sh("find . -mindepth 1 -delete")
end

local function open(name)
  local b = buffer.new()
  assert(b:load(dir .. "/" .. name))
  window.set_buffer(window.current(), b)
  return b
end

-- Runs a command whose first prompt is answered by replacing its text with `dir/name`.
local function to_path(command, name)
  commands.run(command)
  H.ok(prompt.active(), command .. " prompts")
  H.keys("C-a C-k")
  H.type(dir .. "/" .. name)
  H.keys("enter")
end

local function yes_if_asked()
  if prompt.active() then H.type("y") end
end

local function run()
  -- Renaming onto a directory moves the file into it.
  sh("mkdir -p sub/deep")
  spit("a.txt", "A\n")
  spit("sub/precious", "P\n")
  spit("sub/deep/more", "M\n")
  local buf = open("a.txt")
  to_path("rename_file_and_buffer", "sub")
  yes_if_asked()
  H.eq(slurp("sub/precious"), "P\n", "directory contents survive")
  H.eq(slurp("sub/deep/more"), "M\n")
  H.eq(slurp("sub/a.txt"), "A\n", "moved into the directory")
  H.eq(buf.path, dir .. "/sub/a.txt")
  -- ... asking when the name is taken there, and never replacing a directory.
  spit("b.txt", "B\n")
  spit("sub/b.txt", "old\n")
  buf = open("b.txt")
  to_path("rename_file_and_buffer", "sub/")
  H.ok(prompt.active(), "asks about sub/b.txt")
  H.type("n")
  H.eq(slurp("sub/b.txt"), "old\n")
  H.eq(slurp("b.txt"), "B\n")
  to_path("rename_file_and_buffer", "sub")
  H.type("y")
  H.eq(slurp("sub/b.txt"), "B\n")
  spit("deep", "D\n")
  buf = open("deep")
  to_path("rename_file_and_buffer", "sub")
  yes_if_asked()
  H.eq(slurp("sub/deep/more"), "M\n", "a directory is not replaced by a file")
  H.eq(slurp("deep"), "D\n")
  reset()
end

local ok, err = xpcall(run, debug.traceback)
os.execute("rm -rf " .. dir)
if not ok then error(err, 0) end
