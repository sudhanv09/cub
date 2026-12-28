-- cmd.dired_tools: Dired commands that work on file contents: shell commands, differences,
-- compression, and search and replace over several files. Bound in dired-mode (cmd/dired.lua).
--
-- The files are the marked ones, or with a numeric prefix argument N the N entries from the
-- line at point (negative: before it), else the file at point. Everything that runs a program
-- goes through proc.start and everything that reads many files runs in timer slices; C-c C-k
-- in Dired stops all of it.
--
-- Commands
--   dired_do_shell_command        !  run a command in the directory; `*` alone stands for all
--                                    files, `?` alone runs it once for each, else the files
--                                    are appended. Output goes to *Shell Output* as it comes
--   dired_do_async_shell_command  &  the same, but the window is only shown with the first output
--   dired_diff                    =  unified diff (dired-diff-mode: n/p hunk, RET visit, q)
--   dired_do_compress             Z  unpack a compressed file or archive, else pack (file: .gz,
--                                    directory: .tar.gz)
--   dired_do_compress_to          c  pack into one archive; the ending chooses the format
--   dired_do_search               A  matching lines in *Dired Search* (C-u: Lua pattern)
--   dired_do_query_replace        Q  query replace over the files (C-u: Lua pattern)
--   dired_stop_jobs          C-c C-k  stop what these commands have running
--
-- Single files are compressed like gzip does it (the original goes after success). Packing
-- into an archive and unpacking one keep the original. Results are made in a temporary
-- directory beside the target and renamed into place, so a failed or stopped run leaves
-- nothing behind. An existing target is only replaced after a question.
local commands = require "commands"
local core = require "core"
local keymap = require "keymap"
local modes = require "modes"
local hooks = require "hooks"
local buffer = require "buffer"
local view = require "view"
local window = require "window"
local edit = require "edit"
local undo = require "undo"
local decor = require "decor"
local echo = require "echo"
local prompt = require "prompt"
local proc = require "proc"
local timer = require "timer"
local diff = require "diff"
local dired = require "dired"
local fileops = require "fileops"
local header_line = require "header_line"
local sources = require "completion_sources"
local search = require "cmd.search"
local dired_cmd = require "cmd.dired"

local M = {}

-- Files larger than this together are compared by the diff program, in the background.
M.DIFF_PROGRAM_BYTES = 8 * 1024 * 1024
M.DIFF_OUTPUT_BYTES = 4 * 1024 * 1024
local CONTEXT = 3
local BINARY_PROBE = 8192
local SLICE_MS = 8
local LINE_SHOWN = 1000 -- bytes of a matching line shown in *Dired Search*

---------------------------------------------------------------------------
-- Common
---------------------------------------------------------------------------

local function command(name, fn, doc)
  commands.define(name, function()
    local buf = buffer.current()
    if not buf or not buf.dired then
      echo.show("Not in a Dired buffer")
      return
    end
    return fn(buf)
  end, doc)
end

-- The entries a command works on (see the header).
local function targets(buf)
  local prefix = commands.prefix_arg
  local out = {}
  if type(prefix) == "number" or prefix == "-" then
    local n = commands.numeric_prefix(1)
    local lines = buf.dired.lines
    local v = view.current()
    local line = buf:byte_to_line(v:point())
    local step = n < 0 and -1 or 1
    if n < 0 then line = line - 1 end
    local last = buf:line_count() - 1
    while #out < math.abs(n) and line >= 0 and line <= last do
      if lines[line] then out[#out + 1] = lines[line] end
      line = line + step
    end
    if n < 0 then
      for i = 1, math.floor(#out / 2) do out[i], out[#out - i + 1] = out[#out - i + 1], out[i] end
    end
  else
    local hidden
    out, hidden = dired.marked(buf)
    if hidden then
      echo.show("The marked files are hidden (" .. hidden .. "): show them or unmark them first")
      return nil
    end
  end
  if #out == 0 then
    echo.show("No file on this line")
    return nil
  end
  return out
end

-- A name fit for a prompt or message.
local function visible(s)
  return (s:gsub("%c", function(c) return c == "\n" and "\\n" or c == "\t" and "\\t" or "?" end))
end

local function describe(list)
  if #list == 1 then return visible(list[1].name) end
  return #list .. " files"
end

local function basename(path)
  return path:match("([^/]*)$")
end

local function is_under(path, dir)
  return path == dir or path:sub(1, #dir + 1) == dir .. "/"
end

local function refresh(dir)
  local buf = dired.buffer_for(dir)
  if buf and buf.alive then dired.refresh(buf) end
end

local function have(program)
  for dir in (os.getenv("PATH") or ""):gmatch("[^:]+") do
    local st = core.file.stat(dir .. "/" .. program)
    if st and not st.is_dir and bit.band(st.mode, 0x49) ~= 0 then return true end
  end
  return false
end

local function missing(programs)
  for _, program in ipairs(programs) do
    if not have(program) then return program end
  end
  return nil
end

-- The size and resolved path of a regular file (also through symlinks), or nil and why not.
local function regular_file(path)
  local real = core.file.realpath(path)
  local st = real and core.file.lstat(real)
  if not st then return nil, "No such file: " .. visible(path) end
  if st.type ~= "file" then return nil, visible(path) .. " is not a regular file" end
  return st.size, real
end

local function read_bytes(path, n)
  local f, err = io.open(path, "rb")
  if not f then return nil, err end
  local data = f:read(n or "*a") or ""
  f:close()
  return data
end

local function set_contents(buf, text, spans, ns)
  buffer.with_writable(buf, function()
    edit.replace(buf, 0, buf:len(), text, { undo = false, force = true })
  end)
  undo.reset(buf)
  decor.set(buf, ns, spans or {})
end

local function special_buffer(name, mode)
  local buf = buffer.get_or_create(name, { special = true, read_only = true })
  buf.special, buf.read_only = true, true
  if buf.major_mode ~= mode then modes.set_major(buf, mode) end
  return buf
end

-- Appends to a generated buffer; with `follow`, views that were at the end stay there.
local function append(buf, text, follow)
  local len = buf:len()
  local following = {}
  for _, w in ipairs(follow and window.all() or {}) do
    if not w.deleted and w.view.buf == buf and w.view:point() == len then
      following[#following + 1] = w.view
    end
  end
  buffer.with_writable(buf, function()
    edit.insert(buf, len, text, { undo = false, force = true })
  end)
  for _, v in ipairs(following) do
    v:set_point(buf:len())
    v:ensure_visible()
  end
end

---------------------------------------------------------------------------
-- Background work: tasks are coroutines that wait for programs
---------------------------------------------------------------------------

local tasks = {} -- task -> true while it runs
local shells = {} -- output buffer -> process

local function resume(co, ...)
  local ok, err = coroutine.resume(co, ...)
  if not ok then echo.error("Dired: " .. tostring(err)) end
end

local function spawn(fn)
  local task = {}
  tasks[task] = true
  local co = coroutine.create(function()
    local ok, err = xpcall(fn, debug.traceback, task)
    tasks[task] = nil
    if task.tmp then fileops.delete(task.tmp, { recursive = true }) end
    if not ok then echo.error("Dired: " .. tostring(err)) end
  end)
  resume(co)
end

-- Runs argv inside a task and waits: exit code, stdout, the end of stderr; nil, message when
-- it cannot start. `limit`: the program is stopped after that much output (fourth value true).
local function await(task, argv, cwd, limit)
  local co = coroutine.running()
  local out, bytes, err, cut = {}, 0, "", false
  local p, message
  p, message = proc.start {
    cmd = argv, cwd = cwd,
    on_stdout = function(data)
      out[#out + 1] = data
      bytes = bytes + #data
      if limit and bytes > limit then
        cut = true
        p:kill()
      end
    end,
    on_stderr = function(data) err = (err .. data):sub(-2000) end,
    on_exit = function(code) resume(co, code) end,
  }
  if not p then return nil, message end
  task.process = p
  local code = coroutine.yield()
  task.process = nil
  return code, table.concat(out), err, cut
end

local function why(name, code, err)
  local line = err and err:match("([^\n]+)%s*$")
  return line and (name .. ": " .. line) or (name .. " exited with status " .. tostring(code))
end

local function stop_all()
  local n = 0
  for task in pairs(tasks) do
    n = n + 1
    task.stopped = true
    if task.process then task.process:kill() end
    if task.cancel then task.cancel() end
  end
  for _, p in pairs(shells) do
    n = n + 1
    p:kill()
  end
  return n
end

hooks.add("quit", function()
  stop_all()
  for task in pairs(tasks) do
    if task.tmp then fileops.delete(task.tmp, { recursive = true }) end
  end
end)

command("dired_stop_jobs", function()
  if stop_all() == 0 then echo.show("Nothing is running") end
end, "Stop the shell commands, compressions, comparisons and searches started from Dired")

---------------------------------------------------------------------------
-- Shell commands
---------------------------------------------------------------------------

local function shell_quote(name)
  if name:sub(1, 1) == "-" then name = "./" .. name end
  return "'" .. name:gsub("'", "'\\''") .. "'"
end

-- Positions of `mark` where it stands alone between blanks.
local function lone(cmd, mark)
  local found = {}
  local from = 1
  while true do
    local i = cmd:find(mark, from, true)
    if not i then return found end
    if (i == 1 or cmd:sub(i - 1, i - 1):match("%s"))
      and (i == #cmd or cmd:sub(i + 1, i + 1):match("%s")) then
      found[#found + 1] = i
    end
    from = i + 1
  end
end

local function put(cmd, positions, text)
  local out, from = {}, 1
  for _, i in ipairs(positions) do
    out[#out + 1] = cmd:sub(from, i - 1)
    out[#out + 1] = text
    from = i + 1
  end
  out[#out + 1] = cmd:sub(from)
  return table.concat(out)
end

-- The sh script for `cmd` over the file names, or nil and why not.
function M.shell_script(cmd, names)
  local quoted = {}
  for i, name in ipairs(names) do quoted[i] = shell_quote(name) end
  local stars, each = lone(cmd, "*"), lone(cmd, "?")
  if stars[1] and each[1] then return nil, "Use either * or ?, not both" end
  if stars[1] then return put(cmd, stars, table.concat(quoted, " ")) end
  if not each[1] then return cmd .. " " .. table.concat(quoted, " ") end
  local lines = { "cub_status=0" }
  for _, q in ipairs(quoted) do
    lines[#lines + 1] = "(\n" .. put(cmd, each, q) .. "\n) || cub_status=$?"
  end
  lines[#lines + 1] = 'exit "$cub_status"'
  return table.concat(lines, "\n")
end

M.shell_map = keymap.new()
keymap.bind(M.shell_map, "q", "quit_window")
keymap.bind(M.shell_map, "C-c C-k", "dired_shell_kill")
modes.define_major("shell-output-mode", {
  label = "Shell Output",
  keymap = M.shell_map,
  init = function(buf) header_line.set(buf, function(b) return b.shell_header or "" end) end,
  doc = "Output of a shell command: C-c C-k stops it, q quits the window.",
})

commands.define("dired_shell_kill", function()
  local p = shells[buffer.current()]
  if p then p:kill() else echo.show("The command has ended") end
end, "Stop the shell command whose output this buffer shows")

hooks.add("buffer_killed", function(buf)
  local p = shells[buf]
  if p then p:kill() end
end)

local function output_buffer()
  local i = 1
  while true do
    local name = i == 1 and "*Shell Output*" or ("*Shell Output*<" .. i .. ">")
    local buf = buffer.get(name)
    if not buf or not shells[buf] then return special_buffer(name, "shell-output-mode") end
    i = i + 1
  end
end

local function show_output(buf)
  for _, w in ipairs(window.list()) do
    if w.view.buf == buf then return end
  end
  local win = window.display_buffer(buf, { select = false })
  if win then win.view:set_point(buf:len()) end
end

local function run_shell(dir, cmd, script, quiet)
  local buf = output_buffer()
  set_contents(buf, "", nil, "dired_shell")
  local shown = false
  local function show()
    if shown or not buf.alive then return end
    shown = true
    show_output(buf)
  end
  local function output(data)
    if not buf.alive then return end
    if quiet then show() end
    append(buf, data, true)
  end
  local p, message
  p, message = proc.start {
    cmd = { "sh", "-c", script }, cwd = dir,
    on_stdout = output, on_stderr = output,
    on_exit = function(code)
      shells[buf] = nil
      local status = p.killed and "stopped"
        or code == 0 and "finished" or ("exited with status " .. code)
      if buf.alive then
        local len = buf:len()
        local newline = len > 0 and buf:read(len - 1, 1) ~= "\n" and "\n" or ""
        buf.shell_header = visible(cmd) .. "  [" .. status .. "]"
        append(buf, newline .. "\nShell command " .. status .. "\n", true)
        if quiet and code ~= 0 then show() end
      end
      refresh(dir)
      echo.show("Shell command " .. status)
    end,
  }
  if not p then
    echo.error(message)
    return
  end
  shells[buf] = p
  buf.shell_dir = dir
  buf.shell_header = visible(cmd) .. "  [running, C-c C-k stops]"
  if not quiet then show() end
end

local function shell_command(buf, quiet)
  local list = targets(buf)
  if not list then return end
  local names = {}
  for i, e in ipairs(list) do names[i] = e.name end
  local dir = buf.dired.dir
  local cmd = prompt.read((quiet and "& on " or "! on ") .. describe(list), { history = "Shell command" })
  if cmd == nil or cmd:match("^%s*$") then return end
  local script, err = M.shell_script(cmd, names)
  if not script then
    echo.error(err)
    return
  end
  run_shell(dir, cmd, script, quiet)
end

command("dired_do_shell_command", function(buf) shell_command(buf, false) end,
  "Run a shell command on the marked files (* for all of them, ? for each in turn)")
command("dired_do_async_shell_command", function(buf) shell_command(buf, true) end,
  "Run a shell command on the marked files, showing its window only when there is output")

---------------------------------------------------------------------------
-- Differences
---------------------------------------------------------------------------

local function split_lines(text)
  local lines, from = {}, 1
  while from <= #text do
    local nl = text:find("\n", from, true) or #text
    lines[#lines + 1] = text:sub(from, nl)
    from = nl + 1
  end
  return lines
end

-- Groups diff.lines hunks with their context: { a, b (first lines), body = {{tag, line}} }.
local function diff_groups(a_text, b_text)
  local a, b = split_lines(a_text), split_lines(b_text)
  local hunks = diff.lines(a_text, b_text)
  local groups = {}
  local i = 1
  while i <= #hunks do
    local j = i
    while j < #hunks and hunks[j + 1][1] - (hunks[j][1] + hunks[j][2]) <= 2 * CONTEXT do j = j + 1 end
    local a_pos = math.max(1, hunks[i][1] - CONTEXT)
    local b_pos = hunks[i][3] - (hunks[i][1] - a_pos)
    local a_end = math.min(#a, hunks[j][1] + hunks[j][2] - 1 + CONTEXT)
    local body = {}
    local group = { a = a_pos, b = b_pos, body = body }
    for k = i, j do
      local h = hunks[k]
      for n = a_pos, h[1] - 1 do body[#body + 1] = { " ", a[n] } end
      for n = h[1], h[1] + h[2] - 1 do body[#body + 1] = { "-", a[n] } end
      for n = h[3], h[3] + h[4] - 1 do body[#body + 1] = { "+", b[n] } end
      a_pos = h[1] + h[2]
    end
    for n = a_pos, a_end do body[#body + 1] = { " ", a[n] } end
    groups[#groups + 1] = group
    i = j + 1
  end
  return groups
end

-- The same groups from the output of `diff -U3`.
local function parse_unified(out)
  local groups, body = {}, nil
  for line in out:gmatch("[^\n]*\n?") do
    local a, ac, b, bc = line:match("^@@ %-(%d+),?(%d*) %+(%d+),?(%d*) @@")
    local tag = line:sub(1, 1)
    if a then
      body = {}
      groups[#groups + 1] = {
        a = tonumber(a) + (ac == "0" and 1 or 0),
        b = tonumber(b) + (bc == "0" and 1 or 0),
        body = body,
      }
    elseif body and (tag == " " or tag == "-" or tag == "+") then
      body[#body + 1] = { tag, line:sub(2) }
    elseif body and tag == "\\" and body[#body] then
      body[#body][2] = body[#body][2]:gsub("\n$", "")
    end
  end
  return groups
end

M.diff_map = keymap.new()
for _, b in ipairs {
  { "n", "dired_diff_next" }, { "p", "dired_diff_previous" },
  { "enter", "dired_diff_visit" }, { "q", "quit_window" },
} do keymap.bind(M.diff_map, b[1], b[2]) end
modes.define_major("dired-diff-mode", {
  label = "Diff",
  keymap = M.diff_map,
  doc = "Differences between two files: n/p move by hunk, RET visits the line, q quits.",
})

local FACE_OF = { ["+"] = "diff_added", ["-"] = "diff_removed" }

local function show_diff(old_path, new_path, groups, note)
  local last = 0
  for _, g in ipairs(groups) do last = math.max(last, g.a + #g.body, g.b + #g.body) end
  local width = math.max(4, #tostring(last))
  local number = "%" .. width .. "s %" .. width .. "s "
  local parts, spans, places, starts = {}, {}, {}, {}
  local pos = 0
  local function line(text, face, place)
    if face then spans[#spans + 1] = { start = pos, finish = pos + #text, face = face } end
    places[#parts] = place
    parts[#parts + 1] = text
    pos = pos + #text + 1
  end
  line("--- " .. visible(old_path), "diff_hunk", { old_path, 1 })
  line("+++ " .. visible(new_path), "diff_hunk", { new_path, 1 })
  for _, g in ipairs(groups) do
    local a_count, b_count = 0, 0
    for _, l in ipairs(g.body) do
      if l[1] ~= "+" then a_count = a_count + 1 end
      if l[1] ~= "-" then b_count = b_count + 1 end
    end
    starts[#starts + 1] = #parts
    line(string.format("@@ -%d,%d +%d,%d @@", a_count == 0 and g.a - 1 or g.a, a_count,
      b_count == 0 and g.b - 1 or g.b, b_count), "diff_hunk", { new_path, g.b })
    local a, b = g.a, g.b
    for _, l in ipairs(g.body) do
      local tag, text = l[1], l[2]
      local ended = text:sub(-1) == "\n"
      if ended then text = text:sub(1, -2) end
      local place = tag == "-" and { old_path, a } or { new_path, b }
      line(string.format(number, tag ~= "+" and a or "", tag ~= "-" and b or "") .. tag .. text,
        FACE_OF[tag], place)
      if not ended then line("\\ No newline at end of file", nil, place) end
      if tag ~= "+" then a = a + 1 end
      if tag ~= "-" then b = b + 1 end
    end
  end
  if note then line(note, "diff_hunk") end
  local buf = special_buffer("*Diff*", "dired-diff-mode")
  set_contents(buf, table.concat(parts, "\n") .. "\n", spans, "dired_diff")
  buf.diff_places, buf.diff_starts = places, starts
  local win = window.display_buffer(buf, { select = true })
  if win then
    win.view:set_point(starts[1] and buf:line_to_byte(starts[1]) or 0)
    win.view:ensure_visible()
  end
end

local function move_hunk(direction)
  local buf, v = buffer.current(), view.current()
  if not buf.diff_starts then return end
  local line = buf:byte_to_line(v:point())
  local target
  for _, start in ipairs(buf.diff_starts) do
    if direction > 0 and start > line then target = start; break end
    if direction < 0 and start < line then target = start end
  end
  if not target then
    echo.show(direction > 0 and "No next hunk" or "No previous hunk")
    return
  end
  v:set_point(buf:line_to_byte(target))
  v:ensure_visible()
end

commands.define("dired_diff_next", function() move_hunk(1) end, "Move to the next hunk")
commands.define("dired_diff_previous", function() move_hunk(-1) end, "Move to the previous hunk")

-- Opens `path` beside the current window with point at byte `col` of the 1-based line.
local function visit(path, line, col)
  local target, err = dired_cmd.file_buffer_for(path)
  if not target then
    echo.error("Cannot open " .. visible(path) .. ": " .. tostring(err))
    return
  end
  local win = window.display_buffer(target, { select = true })
  if not win then return end
  local l = math.max(0, math.min(line - 1, target:line_count() - 1))
  local s, e = target:line_bounds(l)
  win.view:set_point(math.min(s + (col or 0), e))
  win.view:ensure_visible()
end

commands.define("dired_diff_visit", function()
  local buf = buffer.current()
  local place = buf.diff_places and buf.diff_places[buf:byte_to_line(view.current():point())]
  if not place then
    echo.show("No place on this line")
    return
  end
  visit(place[1], place[2])
end, "Visit the line that this line of the diff shows")

local function compare(old, new, old_size, old_real, new_size, new_real)
  local head_old, err_old = read_bytes(old_real, BINARY_PROBE)
  local head_new, err_new = read_bytes(new_real, BINARY_PROBE)
  if not head_old or not head_new then
    echo.error(err_old or err_new)
    return
  end
  local binary = head_old:find("\0", 1, true) or head_new:find("\0", 1, true)
  local same = "Files are identical"
  if binary then
    if old_size ~= new_size then
      echo.show("Binary files differ")
      return
    end
    local absent = missing { "cmp" }
    if absent then
      echo.error("Cannot compare: program " .. absent .. " not found")
      return
    end
    spawn(function(task)
      local code, out, err = await(task, { "cmp", "-s", "--", old_real, new_real })
      if task.stopped then echo.show("Comparison stopped")
      elseif code == 0 then echo.show("Binary files are identical")
      elseif code == 1 then echo.show("Binary files differ")
      else echo.error(code and why("cmp", code, err) or out) end
    end)
    return
  end
  if old_size + new_size <= M.DIFF_PROGRAM_BYTES then
    local a, b = read_bytes(old_real), read_bytes(new_real)
    if not a or not b then
      echo.error("Cannot read " .. visible(a and new or old))
    elseif a == b then
      echo.show(same)
    else
      show_diff(old, new, diff_groups(a, b))
    end
    return
  end
  local absent = missing { "diff" }
  if absent then
    echo.error("Cannot compare files this large: program " .. absent .. " not found")
    return
  end
  echo.show("Comparing in the background (C-c C-k in Dired stops)")
  spawn(function(task)
    local code, out, err, cut = await(task, { "diff", "-U3", "-a", "--", old_real, new_real },
      nil, M.DIFF_OUTPUT_BYTES)
    if task.stopped then
      echo.show("Comparison stopped")
    elseif not code then
      echo.error(out)
    elseif code == 0 then
      echo.show(same)
    elseif code == 1 or cut then
      show_diff(old, new, parse_unified(out), cut and "Difference too large; the rest is left out")
    else
      echo.error(why("diff", code, err))
    end
  end)
end

local function other_dired(buf)
  for _, w in ipairs(window.list()) do
    local b = w.view.buf
    if b ~= buf and b.dired then return b.dired.dir end
  end
  return nil
end

-- What `=` offers: the one other '*' marked file, the file at the active mark, the backup,
-- or the same name in the other Dired window.
local function diff_default(buf, entry)
  local marked = dired.marked(buf, "*", { fallback = false })
  local others = {}
  for _, e in ipairs(marked) do
    if e.path ~= entry.path then others[#others + 1] = e end
  end
  if #others == 1 then return others[1].path end
  -- A mark that is not active was left by a search or a jump, not chosen for this.
  local v = view.current()
  local at_mark = v.mark_active and dired.entry_at(buf, v:raw_mark())
  if at_mark and at_mark.type == "file" and at_mark.path ~= entry.path then return at_mark.path end
  if core.file.stat(entry.path .. "~") then return entry.path .. "~" end
  local dir = other_dired(buf)
  if dir and dir ~= buf.dired.dir then
    local path = dired.join(dir, entry.name)
    if core.file.stat(path) then return path end
  end
  return nil
end

command("dired_diff", function(buf)
  local entry = dired.entry_at(buf)
  if not entry then
    echo.show("No file on this line")
    return
  end
  local new_size, new_real = regular_file(entry.path)
  if not new_size then
    echo.error(new_real)
    return
  end
  local dir = buf.dired.dir
  local default = diff_default(buf, entry)
  local input = prompt.read("Diff " .. visible(entry.name) .. " with", {
    initial = default or dired.join(dir, ""),
    source = sources.files({ preselect = "prompt" }),
    history = "Diff with",
  })
  if input == nil or input == "" then return end
  input = sources.expand(input)
  if input:sub(1, 1) ~= "/" then input = dired.join(dir, input) end
  local old = dired.normalize(input)
  local st = core.file.stat(old)
  if st and st.is_dir then old = dired.join(old, entry.name) end
  local old_size, old_real = regular_file(old)
  if not old_size then
    echo.error(old_real)
    return
  end
  compare(old, entry.path, old_size, old_real, new_size, new_real)
end, "Show the differences between the file at point and another file")

---------------------------------------------------------------------------
-- Compression
---------------------------------------------------------------------------

-- Archive endings: kind, tar's compression flag, the compressor tar needs.
local ARCHIVES = {
  { ".tar.gz", "tar", "-z", "gzip" }, { ".tgz", "tar", "-z", "gzip" },
  { ".tar.xz", "tar", "-J", "xz" }, { ".txz", "tar", "-J", "xz" },
  { ".tar.zst", "tar", "--zstd", "zstd" }, { ".tzst", "tar", "--zstd", "zstd" },
  { ".tar.bz2", "tar", "-j", "bzip2" }, { ".tbz2", "tar", "-j", "bzip2" },
  { ".tar", "tar" }, { ".zip", "zip" }, { ".7z", "7z" },
}
local SINGLE = { { ".gz", "gzip" }, { ".xz", "xz" }, { ".zst", "zstd" }, { ".bz2", "bzip2" } }

local function by_suffix(list, name)
  local lower = name:lower()
  for _, format in ipairs(list) do
    if lower:sub(-#format[1]) == format[1] then return format, name:sub(1, -#format[1] - 1) end
  end
  return nil
end

-- What is wrong with an archive's member names (directories end in "/"), or nil: nothing may
-- be written outside the directory it is unpacked into.
function M.unsafe_member(names)
  local files, members = {}, {}
  for i, name in ipairs(names) do
    if name:sub(1, 1) == "/" then return "it has an absolute name: " .. visible(name) end
    local parts = {}
    for part in name:gmatch("[^/]+") do
      if part == ".." then return "it has a name with \"..\": " .. visible(name) end
      if part ~= "." then parts[#parts + 1] = part end
    end
    members[i] = parts
    if name:sub(-1) ~= "/" then files[table.concat(parts, "/")] = true end
  end
  -- A link or file with members below it could lead outside.
  for i, parts in ipairs(members) do
    local path
    for n = 1, #parts do
      path = path and (path .. "/" .. parts[n]) or parts[n]
      if files[path] and (n < #parts or names[i]:sub(-1) == "/") then
        return visible(path) .. " is both a file and a directory in it"
      end
    end
  end
  return nil
end

-- unzip takes its archive argument as a wildcard pattern.
local function unzip_name(path)
  return (path:gsub("[%[%*%?]", "[%0]"))
end

-- tar treats a leading '-' in a filename as an option.
local function tar_file(path)
  return path:sub(1, 1) == "-" and ("./" .. path) or path
end

local function member_names(task, plan)
  local kind, names = plan.format[2], {}
  local argv = kind == "tar" and { "tar", "-tf", tar_file(plan.src) }
    or kind == "zip" and { "unzip", "-Z1", unzip_name(plan.src) }
    or { "7z", "l", "-slt", "-ba", "-spd", "-p", "--", plan.src }
  local code, out, err = await(task, argv)
  if not code then return nil, out end
  if code ~= 0 then return nil, why(argv[1], code, err) end
  if kind ~= "7z" then
    for name in out:gmatch("[^\n]+") do names[#names + 1] = name end
    return names
  end
  for line in out:gmatch("[^\n]+") do
    local key, value = line:match("^(%a[%a %-]-) = (.*)$")
    if not key then return nil, "its listing cannot be read safely" end
    if key == "Path" then
      names[#names + 1] = value
    elseif names[1] and ((key == "Folder" and value == "+")
        or (key == "Attributes" and value:sub(1, 1) == "D")) then
      if names[#names]:sub(-1) ~= "/" then names[#names] = names[#names] .. "/" end
    end
  end
  return names
end

local function make_temp(dir)
  local n = 0
  while true do
    n = n + 1
    local path = dired.join(dir, ".cub-tmp-" .. n)
    local ok, err = core.file.mkdir(path)
    if ok then return path end
    if not core.file.lstat(path) then return nil, "Cannot create a directory in " .. dir .. ": " .. tostring(err) end
  end
end

-- Moves the finished result to plan.dest.
local function place(plan, from)
  local st = core.file.lstat(plan.dest)
  if st then
    if not plan.overwrite then return nil, visible(plan.dest) .. " appeared meanwhile; not overwritten" end
    -- rename never replaces anything by itself.
    local ok, err = fileops.delete(plan.dest, { recursive = st.type == "dir" })
    if not ok then return nil, tostring(err) end
  end
  local ok, err = core.file.rename(from, plan.dest)
  if not ok then return nil, "Cannot create " .. visible(plan.dest) .. ": " .. tostring(err) end
  return true
end

-- Runs one plan inside task.tmp: true, or nil and why not.
local function carry_out(task, plan)
  local tmp = task.tmp
  local function run(argv, cwd)
    local code, out, err = await(task, argv, cwd)
    if task.stopped then return nil, "stopped" end
    if not code then return nil, out end
    if code ~= 0 then return nil, why(plan.program, code, err) end
    return true
  end
  local result = dired.join(tmp, basename(plan.dest))
  local ok, err
  if plan.op == "compress" or plan.op == "decompress" then
    local flag = plan.op == "compress" and "-c" or "-dc"
    ok, err = run { "sh", "-c", 'exec "$0" ' .. flag .. ' -- "$1" > "$2"', plan.program, plan.src, result }
    if ok then ok, err = run { "touch", "-r", plan.src, result } end
    if ok then
      core.file.chmod(result, bit.band(plan.mode, 0x1FF))
      ok, err = place(plan, result)
    end
    if ok then
      local removed, rerr = core.file.remove(plan.src)
      if not removed then return nil, "Cannot remove " .. visible(plan.src) .. ": " .. tostring(rerr) end
    end
    return ok, err
  elseif plan.op == "pack" then
    local kind, argv = plan.format[2], nil
    if kind == "tar" then
      argv = { "tar", "-c" }
      if plan.format[3] then argv[#argv + 1] = plan.format[3] end
      argv[#argv + 1] = "-f"
      argv[#argv + 1] = result
      argv[#argv + 1] = "--"
      for _, name in ipairs(plan.names) do argv[#argv + 1] = name end
    else
      argv = kind == "zip" and { "zip", "-q", "-r", "-y", result, "--" }
        or { "7z", "a", "-bd", "-y", "-snl", "-spd", result, "--" }
      for _, name in ipairs(plan.names) do argv[#argv + 1] = "./" .. name end
    end
    ok, err = run(argv, plan.cwd)
    if ok then ok, err = place(plan, result) end
    return ok, err
  end
  -- unpack
  local names
  names, err = member_names(task, plan)
  if task.stopped then return nil, "stopped" end
  if not names then return nil, err end
  local unsafe = M.unsafe_member(names)
  if unsafe then return nil, "not unpacked, " .. unsafe end
  local kind = plan.format[2]
  local argv = kind == "tar" and { "tar", "-xf", tar_file(plan.src), "-C", tmp }
    or kind == "zip" and { "unzip", "-q", "-^", "-P", "", unzip_name(plan.src), "-d", tmp }
    or { "7z", "x", "-bd", "-y", "-spd", "-p", "-o" .. tmp, "--", plan.src }
  ok, err = run(argv)
  if not ok then return nil, err end
  -- An archive holding only a directory of its own name does not get a second one around it.
  local inside = core.file.list(tmp)
  local from = tmp
  if inside and #inside == 1 and inside[1] == basename(plan.dest) .. "/" then from = result end
  return place(plan, from)
end

local DONE = { compress = "Compressed", decompress = "Uncompressed", pack = "Packed", unpack = "Unpacked" }
local REFRESH_MS = 300

local function run_plans(dir, plans, errors)
  spawn(function(task)
    local done, verb = 0, nil
    local dirty, touched = {}, { [dir] = true }
    local last_refresh, handle = core.sys.now(), nil
    local function refresh_set(set)
      for d in pairs(set) do refresh(d) end
    end
    local function flush()
      if handle then timer.cancel(handle); handle = nil end
      refresh_set(dirty)
      dirty = {}
      last_refresh = core.sys.now()
    end
    for i, plan in ipairs(plans) do
      if task.stopped then break end
      echo.show(DONE[plan.op]:sub(1, -3) .. "ing " .. visible(basename(plan.src or plan.dest)) .. "...")
      local tmp, terr = make_temp(plan.dir)
      local ok, err
      if tmp then
        task.tmp = tmp
        ok, err = carry_out(task, plan)
        if core.file.lstat(tmp) then fileops.delete(tmp, { recursive = true }) end
        task.tmp = nil
      else
        err = terr
      end
      if ok then
        done, verb = done + 1, DONE[plan.op]
      elseif not task.stopped then
        errors[#errors + 1] = visible(basename(plan.src or plan.dest)) .. ": " .. tostring(err)
      end
      dirty[plan.dir] = true
      touched[plan.dir] = true
      if i < #plans and not task.stopped then
        local now = core.sys.now()
        if now - last_refresh >= REFRESH_MS then
          flush()
        elseif not handle then
          handle = timer.after(REFRESH_MS - (now - last_refresh), function()
            handle = nil
            if tasks[task] then flush() end
          end)
        end
      end
    end
    if handle then timer.cancel(handle); handle = nil end
    refresh_set(touched)
    if task.stopped then
      echo.show("Stopped")
    elseif errors[1] then
      echo.error(string.format("%d failed: %s", #errors, errors[1]))
    elseif done > 0 then
      echo.show(string.format("%s %d %s", verb, done, done == 1 and "file" or "files"))
    end
  end)
end

-- Asks before an existing target is replaced. False: skip it; nil, message: cannot.
local function may_write(plan)
  local st = core.file.lstat(plan.dest)
  if not st then return true end
  local question
  if st.type == "dir" then
    if plan.op ~= "unpack" then return nil, visible(plan.dest) .. " is a directory" end
    question = "Directory " .. visible(plan.dest) .. " exists; delete it and unpack anew?"
  else
    question = visible(plan.dest) .. " exists; overwrite?"
  end
  plan.overwrite = prompt.yes_no(question)
  return plan.overwrite
end

local function compress_plan(dir, entry)
  local plan = { dir = dir, src = entry.path, mode = entry.mode }
  local directory = entry.type == "dir"
  local archive, archive_base = by_suffix(ARCHIVES, entry.name)
  local single, single_base = by_suffix(SINGLE, entry.name)
  local programs
  if not directory and entry.type ~= "file" and not (archive and entry.type == "symlink") then
    return nil, visible(entry.name) .. " is a " .. entry.type .. "; not compressed"
  end
  if archive and not directory then
    local kind = archive[2]
    plan.op, plan.format = "unpack", archive
    plan.program = kind == "zip" and "unzip" or kind
    programs = { plan.program, archive[4] }
    if archive_base == "" or archive_base == "." or archive_base == ".." then
      return nil, visible(entry.name) .. " has no name to unpack into"
    end
    plan.dest = dired.join(dir, archive_base)
  elseif single and not directory then
    plan.op, plan.program = "decompress", single[2]
    programs = { plan.program }
    if single_base == "" or single_base == "." or single_base == ".." then
      return nil, visible(entry.name) .. " has no name to uncompress to"
    end
    plan.dest = dired.join(dir, single_base)
  elseif directory then
    plan.op, plan.format, plan.program = "pack", ARCHIVES[1], "tar"
    plan.names, plan.cwd, programs = { entry.name }, dir, { "tar", "gzip" }
    plan.dest = dired.join(dir, entry.name .. ".tar.gz")
  else
    plan.op, plan.program = "compress", "gzip"
    programs = { "gzip" }
    plan.dest = dired.join(dir, entry.name .. ".gz")
  end
  local absent
  for i = 1, 2 do
    if programs[i] and not have(programs[i]) then absent = programs[i]; break end
  end
  if absent then
    return nil, "Cannot " .. plan.op .. " " .. visible(entry.name) .. ": program " .. absent .. " not found"
  end
  return plan
end

command("dired_do_compress", function(buf)
  local list = targets(buf)
  if not list then return end
  local dir = buf.dired.dir
  local plans, errors = {}, {}
  for _, entry in ipairs(list) do
    local plan, err = compress_plan(dir, entry)
    if plan then
      local ok, werr = may_write(plan)
      if ok then plans[#plans + 1] = plan end
      err = werr
    end
    if err then errors[#errors + 1] = err end
  end
  if plans[1] then
    run_plans(dir, plans, errors)
  elseif errors[1] then
    echo.error(errors[1])
  end
end, "Unpack compressed files and archives, compress the others")

command("dired_do_compress_to", function(buf)
  local list = targets(buf)
  if not list then return end
  local dir = buf.dired.dir
  local input = prompt.read("Compress " .. describe(list) .. " to", {
    initial = dired.join(dir, ""),
    source = sources.files({ preselect = "prompt" }),
    history = "Compress to",
  })
  if input == nil or input == "" then return end
  input = sources.expand(input)
  if input:sub(1, 1) ~= "/" then input = dired.join(dir, input) end
  local dest = dired.normalize(input)
  local format, stem = by_suffix(ARCHIVES, basename(dest))
  if not format or stem == "" then
    echo.error("Unknown archive ending; use .tar.gz, .tar.xz, .tar.zst, .zip or .7z")
    return
  end
  -- Members are named relative to the listed directory, wherever the archive goes.
  local plan = {
    op = "pack", format = format, program = format[2], dest = dest, names = {},
    dir = dired.normalize(dest .. "/.."), cwd = dir,
  }
  local absent = missing(format[4] and { format[2], format[4] } or { format[2] })
  if absent then
    echo.error("Cannot create " .. visible(basename(dest)) .. ": program " .. absent .. " not found")
    return
  end
  for i, entry in ipairs(list) do
    if is_under(dest, entry.path) then
      echo.error("The archive cannot be one of the files, or inside one")
      return
    end
    plan.names[i] = entry.name
  end
  local ok, err = may_write(plan)
  if err then echo.error(err) end
  if ok then run_plans(dir, { plan }, {}) end
end, "Pack the marked files into one archive")

---------------------------------------------------------------------------
-- Search and replace over files
---------------------------------------------------------------------------

-- Calls fn(line, number) for the lines of a file (its buffer, when visited) until the
-- returned step(deadline) says it is done; fn returning true ends it early. Binary files
-- have no lines.
local function line_reader(path, fn)
  local number = 0
  local open = buffer.find_by_path(path)
  if open then
    if open.binary then return function() return true end end
    return function(deadline)
      while open.alive and number < open:line_count() do
        local s, e = open:line_bounds(number)
        number = number + 1
        if fn(open:read(s, e - s), number) then break end
        if number % 64 == 0 and deadline and core.sys.now() >= deadline then return false end
      end
      return true
    end
  end
  local size, real = regular_file(path)
  local file = size and io.open(real, "rb")
  if not file then return function() return true, size and "cannot read" or real end end
  local rest, first = {}, true
  local function emit(line)
    number = number + 1
    if line:byte(-1) == 13 then line = line:sub(1, -2) end
    return fn(line, number)
  end
  local closed = false
  local function finish()
    if not closed then
      closed = true
      file:close()
    end
    return true
  end
  local function reader(deadline)
    if closed then return true end
    repeat
      local chunk = file:read(65536)
      if not chunk then
        if rest[1] then emit(table.concat(rest)) end
        return finish()
      end
      if first and chunk:sub(1, BINARY_PROBE):find("\0", 1, true) then return finish() end
      first = false
      local from = 1
      local nl = chunk:find("\n", 1, true)
      while nl do
        local line = chunk:sub(from, nl - 1)
        if rest[1] then
          rest[#rest + 1] = line
          line = table.concat(rest)
          rest = {}
        end
        if emit(line) then return finish() end
        from = nl + 1
        nl = chunk:find("\n", from, true)
      end
      if from <= #chunk then rest[#rest + 1] = chunk:sub(from) end
    until deadline and core.sys.now() >= deadline
    return false
  end
  return reader, finish
end

M.search_map = keymap.new()
for _, b in ipairs {
  { "n", "dired_search_next" }, { "p", "dired_search_previous" }, { "enter", "dired_search_visit" },
  { "g", "dired_search_again" }, { "C-c C-k", "dired_search_stop" }, { "q", "quit_window" },
} do keymap.bind(M.search_map, b[1], b[2]) end
modes.define_major("dired-search-mode", {
  label = "Dired Search",
  keymap = M.search_map,
  init = function(buf) header_line.set(buf, function(b) return b.search_header or "" end) end,
  doc = "Matching lines of several files: n/p move, RET visits, g searches again, C-c C-k stops, q quits.",
})

local searching -- the running search task

local function stop_search()
  if searching then
    searching.stopped = true
    searching.cancel()
    return true
  end
  return false
end

local function utf8_truncate(s, max_bytes)
  if #s <= max_bytes then return s end
  local n = max_bytes
  while n > 0 do
    local b = s:byte(n + 1)
    if b < 0x80 or b >= 0xC0 then break end
    n = n - 1
  end
  return s:sub(1, n)
end

local function start_search(buf, query, pattern_mode, files, dir)
  stop_search()
  set_contents(buf, "", nil, "dired_search")
  local entries = {}
  buf.search_entries = entries
  buf.search_args = { query, pattern_mode, files, dir }
  buf.search_header = (pattern_mode and "Pattern " or "") .. visible(query)
  local task, handle = {}, nil
  local i, step, matches, matched_files, row = 0, nil, 0, 0, 0
  local chunk, spans, chunk_len = {}, {}, 0
  local function done(message)
    tasks[task] = nil
    searching = nil
    echo.show(message)
  end
  task.cancel = function()
    timer.cancel(handle)
    done("Search stopped")
  end
  local function flush()
    if not chunk[1] then return end
    local at = buf:len()
    append(buf, table.concat(chunk))
    for _, span in ipairs(spans) do span.start, span.finish = span.start + at, span.finish + at end
    decor.replace_range(buf, "dired_search", at, buf:len(), spans)
    chunk, spans, chunk_len = {}, {}, 0
  end
  local function slice()
    if not buf.alive then
      task.cancel()
      return
    end
    local deadline = core.sys.now() + SLICE_MS
    repeat
      if not step then
        i = i + 1
        local path = files[i]
        if not path then
          flush()
          done(matches == 0 and "No matches" or string.format("%d matching %s in %d %s", matches,
            matches == 1 and "line" or "lines", matched_files, matched_files == 1 and "file" or "files"))
          return
        end
        local label = is_under(path, dir) and path:sub(#dir + 2) or path
        local counted = false
        step = line_reader(path, function(line, number)
          local found = search.line_matches(line, query, pattern_mode)
          if not found or not found[1] then return end
          if not counted then counted, matched_files = true, matched_files + 1 end
          local head = visible(label) .. ":" .. number .. ": "
          local shown = utf8_truncate(line, LINE_SHOWN)
          for _, m in ipairs(found) do
            if m.finish > m.start and m.start < #shown then
              spans[#spans + 1] = {
                start = chunk_len + #head + m.start,
                finish = chunk_len + #head + math.min(m.finish, #shown),
                face = "match",
              }
            end
          end
          entries[row] = { path = path, line = number, col = found[1].start }
          row = row + 1
          matches = matches + 1
          chunk[#chunk + 1] = head .. shown .. "\n"
          chunk_len = chunk_len + #head + #shown + 1
        end)
      end
      local finished, err = step(deadline)
      if err then echo.error(err) end
      if finished then step = nil end
    until core.sys.now() >= deadline
    flush()
    handle = timer.after(1, slice)
  end
  tasks[task] = true
  searching = task
  handle = timer.after(0, slice)
end

local function file_paths(list)
  local files, dirs = {}, 0
  for _, e in ipairs(list) do
    if e.type == "dir" or e.target_is_dir then dirs = dirs + 1 else files[#files + 1] = e.path end
  end
  if not files[1] then
    echo.show(dirs > 0 and "Directories are not searched; mark files" or "No file on this line")
    return nil
  end
  return files
end

-- C-u (not a count) asks for a Lua pattern.
local function read_query(label, list)
  local pattern_mode = type(commands.prefix_arg) == "table"
  local query = search.read_query(label .. (pattern_mode and " pattern in " or " in ") .. describe(list),
    pattern_mode)
  if query == nil or query == "" then return nil end
  return query, pattern_mode
end

command("dired_do_search", function(buf)
  local list = targets(buf)
  local files = list and file_paths(list)
  if not files then return end
  local dir = buf.dired.dir
  local query, pattern_mode = read_query("Search", list)
  if not query then return end
  local out = special_buffer("*Dired Search*", "dired-search-mode")
  start_search(out, query, pattern_mode, files, dir)
  local win = window.display_buffer(out, { select = true })
  if win then win.view:set_point(0) end
end, "Search the marked files (C-u: Lua pattern)")

local function move_match(direction)
  local buf, v = buffer.current(), view.current()
  local entries = buf.search_entries
  if not entries then return end
  local line = buf:byte_to_line(v:point()) + direction
  if entries[line] then
    v:set_point(buf:line_to_byte(line))
    v:ensure_visible()
  else
    echo.show(direction > 0 and "No next match" or "No previous match")
  end
end

commands.define("dired_search_next", function() move_match(1) end, "Move to the next match")
commands.define("dired_search_previous", function() move_match(-1) end, "Move to the previous match")

commands.define("dired_search_visit", function()
  local buf = buffer.current()
  local entry = buf.search_entries and buf.search_entries[buf:byte_to_line(view.current():point())]
  if not entry then
    echo.show("No match on this line")
    return
  end
  visit(entry.path, entry.line, entry.col)
end, "Visit the match on this line")

commands.define("dired_search_again", function()
  local buf = buffer.current()
  if buf.search_args then start_search(buf, unpack(buf.search_args)) end
end, "Search the same files again")

commands.define("dired_search_stop", function()
  if not stop_search() then echo.show("The search has ended") end
end, "Stop the search")

local query_scan -- the query replace whose files are being scanned

local function stop_query_timer(state)
  if state.handle then timer.cancel(state.handle); state.handle = nil end
end

local function close_query_reader(state)
  if state.reader_close then state.reader_close() end
  state.reader, state.reader_close = nil, nil
end

-- Whether the window still shows what this command last put there and nothing else has the
-- keys: files are scanned between events, so the user may have gone elsewhere meanwhile.
local function query_window_kept(state)
  local win = state.win
  return not win.deleted and window.current() == win and win.view.buf == state.shown
    and not prompt.active()
end

local function finish_query_replace(state, stopped)
  if not state.active then return end
  state.active = false
  stop_query_timer(state)
  close_query_reader(state)
  if query_scan == state then query_scan = nil end
  tasks[state] = nil
  local dbuf, win = state.dbuf, state.win
  if not win.deleted and win.view.buf == state.shown and dbuf.alive then window.set_buffer(win, dbuf) end
  local summary = string.format("%sReplaced %d %s in %d %s", stopped and "Stopped. " or "", state.total,
    state.total == 1 and "occurrence" or "occurrences", #state.changed,
    #state.changed == 1 and "file" or "files")
  local skipped = state.skipped
  if skipped[1] then summary = summary .. "; skipped " .. table.concat(skipped, ", ") end
  if not stopped and state.changed[1]
      and prompt.yes_no(string.format("Save %d changed %s?", #state.changed,
        #state.changed == 1 and "file" or "files")) then
    for _, buf in ipairs(state.changed) do
      if buf.alive then commands.run("save", buf) end
    end
  elseif state.changed[1] then
    summary = summary .. " (not saved; C-x s saves)"
  end
  if skipped[1] then echo.error(summary) else echo.show(summary) end
end

local function cancel_query_replace()
  local state = query_scan
  if state and state.active then
    state.stopped = true
    finish_query_replace(state, true)
    return true
  end
  return false
end

hooks.add("pre_command", function(name)
  if name == "keyboard_quit" then cancel_query_replace() end
end)

-- Scans until a file matches, the files are done, or the slice is over.
local function scan_query_files(state, deadline)
  while true do
    if not state.reader then
      local path = state.files[state.i]
      if not path then return "done" end
      state.reader_path, state.found, state.read_err = path, false, nil
      state.reader, state.reader_close = line_reader(path, function(line)
        local matches = search.line_matches(line, state.from, state.pattern_mode)
        state.found = matches ~= nil and matches[1] ~= nil
        return state.found
      end)
    end
    local finished, err = state.reader(deadline)
    if err then state.read_err = err end
    if finished then
      local path, found, rerr = state.reader_path, state.found, state.read_err
      close_query_reader(state)
      state.i = state.i + 1
      if rerr then state.skipped[#state.skipped + 1] = visible(basename(path)) .. ": " .. rerr end
      if found then return "match", path end
    elseif deadline and core.sys.now() >= deadline then
      return "more"
    end
    if deadline and core.sys.now() >= deadline then return "more" end
  end
end

local process_query_replace, schedule_query_replace

schedule_query_replace = function(state)
  if not state.active or state.stopped then return end
  state.handle = timer.after(1, function()
    state.handle = nil
    if state.active and not state.stopped then
      commands.run("dired_query_replace_continue")
    end
  end)
end

process_query_replace = function(state)
  local deadline = core.sys.now() + SLICE_MS
  while state.active do
    if state.stopped then
      finish_query_replace(state, true)
      return
    end
    local action, path = scan_query_files(state, deadline)
    if action == "more" then
      schedule_query_replace(state)
      return
    end
    if not query_window_kept(state) then
      state.stopped = true
      finish_query_replace(state, true)
      return
    elseif action == "done" then
      finish_query_replace(state, false)
      return
    end
    local target, open_err = dired_cmd.file_buffer_for(path)
    if not target then
      state.skipped[#state.skipped + 1] = visible(basename(path)) .. ": " .. tostring(open_err)
    elseif target.read_only then
      state.skipped[#state.skipped + 1] = visible(basename(path)) .. " is read-only"
    else
      window.set_buffer(state.win, target)
      state.shown = target
      local v = view.current()
      v:deactivate_mark()
      v:set_point(0)
      local result = search.query_replace(state.pattern_mode,
        { from = state.from, to = state.to, multi = true, all = state.all, start_pos = 0 })
      state.to, state.all = result.to, state.all or result.all
      state.total = state.total + result.count
      if result.count > 0 then state.changed[#state.changed + 1] = target end
      deadline = core.sys.now() + SLICE_MS
      if result.stopped then
        state.stopped = true
        finish_query_replace(state, true)
        return
      end
    end
    if core.sys.now() >= deadline then
      schedule_query_replace(state)
      return
    end
  end
end

commands.define("dired_query_replace_continue", function()
  local state = query_scan
  if state then process_query_replace(state) end
end, "Continue the query replace from Dired")

command("dired_do_query_replace", function(dbuf)
  local list = targets(dbuf)
  local files = list and file_paths(list)
  if not files then return end
  local from, pattern_mode = read_query("Query replace", list)
  if not from then return end
  local to = prompt.read("Query replace " .. visible(from) .. " with")
  if to == nil then return end
  cancel_query_replace()
  local state = {
    dbuf = dbuf, shown = dbuf, win = window.current(), files = files,
    from = from, to = to, pattern_mode = pattern_mode,
    all = false, total = 0, changed = {}, skipped = {},
    i = 1, found = false, active = true, stopped = false,
  }
  state.cancel = function()
    if state.active then
      state.stopped = true
      finish_query_replace(state, true)
    end
  end
  query_scan = state
  tasks[state] = true
  process_query_replace(state)
end, "Query replace through the marked files (C-u: Lua pattern; ! this file, Y all files)")

---------------------------------------------------------------------------
-- Keys
---------------------------------------------------------------------------

for _, b in ipairs {
  { "!", "dired_do_shell_command" }, { "&", "dired_do_async_shell_command" },
  { "=", "dired_diff" }, { "S-z", "dired_do_compress" }, { "c", "dired_do_compress_to" },
  { "S-a", "dired_do_search" }, { "S-q", "dired_do_query_replace" },
  { "C-c C-k", "dired_stop_jobs" },
} do keymap.bind(dired_cmd.map, b[1], b[2]) end

return M
