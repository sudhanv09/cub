-- Changed lines beside the text: lua/cmd/vcs_marks.lua and the backends' base().
local H = dofile("test/lua/helpers.lua")
local core = require "core"
local ffi = core.ffi
local proc = require "proc"
local buffer = require "buffer"
local window = require "window"
local vcs = require "vcs"
local vars = require "vars"
local timer = require "timer"
local echo = require "echo"
local inline = require "inline"
local popup = require "popup"
local edit = require "edit"
local commands = require "commands"
local marks = require "cmd.vcs_marks"
local diff = require "diff"

ffi.cdef "int setenv(const char *name, const char *value, int overwrite); int unsetenv(const char *name);"
local function run(cmd, cwd)
  local out, code = {}, nil
  local p = assert(proc.start { cmd = cmd, cwd = cwd,
    on_stdout = function(d) out[#out + 1] = d end,
    on_stderr = function(d) out[#out + 1] = d end,
    on_exit = function(c) code = c end })
  H.ok(proc.wait(p, 30000), "did not end: " .. cmd[1])
  return table.concat(out), code
end
local function installed(name)
  local ok = proc.start { cmd = { name, "--version" } }
  if ok then proc.wait(ok, 10000) end
  return ok ~= nil
end
if not installed("git") then print("SKIP test_vcs_marks: git is not installed") return end
local have_jj = installed("jj")

local tmp = os.tmpname()
os.remove(tmp)
assert(core.file.mkdir(tmp, 448))
tmp = core.file.realpath(tmp)
local function write(path, text)
  local f = assert(io.open(path, "wb")); f:write(text); f:close()
end
local function mkdir(path) assert(core.file.mkdir(path, 448)) end
mkdir(tmp .. "/home")
write(tmp .. "/gitconfig", "[user]\nname = Test\nemail = test@example.com\n[init]\ndefaultBranch = main\n[color]\nui = always\n[diff]\nexternal = false\nnoprefix = true\n[core]\npager = false\n")
write(tmp .. "/jjconfig.toml", '[user]\nname = "Test"\nemail = "test@example.com"\n')
for name, value in pairs {
  HOME = tmp .. "/home", GIT_CONFIG_GLOBAL = tmp .. "/gitconfig", GIT_CONFIG_NOSYSTEM = "1",
  JJ_CONFIG = tmp .. "/jjconfig.toml", XDG_CONFIG_HOME = tmp .. "/home",
} do ffi.C.setenv(name, value, 1) end
for _, name in ipairs { "GIT_DIR", "GIT_WORK_TREE", "GIT_SSH", "GIT_SSH_COMMAND", "SSH_ASKPASS", "GIT_ASKPASS" } do ffi.C.unsetenv(name) end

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
local function open(path)
  window.delete_others()
  local buf = require("cmd.files").visit(path)
  H.ok(buf, "could not open " .. path)
  return buf
end
local function settle()
  local buf = buffer.current()
  for _ = 1, 500 do
    H.ok(proc.wait(nil, 10000), "programs still running")
    if not marks.busy(buf) then return end
    timer.fire(core.sys.now() + 100000)
  end
  error("marks did not settle")
end
local function focus()
  local ev = ffi.new("CubEvent")
  ev.kind, ev.button = core.EV.FOCUS, 1
  H.dispatch(ev)
end
local function expect(buf, want, msg)
  local got = marks.marks(buf)
  for line = 0, buf:line_count() - 1 do
    if (got[line] or nil) ~= (want[line] or nil) then
      error(string.format("%s: line %d got %s want %s", msg or "marks", line,
        tostring(got[line]), tostring(want[line])), 2)
    end
  end
  for line in pairs(want) do
    if line >= buf:line_count() then error((msg or "marks") .. ": extra line " .. line, 2) end
  end
end
local function from_diff(base, text)
  local out = {}
  local nlines = text == "" and 0 or select(2, text:gsub("\n", "")) + (text:sub(-1) ~= "\n" and 1 or 0)
  local last = math.max(0, nlines - 1)
  for _, h in ipairs(diff.lines(base, text)) do
    if h[4] > 0 then
      local kind = h[2] == 0 and "added" or "changed"
      for line = h[3] - 1, h[3] - 1 + h[4] - 1 do out[line] = kind end
    else
      local target = math.max(0, math.min(h[3] - 1, last))
      out[target] = "removed"
    end
  end
  return out
end

vars.set("vcs_marks", true)
vars.set("auto_revert_mode", false)

-- ordinary edits, random edits, CRLF, missing final newline, empty file
local r = new_repo("plain")
write(r .. "/f", "one\ntwo\nthree\nfour\nfive\n")
commit_all(r, "base")
local buf = open(r .. "/f")
settle()
expect(buf, {}, "clean file")

H.set_text("ONE\ntwo\nthree\nFOUR\nfive\n", 0)
settle()
expect(buf, { [0] = "changed", [3] = "changed" }, "typing changed")
H.set_text("zero\none\ntwo\nthree\nfive\n", 0)
settle()
expect(buf, { [0] = "added", [4] = "removed" }, "added and removed")
H.set_text("", 0)
settle()
expect(buf, { [0] = "removed" }, "emptied")

-- random edits agree with a comparison from scratch
math.randomseed(7)
local base = "one\ntwo\nthree\nfour\nfive\n"
local lines = { "one", "two", "three", "four", "five" }
for i = 1, 12 do
  local op = math.random(3)
  local at = math.random(#lines)
  if op == 1 then table.insert(lines, at, "new " .. i)
  elseif op == 2 then table.remove(lines, at)
  else lines[at] = "changed " .. i end
  local text = table.concat(lines, "\n") .. "\n"
  H.set_text(text, 0)
  settle()
  expect(buf, from_diff(base, text), "random edit " .. i)
end

write(r .. "/crlf", "a\r\nb\r\nc\r\n")
commit_all(r, "crlf")
write(r .. "/crlf", "a\r\nB\r\nc\r\n")
buf = open(r .. "/crlf")
settle()
expect(buf, { [1] = "changed" }, "CRLF")
write(r .. "/nonl", "a\nb")
commit_all(r, "nonl")
write(r .. "/nonl", "a\nB\nc")
buf = open(r .. "/nonl")
settle()
expect(buf, { [1] = "changed", [2] = "changed" }, "missing final newline")
write(r .. "/empty", "")
commit_all(r, "empty")
write(r .. "/empty", "x\n")
buf = open(r .. "/empty")
settle()
expect(buf, { [0] = "added" }, "from empty")

-- deleted from the index, untracked, ignored, rename, symlink, worktree
write(r .. "/gone", "g\n")
write(r .. "/oldfile", "o\n")
write(r .. "/untracked", "u\n")
write(r .. "/.gitignore", "*.log\n")
write(r .. "/x.log", "l\n")
commit_all(r, "more")
git(r, "rm", "--cached", "-q", "gone")
buf = open(r .. "/gone"); settle(); expect(buf, {}, "deleted from index")
buf = open(r .. "/untracked"); settle(); expect(buf, {}, "untracked")
buf = open(r .. "/x.log"); settle(); expect(buf, {}, "ignored")
git(r, "mv", "oldfile", "moved")
write(r .. "/moved", "O\n")
buf = open(r .. "/moved"); settle(); expect(buf, { [0] = "changed" }, "rename")
write(r .. "/sym", "one\ntwo\n")
commit_all(r, "sym")
local link = tmp .. "/link"
os.execute("ln -s " .. r .. " " .. link)
write(r .. "/sym", "one\ntwo\nNEW\n")
buf = open(link .. "/sym"); settle(); expect(buf, { [2] = "added" }, "symlinked directory")
local tree = tmp .. "/wtree"
git(r, "worktree", "add", "-q", "--detach", tree, "main")
write(tree .. "/f", "changed in tree\n")
buf = open(tree .. "/f"); settle()
local basef = git(tree, "show", "main:f")
expect(buf, from_diff(basef, "changed in tree\n"), "worktree")

-- submodule file
do
  local lib = new_repo("lib")
  write(lib .. "/l", "1\n")
  commit_all(lib, "lib one")
  local super = new_repo("super")
  git(super, "-c", "protocol.file.allow=always", "submodule", "add", "-q", lib, "dep")
  commit_all(super, "with dep")
  write(super .. "/dep/l", "2\n")
  buf = open(super .. "/dep/l")
  settle()
  H.eq(vcs.detect((super .. "/dep/l"):match("^(.*)/")), "git")
  expect(buf, { [0] = "changed" }, "submodule file")
end

-- show, revert as one undoable edit, navigation, narrowed buffer, two windows, focus
local m = new_repo("ops")
write(m .. "/a", "a1\na2\na3\na4\na5\n")
commit_all(m, "base")
buf = open(m .. "/a")
H.set_text("a1\nX2\na3\nNEW\na5\n", 0)
settle()
expect(buf, { [1] = "changed", [3] = "changed" }, "before show")
H.view():set_point(buf:line_to_byte(1))
commands.run("vcs_show_change")
settle()
window.sync_all()
local shown = popup.state()
H.ok(shown, "old text shown in a popup")
local joined = {}
for _, l in ipairs(shown.lines) do joined[#joined + 1] = l.text end
H.ok(table.concat(joined, "\n"):find("a2", 1, true), "old line in popup")
commands.run("vcs_revert_change")
settle()
H.ok(buf:text():find("a1\na2\na3\nNEW\na5\n", 1, true), "changed line reverted")
H.ok(buf:is_dirty(), "revert is not saved")
H.keys("C-/")
settle()
H.ok(buf:text():find("X2", 1, true), "undo brings the change back")

H.set_text("a1\nX2\na3\nNEW\na5\n", 0)
settle()
H.view():set_point(0)
commands.run("vcs_next_change")
H.eq(buf:byte_to_line(H.point()), 1, "next change")
commands.run("vcs_next_change")
H.eq(buf:byte_to_line(H.point()), 3, "next change 2")
commands.run("vcs_previous_change")
H.eq(buf:byte_to_line(H.point()), 1, "previous change")

-- narrowed buffer and a second window on the same buffer
H.keys("C-space")
H.view():set_point(buf:line_to_byte(2))
commands.run("narrow_to_region")
H.keys("C-x 2")
settle()
expect(buf, { [1] = "changed", [3] = "changed" }, "narrowed and split")
H.keys("C-x 1")
commands.run("widen")
settle()
expect(buf, { [1] = "changed", [3] = "changed" }, "widened")

-- external stage and commit, then focus reads the base again
buf = open(m .. "/a")
settle()
expect(buf, { [1] = "changed", [3] = "changed" }, "reopened")
write(m .. "/a", "a1\nX2\na3\na4\na5\n")
git(m, "add", "a")
git(m, "commit", "-q", "-m", "external")
focus()
settle()
expect(buf, { [3] = "changed" }, "still buffer vs new base")
H.set_text("a1\nX2\na3\na4\na5\n", 0)
settle()
expect(buf, {}, "after buffer matches committed")

-- revert refuses while the comparison is stale, then is one undoable edit
local rv = new_repo("revert")
write(rv .. "/f", "l1\nl2\nl3\nl4\nl5\n")
commit_all(rv, "base")
buf = open(rv .. "/f")
local function fresh_text(text)
  H.set_text(text, 0)
  settle()
end
for _, where in ipairs { "above", "inside", "below" } do
  fresh_text("l1\nl2\nX3\nl4\nl5\n")
  if where == "above" then
    H.view():set_point(0)
  elseif where == "inside" then
    H.view():set_point(buf:line_to_byte(2) + 1)
  else
    H.view():set_point(buf:len())
  end
  H.type("Q")
  local typed = buf:text()
  H.view():set_point(buf:line_to_byte(2))
  commands.run("vcs_revert_change")
  H.ok(H.echo():find("compared", 1, true), H.echo())
  H.eq(buf:text(), typed, "stale revert changes nothing (" .. where .. ")")
  settle()
end
H.set_text("l1\nl2\nX3\nl4\nl5\n", 0)
settle()
H.view():set_point(0)
H.type("Y")
settle()
local before, dirty_before = buf:text(), buf:is_dirty()
H.view():set_point(buf:line_to_byte(2))
commands.run("vcs_revert_change")
settle()
H.ok(buf:text():find("l1\nl2\nl3\nl4\nl5\n", 1, true), "failed line reverted")
H.ok(buf:is_dirty(), "revert dirties")
H.keys("C-/")
settle()
H.eq(buf:text(), before, "undo restores exact text")
H.eq(buf:is_dirty(), dirty_before, "undo restores modified state")

-- end without final newline, added end, removed lines at start and end
write(rv .. "/nonl", "a\nb")
write(rv .. "/rem", "a\nb\nc\n")
commit_all(rv, "more")
buf = open(rv .. "/nonl")
H.set_text("a\nB", 0)
settle()
H.view():set_point(buf:line_to_byte(1))
commands.run("vcs_revert_change")
settle()
H.eq(buf:text(), "a\nb", "changed last line without newline")
buf = open(rv .. "/rem")
H.set_text("a\nb", 0)
settle()
H.view():set_point(buf:line_to_byte(1))
commands.run("vcs_revert_change")
settle()
H.eq(buf:text(), "a\nb\nc\n", "added line at end without final newline")
H.set_text("b\nc\n", 0)
settle()
H.view():set_point(0)
commands.run("vcs_revert_change")
settle()
H.eq(buf:text(), "a\nb\nc\n", "removed lines at start")
H.set_text("a\nb\n", 0)
settle()
H.view():set_point(buf:line_to_byte(2))
commands.run("vcs_revert_change")
settle()
H.eq(buf:text(), "a\nb\nc\n", "removed lines at end")

-- jj
if have_jj then
  local d = tmp .. "/jjr"
  jj(tmp, "git", "init", "--colocate", d)
  write(d .. "/f", "1\n2\n3\n")
  jj(d, "commit", "-m", "first")
  write(d .. "/f", "1\nTWO\n3\n")
  buf = open(d .. "/f")
  settle()
  expect(buf, { [1] = "changed" }, "jj changed from parent")
  write(d .. "/newfile", "n\n")
  buf = open(d .. "/newfile")
  settle()
  expect(buf, {}, "jj untracked file")
  jj(d, "status")
  focus()
  settle()
  expect(buf, { [0] = "added" }, "jj file tracked in @")
  write(d .. "/.gitignore", "*.log\n")
  write(d .. "/x.log", "x\n")
  buf = open(d .. "/x.log")
  settle()
  expect(buf, {}, "jj ignored")
  buf = open(d .. "/f")
  settle()
  write(d .. "/f", "1\n2\n3\n")
  jj(d, "commit", "-m", "second")
  focus()
  settle()
  expect(buf, { [1] = "changed" }, "jj external commit")
  H.set_text("1\n2\n3\n", 0)
  settle()
  expect(buf, {}, "jj matches new parent")
end

vars.set("vcs_marks", false)
buf = open(r .. "/f")
settle()
expect(buf, {}, "off in a buffer")
H.eq(#marks.ranges(buf), 0)

local out, code = run({ "rm", "-rf", tmp })
H.ok(code == 0, out)
print("test_vcs_marks OK")
