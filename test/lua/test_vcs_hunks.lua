-- Hunks and line selections: Git partial staging and jj chosen parts.
local H = dofile("test/lua/helpers.lua")
local core = require "core"
local ffi = core.ffi
local proc = require "proc"
local buffer = require "buffer"
local window = require "window"
local vcs = require "vcs"
local patch = require "vcs.patch"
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

no_hook_errors("in the end")
local out, code = run({ "rm", "-rf", tmp })
H.ok(code == 0, out)
print("test_vcs_hunks OK")
