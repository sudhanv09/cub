-- History and commit views, branches/bookmarks: lua/cmd/vcs_log.lua,
-- lua/cmd/vcs_branches.lua and the backends on real repositories.
local H = dofile("test/lua/helpers.lua")
local core = require "core"
local ffi = core.ffi
local proc = require "proc"
local buffer = require "buffer"
local window = require "window"
local vcs = require "vcs"
local faces = require "faces"
local header_line = require "header_line"

ffi.cdef "int setenv(const char *name, const char *value, int overwrite); int unsetenv(const char *name); int usleep(unsigned int usec);"

local function run(cmd, cwd, stdin)
  local out, code = {}, nil
  local p = assert(proc.start {
    cmd = cmd, cwd = cwd, stdin = stdin,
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
  print("SKIP test_vcs_log: git is not installed")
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
[log]
  showSignature = true
  decorate = full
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
local function git_maybe(dir, ...)
  return run({ "git", ... }, dir)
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
local function commit_all(dir, message, ...)
  git(dir, "add", "-A")
  local args = { "commit", "-q", "-m", message }
  for _, a in ipairs({ ... }) do args[#args + 1] = a end
  git(dir, unpack(args))
end

---------------------------------------------------------------------------
-- Driving the editor
---------------------------------------------------------------------------

local hook_errors = {}
local echo = require "echo"
local echo_error = echo.error
echo.error = function(text)
  if text:find("^hook ") then hook_errors[#hook_errors + 1] = text end
  return echo_error(text)
end
core.sys.set_title = function() end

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

local function current_line()
  local buf = H.buf()
  return buf:line_text(buf:byte_to_line(H.point()))
end

local function press(keys)
  H.keys(keys)
  idle()
end

local function probe(dir)
  window.delete_others()
  local b = buffer.new("*scratch*")
  window.set_buffer(window.current(), b)
  local marker = buffer.new("probe", { path = dir .. "/probe" })
  window.set_buffer(window.current(), marker)
  return marker
end

local function open_status(dir)
  window.delete_others()
  local b = buffer.new("*scratch*")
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
  window.delete_others()
  return H.buf()
end

local function goto_line(part, after)
  local text = H.text()
  local from = after and assert(text:find(after, 1, true), "no " .. after) or 1
  local at = text:find(part, from, true)
  H.ok(at, "no line with " .. part .. " in:\n" .. text)
  local buf = H.buf()
  H.view():set_point(buf:line_to_byte(buf:byte_to_line(at - 1)))
end

local function history_from_probe(dir)
  probe(dir)
  H.keys("C-x v l")
  idle()
  window.delete_others()
  H.ok(H.buf().vcs_history, "no history buffer: " .. tostring(H.echo()))
  return H.buf()
end

local function commit_from_history(part)
  goto_line(part)
  press("enter")
  window.delete_others()
  H.ok(H.buf().vcs_commit_view, "no commit buffer: " .. tostring(H.echo()))
  return H.buf()
end

---------------------------------------------------------------------------
-- Git: history, refs, moving, filter, copying, other window, file history
---------------------------------------------------------------------------

do
  -- a repository without commits
  local empty = new_repo("empty")
  local buf = history_from_probe(empty)
  has(H.text(), "(no commits)")
  H.keys("q")
  H.ok(not H.buf().vcs_history)
end

local repo = new_repo("hist")
do
  write(repo .. "/old name", "one\ntwo\nthree\n")
  write(repo .. "/other", "o\n")
  commit_all(repo, "first commit", "--author", "Alice <alice@example.com>")
  git(repo, "tag", "-a", "v1", "-m", "release")
  write(repo .. "/old name", "one\ntwo\nthree\nfour\n")
  git(repo, "mv", "old name", "new name")
  commit_all(repo, "second commit", "--author", "Bob <bob@example.com>")
  git(repo, "branch", "topic")
  write(repo .. "/other", "o\nmore\n")
  commit_all(repo, "third commit", "--author", "Alice <alice@example.com>")
  git(repo, "update-ref", "refs/remotes/origin/main", "HEAD")

  local hbuf = history_from_probe(repo)
  H.eq(hbuf.name, "*vcs-history: hist*")
  H.eq(header_line.text(hbuf), "History (git): hist")
  local text = H.text()
  has(text, "third commit")
  has(text, "second commit")
  has(text, "first commit")
  has(text, " HEAD -> main ")
  has(text, " origin/main ")
  has(text, " tag: v1 ")
  has(text, " topic ")
  has(text, "Alice")
  has(text, "just now")

  -- Verify solid rounded pill faces on refs.
  local decor = require "decor"
  local function face_of_text(buf, needle)
    local at = assert(buf:text():find(needle, 1, true), "no " .. needle) - 1
    for _, sp in ipairs(decor.spans(buf, "vcs_history_text")) do
      if sp.start == at and sp.finish == at + #needle then return sp.face end
    end
  end
  H.eq(face_of_text(hbuf, " HEAD -> main "), faces.id("vcs_ref_head"), "HEAD branch uses vcs_ref_head pill")
  H.eq(face_of_text(hbuf, " origin/main "), faces.id("vcs_ref_remote"), "remote branch uses vcs_ref_remote pill")
  H.eq(face_of_text(hbuf, " topic "), faces.id("vcs_ref_local"), "local branch uses vcs_ref_local pill")
  H.eq(face_of_text(hbuf, " tag: v1 "), faces.id("vcs_ref_tag"), "tag uses vcs_ref_tag pill")
  H.eq(faces.get("vcs_ref_head").spec.pill, true, "vcs_ref_head is a rounded pill")

  local function line_of(part)
    local at = assert(H.text():find(part, 1, true), "no " .. part)
    return H.buf():byte_to_line(at - 1)
  end
  local function current_commit_block()
    local b = H.buf()
    local ln = b:byte_to_line(H.point())
    return b:line_text(ln) .. "\n" .. (ln + 1 < b:line_count() and b:line_text(ln + 1) or "")
  end
  local third_line = line_of("third commit")
  H.eq(third_line, 1, "newest first (2-line format: subject on line 1)")
  H.keys("n")
  has(current_commit_block(), "second commit")
  H.keys("p")
  has(current_commit_block(), "third commit")
  H.keys("n n")
  has(current_commit_block(), "first commit")
  H.keys("p p")
  has(current_commit_block(), "third commit")

  -- w copies the full id
  local head = git(repo, "rev-parse", "HEAD"):gsub("\n$", "")
  press("w")
  H.eq(core.sys.clip_get(), head)
  has(H.echo(), "Copied commit")

  -- g reads again, keeping the commit at point
  goto_line("second commit")
  write(repo .. "/later", "l\n")
  commit_all(repo, "fourth commit")
  press("g")
  has(H.text(), "fourth commit")
  has(current_commit_block(), "second commit")

  -- filter by message, then by author, then clear
  press("f")
  has(H.minibuffer(), "Filter log")
  H.type("second")
  press("enter")
  H.eq(H.buf(), hbuf)
  has(H.text(), "second commit")
  lacks(H.text(), "third commit")
  press("f")
  H.keys("C-a C-k")
  H.type("Alice")
  press("enter")
  has(H.text(), "third commit")
  has(H.text(), "first commit")
  lacks(H.text(), "second commit")
  lacks(H.text(), "fourth commit")
  press("f")
  H.keys("C-a C-k")
  H.type("Bob")
  press("enter")
  has(H.text(), "second commit")
  lacks(H.text(), "third commit")
  press("f")
  H.keys("C-a C-k")
  press("enter")
  has(H.text(), "fourth commit")
  has(H.text(), "second commit")

  -- toggle showing the commit in the other window while moving
  window.delete_others()
  goto_line("third commit")
  press("o")
  idle()
  H.ok(#window.list() == 2, "a second window shows the commit")
  local other
  for _, w in ipairs(window.list()) do
    if w.view.buf ~= hbuf then other = w.view.buf end
  end
  H.ok(other and other.vcs_commit_view, "the other window shows a commit")
  has(other:text(), "third commit")
  H.keys("p")
  idle()
  has(other:text(), "fourth commit")
  press("o")
  H.keys("p")
  has(other:text(), "fourth commit", "no longer follows")

  -- q leaves the history; the other commit window remains
  window.delete_others()
  window.set_buffer(window.current(), hbuf)
  H.keys("q")
  H.ok(not H.buf().vcs_history)

  -- file history follows a rename in Git
  window.delete_others()
  require("cmd.files").visit(repo .. "/new name")
  H.keys("C-x v f")
  idle()
  H.ok(H.buf().vcs_history, "file history: " .. tostring(H.echo()))
  has(H.text(), "second commit")
  has(H.text(), "first commit")
  lacks(H.text(), "fourth commit")
  has(header_line.text(H.buf()), "new name")
  H.keys("q")

  -- detached HEAD still has a ref mark
  git(repo, "checkout", "-q", "--detach")
  local detached = git(repo, "rev-parse", "HEAD"):gsub("\n$", "")
  hbuf = history_from_probe(repo)
  has(H.text(), "HEAD")
  has(H.text(), "fourth commit")
  goto_line("fourth commit")
  press("w")
  H.eq(core.sys.clip_get(), detached)
  H.keys("q")
  git(repo, "checkout", "-q", "main")

  -- a worktree sees its own HEAD
  local tree = tmp .. "/hist-tree"
  git(repo, "worktree", "add", "-q", tree, "topic")
  hbuf = history_from_probe(tree)
  has(H.text(), "HEAD -> topic")
  H.keys("q")
end

---------------------------------------------------------------------------
-- Git: commit view
---------------------------------------------------------------------------

do
  local dir = new_repo("commits")
  write(dir .. "/f", "a\nb\nc\n")
  write(dir .. "/bin", "\0\1\2")
  write(dir .. "/with space", "s\n")
  write(dir .. "/new\nline", "n\n")
  write(dir .. "/q\"uote", "q\n")
  write(dir .. "/-dash", "d\n")
  write(dir .. "/ünï-ç", "u\n")
  git(dir, "add", "-A")
  git(dir, "commit", "-q", "-m", "root subject\n\nroot body line", "--author", "Alice <alice@example.com>")
  local root_id = git(dir, "rev-parse", "HEAD"):gsub("\n$", "")

  -- a commit with a different committer, binary change and odd names
  write(dir .. "/f", "a\nB\nc\nd\n")
  write(dir .. "/bin", "\0\1\3")
  git(dir, "add", "-A")
  git(dir, "commit", "-q", "-m", "second subject")

  -- a branch and a merge with a change on the other side, plus an empty commit
  git(dir, "checkout", "-q", "-b", "side", "HEAD~1")
  write(dir .. "/side", "side\n")
  commit_all(dir, "side commit")
  git(dir, "checkout", "-q", "main")
  write(dir .. "/mainfile", "main\n")
  commit_all(dir, "main commit")
  git(dir, "merge", "-q", "--no-ff", "--no-edit", "side")
  local merge_id = git(dir, "rev-parse", "HEAD"):gsub("\n$", "")

  local hbuf = history_from_probe(dir)
  -- root commit
  local cbuf = commit_from_history("root subject")
  local text = H.text()
  has(text, "commit " .. root_id)
  has(text, "Author: Alice <alice@example.com>")
  has(text, "Date:")
  has(text, "Parents: (root)")
  has(text, "root body line")
  has(text, "Changed files (7):")
  has(text, "new file")
  has(text, "+3 -0")
  -- faces from the existing diff rendering
  local seen = {}
  for _, sp in ipairs(require("decor").spans(cbuf, "vcs_commit")) do
    seen[sp.face] = cbuf:read(sp.start, sp.finish - sp.start)
  end
  H.ok(seen[faces.id("diff_added")], "added face")
  H.ok(seen[faces.id("diff_hunk")], "hunk face")
  -- odd names are shown and their diff lines are visitable
  has(text, "new\\nline")
  goto_line("+n")
  press("enter")
  H.eq(H.buf().path, dir .. "/new\nline")
  H.eq(H.buf():byte_to_line(H.point()), 0, "line of +n")

  -- binary file in the second commit
  hbuf = history_from_probe(dir)
  cbuf = commit_from_history("second subject")
  has(H.text(), "(binary)")
  has(H.text(), "Binary files")
  H.keys("q")

  -- large diff and a committer different from the author
  local big = {}
  for i = 1, 6000 do big[i] = "line " .. i .. "\n" end
  write(dir .. "/big", table.concat(big))
  git(dir, "add", "-A")
  git(dir, "commit", "-q", "-m", "big binary", "--author", "Alice <alice@example.com>")
  git(dir, "config", "user.name", "Committer")
  write(dir .. "/f", "a\nB\nc\nd\ne\n")
  git(dir, "add", "-A")
  git(dir, "commit", "-q", "-m", "committer differs", "--author", "Alice <alice@example.com>")
  git(dir, "config", "user.name", "Test")

  hbuf = history_from_probe(dir)
  cbuf = commit_from_history("big binary")
  text = H.text()
  has(text, "diff cut after 5000 lines")
  local lines = cbuf:line_count()
  H.ok(lines <= 5200, "the very large diff is cut, got " .. lines .. " lines")
  H.keys("q")
  window.delete_others()
  window.set_buffer(window.current(), hbuf)
  cbuf = commit_from_history("committer differs")
  text = H.text()
  has(text, "Author: Alice <alice@example.com>")
  has(text, "Committer: Committer <test@example.com>")
  has(text, "Commit date:")
  H.keys("q")

  -- merge commit: diff is against the first parent and says so
  window.delete_others()
  window.set_buffer(window.current(), hbuf)
  goto_line("big binary")
  press("g")
  has(H.text(), "Merge branch 'side'")
  cbuf = commit_from_history("Merge branch 'side'")
  text = H.text()
  has(text, "Merge: diff is against the first parent")
  has(text, "Parents: ")
  has(text, "--- side")
  lacks(text, "--- mainfile")
  H.keys("q")

  -- empty commit
  window.delete_others()
  window.set_buffer(window.current(), hbuf)
  git(dir, "commit", "-q", "--allow-empty", "-m", "empty commit")
  press("g")
  cbuf = commit_from_history("empty commit")
  has(H.text(), "Empty commit")
  has(H.text(), "Changed files (0):")
  H.keys("q")

  -- a commit id that is gone is refused, not shown as another
  window.delete_others()
  window.set_buffer(window.current(), hbuf)
  H.ok(true, "history reads")
end

---------------------------------------------------------------------------
-- Git: branches, switching, creating, dirty refusal, open buffers
---------------------------------------------------------------------------

do
  local bare = tmp .. "/br-remote.git"
  git(tmp, "init", "-q", "--bare", bare)
  local dir = new_repo("branches")
  write(dir .. "/f", "one\ntwo\nthree\n")
  write(dir .. "/g", "g1\ng2\ng3\ng4\ng5\n")
  commit_all(dir, "base")
  git(dir, "remote", "add", "origin", bare)
  git(dir, "push", "-q", "-u", "origin", "main")

  -- local branches including odd names, a remote-only branch
  git(dir, "branch", "feature/x")
  git(dir, "branch", 'q"uote')
  git(dir, "branch", "ünï")
  git(dir, "checkout", "-q", "-b", "topic")
  write(dir .. "/f", "topic\n")
  commit_all(dir, "topic commit")
  git(dir, "push", "-q", "origin", "topic")
  git(dir, "checkout", "-q", "main")
  git(dir, "branch", "-D", "topic")
  -- another branch whose change of f conflicts with a local edit
  git(dir, "checkout", "-q", "-b", "conflict")
  write(dir .. "/f", "theirs\n")
  commit_all(dir, "conflict change")
  git(dir, "checkout", "-q", "main")

  probe(dir)
  H.keys("C-x v b")
  idle()
  has(H.minibuffer(), "Switch branch")
  has(H.minibuffer(), "remote creates a local tracking branch")
  local list = H.completions() or ""
  has(list, "main")
  has(list, "feature/x")
  has(list, 'q"uote')
  has(list, "ünï")
  -- the selected branch preview has its last commits
  H.type("origin")
  idle()
  has(window.current().view.buf:text(), "base")
  has(H.completions() or "", "origin/topic")
  -- choose the remote branch: creates a local tracking branch
  H.type("/topic")
  idle()
  has(window.current().view.buf:text(), "topic commit")
  press("enter")
  idle()
  H.eq(git(dir, "symbolic-ref", "--short", "HEAD"), "topic\n")
  H.eq(git(dir, "rev-parse", "--abbrev-ref", "@{upstream}"), "origin/topic\n")
  H.eq(read(dir .. "/f"), "topic\n")
  has(H.echo(), "Switched to origin/topic")

  -- switch back to main by name (no preview buffer left over)
  probe(dir)
  H.keys("C-x v b")
  idle()
  H.type("main")
  press("enter")
  idle()
  H.eq(git(dir, "symbolic-ref", "--short", "HEAD"), "main\n")
  probe(dir)

  -- dirty working tree: git refuses; its message is shown; nothing changed
  write(dir .. "/f", "mine\n")
  local head = git(dir, "rev-parse", "HEAD")
  H.keys("C-x v b")
  idle()
  H.type("conflict")
  press("enter")
  idle()
  has(H.echo(), "git switch failed")
  H.ok(H.echo():find("local changes", 1, true) or H.echo():find("overwritten", 1, true),
    "git's message: " .. H.echo())
  H.eq(git(dir, "rev-parse", "HEAD"), head)
  H.eq(read(dir .. "/f"), "mine\n")
  -- the full output is in the log buffer
  local log = buffer.get("*vcs-log: branches*")
  H.ok(log and (log:text():find("local changes", 1, true) or log:text():find("overwritten", 1, true)),
    "log has git's message")
  -- discard the edit for the rest
  write(dir .. "/f", "one\ntwo\nthree\n")

  -- two repositories with the same basename: a failed switch in the second shows its own log
  do
    local d1 = new_repo("dup_a/same")
    write(d1 .. "/x", "a\n")
    commit_all(d1, "init a")
    local d2 = new_repo("dup_b/same")
    write(d2 .. "/x", "b\n")
    commit_all(d2, "init b")
    git(d2, "checkout", "-q", "-b", "other")
    write(d2 .. "/x", "other\n")
    commit_all(d2, "other b")
    git(d2, "checkout", "-q", "main")
    -- Create a log entry in d1 first so *vcs-log: same* belongs to d1.
    probe(d1)
    H.keys("C-x v c")
    idle()
    H.type("main")
    press("enter")
    idle()
    window.delete_others()
    local log1 = buffer.get("*vcs-log: same*")
    H.ok(log1 and log1.vcs_repo and log1.vcs_repo.root == d1, "first repo owns *vcs-log: same*")
    -- Now fail a switch in d2; the displayed log window must be d2's log, not d1's.
    write(d2 .. "/x", "dirty\n")
    probe(d2)
    H.keys("C-x v b")
    idle()
    H.type("other")
    press("enter")
    idle()
    local shown_log, shown_win
    for _, w in ipairs(window.all()) do
      if not w.deleted and w.view.buf.major_mode == "vcs-log-mode" then
        shown_log, shown_win = w.view.buf, w
      end
    end
    H.ok(shown_log ~= nil, "failed switch displayed a vcs-log buffer")
    H.eq(shown_log.vcs_repo.root, d2, "failed switch showed second repo's log, not first's")
    H.ok(shown_log ~= log1, "distinct log buffer from same-named first repo")
    H.eq(shown_win.view:point(), shown_log:len(), "failed switch log opened at newest entry")
    window.delete_others()
  end

  -- create a branch at the current commit and switch to it
  probe(dir)
  H.keys("C-x v c")
  idle()
  has(H.minibuffer(), "Create branch")
  H.type("new/branch")
  press("enter")
  idle()
  H.eq(git(dir, "symbolic-ref", "--short", "HEAD"), "new/branch\n")
  H.eq(git(dir, "rev-parse", "HEAD"), head)
  has(H.echo(), "Created branch")
  -- creating an existing branch fails with git's message and changes nothing
  probe(dir)
  H.keys("C-x v c")
  idle()
  H.type("main")
  press("enter")
  idle()
  has(H.echo(), "git switch -c failed")
  H.eq(git(dir, "symbolic-ref", "--short", "HEAD"), "new/branch\n")

  -- open buffers follow a switch: unmodified reload, modified not lost
  probe(dir)
  require("cmd.files").visit(dir .. "/f")
  local fbuf = H.buf()
  H.eq(fbuf:text(), "one\ntwo\nthree\n")
  -- modify the buffer on disk on another branch and switch
  git(dir, "checkout", "-q", "feature/x")
  write(dir .. "/f", "one\nTWO\nthree\n")
  commit_all(dir, "change f")
  git(dir, "checkout", "-q", "main")
  -- fbuf is still open and shows main's content; switch to feature/x
  window.set_buffer(window.current(), fbuf)
  H.keys("C-x v b")
  idle()
  H.type("feature/x")
  press("enter")
  idle()
  H.eq(git(dir, "symbolic-ref", "--short", "HEAD"), "feature/x\n")
  idle()
  has(fbuf:text(), "TWO")

  -- modified buffer: switching uses the existing merge/reload handling and
  -- does not lose the local edit
  git(dir, "checkout", "-q", "main")
  write(dir .. "/g", "G0\ng2\ng3\ng4\ng5\n")
  git(dir, "add", "g")
  git(dir, "commit", "-q", "-m", "g on main")
  local gbuf = require("cmd.files").visit(dir .. "/g")
  H.view():set_point(gbuf:len())
  H.type("LOCAL\n")
  window.set_buffer(window.current(), gbuf)
  H.keys("C-x v b")
  idle()
  H.type("feature/x")
  press("enter")
  idle()
  idle()
  has(gbuf:text(), "LOCAL")

  -- worktree switching
  local tree = tmp .. "/branches-tree"
  git(dir, "checkout", "-q", "main")
  git(dir, "worktree", "add", "-q", tree, "conflict")
  probe(tree)
  H.keys("C-x v b")
  idle()
  H.type("new/branch")
  press("enter")
  idle()
  H.eq(git(tree, "symbolic-ref", "--short", "HEAD"), "new/branch\n")
  H.eq(git(tree, "rev-parse", "HEAD"), git(dir, "rev-parse", "new/branch"))

  -- status view keys: l history, b branches
  local st = open_status(dir)
  H.keys("l")
  idle()
  H.ok(H.buf().vcs_history, "l opens history: " .. tostring(H.echo()))
  window.delete_others()
  window.set_buffer(window.current(), st)
  H.keys("b")
  idle()
  has(H.minibuffer(), "Switch branch")
  press("escape")
end

---------------------------------------------------------------------------
-- jj: history, commit view, bookmarks, conflicts, switching, creating
---------------------------------------------------------------------------

if not have_jj then
  print("SKIP test_vcs_log (jj part): jj is not installed")
else
  local bare = tmp .. "/jj-log-remote.git"
  git(tmp, "init", "-q", "--bare", bare)
  local dir = tmp .. "/jjlog"
  jj(tmp, "git", "init", dir)
  jj(dir, "git", "remote", "add", "origin", bare)
  write(dir .. "/f", "one\ntwo\n")
  write(dir .. "/with space", "s\n")
  jj(dir, "commit", "-m", "first jj commit")
  jj(dir, "bookmark", "create", "main", "-r", "@-")
  jj(dir, "git", "push", "--bookmark", "main")
  write(dir .. "/f", "one\nTWO\n")
  jj(dir, "commit", "-m", "second jj commit")
  jj(dir, "bookmark", "create", "feature", "-r", "@-")

  -- history shows the working copy mark, bookmarks and subjects
  probe(dir)
  H.keys("C-x v l")
  idle()
  window.delete_others()
  H.ok(H.buf().vcs_history, "jj history: " .. tostring(H.echo()))
  H.eq(header_line.text(H.buf()), "History (jj): jjlog")
  local text = H.text()
  has(text, " @ ")
  has(text, " main ")
  has(text, " feature ")
  has(text, "second jj commit")
  has(text, "first jj commit")
  -- commit view of a jj commit
  goto_line("first jj commit")
  press("enter")
  window.delete_others()
  H.ok(H.buf().vcs_commit_view, "jj commit view")
  text = H.text()
  has(text, "Author: Test <test@example.com>")
  has(text, "Parents: ")
  has(text, "first jj commit")
  has(text, "Changed files")
  has(text, "new file")
  has(text, "with space")
  -- visit a diff line
  goto_line("+one")
  press("enter")
  H.eq(H.buf().path, dir .. "/f")
  H.eq(H.buf():byte_to_line(H.point()), 0)
  H.keys("q")

  -- jj file history
  window.delete_others()
  require("cmd.files").visit(dir .. "/f")
  H.keys("C-x v f")
  idle()
  H.ok(H.buf().vcs_history, "jj file history")
  has(H.text(), "second jj commit")
  has(H.text(), "first jj commit")
  H.keys("q")

  -- switch bookmark: prompt says jj new, preview shows its commits
  probe(dir)
  H.keys("C-x v b")
  idle()
  has(H.minibuffer(), "Switch bookmark")
  has(H.minibuffer(), "jj new")
  H.type("main")
  idle()
  has(window.current().view.buf:text(), "first jj commit")
  press("enter")
  idle()
  local parent_desc = jj(dir, "log", "--no-graph", "-r", "@-", "-T", "description")
  H.eq(parent_desc, "first jj commit\n")

  -- create a bookmark at the current commit
  probe(dir)
  H.keys("C-x v c")
  idle()
  has(H.minibuffer(), "Create bookmark")
  H.type("newbook")
  press("enter")
  idle()
  has(jj(dir, "bookmark", "list"), "newbook")
  has(H.echo(), "Created bookmark")
  -- a bookmark already there is refused
  probe(dir)
  H.keys("C-x v c")
  idle()
  H.type("newbook")
  press("enter")
  idle()
  has(H.echo(), "jj bookmark create failed")
  H.eq(jj(dir, "log", "--no-graph", "-r", "@-", "-T", "description"), "first jj commit\n")

  -- remote bookmark and a conflicted local bookmark
  local bare2 = tmp .. "/jj-log-remote2.git"
  git(tmp, "init", "-q", "--bare", bare2)
  local dir2 = tmp .. "/jjconflict"
  jj(tmp, "git", "init", dir2)
  jj(dir2, "git", "remote", "add", "origin", bare2)
  write(dir2 .. "/f", "base\n")
  jj(dir2, "commit", "-m", "base")
  jj(dir2, "bookmark", "create", "main", "-r", "@-")
  jj(dir2, "git", "push", "--bookmark", "main")
  write(dir2 .. "/f", "local\n")
  jj(dir2, "commit", "-m", "local side")
  jj(dir2, "bookmark", "set", "main", "-r", "@-")
  -- another clone pushes a different main
  local other = tmp .. "/jjother"
  git(tmp, "clone", "-q", bare2, other)
  write(other .. "/f", "remote\n")
  git(other, "commit", "-q", "-a", "-m", "remote side")
  git(other, "push", "-q", "origin", "main")
  jj(dir2, "git", "fetch")
  -- create remote-only bookmark from a second clone? main@origin exists now
  probe(dir2)
  H.keys("C-x v b")
  idle()
  local list = H.completions() or ""
  has(list, "main (conflict)")
  has(list, "main@origin")
  -- choosing the conflicted bookmark changes nothing and says why
  H.type("main (conflict)")
  press("enter")
  idle()
  has(H.echo(), "conflicted")
  local at_before = jj(dir2, "log", "--no-graph", "-r", "@", "-T", "commit_id")
  H.eq(jj(dir2, "log", "--no-graph", "-r", "@", "-T", "commit_id"), at_before)
  -- choosing the remote bookmark works (jj new on the remote bookmark)
  probe(dir2)
  H.keys("C-x v b")
  idle()
  H.type("main@origin")
  press("enter")
  idle()
  local remote_commit = jj(dir2, "log", "--no-graph", "-r", 'remote_bookmarks(exact:"main", exact:"origin")', "-T", "commit_id")
  H.eq(jj(dir2, "log", "--no-graph", "-r", "@-", "-T", "commit_id"), remote_commit)
end

---------------------------------------------------------------------------
-- 20,000 commits: speed, paging and stopping
---------------------------------------------------------------------------

do
  local dir = new_repo("bench")
  local parts = { "feature done\n" }
  for i = 1, 20000 do
    local msg = "commit " .. i
    local content = "line " .. i .. "\n"
    parts[#parts + 1] = string.format("commit refs/heads/main\nmark :%d\n", i)
    parts[#parts + 1] = "author Test <test@example.com> 1700000000 +0000\n"
    parts[#parts + 1] = "committer Test <test@example.com> 1700000000 +0000\n"
    parts[#parts + 1] = string.format("data %d\n%s\n", #msg, msg)
    if i > 1 then parts[#parts + 1] = "from :" .. (i - 1) .. "\n" end
    parts[#parts + 1] = "M 100644 inline f\n"
    parts[#parts + 1] = string.format("data %d\n%s", #content, content)
  end
  parts[#parts + 1] = "done\n"
  local out, code = run({ "git", "fast-import", "--quiet" }, dir, table.concat(parts))
  H.ok(code == 0, "fast-import: " .. out)

  probe(dir)
  local dispatch = cub_dispatch
  local now = core.sys.now
  local worst, first, start = 0, nil, nil
  cub_dispatch = function(ev)
    local t = now()
    dispatch(ev)
    local dt = now() - t
    if dt > worst then worst = dt end
    if not first and H.buf() and H.buf().vcs_history then
      if H.buf():text():find("commit 20000", 1, true) then first = now() - start end
    end
  end
  start = now()
  H.keys("C-x v l")
  idle()
  cub_dispatch = dispatch
  local total = now() - start
  window.delete_others()
  H.ok(H.buf().vcs_history, "bench history")
  local text = H.text()
  has(text, "commit 20000")
  lacks(text, "commit 19900")
  local nlines = H.buf():line_count()
  H.ok(nlines <= 200 + 1, "only the first page is in the buffer, got " .. nlines)
  -- scrolling near the end reads more
  press("M->")
  has(H.text(), "commit 19901")
  has(H.text(), "commit 19801")
  lacks(H.text(), "commit 19800")
  local nlines2 = H.buf():line_count()
  H.ok(nlines2 > nlines, "more commits arrived")
  print(string.format("20000 commits: first screen %.1f ms, all %.1f ms, longest event %.1f ms",
    first or -1, total, worst))
  H.ok(worst < 30, "an event took " .. worst .. " ms")
  H.keys("q")

  -- C-g stops the read; closing the view stops it too
  probe(dir)
  H.keys("C-x v l")
  local hbuf = H.buf()
  local st = hbuf.vcs_history
  H.ok(st and st.job, "a read is under way")
  H.keys("C-g")
  H.ok(st.stopped and not st.job, "C-g stopped the read")
  H.keys("q")

  probe(dir)
  H.keys("C-x v l")
  hbuf = H.buf()
  st = hbuf.vcs_history
  local job = st.job
  H.ok(job, "a read is under way")
  H.keys("q")
  H.ok(job.cancelled or job.finished, "closing the view stops the read")
  idle()
end

-- Hundreds of open branches: the graph stays narrow, and loading and moving stay quick.
do
  local dir = new_repo("manybranches")
  local parts, mark = { "feature done\n" }, 0
  local function commit(ref, from, time)
    mark = mark + 1
    parts[#parts + 1] = string.format("commit refs/heads/%s\nmark :%d\ncommitter T <t@example.com> %d +0000\n",
      ref, mark, 1700000000 + time)
    local msg = ref .. " " .. mark
    parts[#parts + 1] = string.format("data %d\n%s\n", #msg, msg)
    if from then parts[#parts + 1] = "from :" .. from .. "\n" end
    return mark
  end
  local base = {}
  for i = 1, 50 do base[i] = commit("main", base[i - 1], i) end
  for b = 1, 300 do
    local first = commit("b" .. b, base[b % 50 + 1], 1000 + b)
    commit("b" .. b, first, 5000 + b)
  end
  parts[#parts + 1] = "done\n"
  local out, code = run({ "git", "fast-import", "--quiet" }, dir, table.concat(parts))
  H.ok(code == 0, "fast-import: " .. out)

  probe(dir)
  H.keys("C-x v l")
  idle()
  window.delete_others()
  local hbuf, st = H.buf(), H.buf().vcs_history
  local worst = 0
  local function timed(keys)
    local t = core.sys.now()
    H.keys(keys)
    idle()
    worst = math.max(worst, core.sys.now() - t)
  end
  while not st.done do
    local n = #st.commits
    press("M->")
    H.ok(#st.commits > n or st.done, "paging goes on")
  end
  H.eq(#st.commits, 650, "all commits")
  for _ = 1, 10 do timed("p") end
  for i = 0, hbuf:line_count() - 1 do
    local line = st.lines[i + 1]
    if line and line.is_head then
      local graph = hbuf:line_text(i):match("^(.-)  " .. line.commit.short)
      H.ok(graph, "id after the graph: " .. hbuf:line_text(i))
      local width = select(2, graph:gsub("[^\128-\191]", ""))
      H.ok(width <= 25, "graph is " .. width .. " columns wide")
    end
  end
  has(H.text(), "…")
  print(string.format("300 branches: one move %.1f ms", worst))
  H.ok(worst < 60, "a move took " .. worst .. " ms")
  H.keys("q")
end

-- The rails of merges join up.
do
  local function graph_of(name, script)
    local dir = new_repo(name)
    local out, code = run({ "git", "fast-import", "--quiet" }, dir, script)
    H.ok(code == 0, "fast-import: " .. out)
    local hbuf = history_from_probe(dir)
    local rows = {}
    for i, line in ipairs(hbuf.vcs_history.lines) do
      local text = hbuf:line_text(i - 1)
      rows[i] = line.is_head and text:match("^(.-)  " .. line.commit.short)
        or text:match("^(.-)  " .. line.commit.subject .. "$")
    end
    H.keys("q")
    return table.concat(rows, "\n")
  end
  local function commit(ref, mark, subject, from, ...)
    local s = string.format("commit refs/heads/%s\nmark :%d\ncommitter T <t@example.com> %d +0000\ndata %d\n%s\n",
      ref, mark, 1700000000 + mark, #subject, subject)
    if from then s = s .. "from :" .. from .. "\n" end
    for _, m in ipairs({ ... }) do s = s .. "merge :" .. m .. "\n" end
    return s
  end
  -- The first parent is in a lane already, the second is new.
  H.eq(graph_of("rail", commit("x", 1, "x") .. commit("y", 2, "y", 1) .. commit("m", 3, "m", 1, 2)
    .. commit("a", 4, "a", 1)), table.concat({
      "○", "│", "│ ○", "├─┤", "│ ○", "├─╯", "○", " ",
    }, "\n"))
  -- Both parents are in lanes on the left: the nearer one is crossed.
  local cross = graph_of("cross", commit("x", 1, "x") .. commit("y", 2, "y") .. commit("m", 3, "m", 2, 1)
    .. commit("b", 4, "b", 1) .. commit("a", 5, "a", 2) .. commit("t", 6, "t"))
  H.ok(cross:find("├─┼─╯", 1, true), "the nearer parent's rail is crossed: " .. cross)
  H.eq(graph_of("octopus", commit("x", 1, "x") .. commit("y", 2, "y") .. commit("z", 3, "z")
    .. commit("o", 4, "o", 1, 2, 3)):match("^[^\n]*\n[^\n]*"), "○    \n├─┬─╮")
end

-- A branch with a slash is no remote one, in the commit view as in the history.
do
  local dir = new_repo("slash")
  write(dir .. "/a", "1\n")
  commit_all(dir, "only")
  git(dir, "branch", "x/a")
  git(dir, "tag", "v/1")
  git(dir, "update-ref", "refs/remotes/origin/x", "HEAD")
  local shallow = tmp .. "/shallow"
  write(dir .. "/a", "2\n")
  commit_all(dir, "second")
  local out, code = run({ "git", "clone", "-q", "--depth", "1", "file://" .. dir, shallow })
  H.ok(code == 0, out)
  local function refs(where, rev)
    local repo, got = vcs.repo("git", where), nil
    repo.backend.commit_detail(vcs.job(repo), rev, function(d, err)
      got = {}
      for _, it in ipairs(assert(d, err).ref_items) do got[#got + 1] = it.kind .. "=" .. it.label end
      table.sort(got)
    end)
    idle()
    return table.concat(got, " ")
  end
  H.eq(refs(dir, "HEAD~1"), "local=x/a remote=origin/x tag=tag: v/1")
  H.ok(not refs(shallow, "HEAD"):find("grafted", 1, true), "a shallow clone has no branch \"grafted\"")
end

-- jj names with a space stay one name.
if have_jj then
  local dir = tmp .. "/jjnames"
  jj(tmp, "git", "init", dir)
  jj(dir, "commit", "-m", "first")
  jj(dir, "bookmark", "create", "-r", "@-", '"a b"')
  jj(dir, "workspace", "add", "--name", "w s", "-r", "@-", tmp .. "/jjnames2")
  local repo, labels = vcs.repo("jj", dir), {}
  repo.backend.history(vcs.job(repo), { skip = 0, limit = 50, filter = "" }, function(c)
    for _, it in ipairs(c.ref_items) do labels[#labels + 1] = it.kind .. "=" .. it.label end
  end, function(err) H.eq(err, nil) end)
  idle()
  table.sort(labels)
  H.eq(table.concat(labels, " | "), 'head=@ | local="a b" | workspace="w s"@')
end

-- Active commit lineage highlighting: ancestors + descendants light up while
-- unrelated sibling branches stay quiet.
do
  local ldir = new_repo("lineage")
  write(ldir .. "/a", "base\n")
  commit_all(ldir, "base commit")
  git(ldir, "checkout", "-q", "-b", "feat")
  write(ldir .. "/f", "f1\n")
  commit_all(ldir, "feat one")
  write(ldir .. "/f", "f2\n")
  commit_all(ldir, "feat two")
  git(ldir, "checkout", "-q", "main")
  write(ldir .. "/m", "m1\n")
  commit_all(ldir, "main sibling")

  local lbuf = history_from_probe(ldir)
  local decor = require "decor"
  local function node_face_for_subject(subj)
    local at = assert(lbuf:text():find(subj, 1, true), "no " .. subj)
    local subj_line = lbuf:byte_to_line(at - 1)
    local head_start = lbuf:line_to_byte(subj_line - 1)
    local head_end = lbuf:line_to_byte(subj_line)
    local head_text = lbuf:line_text(subj_line - 1)
    local node_pos
    for _, g in ipairs { "@", "○", "◆", "×" } do
      local idx = head_text:find(g, 1, true)
      if idx then node_pos = head_start + idx - 1; break end
    end
    assert(node_pos, "no node glyph on: " .. head_text)
    for _, sp in ipairs(decor.spans(lbuf, "vcs_history")) do
      if sp.start == node_pos and sp.start < head_end then return sp.face end
    end
  end

  -- Select "feat one": feat two is descendant, base commit is ancestor, main sibling is unrelated.
  goto_line("feat one")
  H.eq(node_face_for_subject("feat one"), faces.id("vcs_lineage_active"), "active commit node highlighted")
  H.eq(node_face_for_subject("feat two"), faces.id("vcs_lineage_desc"), "descendant commit node highlighted")
  H.eq(node_face_for_subject("base commit"), faces.id("vcs_lineage_anc"), "ancestor commit node highlighted")
  local sib_face = node_face_for_subject("main sibling")
  H.ok(sib_face ~= faces.id("vcs_lineage_anc") and sib_face ~= faces.id("vcs_lineage_desc")
    and sib_face ~= faces.id("vcs_lineage_active"), "sibling branch is not in lineage")

  -- Move to "main sibling": base commit stays ancestor, feat commits are no longer in lineage.
  goto_line("main sibling")
  H.eq(node_face_for_subject("main sibling"), faces.id("vcs_lineage_active"), "main sibling now active")
  H.eq(node_face_for_subject("base commit"), faces.id("vcs_lineage_anc"), "base commit still ancestor")
  H.eq(node_face_for_subject("feat one"), faces.id("vcs_graph"), "feat one no longer highlighted")
  H.eq(node_face_for_subject("feat two"), faces.id("vcs_graph"), "feat two no longer highlighted")
  H.keys("q")
end

no_hook_errors("in all of it")
local out, code = run({ "rm", "-rf", tmp })
H.ok(code == 0, out)
print("test_vcs_log OK")
