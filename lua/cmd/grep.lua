-- cmd.grep: search the files of the project with rg, and find files with fd.
--
-- Commands
--   search_files         M-s r   text in the files of the project, with preview; C-u asks
--                                for the directory first
--   find_file_in_project M-s f   file names of the project (fd), filtered while typing, with
--                                preview; C-u asks for the directory first
--   grep_visit           RET     *Grep*: jump to the entry in its file (another window)
--   grep_next / grep_prev  n / p *Grep*: next / previous entry (wrapping)
--   grep_rerun           g       *Grep*: run the same search again in the background
--   grep_quit            q       *Grep*: close its window
--
-- search_files: input is a Rust regular expression for rg (smart case, hidden and ignored
-- files left out as rg does). After a space followed by "#", further words filter the
-- results already found in the orderless way of lua/orderless.lua, matched against
-- "file:line: text" (so a word can match the path too). The search starts after 2
-- characters and 80 ms without a key. rg runs as `rg --null --line-number --column
-- --no-heading --color=never --smart-case --max-columns 500 --max-columns-preview`, so
-- colons, spaces and newlines in file names and non-UTF-8 text survive, and long lines are
-- cut. A wrong expression shows rg's message on the prompt line (not as an error). At most
-- 10,000 results are kept; then the program is stopped and the prompt says so. M-o puts the
-- current results into *Grep* (occur-mode-like: n / p, RET, g, q).
--
-- Candidates show the line with a "file:line" note and the match highlighted. Moving the
-- selection previews the match in the window, also for files that are not open: those are
-- loaded into a hidden buffer (no buffer list, recent files or saved place changes) and
-- dropped when the prompt closes; files above 2 MB and binary files are not previewed.
-- Enter goes to the match (the mark stays at the old place); C-g restores everything.
-- find_file_in_project (also C-x p f) uses project.file_source: `fd --type f
-- --strip-cwd-prefix --print0 --color never` (or fdfind) when it can be started, else the
-- timer-sliced walk, filtered with the ordinary matcher.
local buffer = require "buffer"
local commands = require "commands"
local completion = require "completion"
local core = require "core"
local decor = require "decor"
local echo = require "echo"
local edit = require "edit"
local hooks = require "hooks"
local json = require "json"
local keymap = require "keymap"
local minibuffer = require "minibuffer"
local modes = require "modes"
local orderless = require "orderless"
local preview = require "preview"
local proc = require "proc"
local project = require "project"
local prompt = require "prompt"
local sources = require "completion_sources"
local timer = require "timer"
local undo = require "undo"
local view = require "view"
local window = require "window"

local M = {}

local MAX_RESULTS = 10000
local MAX_COLUMNS = 500
local PAUSE_MS = 80
local MIN_CHARS = 2
local GREP_BUF_NAME = "*Grep*"

---------------------------------------------------------------------------
-- Paths
---------------------------------------------------------------------------

local function buffer_dir(buf)
  if buf and buf.path then
    return buf.path:match("^(.*)/[^/]*$") or "/"
  end
  return buffer.normalize_path(os.getenv("PWD") or ".")
end

local function join(dir, rel)
  if rel:sub(1, 1) == "/" then return buffer.normalize_path(rel) end
  if dir == "/" then return "/" .. rel end
  return dir .. "/" .. rel
end

-- Line 1 of a UTF-8 BOM file: rg strips the BOM, cub keeps its 3 bytes.
local function bom_offset(buf, ls)
  if ls == 0 and buf:len() >= 3 and buf:read(0, 3) == "\239\187\191" then return 3 end
  return 0
end

local function entry_position(buf, line, col)
  local count = buf:line_count()
  local idx = math.max(0, math.min((line or 1) - 1, count - 1))
  local ls, le = buf:line_bounds(idx)
  local pos = math.max(ls, math.min(ls + math.max(0, (col or 1) - 1), le))
  if idx == 0 then pos = math.min(pos + bom_offset(buf, ls), le) end
  return pos
end

---------------------------------------------------------------------------
-- Candidates
---------------------------------------------------------------------------

local function candidate_note(cand)
  local d = cand.data
  return d.path .. ":" .. tostring(d.line)
end

local function candidate_spans(cand)
  if cand.spans then return cand.spans end
  -- Only the older line format lacks rg's submatches; --json carries exact spans.
  local d = cand.data
  local text = d.text
  local n = #text
  local start = math.max(0, (d.col or 1) - 1)
  local len = #(d.pattern or "")
  if len < 1 then len = 1 end
  local finish = math.min(n, start + len)
  if start <= n and finish > start then return { { start, finish } } end
  return {}
end

local function make_candidate(path, line, col, text, pattern, id)
  return {
    id = id,
    text = text,
    match_text = string.format("%s:%d %s", path, line, text),
    data = { path = path, line = line, col = col, text = text, pattern = pattern },
  }
end

local B64 = {}
do
  local chars = "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789+/"
  for i = 1, #chars do B64[chars:byte(i)] = i - 1 end
end

local function b64decode(s)
  local out, bits, n = {}, 0, 0
  for i = 1, #s do
    local b = s:byte(i)
    if b == 61 then break end
    local v = B64[b]
    if v then
      bits = bits * 64 + v
      n = n + 6
      if n >= 8 then
        n = n - 8
        local div = 2 ^ n
        out[#out + 1] = string.char(math.floor(bits / div) % 256)
        bits = bits % div
      end
    end
  end
  return table.concat(out)
end

local function clean_stderr(parts)
  local s = table.concat(parts):gsub("\r", ""):gsub("\n%s*", " "):gsub("%s+$", "")
  return s
end

---------------------------------------------------------------------------
-- rg
---------------------------------------------------------------------------

local function rg_argv(pattern)
  return {
    "rg", "--json", "--smart-case", "--max-columns", tostring(MAX_COLUMNS),
    "--max-columns-preview", "--", pattern,
  }
end

-- Parsing rg output is bounded per event; the rest is picked up by a timer event,
-- so a burst of results never holds up typing. Both `--json` (exact submatch spans)
-- and the older NUL-separated line format are understood.
local EVENT_BUDGET_MS = 0.3
local EVENT_MAX_RECORDS = 30
local rg_event_start = core.sys.now()

hooks.add("pre_event", function()
  rg_event_start = core.sys.now()
end)

local function json_line_candidate(line, pattern)
  local obj = json.decode(line)
  if type(obj) ~= "table" or obj.type ~= "match" then return nil end
  local d = obj.data
  if type(d) ~= "table" then return nil end
  local pdat = d.path or {}
  local path = pdat.text or (type(pdat.bytes) == "string" and b64decode(pdat.bytes)) or ""
  local ldat = d.lines or {}
  local text = ldat.text or (type(ldat.bytes) == "string" and b64decode(ldat.bytes)) or ""
  text = text:gsub("\r\n$", ""):gsub("\n$", "")
  if #text > MAX_COLUMNS then
    local cut = MAX_COLUMNS
    while cut > 0 do
      local b = text:byte(cut + 1)
      if not b or b < 0x80 or b >= 0xC0 then break end
      cut = cut - 1
    end
    text = text:sub(1, cut)
  end
  -- Spans stay in the real line's coordinates even when the displayed text is cut.
  local spans = {}
  for _, sm in ipairs(d.submatches or {}) do
    local a, b = tonumber(sm.start), tonumber(sm["end"])
    if a and b and a >= 0 and b > a then spans[#spans + 1] = { a, b } end
  end
  local line_no = tonumber(d.line_number) or 1
  local col = spans[1] and (spans[1][1] + 1) or 1
  local cand = make_candidate(path, line_no, col, text, pattern, 0)
  if #spans > 0 then cand.spans = spans end
  return cand
end

local function start_rg(dir, pattern, on_batch, on_done)
  local job = {
    canceled = false, finished = false, raw = "", raw_pos = 1, stderr = {}, count = 0,
    timer = nil, proc = nil, format = nil, exit_code = nil, exit_done = false,
  }
  local parse_step, finish_exit, schedule_drain
  local function finish(message)
    if job.finished then return end
    job.finished = true
    if job.timer then timer.cancel(job.timer); job.timer = nil end
    if not job.canceled then on_done(message) end
  end
  function job.cancel()
    if job.canceled then return end
    job.canceled = true
    job.finished = true
    job.raw = ""
    job.raw_pos = 1
    if job.timer then timer.cancel(job.timer); job.timer = nil end
    if job.proc then
      job.proc:kill()
      job.proc = nil
    end
  end

  schedule_drain = function()
    if job.timer or job.finished or job.canceled then return end
    job.timer = timer.after(0, function()
      job.timer = nil
      if job.canceled or job.finished then return end
      rg_event_start = core.sys.now()
      parse_step(false)
    end)
  end

  finish_exit = function()
    if job.finished or job.canceled or job.exit_done or job.exit_code == nil then return end
    job.exit_done = true
    local code = job.exit_code
    if code == 2 or code >= 128 then
      local msg = clean_stderr(job.stderr)
      if msg == "" then msg = "rg: exited with status " .. tostring(code) end
      finish(msg)
    elseif code == 0 or code == 1 then
      finish(nil)
    else
      local msg = clean_stderr(job.stderr)
      finish(msg ~= "" and msg or ("rg: exited with status " .. tostring(code)))
    end
  end

  local function has_more()
    local raw, pos = job.raw, job.raw_pos
    if job.format == "json" then
      return raw:find("\n", pos, true) ~= nil
    end
    local z = raw:find("\0", pos, true)
    return z ~= nil and raw:find("\n", z + 1, true) ~= nil
  end

  local function compact()
    if job.raw_pos <= 1 then return end
    if job.raw_pos > 65536 or (job.raw_pos - 1) > (#job.raw - job.raw_pos + 1) then
      job.raw = job.raw:sub(job.raw_pos)
      job.raw_pos = 1
    end
  end

  parse_step = function(force_all)
    if job.finished or job.canceled then return end
    local started = rg_event_start
    local budget = force_all and math.huge or EVENT_BUDGET_MS
    local maxrec = force_all and math.huge or EVENT_MAX_RECORDS
    local batch, parsed = {}, 0
    local truncated = false
    if job.format == "json" then
      local raw = job.raw
      local pos = job.raw_pos
      while true do
        local nl = raw:find("\n", pos, true)
        if not nl then break end
        local line = raw:sub(pos, nl - 1)
        pos = nl + 1
        if line:sub(1, 1) == "{" then
          local cand = json_line_candidate(line, pattern)
          if cand then
            job.count = job.count + 1
            cand.id = job.count
            batch[#batch + 1] = cand
            parsed = parsed + 1
            if job.count >= MAX_RESULTS then truncated = true; break end
          end
        end
        if not force_all and (parsed >= maxrec
            or (parsed % 8 == 0 and core.sys.now() - started >= budget)) then
          break
        end
      end
      job.raw_pos = pos
      compact()
    else
      local raw = job.raw
      local pos = job.raw_pos
      while true do
        local z = raw:find("\0", pos, true)
        if not z then break end
        local nl = raw:find("\n", z + 1, true)
        if not nl then break end
        local path = raw:sub(pos, z - 1)
        local meta = raw:sub(z + 1, nl - 1)
        local line, col, text = meta:match("^(%d+):(%d+):(.*)$")
        pos = nl + 1
        if line then
          job.count = job.count + 1
          batch[#batch + 1] = make_candidate(path, tonumber(line), tonumber(col), text, pattern, job.count)
          parsed = parsed + 1
          if job.count >= MAX_RESULTS then truncated = true; break end
        end
        if not force_all and (parsed >= maxrec
            or (parsed % 8 == 0 and core.sys.now() - started >= budget)) then
          break
        end
      end
      job.raw_pos = pos
      compact()
    end
    if #batch > 0 then on_batch(batch) end
    if truncated then
      job.raw = ""
      job.raw_pos = 1
      finish("Search stopped at 10,000 results")
      if job.proc then job.proc:kill(); job.proc = nil end
      return
    end
    if has_more() then
      schedule_drain()
    elseif job.exit_code ~= nil then
      finish_exit()
    end
  end

  local p, message = proc.start {
    cmd = rg_argv(pattern),
    cwd = dir,
    on_stdout = function(data)
      if job.finished or job.canceled then return end
      job.raw = job.raw .. data
      if job.format == nil and #job.raw > 0 then
        job.format = job.raw:sub(1, 1) == "{" and "json" or "legacy"
      end
      if not job.timer then parse_step(false) end
    end,
    on_stderr = function(data)
      if not job.canceled then job.stderr[#job.stderr + 1] = data end
    end,
    on_exit = function(code, signal)
      if job.finished or job.canceled then return end
      job.proc = nil
      job.exit_code = code
      if job.timer then return end
      if has_more() then
        parse_step(false)
      else
        -- Any remaining complete legacy record without a newline is not a record.
        finish_exit()
      end
    end,
  }
  if not p then
    job.finished = true
    on_done(message)
    return job
  end
  job.proc = p
  return job
end

local function split_search_input(input)
  local i = input:find(" #", 1, true)
  if i then
    return input:sub(1, i - 1), input:sub(i + 2), i
  end
  return input, "", nil
end

local function grep_source(dir)
  local src
  src = {
    category = "grep",
    styles = { "orderless" },
    preselect = "first",
    -- Input is the regex, then after " #" the orderless filter words. A trailing
    -- space without "#" yet is the begin of that delimiter while it is being typed.
    query = function(input)
      local i = input:find(" #", 1, true)
      if i then return input:sub(1, i - 1) end
      if input:sub(-1) == " " then return input:sub(1, -2) end
      return input
    end,
    boundary = function(input)
      local _, _, i = split_search_input(input)
      return i and i + 1 or #input
    end,
    start = function(input, sink)
      local pattern = src.query(input)
      local job = { canceled = false, timer = nil, rg = nil }
      function job.cancel()
        if job.canceled then return end
        job.canceled = true
        if job.timer then timer.cancel(job.timer); job.timer = nil end
        if job.rg then job.rg.cancel(); job.rg = nil end
      end
      if #pattern < MIN_CHARS then
        sink.done()
        return job
      end
      job.timer = timer.after(PAUSE_MS, function()
        job.timer = nil
        if job.canceled then return end
        job.rg = start_rg(dir, pattern,
          function(items)
            if not job.canceled then sink.add(items) end
          end,
          function(message)
            if job.canceled then return end
            job.rg = nil
            sink.done(message)
          end)
      end)
      return job
    end,
    spans = candidate_spans,
    annotate = function(cand)
      return { { text = candidate_note(cand), face = "completion_annotation" } }
    end,
  }
  return src
end

---------------------------------------------------------------------------
-- Preview of grep results
---------------------------------------------------------------------------

local function grep_line_spans(buf, pos, cand)
  local line = buf:byte_to_line(pos)
  local ls, le = buf:line_bounds(line)
  local spans = {
    { start = ls, finish = le, face = "completions_highlight", priority = 1 },
  }
  local bom = bom_offset(buf, ls)
  for _, sp in ipairs(candidate_spans(cand)) do
    local a, b = ls + bom + sp[1], math.min(le, ls + bom + sp[2])
    if b > a then
      spans[#spans + 1] = { start = a, finish = b, face = "isearch", priority = 2 }
    end
  end
  return spans
end

---------------------------------------------------------------------------
-- *Grep*
---------------------------------------------------------------------------

local function get_grep_buffer()
  local gbuf = buffer.get_or_create(GREP_BUF_NAME, { special = true, read_only = true })
  gbuf.special = true
  gbuf.read_only = true
  if gbuf.major_mode ~= "grep-mode" then modes.set_major(gbuf, "grep-mode") end
  return gbuf
end

-- A name fit for one *Grep* line (as visible() in Dired search does).
local function visible_path(s)
  return (s:gsub("%c", function(c)
    if c == "\n" then return "\\n"
    elseif c == "\t" then return "\\t"
    else return "?" end
  end))
end

local function fill_grep(gbuf, dir, input, items)
  local parts, spans, entries = {}, {}, {}
  local pos = 0
  for i, cand in ipairs(items) do
    local e = cand.data
    local shown_path = visible_path(e.path)
    local prefix = shown_path .. ":" .. tostring(e.line) .. ":" .. tostring(e.col) .. ":"
    local out = prefix .. e.text
    entries[#parts] = {
      abs = join(dir, e.path), path = e.path, line = e.line, col = e.col, text = e.text,
    }
    for _, sp in ipairs(candidate_spans(cand)) do
      local maxb = #e.text
      local a = math.min(#prefix + sp[1], #prefix + maxb)
      local b = math.min(#prefix + sp[2], #prefix + maxb)
      if b > a then
        spans[#spans + 1] = { start = pos + a, finish = pos + b, face = "match" }
      end
    end
    parts[#parts + 1] = out
    pos = pos + #out + 1
  end
  local text = #parts > 0 and (table.concat(parts, "\n") .. "\n") or ""
  buffer.with_writable(gbuf, function()
    edit.replace(gbuf, 0, gbuf:len(), text, { undo = false, force = true })
  end)
  undo.reset(gbuf)
  decor.set(gbuf, "grep", spans)
  gbuf._grep_entries = entries
  gbuf._grep_state = { dir = dir, input = input }
  return #parts
end

local function show_grep_buffer(dir, input, items)
  local had = buffer.get(GREP_BUF_NAME) ~= nil
  local gbuf = get_grep_buffer()
  local n = fill_grep(gbuf, dir, input, items)
  if n == 0 then
    if not had then buffer.kill(gbuf) end
    echo.show("No matches")
    return nil
  end
  local was_shown = false
  for _, w in ipairs(window.list()) do
    if w.view.buf == gbuf then was_shown = true; break end
  end
  if not was_shown then
    local win = window.display_buffer(gbuf, { select = true })
    if win and win.view then win.view:set_point(0) end
  elseif buffer.current() ~= gbuf then
    for _, w in ipairs(window.list()) do
      if w.view.buf == gbuf then window.select(w); break end
    end
  end
  echo.show(n .. (n == 1 and " match" or " matches"))
  return gbuf
end

hooks.add("buffer_killed", function(b)
  if b._grep_job then
    b._grep_job.cancel()
    b._grep_job = nil
  end
end)

local function grep_context()
  local gbuf, v = buffer.current(), view.current()
  if not gbuf or gbuf.major_mode ~= "grep-mode" or not v or v.buf ~= gbuf then return nil end
  local line = gbuf:byte_to_line(math.min(v:point(), gbuf:len()))
  local entry = gbuf._grep_entries and gbuf._grep_entries[line]
  return gbuf, v, line, entry
end

local function visit_entry(e)
  local target = buffer.find_by_path(e.abs)
  local target_win
  if target then
    for _, w in ipairs(window.list()) do
      if w.view.buf == target then target_win = w; break end
    end
    if not target_win then
      target_win = window.display_buffer(target, { select = false })
    end
  else
    local files = require "cmd.files"
    target = files.visit(e.abs, true)
    if not target then return end
    target_win = window.current()
  end
  if not target_win or not target_win.view then return end
  local buf = target_win.view.buf
  target_win.view:set_point(entry_position(buf, e.line, e.col))
  target_win.view:ensure_visible()
  window.select(target_win)
end

local function move_grep_entry(dir)
  local gbuf, v, line = grep_context()
  if not gbuf then return end
  local entries = gbuf._grep_entries
  if not entries then return end
  local n = gbuf:line_count()
  local target
  local i = line
  for _ = 1, n do
    i = i + dir
    if i < 0 then i = n - 1 elseif i >= n then i = 0 end
    if entries[i] then target = i; break end
  end
  if target then
    v:set_point(gbuf:line_to_byte(target))
    v:ensure_visible()
  end
end

local function rerun_grep(gbuf)
  local state = gbuf._grep_state
  if not state then return end
  if gbuf._grep_job then
    gbuf._grep_job.cancel()
    gbuf._grep_job = nil
  end
  local input = state.input
  local pattern, filter = split_search_input(input)
  if pattern == "" then
    echo.show("No query")
    return
  end
  echo.show("Searching…")
  local items = {}
  local job
  job = start_rg(state.dir, pattern,
    function(batch)
      for _, c in ipairs(batch) do items[#items + 1] = c end
    end,
    function(message)
      if gbuf._grep_job == job then gbuf._grep_job = nil end
      if not gbuf.alive then return end
      local out = items
      if filter ~= "" then
        local matcher = orderless.compile(filter)
        out = {}
        for _, c in ipairs(items) do
          if matcher:match(c.match_text or c.text) then out[#out + 1] = c end
        end
      end
      if message and #out == 0 then
        echo.show(message)
        return
      end
      local n = fill_grep(gbuf, state.dir, input, out)
      if message then
        echo.show(message)
      else
        echo.show(n .. (n == 1 and " match" or " matches"))
      end
      local v = view.current()
      if v and v.buf == gbuf then
        v:set_point(math.min(v:point(), gbuf:len()))
        v:ensure_visible()
      end
    end)
  if not job.finished then gbuf._grep_job = job end
end

local grep_map = keymap.new()
keymap.bind(grep_map, "enter", "grep_visit")
keymap.bind(grep_map, "n", "grep_next")
keymap.bind(grep_map, "p", "grep_prev")
keymap.bind(grep_map, "g", "grep_rerun")
keymap.bind(grep_map, "q", "grep_quit")

modes.define_major("grep-mode", {
  label = "Grep",
  keymap = grep_map,
  doc = "Major mode for *Grep* results. RET visits the match in another window, n / p move between entries, g reruns the search, q closes the window.",
})

commands.define("grep_visit", function()
  local _, _, _, entry = grep_context()
  if not entry then
    echo.show("No grep entry on this line")
    return
  end
  visit_entry(entry)
end, "Jump to the match of the current *Grep* entry in its file")

commands.define("grep_next", function() move_grep_entry(1) end, "Move to the next *Grep* entry")
commands.define("grep_prev", function() move_grep_entry(-1) end, "Move to the previous *Grep* entry")

commands.define("grep_rerun", function()
  local gbuf = grep_context()
  if gbuf then rerun_grep(gbuf) end
end, "Rerun *Grep* with the same query")

commands.define("grep_quit", function()
  local gbuf = buffer.current()
  if not gbuf or gbuf.major_mode ~= "grep-mode" then
    echo.show("Not in a *Grep* buffer")
    return
  end
  window.quit_window()
end, "Close the *Grep* window")

M.grep_visit = function()
  local _, _, _, entry = grep_context()
  if entry then visit_entry(entry) end
end
M.grep_next = function() move_grep_entry(1) end
M.grep_prev = function() move_grep_entry(-1) end
M.grep_rerun = function()
  local gbuf = grep_context()
  if gbuf then rerun_grep(gbuf) end
end
M.grep_quit = function()
  if buffer.current() and buffer.current().major_mode == "grep-mode" then window.quit_window() end
end

---------------------------------------------------------------------------
-- Directories and commands
---------------------------------------------------------------------------

local function prompt_directory(dir)
  local initial = dir == "/" and "/" or (dir .. "/")
  local text = prompt.read("Search directory", {
    initial = initial,
    source = sources.files({ dirs_only = true }),
  })
  if text == nil or text == "" then return nil end
  local path = buffer.normalize_path(sources.expand(text))
  local st = core.file.stat(path)
  if not st or not st.is_dir then
    echo.error("Not a directory: " .. path)
    return nil
  end
  return path
end

local function search_in_dir(dir, initial)
  local src = grep_source(dir)
  local p = preview.start()
  local exported
  local state
  local function show_candidate(cand)
    if not cand then
      p.reset()
      return
    end
    local e = cand.data
    local abs = join(dir, e.path)
    local open = buffer.find_by_path(abs)
    local function spans_for(b, pos)
      return grep_line_spans(b, pos, cand)
    end
    if open then
      local pos = entry_position(open, e.line, e.col)
      p.show(open, pos, spans_for(open, pos))
    else
      local ok = p.show_file(abs, function(hb)
        return entry_position(hb, e.line, e.col)
      end, function(hb)
        local pos = entry_position(hb, e.line, e.col)
        return spans_for(hb, pos)
      end, e.path)
      if not ok then p.reset() end
    end
  end
  local answer = prompt.read("search files", {
    source = src,
    initial = initial,
    remember_input = true,
    keys = {
      ["M-o"] = function(st)
        local sess = minibuffer.active()
        local result = sess and sess.result
        if not result or #result.items == 0 then
          echo.show("No results to export")
          return
        end
        local items = {}
        for i, c in ipairs(result.items) do items[i] = c end
        exported = { items = items, input = st.text }
        st.accept()
      end,
    },
    on_select = function(_, st, cand)
      state = st
      show_candidate(cand)
    end,
    on_done = function()
      p.finish()
    end,
  })
  if exported then
    show_grep_buffer(dir, exported.input, exported.items)
    return
  end
  if answer == nil then return end
  local cand = state and state.choice
  if not cand then
    echo.show("No result selected")
    return
  end
  local e = cand.data
  local abs = join(dir, e.path)
  local open = buffer.find_by_path(abs)
  if open then
    p.go(open, entry_position(open, e.line, e.col))
  else
    local files = require "cmd.files"
    local target = files.visit(abs, false)
    if target then
      local v = view.current()
      if v.buf == target then
        v:set_point(entry_position(target, e.line, e.col))
        v:ensure_visible()
      end
    end
  end
end

M.search = search_in_dir

commands.define("search_files", function()
  local ask_dir = commands.prefix_arg ~= nil
  local buf = buffer.current()
  local dir = project.root(buf) or buffer_dir(buf)
  if ask_dir then
    dir = prompt_directory(dir)
    if not dir then return end
  end
  search_in_dir(dir)
end, "Search the files of the project with rg, with preview (C-u: choose directory)")

local function find_file_in_project()
  local ask_dir = commands.prefix_arg ~= nil
  local buf = buffer.current()
  local dir = project.root(buf)
  if ask_dir or not dir then
    dir = prompt_directory(dir or buffer_dir(buf))
    if not dir then return end
  end
  local src, stop = project.file_source(dir)
  local p = preview.start()
  local state
  local function show_candidate(cand)
    if not cand then
      p.reset()
      return
    end
    local e = cand.data
    local path = e.abs
    local open = buffer.find_by_path(path)
    if open then
      p.show(open, 0)
    else
      if not p.show_file(path, 0, nil, e.path) then p.reset() end
    end
  end
  local answer = prompt.read("find file in project", {
    source = src,
    on_select = function(_, st, cand)
      state = st
      show_candidate(cand)
    end,
    on_done = function()
      p.finish()
      if stop then stop() end
    end,
  })
  if stop then stop() end
  if answer == nil then return end
  local cand = state and state.choice
  local abs
  if cand then
    abs = cand.data.abs
  elseif answer ~= "" then
    abs = answer
    if abs:sub(1, 1) ~= "/" then
      abs = dir == "/" and ("/" .. abs) or (dir .. "/" .. abs)
    end
    abs = buffer.normalize_path(sources.expand(abs))
  else
    echo.show("No file selected")
    return
  end
  local open = buffer.find_by_path(abs)
  if open then
    p.go(open, 0)
  else
    local files = require "cmd.files"
    local target = files.visit(abs, false)
    if target then
      local v = view.current()
      if v.buf == target then
        v:set_point(0)
        v:ensure_visible()
      end
    end
  end
end

commands.define("find_file_in_project", find_file_in_project,
  "Find a file in the project (fd, built-in listing fallback), with preview (C-u: choose directory)")
M.find_file = find_file_in_project

return M
