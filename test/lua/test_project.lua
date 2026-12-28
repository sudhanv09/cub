-- project: root discovery (nested, missing, markers, HOME, symlinks, cache), remembered
-- projects over state restarts, project buffers/files and the background file source.
jit.off()
local H = dofile("test/lua/helpers.lua")
local buffer = require "buffer"
local commands = require "commands"
local core = require "core"
local echo = require "echo"
local ffi = core.ffi
local project = require "project"
local prompt = require "prompt"
local state = require "state"
local timer = require "timer"
local vars = require "vars"
local view = require "view"
local window = require "window"

pcall(ffi.cdef, "int setenv(const char *name, const char *value, int overwrite);")
local old_home = os.getenv("HOME")

local BASE = os.tmpname()
os.remove(BASE)
assert(os.execute("mkdir -p '" .. BASE .. "'") == 0)
local function mkdir(path)
  os.execute("mkdir -p '" .. path .. "'")
end
local function write(path, text)
  local f = assert(io.open(path, "wb"))
  f:write(text)
  f:close()
end
local function exists(path)
  local f = io.open(path, "rb")
  if f then f:close(); return true end
  return false
end
local function canonical(p)
  return core.file.realpath(p) or buffer.normalize_path(p)
end

local PROJ = BASE .. "/proj"
mkdir(PROJ .. "/.git")
mkdir(PROJ .. "/sub")
mkdir(PROJ .. "/inner/.jj")
mkdir(PROJ .. "/inner/deep")
write(PROJ .. "/a.txt", "a\n")
write(PROJ .. "/sub/b.txt", "b\n")
write(PROJ .. "/inner/deep/f.txt", "f\n")
mkdir(BASE .. "/plain")
write(BASE .. "/plain/x.txt", "x\n")

-- Root discovery: nested, nearest, missing, outside projects.
H.eq(project.root(PROJ .. "/sub"), PROJ, "root of a subdirectory")
H.eq(project.root(PROJ .. "/sub/b.txt"), PROJ, "root of a file")
H.eq(project.root(PROJ .. "/inner/deep/f.txt"), PROJ .. "/inner", "nearest nested project wins")
H.eq(project.root(PROJ .. "/missing/file.txt"), PROJ, "missing path uses its parent")
H.eq(project.root(PROJ), PROJ, "root of the root")
H.eq(project.root(BASE .. "/plain/x.txt"), nil, "no marker -> nil")

-- Buffer input (file and Dired).
do
  local b = buffer.new("a.txt", { path = PROJ .. "/a.txt" })
  H.eq(project.root(b), PROJ, "root of a file buffer")
  local dbuf = require("dired").open(PROJ .. "/sub")
  H.eq(project.root(dbuf), PROJ, "root of a Dired buffer")
  buffer.kill(dbuf)
  buffer.kill(b)
end

-- project_markers variable.
do
  mkdir(BASE .. "/marked")
  write(BASE .. "/marked/.project", "")
  mkdir(BASE .. "/marked/sub")
  write(BASE .. "/marked/sub/x.txt", "x")
  H.eq(project.root(BASE .. "/marked/sub/x.txt"), nil, "no marker without project_markers")
  H.ok(vars.set("project_markers", { ".project" }), "set project_markers table")
  H.eq(project.root(BASE .. "/marked/sub/x.txt"), BASE .. "/marked", "custom marker")
  H.ok(vars.set("project_markers", ".project"), "accept one marker name")
  H.eq(project.root(BASE .. "/marked/sub/x.txt"), BASE .. "/marked", "string marker")
  H.ok(not vars.set("project_markers", 5), "rejects a number")
  H.ok(vars.set("project_markers", {}), "restore default")
end

-- Symlinks resolve to the real project.
do
  os.execute("ln -s '" .. PROJ .. "/sub' '" .. BASE .. "/linkdir'")
  os.execute("ln -s '" .. PROJ .. "/sub/b.txt' '" .. BASE .. "/linkfile'")
  H.eq(project.root(BASE .. "/linkdir/b.txt"), PROJ, "symlinked directory")
  H.eq(project.root(BASE .. "/linkfile"), PROJ, "symlinked file")
end

-- $HOME: markers in its parent are not used; its own marker is.
do
  mkdir(BASE .. "/homeroot/home/sub")
  mkdir(BASE .. "/homeroot/.git")
  write(BASE .. "/homeroot/home/sub/h.txt", "h")
  local home = canonical(BASE .. "/homeroot/home")
  ffi.C.setenv("HOME", home, 1)
  H.eq(project.root(BASE .. "/homeroot/home/sub/h.txt"), nil, "does not look past $HOME")
  mkdir(home .. "/.git")
  H.eq(project.root(BASE .. "/homeroot/home/sub/h.txt"), home, "marker in $HOME itself")
  ffi.C.setenv("HOME", old_home, 1)
end

-- Cache: dropped when the marker vanished.
do
  local CACHED = BASE .. "/cached"
  mkdir(CACHED .. "/.hg")
  mkdir(CACHED .. "/sub")
  write(CACHED .. "/sub/c.txt", "c")
  H.eq(project.root(CACHED .. "/sub/c.txt"), CACHED, "cached root")
  os.execute("rm -rf '" .. CACHED .. "/.hg'")
  H.eq(project.root(CACHED .. "/sub/c.txt"), nil, "marker vanished -> cache dropped")
end

-- Remembered projects, most recent first, across state restarts; vanished forgotten.
local STATE_DIR = BASE .. "/state"
mkdir(STATE_DIR)
state.enable(STATE_DIR)
local PA = BASE .. "/pa"
local PB = BASE .. "/pb"
mkdir(PA .. "/.git")
mkdir(PB .. "/.git")
write(PA .. "/a.txt", "a\n")
write(PB .. "/b.txt", "b\n")
require("cmd.files").visit(PA .. "/a.txt")
require("cmd.files").visit(PB .. "/b.txt")
H.eq(table.concat(project.list(), "|"), PB .. "|" .. PA, "remembered most recent first")
state.save_all()
state.enable(STATE_DIR) -- restart: reload from disk
H.eq(table.concat(project.list(), "|"), PB .. "|" .. PA, "remembered across a restart")
os.execute("rm -rf '" .. PA .. "/.git'")
H.eq(table.concat(project.list(), "|"), PB, "vanished project left out")
state.save_all()
state.enable(STATE_DIR)
H.eq(table.concat(project.list(), "|"), PB, "vanished project forgotten")

-- Commands: buffers, kill, Dired, find file, asking outside a project.
local function pump_timers()
  local guard = 0
  while guard < 500 do
    guard = guard + 1
    if core.proc.wait(10) then
      local ev = ffi.new("CubEvent")
      ev.kind = core.EV.PROC
      ev.time_ms = core.sys.now()
      H.dispatch(ev)
    elseif timer.pending() > 0 then
      local ev = ffi.new("CubEvent")
      ev.kind = core.EV.TIMER
      ev.time_ms = core.sys.now() + 10
      H.dispatch(ev)
    else
      break
    end
  end
end

do
  local F1 = BASE .. "/cmdproj"
  mkdir(F1 .. "/.git")
  mkdir(F1 .. "/sub")
  mkdir(F1 .. "/node_modules")
  mkdir(F1 .. "/build")
  mkdir(F1 .. "/target")
  mkdir(F1 .. "/.git/hidden")
  write(F1 .. "/cmd_a.txt", "a\n")
  write(F1 .. "/sub/cmd_b.txt", "b\n")
  write(F1 .. "/node_modules/skip.js", "x")
  write(F1 .. "/build/skip.o", "x")
  write(F1 .. "/target/skip", "x")
  write(F1 .. "/.git/hidden/skip", "x")
  write(F1 .. "/.gitignore", "node_modules/\nbuild/\ntarget/\n")
  local OUT = BASE .. "/outside.txt"
  write(OUT, "out\n")

  local fa = require("cmd.files").visit(F1 .. "/cmd_a.txt")
  local fb = require("cmd.files").visit(F1 .. "/sub/cmd_b.txt")
  local fo = require("cmd.files").visit(OUT)
  H.eq(project.root(fa.path), F1, "cmd project root")

  -- project_buffer: only project buffers, with preview.
  view.current():set_buffer(fa)
  buffer.set_current(fa)
  H.keys("C-x p b")
  H.eq(H.minibuffer(), "switch to buffer: ", "project buffer prompt")
  local comp = H.completions() or ""
  H.ok(comp:find("cmd_a.txt", 1, true) and comp:find("cmd_b.txt", 1, true), "project buffers listed")
  H.ok(not comp:find("outside.txt", 1, true), "outside buffer not listed")
  H.eq(H.selected(), "cmd_b.txt", "other project buffer preselected")
  H.eq(window.current().view.buf, fb, "preview shows the selected buffer")
  H.keys("enter")
  H.eq(buffer.current(), fb, "project buffer switched")

  -- project_kill_buffers: kills project buffers only.
  view.current():set_buffer(fa)
  buffer.set_current(fa)
  H.keys("C-x p k")
  H.eq(fa.alive, false, "first project buffer killed")
  H.eq(fb.alive, false, "second project buffer killed")
  H.eq(fo.alive, true, "outside buffer kept")

  -- Modified project buffers: asks once; n leaves all, y kills all.
  local ma = require("cmd.files").visit(F1 .. "/cmd_a.txt")
  local mb = require("cmd.files").visit(F1 .. "/sub/cmd_b.txt")
  require("edit").insert(ma, 0, "mod")
  require("edit").insert(mb, 0, "mod")
  view.current():set_buffer(ma)
  buffer.set_current(ma)
  H.keys("C-x p k")
  H.eq(H.minibuffer(), "Kill 2 modified buffers? (y/n): ", "asks once for modified buffers")
  H.keys("n")
  H.eq(ma.alive and mb.alive, true, "declining kept all project buffers")
  H.keys("C-x p k")
  H.keys("y")
  H.eq(ma.alive, false, "confirmed killed first")
  H.eq(mb.alive, false, "confirmed killed second")
  H.eq(fo.alive, true, "outside buffer still kept")

  -- project_dired opens Dired at the root.
  local fc = require("cmd.files").visit(F1 .. "/sub/cmd_b.txt")
  view.current():set_buffer(fc)
  buffer.set_current(fc)
  H.keys("C-x p d")
  local db = buffer.current()
  H.ok(db.dired ~= nil, "project Dired opened")
  H.eq(db.dired.dir, F1, "Dired at project root")

  -- project_find_file: opens at once; background list skips ignored directories.
  view.current():set_buffer(fc)
  buffer.set_current(fc)
  H.keys("C-x p f")
  H.eq(H.minibuffer(), "find file in project: ", "find prompt opens at once")
  H.eq(H.completions(), nil, "list is empty before background slices")
  pump_timers()
  local files = H.completions() or ""
  H.ok(files:find("cmd_a.txt", 1, true), "find lists root file")
  H.ok(files:find("sub/cmd_b.txt", 1, true), "find lists nested file")
  H.ok(not files:find("skip", 1, true), "find skips .git, node_modules, build, target")
  H.type("cmd_b.txt")
  H.eq(H.selected(), "sub/cmd_b.txt", "find selects nested file")
  H.keys("enter")
  H.eq(buffer.current().path, F1 .. "/sub/cmd_b.txt", "find opens the chosen file")

  -- Outside a project: asks for one (known project preselected).
  view.current():set_buffer(fo)
  buffer.set_current(fo)
  H.keys("C-x p d")
  H.eq(H.minibuffer(), "Project root: ", "outside a project asks for one")
  H.eq(H.selected(), F1, "known project preselected")
  H.keys("enter")
  local db2 = buffer.current()
  H.ok(db2.dired ~= nil and db2.dired.dir == F1, "chosen project opened in Dired")

  -- Outside with no known projects: type a path at the prompt.
  local fresh = BASE .. "/fresh_state"
  mkdir(fresh)
  state.enable(fresh)
  view.current():set_buffer(fo)
  buffer.set_current(fo)
  H.keys("C-x p d")
  H.eq(H.minibuffer(), "Project root: ", "asks with no known projects")
  H.type(F1)
  H.keys("enter")
  local db3 = buffer.current()
  H.ok(db3.dired ~= nil and db3.dired.dir == F1, "typed project directory opened")
end

-- Growing file source: the selection stays on the same candidate while batches arrive.
do
  local root = BASE .. "/growing"
  local emit, done
  local source, stop = project.file_source(root, function(_, on_files, on_done)
    emit, done = on_files, on_done
  end)
  local answer
  commands.define("zz_project_prompt", function()
    answer = prompt.read("grow", { source = source })
  end, "growing source test prompt")
  commands.run("zz_project_prompt")
  emit({ root .. "/a.txt" })
  H.eq(H.completions(), "a.txt", "first batch shown")
  H.keys("down")
  H.eq(H.selected(), "a.txt", "first candidate selected")
  emit({ root .. "/b.txt", root .. "/c.txt" })
  H.eq(H.selected(), "a.txt", "selection did not move when the list grew")
  H.eq(H.completions(), "a.txt\nb.txt\nc.txt", "later files appended")
  H.keys("enter")
  stop()
  H.eq(answer, "a.txt", "selected candidate accepted")
end
-- Added folders: projects without a marker.
do
  local dir = BASE .. "/add_state"
  mkdir(dir)
  state.enable(dir)
  local A = canonical(BASE) .. "/added"
  mkdir(A .. "/inner/deep")
  write(A .. "/inner/deep/f.txt", "f")
  write(A .. "/file.txt", "x")

  -- Refused: home, its parent, /, a file, a missing path.
  local home = canonical(BASE) .. "/hh/home"
  mkdir(home)
  ffi.C.setenv("HOME", home, 1)
  for _, case in ipairs({
    { home, "home folder" },
    { home .. "/..", "contains your home" },
    { "/", "whole file system" },
    { A .. "/file.txt", "not a directory" },
    { A .. "/nope", "not a directory" },
  }) do
    local root, err = project.add(case[1])
    H.eq(root, nil, "refused " .. case[1])
    H.ok(err:find(case[2], 1, true), case[1] .. ": " .. tostring(err))
  end
  H.eq(#project.list(), 0, "nothing was remembered")
  -- A marked $HOME (dotfiles) is still a project.
  mkdir(home .. "/.git")
  H.eq(project.root(home), home, "marked $HOME still a root")
  ffi.C.setenv("HOME", old_home, 1)

  -- add and forget are seen at once although roots are cached per directory.
  H.eq(project.root(A .. "/inner/deep/f.txt"), nil, "unmarked before add")
  H.eq(project.add(A), A, "added")
  H.eq(project.root(A .. "/inner/deep/f.txt"), A, "added folder is a root")
  H.eq(table.concat(project.list(), "|"), A, "added folder listed")
  H.eq(project.add(A .. "/inner/"), A .. "/inner", "added inside an added folder")
  H.eq(project.root(A .. "/inner/deep/f.txt"), A .. "/inner", "nearest added folder wins")
  H.eq(project.root(A .. "/file.txt"), A, "outer folder unchanged")
  project.forget(A .. "/inner")
  H.eq(project.root(A .. "/inner/deep/f.txt"), A, "forgotten folder no longer a root")
  mkdir(A .. "/inner/.git")
  H.eq(project.add(A .. "/inner/deep"), A .. "/inner/deep", "added inside a marked project")
  H.eq(project.root(A .. "/inner/deep/f.txt"), A .. "/inner/deep", "added folder is nearer")
  project.forget(A .. "/inner/deep")
  H.eq(project.root(A .. "/inner/deep/f.txt"), A .. "/inner", "nearest marked folder again")
  project.forget(A .. "/inner")
  os.execute("rm -rf '" .. A .. "/inner/.git'")

  -- A missing directory is hidden, not forgotten, and listing it changes nothing.
  state.save_all()
  local function saved() local f = assert(io.open(dir .. "/projects")); local t = f:read("*a"); f:close(); return t end
  os.execute("mv '" .. A .. "' '" .. A .. ".away'")
  H.eq(project.root(A .. "/file.txt"), nil, "missing added folder is no root")
  H.eq(#project.list(), 0, "missing project hidden")
  os.remove(dir .. "/projects.keep")
  os.rename(dir .. "/projects", dir .. "/projects.keep")
  state.save_all()
  H.ok(not exists(dir .. "/projects"), "listing a hidden project leaves the state clean")
  os.rename(dir .. "/projects.keep", dir .. "/projects")
  project.remember(PB) -- any later change saves the hidden one too
  state.save_all()
  H.ok(saved():find(A, 1, true), "saved file still holds the missing project")
  state.enable(dir)
  os.execute("mv '" .. A .. ".away' '" .. A .. "'")
  H.eq(table.concat(project.list(), "|"), PB .. "|" .. A, "back with its directory")
  H.eq(project.root(A .. "/file.txt"), A, "and a root again after the restart")

  -- Commands outside a project: offer to add the chosen folder.
  local N = canonical(BASE) .. "/notyet"
  mkdir(N)
  write(N .. "/n.txt", "n")
  local out = require("cmd.files").visit(BASE .. "/outside.txt")
  local function ask(path)
    local fresh = os.tmpname()
    os.remove(fresh)
    mkdir(fresh)
    state.enable(fresh)
    view.current():set_buffer(out)
    buffer.set_current(out)
    H.keys("C-x p d")
    H.eq(H.minibuffer(), "Project root: ", "outside a project asks")
    H.type(path)
    H.keys("enter")
    os.execute("rm -rf '" .. fresh .. "'")
  end
  ask(N)
  H.eq(H.minibuffer(), "notyet is not a project. Add it? (y/n): ", "asks before adding")
  H.keys("n")
  H.eq(buffer.current(), out, "n cancels the command")
  H.eq(project.root(N), nil, "n adds nothing")
  ask(N)
  H.keys("y")
  H.eq(buffer.current().dired and buffer.current().dired.dir, N, "y opens the added folder")
  H.eq(project.root(N .. "/n.txt"), N, "y adds it")

  ffi.C.setenv("HOME", home, 1)
  os.execute("rm -rf '" .. home .. "/.git'")
  ask(home)
  H.eq(H.minibuffer(), nil, "home is not offered")
  H.ok(H.echo():find("it is your home folder", 1, true), "home refused: " .. H.echo())
  H.eq(buffer.current(), out, "no fallback to the folder")
  ffi.C.setenv("HOME", old_home, 1)
  state.disable()
end

os.execute("rm -rf '" .. BASE .. "'")
