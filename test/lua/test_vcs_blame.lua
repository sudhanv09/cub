-- Blame column: lua/cmd/vcs_blame.lua and the backends' blame().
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
local view = require "view"
local commands = require "commands"
local popup = require "popup"
local blame = require "cmd.vcs_blame"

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
if not installed("git") then print("SKIP test_vcs_blame: git is not installed") return end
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
vars.set("auto_revert_mode", false)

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
local function open(path)
  window.delete_others()
  local buf = require("cmd.files").visit(path)
  H.ok(buf, "could not open " .. path)
  return buf
end
local function wait_blame(buf)
  for _ = 1, 500 do
    H.ok(proc.wait(nil, 10000), "programs still running")
    local st = blame.state(buf)
    if not st or not st.job then
      timer.fire(core.sys.now() + 100000)
      window.sync_all()
      return
    end
    timer.fire(core.sys.now() + 100000)
  end
  error("blame did not finish")
end
local function items_by_line(buf)
  window.sync_all()
  local v = view.current()
  local out, raw = {}, inline.items(v, "vcs_blame")
  for i = 1, #raw do
    local line = buf:byte_to_line(raw[i].pos)
    out[line] = raw[i].text
  end
  return out, raw
end
local function has(text, part)
  H.ok(text and text:find(part, 1, true), 'missing "' .. part .. '" in ' .. tostring(text))
end

-- Git: unsaved lines, boundary, message, open, before commit and back, edit ends blame
local r = new_repo("blame")
write(r .. "/f", "one\ntwo\nthree\n")
git(r, "add", "-A"); git(r, "commit", "-q", "-m", "first message")
write(r .. "/f", "ONE\ntwo\nthree\n")
git(r, "add", "-A"); git(r, "commit", "-q", "-m", "second message")
local first = (git(r, "rev-list", "--max-parents=0", "HEAD"):gsub("%s+", ""))

local buf = open(r .. "/f")
H.set_text("ONE\ntwo\nTHREE\nunsaved\n", 0)
commands.run("vcs_blame")
wait_blame(buf)
local lines, raw = items_by_line(buf)
has(lines[0], "Test")
has(lines[1], "Test")
has(lines[2], "not committed")
H.ok(lines[3]:match("^%s+$"), "same uncommitted neighbour shown once")
H.eq(lines[1]:find("Test", 1, true) ~= nil, true, "author")
H.eq(#raw, 4, "one column per line")

-- equal neighbours are shown once (the edit ended blame; start it again)
H.set_text("ONE\ntwo\nthree\n", 0)
commands.run("vcs_blame")
wait_blame(buf)
lines = items_by_line(buf)
has(lines[0], "Test")
has(lines[1], "Test")
H.ok(lines[2]:match("^%s+$"), "same commit on line 2 is blank")

-- whole message and opening the commit
local function popup_text()
  window.sync_all()
  local s = popup.state()
  if not s then return nil end
  local out = {}
  for i, l in ipairs(s.lines) do out[i] = l.text end
  return table.concat(out, "\n")
end
H.view():set_point(buf:line_to_byte(0))
commands.run("vcs_blame_message")
H.ok(proc.wait(nil, 10000), "message program")
H.eq(popup_text(), "second message")
H.view():set_point(buf:line_to_byte(1))
commands.run("vcs_blame_message")
H.ok(proc.wait(nil, 10000), "message program")
H.eq(popup_text(), "first message")
commands.run("vcs_blame_message")
H.ok(proc.wait(nil, 10000), "message program")
H.eq(popup_text(), "first message")
H.keys("C-v")
H.eq(popup_text(), "first message", "popup scroll key keeps it open")
H.keys("right")
H.eq(popup.state(), nil, "next command closes the popup")
H.view():set_point(buf:line_to_byte(1))
local blame_win = window.current()
H.keys("enter")
H.ok(proc.wait(nil, 10000), "commit program")
local commit_buf = buffer.current()
H.ok(commit_buf.vcs_commit_view, "RET opens the commit view")
H.ok(commit_buf:text():find(first, 1, true), "of the line's commit")
H.eq(buf:text(), "ONE\ntwo\nthree\n", "RET does not edit")
window.select(blame_win)
window.set_buffer(blame_win, buf)

-- blame before the commit at point (line 0 is the second commit, before is first)
H.view():set_point(buf:line_to_byte(0))
commands.run("vcs_blame_before_commit")
wait_blame(buf)
has(H.echo(), "Blame before")
lines = items_by_line(buf)
has(lines[0], "not committed")
has(lines[1], "Test")
commands.run("vcs_blame_back")
wait_blame(buf)
lines = items_by_line(buf)
has(lines[0], "Test")

-- boundary commit has no earlier one
H.view():set_point(buf:line_to_byte(1))
commands.run("vcs_blame_before_commit")
has(H.echo(), "No commit before")

-- an edit ends blame with a message
H.set_text("one\ntwo\nthree\nchanged\n", 0)
has(H.echo(), "Blame ended")
H.eq(blame.state(buf), nil)
items_by_line(buf)
H.eq(#inline.items(view.current(), "vcs_blame"), 0, "blame column gone")

-- a file without commits: all lines not committed
local fresh = new_repo("empty")
write(fresh .. "/x", "a\nb\n")
buf = open(fresh .. "/x")
commands.run("vcs_blame")
wait_blame(buf)
lines = items_by_line(buf)
has(lines[0], "not committed")
H.ok(lines[1]:match("^%s+$"), "the same uncommitted neighbour is blank")
commands.run("vcs_blame")

-- blame off
buf = open(r .. "/f")
commands.run("vcs_blame"); wait_blame(buf)
commands.run("vcs_blame")
H.eq(blame.state(buf), nil)
H.eq(#inline.items(view.current(), "vcs_blame"), 0)

-- jj: parent history and unsaved lines
if have_jj then
  local d = tmp .. "/jjb"
  jj(tmp, "git", "init", "--colocate", d)
  write(d .. "/f", "a\nb\nc\n")
  jj(d, "commit", "-m", "first jj")
  write(d .. "/f", "a\nB\nc\n")
  buf = open(d .. "/f")
  H.set_text("a\nB\nc\nunsaved\n", 0)
  commands.run("vcs_blame")
  wait_blame(buf)
  lines = items_by_line(buf)
  has(lines[0], "Test")
  H.ok(not lines[0]:find("not committed", 1, true), "jj commit id, not uncommitted")
  has(lines[1], "not committed")
  has(lines[2], "Test")
  has(lines[3], "not committed")
  commands.run("vcs_blame")
end

-- 20,000 lines: time and longest event
do
  local d = new_repo("bigblame")
  local parts = {}
  for i = 1, 20000 do parts[i] = "line " .. i .. "\n" end
  write(d .. "/big", table.concat(parts))
  git(d, "add", "-A"); git(d, "commit", "-q", "-m", "many lines")
  buf = open(d .. "/big")
  local worst, orig = 0, cub_dispatch
  cub_dispatch = function(ev)
    local t = core.sys.now()
    orig(ev)
    local dt = core.sys.now() - t
    if dt > worst then worst = dt end
  end
  local start = core.sys.now()
  commands.run("vcs_blame")
  wait_blame(buf)
  local elapsed = core.sys.now() - start
  cub_dispatch = orig
  lines, raw = items_by_line(buf)
  has(lines[0], "Test")
  H.ok(#raw >= 20, "visible lines blamed")
  print(string.format("blame 20000 lines: %.1f ms, longest event %.1f ms", elapsed, worst))
  H.ok(elapsed < 10000, "blame took too long: " .. elapsed)
  H.ok(worst < 50, "one event took " .. worst .. " ms")
  commands.run("vcs_blame")
end

local out, code = run({ "rm", "-rf", tmp })
H.ok(code == 0, out)
print("test_vcs_blame OK")
