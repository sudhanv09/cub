-- Hunks and line selections: Git partial staging and jj chosen parts.
local H = dofile("test/lua/helpers.lua")
local core = require "core"
local ffi = core.ffi
local proc = require "proc"
local buffer = require "buffer"
local window = require "window"
local vcs = require "vcs"
local patch = require "vcs.patch"
-- In the core tests this program is build/testrun, which runs no scripts.
if core.file.readlink("/proc/self/exe"):find("/testrun$") then
  require("vcs.jj").program = buffer.normalize_path("build/cub")
end
local faces = require "faces"
local header_line = require "header_line"

ffi.cdef "int setenv(const char *name, const char *value, int overwrite); int unsetenv(const char *name);"

local function run(cmd, cwd, stdin)
  local out, code = {}, nil
  local p = assert(proc.start {
    cmd = cmd, cwd = cwd, stdin = stdin,
    on_stdout = function(d) out[#out + 1] = d end,
    on_stderr = function(d) out[#out + 1] = d end,
    on_exit = function(c) code = c end,
  })
  H.ok(proc.wait(p, 60000), "did not end: " .. cmd[1])
  return table.concat(out), code
end

local function installed(name)
  local ok = proc.start { cmd = { name, "--version" } }
  if ok then proc.wait(ok, 10000) end
  return ok ~= nil
end

if not installed("git") then
  print("SKIP test_vcs_hunks: git is not installed")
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
[color]
  ui = always
[diff]
  external = false
  noprefix = true
[core]
  pager = false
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
local function git_stdin(dir, stdin, ...)
  local out, code = run({ "git", ... }, dir, stdin)
  H.ok(code == 0, "git " .. table.concat({ ... }, " ") .. ": " .. out)
  return out
end
local function jj(dir, ...)
  local out, code = run({ "jj", "--no-pager", "--color=never", ... }, dir)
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

local echo = require "echo"
local echo_error = echo.error
local hook_errors = {}
echo.error = function(text)
  if text:find("^hook ") then hook_errors[#hook_errors + 1] = text end
  return echo_error(text)
end
core.sys.set_title = function() end
local function no_hook_errors(where)
  H.eq(table.concat(hook_errors, "\n"), "", where)
end
local function idle() H.ok(proc.wait(nil, 60000), "programs still running") end
local function has(text, part)
  H.ok(text:find(part, 1, true), "missing \"" .. part .. "\" in:\n" .. text)
end
local function lacks(text, part)
  H.ok(not text:find(part, 1, true), "unexpected \"" .. part .. "\" in:\n" .. text)
end
local function head() return header_line.text(H.buf()) end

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
local function press(keys) H.keys(keys); idle() end
local function group(title)
  local text = "\n" .. H.text() .. "\n\n"
  local from = text:find("\n" .. title .. " (", 1, true)
  if not from then return "" end
  return text:sub(from + 1, text:find("\n\n", from + 1, true))
end

---------------------------------------------------------------------------
-- Randomized Git: 2000 files staged in one batch, then unstaged again
---------------------------------------------------------------------------

local function plain_lines(text)
  local out, from, len = {}, 1, #text
  while from <= len do
    local nl = text:find("\n", from, true)
    local stop = nl and nl - 1 or len
    out[#out + 1] = text:sub(from, stop)
    if not nl then break end
    from = nl + 1
  end
  return out
end

local function file_lines(text)
  local out, from, len = {}, 1, #text
  while from <= len do
    local nl = text:find("\n", from, true)
    if nl then
      out[#out + 1] = text:sub(from, nl)
      from = nl + 1
    else
      out[#out + 1] = text:sub(from)
      break
    end
  end
  return out
end

local function parse_hunks(lines)
  local hunks, i = {}, 1
  while i <= #lines do
    local os, oc, ns, nc = lines[i]:match("^@@ %-(%d+),?(%d*) %+(%d+),?(%d*) @@")
    if os then
      local h = {
        old_start = tonumber(os), old_count = tonumber(oc ~= "" and oc or "1"),
        new_start = tonumber(ns), new_count = tonumber(nc ~= "" and nc or "1"), lines = {},
      }
      i = i + 1
      local old_left, new_left = h.old_count, h.new_count
      while i <= #lines and (old_left > 0 or new_left > 0 or lines[i]:sub(1, 1) == "\\") do
        local l = lines[i]
        if l:sub(1, 1) == "\\" then
          if #h.lines > 0 then h.lines[#h.lines].marker = true end
        else
          local op = l:sub(1, 1)
          if op == " " then old_left = old_left - 1; new_left = new_left - 1
          elseif op == "-" then old_left = old_left - 1
          elseif op == "+" then new_left = new_left - 1
          else break end
          h.lines[#h.lines + 1] = { op = op, content = l:sub(2), marker = false, raw = i }
        end
        i = i + 1
      end
      hunks[#hunks + 1] = h
    else
      i = i + 1
    end
  end
  return hunks
end

local function expected_stage(base, diff_text, selected)
  local hunks = parse_hunks(plain_lines(diff_text))
  local base_lines = file_lines(base)
  local out, at = {}, 1
  for _, h in ipairs(hunks) do
    local consume = h.old_count > 0 and (h.old_start - 1) or h.old_start
    while at <= consume do out[#out + 1] = base_lines[at]; at = at + 1 end
    local old_at = h.old_count > 0 and h.old_start or (h.old_start + 1)
    for _, l in ipairs(h.lines) do
      if l.op == " " then
        out[#out + 1] = base_lines[old_at]
        old_at = old_at + 1
      elseif l.op == "-" then
        if not selected[l.raw] then out[#out + 1] = base_lines[old_at] end
        old_at = old_at + 1
      elseif l.op == "+" and selected[l.raw] then
        out[#out + 1] = l.content .. (l.marker and "" or "\n")
      end
    end
    at = h.old_count > 0 and (h.old_start + h.old_count) or (h.old_start + 1)
  end
  while at <= #base_lines do out[#out + 1] = base_lines[at]; at = at + 1 end
  return table.concat(out)
end

do
  local dir = new_repo("random")
  local N = 2000
  local pool = { "a", "b", "", "c", "d", "foo", "bar", "a" }
  math.randomseed(12345)
  local base, work = {}, {}
  local function make_text(lines, crlf, final_nl)
    local nl = crlf and "\r\n" or "\n"
    local s = table.concat(lines, nl)
    if #lines > 0 and final_nl then s = s .. nl end
    return s
  end
  for i = 1, N do
    local name = string.format("f%04d", i)
    local crlf = math.random() < 0.35
    local final_nl = math.random() < 0.75
    local b = {}
    for j = 1, math.random(0, 10) do b[j] = pool[math.random(#pool)] end
    local bs = make_text(b, crlf, final_nl)
    local w = {}
    for j = 1, #b do w[j] = b[j] end
    local edits = math.random(1, 4)
    for _ = 1, edits do
      local op = math.random(1, 3)
      if op == 1 or #w == 0 then
        table.insert(w, math.random(0, #w) + 1, pool[math.random(#pool)])
      elseif op == 2 then
        table.remove(w, math.random(#w))
      else
        w[math.random(#w)] = pool[math.random(#pool)]
      end
    end
    local ws = make_text(w, crlf, math.random() < 0.75)
    local guard = 0
    while ws == bs and guard < 20 do
      table.insert(w, pool[math.random(#pool)])
      ws = make_text(w, crlf, math.random() < 0.75)
      guard = guard + 1
    end
    base[i], work[i] = bs, ws
    write(dir .. "/" .. name, bs)
  end
  commit_all(dir, "base")
  for i = 1, N do write(dir .. string.format("/f%04d", i), work[i]) end
  local diff_cmd = {
    "git", "--no-pager", "--literal-pathspecs", "-c", "color.ui=false", "diff",
    "--no-ext-diff", "--no-textconv", "--no-color", "--submodule=short", "--full-index",
    "--src-prefix=a/", "--dst-prefix=b/",
  }
  local all_diff = run(diff_cmd, dir)
  local chunks, current = {}, nil
  for line in (all_diff .. "\n"):gmatch("([^\n]*)\n") do
    if line:find("^diff %-%-git ") then
      current = { line }
      chunks[#chunks + 1] = current
    elseif current then
      current[#current + 1] = line
    end
  end
  local by_path = {}
  for _, c in ipairs(chunks) do
    local path = c[1]:match(" b/(%S+)$")
    if path then by_path[path] = table.concat(c, "\n") .. "\n" end
  end
  local patches, expected = {}, {}
  local count = 0
  for i = 1, N do
    local name = string.format("f%04d", i)
    local d = by_path[name]
    H.ok(d, "no diff for " .. name)
    local parsed = patch.parse(d, 5000)
    local lines = plain_lines(d)
    local changed = {}
    for _, h in ipairs(parse_hunks(lines)) do
      for _, l in ipairs(h.lines) do
        if l.op == "+" or l.op == "-" then changed[#changed + 1] = l.raw end
      end
    end
    H.ok(#changed > 0, "no changed lines for " .. name)
    local selected = {}
    for _ = 1, #changed do
      local raw = changed[math.random(#changed)]
      if math.random() < 0.5 then selected[raw] = true end
    end
    local any = false
    for _ = 1, 20 do
      if next(selected) then any = true break end
      selected[changed[math.random(#changed)]] = true
    end
    H.ok(any)
    local p, problem = patch.build(parsed, selected, "stage", { path = name, header = "plain" })
    H.ok(p, (problem or "") .. " " .. name .. "\n" .. d)
    patches[#patches + 1] = p
    expected[#expected + 1] = expected_stage(base[i], d, selected)
    count = count + 1
  end
  H.eq(count, N)
  git_stdin(dir, table.concat(patches), "apply", "--cached", "--whitespace=nowarn")
  local function check_index(expect)
    local listed = git(dir, "ls-files", "-s", "-z")
    local hashes = {}
    local pos = 1
    while true do
      local z = listed:find("\0", pos, true)
      if not z then break end
      local rec = listed:sub(pos, z - 1)
      local hash, path = rec:match("^%S+ (%x+) %d+\t(.*)$")
      if hash then hashes[path] = hash end
      pos = z + 1
    end
    local query = {}
    for i = 1, N do query[#query + 1] = hashes[string.format("f%04d", i)] .. "\n" end
    local out = git_stdin(dir, table.concat(query), "cat-file", "--batch")
    local at, i = 1, 1
    while i <= N do
      local nl = out:find("\n", at, true)
      local header = out:sub(at, nl - 1)
      local size = tonumber(header:match("%s(%d+)%s*$"))
      local body = out:sub(nl + 1, nl + size)
      at = nl + size + 2
      H.eq(body, expect[i], "index content f" .. string.format("%04d", i))
      i = i + 1
    end
  end
  check_index(expected)
  for i = 1, N do
    H.eq(read(dir .. string.format("/f%04d", i)), work[i], "worktree untouched f" .. i)
  end
  -- Unstage all staged changes again through the reverse transformation.
  local staged_diff = git(dir, "diff", "--cached", "--no-ext-diff", "--no-textconv", "--no-color",
    "--submodule=short", "--full-index", "--src-prefix=a/", "--dst-prefix=b/")
  local unpatches = {}
  local ucur = nil
  local uchunks = {}
  for line in (staged_diff .. "\n"):gmatch("([^\n]*)\n") do
    if line:find("^diff %-%-git ") then
      ucur = { line }
      uchunks[#uchunks + 1] = ucur
    elseif ucur then
      ucur[#ucur + 1] = line
    end
  end
  for _, c in ipairs(uchunks) do
    local path = c[1]:match(" b/(%S+)$")
    if path then
      local d = table.concat(c, "\n") .. "\n"
      local parsed = patch.parse(d, 5000)
      local selected = {}
      for _, h in ipairs(parsed.hunks) do
        for _, l in ipairs(h.lines) do
          if l.op == "+" or l.op == "-" then selected[l.raw] = true end
        end
      end
      local p, problem = patch.build(parsed, selected, "unstage", { path = path, header = "plain" })
      H.ok(p, problem)
      unpatches[#unpatches + 1] = p
    end
  end
  git_stdin(dir, table.concat(unpatches), "apply", "--cached", "--reverse", "--whitespace=nowarn")
  check_index(base)
end
print("random 2000 OK")

---------------------------------------------------------------------------
-- Git through the status view: hunks, regions, stale state and edges
---------------------------------------------------------------------------
do
  local dir = new_repo("edit")
  local function lines(n, prefix)
    local t = {}
    for i = 1, n do t[i] = (prefix or "l") .. i end
    return table.concat(t, "\n") .. "\n"
  end
  write(dir .. "/multi", lines(12))
  write(dir .. "/crlf", "a\r\nb\r\n")
  write(dir .. "/nonl", "a\nb\n")
  write(dir .. "/region", "1\n2\n3\n4\n5\n6\n")
  write(dir .. "/del", "a\nb\nc\n")
  write(dir .. "/oldname", "r1\nr2\nr3\nr4\nr5\n")
  write(dir .. "/mode", "a\n")
  write(dir .. "/bin", "a\0b")
  write(dir .. "/cut", string.rep("a\n", 5200))
  write(dir .. "/changedindex", "x\n")
  write(dir .. "/same", "same\n")
  commit_all(dir, "base")
  local work_multi = lines(12):gsub("l2\n", "TWO\n"):gsub("l10\n", "TEN\n")
  write(dir .. "/multi", work_multi)
  write(dir .. "/crlf", "a\r\nB\r\n")
  write(dir .. "/nonl", "a\nB")
  write(dir .. "/region", "1\nTWO\n3\n4\n5\n6\n")
  write(dir .. "/region", "1\nTWO\n3\n4\nFIVE\n6\n")
  os.remove(dir .. "/del")
  git(dir, "mv", "oldname", "newname")
  write(dir .. "/newname", "r1\nr2\nR3\nr4\nr5\n")
  git(dir, "add", "newname")
  core.file.chmod(dir .. "/mode", 493)
  write(dir .. "/mode", "b\n")
  write(dir .. "/bin", "a\0c")
  write(dir .. "/cut", string.rep("b\n", 5200))
  write(dir .. "/stagednew", "x\ny\nz\n")
  git(dir, "add", "stagednew")
  write(dir .. "/changedindex", "y\n")
  write(dir .. "/untracked", "u\nv\n")
  write(dir .. "/with space", "s\n")

  open_status(dir)
  -- two hunks; stage the first, the cursor stays on the next hunk, unfolded stays
  goto_line("modified   multi")
  press("tab")
  has(H.text(), "@@ -1,5 +1,5 @@")
  has(H.text(), "@@ -7,6 +7,6 @@")
  goto_line("@@ -1,5")
  press("s")
  has(current_line(), "@@ -")
  H.eq(git(dir, "show", ":multi"), work_multi:gsub("TEN\n", "l10\n"))
  H.eq(read(dir .. "/multi"), work_multi)
  has(H.text(), "\n@@ -") -- still unfolded
  -- stage a region of two lines in one hunk, then check the index exactly
  goto_line("modified   region")
  press("tab")
  goto_line("-2")
  H.keys("C-space")
  local buf = H.buf()
  local line_no = buf:byte_to_line(H.point())
  while buf:line_text(line_no):find("^%+TWO") == nil do
    line_no = line_no + 1
  end
  H.view():set_point(buf:line_to_byte(line_no + 1))
  press("s")
  H.eq(git(dir, "show", ":region"), "1\nTWO\n3\n4\n5\n6\n")
  -- CRLF, no newline at end of old or new file, untracked, binary
  goto_line("modified   crlf")
  press("tab")
  goto_line("+B")
  press("s")
  H.eq(git(dir, "show", ":crlf"), "a\r\nB\r\n")
  goto_line("modified   nonl")
  press("tab")
  goto_line("@@ -", "modified   nonl")
  press("s")
  H.eq(git(dir, "show", ":nonl"), "a\nB")
  goto_line("untracked  untracked")
  press("tab")
  goto_line("+u", "untracked  untracked")
  press("s")
  has(H.echo(), "untracked file")
  lacks(git(dir, "diff", "--cached", "--name-only"), "untracked")
  goto_line("modified   bin")
  press("tab")
  goto_line("Binary files")
  press("s")
  has(H.echo(), "Binary files")
  -- deleted file: stage all, then unstage restores the file
  goto_line("deleted    del")
  press("tab")
  goto_line("@@ -", "deleted    del")
  press("s")
  H.eq(git(dir, "ls-files", "--", "del"), "")
  goto_line("deleted    del", "Staged changes")
  press("tab")
  goto_line("@@ -", "deleted    del")
  press("u")
  H.eq(git(dir, "show", ":del"), "a\nb\nc\n")
  -- staged new file: unstage only one added line
  goto_line("new file   stagednew")
  press("tab")
  goto_line("+y", "new file   stagednew")
  H.keys("C-space")
  local b2 = H.buf()
  local n2 = b2:byte_to_line(H.point())
  H.view():set_point(b2:line_to_byte(n2 + 1))
  press("u")
  H.eq(git(dir, "show", ":stagednew"), "x\nz\n")
  -- rename with a change: unstage the content hunk, the rename stays staged
  goto_line("renamed    oldname -> newname")
  press("tab")
  goto_line("@@ -", "renamed    oldname")
  press("u")
  H.eq(git(dir, "show", ":newname"), "r1\nr2\nr3\nr4\nr5\n")
  H.eq(git(dir, "ls-files", "--", "oldname"), "")
  -- mode + content: hunk stages content only; file line stages mode too
  goto_line("modified   mode")
  press("tab")
  goto_line("@@ -", "modified   mode")
  press("s")
  H.eq(git(dir, "show", ":mode"), "b\n")
  H.ok(git(dir, "ls-files", "-s", "--", "mode"):find("^100644 "), "mode not staged by hunk")
  goto_line("modified   mode")
  press("s")
  H.ok(git(dir, "ls-files", "-s", "--", "mode"):find("^100755 "), "mode staged by file line")
  -- a cut diff refuses a hunk that is not fully known
  goto_line("modified   cut")
  press("tab")
  goto_line("@@ -", "modified   cut")
  press("s")
  has(H.echo(), "cut")
  H.eq(git(dir, "show", ":cut"), string.rep("a\n", 5200))
  -- stale file: refused, nothing staged
  goto_line("modified   changedindex")
  press("tab")
  goto_line("@@ -", "modified   changedindex")
  write(dir .. "/changedindex", "z\n")
  press("s")
  has(H.echo(), "changed since")
  H.eq(git(dir, "show", ":changedindex"), "x\n")
  H.eq(read(dir .. "/changedindex"), "z\n")
  H.keys("q")
end

---------------------------------------------------------------------------
-- jj: chosen parts without a terminal
---------------------------------------------------------------------------
if have_jj then
  local dir = tmp .. "/jjchosen"
  jj(tmp, "git", "init", "--colocate", dir)
  local function lines(n)
    local t = {}
    for i = 1, n do t[i] = "line" .. i end
    return table.concat(t, "\n") .. "\n"
  end
  write(dir .. "/f", lines(12))
  write(dir .. "/h", "h0\n")
  write(dir .. "/d", "d0\n")
  write(dir .. "/same", "same\n")
  write(dir .. "/f2", "x\n")
  jj(dir, "describe", "-m", "base")
  jj(dir, "new")
  local fwork = lines(12):gsub("line2\n", "TWO\n"):gsub("line10\n", "TEN\n")
  write(dir .. "/f", fwork)
  write(dir .. "/h", "h1\n")
  write(dir .. "/f2", "changed\n")
  os.remove(dir .. "/d")
  write(dir .. "/g", "new\n")
  local before = {}
  for _, name in ipairs { "f", "h", "f2", "g", "same" } do before[name] = read(dir .. "/" .. name) end

  open_status(dir)
  goto_line("modified   f")
  press("tab")
  goto_line("@@ -1,5", "")
  press("s")
  has(head(), "2 chosen")
  local spans = require("decor").spans(H.buf(), "vcs")
  local seen = false
  for _, sp in ipairs(spans) do
    if sp.face == faces.id("vcs_chosen") then seen = true end
  end
  H.ok(seen, "chosen face")
  press("u")
  lacks(head(), "2 chosen")

  goto_line("@@ -1,5")
  press("s")
  has(head(), "2 chosen")
  press("c")
  H.keys("C-e")
  H.type("chosen message\n")
  press("C-c C-c")
  H.eq(jj(dir, "file", "show", "-r", "@-", "--", "h"), "h0\n")
  H.eq(jj(dir, "file", "show", "-r", "@-", "--", "d"), "d0\n")
  local omitted = run({ "jj", "--no-pager", "--color=never", "file", "show", "-r", "@-", "--", "g" }, dir)
  H.ok(omitted:find("No such path", 1, true), "unselected new file not committed: " .. omitted)
  local committed_f = jj(dir, "file", "show", "-r", "@-", "--", "f")
  local want_f = lines(12):gsub("line2\n", "TWO\n")
  H.eq(committed_f, want_f)
  H.eq(jj(dir, "log", "--no-graph", "-r", "@-", "-T", "description"), "chosen message\n")
  for _, name in ipairs { "f", "h", "f2", "g", "same" } do
    H.eq(read(dir .. "/" .. name), before[name], "working file " .. name)
  end
  H.ok(not core.file.stat(dir .. "/d"), "deleted file stays absent")
  lacks(head(), "2 chosen")

  -- whole file chosen; the untouched and other files stay in the working copy
  open_status(dir)
  goto_line("modified   h")
  press("s")
  has(head(), "1 chosen")
  press("c")
  H.keys("C-e")
  H.type("whole h\n")
  press("C-c C-c")
  H.eq(jj(dir, "file", "show", "-r", "@-", "--", "h"), "h1\n")
  H.eq(read(dir .. "/f"), before.f, "f stays as it was")
  H.eq(read(dir .. "/g"), before.g, "g stays as it was")
  H.eq(read(dir .. "/f2"), before.f2, "f2 stays as it was")

  -- working copy changed after a choice: refuse and keep the choice visible
  open_status(dir)
  goto_line("modified   f2")
  press("tab")
  goto_line("@@ -", "modified   f2")
  press("s")
  has(head(), "2 chosen")
  local before_log = jj(dir, "log", "--no-graph", "-r", "::@-", "-T", "commit_id ++ \"\\n\"")
  write(dir .. "/f2", "changed again\n")
  press("c")
  has(H.echo(), "changed since the choice")
  has(head(), "2 chosen")
  local after_log = jj(dir, "log", "--no-graph", "-r", "::@-", "-T", "commit_id ++ \"\\n\"")
  H.eq(after_log, before_log, "no commit was made")
  H.eq(read(dir .. "/f2"), "changed again\n")
  H.keys("q")
end

if have_jj then
  local function split_content(s)
    local lines, from = {}, 1
    while from <= #s do
      local nl = s:find("\n", from, true)
      if not nl then
        lines[#lines + 1] = { text = s:sub(from), eol = "" }
        break
      end
      local content = s:sub(from, nl - 1)
      local eol = "\n"
      if content:sub(-1) == "\r" then
        content = content:sub(1, -2)
        eol = "\r\n"
      end
      lines[#lines + 1] = { text = content, eol = eol }
      from = nl + 1
    end
    return lines
  end
  local function join_content(lines)
    local out = {}
    for i = 1, #lines do out[i] = lines[i].text .. lines[i].eol end
    return table.concat(out)
  end
  local function copy_map(src)
    local out = {}
    for path, e in pairs(src) do
      local c = {}
      for k, v in pairs(e) do c[k] = v end
      out[path] = c
    end
    return out
  end
  local function same_entry(a, b)
    if not a or not b or a.type ~= b.type then return false end
    if a.type == "file" then return a.content == b.content and a.mode == b.mode end
    if a.type == "symlink" then return a.target == b.target and a.mode == b.mode end
    return false
  end
  local function copy_map_with(P, path, entry)
    local out = copy_map(P)
    if entry then out[path] = entry else out[path] = nil end
    return out
  end
  local fileops = require "fileops"
  local function sync_work(dir, map)
    for _, entry in ipairs(core.file.list(dir) or {}) do
      local name = entry:sub(-1) == "/" and entry:sub(1, -2) or entry
      if name ~= ".jj" and name ~= ".git" then
        fileops.delete(dir .. "/" .. name, { recursive = true })
      end
    end
    local paths = {}
    for path in pairs(map) do paths[#paths + 1] = path end
    table.sort(paths)
    for _, path in ipairs(paths) do
      local e = map[path]
      local dst = dir .. "/" .. path
      local parent = dst:match("^(.*)/[^/]*$")
      if parent then fileops.mkdir_p(parent) end
      if e.type == "symlink" then
        assert(core.file.symlink(e.target, dst))
      else
        write(dst, e.content)
        assert(core.file.chmod(dst, e.mode))
      end
    end
  end
  local function write_entry(dir, path, e)
    local dst = dir .. "/" .. path
    local parent = dst:match("^(.*)/[^/]*$")
    if parent then fileops.mkdir_p(parent) end
    if e.type == "symlink" then
      assert(core.file.symlink(e.target, dst))
    else
      write(dst, e.content)
      assert(core.file.chmod(dst, e.mode))
    end
  end
  local function sync_changes(dir, oldmap, newmap)
    local seen = {}
    for path, e in pairs(oldmap) do
      seen[path] = true
      local ne = newmap[path]
      if not same_entry(e, ne) then
        local dst = dir .. "/" .. path
        if core.file.lstat(dst) then fileops.delete(dst, { recursive = true }) end
        if ne then write_entry(dir, path, ne) end
      end
    end
    for path, ne in pairs(newmap) do
      if not seen[path] then write_entry(dir, path, ne) end
    end
  end
  local function walk_work(dir)
    local out = {}
    local function walk(base, prefix)
      for _, entry in ipairs(core.file.list(base) or {}) do
        local name = entry:sub(-1) == "/" and entry:sub(1, -2) or entry
        if not (prefix == "" and (name == ".jj" or name == ".git")) then
          local path = prefix == "" and name or (prefix .. "/" .. name)
          local full = base .. "/" .. name
          local st = core.file.lstat(full)
          if st.type == "dir" then
            walk(full, path)
          elseif st.type == "symlink" then
            out[path] = { type = "symlink", target = core.file.readlink(full) or "", mode = st.mode }
          else
            out[path] = { type = "file", content = read(full) or "", mode = st.mode }
          end
        end
      end
    end
    walk(dir, "")
    return out
  end
  local function maps_equal(a, b)
    for path, e in pairs(a) do
      if not same_entry(e, b[path]) then return false, path end
    end
    for path in pairs(b) do
      if not a[path] then return false, path end
    end
    return true
  end
  local function jj_diff_paths(dir)
    local out, code = run({ "jj", "--no-pager", "--color=never", "diff", "-r", "@-", "-T",
      [[path ++ "\0"]] }, dir)
    H.eq(code, 0, out)
    local set = {}
    for path in out:gmatch("([^%z]+)%z") do set[path] = true end
    return set
  end
  local function jj_tree_entries(dir)
    local out, code = run({ "jj", "--no-pager", "--color=never", "file", "list", "-r", "@-", "-T",
      [[path ++ "\0" ++ self.file_type() ++ "\0" ++ if(self.executable(), "1", "0") ++ "\0"]] }, dir)
    H.eq(code, 0, out)
    local entries, pos = {}, 1
    while true do
      local z1 = out:find("\0", pos, true)
      if not z1 then break end
      local z2 = out:find("\0", z1 + 1, true)
      local z3 = out:find("\0", z2 + 1, true)
      local path = out:sub(pos, z1 - 1)
      local typ = out:sub(z1 + 1, z2 - 1)
      local exec = out:sub(z2 + 1, z3 - 1)
      entries[path] = { type = typ, exec = exec }
      pos = z3 + 1
    end
    return entries
  end
  local function new_side(text)
    local out = {}
    for _, h in ipairs(parse_hunks(plain_lines(text))) do
      for _, l in ipairs(h.lines) do
        if l.op == " " or l.op == "+" then
          out[#out + 1] = l.content .. (l.marker and "" or "\n")
        end
      end
    end
    return table.concat(out)
  end
  local function jj_fileset(path)
    local escapes = { ["\\"] = "\\\\", ['"'] = '\\"', ["\n"] = "\\n", ["\r"] = "\\r", ["\t"] = "\\t" }
    return 'root-file:"' .. path:gsub('[%c\\"]', function(c)
      return escapes[c] or string.format("\\x%02x", c:byte())
    end) .. '"'
  end
  local function verify_jj_commit(dir, P, C)
    local entries = jj_tree_entries(dir)
    for path, info in pairs(entries) do
      local e = C[path]
      if not e then return false, "extra " .. path end
      if e.type == "file" then
        if info.type ~= "file" or info.exec ~= (e.mode == 493 and "1" or "0") then
          return false, "file meta " .. path
        end
      elseif e.type == "symlink" then
        if info.type ~= "symlink" then return false, "symlink meta " .. path end
      end
    end
    for path in pairs(C) do
      if not entries[path] then return false, "missing " .. path end
    end
    local changed = jj_diff_paths(dir)
    for path, e in pairs(C) do
      if not same_entry(e, P[path]) then
        if not changed[path] then return false, "not changed " .. path end
        if e.type == "file" then
          local out, code = run({ "jj", "--no-pager", "--color=never", "file", "show", "-r", "@-", "--", jj_fileset(path) }, dir)
          if code ~= 0 or out ~= e.content then return false, "content " .. path end
        elseif e.type == "symlink" then
          local out, code = run({ "jj", "--no-pager", "--color=never", "diff", "--git", "-r", "@-", "--", jj_fileset(path) }, dir)
          if code ~= 0 or new_side(out) ~= e.target then return false, "symlink " .. path end
        end
      end
    end
    for path in pairs(changed) do
      if same_entry(P[path], C[path]) then return false, "unexpected change " .. path end
    end
    return true
  end
  local function jj_commit_ui(message)
    press("c")
    H.keys("C-e")
    H.type(message .. "\n")
    press("C-c C-c")
  end

  local orig_start = proc.start
  local hook_action = nil
  local tracked_prep = nil
  local last_prep = nil
  local orig_tmpname = os.tmpname
  os.tmpname = function()
    local path = orig_tmpname()
    tracked_prep = path
    return path
  end
  proc.start = function(opts)
    if hook_action and opts.cmd and opts.cmd[1] == "jj" and opts.cmd[4] == "commit" and opts.cmd[5] == "-i" then
      last_prep = tracked_prep
      local st = tracked_prep and core.file.lstat(tracked_prep)
      H.ok(st and st.type == "dir", "prepared directory exists")
      H.eq(st.mode, 448, "prepared directory is 0700")
      if hook_action.kind == "late_chosen" then
        write(hook_action.path, hook_action.content)
      elseif hook_action.kind == "late_new" then
        write(hook_action.path, hook_action.content)
      elseif hook_action.kind == "kill_editor" then
        for i = 1, #opts.cmd do
          if opts.cmd[i] == "--config" and opts.cmd[i + 1]:find("^ui%.diff%-editor=") then
            opts.cmd[i + 1] = [=[ui.diff-editor=["/bin/sh", "-c", "kill -9 $$"]]=]
          end
        end
      end
      hook_action = nil
    end
    return orig_start(opts)
  end

  -- A chosen symlink and an executable file.
  do
    local dir = tmp .. "/jjedges"
    jj(tmp, "git", "init", "--colocate", dir)
    write(dir .. "/exe", "x\n")
    assert(core.file.chmod(dir .. "/exe", 420))
    assert(core.file.symlink("exe", dir .. "/link"))
    jj(dir, "describe", "-m", "base")
    jj(dir, "new")
    P = { exe = { type = "file", content = "x\n", mode = 420 },
      link = { type = "symlink", target = "exe", mode = 511 } }
    write(dir .. "/exe", "y\n")
    assert(core.file.chmod(dir .. "/exe", 493))
    core.file.remove(dir .. "/link")
    assert(core.file.symlink("/bin/sh", dir .. "/link"))
    open_status(dir)
    goto_line("modified   exe")
    press("s")
    goto_line("modified   link")
    press("s")
    has(head(), "2 chosen")
    jj_commit_ui("chosen link")
    local C = copy_map(P)
    C.exe = { type = "file", content = "y\n", mode = 493 }
    C.link = { type = "symlink", target = "/bin/sh", mode = 511 }
    local ok, why = verify_jj_commit(dir, P, C)
    H.ok(ok, tostring(why))
    local wok, wpath = maps_equal(walk_work(dir), C)
    H.ok(wok, "working status " .. tostring(wpath))
    H.keys("q")
  end

  -- A chosen copy: the file it was copied from stays in the commit as it was.
  do
    local dir = tmp .. "/jjcopy"
    jj(tmp, "git", "init", "--colocate", dir)
    write(dir .. "/src", "a\nb\nc\nd\ne\n")
    jj(dir, "describe", "-m", "base")
    jj(dir, "new")
    P = { src = { type = "file", content = "a\nb\nc\nd\ne\n", mode = 420 } }
    write(dir .. "/copy", "a\nb\nc\nd\ne\n")
    write(dir .. "/src", "a\nb\nc\nd\ne\nx\n")
    open_status(dir)
    goto_line("copied")
    press("s")
    jj_commit_ui("chosen copy")
    local C = copy_map(P)
    C.copy = { type = "file", content = "a\nb\nc\nd\ne\n", mode = 420 }
    local ok, why = verify_jj_commit(dir, P, C)
    H.ok(ok, tostring(why))
    H.eq(read(dir .. "/src"), "a\nb\nc\nd\ne\nx\n", "the source keeps its change")
    H.keys("q")
  end

  -- Chosen file changed between cub's check and jj's snapshot: refused, choice kept.
  do
    local dir = tmp .. "/jjlate"
    jj(tmp, "git", "init", "--colocate", dir)
    write(dir .. "/f", "v0\n")
    jj(dir, "describe", "-m", "base")
    jj(dir, "new")
    write(dir .. "/f", "v1\n")
    open_status(dir)
    goto_line("modified   f")
    press("tab")
    goto_line("@@ -", "modified   f")
    press("s")
    has(head(), "2 chosen")
    hook_action = { kind = "late_chosen", path = dir .. "/f", content = "late\n" }
    jj_commit_ui("late message")
    has(H.echo(), "changed since the choice")
    H.eq(read(dir .. "/f"), "late\n")
    H.eq(jj(dir, "log", "--no-graph", "-r", "@-", "-T", "description"), "base\n")
    H.ok(last_prep and core.file.stat(last_prep) == nil, "prepared directory removed after error")
    H.keys("C-c C-k")
    press("y")
    has(head(), "2 chosen")
    H.keys("q")
  end

  -- A new unchosen file created between check and snapshot stays out of the commit.
  do
    local dir = tmp .. "/jjlateu"
    jj(tmp, "git", "init", "--colocate", dir)
    write(dir .. "/h", "h0\n")
    jj(dir, "describe", "-m", "base")
    jj(dir, "new")
    write(dir .. "/h", "h1\n")
    open_status(dir)
    goto_line("modified   h")
    press("s")
    has(head(), "1 chosen")
    hook_action = { kind = "late_new", path = dir .. "/late.txt", content = "late\n" }
    jj_commit_ui("late new")
    H.eq(run({ "jj", "--no-pager", "--color=never", "file", "show", "-r", "@-", "--", "late.txt" }, dir):match("No such path") ~= nil, true)
    H.eq(jj(dir, "file", "show", "-r", "@-", "--", "h"), "h1\n")
    H.eq(read(dir .. "/late.txt"), "late\n")
    H.eq(read(dir .. "/h"), "h1\n")
    H.ok(last_prep and core.file.stat(last_prep) == nil, "prepared directory removed")
    H.keys("q")
  end

  -- Editor killed: nothing committed, nothing lost, choice stays, temp removed.
  do
    local dir = tmp .. "/jjkilled"
    jj(tmp, "git", "init", "--colocate", dir)
    write(dir .. "/k", "k0\n")
    jj(dir, "describe", "-m", "base")
    jj(dir, "new")
    write(dir .. "/k", "k1\n")
    open_status(dir)
    goto_line("modified   k")
    press("s")
    has(head(), "1 chosen")
    hook_action = { kind = "kill_editor" }
    jj_commit_ui("killed editor")
    H.eq(jj(dir, "log", "--no-graph", "-r", "@-", "-T", "description"), "base\n")
    H.eq(read(dir .. "/k"), "k1\n")
    H.ok(last_prep and core.file.stat(last_prep) == nil, "prepared directory removed after kill")
    H.keys("C-c C-k")
    press("y")
    has(head(), "1 chosen")
    H.keys("q")
  end

  -- User jj diff-editor, init.lua and state directory must not interfere.
  do
    local dir = tmp .. "/jjiso"
    jj(tmp, "git", "init", "--colocate", dir)
    write(dir .. "/j", "j0\n")
    jj(dir, "describe", "-m", "base")
    jj(dir, "new")
    write(dir .. "/j", "j1\n")
    local cfg = read(tmp .. "/jjconfig.toml")
    write(tmp .. "/jjconfig.toml", cfg .. '\n[ui]\ndiff-editor = ["/bin/false"]\n[merge-tools.cub-helper]\nprogram = "/bin/false"\n')
    mkdir(tmp .. "/home/cub")
    write(tmp .. "/home/cub/init.lua", 'local f=io.open("' .. tmp .. '/init-touched","wb"); if f then f:write("x"); f:close() end\n')
    ffi.C.setenv("CUB_STATE_DIR", tmp .. "/state", 1)
    open_status(dir)
    goto_line("modified   j")
    press("s")
    has(head(), "1 chosen")
    hook_action = { kind = "none" }
    jj_commit_ui("iso commit")
    H.eq(jj(dir, "file", "show", "-r", "@-", "--", "j"), "j1\n")
    H.ok(core.file.stat(tmp .. "/init-touched") == nil, "user init.lua not loaded")
    H.ok(core.file.stat(tmp .. "/state") == nil, "state directory not touched")
    H.ok(last_prep and core.file.stat(last_prep) == nil, "prepared directory removed")
    ffi.C.setenv("CUB_STATE_DIR", "", 1)
    write(tmp .. "/jjconfig.toml", cfg)
    H.keys("q")
  end

  -- Conflicts refuse a chosen commit and keep the choice.
  do
    local dir = tmp .. "/jjconflict"
    jj(tmp, "git", "init", "--colocate", dir)
    write(dir .. "/f", "base\n")
    jj(dir, "commit", "-m", "base")
    write(dir .. "/f", "one\n")
    jj(dir, "commit", "-m", "one")
    jj(dir, "new", 'description(substring:"base")')
    write(dir .. "/f", "two\n")
    jj(dir, "commit", "-m", "two")
    jj(dir, "new", 'description(substring:"one")', 'description(substring:"two")')
    write(dir .. "/g", "g1\n")
    open_status(dir)
    goto_line("new file   g")
    press("s")
    has(head(), "1 chosen")
    local before = jj(dir, "log", "--no-graph", "-r", "::@-", "-T", "commit_id ++ \"\\n\"")
    press("c")
    has(H.echo(), "Resolve the conflicts first")
    H.ok(head():find("1 chosen", 1, true), "choice stays visible")
    H.eq(jj(dir, "log", "--no-graph", "-r", "::@-", "-T", "commit_id ++ \"\\n\""), before)
    H.eq(read(dir .. "/g"), "g1\n")
    H.keys("q")
  end
  -- Randomized: 60 real jj commits (15 in scripts/test.sh) with random files and part choices.
  do
    math.randomseed(424242)
    local dir = tmp .. "/jjrandom"
    jj(tmp, "git", "init", "--colocate", dir)
    local function make_lines(n, prefix, crlf, final_nl)
      local nl = crlf and "\r\n" or "\n"
      local out = {}
      for i = 1, n do out[i] = prefix .. i end
      local s = table.concat(out, nl)
      if n > 0 and final_nl then s = s .. nl end
      return s
    end
    local P = {
      ["base one"] = { type = "file", content = make_lines(12, "l", false, true), mode = 420 },
      ["sp ace"] = { type = "file", content = make_lines(12, "s", true, true), mode = 420 },
      ["quo\"te"] = { type = "file", content = make_lines(12, "q", false, false), mode = 420 },
      ["-dash"] = { type = "file", content = "#!/bin/sh\necho hi\n", mode = 493 },
      ["ünï"] = { type = "file", content = "", mode = 420 },
      ["link ü"] = { type = "symlink", target = "base one", mode = 511 },
      ["empty"] = { type = "file", content = "", mode = 420 },
      ["a b"] = { type = "file", content = make_lines(14, "ab", false, true), mode = 420 },
    }
    sync_work(dir, P)
    jj(dir, "describe", "-m", "base")
    jj(dir, "new")
    local pool = { "new one", "new\"quote", "-newdash", "nëw", "new empty", "renamed file", "new space", "new ü" }
    local function ccopy(e)
      if not e then return nil end
      local c = {}
      for k, v in pairs(e) do c[k] = v end
      return c
    end
    local function sorted_keys(t)
      local ks = {}
      for k in pairs(t) do ks[#ks + 1] = k end
      table.sort(ks)
      return ks
    end
    local function new_name(W, used, i)
      for j = 1, #pool + 4 do
        local base = pool[(i + j) % #pool + 1]
        local name = base
        while P[name] or W[name] or used[name] do name = name .. j end
        if not P[name] and not W[name] and not used[name] then return name end
      end
      error("no free name")
    end
    local function open_status_fast(repo)
      window.delete_others()
      local b = buffer.get("*scratch*") or buffer.new("*scratch*")
      window.set_buffer(window.current(), b)
      local marker = buffer.new("probe", { path = repo .. "/probe" })
      window.set_buffer(window.current(), marker)
      H.keys("C-x g")
      idle()
      buffer.kill(marker)
      H.ok(H.buf().vcs, "no status buffer: " .. tostring(H.echo()))
      window.delete_others()
      return H.text()
    end
    local function anchor(word, path)
      return "  " .. string.format("%-11s", word) .. path
    end
    local function pick_regular(map, used, min_lines)
      local cand = {}
      for _, path in ipairs(sorted_keys(map)) do
        local e = map[path]
        if not used[path] and e.type == "file" and #split_content(e.content) >= min_lines then
          cand[#cand + 1] = path
        end
      end
      if #cand == 0 then return nil end
      return cand[math.random(#cand)]
    end
    for iter = 1, os.getenv("CUB_TEST_QUICK") and 15 or 60 do
      local W = copy_map(P)
      local used = {}
      local items = {}
      local kinds = { "modify", "modify", "hunk", "hunk", "line", "line", "new", "newempty",
        "delete", "mode", "symlink", "rename" }
      local want = math.random() < 0.25 and 3 or math.random(1, 2)
      local function used_any(path) return used[path] end
      for item_i = 1, want do
        local kind = kinds[math.random(#kinds)]
        local item = nil
        if kind == "hunk" or kind == "line" then
          local minl = kind == "hunk" and 10 or 5
          local path = pick_regular(P, used, minl)
          if path then
            local base = P[path]
            local bl = split_content(base.content)
            local wl, el = {}, {}
            for j = 1, #bl do
              wl[j] = { text = bl[j].text, eol = bl[j].eol }
              el[j] = { text = bl[j].text, eol = bl[j].eol }
            end
            if kind == "hunk" then
              local i1, i2 = 2, #bl - 1
              local n1 = "HN" .. iter .. "_" .. item_i .. "_a"
              local n2 = "HN" .. iter .. "_" .. item_i .. "_b"
              wl[i1].text, wl[i2].text = n1, n2
              local pick = math.random(1, 2)
              local idx = pick == 1 and i1 or i2
              el[idx].text = pick == 1 and n1 or n2
              local work_entry = ccopy(base)
              work_entry.content = join_content(wl)
              local expect = ccopy(base)
              expect.content = join_content(el)
              item = { type = "hunk", path = path, old_text = bl[idx].text,
                work_entry = work_entry, expect_entry = expect }
            else
              local idx = math.random(2, #bl - 1)
              local ntext = "LN" .. iter .. "_" .. item_i
              wl[idx].text = ntext
              local work_entry = ccopy(base)
              work_entry.content = join_content(wl)
              local expected = {}
              for j = 1, #bl do
                expected[j] = { text = bl[j].text, eol = bl[j].eol }
              end
              local only = math.random() < 0.5
              if only then
                table.insert(expected, idx + 1, { text = ntext, eol = bl[idx].eol })
              else
                expected[idx].text = ntext
              end
              local expect = ccopy(base)
              expect.content = join_content(expected)
              item = { type = "line", path = path, old_text = bl[idx].text,
                new_text = ntext, select_only = only, work_entry = work_entry, expect_entry = expect }
            end
          end
        elseif kind == "new" or kind == "newempty" then
          local path = new_name(W, used, item_i)
          local content = ""
          if kind == "new" then
            content = make_lines(math.random(0, 6), "NW" .. iter .. "_" .. item_i .. "_",
              math.random() < 0.3, math.random() < 0.7)
          end
          local entry = { type = "file", content = content, mode = math.random() < 0.5 and 493 or 420 }
          item = { type = "whole", path = path, entry = entry, word = "new file" }
        elseif kind == "mode" then
          local path = pick_regular(P, used, 0)
          if path then
            local old = P[path]
            local entry = ccopy(old)
            entry.mode = old.mode == 493 and 420 or 493
            item = { type = "whole", path = path, entry = entry, word = "modified" }
          end
        elseif kind == "delete" then
          local path
          for _, p in ipairs(sorted_keys(P)) do
            if not used[p] then path = p break end
          end
          if path then
            item = { type = "whole", path = path, entry = false, word = "deleted" }
          end
        elseif kind == "symlink" then
          local path = nil
          for _, p in ipairs(sorted_keys(P)) do
            if not used[p] and P[p].type == "symlink" then path = p break end
          end
          if not path then path = new_name(W, used, item_i) end
          local target = sorted_keys(P)[math.random(#sorted_keys(P))]
          if P[path] and P[path].type == "symlink" and P[path].target == target then
            target = target .. "2"
          end
          item = { type = "whole", path = path, entry = { type = "symlink", target = target, mode = 511 },
            word = P[path] and "modified" or "new file" }
        elseif kind == "rename" then
          local path
          for _, p in ipairs(sorted_keys(P)) do
            if not used[p] and P[p].type == "file" then path = p break end
          end
          if path then
            local newp = new_name(W, used, item_i)
            local entry = ccopy(P[path])
            item = { type = "rename", old = path, new = newp, entry = entry }
            used[newp] = true
          end
        else -- modify whole
          local path = pick_regular(P, used, 0)
          if path then
            local old = P[path]
            local entry = ccopy(old)
            entry.content = make_lines(math.random(0, 7), "MW" .. iter .. "_" .. item_i .. "_",
              math.random() < 0.35, math.random() < 0.75)
            if entry.content == old.content then entry.content = entry.content .. "x\n" end
            if math.random() < 0.2 then entry.mode = old.mode == 493 and 420 or 493 end
            item = { type = "whole", path = path, entry = entry, word = "modified" }
          end
        end
        if not item then
          local path = new_name(W, used, item_i)
          local entry = { type = "file", content = "fallback" .. iter .. "\n", mode = 420 }
          item = { type = "whole", path = path, entry = entry, word = "new file" }
        end
        if item.type == "rename" then
          used[item.old], used[item.new] = true, true
          W[item.old] = nil
          W[item.new] = ccopy(item.entry)
        elseif item.type == "whole" then
          used[item.path] = true
          if item.entry == false then W[item.path] = nil else W[item.path] = ccopy(item.entry) end
        else
          used[item.path] = true
          W[item.path] = ccopy(item.work_entry)
        end
        items[#items + 1] = item
      end
      local any_chosen = false
      for _, it in ipairs(items) do
        it.chosen = math.random() < 0.6
        if it.chosen then any_chosen = true end
      end
      if not any_chosen then items[math.random(#items)].chosen = true end
      local C = copy_map(P)
      for _, it in ipairs(items) do
        if it.chosen then
          if it.type == "rename" then
            C[it.old] = nil
            C[it.new] = ccopy(it.entry)
          elseif it.type == "whole" then
            if it.entry == false then C[it.path] = nil else C[it.path] = ccopy(it.entry) end
          else
            C[it.path] = ccopy(it.expect_entry)
          end
        end
      end

      sync_changes(dir, P, W)
      local status_text = open_status_fast(dir)
      local status_buf = H.buf()
      local function mark_item(it)
        if it.type == "rename" then
          local renamed = anchor("renamed", it.old .. " -> " .. it.new)
          if H.text():find(renamed, 1, true) then
            goto_line(renamed)
            press("s")
          else
            goto_line(anchor("deleted", it.old))
            press("s")
            goto_line(anchor("new file", it.new))
            press("s")
          end
        elseif it.type == "whole" then
          goto_line(anchor(it.word, it.path))
          press("s")
        elseif it.type == "hunk" then
          local a = anchor("modified", it.path)
          goto_line(a)
          press("tab")
          goto_line("-" .. it.old_text, a)
          press("s")
        else
          local a = anchor("modified", it.path)
          goto_line(a)
          press("tab")
          if it.select_only then
            goto_line("+" .. it.new_text, a)
            H.keys("C-space")
            local b = H.buf()
            local ln = b:byte_to_line(H.point())
            local pos = (ln + 1 < b:line_count()) and b:line_to_byte(ln + 1) or b:len()
            H.view():set_point(pos)
          else
            goto_line("-" .. it.old_text, a)
            H.keys("C-space")
            goto_line("+" .. it.new_text, a)
            local b = H.buf()
            local ln = b:byte_to_line(H.point())
            local pos = (ln + 1 < b:line_count()) and b:line_to_byte(ln + 1) or b:len()
            H.view():set_point(pos)
          end
          press("s")
        end
      end
      for _, it in ipairs(items) do
        if it.chosen then mark_item(it) end
      end
      if status_text then has(head(), " chosen") end
      jj_commit_ui("random commit " .. iter)
      local ok, why = verify_jj_commit(dir, P, C)
      H.ok(ok, "commit " .. iter .. ": " .. tostring(why))
      local wok, wpath = maps_equal(walk_work(dir), W)
      H.ok(wok, "working copy " .. iter .. ": " .. tostring(wpath))
      sync_changes(dir, W, C)
      P = C
      if status_buf and status_buf.alive then
        if H.buf() == status_buf then H.keys("q") end
        buffer.kill(status_buf)
      end
    end
    H.keys("q")
  end
  proc.start = orig_start
  os.tmpname = orig_tmpname
end

-- Regression: staging a hunk moves point to the next remaining hunk header.
do
  local dir = new_repo("next_hunk")
  local lines = {}
  for i = 1, 30 do lines[i] = "line " .. i end
  write(dir .. "/m.txt", table.concat(lines, "\n") .. "\n")
  commit_all(dir, "base")
  lines[2] = "LINE TWO"
  lines[28] = "LINE TWENTY-EIGHT"
  write(dir .. "/m.txt", table.concat(lines, "\n") .. "\n")
  open_status(dir)
  goto_line("modified   m.txt")
  press("tab")
  goto_line("+LINE TWO")
  press("s")
  local cur = current_line()
  H.ok(cur:find("^@@ ", 1) ~= nil and cur:find("%+25,", 1) ~= nil,
    "cursor moved to next hunk header after staging hunk 1, got: " .. tostring(cur))
  H.keys("q")
end

no_hook_errors("in the end")
local out, code = run({ "rm", "-rf", tmp })
H.ok(code == 0, out)
print("test_vcs_hunks OK")
