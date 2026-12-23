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
-- find_file_in_project runs `fd --type f --strip-cwd-prefix --print0 --color never` (or
-- fdfind) in the background and filters its names with the ordinary matcher.
--
-- The project root is found locally below until lua/project.lua provides it: walk up to
-- .jj or .git, else the current buffer's directory.
local buffer = require "buffer"
local commands = require "commands"
local completion = require "completion"
local core = require "core"
local decor = require "decor"
local echo = require "echo"
local edit = require "edit"
local hooks = require "hooks"
local keymap = require "keymap"
local minibuffer = require "minibuffer"
local modes = require "modes"
local orderless = require "orderless"
local preview = require "preview"
local proc = require "proc"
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
-- Project root (placeholder until lua/project.lua lands)
---------------------------------------------------------------------------

local function project_root(buf)
  local dir
  if buf and buf.path then
    dir = buf.path:match("^(.*)/[^/]*$") or "/"
  else
    dir = os.getenv("PWD") or "."
  end
  dir = buffer.normalize_path(dir)
  if dir == "" then dir = "/" end
  local cur = dir
  while true do
    if core.file.stat(cur == "/" and "/.jj" or (cur .. "/.jj"))
        or core.file.stat(cur == "/" and "/.git" or (cur .. "/.git")) then
      return cur
    end
    local parent = cur:match("^(.*)/[^/]*$")
    if not parent or parent == "" then parent = "/" end
    if parent == cur then break end
    cur = parent
  end
  return dir
end

local function join(dir, rel)
  if rel:sub(1, 1) == "/" then return buffer.normalize_path(rel) end
  if dir == "/" then return "/" .. rel end
  return dir .. "/" .. rel
end

local function entry_position(buf, line, col)
  local count = buf:line_count()
  local idx = math.max(0, math.min((line or 1) - 1, count - 1))
  local ls, le = buf:line_bounds(idx)
  return math.max(ls, math.min(ls + math.max(0, (col or 1) - 1), le))
end

---------------------------------------------------------------------------
-- Candidates
---------------------------------------------------------------------------

local function candidate_note(cand)
  local d = cand.data
  return d.path .. ":" .. tostring(d.line)
end

local function candidate_spans(cand)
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
  local note = path .. ":" .. tostring(line)
  return {
    id = id,
    text = text,
    note = note,
    match_text = note .. " " .. text,
    data = { path = path, line = line, col = col, text = text, pattern = pattern },
  }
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
    "rg", "--null", "--line-number", "--column", "--no-heading", "--color=never",
    "--smart-case", "--max-columns", tostring(MAX_COLUMNS), "--max-columns-preview",
    "--", pattern,
  }
end

-- Runs rg in dir; on_batch(items) gets parsed results as they are complete, on_done(message?)
-- runs once when the search ends (message: rg error or the result limit). Returns a job with
-- cancel(); cancel does not call on_done.
local function start_rg(dir, pattern, on_batch, on_done)
  local job = {
    canceled = false, finished = false, raw = "", stderr = {}, count = 0,
  }
  local function finish(message)
    if job.finished then return end
    job.finished = true
    if not job.canceled then on_done(message) end
  end
  function job.cancel()
    if job.canceled then return end
    job.canceled = true
    job.finished = true
    job.raw = ""
    if job.proc then
      job.proc:kill()
      job.proc = nil
    end
  end

  local function parse(data)
    job.raw = job.raw .. data
    local raw = job.raw
    local pos, batch, truncated = 1, {}, false
    while true do
      local z = raw:find("\0", pos, true)
      if not z then break end
      local nl = raw:find("\n", z + 1, true)
      if not nl then break end
      local path = raw:sub(pos, z - 1)
      local meta = raw:sub(z + 1, nl - 1)
      local line, col, text = meta:match("^(%d+):(%d+):(.*)$")
      if line then
        job.count = job.count + 1
        batch[#batch + 1] = make_candidate(path, tonumber(line), tonumber(col), text, pattern, job.count)
        if job.count >= MAX_RESULTS then
          pos = nl + 1
          truncated = true
          break
        end
      end
      pos = nl + 1
    end
    job.raw = truncated and "" or raw:sub(pos)
    if truncated then
      -- Drop anything past the limit before delivering the batch.
      while #batch > MAX_RESULTS do batch[#batch] = nil end
    end
    if #batch > 0 then on_batch(batch) end
    if truncated then
      finish("Search stopped at 10,000 results")
      if job.proc then job.proc:kill() end
    end
  end

  local p, message = proc.start {
    cmd = rg_argv(pattern),
    cwd = dir,
    on_stdout = function(data)
      if not job.finished and not job.canceled then parse(data) end
    end,
    on_stderr = function(data)
      if not job.canceled then job.stderr[#job.stderr + 1] = data end
    end,
    on_exit = function(code, signal)
      if job.finished or job.canceled then return end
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
-- fd
---------------------------------------------------------------------------

local FD_ARGS = { "--type", "f", "--strip-cwd-prefix", "--print0", "--color", "never" }

local function find_file_source(dir)
  local src = {
    category = "file",
    styles = { "orderless", "partial" },
    preselect = "first",
    -- fd lists the whole project; typing only filters the names received.
    query = function() return "" end,
    start = function(_input, sink)
      local job = { canceled = false, proc = nil, raw = "", stderr = {} }
      function job.cancel()
        if job.canceled then return end
        job.canceled = true
        job.raw = ""
        if job.proc then job.proc:kill(); job.proc = nil end
      end
      local function emit_paths(data)
        job.raw = job.raw .. data
        local raw = job.raw
        local batch = {}
        local from = 1
        while true do
          local z = raw:find("\0", from, true)
          if not z then break end
          local path = raw:sub(from, z - 1)
          if path ~= "" then
            batch[#batch + 1] = {
              text = path,
              data = { path = path, abs = join(dir, path) },
            }
          end
          from = z + 1
        end
        job.raw = raw:sub(from)
        if #batch > 0 then sink.add(batch) end
      end
      local function launch(name, fallback)
        if job.canceled then return end
        local cmd = { name, FD_ARGS[1], FD_ARGS[2], FD_ARGS[3], FD_ARGS[4], FD_ARGS[5], FD_ARGS[6] }
        local p, message = proc.start {
          cmd = cmd,
          cwd = dir,
          on_stdout = function(data)
            if not job.canceled then emit_paths(data) end
          end,
          on_stderr = function(data)
            if not job.canceled then job.stderr[#job.stderr + 1] = data end
          end,
          on_exit = function(code, signal)
            if job.canceled then return end
            if job.raw ~= "" then
              local rest = job.raw
              job.raw = ""
              emit_paths(rest .. "\0")
            end
            job.proc = nil
            if code ~= 0 and code < 128 then
              local msg = clean_stderr(job.stderr)
              sink.done(msg ~= "" and msg or (name .. ": exited with status " .. tostring(code)))
            else
              sink.done()
            end
          end,
        }
        if not p then
          if fallback then return launch(fallback, nil) end
          sink.done(message or "fd: not found")
          return
        end
        job.proc = p
      end
      launch("fd", "fdfind")
      return job
    end,
    annotate = function() return nil end,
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
  for _, sp in ipairs(candidate_spans(cand)) do
    local a, b = ls + sp[1], math.min(le, ls + sp[2])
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

local function fill_grep(gbuf, dir, input, items)
  local parts, spans, entries = {}, {}, {}
  local pos = 0
  for i, cand in ipairs(items) do
    local e = cand.data
    local prefix = e.path .. ":" .. tostring(e.line) .. ":" .. tostring(e.col) .. ":"
    local out = prefix .. e.text
    entries[i - 1] = {
      abs = join(dir, e.path), path = e.path, line = e.line, col = e.col, text = e.text,
    }
    for _, sp in ipairs(candidate_spans(cand)) do
      local a, b = #prefix + sp[1], #prefix + sp[2]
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

commands.define("search_files", function()
  local ask_dir = commands.prefix_arg ~= nil
  local buf = buffer.current()
  local dir = project_root(buf)
  if ask_dir then
    dir = prompt_directory(dir)
    if not dir then return end
  end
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
end, "Search the files of the project with rg, with preview (C-u: choose directory)")

commands.define("find_file_in_project", function()
  local ask_dir = commands.prefix_arg ~= nil
  local buf = buffer.current()
  local dir = project_root(buf)
  if ask_dir then
    dir = prompt_directory(dir)
    if not dir then return end
  end
  local src = find_file_source(dir)
  local p = preview.start()
  local state
  local function show_candidate(cand)
    if not cand then
      p.reset()
      return
    end
    local path = cand.data.abs
    local open = buffer.find_by_path(path)
    if open then
      p.show(open, 0)
    else
      if not p.show_file(path, 0, nil, cand.data.path) then p.reset() end
    end
  end
  local answer = prompt.read("find file", {
    source = src,
    on_select = function(_, st, cand)
      state = st
      show_candidate(cand)
    end,
    on_done = function()
      p.finish()
    end,
  })
  if answer == nil then return end
  local cand = state and state.choice
  if not cand then
    echo.show("No file selected")
    return
  end
  local e = cand.data
  local open = buffer.find_by_path(e.abs)
  if open then
    p.go(open, 0)
  else
    local files = require "cmd.files"
    local target = files.visit(e.abs, false)
    if target then
      local v = view.current()
      if v.buf == target then
        v:set_point(0)
        v:ensure_visible()
      end
    end
  end
end, "Find a file in the project with fd, with preview (C-u: choose directory)")

return M
