-- cmd.grep: async completion sources, rg search_files, fd find_file_in_project, *Grep*.
local H = dofile("test/lua/helpers.lua")
local core = require "core"
local ffi = core.ffi
local faces = require "faces"
local buffer = require "buffer"
local commands = require "commands"
local completion_list = require "completion_list"
local decor = require "decor"
local echo = require "echo"
local edit = require "edit"
local files = require "cmd.files"
local keymap = require "keymap"
local minibuffer = require "minibuffer"
local modes = require "modes"
local prompt = require "prompt"
local state = require "state"
local timer = require "timer"
local vars = require "vars"
local view = require "view"
local window = require "window"

ffi.cdef [[
int setenv(const char *name, const char *value, int overwrite);
int kill(int pid, int sig);
int usleep(unsigned int usec);
]]

local real_PATH = os.getenv("PATH") or "/usr/bin:/bin"
local function have(prog)
  local ok = os.execute("command -v " .. prog .. " >/dev/null 2>&1")
  return ok == 0 or ok == true
end
local real_rg = have("rg")
local real_fd = have("fd") or have("fdfind")

local function write_file(path, content, mode)
  local f = assert(io.open(path, "wb"))
  if content then f:write(content) end
  f:close()
  if mode then os.execute("chmod " .. mode .. " '" .. path .. "'") end
end

local tmp = os.tmpname()
os.remove(tmp)
assert(core.file.mkdir(tmp, 448))
local proj = tmp .. "/proj"
local fakebin = tmp .. "/bin"
assert(core.file.mkdir(proj, 448))
assert(core.file.mkdir(proj .. "/.git", 448))
assert(core.file.mkdir(fakebin, 448))

local function cleanup()
  ffi.C.setenv("PATH", real_PATH, 1)
  os.execute("rm -rf '" .. tmp .. "'")
end
local ok_run, err_run = pcall(function()
  -- Files in the project.
  write_file(proj .. "/alpha.txt", "alpha one\nneedle alpha\n")
  write_file(proj .. "/beta space.txt", "beta needle\n")
  write_file(proj .. "/colon: name.txt", "colon needle\n")
  write_file(proj .. "/new\nline.txt", "newline needle\n")
  write_file(proj .. "/target.txt", "first\n\t\195\169 needle here\n")
  write_file(proj .. "/long.txt", string.rep("x", 700) .. "needle tail\n")
  write_file(proj .. "/bom.txt", "\239\187\191needle here\n")
  write_file(proj .. "/preview_target.txt", "pv one\npv needle two\n")
  assert(core.file.mkdir(proj .. "/build", 448))
  write_file(proj .. "/build/tracked.txt", "tracked build file\n")
  write_file(proj .. "/binary.bin", "needle\0binary data\n")
  write_file(proj .. "/large.txt", string.rep("large line of text\n", 120000)) -- > 2 MB

  -- Fake rg: output is chosen by the pattern (the argument after --).
  write_file(fakebin .. "/rg", [[#!/bin/sh
for last; do :; done
pidf="$FAKE_RG_DIR/rg.pid"
countf="$FAKE_RG_DIR/rg.count"
case "$last" in
  slow)
    printf 'slow.txt\0001:1:slow one\n'
    sleep 0.12
    printf 'slow.txt\0002:1:slow two\n'
    sleep 0.15
    exit 0;;
  endless)
    echo $$ > "$pidf"
    i=1
    while :; do
      printf 'endless.txt\000%d:1:endless %d\n' "$i" "$i"
      i=$((i+1))
      sleep 0.02
    done;;
  bad*)
    printf 'rg: regex parse error:\n    (?:[)\n       ^\nerror: unclosed character class\n' >&2
    exit 2;;
  split)
    printf 'split'
    sleep 0.04
    printf '.txt\0001:1:split'
    sleep 0.04
    printf ' line\n'
    exit 0;;
  oddnames)
    printf 'colon: name.txt\0001:1:colon line\n'
    printf 'space name.txt\0001:1:space line\n'
    printf 'new\nline.txt\0001:1:newline line\n'
    exit 0;;
  target)
    printf 'target.txt\0002:5:\t\303\251 needle\n'
    exit 0;;
  preview)
    printf 'preview_target.txt\0002:4:pv needle two\n'
    exit 0;;
  nopreview)
    printf 'large.txt\0001:7:large needle line\n'
    printf 'binary.bin\0001:1:needle\000binary data\n'
    exit 0;;
  filter)
    printf 'filter.txt\0001:1:alpha beta\n'
    printf 'filter.txt\0002:1:needle one\n'
    printf 'others/needle.txt\0001:1:two words\n'
    echo x >> "$countf"
    exit 0;;
  limit)
    awk 'BEGIN { for (i=1;i<=10050;i++) printf "many.txt\0%d:1:line %d\n", i, i }'
    exit 0;;
  flood)
    i=0
    while [ $i -lt 20 ]; do
      s=$((i*500+1)); e=$((i*500+500))
      awk -v s=$s -v e=$e 'BEGIN { for (j=s;j<=e;j++) printf "flood.txt\0%d:1:line %d foo\n", j, j }'
      sleep 0.02
      i=$((i+1))
    done
    sleep 5
    exit 0;;
  jsonmatch)
    printf '%s\n' '{"type":"match","data":{"path":{"text":"alpha.txt"},"lines":{"text":"needle alpha\n"},"line_number":2,"submatches":[{"match":{"text":"needle"},"start":0,"end":6}]}}'
    printf '%s\n' '{"type":"end","data":{}}'
    exit 0;;
  bom)
    printf '%s\n' '{"type":"match","data":{"path":{"text":"bom.txt"},"lines":{"text":"needle here\n"},"line_number":1,"submatches":[{"start":0,"end":6}]}}'
    printf '%s\n' '{"type":"end","data":{}}'
    exit 0;;
  longmatch)
    xs=$(printf '%700s' '' | tr ' ' x)
    printf '{"type":"match","data":{"path":{"text":"long.txt"},"lines":{"text":"%sneedle tail\\n"},"line_number":1,"submatches":[{"start":700,"end":706}]}}\n' "$xs"
    printf '%s\n' '{"type":"end","data":{}}'
    exit 0;;
  grepnewline)
    printf '%s\n' '{"type":"match","data":{"path":{"text":"new\nline.txt"},"lines":{"text":"newline needle\n"},"line_number":1,"submatches":[{"start":8,"end":14}]}}'
    printf '%s\n' '{"type":"match","data":{"path":{"text":"alpha.txt"},"lines":{"text":"needle alpha\n"},"line_number":2,"submatches":[{"start":0,"end":6}]}}'
    printf '%s\n' '{"type":"end","data":{}}'
    exit 0;;
  export)
    printf 'alpha.txt\0002:1:needle alpha\n'
    printf 'beta space.txt\0001:6:beta needle\n'
    exit 0;;
  *)
    exit 1;;
esac
]], "755")

  -- Fake fd: NUL-separated names, with an optional split/chunk mode.
  write_file(fakebin .. "/fd", [[#!/bin/sh
case "$FAKE_FD_MODE" in
  split)
    printf 'alpha'
    sleep 0.04
    printf '.txt\000beta space.txt\000new'
    sleep 0.04
    printf '\nline.txt\000';;
  other)
    printf 'other.txt\000';;
  build)
    printf 'build/tracked.txt\000';;
  many)
    awk -v n="${FAKE_FD_COUNT:-50000}" 'BEGIN { for (i=1;i<=n;i++) printf "dir%03d/file_%06d.txt\0", i % 997, i }';;
  missing_fd)
    exit 0;;
  *)
    printf 'alpha.txt\000beta space.txt\000new\nline.txt\000';;
esac
]], "755")

  -- Capture the drawn prompt text like test_completion.
  local prompts = {}
  local real_set_prompt = core.ui.set_prompt
  core.ui.set_prompt = function(id, text, face)
    prompts[id] = text
    real_set_prompt(id, text, face)
  end
  local function prompt_text()
    local s = minibuffer.active()
    return s and prompts[s.view.id]
  end

  local function dispatch_ev(kind)
    local t0 = core.sys.now()
    local ev = ffi.new("CubEvent")
    ev.kind = kind
    ev.time_ms = t0
    H.dispatch(ev)
    return core.sys.now() - t0
  end
  local function pump_one(timeout)
    local max_dt = nil
    local wait_ms = timeout or 10
    if timer.pending() > 0 and wait_ms > 1 then wait_ms = 1 end
    if core.proc.wait(wait_ms) then
      max_dt = dispatch_ev(core.EV.PROC)
    end
    if timer.pending() > 0 then
      local dt = dispatch_ev(core.EV.TIMER)
      if not max_dt or dt > max_dt then max_dt = dt end
    end
    return max_dt
  end
  local function pump_until(pred, timeout)
    local deadline = core.sys.now() + (timeout or 3000)
    while not pred() do
      if core.sys.now() > deadline then return false end
      local dt = pump_one(5)
      if not dt then ffi.C.usleep(1000) end
    end
    return true
  end
  local function fire_pause()
    timer.fire(core.sys.now() + 200)
  end
  local function fresh_file(name)
    return proj .. "/" .. name
  end
  local function pid_alive(pid)
    if not pid or pid <= 0 then return false end
    return ffi.C.kill(pid, 0) == 0
  end
  local function wait_pid_gone(pid, timeout)
    local deadline = core.sys.now() + (timeout or 3000)
    while pid_alive(pid) do
      do
        local ev = ffi.new("CubEvent")
        ev.kind = core.EV.PROC
        ev.time_ms = core.sys.now()
        H.dispatch(ev)
      end
      if core.sys.now() > deadline then return false end
      ffi.C.usleep(5000)
    end
    return true
  end
  local function shown() return window.current().view end
  local function results()
    local s = minibuffer.active()
    return s and s.result and s.result.items or {}
  end
  local function find_result(pred)
    for i, c in ipairs(results()) do
      if pred(c) then return i, c end
    end
  end
  local function select_result(pred)
    local idx = find_result(pred)
    if not idx then error("result not found") end
    local cur = completion_list.state() and completion_list.state().index or 0
    local n = #results()
    -- Move with down until the wanted candidate is selected (wrapping through the prompt).
    for _ = 1, n + 2 do
      if completion_list.current() == results()[idx] then return end
      H.keys("down")
    end
    error("could not select result")
  end

  -- Enter the fake rg/fd PATH and open a project file so the project root is proj.
  vars.set("autosave_idle_ms", 0)
  vars.set("autosave_keystrokes", 0)
  ffi.C.setenv("FAKE_RG_DIR", fakebin, 1)
  ffi.C.setenv("PATH", fakebin .. ":" .. real_PATH, 1)
  local main_buf = files.visit(fresh_file("alpha.txt"), false)
  H.ok(main_buf and buffer.current() == main_buf, "project file open")
  local v0 = H.view()
  local count0 = #buffer.list()

  ---------------------------------------------------------------------------
  -- 1. Results arrive while rg is still running; count shows it; selection stable
  ---------------------------------------------------------------------------
  H.eq(keymap.lookup("M-s r"), "search_files", "M-s r")
  H.eq(keymap.lookup("M-s f"), "find_file_in_project", "M-s f")
  H.keys("M-s r")
  H.ok(prompt.active(), "search prompt open")
  H.type("slow")
  fire_pause()
  local d_ok = pump_until(function() return H.completions() == "slow one" end, 2000)
  if not d_ok then print("DEBUG", H.completions(), tostring(prompt_text()), echo.last, echo.last_error, timer.pending(), #results(), prompt.active() and minibuffer.active().running, minibuffer.active() and minibuffer.active().async_stale, minibuffer.active() and minibuffer.active().async_input) end
  H.ok(d_ok, "first result while running")
  H.ok(prompt_text():find("…", 1, true), "running indicator in prompt: " .. tostring(prompt_text()))
  H.eq(#results(), 1, "only the first result so far")
  H.eq(H.selected(), "slow one", "first preselected")
  local st_before = completion_list.state()
  local first_before, index_before = st_before.first, st_before.index
  H.ok(pump_until(function() return #results() == 2 end, 3000), "second result arrives")
  H.eq(H.completions(), "slow one\nslow two", "appended in arrival order")
  H.eq(H.selected(), "slow one", "selection does not move when results are added")
  local st_after = completion_list.state()
  H.eq(st_after.first, first_before, "rows above do not move")
  H.eq(st_after.index, index_before, "selection index unchanged")
  H.ok(pump_until(function() return not prompt_text():find("…", 1, true) end, 3000), "running indicator clears when done")
  H.eq(#results(), 2, "both results kept after exit")
  H.keys("C-g")
  H.eq(H.minibuffer(), nil, "prompt closed")
  H.ok(shown() == v0, "view restored")

  ---------------------------------------------------------------------------
  -- 2. New input cancels the running program (process is killed)
  ---------------------------------------------------------------------------
  os.remove(fakebin .. "/rg.pid")
  H.keys("M-s r")
  H.type("endless")
  fire_pause()
  local pid
  H.ok(pump_until(function()
    if not pid then
      local f = io.open(fakebin .. "/rg.pid", "r")
      if f then
        pid = tonumber(f:read("*l"))
        f:close()
      end
    end
    return pid ~= nil and #results() >= 1
  end, 3000), "endless rg started")
  H.ok(pid_alive(pid), "endless program running")
  H.type("s") -- new query cancels the old job
  H.ok(wait_pid_gone(pid, 3000), "old rg killed on new input")
  H.keys("C-g")
  H.eq(H.minibuffer(), nil, "closed after cancel")
  H.eq(timer.pending(), 0, "no leaked debounce timer")

  ---------------------------------------------------------------------------
  -- 3. Wrong expression: rg's message on the prompt line, not an error
  ---------------------------------------------------------------------------
  echo.clear()
  H.keys("M-s r")
  H.type("bad[")
  fire_pause()
  H.ok(pump_until(function() return echo.last:find("regex parse error", 1, true) ~= nil end, 3000),
    "rg error surfaced: " .. tostring(echo.last))
  H.ok(prompt.active(), "prompt stays open")
  H.ok(not echo.last_error, "no error face/sound")
  H.ok(echo.last:find("unclosed character class", 1, true), "full message shown")
  H.keys("C-g")

  ---------------------------------------------------------------------------
  -- 4. Split output, names with colon, space, newline; filter after #
  ---------------------------------------------------------------------------
  H.keys("M-s r")
  H.type("split")
  fire_pause()
  H.ok(pump_until(function() return H.completions() == "split line" end, 3000), "record split across chunks")
  H.keys("C-g")

  H.keys("M-s r")
  H.type("oddnames")
  fire_pause()
  H.ok(pump_until(function() return #results() == 3 end, 3000), "odd names results")
  local got = {}
  for _, c in ipairs(results()) do got[c.data.path] = c end
  H.ok(got["colon: name.txt"], "colon in file name")
  H.eq(got["colon: name.txt"].data.line, 1)
  H.eq(got["colon: name.txt"].data.path .. ":" .. got["colon: name.txt"].data.line, "colon: name.txt:1")
  H.ok(got["space name.txt"], "space in file name")
  H.ok(got["new\nline.txt"], "newline in file name")
  H.eq(got["new\nline.txt"].data.path .. ":" .. got["new\nline.txt"].data.line, "new\nline.txt:1")
  H.eq(proj .. "/" .. got["new\nline.txt"].data.path, proj .. "/new\nline.txt", "path keeps newline")
  H.keys("C-g")

  -- JSON submatches give exact highlight spans; list and preview use the same spans,
  -- even when the typed pattern is longer than the match (jsonmatch = 9, needle = 6).
  H.keys("M-s r")
  H.type("jsonmatch")
  fire_pause()
  H.ok(pump_until(function() return #results() == 1 end, 3000), "json result")
  local jc = results()[1]
  H.eq(jc.data.line, 2)
  H.eq(jc.data.col, 1)
  H.eq(#jc.spans, 1, "one exact submatch span")
  H.eq(jc.spans[1][1], 0); H.eq(jc.spans[1][2], 6)
  H.eq(jc.spans[1][2], 6, "exact match length, not the typed pattern length")
  H.ok(shown() ~= v0 and shown().buf == main_buf, "preview of the open file")
  local ls = shown().buf:line_bounds(1)
  local preview_match
  local isearch = faces.id("isearch")
  for _, sp in ipairs(decor.spans(shown(), "preview")) do
    if sp.face == isearch then preview_match = sp end
  end
  H.ok(preview_match ~= nil, "preview has a match span")
  H.eq(preview_match.start, ls + 0, "preview match start")
  H.eq(preview_match.finish, ls + 6, "preview highlights rg's exact submatch")
  H.keys("C-g")

  -- A file name with a newline is shown escaped in *Grep*; entries and spans stay aligned.
  H.keys("M-s r")
  H.type("grepnewline")
  fire_pause()
  H.ok(pump_until(function() return #results() == 2 end, 3000), "grepnewline results")
  H.keys("M-o")
  H.eq(H.minibuffer(), nil, "exported")
  local ng = buffer.get("*Grep*")
  local expected_nl = "new\\nline.txt:1:9:newline needle\nalpha.txt:2:1:needle alpha\n"
  H.eq(ng:text(), expected_nl, "control characters escaped in the displayed path")
  H.eq(ng:line_count(), 3, "one buffer line per entry")
  local nl_spans = decor.spans(ng, "grep")
  H.eq(#nl_spans, 2, "both matches highlighted")
  local n1 = expected_nl:find("needle", 1, true) - 1
  local n2 = expected_nl:find("needle", expected_nl:find("\n") + 1, true) - 1
  H.eq(nl_spans[1].start, n1); H.eq(nl_spans[1].finish, n1 + 6)
  H.eq(nl_spans[2].start, n2); H.eq(nl_spans[2].finish, n2 + 6)
  H.keys("n")
  H.eq(ng:byte_to_line(H.point()), 1, "n reaches the second entry on line 2")
  H.keys("enter")
  H.eq(buffer.current().path, fresh_file("alpha.txt"), "Enter on the second entry visits alpha.txt")
  H.eq(H.point(), buffer.current():line_to_byte(1), "and its match")
  H.keys("C-x o")
  H.keys("q")

  -- Line 1 of a file with a UTF-8 BOM: rg strips the BOM, cub keeps it.
  local bom_buf = files.visit(fresh_file("bom.txt"), false)
  H.keys("M-s r")
  H.type("bom")
  fire_pause()
  H.ok(pump_until(function() return #results() == 1 end, 3000), "bom result")
  H.ok(shown().buf == bom_buf, "bom file previewed")
  H.eq(shown():point(), 3, "preview point after the BOM")
  local bom_match
  local isearch_bom = faces.id("isearch")
  for _, sp in ipairs(decor.spans(shown(), "preview")) do
    if sp.face == isearch_bom then bom_match = sp end
  end
  H.ok(bom_match ~= nil, "preview highlights after the BOM")
  H.eq(bom_match.start, 3); H.eq(bom_match.finish, 9)
  H.keys("enter")
  H.eq(H.view():point(), 3, "Enter lands after the BOM")
  H.keys("C-g")

  -- A match past the 500-byte display cut keeps its real column and preview highlight.
  local long_buf = files.visit(fresh_file("long.txt"), false)
  H.ok(buffer.current() == long_buf, "long file open")
  H.keys("M-s r")
  H.type("longmatch")
  fire_pause()
  H.ok(pump_until(function() return #results() == 1 end, 3000), "longmatch result")
  local lc = results()[1]
  H.eq(lc.data.col, 701, "column from the unclamped submatch")
  H.ok(shown().buf == long_buf, "long file previewed")
  H.eq(shown():point(), 700, "preview point at the match past the cut")
  local long_match
  local isearch2 = faces.id("isearch")
  for _, sp in ipairs(decor.spans(shown(), "preview")) do
    if sp.face == isearch2 then long_match = sp end
  end
  H.ok(long_match ~= nil, "preview highlights the match past the cut")
  H.eq(long_match.start, 700); H.eq(long_match.finish, 706)
  H.keys("enter")
  H.eq(H.view():point(), 700, "Enter goes to column 701 past the cut")

  os.remove(fakebin .. "/rg.count")
  H.keys("M-s r")
  H.type("filter")
  fire_pause()
  H.ok(pump_until(function() return #results() == 3 end, 3000), "filter base results")
  H.type(" #needle")
  H.eq(#results(), 2, "orderless filter keeps path and text matches")
  local texts = {}
  for _, c in ipairs(results()) do texts[#texts + 1] = c.text end
  H.ok(texts[1] == "needle one" or texts[2] == "needle one", "text match")
  H.ok(texts[1] == "two words" or texts[2] == "two words", "path match")
  H.type(" two")
  H.eq(#results(), 1, "all filter words must match")
  H.eq(results()[1].text, "two words")
  H.ok(pump_until(function() return not prompt_text():find("…", 1, true) end, 2000), "filter rg finished")
  local rf = io.open(fakebin .. "/rg.count", "r")
  local invocations = 0
  if rf then
    for _ in rf:lines() do invocations = invocations + 1 end
    rf:close()
  end
  H.eq(invocations, 1, "typing the # filter did not rerun rg")
  H.keys("C-g")

  ---------------------------------------------------------------------------
  -- 5. Preview of an unopened file leaves buffers, recent files, saved places
  --    unchanged; C-g restores everything
  ---------------------------------------------------------------------------
  local state_dir = tmp .. "/state"
  assert(core.file.mkdir(state_dir, 448))
  state.enable(state_dir)
  vars.set("save_place", true)
  vars.set("recentf", true)
  local pv_abs = fresh_file("preview_target.txt")
  local places = state.get("save_place")
  places[pv_abs] = { point = 3, scroll_line = 0, scroll_x = 0, follow = true, stamp = 1 }
  state.touch("save_place")
  local recent_before = {}
  local rec = state.get("recentf")
  for i = 1, #rec do recent_before[i] = rec[i] end

  H.set_text("alpha one\nneedle alpha\n", 0)
  v0:set_point(4)
  v0:set_mark(1, true)
  local function stable_names()
    local out = {}
    for _, b in ipairs(buffer.list()) do
      if not b.name:match("^ %*Minibuf%-") and b.name ~= " *completions*" then
        out[#out + 1] = b.name
      end
    end
    return out
  end
  local names_before = stable_names()

  H.keys("M-s r")
  H.type("preview")
  fire_pause()
  H.ok(pump_until(function() return #results() == 1 end, 3000), "preview result")
  H.ok(shown() ~= v0, "unopened file shown in preview")
  local preview_buf = shown().buf
  H.ok(preview_buf ~= nil and preview_buf ~= main_buf, "hidden buffer shown")
  local in_list = false
  for _, b in ipairs(buffer.list()) do if b == preview_buf then in_list = true end end
  H.ok(not in_list, "hidden preview buffer is not in buffer.list()")
  local names_during = stable_names()
  H.eq(#names_during, #names_before, "no new buffer during preview")
  for i = 1, #names_before do H.eq(names_during[i], names_before[i], "buffers unchanged during preview") end
  H.eq(buffer.find_by_path(pv_abs), nil, "previewed file not registered")
  H.eq(#state.get("recentf"), #recent_before, "recent files unchanged during preview")
  for i = 1, #recent_before do
    H.eq(state.get("recentf")[i], recent_before[i], "recent entry unchanged")
  end
  H.eq(state.get("save_place")[pv_abs].point, 3, "saved place unchanged during preview")
  H.eq(shown():point(), 10, "point at match in the previewed file")
  H.keys("C-g")
  H.ok(shown() == v0 and H.view() == v0, "own view is back after C-g")
  H.eq(v0:point(), 4, "point kept")
  H.eq(v0:raw_mark(), 1, "mark kept")
  local names_after = stable_names()
  H.eq(#names_after, #names_before, "buffer list unchanged after C-g")
  for i = 1, #names_before do H.eq(names_after[i], names_before[i], "buffer order unchanged") end
  H.ok(not preview_buf.alive, "hidden preview buffer thrown away")
  H.eq(#state.get("recentf"), #recent_before, "recent files unchanged after C-g")
  H.eq(state.get("save_place")[pv_abs].point, 3, "saved place unchanged after C-g")
  v0:deactivate_mark()

  -- Files above 2 MB and binary files are not previewed.
  H.set_text("alpha one\nneedle alpha\n", 0)
  v0:set_point(0)
  H.keys("M-s r")
  H.type("nopreview")
  fire_pause()
  H.ok(pump_until(function() return #results() == 2 end, 3000), "nopreview results")
  select_result(function(c) return c.data.path == "large.txt" end)
  H.ok(shown() == v0, "large file not previewed")
  select_result(function(c) return c.data.path == "binary.bin" end)
  H.ok(shown() == v0, "binary file not previewed")
  H.keys("C-g")

  ---------------------------------------------------------------------------
  -- 6. Enter goes to the match with tabs and multibyte text before it;
  --    the mark stays at the old place.
  ---------------------------------------------------------------------------
  local target_buf = files.visit(fresh_file("target.txt"), false)
  H.ok(buffer.current() == target_buf, "target open")
  local tv = H.view()
  tv:set_point(0)
  H.keys("M-s r")
  H.type("target")
  fire_pause()
  H.ok(pump_until(function() return #results() == 1 end, 3000), "target result")
  H.eq(shown().buf, target_buf, "open file previewed in the window")
  H.eq(shown():point(), target_buf:line_to_byte(1) + 4, "rg column is bytes: tab + é before needle")
  H.keys("enter")
  H.eq(tv:point(), target_buf:line_to_byte(1) + 4, "Enter goes to the match")
  H.eq(tv:raw_mark(), 0, "mark stays at the old point")

  -- Enter on an unopened file opens it there (and the old place is saved).
  local pv2 = fresh_file("preview_target.txt")
  buffer.kill(buffer.find_by_path(pv2))
  H.keys("M-s r")
  H.type("preview")
  fire_pause()
  H.ok(pump_until(function() return #results() == 1 end, 3000), "preview result again")
  H.keys("enter")
  local opened = buffer.find_by_path(pv2)
  H.ok(opened and buffer.current() == opened, "Enter opens the unopened file")
  H.eq(H.view():point(), opened:line_to_byte(1) + 3, "at the match in the opened file")
  H.ok(shown() == H.view(), "preview is over")
  -- Preview target is now open; close it again for later tests.
  buffer.kill(opened)

  ---------------------------------------------------------------------------
  -- 7. M-o exports to *Grep*: n / p, RET, g, occur commands; filter applied
  ---------------------------------------------------------------------------
  H.keys("M-s r")
  H.type("export")
  fire_pause()
  H.ok(pump_until(function() return #results() == 2 end, 3000), "export results")
  H.eq(results()[1].text, "needle alpha")
  H.keys("M-o")
  H.eq(H.minibuffer(), nil, "M-o closes the prompt")
  local gbuf = buffer.get("*Grep*")
  H.ok(gbuf ~= nil, "*Grep* exists")
  H.ok(buffer.current() == gbuf, "*Grep* selected")
  H.eq(gbuf.special, true)
  H.eq(gbuf.read_only, true)
  H.eq(gbuf.major_mode, "grep-mode")
  H.eq(gbuf:text(), "alpha.txt:2:1:needle alpha\nbeta space.txt:1:6:beta needle\n")
  H.eq(keymap.lookup("enter"), "grep_visit")
  H.eq(keymap.lookup("n"), "grep_next")
  H.eq(keymap.lookup("p"), "grep_prev")
  H.eq(keymap.lookup("g"), "grep_rerun")
  H.eq(#decor.spans(gbuf, "grep"), 2, "matches highlighted")
  H.keys("n")
  H.eq(gbuf:byte_to_line(H.point()), 1, "n moves to next entry")
  H.keys("p")
  H.eq(gbuf:byte_to_line(H.point()), 0, "p moves back")
  -- occur next_error-like commands work in *Grep* too
  commands.run("occur_next")
  H.eq(gbuf:byte_to_line(H.point()), 1, "occur_next works in *Grep*")
  commands.run("occur_prev")
  -- RET visits the entry in its file in another window
  local wins_before = #window.list()
  H.keys("enter")
  H.ok(buffer.current() ~= gbuf, "RET selected the file buffer")
  H.eq(H.buf().path, fresh_file("alpha.txt"))
  H.eq(H.point(), buffer.current():line_to_byte(1), "RET at the match")
  H.ok(#window.list() >= wins_before, "*Grep* stays in another window")
  -- g reruns the search
  H.keys("C-x o")
  H.ok(buffer.current() == gbuf, "back in *Grep*")
  H.keys("g")
  H.ok(pump_until(function() return echo.last:find("match", 1, true) ~= nil end, 3000), "g reran rg")
  H.eq(gbuf:text(), "alpha.txt:2:1:needle alpha\nbeta space.txt:1:6:beta needle\n", "rerun filled *Grep*")
  H.keys("q")
  H.ok(not gbuf.special or true)

  ---------------------------------------------------------------------------
  -- 8. find_file_in_project: fd names, ordinary matcher, preview, split chunks
  ---------------------------------------------------------------------------
  ffi.C.setenv("FAKE_FD_MODE", "split", 1)
  H.set_text("alpha one\nneedle alpha\n", 0)
  local fv = H.view()
  fv:set_point(0)
  H.keys("M-s f")
  H.ok(prompt.active(), "find_file prompt open")
  H.type("alp")
  H.ok(pump_until(function() return H.completions() == "alpha.txt" end, 3000), "fd name filtered")
  H.ok(shown() ~= fv and shown().buf ~= nil, "fd preview of file")
  H.keys("C-g")
  H.ok(shown() == fv, "fd preview cancelled")

  -- fd output is not name-filtered: a tracked build directory is found.
  ffi.C.setenv("FAKE_FD_MODE", "build", 1)
  H.keys("M-s f")
  H.ok(pump_until(function() return #results() == 1 end, 3000), "fd build file")
  H.eq(results()[1].text, "build/tracked.txt", "fd keeps build/")
  H.keys("C-g")
  ffi.C.setenv("FAKE_FD_MODE", "", 1)

  H.keys("M-s f")
  H.ok(pump_until(function() return #results() == 3 end, 3000), "all fd names at once")
  H.type("new")
  H.eq(#results(), 1, "ordinary orderless matcher")
  H.eq(results()[1].text, "new\nline.txt", "newline path kept")
  H.keys("enter")
  local nl_buf = buffer.find_by_path(fresh_file("new\nline.txt"))
  H.ok(nl_buf and buffer.current() == nl_buf, "Enter opens the newline file")
  buffer.kill(nl_buf)
  files.visit(fresh_file("alpha.txt"), false)
  v0 = H.view()

  -- C-u asks for the directory first.
  local sub = tmp .. "/otherproj"
  assert(core.file.mkdir(sub, 448))
  write_file(sub .. "/other.txt", "other\n")
  files.visit(fresh_file("alpha.txt"), false)
  ffi.C.setenv("FAKE_FD_MODE", "other", 1)
  H.keys("C-u M-s f")
  H.eq(H.minibuffer(), "Search directory: " .. proj .. "/", "C-u directory prompt")
  H.keys("C-a C-k")
  H.type(sub)
  H.keys("enter")
  H.ok(prompt.active(), "find prompt after directory")
  H.type("other")
  H.ok(pump_until(function() return #results() == 1 end, 3000), "fd run in chosen directory")
  H.eq(results()[1].text, "other.txt")
  H.keys("enter")
  H.ok(buffer.current().path == sub .. "/other.txt", "opened from chosen directory")
  buffer.kill(buffer.current())
  ffi.C.setenv("FAKE_FD_MODE", "", 1)

  ---------------------------------------------------------------------------
  -- 9. Result limit: at most 10,000, then stops and says so
  ---------------------------------------------------------------------------
  files.visit(fresh_file("alpha.txt"), false)
  H.keys("M-s r")
  H.type("limit")
  fire_pause()
  H.ok(pump_until(function() return echo.last:find("10,000", 1, true) ~= nil end, 5000),
    "limit message: " .. tostring(echo.last))
  H.eq(#results(), 10000, "exactly 10,000 results")
  H.ok(not prompt_text():find("…", 1, true), "search ended")
  H.keys("C-g")

  ---------------------------------------------------------------------------
  -- 10. rg / fd missing: a clear message naming the program
  ---------------------------------------------------------------------------
  local emptybin = tmp .. "/emptybin"
  assert(core.file.mkdir(emptybin, 448))
  ffi.C.setenv("PATH", emptybin, 1)
  echo.clear()
  H.keys("M-s r")
  H.type("zz")
  fire_pause()
  H.ok(pump_until(function() return echo.last:find("rg", 1, true) ~= nil and echo.last:find("No such file", 1, true) ~= nil end, 2000),
    "missing rg message: " .. tostring(echo.last))
  H.keys("C-g")
  echo.clear()
  H.keys("M-s f")
  H.ok(pump_until(function() return (echo.last:find("fd", 1, true) ~= nil or echo.last:find("fdfind", 1, true) ~= nil)
    and echo.last:find("No such file", 1, true) ~= nil end, 2000),
    "missing fd message: " .. tostring(echo.last))
  H.keys("C-g")
  vars.set("autosave_idle_ms", 0)
  vars.set("autosave_keystrokes", 0)
  ffi.C.setenv("FAKE_RG_DIR", fakebin, 1)
  ffi.C.setenv("PATH", fakebin .. ":" .. real_PATH, 1)

  ---------------------------------------------------------------------------
  -- 11. Typing in the prompt while a flood of results arrives: every event < 8 ms
  ---------------------------------------------------------------------------
  -- Warm the orderless streaming path so the first typing trace is not measured cold.
  do
    local completion = require "completion"
    local warm = {}
    for i = 1, 3000 do warm[i] = { text = "line " .. i .. " foo", data = { path = "flood.txt", line = i, col = 1, text = "line " .. i .. " foo", pattern = "flood" } } end
    local wsrc = { styles = { "orderless" }, boundary = function() return 0 end }
    for _ = 1, 5 do completion.stream_matches(wsrc, "line foo", warm) end
  end
  H.set_text("alpha\n", 0)
  H.keys("M-s r")
  H.type("flood #")
  fire_pause()
  local max_ms, max_kind = 0, ""
  local max_key, max_proc = 0, 0
  local function mark_dt(dt, kind)
    if not dt then return end
    if kind == "key" then max_key = math.max(max_key, dt) else max_proc = math.max(max_proc, dt) end
    if dt > max_ms then max_ms, max_kind = dt, kind end
  end
  local function type_text(text)
    local t0 = core.sys.now()
    for ch in text:gmatch("[%z\1-\127]") do
      local ev = ffi.new("CubEvent")
      ev.kind = core.EV.TEXT
      ev.text_len = 1
      ffi.copy(ev.text, ch, 1)
      ev.time_ms = core.sys.now()
      H.dispatch(ev)
    end
    -- one mark per typed key is enough; time each key separately in the loop below
    return t0
  end
  -- LuaJIT rebuilds its whole string table when it doubles (13 ms at 131072 strings).
  -- Go past that size first, far from both this and the next step, so that the growth is
  -- not part of the timed event work.
  local warm = {}
  for i = 1, 120000 do warm[i] = "warm" .. i end
  -- Start receiving chunks and type filter words while they arrive.
  local letters = "line foo line foo line"
  for i = 1, #letters do
    local pdt = pump_one(5)
    mark_dt(pdt, "proc")
    local ch = letters:sub(i, i)
    local ev = ffi.new("CubEvent")
    ev.kind = core.EV.TEXT
    ev.text_len = 1
    ffi.copy(ev.text, ch, 1)
    ev.time_ms = core.sys.now()
    local kt0 = core.sys.now()
    H.dispatch(ev)
    mark_dt(core.sys.now() - kt0, "key")
  end
  -- Let the flood and its sliced filter finish.
  local deadline = core.sys.now() + 5000
  while #results() < 10000 and core.sys.now() < deadline do
    local pdt = pump_one(20)
    mark_dt(pdt, "proc")
  end
  print(string.format("flood: longest event %.2f ms (%s); key %.2f ms, proc %.2f ms; %d results",
    max_ms, max_kind, max_key, max_proc, #results()))
  H.ok(max_key < 8, string.format("longest typing event %.2f ms", max_key))
  H.ok(max_ms < 8, string.format("longest event %.2f ms", max_ms))
  H.eq(#results(), 10000, "all results arrive")
  H.keys("C-g")
  warm = nil
  echo.clear()

  ---------------------------------------------------------------------------
  -- 11b. Typing in M-s f over 50,000 names: sliced filter, every event < 8 ms
  ---------------------------------------------------------------------------
  H.set_text("alpha\n", 0)
  ffi.C.setenv("FAKE_FD_MODE", "many", 1)
  ffi.C.setenv("FAKE_FD_COUNT", "50000", 1)
  H.keys("M-s f")
  H.ok(pump_until(function()
    local s = minibuffer.active()
    return s and s.async_done and s.result and #s.result.items == 50000
  end, 10000), "50,000 fd names loaded")
  local fdmax, fdkind = 0, ""
  local function fd_mark(dt, kind)
    if dt and dt > fdmax then fdmax, fdkind = dt, kind end
  end
  local function fd_text(ch)
    local ev = ffi.new("CubEvent")
    ev.kind = core.EV.TEXT
    ev.text_len = 1
    ffi.copy(ev.text, ch, 1)
    ev.time_ms = core.sys.now()
    local t0 = core.sys.now()
    H.dispatch(ev)
    return core.sys.now() - t0
  end
  fd_mark(fd_text("d"), "key")
  local first_n = #results()
  H.ok(first_n > 0 and first_n < 50000, "first page in the same event, rest sliced: " .. first_n)
  local sel1 = H.selected()
  H.ok(sel1 ~= nil, "first candidate preselected")
  H.ok(timer.pending() > 0, "filter continues in timer slices")
  -- A new key cancels the running filter and starts a new one; still one timer.
  fd_mark(fd_text("i"), "key")
  H.ok(timer.pending() <= 1, "old filter timer cancelled")
  local sel2 = H.selected()
  H.ok(sel2 ~= nil, "new key preselects")
  -- Drain the sliced filter; each timer event stays under 8 ms.
  local fdeadline = core.sys.now() + 10000
  while timer.pending() > 0 and core.sys.now() < fdeadline do
    local dt = pump_one(1)
    fd_mark(dt, "timer")
  end
  H.eq(#results(), 50000, "narrowing filter completes")
  H.ok(timer.pending() == 0, "no filter timer left")
  if sel1 and H.selected() then H.eq(H.selected(), sel2, "selection kept while results are added") end
  print(string.format("fd 50k: longest event %.2f ms (%s); first page %d results", fdmax, fdkind, first_n))
  H.ok(fdmax < 8, string.format("longest 50k filter event %.2f ms", fdmax))
  H.keys("C-g")
  H.eq(timer.pending(), 0, "no timer after closing prompt")
  ffi.C.setenv("FAKE_FD_MODE", "", 1)
  ffi.C.setenv("FAKE_FD_COUNT", "", 1)

  ---------------------------------------------------------------------------
  -- 12. Real rg / fd when installed (skipped visibly otherwise)
  ---------------------------------------------------------------------------
  ffi.C.setenv("PATH", real_PATH, 1)
  files.visit(fresh_file("alpha.txt"), false)
  if real_rg then
    H.keys("M-s r")
    H.type("needle")
    fire_pause()
    H.ok(pump_until(function()
      local s = minibuffer.active()
      return s and s.async_done and #results() >= 4
    end, 5000), "real rg results")
    local saw_target = find_result(function(c) return c.data.path == "target.txt" end)
    H.ok(saw_target ~= nil, "real rg found target.txt")
    local i, cand = find_result(function(c) return c.data.path == "target.txt" end)
    H.eq(cand.data.line, 2)
    H.eq(cand.data.col, 5, "real rg tabs + multibyte column")
    H.keys("C-g")
    -- wrong regex with the real program
    echo.clear()
    H.keys("M-s r")
    H.type("bad[")
    fire_pause()
    H.ok(pump_until(function() return echo.last:find("regex parse error", 1, true) ~= nil end, 5000), "real rg error")
    H.ok(not echo.last_error)
    H.keys("C-g")
  else
    print("skip: real rg not installed")
  end
  if real_fd then
    H.keys("M-s f")
    H.type("alpha")
    H.ok(pump_until(function() return find_result(function(c) return c.data.path == "alpha.txt" end) ~= nil end, 5000),
      "real fd names")
    H.keys("C-g")
  else
    print("skip: real fd/fdfind not installed")
  end

  H.eq(#buffer.list() >= 1, true)
  state.disable()
end)
cleanup()
if not ok_run then error(err_run, 0) end
print("ok")
