-- Git and jj: lua/vcs.lua, its backends and lua/cmd/vcs.lua on real repositories.
local H = dofile("test/lua/helpers.lua")
local core = require "core"
local ffi = core.ffi
local proc = require "proc"
local buffer = require "buffer"
local window = require "window"
local vcs = require "vcs"
local hooks = require "hooks"
local faces = require "faces"
local header_line = require "header_line"

ffi.cdef "int setenv(const char *name, const char *value, int overwrite); int unsetenv(const char *name); int usleep(unsigned int usec);"

local function run(cmd, cwd)
  local out, code = {}, nil
  local p = assert(proc.start {
    cmd = cmd, cwd = cwd,
    on_stdout = function(d) out[#out + 1] = d end,
    on_stderr = function(d) out[#out + 1] = d end,
    on_exit = function(c) code = c end,
  })
  H.ok(proc.wait(p, 30000), "did not end: " .. cmd[1])
  return table.concat(out), code
end

local function installed(name)
  local ok = proc.start { cmd = { name, "--version" } }
  if ok then proc.wait(ok, 10000) end
  return ok ~= nil
end

if not installed("git") then
  print("SKIP test_vcs: git is not installed")
  return
end
local have_jj = installed("jj")

local tmp = os.tmpname()
os.remove(tmp)
assert(core.file.mkdir(tmp, 448))
tmp = core.file.realpath(tmp)

local function write(path, text)
  local f = assert(io.open(path, "wb"))
  f:write(text)
  f:close()
end
local function read(path)
  local f = io.open(path, "rb")
  if not f then return nil end
  local s = f:read("*a")
  f:close()
  return s
end
local function mkdir(path) assert(core.file.mkdir(path, 448)) end

-- Nothing of the user's configuration reaches the programs.
mkdir(tmp .. "/home")
write(tmp .. "/gitconfig", [[
[user]
  name = Test
  email = test@example.com
[init]
  defaultBranch = main
[pull]
  rebase = true
[color]
  ui = always
[diff]
  external = false
  noprefix = true
[core]
  pager = false
[status]
  relativePaths = true
  showUntrackedFiles = no
]])
write(tmp .. "/jjconfig.toml", '[user]\nname = "Test"\nemail = "test@example.com"\n')
for name, value in pairs {
  HOME = tmp .. "/home", GIT_CONFIG_GLOBAL = tmp .. "/gitconfig", GIT_CONFIG_NOSYSTEM = "1",
  JJ_CONFIG = tmp .. "/jjconfig.toml", XDG_CONFIG_HOME = tmp .. "/home",
} do
  ffi.C.setenv(name, value, 1)
end
for _, name in ipairs { "GIT_DIR", "GIT_WORK_TREE", "GIT_SSH", "GIT_SSH_COMMAND", "SSH_ASKPASS", "GIT_ASKPASS" } do
  ffi.C.unsetenv(name)
end

local function git(dir, ...)
  local out, code = run({ "git", ... }, dir)
  H.ok(code == 0, "git " .. table.concat({ ... }, " ") .. ": " .. out)
  return out
end
local function jj(dir, ...)
  local out, code = run({ "jj", ... }, dir)
  H.ok(code == 0, "jj " .. table.concat({ ... }, " ") .. ": " .. out)
  return out
end

local function new_repo(name)
  local dir = tmp .. "/" .. name
  git(tmp, "init", "-q", dir)
  return dir
end
local function commit_all(dir, message)
  git(dir, "add", "-A")
  git(dir, "commit", "-q", "-m", message)
end

---------------------------------------------------------------------------
-- Driving the editor
---------------------------------------------------------------------------

-- A hook that fails is only echoed, and the next message hides it.
local hook_errors = {}
local echo = require "echo"
local echo_error = echo.error
echo.error = function(text)
  if text:find("^hook ") then hook_errors[#hook_errors + 1] = text end
  return echo_error(text)
end
local title
core.sys.set_title = function(text) title = text end

local function no_hook_errors(where)
  H.eq(table.concat(hook_errors, "\n"), "", where)
end

local function idle()
  H.ok(proc.wait(nil, 60000), "programs still running")
end

local function has(text, part)
  H.ok(text:find(part, 1, true), "missing \"" .. part .. "\" in:\n" .. text)
end
local function lacks(text, part)
  H.ok(not text:find(part, 1, true), "unexpected \"" .. part .. "\" in:\n" .. text)
end

local function head() return header_line.text(H.buf()) end

-- C-x g from a buffer of `dir`.
local function open_status(dir)
  window.delete_others()
  local b = buffer.get("*scratch*") or buffer.new("*scratch*")
  window.set_buffer(window.current(), b)
  local marker = buffer.new("probe", { path = dir .. "/probe" })
  window.set_buffer(window.current(), marker)
  H.keys("C-x g")
  idle()
  buffer.kill(marker)
  H.ok(H.buf().vcs, "no status buffer: " .. tostring(H.echo()))
  window.delete_others()
  H.keys("g")
  idle()
  return H.text()
end

-- Puts the cursor on the first line containing `part`, after `after` when given.
local function goto_line(part, after)
  local text = H.text()
  local from = after and assert(text:find(after, 1, true), "no " .. after) or 1
  local at = text:find(part, from, true)
  H.ok(at, "no line with " .. part .. " in:\n" .. text)
  local buf = H.buf()
  H.view():set_point(buf:line_to_byte(buf:byte_to_line(at - 1)))
end
local function current_line()
  local buf = H.buf()
  return buf:line_text(buf:byte_to_line(H.point()))
end

local function press(keys)
  H.keys(keys)
  idle()
end

local function group(title)
  local text = "\n" .. H.text() .. "\n\n"
  local from = text:find("\n" .. title .. " (", 1, true)
  if not from then return "" end
  return text:sub(from + 1, text:find("\n\n", from + 1, true))
end

---------------------------------------------------------------------------
-- Git
---------------------------------------------------------------------------

-- outside a repository
do
  H.eq(vcs.detect(tmp), nil, "no repository")
  local probe = buffer.new("probe", { path = tmp .. "/probe" })
  window.set_buffer(window.current(), probe)
  H.keys("C-x g")
  has(H.echo(), "No Git or jj repository")
  buffer.kill(probe)
end

-- new repository without commits
local fresh = new_repo("fresh")
do
  write(fresh .. "/one", "1\n")
  local text = open_status(fresh)
  H.eq(H.buf().name, "*vcs: fresh*")
  has(head(), "no commits yet")
  has(group("Untracked files"), "one")
  goto_line("  untracked  one")
  press("s")
  has(group("Staged changes"), "new file   one")
  goto_line("one")
  press("u")
  has(group("Untracked files"), "one")
  lacks(H.text(), "Staged changes")
end

-- every group, renames, strange names, stage and unstage, diffs
local main = new_repo("main")
local odd = { "with space", 'quo"te\'s', "new\nline", "ünï-ç", "-dash", "*star" }
do
  mkdir(main .. "/sub")
  write(main .. "/changed", "a\nb\nc\nd\ne\nf\ng\n")
  write(main .. "/gone", "bye\n")
  write(main .. "/old name", "same content\nmore of it\nand more\n")
  write(main .. "/sub/kept", "k\n")
  commit_all(main, "first")
  write(main .. "/changed", "a\nb\nc\nD\ne\nf\ng\n")
  os.remove(main .. "/gone")
  git(main, "mv", "old name", "new name \n two")
  write(main .. "/added", "x\ny\n")
  git(main, "add", "added")
  for _, name in ipairs(odd) do write(main .. "/" .. name, "odd\n") end
  write(main .. "/sub/untracked", "u\n")

  open_status(main .. "/sub")
  H.eq(head(), "[git] main  (no upstream)")
  local unstaged, staged, untracked = group("Unstaged changes"), group("Staged changes"), group("Untracked files")
  has(unstaged, "modified   changed")
  has(unstaged, "deleted    gone")
  has(staged, "renamed    old name -> new name \\n two")
  has(staged, "new file   added")
  for _, name in ipairs(odd) do has(untracked, (name:gsub("\n", "\\n"))) end
  has(untracked, "sub/untracked")
  has(current_line(), "  ", "the cursor starts on a file")

  -- n and p move over files only
  goto_line("modified   changed")
  H.keys("n")
  has(current_line(), "deleted    gone")
  H.keys("p")
  has(current_line(), "modified   changed")

  -- unfold: diff faces, no headers, despite diff.external, noprefix and colour
  press("tab")
  local text = H.text()
  has(text, "\n@@ -1,7 +1,7 @@")
  has(text, "\n-d\n+D\n")
  lacks(text, "diff --git")
  lacks(text, "\27")
  local spans = require("decor").spans(H.buf(), "vcs")
  local seen = {}
  for _, sp in ipairs(spans) do seen[sp.face] = H.buf():read(sp.start, sp.finish - sp.start) end
  H.eq(seen[faces.id("diff_added")], "+D", "added face")
  H.eq(seen[faces.id("diff_removed")], "-d", "removed face")
  H.ok(seen[faces.id("diff_hunk")], "hunk face")

  -- the cursor and the unfolded file stay over a refresh
  goto_line("+D")
  H.keys("C-f")
  local col = H.point() - H.buf():line_to_byte(H.buf():byte_to_line(H.point()))
  write(main .. "/aaa", "new\n")
  press("g")
  H.eq(current_line(), "+D", "cursor after refresh")
  H.eq(H.point() - H.buf():line_to_byte(H.buf():byte_to_line(H.point())), col, "column after refresh")
  has(H.text(), "\n-d\n+D\n")

  -- RET on a diff line visits that line; on a removed line, where it was
  press("enter")
  H.eq(H.buf().path, main .. "/changed")
  H.eq(H.buf():byte_to_line(H.point()), 3, "line of +D")

  -- saving refreshes a visible view
  window.delete_others()
  press("C-x g")
  H.keys("C-x 3")
  local file = buffer.find_by_path(main .. "/changed")
  local status = H.buf()
  window.set_buffer(window.current(), file)
  H.view():set_point(0)
  H.type("z")
  press("C-x C-s")
  has(status:text(), "\n+za\n")
  window.delete_others()
  window.set_buffer(window.current(), status)
  write(main .. "/changed", "a\nb\nc\nD\ne\nf\ng\n")
  press("g")
  goto_line("modified   changed")
  press("tab")
  lacks(H.text(), "@@")

  -- diffs of a staged rename, an untracked file and odd names
  goto_line("added")
  press("tab")
  has(H.text(), "\n+x\n+y\n")
  goto_line("with space")
  press("tab")
  has(H.text(), "with space\n@@ -0,0 +1 @@\n+odd\n")
  press("tab")
  lacks(H.text(), "+odd")

  -- a focus event reads again
  write(main .. "/focused", "f\n")
  local ev = ffi.new("CubEvent")
  ev.kind, ev.button = core.EV.FOCUS, 1
  H.dispatch(ev)
  idle()
  has(H.text(), "focused")

  -- stage one, the cursor moves on to the next file of the group
  goto_line("modified   changed")
  press("s")
  has(group("Staged changes"), "modified   changed")
  has(current_line(), "deleted    gone")
  press("s")
  has(group("Staged changes"), "deleted    gone")

  -- every strange name can be staged
  press("S-s")
  lacks(H.text(), "Untracked files")
  lacks(H.text(), "Unstaged changes")
  local cached = git(main, "diff", "--cached", "--name-only", "-z")
  for _, name in ipairs(odd) do has(cached, name .. "\0") end

  -- unstaging a rename undoes both of its names
  goto_line("renamed")
  press("u")
  has(group("Untracked files"), "new name \\n two")
  has(group("Unstaged changes"), "deleted    old name")

  press("S-u")
  lacks(H.text(), "Staged changes")
  H.eq(git(main, "diff", "--cached", "--name-only"), "")

  -- the region
  goto_line("modified   changed")
  H.keys("C-space C-n C-n")
  press("s")
  H.eq(git(main, "diff", "--cached", "--name-only"), "changed\ngone\n")

  -- a group title stands for its group
  goto_line("Staged changes")
  press("u")
  H.eq(git(main, "diff", "--cached", "--name-only"), "")

  H.keys("q")
  H.ok(not H.buf().vcs, "q leaves the view")
end

-- commit: several lines, the summary, a failing hook, giving up, commit all
do
  git(main, "add", "changed")
  open_status(main)
  local status = H.buf()
  write(main .. "/.git/hooks/pre-commit", "#!/bin/sh\necho 'hook says no' >&2\nexit 1\n")
  core.file.chmod(main .. "/.git/hooks/pre-commit", 493)
  press("c")
  H.eq(H.buf().name, "*commit: main*")
  H.eq(H.buf().major_mode, "commit-message-mode")
  H.eq(#window.list(), 2, "summary beside the message")
  local summary = buffer.get("*commit summary: main*")
  H.ok(summary.read_only, "summary is read-only")
  has(summary:text(), "modified   changed")
  lacks(summary:text(), "gone")
  press("C-c C-c")
  has(H.echo(), "Empty commit message")
  H.type("Subject line")
  H.keys("enter enter")
  H.type("# not a comment; 'quotes' $(echo no) `x` ünï")
  local message = H.text()
  press("C-c C-c")
  has(H.echo(), "git commit failed")
  H.eq(H.buf().name, "*commit: main*", "the message stays")
  H.eq(H.text(), message)
  H.ok(not H.buf().read_only)
  has(buffer.get("*vcs-log: main*"):text(), "hook says no")

  os.remove(main .. "/.git/hooks/pre-commit")
  press("C-c C-c")
  H.eq(git(main, "log", "-1", "--format=%B"), message .. "\n\n")
  H.eq(buffer.get("*commit: main*"), nil)
  H.eq(buffer.get("*commit summary: main*"), nil)
  H.eq(H.buf(), status, "back in the status view")
  no_hook_errors("after committing")
  H.eq(title, "*vcs: main* - cub", "the title follows a commit that ends in the background")
  lacks(H.text(), "Staged changes")

  -- nothing staged: asked first
  H.keys("c")
  idle()
  has(H.minibuffer(), "Commit all changes to tracked files?")
  press("n")
  H.eq(H.buf(), status)
  H.keys("c")
  idle()
  press("y")
  H.eq(H.buf().name, "*commit: main*")
  has(buffer.get("*commit summary: main*"):text(), "deleted    gone")
  -- giving up asks only when something was written
  press("C-c C-k")
  H.eq(H.buf(), status)
  H.eq(H.minibuffer(), nil)
  no_hook_errors("after C-c C-k")
  H.keys("c")
  idle()
  press("y")
  H.type("draft")
  H.keys("C-c C-k")
  has(H.minibuffer(), "Discard")
  press("n")
  H.eq(H.text(), "draft")
  H.keys("C-c C-k")
  press("y")
  H.eq(H.buf(), status)
  has(git(main, "status", "--porcelain"), " D gone")
  H.keys("c")
  idle()
  press("y")
  H.type("all of it")
  press("C-c C-c")
  H.eq(git(main, "status", "--porcelain", "--untracked-files=no"), "")
end

-- conflicts, a merge with its prepared message, detached HEAD, worktree
do
  local dir = new_repo("merge")
  write(dir .. "/f", "base\n")
  commit_all(dir, "base")
  git(dir, "checkout", "-q", "-b", "other")
  write(dir .. "/f", "theirs\n")
  commit_all(dir, "theirs")
  git(dir, "checkout", "-q", "main")
  write(dir .. "/f", "ours\n")
  commit_all(dir, "ours")
  local _, code = run({ "git", "merge", "other" }, dir)
  H.ok(code ~= 0)
  open_status(dir)
  has(group("Conflicts"), "conflict   f")
  press("c")
  has(H.echo(), "Resolve")
  -- U leaves the conflict alone, s on the file resolves it
  write(dir .. "/g", "g\n")
  git(dir, "add", "g")
  press("g")
  press("S-u")
  has(group("Conflicts"), "conflict   f")
  write(dir .. "/f", "both\n")
  goto_line("conflict   f")
  press("s")
  lacks(H.text(), "Conflicts")
  press("c")
  has(H.text(), "Merge branch 'other'")
  press("C-c C-c")
  H.eq(#git(dir, "log", "-1", "--format=%P"), 82, "a merge commit")

  git(dir, "checkout", "-q", "--detach")
  press("g")
  has(head(), "HEAD detached at " .. git(dir, "rev-parse", "HEAD"):sub(1, 8))
  press("S-p")
  has(H.echo(), "Not on a branch")

  local tree = tmp .. "/tree"
  git(dir, "worktree", "add", "-q", tree, "other")
  H.eq(select(2, vcs.detect(tree)), tree)
  write(tree .. "/f", "in the tree\n")
  open_status(tree)
  has(head(), "other")
  has(group("Unstaged changes"), "modified   f")
  goto_line("modified   f")
  press("s")
  press("c")
  H.type("from the worktree")
  press("C-c C-c")
  H.eq(git(tree, "log", "-1", "--format=%s"), "from the worktree\n")
end

-- push with and without upstream, pull fast-forward and refused, a password, cancel
do
  local bare = tmp .. "/remote.git"
  git(tmp, "init", "-q", "--bare", bare)
  local a = new_repo("a")
  write(a .. "/f", "1\n")
  commit_all(a, "one")
  git(a, "remote", "add", "origin", bare)

  open_status(a)
  H.keys("S-p")
  idle()
  has(H.minibuffer(), "No upstream; push main to origin")
  press("y")
  H.eq(git(bare, "rev-parse", "main"), git(a, "rev-parse", "main"))
  H.eq(head(), "[git] main -> origin/main  (up to date)")

  write(a .. "/f", "2\n")
  commit_all(a, "two")
  press("g")
  has(head(), "ahead 1, behind 0")
  press("S-p")
  H.eq(H.minibuffer(), nil, "an upstream asks nothing")
  H.eq(git(bare, "rev-parse", "main"), git(a, "rev-parse", "main"))

  local b = tmp .. "/b"
  git(tmp, "clone", "-q", bare, b)
  write(b .. "/f", "3\n")
  commit_all(b, "three")
  git(b, "push", "-q")
  window.delete_others()
  require("cmd.files").visit(a .. "/f")
  local file = H.buf()
  H.eq(file:text(), "2\n")
  press("C-x g")
  press("S-f")
  H.eq(git(a, "rev-parse", "main"), git(b, "rev-parse", "main"), "fast-forward")
  H.eq(file:text(), "3\n", "the open file was read again")

  -- diverged: refused, nothing rewritten, git's words shown
  write(a .. "/f", "mine\n")
  commit_all(a, "mine")
  write(b .. "/f", "theirs\n")
  commit_all(b, "theirs")
  git(b, "push", "-q")
  local before = git(a, "rev-parse", "main")
  open_status(a)
  press("S-f")
  has(H.echo(), "git pull failed")
  H.eq(git(a, "rev-parse", "main"), before)
  H.eq(read(a .. "/f"), "mine\n")
  has(buffer.get("*vcs-log: a*"):text(), "fast-forward")
  H.ok(H.buf().vcs, "the log does not take the focus")
  H.eq(#window.list(), 2, "the log is shown")
  press("S-p")
  has(H.echo(), "git push failed")
  H.eq(git(bare, "rev-parse", "main"), git(b, "rev-parse", "main"), "not forced")
  H.keys("$")
  H.eq(H.buf().name, "*vcs-log: a*")
  H.keys("q")
  H.ok(H.buf().vcs, "q leaves the log")
  H.keys("q")
  H.ok(not H.buf().vcs, "q leaves the view")
  no_hook_errors("after $ and q")

  -- no askpass: ssh may not ask; the failure is shown
  local ssh = tmp .. "/ssh"
  write(ssh, '#!/bin/sh\necho "ssh $* prompt=$GIT_TERMINAL_PROMPT" >&2\nexit 255\n')
  core.file.chmod(ssh, 493)
  git(a, "remote", "set-url", "origin", "ssh://nowhere.invalid/x")
  git(a, "config", "core.sshCommand", ssh)
  open_status(a)
  press("S-f")
  local log = buffer.get("*vcs-log: a*"):text()
  has(log, "-o BatchMode=yes")
  has(log, "prompt=0")
  -- with an askpass, ssh is told to use it
  write(ssh, '#!/bin/sh\necho "require=$SSH_ASKPASS_REQUIRE" >&2\nexit 255\n')
  ffi.C.setenv("SSH_ASKPASS", ssh, 1)
  press("S-f")
  has(buffer.get("*vcs-log: a*"):text(), "require=force")
  ffi.C.unsetenv("SSH_ASKPASS")

  -- actions wait for each other and can be cancelled
  write(ssh, "#!/bin/sh\nexec sleep 30\n")
  H.keys("S-f")
  H.ok(vcs.word(H.buf().vcs.repo) == "git pull", "running")
  has(select(2, require("modes").mode_line_templates(H.view())), "git pull...")
  write(a .. "/later", "l\n")
  H.keys("g")
  local repo = H.buf().vcs.repo
  ffi.C.usleep(100000)
  H.keys("k")
  has(H.echo(), "git pull cancelled")
  idle()
  H.ok(not vcs.busy(repo), "nothing left running")
  has(H.text(), "later")

  -- a second action runs after the first
  write(ssh, "#!/bin/sh\nsleep 0.3\nexit 255\n")
  H.keys("S-f")
  goto_line("later")
  H.keys("s")
  H.eq(git(a, "diff", "--cached", "--name-only"), "", "still waiting")
  idle()
  has(group("Staged changes"), "later")
end

-- push goes where plain "git push" would, and asks instead of guessing a name
do
  local origin, fork = tmp .. "/p-origin.git", tmp .. "/p-fork.git"
  git(tmp, "init", "-q", "--bare", origin)
  git(tmp, "init", "-q", "--bare", fork)
  local dir = new_repo("topics")
  write(dir .. "/f", "1\n")
  commit_all(dir, "one")
  git(dir, "remote", "add", "origin", origin)
  git(dir, "remote", "add", "fork", fork)
  git(dir, "push", "-q", "-u", "origin", "main")
  local first = git(origin, "rev-parse", "main")
  local function tip(remote, branch)
    local out, code = run({ "git", "rev-parse", "-q", "--verify", branch }, remote)
    return code == 0 and out or nil
  end
  local function work(message)
    write(dir .. "/f", message .. "\n")
    commit_all(dir, message)
    return git(dir, "rev-parse", "HEAD")
  end
  local function log() return buffer.get("*vcs-log: topics*"):text() end

  git(dir, "switch", "-q", "-c", "topic", "origin/main")
  local mine = work("WIP do not publish")
  open_status(dir)
  press("S-p")
  has(H.minibuffer(), "Upstream is origin/main; push topic to origin/topic")
  press("n")
  H.eq(tip(origin, "main"), first)
  H.eq(tip(origin, "topic"), nil)
  press("S-p")
  press("y")
  H.eq(tip(origin, "topic"), mine)
  H.eq(tip(origin, "main"), first, "main is not touched")
  H.eq(H.echo(), "Pushed topic to origin/topic")
  H.eq(head(), "[git] topic -> origin/topic  (up to date)")
  has(log(), "origin refs/heads/topic:refs/heads/topic")

  -- a fork: branch.X.pushRemote, then remote.pushDefault; nothing is asked
  git(dir, "switch", "-q", "-c", "feature", "origin/main")
  mine = work("feature")
  git(dir, "config", "branch.feature.pushRemote", "fork")
  press("g")
  press("S-p")
  H.eq(H.minibuffer(), nil)
  H.eq(H.echo(), "Pushed feature to fork/feature")
  H.eq(tip(fork, "feature"), mine)
  H.eq(tip(origin, "feature"), nil)
  H.eq(tip(origin, "main"), first)
  git(dir, "config", "--unset", "branch.feature.pushRemote")
  git(dir, "config", "remote.pushDefault", "fork")
  mine = work("more feature")
  press("S-p")
  H.eq(tip(fork, "feature"), mine)
  git(dir, "config", "--unset", "remote.pushDefault")

  -- the user's push.default
  git(dir, "config", "push.default", "nothing")
  press("S-p")
  has(H.echo(), "push.default is nothing")
  git(dir, "config", "push.default", "current")
  press("S-p")
  H.eq(H.minibuffer(), nil)
  H.eq(tip(origin, "feature"), mine)
  git(dir, "config", "push.default", "upstream")
  press("S-p")
  H.eq(H.echo(), "Pushed feature to origin/main")
  H.eq(tip(origin, "main"), mine, "upstream: asked for by the user's setting")
  git(dir, "branch", "-q", "-f", "main", "origin/main")
  git(dir, "config", "push.default", "matching")
  git(dir, "switch", "-q", "topic")
  mine = work("matched")
  press("S-p")
  H.eq(tip(origin, "topic"), mine)
  has(H.echo(), "matching branches to origin")
end

-- a commit holds what the summary showed, or does not happen
do
  local dir = new_repo("recheck")
  write(dir .. "/a", "a1\na2\na3\na4\na5\na6\na7\na8\na9\n")
  write(dir .. "/b", "b\n")
  commit_all(dir, "base")
  local function count() return tonumber(git(dir, "rev-list", "--count", "HEAD")) end
  local function summary() return buffer.get("*commit summary: recheck*"):text() end
  local function stopped(why)
    press("C-c C-c")
    has(H.echo(), "what would be committed has changed")
    H.eq(H.buf().name, "*commit: recheck*", why)
    H.eq(H.text(), "message", why)
    H.ok(not H.buf().read_only, why)
  end

  -- partly staged: in both groups, each with its own diff
  write(dir .. "/a", "A1\na2\na3\na4\na5\na6\na7\na8\na9\n")
  git(dir, "add", "a")
  write(dir .. "/a", "A1\na2\na3\na4\na5\na6\na7\na8\nA9\n")
  open_status(dir)
  has(group("Unstaged changes"), "modified   a")
  has(group("Staged changes"), "modified   a")
  goto_line("modified   a")
  press("tab")
  goto_line("modified   a", "Staged changes")
  press("tab")
  has(group("Unstaged changes"), "+A9")
  lacks(group("Unstaged changes"), "+A1")
  has(group("Staged changes"), "+A1")
  lacks(group("Staged changes"), "+A9")

  press("c")
  H.type("message")
  -- more of the same file staged: the list reads the same, the content does not
  git(dir, "add", "a")
  stopped("same file, more content")
  H.eq(count(), 1)
  -- another file staged
  write(dir .. "/b", "B\n")
  git(dir, "add", "b")
  stopped("another file")
  has(summary(), "modified   b")
  H.eq(count(), 1)
  press("C-c C-c")
  H.eq(count(), 2)
  H.eq(git(dir, "show", "--name-only", "--format=%s", "HEAD"), "message\n\na\nb\n")

  -- commit -a: a change made meanwhile
  write(dir .. "/a", "x\n")
  open_status(dir)
  press("c")
  press("y")
  H.type("message")
  write(dir .. "/a", "y\n")
  stopped("commit -a, same file")
  write(dir .. "/b", "y\n")
  stopped("commit -a, another file")
  has(summary(), "every change to a tracked file")
  has(summary(), "modified   b")
  H.eq(count(), 2)
  -- something got staged: it would not be all any more
  git(dir, "add", "b")
  stopped("staged meanwhile")
  lacks(summary(), "modified   a")
  press("C-c C-c")
  H.eq(git(dir, "show", "--name-only", "--format=%s", "HEAD"), "message\n\nb\n")
end

-- a submodule with a new commit
do
  local lib = new_repo("lib")
  write(lib .. "/l", "1\n")
  commit_all(lib, "lib one")
  local dir = new_repo("super")
  git(dir, "-c", "protocol.file.allow=always", "submodule", "add", "-q", lib, "dep")
  commit_all(dir, "with dep")
  write(dir .. "/dep/l", "2\n")
  commit_all(dir .. "/dep", "lib two")
  open_status(dir)
  has(group("Unstaged changes"), "modified   dep")
  goto_line("modified   dep")
  press("tab")
  has(H.text(), "Subproject commit")
  press("s")
  has(group("Staged changes"), "modified   dep")
  press("c")
  H.type("bump")
  press("C-c C-c")
  H.eq(git(dir, "status", "--porcelain"), "")
  -- only dirty inside: listed, and nothing of it can be staged here
  write(dir .. "/dep/l", "3\n")
  press("g")
  has(group("Unstaged changes"), "modified   dep")
  goto_line("modified   dep")
  press("s")
  has(group("Unstaged changes"), "modified   dep")
end

-- the repository goes while its view is open: nothing may reach an outer one
do
  local outer = new_repo("outer")
  write(outer .. "/o", "o\n")
  commit_all(outer, "outer")
  local dir = outer .. "/inner"
  git(outer, "init", "-q", dir)
  write(dir .. "/i", "i\n")
  open_status(dir)
  has(group("Untracked files"), "i")
  local status = H.buf()
  goto_line("untracked  i")
  run { "rm", "-rf", dir .. "/.git" }
  press("s")
  has(H.echo(), "repository is gone")
  H.eq(git(outer, "diff", "--cached", "--name-only"), "")
  has(status:text(), "The repository is gone")
  lacks(status:text(), "inner/")
  press("c")
  press("S-p")
  press("S-f")
  press("tab")
  press("enter")
  run { "rm", "-rf", dir }
  press("g")
  has(H.text(), "The repository is gone")
  H.keys("q")
  H.ok(not H.buf().vcs)
  no_hook_errors("without a repository")
end

-- Dired: a column of its own, there before the status is
do
  local inline = require "inline"
  local dired = require "dired"
  local vars = require "vars"
  local dir = new_repo("listing")
  mkdir(dir .. "/sub")
  mkdir(dir .. "/sub/deep")
  write(dir .. "/.gitignore", "*.log\nbuild/\n")
  for _, name in ipairs { "clean", "changed", "staged", "both", "sub/deep/f" } do write(dir .. "/" .. name, "1\n") end
  commit_all(dir, "base")
  write(dir .. "/changed", "2\n")
  write(dir .. "/staged", "2\n")
  write(dir .. "/both", "2\n")
  git(dir, "add", "staged", "both")
  write(dir .. "/both", "3\n")
  write(dir .. "/sub/deep/f", "2\n")
  write(dir .. "/new", "n\n")
  mkdir(dir .. "/newdir")
  write(dir .. "/newdir/n", "n\n")
  write(dir .. "/x.log", "l\n")
  mkdir(dir .. "/build")
  mkdir(dir .. "/build/inner")
  write(dir .. "/build/inner/o", "o\n")

  local function column(buf)
    local out = {}
    for _, item in ipairs(inline.items(buf, "vcs")) do
      local entry = assert(dired.entry_at(buf, item.pos))
      out[entry.name] = (out[entry.name] or "") .. item.text
    end
    return out
  end
  local function expect(buf, want)
    local got = column(buf)
    for name, mark in pairs(want) do H.eq(got[name], mark, "column of " .. name) end
  end
  local function visit_dired(path)
    window.delete_others()
    local b = assert(dired.open(path))
    window.set_buffer(window.current(), b)
    return b
  end

  local listing = visit_dired(dir)
  local text = listing:text()
  expect(listing, { changed = "   ", new = "   ", clean = "   " })
  idle()
  H.eq(listing:text(), text, "the buffer does not have the column")
  expect(listing, {
    clean = "   ", changed = "  ~", staged = " + ", both = " +~", new = "  ?", newdir = "  ?",
    sub = "  ~", ["x.log"] = "  ·", build = "  ·", [".git"] = "   ", [".gitignore"] = "   ",
  })
  visit_dired(dir .. "/sub")
  idle()
  expect(H.buf(), { deep = "  ~" })
  expect(visit_dired(dir .. "/build/inner"), {})
  idle()
  expect(H.buf(), { o = "  ·" })

  -- marking keeps the column; wdired neither sees nor saves it
  visit_dired(dir)
  H.view():set_point((dired.name_range(listing, dired.line_of(listing, "changed"))))
  press("m")
  expect(listing, { changed = "  ~" })
  has(listing:line_text(dired.line_of(listing, "changed")), "* ")
  press("u")
  press("C-x C-q")
  local from, to = dired.name_range(listing, dired.line_of(listing, "clean"))
  require("edit").replace(listing, from, to, "renamed")
  press("C-c C-c")
  if H.minibuffer() then press("y") end
  H.ok(core.file.stat(dir .. "/renamed"), "renamed")
  H.eq(read(dir .. "/renamed"), "1\n")
  idle()
  expect(listing, { renamed = "  ?", changed = "  ~" })
  os.rename(dir .. "/renamed", dir .. "/clean")

  -- C-x g selects the file at point; what the view does reaches the listing
  press("g")
  H.view():set_point((dired.name_range(listing, dired.line_of(listing, "changed"))))
  press("C-x g")
  H.ok(H.buf().vcs)
  has(current_line(), "modified   changed")
  press("s")
  expect(listing, { changed = " + " })
  H.keys("q")
  -- a saved file and a focus event
  require("cmd.files").visit(dir .. "/clean")
  H.type("z")
  press("C-x C-s")
  visit_dired(dir)
  idle()
  expect(listing, { clean = "  ~" })
  write(dir .. "/later", "l\n")
  press("g")
  git(dir, "add", "later")
  local ev = ffi.new("CubEvent")
  ev.kind, ev.button = core.EV.FOCUS, 1
  H.dispatch(ev)
  idle()
  expect(listing, { later = " + " })

  vars.set("dired_vcs_status", false)
  H.eq(#inline.items(listing, "vcs"), 0)
  vars.set("dired_vcs_status", true)
  idle()
  expect(listing, { later = " + " })
  H.eq(#inline.items(visit_dired(tmp .. "/home"), "vcs"), 0, "no column outside a repository")
  no_hook_errors("in Dired")

  -- whole groups are named by git: conflicts stay as they are
  local m = new_repo("whole")
  write(m .. "/f", "base\n")
  write(m .. "/g", "g\n")
  commit_all(m, "base")
  git(m, "checkout", "-q", "-b", "other")
  write(m .. "/f", "theirs\n")
  commit_all(m, "theirs")
  git(m, "checkout", "-q", "main")
  write(m .. "/f", "ours\n")
  commit_all(m, "ours")
  run({ "git", "merge", "other" }, m)
  write(m .. "/g", "changed\n")
  write(m .. "/with space", "u\n")
  write(m .. "/*", "u\n")
  open_status(m)
  goto_line("Untracked files")
  press("s")
  has(group("Staged changes"), "with space")
  has(group("Staged changes"), "*")
  has(group("Unstaged changes"), "modified   g")
  has(group("Conflicts"), "conflict   f")
  goto_line("Staged changes")
  press("u")
  has(group("Untracked files"), "with space")
  has(group("Conflicts"), "conflict   f")
  goto_line("Unstaged changes")
  press("s")
  has(git(m, "status", "--porcelain"), "M  g\n")
  has(git(m, "status", "--porcelain"), "UU f\n")
  has(group("Conflicts"), "conflict   f")
  visit_dired(m)
  idle()
  expect(H.buf(), { f = "  !", g = " + ", ["with space"] = "  ?" })
end

---------------------------------------------------------------------------
-- jj
---------------------------------------------------------------------------

if not have_jj then
  print("SKIP test_vcs (jj part): jj is not installed")
else
  local bare = tmp .. "/jj-remote.git"
  git(tmp, "init", "-q", "--bare", bare)
  local dir = tmp .. "/jjrepo"
  jj(tmp, "git", "init", "--colocate", dir)
  H.eq(vcs.detect(dir), "jj", "jj before .git")
  jj(dir, "git", "remote", "add", "origin", bare)
  write(dir .. "/f", "1\n")
  write(dir .. "/old name", "long enough\nto be seen\nas a rename\n")
  write(dir .. '/q"uo te ünï', "q\n")
  jj(dir, "commit", "-m", "first commit")
  jj(dir, "bookmark", "create", "main", "-r", "@-")
  jj(dir, "git", "push", "--bookmark", "main")

  write(dir .. "/f", "2\n")
  os.rename(dir .. "/old name", dir .. "/new\nname")
  write(dir .. '/q"uo te ünï', "r\n")
  write(dir .. "/added", "a\n")
  open_status(dir)
  has(head(), "@ ")
  has(head(), "(no description)")
  has(head(), "main first commit")
  local changes = group("Changes")
  has(changes, "modified   f")
  has(changes, "renamed    old name -> new\\nname")
  has(changes, "new file   added")
  has(changes, 'q"uo te ünï')
  goto_line("modified   f")
  press("tab")
  has(H.text(), "\n-1\n+2\n")
  goto_line('q"uo')
  press("tab")
  has(H.text(), "\n-q\n+r")
  press("s")
  has(head(), "chosen")
  press("u")
  lacks(head(), "chosen")

  -- focus does not snapshot, g does
  write(dir .. "/unseen", "u\n")
  local ev = ffi.new("CubEvent")
  ev.kind, ev.button = core.EV.FOCUS, 1
  H.dispatch(ev)
  idle()
  lacks(H.text(), "unseen")
  press("g")
  has(H.text(), "unseen")

  -- commit, with the description the working copy already has
  jj(dir, "describe", "-m", "a start")
  press("g")
  has(head(), "a start")
  press("c")
  H.eq(H.text(), "a start\n")
  has(buffer.get("*commit summary: jjrepo*"):text(), "new file   added")
  H.view():set_point(H.buf():len())
  H.keys("enter")
  H.type("second line")
  press("C-c C-c")
  H.ok(H.buf().vcs, "back in the status view: " .. tostring(H.echo()))
  H.eq(jj(dir, "log", "--no-graph", "-r", "@-", "-T", "description"), "a start\n\nsecond line\n")
  has(H.text(), "The working copy has no changes")
  has(head(), "a start")

  -- push of a tracked bookmark
  press("S-p")
  has(H.echo(), "Nothing to push")
  jj(dir, "bookmark", "set", "main", "-r", "@-")
  jj(dir, "bookmark", "create", "private", "-r", "@-")
  press("S-p")
  H.eq(H.echo(), "Pushed main to origin")
  has(git(bare, "log", "-1", "--format=%s", "main"), "a start")
  local branches = git(bare, "for-each-ref", "--format=%(refname:short)")
  H.eq(branches, "main\n", "an untracked bookmark stays")

  -- moved backwards: not pushed; deleted: not deleted on the remote
  local tip = git(bare, "rev-parse", "main")
  jj(dir, "bookmark", "set", "main", "-r", "@--", "--allow-backwards")
  press("S-p")
  has(H.echo(), "Not pushed")
  H.eq(git(bare, "rev-parse", "main"), tip)
  jj(dir, "bookmark", "delete", "main")
  press("S-p")
  H.eq(git(bare, "rev-parse", "main"), tip)

  -- fetch
  local other = tmp .. "/other"
  git(tmp, "clone", "-q", bare, other)
  write(other .. "/theirs", "t\n")
  commit_all(other, "theirs")
  git(other, "push", "-q")
  press("S-f")
  H.eq(H.echo(), "Fetched")
  has(jj(dir, "log", "--no-graph", "-r", "main@origin", "-T", "description"), "theirs")

  -- the working copy changes, or @ moves, while the message is written
  local r = tmp .. "/jjcheck"
  jj(tmp, "git", "init", r)
  write(r .. "/f", "f\n")
  jj(r, "describe", "-m", "other work")
  local other_id = jj(r, "log", "--no-graph", "-r", "@", "-T", "change_id")
  jj(r, "new", "root()")
  write(r .. "/mine", "m\n")
  local function description(rev) return jj(r, "log", "--no-graph", "-r", rev, "-T", "description") end
  open_status(r)
  press("c")
  H.type("my message")
  write(r .. "/late", "l\n")
  press("C-c C-c")
  has(H.echo(), "what would be committed has changed")
  has(buffer.get("*commit summary: jjcheck*"):text(), "new file   late")
  H.eq(H.text(), "my message")
  H.eq(description("@"), "")
  -- described by someone else: neither lost nor silently replaced
  jj(r, "describe", "-m", "their words")
  press("C-c C-c")
  has(H.echo(), "another description")
  H.eq(H.text(), "my message\ntheir words\n")
  H.eq(description("@"), "their words\n")
  -- @ is another change now: its description is safe too
  jj(r, "edit", other_id)
  press("C-c C-c")
  has(H.echo(), "another description")
  H.eq(description(other_id), "other work\n")
  has(H.text(), "other work")
  press("C-c C-c")
  H.eq(description(other_id), "my message\ntheir words\n\nother work\n")

  -- a conflict
  local c = tmp .. "/conflict"
  jj(tmp, "git", "init", c)
  write(c .. "/f", "base\n")
  jj(c, "commit", "-m", "base")
  write(c .. "/f", "one\n")
  jj(c, "commit", "-m", "one")
  jj(c, "new", "@--")
  write(c .. "/f", "two\n")
  jj(c, "commit", "-m", "two")
  jj(c, "new", "@-", 'description(substring:"one")')
  open_status(c)
  has(group("Conflicts"), "conflict   f")
  has(head(), "two")
  has(head(), "one")
  press("enter")
  H.eq(H.buf().path, c .. "/f")

  -- Dired in jj: changes and conflicts, and in a colocated repository what git ignores
  local function column(dir2)
    window.delete_others()
    local listing = assert(require("dired").open(dir2))
    window.set_buffer(window.current(), listing)
    idle()
    local out = {}
    for _, item in ipairs(require("inline").items(listing, "vcs")) do
      out[require("dired").entry_at(listing, item.pos).name] = item.text
    end
    return out
  end
  H.eq(column(c).f, "  !")
  write(dir .. "/.gitignore", "*.log\n")
  write(dir .. "/x.log", "l\n")
  write(dir .. "/fresh", "f\n")
  local got = column(dir)
  H.eq(got.fresh, "  ~")
  H.eq(got["x.log"], "  ·")
end

-- 5,000 changed files open without blocking
do
  local dir = new_repo("big")
  for i = 1, 1000 do write(dir .. "/file-" .. i, "x\n") end
  commit_all(dir, "many")
  for i = 1, 1000 do write(dir .. "/file-" .. i, "y\n") end
  window.delete_others()
  local probe = buffer.new("probe", { path = dir .. "/probe" })
  window.set_buffer(window.current(), probe)
  local worst, dispatch = 0, cub_dispatch
  local now = core.sys.now
  cub_dispatch = function(ev)
    local t = now()
    dispatch(ev)
    worst = math.max(worst, now() - t)
  end
  local start = now()
  H.keys("C-x g")
  idle()
  cub_dispatch = dispatch
  has(H.text(), "Unstaged changes (1000)")
  print(string.format("1000 changed files: %d ms in all, longest event %d ms", now() - start, worst))
  H.ok(worst < 200, "an event took " .. worst .. " ms")
  buffer.kill(probe)
end

-- 4,000 untracked files: only the first of a group are built, more on demand
do
  local dir = new_repo("huge")
  for i = 1, 4000 do write(string.format("%s/u%05d", dir, i), "") end
  window.delete_others()
  local probe = buffer.new("probe", { path = dir .. "/probe" })
  window.set_buffer(window.current(), probe)
  local worst, dispatch = 0, cub_dispatch
  cub_dispatch = function(ev)
    local t = os.clock()
    dispatch(ev)
    worst = math.max(worst, (os.clock() - t) * 1000)
  end
  local function timed(what, keys)
    worst = 0
    press(keys)
    print(string.format("4000 untracked, %s: longest event %.1f ms", what, worst))
    -- The budget is 8 ms; the margin is for a busy machine.
    H.ok(worst < 30, what .. " took " .. worst .. " ms in one event")
  end
  collectgarbage()
  timed("open", "C-x g")
  buffer.kill(probe)
  has(H.text(), "Untracked files (4000)")
  has(H.text(), "  3500 more (TAB lists them)")
  H.eq(H.buf():line_count(), 502)
  timed("read again", "g")
  goto_line("u00002")
  timed("unfold", "tab")
  timed("fold", "tab")
  goto_line(" more (TAB")
  local line = H.buf():byte_to_line(H.point())
  timed("more", "tab")
  has(H.text(), "  3000 more (TAB lists them)")
  H.eq(H.buf():byte_to_line(H.point()), line, "the cursor is on the first of the new files")
  has(current_line(), "u00501")
  -- the group title still stands for all of it
  goto_line("Untracked files")
  timed("stage the group", "s")
  has(H.text(), "Staged changes (4000)")
  goto_line("Staged changes")
  timed("unstage the group", "u")
  has(H.text(), "Untracked files (4000)")
  cub_dispatch = dispatch
  H.keys("q")
end

---------------------------------------------------------------------------
-- What goes wrong
---------------------------------------------------------------------------

local function yes() press("y") end
local function no() press("n") end
local function prompted(part) has(tostring(H.minibuffer()), part) end
local function message_buffer()
  H.ok(H.buf().vcs_commit, "no commit message: " .. tostring(H.echo()))
end

-- cub as the editor of a `git commit` elsewhere: git's variables do not lead it there
do
  local mine, other = new_repo("env_mine"), new_repo("env_other")
  write(mine .. "/f", "1\n")
  commit_all(mine, "one")
  write(mine .. "/f", "2\n")
  write(other .. "/g", "1\n")
  commit_all(other, "one")
  write(tmp .. "/env.lua", string.format([[
    local vcs, proc = require "vcs", require "proc"
    local repo = vcs.repo("git", %q)
    repo.backend.status(vcs.job(repo), false, function(model)
      for _, g in ipairs(model.groups) do
        for i = 1, #g.entries do print(g.name .. " " .. vcs.entry(g, i).path) end
      end
      repo.backend.stage_groups(vcs.job(repo), { unstaged = true, untracked = true }, {}, function(r) print("staged", r.code) end)
    end)
    proc.wait(nil, 20000)
  ]], mine))
  local out, code = run({ "env", "GIT_DIR=" .. other .. "/.git", "GIT_INDEX_FILE=" .. other .. "/.git/index",
    "GIT_WORK_TREE=" .. other, core.file.readlink("/proc/self/exe"), "--batch", tmp .. "/env.lua" })
  H.eq(code, 0, out)
  H.eq(out, "unstaged f\nstaged\t0\n", "status and stage in the asked repository")
  H.eq(git(mine, "status", "--porcelain"), "M  f\n", "staged there")
  H.eq(git(other, "status", "--porcelain"), "", "the other one is untouched")
end

-- conflict markers are not staged without asking
do
  local dir = new_repo("markers")
  write(dir .. "/f", "base\n")
  commit_all(dir, "base")
  git(dir, "checkout", "-q", "-b", "other")
  write(dir .. "/f", "theirs\n")
  commit_all(dir, "The picked message")
  git(dir, "checkout", "-q", "main")
  write(dir .. "/f", "ours\n")
  commit_all(dir, "ours")
  run({ "git", "cherry-pick", "other" }, dir)
  open_status(dir)
  has(head(), "(cherry-picking)")
  goto_line("conflict   f")
  press("s")
  prompted("Conflict markers left in f")
  no()
  has(group("Conflicts"), "conflict   f")
  goto_line("conflict   f")
  press("s")
  yes()
  lacks(H.text(), "Conflicts")
  -- the message of a cherry-pick is offered like that of a merge
  write(dir .. "/f", "both\n")
  press("g")
  press("S-s")
  press("c")
  message_buffer()
  H.eq(H.text(), "The picked message\n")
  press("C-c C-c")
  H.eq(git(dir, "log", "-1", "--format=%s"), "The picked message\n")
  press("g")
  lacks(head(), "cherry-picking")
  git(dir, "checkout", "-q", "-b", "third", "HEAD~1")
  write(dir .. "/f", "third\n")
  commit_all(dir, "third")
  local tree = tmp .. "/markers_tree"
  git(dir, "worktree", "add", "-q", "--detach", tree, "third")
  run({ "git", "rebase", "main" }, tree)
  open_status(tree)
  has(head(), "(rebasing)")
end

-- unsaved buffers: saved first, or knowingly not
do
  local dir = new_repo("unsaved")
  write(dir .. "/f", "1\n")
  write(dir .. "/g", "1\n")
  write(dir .. "/.gitignore", "ignored\n")
  write(dir .. "/ignored", "1\n")
  commit_all(dir, "one")
  write(dir .. "/f", "2\n")
  local f = require("cmd.files").visit(dir .. "/f")
  local ignored = require("cmd.files").visit(dir .. "/ignored")
  local edit = require "edit"
  edit.insert(f, 0, "typed\n")
  edit.insert(ignored, 0, "x")
  open_status(dir)
  goto_line("modified   f")
  press("s")
  prompted("Unsaved changes in f. Save first?")
  press("C-g")
  H.eq(git(dir, "show", ":f"), "1\n", "C-g: nothing is staged")
  press("s")
  prompted("Unsaved changes in f. Save first?")
  no()
  H.eq(git(dir, "show", ":f"), "2\n", "no: what is on disk")
  H.ok(f:is_dirty())
  edit.insert(f, 0, "more\n")
  write(dir .. "/g", "2\n")
  press("g")
  press("S-s")
  prompted("Unsaved changes in f.")
  yes()
  H.eq(git(dir, "show", ":f"), "more\ntyped\n2\n", "yes: what was typed")
  H.eq(git(dir, "show", ":g"), "2\n")
  -- with something staged, c commits just that
  edit.insert(f, 0, "later\n")
  press("c")
  message_buffer()
  press("C-c C-k")
  git(dir, "commit", "-q", "-m", "two")
  open_status(dir)
  press("c")
  prompted("Unsaved changes in f.")
  yes()
  prompted("Nothing staged. Commit all")
  yes()
  message_buffer()
  has(tostring(buffer.get("*commit summary: unsaved*"):text()), "modified   f")
  press("C-c C-k")
  buffer.kill(f)
  edit.delete(ignored, 0, 1)
  ignored.saved_gen = ignored.gen
  buffer.kill(ignored)
end

-- files added with git add -N, links, diff.context = 0
do
  local dir = new_repo("parts")
  local lines = {}
  for i = 1, 20 do lines[i] = "line " .. i end
  write(dir .. "/f", table.concat(lines, "\n") .. "\n")
  run({ "ln", "-s", "one", dir .. "/link" })
  commit_all(dir, "one")
  write(dir .. "/new", "x\ny\n")
  write(dir .. "/empty", "")
  git(dir, "add", "-N", "new")
  git(dir, "add", "empty")
  git(dir, "commit", "-q", "-m", "empty", "--", "empty")
  open_status(dir)
  press("c")
  prompted("Nothing staged. Commit all")
  yes()
  message_buffer()
  H.type("all")
  H.keys("C-c C-c")
  idle()
  H.eq(git(dir, "show", "HEAD:new"), "x\ny\n", "a file added with -N is part of all")
  write(dir .. "/new2", "x\ny\n")
  git(dir, "add", "-N", "new2")
  open_status(dir)
  goto_line("new file   new2")
  press("tab")
  goto_line("+x")
  H.keys("C-space")
  H.keys("down")
  press("s")
  H.eq(git(dir, "show", ":new2"), "x\n", "one line of a file added with -N")

  run({ "ln", "-sfn", "two", dir .. "/link" })
  press("g")
  goto_line("modified   link")
  press("tab")
  goto_line("+two")
  press("s")
  H.eq(git(dir, "show", ":link"), "two", "a link is staged from its diff")
  goto_line("modified   link")
  press("tab")
  goto_line("+two")
  press("u")
  H.eq(git(dir, "show", ":link"), "one", "and unstaged")

  git(dir, "config", "diff.context", "0")
  lines[5], lines[15] = "FIVE", "FIFTEEN"
  write(dir .. "/f", table.concat(lines, "\n") .. "\n")
  press("g")
  goto_line("modified   f")
  press("tab")
  goto_line("+FIVE")
  press("s")
  local staged = git(dir, "show", ":f")
  has(staged, "FIVE")
  lacks(staged, "FIFTEEN")
end

-- a diff too large to read whole
do
  local dir = new_repo("large")
  write(dir .. "/x", "1\n")
  commit_all(dir, "one")
  write(dir .. "/short.log", ("a line of a log\n"):rep(1000000))
  write(dir .. "/one_line.js", ("x"):rep(6 * 1024 * 1024))
  write(dir .. "/wide.txt", "start\n" .. ((("y"):rep(1024 * 1024) .. "\n"):rep(6)))
  local got = {}
  local repo = vcs.repo("git", dir)
  local job = vcs.job(repo)
  for _, name in ipairs { "short.log", "one_line.js", "wide.txt", "x" } do
    repo.backend.diff(job, name == "x" and "unstaged" or "untracked", { path = name }, function(text, message, cut)
      got[name] = { text = text, cut = cut, parsed = require("vcs.patch").parse(text, 5000, cut) }
    end)
  end
  idle()
  for _, name in ipairs { "short.log", "one_line.js", "wide.txt" } do
    H.ok(got[name].cut and #got[name].text <= vcs.DIFF_BYTES, name .. " is cut")
    has(got[name].parsed.lines[#got[name].parsed.lines].text, "(diff cut")
    H.ok(got[name].parsed.truncated)
    for _, h in ipairs(got[name].parsed.hunks) do H.eq(h.complete, false) end
  end
  H.eq(got.x.cut, false, "stopping one leaves the others of the job alone")
end

-- a file called "-", the reason of a refused push, stashes, "Binary files" as text, SHA-256
do
  local dir = new_repo("rest")
  write(dir .. "/README", "x\n")
  commit_all(dir, "one")
  write(dir .. "/-", "dash\n")
  open_status(dir)
  goto_line("untracked  -")
  press("tab")
  has(H.text(), "+dash")
  os.remove(dir .. "/-")

  git(tmp, "init", "-q", "--bare", tmp .. "/rest.git")
  git(dir, "remote", "add", "origin", tmp .. "/rest.git")
  git(dir, "push", "-q", "-u", "origin", "main")
  git(tmp, "clone", "-q", tmp .. "/rest.git", tmp .. "/rest_clone")
  write(tmp .. "/rest_clone/other", "1\n")
  commit_all(tmp .. "/rest_clone", "theirs")
  git(tmp .. "/rest_clone", "push", "-q")
  write(dir .. "/README", "x\nBinary files differ\n")
  commit_all(dir, "two")
  open_status(dir)
  press("S-p")
  has(H.echo(), "git push failed: ! [rejected]")
  open_status(dir)
  press("S-f")
  has(H.echo(), "git pull failed: fatal: Not possible to fast-forward")

  write(dir .. "/README", "stashed\n")
  git(dir, "stash")
  local repo, subjects = vcs.repo("git", dir), {}
  repo.backend.history(vcs.job(repo), {}, function(c) subjects[#subjects + 1] = c.subject end, function() end)
  local detail
  repo.backend.commit_detail(vcs.job(repo), "HEAD", function(d) detail = d end)
  idle()
  table.sort(subjects)
  H.eq(table.concat(subjects, " "), "one theirs two")
  H.eq(detail.files[1].binary, nil, "text that mentions binary files")

  local sha = tmp .. "/sha256"
  git(tmp, "init", "-q", "--object-format=sha256", sha)
  write(sha .. "/f", "1\n2\n")
  commit_all(sha, "one")
  local marks = {}
  repo = vcs.repo("git", sha)
  repo.backend.blame(vcs.job(repo), "f", "1\nnew\n2\n", nil, {
    group = function(first, count, meta) for i = first, first + count - 1 do marks[i + 1] = meta.uncommitted and "-" or meta.author end end,
    done = function(done_ok, message) H.ok(done_ok, message) end,
  })
  idle()
  H.eq(table.concat(marks, " "), "Test - Test")
end

if have_jj then
  local function jj_repo(name)
    local dir = tmp .. "/" .. name
    jj(tmp, "git", "init", "--no-colocate", dir)
    return dir
  end
  local function finish(message)
    message_buffer()
    if message then H.type(message) end
    H.keys("C-c C-c")
    idle()
  end

  -- a file above jj's size limit is listed, and the commit says that it is missing
  do
    local dir = jj_repo("jj_large")
    write(dir .. "/small", "1\n")
    write(dir .. "/too large.c", ("x"):rep(2 * 1024 * 1024))
    open_status(dir)
    has(group("Left out by jj, too large"), "too large  too large.c")
    lacks(group("Changes"), "too large.c")
    goto_line("too large  too")
    press("s")
    has(H.echo(), "snapshot.max-new-file-size")
    press("tab")
    has(H.text(), "jj config set --repo")
    vcs.invalidate(H.buf().vcs.repo, false) -- a read without a snapshot has no warning
    idle()
    has(group("Left out by jj, too large"), "too large.c")
    press("c")
    has(buffer.get("*commit summary: jj_large*"):text(), "NOT committed, too large for jj: too large.c")
    finish("small one")
    has(H.echo(), "Working copy")
    os.remove(dir .. "/too large.c")
    press("g")
    lacks(H.text(), "Left out")
  end

  -- a working copy with two parents: change marks, blame, chosen lines
  do
    local dir = jj_repo("jj_merged")
    write(dir .. "/f", "1\n2\n3\n4\n5\n6\n7\n8\n")
    write(dir .. "/same", "same\n")
    jj(dir, "commit", "-m", "base")
    write(dir .. "/f", "left\n2\n3\n4\n5\n6\n7\n8\n")
    write(dir .. "/l", "l\nl\n")
    jj(dir, "commit", "-m", "left")
    jj(dir, "new", 'description(substring:"base")')
    write(dir .. "/f", "1\n2\n3\n4\n5\n6\n7\nright\n")
    jj(dir, "commit", "-m", "right")
    jj(dir, "new", 'description(substring:"left")', 'description(substring:"right")')
    write(dir .. "/f", "left\n2\n3\nmine\n4\n5\n6\n7\nright\nalso mine\n")
    write(dir .. "/new", "n\n")
    os.remove(dir .. "/l")
    jj(dir, "status")
    local repo, base = vcs.repo("jj", dir), {}
    for _, name in ipairs { "f", "same", "new", "l", "nowhere" } do
      repo.backend.base(vcs.job(repo), name, function(text, message) base[name] = text or message or "none" end)
    end
    local marks = {}
    repo.backend.blame(vcs.job(repo), "f", "left\n2\n3\nmine\n4\n5\n6\n7\nright\nalso mine\nunsaved\n", nil, {
      group = function(first, count, meta) for i = first, first + count - 1 do marks[i + 1] = meta.uncommitted and "-" or "x" end end,
      done = function(done_ok, message) H.ok(done_ok, message) end,
    })
    idle()
    H.eq(base.f, "left\n2\n3\n4\n5\n6\n7\nright\n", "the merged text")
    H.eq(base.same, "same\n", "a file @ leaves alone")
    H.eq(base.new, "", "a file @ adds")
    H.eq(base.l, "l\nl\n", "a file @ deletes")
    H.eq(base.nowhere, "none")
    H.eq(table.concat(marks), "xxx-xxxxx--")
    open_status(dir)
    goto_line("modified   f")
    press("tab")
    goto_line("+mine")
    H.keys("C-space")
    H.keys("down")
    press("s")
    press("c")
    finish("only one line")
    H.eq(jj(dir, "file", "show", "-r", "@-", "f"), "left\n2\n3\nmine\n4\n5\n6\n7\nright\n")
    H.eq(read(dir .. "/f"), "left\n2\n3\nmine\n4\n5\n6\n7\nright\nalso mine\n", "the file keeps the rest")
    -- a merge is shown against its first parent, and so counted
    jj(dir, "new", 'description(substring:"left")', 'description(substring:"right")', "-m", "a merge")
    local id = jj(dir, "log", "--no-graph", "-r", "@", "-T", "commit_id")
    local detail
    repo.backend.commit_detail(vcs.job(repo), id, function(d) detail = d end)
    idle()
    H.ok(#detail.files > 0)
    for _, f in ipairs(detail.files) do H.ok(f.added + f.removed > 0, f.path .. " has no counts") end
  end

  -- bookmark names that jj quotes
  do
    local dir = jj_repo("jj_names")
    write(dir .. "/f", "1\n")
    jj(dir, "commit", "-m", "one")
    local repo = vcs.repo("jj", dir)
    local names = { "plain", "fix#12", "it's", "wip(1)", "feat/x+y", "#123-login", "my feature", "-dash", 'a"b\\c', "v1.0", "ünï" }
    for _, name in ipairs(names) do
      repo.backend.create_branch(vcs.job(repo), name, function(r) H.eq(r.code, 0, name .. ": " .. r.err) end)
      idle()
    end
    local list
    repo.backend.branches(vcs.job(repo), function(l, message) list = l or error(message) end)
    idle()
    local got = {}
    for _, b in ipairs(list) do got[b.name] = b end
    for _, name in ipairs(names) do
      H.ok(got[name], name .. " is listed by its name")
      local shown = 0
      repo.backend.history(vcs.job(repo), { rev = got[name].ref, limit = 1 }, function() shown = shown + 1 end,
        function(message) H.eq(message, nil) end)
      repo.backend.switch(vcs.job(repo), got[name], function(r) H.eq(r.code, 0, name .. ": " .. tostring(r.err)) end)
      idle()
      H.eq(shown, 1, "preview of " .. name)
    end
  end

  -- a change with two versions; a commit cancelled halfway
  do
    local dir = jj_repo("jj_twice")
    write(dir .. "/f", "1\n")
    jj(dir, "describe", "-m", "a")
    local op = jj(dir, "op", "log", "--no-graph", "-n1", "-T", "id.short()"):match("%x+")
    jj(dir, "describe", "-m", "b")
    jj(dir, "--at-op", op, "describe", "-m", "c")
    open_status(dir)
    press("c")
    finish()
    has(H.echo(), "Working copy")
    H.eq(jj(dir, "log", "--no-graph", "-r", "@", "-T", "description"), "", "a new change on top")
    H.ok(jj(dir, "log", "--no-graph", "-r", "@-", "-T", "description"):find("^[bc]\n$"))

    write(dir .. "/f", "2\n")
    open_status(dir)
    press("c")
    message_buffer()
    H.type("half")
    local log = vcs.on_log
    vcs.on_log = function(repo, argv, r)
      if argv[4] == "describe" then vcs.cancel(repo) end
      return log(repo, argv, r)
    end
    H.keys("C-c C-c")
    idle()
    vcs.on_log = log
    message_buffer()
    H.keys("C-c C-c") -- the description is this message already
    idle()
    has(H.echo(), "Check the summary")
    H.eq(H.text(), "half", "the message is not doubled")
    H.keys("C-c C-c")
    idle()
    H.eq(jj(dir, "log", "--no-graph", "-r", "@-", "-T", "description"), "half\n")
  end
end

no_hook_errors("in all of it")
local out, code = run({ "rm", "-rf", tmp })
H.ok(code == 0, out)
print("test_vcs OK")
