-- projectile: adding folders that have no marker (C-c p a and the "which project?" prompt),
-- across restarts and two running cubs.
local H = dofile("test/lua/helpers.lua")
local core = require "core"
local project = require "project"
local state = require "state"
local ffi = core.ffi
pcall(ffi.cdef, "int setenv(const char *name, const char *value, int overwrite);")
local old_home = os.getenv("HOME")

local tmp = os.tmpname()
os.remove(tmp)
assert(os.execute("mkdir -p '" .. tmp .. "'") == 0)
tmp = core.file.realpath(tmp)
local notes, docs, repo = tmp .. "/notes", tmp .. "/docs", tmp .. "/home/repo"
assert(os.execute("mkdir -p " .. notes .. " " .. docs .. " " .. repo .. "/.git "
  .. repo .. "/sub " .. tmp .. "/state") == 0)
local function write(path, text)
  local f = assert(io.open(path, "wb"))
  f:write(text)
  f:close()
end
write(notes .. "/n.txt", "n\n")
write(repo .. "/sub/r.txt", "r\n")
local scratch = cub.buffer.current()
state.enable(tmp .. "/state")
cub.use("projectile", { search_paths = { tmp .. "/all" } })
H.eq(cub.keymap.lookup("C-c p a"), "projectile_add_project", "C-c p a bound")

local function show(buf)
  cub.view.current():set_buffer(buf)
  cub.buffer.set_current(buf)
end

-- The "which project?" prompt of projectile commands. It asks only while no project was
-- visited yet, so these cases come first and the accepting one last.
local plain = tmp .. "/prompt"
assert(os.execute("mkdir -p '" .. plain .. "/plain' '" .. plain .. "/home'") == 0)
local function ask(path)
  show(scratch)
  H.keys("C-c p d")
  H.eq(H.minibuffer(), "Switch project: ", "asks for a project")
  H.type(path)
  H.keys("enter")
end
ask(plain .. "/plain")
H.eq(H.minibuffer(), "plain is not a project. Add it? (y/n): ", "asks before adding")
H.keys("n")
H.eq(cub.buffer.current(), scratch, "n cancels the command")
H.eq(project.root(plain .. "/plain"), nil, "n adds nothing")
ffi.C.setenv("HOME", plain .. "/home", 1)
ask(plain .. "/home")
H.eq(H.minibuffer(), nil, "home is not offered")
H.ok(H.echo():find("it is your home folder", 1, true), "home refused: " .. H.echo())
H.eq(cub.buffer.current(), scratch, "no fallback to the folder")
ffi.C.setenv("HOME", old_home, 1)
ask(plain .. "/plain")
H.keys("y")
local dbuf = cub.buffer.current()
H.eq(dbuf.dired and dbuf.dired.dir, plain .. "/plain", "y opens the added folder")

-- C-c p a: the default is the current buffer's directory.
local nbuf = require("cmd.files").visit(notes .. "/n.txt")
H.keys("C-c p a")
H.eq(H.minibuffer(), "Add project: " .. notes .. "/", "default directory")
H.keys("enter")
H.eq(H.echo(), "Added project " .. notes, "added echo")
H.eq(project.root(nbuf), notes, "its file is in the added project")

-- Exactly the chosen folder is added, also inside a marked project.
local rbuf = require("cmd.files").visit(repo .. "/sub/r.txt")
H.eq(project.root(rbuf), repo, "marked project before")
H.keys("C-c p a")
H.keys("enter")
H.eq(H.echo(), "Added project " .. repo .. "/sub", "the subfolder, not the repository")
H.eq(project.root(rbuf), repo .. "/sub", "nearest wins")

-- Refusal is echoed.
ffi.C.setenv("HOME", tmp .. "/home", 1)
show(scratch)
H.keys("C-c p a")
H.keys("C-a C-k")
H.type(tmp .. "/home")
H.keys("enter")
H.ok(H.echo():find("it is your home folder", 1, true), "home refused: " .. H.echo())
ffi.C.setenv("HOME", old_home, 1)

-- Restart: a second cub sees the added folders.
local function other_cub(code)
  write(tmp .. "/other.lua", string.format([[
    local state, project = require "state", require "project"
    state.enable(%q)
    %s
  ]], tmp .. "/state", code))
  local exe = require("core").file.readlink("/proc/self/exe")
  local p = assert(io.popen("'" .. exe .. "' --batch '" .. tmp .. "/other.lua' 2>&1"))
  local out = p:read("*a")
  p:close()
  return out
end
state.save_all()
local out = other_cub(string.format([[
  print("RESULT", project.root(%q), table.concat(project.list(), "|"))
]], notes .. "/n.txt"))
H.ok(out:find("RESULT\t" .. notes .. "\t" .. repo .. "/sub|" .. repo .. "|" .. notes, 1, true),
  "added folders survive a restart: " .. out)

-- Two cubs: the other adds a folder, this one removes another; both changes stay.
out = other_cub(string.format([[
  assert(project.add(%q))
  state.save_all()
]], docs))
project.forget(notes)
state.save_all()
out = other_cub(string.format([[
  print("RESULT", project.root(%q), project.root(%q), table.concat(project.list(), "|"))
]], docs, notes))
H.ok(out:find("RESULT\t" .. docs .. "\t", 1, true), "the other cub's folder kept: " .. out)
H.ok(not out:find(notes, 1, true), "the removed folder stays removed: " .. out)
H.eq(project.root(docs), docs, "and this cub sees it after saving")

-- Discovery looks inside an added folder, but not inside a repository.
do
  local all = tmp .. "/all"
  assert(os.execute("mkdir -p '" .. all .. "/one/.git' '" .. all .. "/one/vendored/.git' '"
    .. all .. "/group/two/.git' '" .. all .. "/plain'") == 0)
  H.eq(project.add(all), all, "the parent folder is added")
  cub.commands.run("projectile_discover")
  local known = {}
  for _, root in ipairs(project.list()) do known[root] = true end
  H.ok(known[all], "the added folder stays a project")
  H.ok(known[all .. "/one"] and known[all .. "/group/two"], "repositories inside it are found")
  H.ok(not known[all .. "/one/vendored"], "nothing inside a repository")
  H.ok(not known[all .. "/plain"], "a plain folder is no project")
  -- Through a symlink to a repository elsewhere.
  assert(os.execute("mkdir -p '" .. tmp .. "/elsewhere/.git' && ln -s '" .. tmp .. "/elsewhere' '" .. all .. "/link'") == 0)
  cub.commands.run("projectile_discover")
  local linked = false
  for _, root in ipairs(project.list()) do linked = linked or root == tmp .. "/elsewhere" end
  H.ok(linked, "a linked repository is found where it really is")
  H.eq(project.root(all .. "/one/x"), all .. "/one", "files belong to the nearest project")
  H.eq(project.root(all .. "/plain/x"), all, "the rest to the added folder")
end

-- Picked projects only: nothing is listed for having been visited.
do
  local picked, visited = tmp .. "/picked", tmp .. "/visited"
  assert(os.execute("mkdir -p " .. picked .. "/.git " .. visited .. "/.git") == 0)
  project.remember(visited)
  cub.vars.set("project_auto_remember", false)
  local function listed(dir)
    for _, root in ipairs(project.list()) do
      if root == dir then return true end
    end
    return false
  end
  H.ok(not listed(visited), "one remembered before is not listed")
  H.ok(listed(project.add(picked)), "an added one is")
  project.remember(visited)
  H.ok(not listed(visited), "visiting does not add")
  H.eq(project.root(visited .. "/x"), visited, "it is still a project")
  -- The prompt offers the picked ones, not the folders around.
  show(scratch)
  local text = require("cmd.project").ask_root
  local read, source = require("prompt").read, nil
  require("prompt").read = function(_, opts) source = opts.source end
  text(nil)
  require("prompt").read = read
  local offered = {}
  for _, c in ipairs(source.candidates("", "", "")) do offered[#offered + 1] = c.text end
  H.eq(table.concat(offered, "\n"), table.concat(project.list(), "\n"), "only picked projects offered")
  cub.vars.set("project_auto_remember", true)
  H.ok(listed(visited), "and the rest is back when the setting is")
end

state.disable()
os.execute("rm -rf '" .. tmp .. "'")
print("test_projectile_add OK")
