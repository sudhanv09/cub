-- projectile_close_project: which buffers belong to a project, unsaved text, windows after.
local H = dofile("test/lua/helpers.lua")
local core = require "core"
local proc = require "proc"
local files = require "cmd.files"
local tabs = require "tabs"

if not os.execute("git --version >/dev/null 2>&1") then
  print("SKIP test_projectile_close: git is not installed")
  return
end

local tmp = os.tmpname()
os.remove(tmp)
assert(core.file.mkdir(tmp, 448))
tmp = core.file.realpath(tmp)
local alpha, beta = tmp .. "/alpha", tmp .. "/beta"

local function sh(cmd) assert(os.execute(cmd) == 0, cmd) end
local function write(path, text)
  local f = assert(io.open(path, "wb"))
  f:write(text)
  f:close()
end
local function read(path)
  local f = assert(io.open(path, "rb"))
  local s = f:read("*a")
  f:close()
  return s
end

core.ffi.cdef "int setenv(const char *name, const char *value, int overwrite);"
for name, value in pairs {
  GIT_CONFIG_GLOBAL = "/dev/null", GIT_CONFIG_NOSYSTEM = "1",
  GIT_AUTHOR_NAME = "t", GIT_AUTHOR_EMAIL = "t@example.com",
  GIT_COMMITTER_NAME = "t", GIT_COMMITTER_EMAIL = "t@example.com",
} do
  core.ffi.C.setenv(name, value, 1)
end

sh("mkdir -p " .. alpha .. "/inner " .. beta .. "/.git")
for _, name in ipairs { "one", "two", "three" } do write(alpha .. "/" .. name, name .. "\n") end
write(alpha .. "/inner/.project", "")
write(alpha .. "/inner/in", "in\n")
write(beta .. "/main", "beta\n")
write(beta .. "/other", "other\n")
sh("cd " .. alpha .. " && git init -q && git add -A && git commit -qm first")

cub.use("projectile", {})

local function idle() H.ok(proc.wait(nil, 60000), "programs still running") end
local function show(buf)
  cub.window.set_buffer(cub.window.current(), buf)
  return buf
end
local function visit(path) return (assert(files.visit(path), path)) end
local function edit(buf, text) cub.edit.insert(buf, 0, text) end
local function close(buf)
  show(buf)
  H.keys("C-c p k")
end
-- The prompt C-c p b opens in a buffer of no project: it names the active project, or asks.
local function active_prompt()
  show(cub.buffer.get("*scratch*"))
  H.keys("C-c p b")
  local label = H.minibuffer()
  H.keys("C-g")
  return label
end
local function has(text, part)
  H.ok(text and text:find(part, 1, true), "missing \"" .. part .. "\" in: " .. tostring(text))
end
local function dead(msg, ...)
  for i, b in ipairs { ... } do H.ok(not b.alive, msg .. ": buffer " .. i .. " is alive") end
end
local function alive(msg, ...)
  for i, b in ipairs { ... } do H.ok(b.alive, msg .. ": buffer " .. i .. " was closed") end
end
local function status_of(path)
  visit(path)
  H.keys("C-x g")
  idle()
  H.ok(H.buf().vcs, "no status view: " .. tostring(H.echo()))
  return H.buf()
end

---------------------------------------------------------------------------
-- Every kind of buffer, two projects, a split and a second tab
---------------------------------------------------------------------------

local b_main = visit(beta .. "/main")
local one, two = visit(alpha .. "/one"), visit(alpha .. "/two")
local dired = assert(require("cmd.dired").open_dir(alpha))
local status = status_of(alpha .. "/one")
H.keys("l")
idle()
local history = H.buf()
H.ok(history.vcs_history, "no history view")
-- Special buffers made while a project is active get tagged with it; these two never count.
cub.buffer.kill(cub.buffer.get("*scratch*"))
local scratch = cub.buffer.new("*scratch*")
local messages = cub.buffer.get_or_create("*Messages*", { special = true, read_only = true })

cub.window.delete_others()
show(one)
local right = cub.window.split("right", cub.window.current())
cub.window.set_buffer(right, b_main)
tabs.new()
show(status)
tabs.select(1)
local windows = #cub.window.all()

close(one)
H.eq(H.minibuffer(), nil, "nothing unsaved, no question")
dead("alpha closed", one, two, dired, status, history)
alive("the rest stays", b_main, scratch, messages)
H.eq(H.echo(), "Closed project alpha (5 buffers)")
H.eq(#cub.window.all(), windows, "splits kept")
H.eq(tabs.count(), 2, "tabs kept")
for _, w in ipairs(cub.window.all()) do
  H.ok(w.view.buf == b_main, "window shows " .. w.view.buf.name .. " instead of beta's buffer")
end
has(active_prompt(), "Buffer (beta)")
tabs.select(2)
tabs.close()

---------------------------------------------------------------------------
-- Unsaved files
---------------------------------------------------------------------------

local function open_three()
  local clean = visit(alpha .. "/three")
  local m1, m2 = visit(alpha .. "/one"), visit(alpha .. "/two")
  if not m1:is_dirty() then edit(m1, "m1 ") end
  if not m2:is_dirty() then edit(m2, "m2 ") end
  show(clean)
  return clean, m1, m2
end
local clean, m1, m2 = open_three()

close(clean)
has(H.minibuffer(), "one")
has(H.minibuffer(), "two")
H.keys("C-g")
H.eq(H.minibuffer(), nil, "C-g closed the question")
alive("C-g closes nothing", clean, m1, m2)
H.eq(read(alpha .. "/one"), "one\n", "C-g saves nothing")

close(clean)
H.keys("k")
dead("keep: the clean file closes", clean)
alive("keep: modified files stay", m1, m2)
H.eq(m1:text(), "m1 one\n")
H.eq(read(alpha .. "/two"), "two\n", "keep saves nothing")
H.eq(H.echo(), "Closed project alpha (1 buffer), kept 2")
H.ok(H.buf() == b_main, "the window shows another project's buffer, not a kept one")

clean = open_three()
close(clean)
H.keys("s")
dead("save", clean, m1, m2)
H.eq(read(alpha .. "/one"), "m1 one\n")
H.eq(read(alpha .. "/two"), "m2 two\n")
H.eq(H.echo(), "Closed project alpha (3 buffers)")

clean, m1, m2 = open_three()
close(m1)
H.keys("d")
dead("discard", clean, m1, m2)
H.eq(read(alpha .. "/one"), "m1 one\n", "discard leaves the disk alone")
H.eq(read(alpha .. "/two"), "m2 two\n", "discard leaves the disk alone")

-- A save that fails keeps only that file.
sh("mkdir " .. alpha .. "/sub")
write(alpha .. "/sub/lost", "lost\n")
local lost, good = visit(alpha .. "/sub/lost"), visit(alpha .. "/one")
edit(lost, "kept ")
edit(good, "good ")
sh("rm -r " .. alpha .. "/sub")
write(alpha .. "/sub", "now a file\n")
close(good)
H.keys("s")
dead("the other file closes", good)
alive("the failed one stays", lost)
H.eq(lost:text(), "kept lost\n")
H.eq(read(alpha .. "/one"), "good m1 one\n")
has(H.echo(), "Closed project alpha (1 buffer), kept 1")
has(H.echo(), "Save failed")
H.ok(cub.echo.last_error, "shown as an error")
cub.buffer.kill(lost)

-- Changed on disk: the usual clash view, and cancelling it keeps the file.
two = visit(alpha .. "/two")
edit(two, "mine ")
write(alpha .. "/two", "theirs, and longer\n")
close(two)
H.keys("s")
has(H.echo(), "Conflict 1/1")
H.keys("c")
alive("not overwritten", two)
H.eq(read(alpha .. "/two"), "theirs, and longer\n")
has(H.echo(), "Save cancelled")
close(two)
H.keys("d")
dead("discard", two)

-- Typed in another file while the clash view waits: never thrown away.
do
  two = visit(alpha .. "/two")
  local three = visit(alpha .. "/three")
  edit(two, "mine ")
  write(alpha .. "/two", "theirs once more, longer still\n")
  close(two)
  H.keys("s")
  has(H.echo(), "Conflict 1/1")
  local clash = H.buf()
  edit(three, "typed meanwhile ")
  show(clash)
  H.keys("t f")
  dead("the saved one closes", two)
  alive("edited while the other was saved", three)
  has(three:text(), "typed meanwhile")
  has(H.echo(), "kept 1")
  close(three)
  H.keys("d")
  dead("discard", three)
end

-- File names being edited in Dired are unsaved text too.
do
  local listing = assert(require("cmd.dired").open_dir(alpha))
  show(listing)
  H.keys("C-x C-q")
  close(listing)
  H.eq(H.minibuffer(), nil, "nothing renamed yet")
  dead("untouched listing", listing)
  listing = assert(require("cmd.dired").open_dir(alpha))
  show(listing)
  H.keys("C-x C-q")
  local at = assert(listing:text():find("three", 1, true)) - 1
  cub.edit.insert(listing, at, "re")
  close(listing)
  has(H.minibuffer(), "Unsaved: ")
  H.keys("s")
  alive("renames wait for C-c C-c", listing)
  has(H.echo(), "renames not applied")
  has(listing:text(), "rethree")
  show(listing)
  H.keys("C-c C-k")
  close(listing)
  dead("after giving up the renames", listing)
end

-- From a file of no project the last active one is not closed by accident.
do
  local kept = visit(alpha .. "/one")
  write(tmp .. "/loose", "loose\n")
  local loose = visit(tmp .. "/loose")
  close(loose)
  has(H.minibuffer(), "Switch project")
  H.keys("C-g")
  alive("alpha untouched", kept)
  close(kept)
  cub.buffer.kill(loose)
end

---------------------------------------------------------------------------
-- A commit message being written
---------------------------------------------------------------------------

write(alpha .. "/one", "staged\n")
sh("cd " .. alpha .. " && git add one")

local function open_commit()
  status_of(alpha .. "/one")
  H.keys("c")
  idle()
  H.ok(H.buf().vcs_commit, "no commit message buffer: " .. tostring(H.echo()))
  return H.buf(), H.buf().vcs_commit.summary
end

local msg, summary = open_commit()
close(msg)
H.eq(H.minibuffer(), nil, "an untouched message is not unsaved text")
dead("commit buffers", msg, summary)

msg, summary = open_commit()
edit(msg, "half written")
close(msg)
has(H.minibuffer(), "*commit: alpha*")
H.keys("s")
alive("a message cannot be saved", msg, summary)
has(msg:text(), "half written")
has(H.echo(), "not committed")
close(msg)
H.keys("k")
alive("keep", msg, summary)
close(msg)
H.keys("d")
dead("discard", msg, summary)

---------------------------------------------------------------------------
-- A project nested in a repository
---------------------------------------------------------------------------

-- No buffer of inner/ was open yet, so no root is cached for it.
H.ok(require("vars").set("project_markers", { ".project" }), "set project_markers")
local inner = visit(alpha .. "/inner/in")
local inner_dired = assert(require("cmd.dired").open_dir(alpha .. "/inner"))
one = visit(alpha .. "/one")
status = status_of(alpha .. "/inner/in")
close(inner)
dead("the nested project", inner, inner_dired)
alive("the repository's view and files are not the nested project's", status, one)
close(status)
dead("the repository's view goes with its project", status, one)

---------------------------------------------------------------------------
-- *Compile* goes with the project it last ran in; closing the last project
---------------------------------------------------------------------------

one = visit(alpha .. "/one")
H.keys("C-c p c")
H.type("true")
H.keys("enter")
idle()
local compile = assert(cub.buffer.get("*Compile*"))
show(b_main)
cub.commands.run("compile")
H.type("true")
H.keys("enter")
idle()
close(one)
dead("alpha", one)
alive("*Compile* shows beta's build now", compile)

local other = visit(beta .. "/other")
cub.window.delete_others()
close(other)
dead("the last project", b_main, other, compile)
H.ok(H.buf() == scratch, "*scratch* is left: " .. H.buf().name)
has(active_prompt(), "Switch project")

sh("rm -rf " .. tmp)
print("test_projectile_close OK")
