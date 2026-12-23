-- Commands that write, rename or delete files must not lose anything.
jit.off()
local H = dofile("test/lua/helpers.lua")
local core = require "core"
local ffi = core.ffi
local echo = require "echo"
local prompt = require "prompt"
local buffer = require "buffer"
local commands = require "commands"
local config = require "config"
local window = require "window"
-- The questions asked without merging; merging and the clash view are in test_diff.lua.
require("vars").set("revert_conflict", "ask")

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

  -- Another name of the same file is not a place to rename, copy or save to.
  local function others()
    spit("real", "CONTENT\n")
    sh("mkdir -p d && ln -s real ln && ln real hard && ln -s . here && ln -sf ../real d/back")
  end
  others()
  for _, case in ipairs { { "ln", "real" }, { "real", "ln" }, { "real", "hard" }, { "real", "here/real" },
      { "real", "d/back" } } do
    buf = open(case[1])
    to_path("rename_file_and_buffer", case[2])
    yes_if_asked()
    H.eq(slurp("real"), "CONTENT\n", case[1] .. " -> " .. case[2])
    H.eq(kind("real"), "file", case[2] .. " still the file")
    H.eq(kind("ln"), "symlink")
    H.eq(kind("hard"), "file")
    H.eq(buf.path, dir .. "/" .. case[1])
    buffer.kill(buf)
  end
  for _, case in ipairs { { "ln", "real" }, { "real", "ln" }, { "real", "hard" }, { "real", "here/real" } } do
    buf = open(case[1])
    H.type("!")
    to_path("save_as", case[2])
    yes_if_asked()
    H.eq(echo.last_error, true, "save " .. case[1] .. " as " .. case[2] .. " is refused")
    H.eq(slurp("real"), "CONTENT\n")
    H.eq(kind("ln"), "symlink")
    H.eq(buf.path, dir .. "/" .. case[1])
    require("undo").undo(buf)
    buffer.kill(buf)
  end
  -- Copying a directory into itself through a link.
  local fileops = require "fileops"
  sh("mkdir -p tree/sub && ln -s tree/sub into && echo x > tree/f")
  local copied, why = fileops.copy(dir .. "/tree", dir .. "/into/tree")
  H.eq(copied, nil, "copy into itself")
  H.ok(why:find("into itself", 1, true), why)
  H.eq(kind("tree/sub/tree"), nil)
  H.eq(slurp("tree/f"), "x\n")
  reset()

  -- save_as onto another file asks first.
  spit("mine", "mine\n")
  spit("other", "IMPORTANT\n")
  buf = open("mine")
  to_path("save_as", "other")
  H.ok(prompt.active(), "asks before replacing another file")
  H.type("n")
  H.eq(slurp("other"), "IMPORTANT\n")
  H.eq(buf.path, dir .. "/mine")
  to_path("save_as", "other")
  H.type("y")
  H.eq(slurp("other"), "mine\n")
  H.eq(buf.path, dir .. "/other")
  -- Changes made elsewhere are asked about however the buffer's file is spelled.
  sh("mkdir d")
  spit("other", "changed elsewhere\n")
  H.type("!")
  for _, name in ipairs { "./other", "d/../other" } do
    to_path("save_as", name)
    H.ok(prompt.active(), "changed on disk, saving as " .. name)
    H.type("n")
    H.eq(slurp("other"), "changed elsewhere\n")
  end
  reset()

  -- A change that keeps size and modification time is still a change.
  spit("s", "one\n")
  buf = open("s")
  sh("cp -p s ref")
  for _, change in ipairs {
    "printf 'two\\n' > new && touch -r ref new && mv new s", -- replaced by another file
    "printf 'six\\n' > s && touch -r ref s",                 -- rewritten in place
  } do
    sh(change)
    H.eq((buf:disk_state()), "changed", change)
    assert(buf:load(buf.path))
    sh("cp -p s ref")
  end
  -- What leaves the content alone is not one.
  for _, harmless in ipairs { "chmod 600 s && chmod 644 s", "ln s s2 && rm s2", "mv s s3 && mv s3 s",
      "cp -p s copy && mv copy s" } do
    sh(harmless)
    H.eq((buf:disk_state()), "same", harmless)
  end
  H.type("!")
  commands.run("save")
  H.ok(not prompt.active())
  H.eq((buf:disk_state()), "same", "cub's own save")
  H.type("!")
  to_path("rename_file_and_buffer", "renamed")
  H.eq((buf:disk_state()), "same", "cub's own rename")
  commands.run("save")
  H.ok(not prompt.active(), "no question after a rename")
  reset()

  -- Renaming onto a file that is open leaves that buffer on its name, not on the backup.
  spit("from", "new\n")
  spit("target", "old\n")
  local other = open("target")
  H.type("!")
  buf = open("from")
  to_path("rename_file_and_buffer", "target")
  H.type("y")
  H.eq(slurp("target"), "new\n")
  H.eq(buf.path, dir .. "/target")
  H.eq(other.path, dir .. "/target", "the open buffer stays on the name")
  window.set_buffer(window.current(), other)
  commands.run("save")
  H.ok(prompt.active(), "its unsaved text does not silently replace the renamed file")
  H.type("n")
  H.eq(slurp("target"), "new\n")
  for _, name in ipairs(core.file.list(dir)) do
    H.ok(not name:find("backup"), "nothing left behind: " .. name)
  end
  reset()

  -- New files respect the umask; existing files keep their mode.
  pcall(ffi.cdef, "unsigned int umask(unsigned int mask);")
  local function mode(name) return bit.band(core.file.stat(dir .. "/" .. name).mode, 511) end
  local function write_new(name)
    buf = buffer.new()
    window.set_buffer(window.current(), buf)
    buf:visit_new(dir .. "/" .. name)
    H.type("x")
    commands.run("save")
  end
  spit("kept", "k\n")
  sh("chmod 664 kept")
  local old_mask = ffi.C.umask(63) -- 0077
  write_new("private")
  H.eq(mode("private"), 384, "0600 under umask 077")
  open("kept")
  H.type("x")
  commands.run("save")
  H.eq(mode("kept"), 436, "an existing file keeps its mode")
  ffi.C.umask(2) -- 0002
  write_new("shared")
  H.eq(mode("shared"), 436, "0664 under umask 002")
  ffi.C.umask(old_mask)
  reset()

  -- The delete question names the file and says when changes go with it.
  spit("doomed", "d\n")
  open("doomed")
  commands.run("delete_file_and_buffer")
  H.ok(H.minibuffer():find(dir .. "/doomed", 1, true), H.minibuffer())
  H.ok(not H.minibuffer():find("unsaved", 1, true), H.minibuffer())
  H.type("n")
  H.type("!")
  commands.run("delete_file_and_buffer")
  H.ok(H.minibuffer():find("unsaved changes", 1, true), H.minibuffer())
  H.type("n")
  H.eq(slurp("doomed"), "d\n")
  reset()

  -- The autosave is never written through a link planted under its name.
  spit("victim", "precious\n")
  spit("doc", "d\n")
  sh("ln -s victim '#doc#' && touch -d '2000-01-01' victim")
  open("doc")
  config.autosave_keystrokes = 1
  H.type("!")
  config.autosave_keystrokes = 0
  H.eq(slurp("victim"), "precious\n", "autosave through a link")
  H.eq(kind("#doc#"), "symlink")
  reset()

  -- A recovery that was declined stays until the file is saved.
  local function visit(name)
    commands.run(function() require("cmd.files").visit(dir .. "/" .. name) end)
  end
  spit("doc", "d\n")
  spit("#doc#", "unsaved work\n")
  sh("touch -d '2000-01-01' doc")
  visit("doc")
  H.type("n")
  commands.run("revert")
  H.eq(slurp("#doc#"), "unsaved work\n", "revert keeps the declined autosave")
  reset()
  spit("doc", "d\n")
  spit("#doc#", "unsaved work\n")
  sh("touch -d '2000-01-01' doc")
  visit("doc")
  H.type("n")
  to_path("save_as", "elsewhere")
  H.eq(slurp("#doc#"), "unsaved work\n", "saving under another name keeps it too")
  reset()

  -- Saving through a link whose target is not there creates the target and keeps the link.
  sh("mkdir real && ln -s real/file link && ln -s link chain")
  for _, name in ipairs { "link", "chain" } do
    visit(name)
    H.type(name)
    commands.run("save")
    H.eq(kind(name), "symlink", name .. " is still a link")
    H.eq(slurp("real/file"), name)
    reset()
    sh("mkdir real && ln -s real/file link && ln -s link chain")
  end
  reset()
end

local ok, err = xpcall(run, debug.traceback)
os.execute("rm -rf " .. dir)
if not ok then error(err, 0) end
