-- cmd.dired_tools: shell commands, differences, compression, search and replace in Dired.
jit.off()
local H = dofile("test/lua/helpers.lua")
local ffi = require "ffi"
local core = require "core"
local buffer = require "buffer"
local window = require "window"
local echo = require "echo"
local prompt = require "prompt"
local proc = require "proc"
local timer = require "timer"
local undo = require "undo"
local dired = require "dired"
local tools = require "cmd.dired_tools"
local cmd_dired = require "cmd.dired"

pcall(ffi.cdef, "int setenv(const char* name, const char* value, int overwrite);")

local root
do
  local p = assert(io.popen("mktemp -d /tmp/cub-dired-tools.XXXXXX"))
  root = assert(p:read("*l"))
  p:close()
end

local function quote(s) return "'" .. s:gsub("'", "'\\''") .. "'" end
local function sh(cmd) assert(os.execute(cmd .. " >/dev/null 2>&1") == 0, cmd) end
local function spit(path, text)
  local f = assert(io.open(path, "wb"))
  f:write(text)
  f:close()
end
local function slurp(path)
  local f = io.open(path, "rb")
  if not f then return nil end
  local s = f:read("*a")
  f:close()
  return s
end
local function exists(path) return core.file.lstat(path) ~= nil end
local function has(text, part, msg)
  H.ok(text:find(part, 1, true), (msg or "missing text") .. ": " .. part .. "\nin:\n" .. text)
end

local NAMES = { "a b.txt", "new\nline.txt", "qu'ote.txt", "-dash.txt", "\195\188n\195\175.txt" }

local function fresh(dir, files)
  local path = root .. "/" .. dir
  sh("mkdir -p " .. quote(path))
  for name, text in pairs(files or {}) do spit(path .. "/" .. name, text) end
  local buf = cmd_dired.open_dir(path)
  window.delete_others(window.current())
  return buf, path
end

local function tricky(dir)
  local files = {}
  for i, name in ipairs(NAMES) do files[name] = "content " .. i .. "\n" end
  return fresh(dir, files)
end

local function to(name)
  local buf = H.buf()
  local line = assert(dired.line_of(buf, name), "not listed: " .. name)
  H.view():set_point((dired.name_range(buf, line)))
end

local function mark(...)
  local buf = H.buf()
  local wanted = {}
  for _, name in ipairs { ... } do wanted[name] = true end
  local n = 0
  for _, e in ipairs(dired.entries(buf)) do
    dired.set_mark(buf, e, wanted[e.name] and "*" or nil)
    if wanted[e.name] then n = n + 1 end
  end
  H.eq(n, select("#", ...), "all names listed")
end

local function answer(text)
  H.ok(prompt.active(), "a prompt is open; echo: " .. tostring(echo.last))
  H.type(text)
  H.keys("enter")
end

local function wait() H.ok(proc.wait(nil, 30000), "programs ended") end

local function pump_timers()
  local guard = 0
  while timer.pending() > 0 and guard < 500 do
    timer.fire(core.sys.now() + 10)
    guard = guard + 1
  end
end

local function output(name) return assert(buffer.get(name or "*Shell Output*")):text() end

local function no_temps(dir)
  for _, name in ipairs(core.file.list(dir)) do
    H.ok(not name:find("^%.cub%-tmp"), "temporary left behind: " .. name)
  end
end

local function run()
  -------------------------------------------------------------------------
  -- Shell commands
  local dbuf, dir = tricky("shell")
  mark(unpack(NAMES))
  H.type("!")
  answer("cat --")
  wait()
  for i = 1, #NAMES do has(output(), "content " .. i .. "\n", "appended names") end
  has(output(), "Shell command finished")
  H.eq(buffer.current(), dbuf, "Dired stays selected")

  H.type("!")
  answer("printf '<%s>' * ; echo end")
  wait()
  for _, name in ipairs(NAMES) do
    has(output(), "<" .. (name:sub(1, 1) == "-" and "./" or "") .. name .. ">", "* form")
  end

  H.type("!")
  answer("printf '[%s]\\n' ?")
  wait()
  for _, name in ipairs(NAMES) do
    has(output(), "[" .. (name:sub(1, 1) == "-" and "./" or "") .. name .. "]\n", "? form")
  end
  H.eq(select(2, output():gsub("%]\n", "")), #NAMES, "? runs once per file")

  H.type("!")
  answer("echo * ?")
  H.eq(echo.last, "Use either * or ?, not both")

  -- A failing command shows its status and the listing is read again.
  to("a b.txt")
  H.type("U")
  H.type("!")
  answer("touch made-by-command; false")
  wait()
  has(output(), "exited with status 1")
  H.ok(dired.line_of(dbuf, "made-by-command"), "listing refreshed")

  -- Stopping, and two at once.
  to("a b.txt")
  H.type("!")
  answer("sleep 30 #")
  H.type("!")
  answer("sleep 30 #")
  H.ok(buffer.get("*Shell Output*<2>"), "second command has its own buffer")
  H.keys("C-c C-k")
  wait()
  has(output(), "Shell command stopped")
  has(output("*Shell Output*<2>"), "Shell command stopped")

  -- & opens no window before there is output.
  window.delete_others(window.current())
  H.type("&")
  answer("true")
  wait()
  H.eq(#window.list(), 1, "& stays hidden without output")
  H.type("&")
  answer("echo")
  wait()
  H.eq(#window.list(), 2, "& shows output")

  -- History.
  H.type("!")
  H.keys("M-p")
  has(H.minibuffer(), "echo", "history")
  H.keys("C-g")

  -- A count takes entries from point.
  local first = dired.entries(dbuf)[1].name
  to(first)
  H.keys("C-u")
  H.type("2!")
  has(H.minibuffer(), "2 files", "count from point")
  H.keys("C-g")

  -------------------------------------------------------------------------
  -- Differences
  local lines = {}
  for i = 1, 40 do lines[i] = "line " .. i end
  local old = table.concat(lines, "\n") .. "\n"
  lines[3], lines[30] = "changed three", "changed thirty"
  local new = table.concat(lines, "\n") .. "\n"
  local _, ddir = fresh("diff", {
    ["-dash.txt"] = old, ["a b.txt"] = new, ["qu'ote"] = new, ["qu'ote~"] = old,
    ["b1"] = "a\0b", ["b2"] = "a\0c", ["b3"] = "a\0b",
  })
  local function check_diff()
    local text = output("*Diff*")
    has(text, "@@ -1,6 +1,6 @@")
    has(text, "@@ -27,7 +27,7 @@")
    has(text, "-line 3\n")
    has(text, "+changed three\n")
    has(text, "+changed thirty\n")
    H.ok(not text:find("line 20", 1, true), "only three lines of context")
  end
  -- The mark's file is offered only while the mark is active, and only a file.
  do
    local window_text = function() return H.minibuffer():match("with: (.*)$") end
    local function offered()
      H.type("=")
      local got = window_text()
      H.keys("C-g")
      return got
    end
    to("qu'ote")
    H.keys("C-space")
    to("a b.txt")
    H.eq(offered(), ddir .. "/qu'ote", "the file at the active mark")
    H.keys("C-g")
    H.eq(offered(), ddir .. "/", "a mark left behind is not offered")
    assert(core.file.mkdir(ddir .. "/sub", 448))
    H.keys("g")
    to("sub")
    H.keys("C-space")
    to("a b.txt")
    H.eq(offered(), ddir .. "/", "a directory is not offered")
    H.keys("C-g")
    assert(core.file.rmdir(ddir .. "/sub"))
    H.keys("g")
  end
  mark("-dash.txt")
  to("a b.txt")
  H.type("=")
  H.eq(H.minibuffer(), "Diff a b.txt with: " .. ddir .. "/-dash.txt", "the marked file is offered")
  H.keys("enter")
  check_diff()
  H.eq(buffer.current().name, "*Diff*")
  local at = H.point()
  H.type("n")
  H.ok(H.point() > at, "n goes to the next hunk")
  H.type("p")
  H.eq(H.point(), at, "p goes back")
  -- RET on the changed line visits it in the new file.
  H.view():set_point((H.text():find("+changed thirty", 1, true)))
  H.keys("enter")
  H.eq(H.buf().path, ddir .. "/a b.txt")
  H.eq(H.buf():byte_to_line(H.point()), 29)

  window.set_buffer(window.current(), cmd_dired.open_dir(ddir))
  window.delete_others(window.current())
  H.type("U")
  to("qu'ote")
  H.type("=")
  H.keys("enter") -- the backup
  check_diff()

  -- Large files go through the diff program.
  local limit = tools.DIFF_PROGRAM_BYTES
  tools.DIFF_PROGRAM_BYTES = 0
  window.set_buffer(window.current(), cmd_dired.open_dir(ddir))
  buffer.kill(buffer.get("*Diff*"))
  to("qu'ote")
  H.type("=")
  H.keys("enter")
  wait()
  check_diff()
  tools.DIFF_PROGRAM_BYTES = limit

  window.set_buffer(window.current(), cmd_dired.open_dir(ddir))
  window.delete_others(window.current())
  to("b1")
  mark("b2")
  H.type("=")
  H.keys("enter")
  wait()
  H.eq(echo.last, "Binary files differ")
  mark("b3")
  H.type("=")
  H.keys("enter")
  wait()
  H.eq(echo.last, "Binary files are identical")

  -------------------------------------------------------------------------
  -- Compression
  local cbuf, cdir = tricky("compress")
  for i, name in ipairs(NAMES) do
    to(name)
    H.type("Z")
    wait()
    H.ok(exists(cdir .. "/" .. name .. ".gz") and not exists(cdir .. "/" .. name), "compressed " .. name)
    to(name .. ".gz")
    H.type("Z")
    wait()
    H.ok(not exists(cdir .. "/" .. name .. ".gz"), "uncompressed " .. name)
    H.eq(slurp(cdir .. "/" .. name), "content " .. i .. "\n")
  end

  -- Existing targets are kept unless the question says otherwise.
  spit(cdir .. "/a b.txt.gz", "precious")
  dired.refresh(cbuf)
  to("a b.txt")
  H.type("Z")
  H.ok(prompt.active(), "asks before overwriting")
  H.type("n")
  wait()
  H.eq(slurp(cdir .. "/a b.txt.gz"), "precious")
  H.ok(exists(cdir .. "/a b.txt"))
  H.type("Z")
  H.type("y")
  wait()
  H.ok(slurp(cdir .. "/a b.txt.gz") ~= "precious" and not exists(cdir .. "/a b.txt"), "overwritten")
  to("a b.txt.gz")
  H.type("Z")
  wait()

  -- Every format, packed from the marks and unpacked into a directory of its own.
  for _, ending in ipairs { "tar.gz", "tar.xz", "tar.zst", "zip", "7z" } do
    local archive = "-p ack." .. ending
    mark(unpack(NAMES))
    H.type("c")
    answer(archive)
    wait()
    H.ok(exists(cdir .. "/" .. archive), "packed " .. ending .. ": " .. tostring(echo.last))
    H.type("U")
    to(archive)
    H.type("Z")
    wait()
    for i, name in ipairs(NAMES) do
      H.eq(slurp(cdir .. "/-p ack/" .. name), "content " .. i .. "\n", ending .. " " .. name)
    end
    H.ok(exists(cdir .. "/" .. archive), "archive kept")
    to(archive)
    H.type("Z")
    H.ok(prompt.active(), "asks before replacing the directory")
    H.type("n")
    sh("rm -rf " .. quote(cdir .. "/-p ack") .. " " .. quote(cdir .. "/" .. archive))
    dired.refresh(cbuf)
    no_temps(cdir)
  end

  -- A directory to .tar.gz and back.
  sh("mkdir " .. quote(cdir .. "/my dir"))
  spit(cdir .. "/my dir/-in side", "inside\n")
  dired.refresh(cbuf)
  to("my dir")
  H.type("Z")
  wait()
  H.ok(exists(cdir .. "/my dir.tar.gz") and exists(cdir .. "/my dir"))
  sh("rm -rf " .. quote(cdir .. "/my dir"))
  dired.refresh(cbuf)
  to("my dir.tar.gz")
  H.type("Z")
  wait()
  H.eq(slurp(cdir .. "/my dir/-in side"), "inside\n", "no second directory of the same name")

  -- Failure and stopping leave nothing behind.
  spit(cdir .. "/broken.gz", "not gzip at all")
  dired.refresh(cbuf)
  to("broken.gz")
  H.type("Z")
  wait()
  has(echo.last, "gzip")
  H.ok(exists(cdir .. "/broken.gz") and not exists(cdir .. "/broken"))
  no_temps(cdir)
  to("a b.txt")
  H.type("Z")
  H.keys("C-c C-k")
  wait()
  H.eq(echo.last, "Stopped")
  H.ok(exists(cdir .. "/a b.txt") and not exists(cdir .. "/a b.txt.gz"))
  no_temps(cdir)

  -- Evil archives.
  local ebuf, edir = fresh("evil/in", { x = "evil\n" })
  sh("cd " .. quote(edir) .. " && tar -cf evil.tar --transform 's,^x,../x,' -P x && rm x")
  dired.refresh(ebuf)
  to("evil.tar")
  H.type("Z")
  wait()
  has(echo.last, "\"..\"")
  H.ok(not exists(root .. "/evil/x") and not exists(edir .. "/evil") and not exists(edir .. "/x"))
  no_temps(edir)
  H.ok(tools.unsafe_member { "/etc/passwd" }, "absolute names")
  H.ok(tools.unsafe_member { "a/../../b" }, "dot dot inside")
  H.ok(tools.unsafe_member { "link", "link/x" }, "members below a link")
  H.ok(tools.unsafe_member { "link", "link/" }, "a directory over a link")
  H.eq(tools.unsafe_member { "d/", "d/x", "./y", "..z" }, nil)

  -- Missing programs are named.
  local path = os.getenv("PATH")
  sh("mkdir " .. quote(root .. "/nothing"))
  to("evil.tar")
  ffi.C.setenv("PATH", root .. "/nothing", 1)
  H.type("Z")
  ffi.C.setenv("PATH", path, 1)
  has(echo.last, "program tar not found")

  -- A long batch refreshes the listing only now and then, and once at the end.
  local zfiles = {}
  for i = 1, 100 do zfiles[string.format("r%03d.txt", i)] = "data " .. i .. "\n" end
  local zbuf, zdir = fresh("zrefresh", zfiles)
  for _, e in ipairs(dired.entries(zbuf)) do dired.set_mark(zbuf, e, "*") end
  local orig_refresh, refreshes = dired.refresh, 0
  dired.refresh = function(buf)
    refreshes = refreshes + 1
    return orig_refresh(buf)
  end
  local zok, zerr = pcall(function()
    H.type("Z")
    wait()
  end)
  dired.refresh = orig_refresh
  H.ok(zok, tostring(zerr))
  H.ok(refreshes <= 10, "bounded refreshes: " .. refreshes)
  for i = 1, 100 do
    local name = string.format("r%03d.txt", i)
    H.ok(exists(zdir .. "/" .. name .. ".gz") and not exists(zdir .. "/" .. name), "compressed " .. name)
    H.ok(dired.line_of(zbuf, name .. ".gz"), "listing shows " .. name .. ".gz")
  end
  no_temps(zdir)

  -------------------------------------------------------------------------
  -- Search
  local files = {}
  for i, name in ipairs(NAMES) do files[name] = "nothing\nneedle-" .. i .. " here\n" end
  files.bin = "needle\0"
  local _, sdir = fresh("search", files)
  mark("bin", unpack(NAMES))
  H.type("A")
  answer("needle-")
  pump_timers()
  local results = output("*Dired Search*")
  for i, name in ipairs(NAMES) do
    has(results, name:gsub("\n", "\\n") .. ":2: needle-" .. i .. " here\n")
  end
  H.eq(select(2, results:gsub("\n", "")), #NAMES, "binary files are skipped")
  H.eq(echo.last, "5 matching lines in 5 files")
  H.keys("enter")
  H.eq(H.buf():byte_to_line(H.point()), 1)
  H.ok(H.buf().path:sub(1, #sdir) == sdir)

  window.set_buffer(window.current(), cmd_dired.open_dir(sdir))
  window.delete_others(window.current())
  mark("a b.txt")
  H.keys("C-u")
  H.type("A")
  answer("need.e%-%d")
  pump_timers()
  H.eq(output("*Dired Search*"), "a b.txt:2: needle-1 here\n")

  -------------------------------------------------------------------------
  -- Query replace over files
  local originals = {
    ["q1 a.txt"] = "foo foo\n", ["q2'.txt"] = "foo x foo\n", ["q3.txt"] = "none\n",
    ["q4.txt"] = "foo\nfoo\n", ["q5.txt"] = "foo\n",
  }
  local qbuf, qdir = fresh("replace", originals)
  local function all_marked() mark("q1 a.txt", "q2'.txt", "q3.txt", "q4.txt", "q5.txt") end
  local function text_of(name) return buffer.find_by_path(qdir .. "/" .. name):text() end
  all_marked()
  H.type("Q")
  answer("foo")
  answer("bar")
  H.type("yn") -- q1: one of two
  H.type("!")  -- the rest of q2
  H.type("Y")  -- q4 and everything after it
  H.ok(prompt.active(), "offers to save")
  H.type("n")
  H.eq(buffer.current(), qbuf)
  H.eq(text_of("q1 a.txt"), "bar foo\n")
  H.eq(text_of("q2'.txt"), "bar x bar\n")
  H.eq(text_of("q4.txt"), "bar\nbar\n")
  H.eq(text_of("q5.txt"), "bar\n")
  H.eq(buffer.find_by_path(qdir .. "/q3.txt"), nil, "files without a match are not opened")
  for name, text in pairs(originals) do H.eq(slurp(qdir .. "/" .. name), text, "not saved") end
  for _, name in ipairs { "q1 a.txt", "q2'.txt", "q4.txt", "q5.txt" } do
    local buf = buffer.find_by_path(qdir .. "/" .. name)
    undo.undo(buf)
    H.eq(buf:text(), originals[name], "one undo restores " .. name)
  end

  all_marked()
  H.type("Q")
  answer("foo")
  answer("baz")
  H.type("y")
  H.keys("C-g")
  H.ok(not prompt.active(), "C-g stops")
  H.eq(buffer.current(), qbuf)
  H.eq(text_of("q1 a.txt"), "baz foo\n")
  H.eq(text_of("q2'.txt"), originals["q2'.txt"])
  local first_buf = buffer.find_by_path(qdir .. "/q1 a.txt")
  undo.undo(first_buf)
  H.eq(first_buf:text(), originals["q1 a.txt"])

  mark("q5.txt")
  H.type("Q")
  answer("foo")
  answer("saved")
  H.type("y")
  H.type("y") -- save
  H.eq(slurp(qdir .. "/q5.txt"), "saved\n")

  -- A scan over many files runs in timer slices and C-g stops it.
  local many = {}
  local big = string.rep("x", 24 * 1024 - 1) .. "\n"
  for i = 1, 400 do many[string.format("m%03d.txt", i)] = big end
  many["m400.txt"] = "foo\n"
  local sbuf, sdir = fresh("qscan", many)
  local marks = {}
  for _, e in ipairs(dired.entries(sbuf)) do marks[#marks + 1] = e end
  H.eq(#marks, 400, "all scan files listed")
  for _, e in ipairs(marks) do dired.set_mark(sbuf, e, "*") end
  pump_timers()
  local before_scan = timer.pending()
  H.type("Q")
  answer("foo")
  answer("bar")
  H.eq(timer.pending(), before_scan + 1, "the scan is sliced across timer events")
  H.ok(not prompt.active(), "no replacement prompt while scanning")
  H.keys("C-g")
  H.eq(timer.pending(), before_scan, "C-g cancels the scan timer")
  H.ok(not prompt.active(), "no prompt after C-g")
  for i = 1, 400 do
    local name = string.format("m%03d.txt", i)
    H.eq(slurp(sdir .. "/" .. name), many[name], "untouched " .. name)
  end
  H.eq(buffer.find_by_path(sdir .. "/m400.txt"), nil, "no match file opened")

  -- Files changed, removed or whose buffer is killed while scanning do not break it.
  local late = {}
  for i = 1, 300 do late[string.format("a%03d.txt", i)] = big end
  late["z-killed.txt"] = "foo\n"
  late["z-changed.txt"] = "foo\n"
  late["z-deleted.txt"] = "foo\n"
  local lbuf, ldir = fresh("qscan2", late)
  for _, e in ipairs(dired.entries(lbuf)) do dired.set_mark(lbuf, e, "*") end
  local killed = cmd_dired.file_buffer_for(ldir .. "/z-killed.txt")
  pump_timers()
  local before_scan2 = timer.pending()
  H.type("Q")
  answer("foo")
  answer("bar")
  H.eq(timer.pending(), before_scan2 + 1, "second scan is sliced")
  buffer.kill(killed)
  spit(ldir .. "/z-changed.txt", "none\n")
  os.remove(ldir .. "/z-deleted.txt")
  pump_timers()
  H.ok(prompt.active(), "later match still offered")
  H.type("y")
  H.ok(prompt.active(), "offers to save")
  H.type("n")
  H.eq(buffer.find_by_path(ldir .. "/z-killed.txt"):text(), "bar\n")
  H.eq(slurp(ldir .. "/z-changed.txt"), "none\n")
  H.ok(not exists(ldir .. "/z-deleted.txt"))
  has(echo.last, "skipped", "missing file reported")

  -- Whoever leaves the window, shows another buffer in it or opens a prompt while files
  -- are scanned keeps the text there: the match found later stops the replacing.
  local function leave(name, how, back)
    local files = {}
    for i = 1, 300 do files[string.format("a%03d.txt", i)] = big end
    files["z.txt"] = "foo\n"
    local dbuf, ddir = fresh(name, files)
    for _, e in ipairs(dired.entries(dbuf)) do dired.set_mark(dbuf, e, "*") end
    local other = buffer.new(name .. "-other.txt")
    require("edit").replace(other, 0, 0, "foo stays\n")
    pump_timers()
    H.type("Q")
    answer("foo")
    answer("bar")
    how(other)
    pump_timers()
    H.eq(other:text(), "foo stays\n", name .. ": other buffer untouched")
    H.eq(slurp(ddir .. "/z.txt"), "foo\n", name .. ": file untouched")
    H.eq(buffer.find_by_path(ddir .. "/z.txt"), nil, name .. ": match not opened")
    has(echo.last, "Stopped", name .. ": says that it stopped")
    back(other)
  end
  local first = window.current()
  leave("qleave", function(other)
    local win = window.split("right")
    window.set_buffer(win, other)
    window.select(win)
  end, function(other)
    H.eq(window.current().view.buf, other, "the chosen window stays current")
    window.select(first)
    window.delete_others()
  end)
  leave("qshow", function(other) window.set_buffer(window.current(), other) end,
    function(other) H.eq(window.current().view.buf, other, "the chosen buffer stays shown") end)
  leave("qprompt", function() H.keys("M-x") end, function()
    H.eq(H.minibuffer(), "M-x: ", "the open prompt is left alone")
    H.keys("C-g")
  end)
end

local ok, err = xpcall(run, debug.traceback)
os.execute("rm -rf " .. quote(root))
if not ok then error(err, 0) end
