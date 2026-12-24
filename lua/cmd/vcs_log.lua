-- cmd.vcs_log: history and commit views of a Git or jj repository.
--
-- Commands
--   vcs_history            history of the repository ("*vcs-history: NAME*")
--   vcs_file_history       history of the current file, following renames in Git
--   vcs_history_next, vcs_history_previous   n / p
--   vcs_history_visit_commit                 RET
--   vcs_history_refresh                      g
--   vcs_history_copy_id                      w
--   vcs_history_toggle_other                 o   show the commit at point in the other window
--                                                while moving
--   vcs_history_filter                       f   text in message or author; empty clears
--   vcs_history_stop                         C-g / escape   stop reading
--   vcs_commit_visit                         RET on a diff line: visit that line of the file
--   vcs_commit_copy_id                       w
--   vcs_commit_stop                          C-g / escape
--   vcs_commit_quit                          q
-- A history view reads a page, renders it as it arrives, and reads more when the view
-- scrolls near its end; C-g or closing the view kills the running program.
local core = require "core"
local commands = require "commands"
local modes = require "modes"
local keymap = require "keymap"
local buffer = require "buffer"
local view = require "view"
local window = require "window"
local prompt = require "prompt"
local echo = require "echo"
local hooks = require "hooks"
local edit = require "edit"
local undo = require "undo"
local decor = require "decor"
local header_line = require "header_line"
local vcs = require "vcs"
local kill = require "cmd.kill"
local files = require "cmd.files"

local M = {}
local histories = {} -- the open history buffers

local PAGE = 100
local FLUSH = 32
local MAX_DIFF_LINES = 5000
local MAX_FILES = 1000

local DIFF_FACES = { added = "diff_added", removed = "diff_removed", hunk = "diff_hunk" }
local ESCAPES = { ["\n"] = "\\n", ["\r"] = "\\r", ["\t"] = "\\t" }
local function printable(name)
  return (name:gsub("%c", function(c) return ESCAPES[c] or string.format("\\x%02x", c:byte()) end))
end

local function fresh_name(kind, name)
  local full, n = "*" .. kind .. ": " .. name .. "*", 2
  while buffer.get(full) do
    full, n = "*" .. kind .. ": " .. name .. "<" .. n .. ">*", n + 1
  end
  return full
end

local function windows_showing(buf)
  local out = {}
  for _, w in ipairs(window.all()) do
    if not w.deleted and w.view.buf == buf then out[#out + 1] = w end
  end
  return out
end

local function fill(buf, text)
  buffer.with_writable(buf, function()
    edit.replace(buf, 0, buf:len(), text, { undo = false, force = true })
  end)
  undo.reset(buf)
end

local function stop_job_state(st)
  local job = st.job
  st.job = nil
  if not job or job.finished then return end
  job.cancelled = true
  for p in pairs(job.procs) do p:kill() end
end

local function repo_of_buffer(buf)
  if buf.vcs_repo then return buf.vcs_repo end
  if buf.vcs_history then return buf.vcs_history.repo end
  if buf.vcs_commit_view then return buf.vcs_commit_view.repo end
  local dir
  if buf.dired then dir = buf.dired.dir
  elseif buf.path then dir = buf.path:match("^(.*)/") end
  dir = dir or buffer.normalize_path(".")
  local kind, root = vcs.detect(dir)
  if kind then return vcs.repo(kind, root) end
end

local function repo_for_command()
  local repo = repo_of_buffer(buffer.current())
  if not repo then error("Not in a Git or jj repository", 0) end
  return repo
end

---------------------------------------------------------------------------
-- History view
---------------------------------------------------------------------------

local function commit_text(c)
  local parts = { c.short }
  if #c.refs > 0 then parts[#parts + 1] = "(" .. printable(table.concat(c.refs, ", ")) .. ")" end
  parts[#parts + 1] = printable(c.subject ~= "" and c.subject or "(no description)")
  parts[#parts + 1] = printable(c.author)
  parts[#parts + 1] = printable(c.date)
  return table.concat(parts, "  ")
end

local function history_layout(st)
  local lines = {}
  local function add(line) lines[#lines + 1] = line end
  if #st.commits == 0 then
    if st.error then
      for text in (st.error .. "\n"):gmatch("([^\n]*)\n") do
        add { key = "error:" .. #lines, text = text, face = "error" }
      end
    elseif st.loading then
      add { key = "loading", text = "Loading..." }
    elseif st.stopped then
      add { key = "stopped", text = "(stopped)", face = "shadow" }
    elseif st.done then
      add { key = "empty", text = st.filter ~= "" and "(no commits match)" or "(no commits)", face = "shadow" }
    else
      add { key = "loading", text = "Loading..." }
    end
  else
    for i = 1, #st.commits do
      local c = st.commits[i]
      add { key = "commit:" .. c.id .. ":" .. i, kind = "commit", commit = c, text = commit_text(c) }
    end
    if st.error then
      add { key = "error", text = st.error, face = "error" }
    elseif st.stopped then
      add { key = "stopped", text = "(stopped)", face = "shadow" }
    end
  end
  return lines
end

local function render_history(buf)
  local st = buf.vcs_history
  if not buf.alive then return end
  local lines = history_layout(st)
  local texts, spans, index = {}, {}, {}
  local at = 0
  for i = 1, #lines do
    local line = lines[i]
    texts[i] = line.text
    index[line.key] = i - 1
    if line.face and line.text ~= "" then
      spans[#spans + 1] = { start = at, finish = at + #line.text, face = line.face }
    end
    at = at + #line.text + 1
  end
  local text = table.concat(texts, "\n")
  st.lines = lines
  if text == buf:text() then
    if st.pending_select then
      for i = 1, #lines do
        if lines[i].kind == "commit" and lines[i].commit.id == st.pending_select then
          st.pending_select = nil
          local pos = buf:line_to_byte(i - 1)
          for _, w in ipairs(windows_showing(buf)) do
            w.view:set_point(pos)
            w.view:ensure_visible()
          end
          break
        end
      end
    end
    return
  end
  local saved = {}
  for _, w in ipairs(windows_showing(buf)) do
    saved[#saved + 1] = { view = w.view, pos = w.view:point() }
  end
  local saved_point = math.min(buf.saved_point, buf:len())
  fill(buf, text)
  decor.set(buf, "vcs_history", spans)
  local max = buf:len()
  for _, s in ipairs(saved) do
    s.view:set_point(math.min(s.pos, max))
    s.view:deactivate_mark()
    s.view:ensure_visible()
  end
  buf.saved_point = math.min(saved_point, max)
  if st.pending_select then
    for i = 1, #lines do
      if lines[i].kind == "commit" and lines[i].commit.id == st.pending_select then
        st.pending_select = nil
        local pos = buf:line_to_byte(i - 1)
        for _, w in ipairs(windows_showing(buf)) do
          w.view:set_point(pos)
          w.view:ensure_visible()
        end
        break
      end
    end
  end
end

local function history_header(buf)
  local st = buf.vcs_history
  local head = "History: " .. printable(st.repo.name)
  if st.path then head = head .. "  " .. printable(st.path) end
  if st.filter ~= "" then head = head .. "  filter: " .. printable(st.filter) end
  return head
end

local function load_page(buf)
  local st = buf.vcs_history
  if not buf.alive or st.loading or st.done then return end
  st.loading = true
  st.stopped = false
  st.error = nil
  st.serial = st.serial + 1
  local serial = st.serial
  local job = vcs.job(st.repo)
  st.job = job
  local emitted, last_render, sentinel = 0, 0, false
  local opts = { path = st.path, skip = #st.commits, limit = PAGE + 1, filter = st.filter }
  st.repo.backend.history(job, opts, function(c)
    if not buf.alive or st.serial ~= serial then return end
    if sentinel then return end
    emitted = emitted + 1
    if emitted > PAGE then
      sentinel = true
      st.has_more = true
      return
    end
    st.commits[#st.commits + 1] = c
    if #st.commits - last_render >= FLUSH then
      last_render = #st.commits
      render_history(buf)
    end
  end, function(message, count)
    if not buf.alive or st.serial ~= serial then return end
    st.job = nil
    st.loading = false
    if message then
      st.error = message
      st.done = true
    else
      st.has_more = sentinel or ((count or 0) > PAGE)
      st.done = not st.has_more
    end
    render_history(buf)
    if st.after_load then
      local fn = st.after_load
      st.after_load = nil
      if buf.alive and not st.error then fn(buf) end
    end
  end)
end

local function commit_at_line(line)
  if line and line.kind == "commit" then return line.commit end
end

local function history_line(buf, st, pos)
  local p = pos or view.current():point()
  return st.lines[buf:byte_to_line(p) + 1]
end

local function reload_history(buf, keep)
  local st = buf.vcs_history
  local selected
  if keep then
    local line = history_line(buf, st)
    selected = line and line.kind == "commit" and line.commit.id or nil
  end
  stop_job_state(st)
  st.serial = st.serial + 1
  st.commits = {}
  st.done = false
  st.has_more = false
  st.loading = false
  st.stopped = false
  st.error = nil
  st.pending_select = selected
  st.after_load = nil
  for _, w in ipairs(windows_showing(buf)) do
    w.view:set_point(0)
  end
  render_history(buf)
  load_page(buf)
end

---------------------------------------------------------------------------
-- Commit view
---------------------------------------------------------------------------

local commit_buffers = {}

local function commit_layout(st)
  local lines = {}
  local function add(line) lines[#lines + 1] = line end
  local d = st.detail
  if not d then
    if st.error then
      for text in (st.error .. "\n"):gmatch("([^\n]*)\n") do
        add { key = "error:" .. #lines, text = text, face = "error" }
      end
    elseif st.stopped then
      add { key = "stopped", text = "(stopped)", face = "shadow" }
    else
      add { key = "loading", text = "Loading..." }
    end
    return lines
  end
  add {
    key = "head", text = "commit " .. d.id .. (d.change and ("  change " .. d.change) or ""),
    face = "vcs_section",
  }
  add { key = "author", text = "Author: " .. printable(d.author) }
  add { key = "date", text = "Date: " .. printable(d.author_date) }
  if d.committer_differs then
    add { key = "committer", text = "Committer: " .. printable(d.committer) }
    add { key = "committer-date", text = "Commit date: " .. printable(d.committer_date) }
  end
  if d.root then
    add { key = "parents", text = "Parents: (root)" }
  else
    local short = {}
    for i = 1, #d.parents do short[i] = d.parents[i]:sub(1, 8) end
    add { key = "parents", text = "Parents: " .. table.concat(short, " ") }
  end
  if d.merge then add { key = "merge", text = "Merge: diff is against the first parent" } end
  if d.empty then add { key = "empty", text = "Empty commit" } end
  add { key = "blank-message", text = "" }
  local message = (d.message or ""):gsub("\r\n?", "\n"):gsub("\n+$", "")
  local mline = 0
  for text in (message .. "\n"):gmatch("([^\n]*)\n") do
    mline = mline + 1
    if not (mline == 1 and message == "") then
      add { key = "message:" .. mline, text = text }
    end
  end
  add { key = "blank-files", text = "" }
  add { key = "files-title", text = "Changed files (" .. #d.files .. "):", face = "vcs_section" }
  local shown = math.min(#d.files, MAX_FILES)
  for i = 1, shown do
    local f = d.files[i]
    local name = printable(f.path)
    if f.orig then name = printable(f.orig) .. " -> " .. name end
    local counts = f.binary and "  (binary)" or ("  +" .. tostring(f.added or 0) .. " -" .. tostring(f.removed or 0))
    add {
      key = "file:" .. i, kind = "file", path = f.path,
      text = string.format("  %-11s%s%s", f.word or "changed", name, counts),
    }
  end
  if #d.files > shown then
    add { key = "more-files", text = "  " .. (#d.files - shown) .. " more files", face = "shadow" }
  end
  local remaining = MAX_DIFF_LINES
  local cut = false
  for i = 1, #(d.diffs or {}) do
    if remaining <= 0 then cut = true break end
    local entry = d.diffs[i]
    local name = printable(entry.path or "?")
    if entry.orig then name = printable(entry.orig) .. " -> " .. name end
    add { key = "diff-head:" .. i, kind = "diff-head", path = entry.path, text = "--- " .. name, face = "vcs_section" }
    local parsed = vcs.parse_diff(entry.text or "", remaining)
    for j = 1, #parsed do
      local p = parsed[j]
      add {
        key = "diff:" .. i .. ":" .. j, kind = "diff", path = entry.path, line = p.line,
        text = p.text, face = DIFF_FACES[p.kind], dkind = p.kind,
      }
    end
    remaining = remaining - #parsed
  end
  if cut or d.truncated then
    add { key = "cut", text = "(diff cut after " .. MAX_DIFF_LINES .. " lines)", face = "shadow" }
  end
  return lines
end

local function render_commit(buf)
  local st = buf.vcs_commit_view
  if not buf.alive then return end
  local lines = commit_layout(st)
  local texts, spans = {}, {}
  local at = 0
  for i = 1, #lines do
    local line = lines[i]
    texts[i] = line.text
    if line.face and line.text ~= "" then
      spans[#spans + 1] = { start = at, finish = at + #line.text, face = line.face }
    end
    at = at + #line.text + 1
  end
  local text = table.concat(texts, "\n")
  st.lines = lines
  if text == buf:text() then return end
  local saved = {}
  for _, w in ipairs(windows_showing(buf)) do
    saved[#saved + 1] = { view = w.view, pos = w.view:point() }
  end
  local saved_point = math.min(buf.saved_point, buf:len())
  fill(buf, text)
  decor.set(buf, "vcs_commit", spans)
  local max = buf:len()
  for _, s in ipairs(saved) do
    s.view:set_point(math.min(s.pos, max))
    s.view:deactivate_mark()
    s.view:ensure_visible()
  end
  buf.saved_point = math.min(saved_point, max)
end

local function commit_header(buf)
  local st = buf.vcs_commit_view
  local d = st.detail
  return "Commit " .. ((d and d.short) or st.id or "") .. " - " .. printable(st.repo.name)
end

local function load_commit(buf, id)
  local st = buf.vcs_commit_view
  stop_job_state(st)
  st.serial = st.serial + 1
  local serial = st.serial
  st.id = id
  st.detail = nil
  st.error = nil
  st.stopped = false
  st.loading = true
  st.lines = {}
  for _, w in ipairs(windows_showing(buf)) do w.view:set_point(0) end
  render_commit(buf)
  local job = vcs.job(st.repo)
  st.job = job
  st.repo.backend.commit_detail(job, id, function(detail, message)
    if not buf.alive or st.serial ~= serial then return end
    st.job = nil
    st.loading = false
    if detail then
      st.detail = detail
    else
      st.error = message or "Could not read the commit"
    end
    render_commit(buf)
  end)
end

local function commit_buffer(repo)
  local buf = commit_buffers[repo.root]
  if buf and buf.alive then return buf end
  buf = buffer.new(fresh_name("vcs-commit", repo.name), { special = true, read_only = true })
  buf.vcs_repo = repo
  buf.vcs_commit_view = { repo = repo, serial = 0, lines = {}, loading = false }
  commit_buffers[repo.root] = buf
  modes.set_major(buf, "vcs-commit-mode")
  return buf
end

local function show_commit_in_other(history_buf, st, commit)
  if not commit then return end
  if st.other_shown_id == commit.id then return end
  st.other_shown_id = commit.id
  local target = commit_buffer(st.repo)
  local other
  for _, w in ipairs(window.list()) do
    if not w.deleted and w.view.buf ~= history_buf and w ~= window.current() then
      other = w
      break
    end
  end
  if not other then
    local ok, nw = pcall(window.split, "below", window.current())
    if not ok then ok, nw = pcall(window.split, "right", window.current()) end
    if not ok then return end
    other = nw
  end
  window.set_buffer(other, target)
  load_commit(target, commit.id)
end

---------------------------------------------------------------------------
-- Commands of the history view
---------------------------------------------------------------------------

local function history_command(name, fn, doc)
  commands.define(name, function()
    local buf = buffer.current()
    if not buf.vcs_history then error("Not in a history view", 0) end
    return fn(buf, buf.vcs_history)
  end, doc)
end

local function commit_command(name, fn, doc)
  commands.define(name, function()
    local buf = buffer.current()
    if not buf.vcs_commit_view then error("Not in a commit view", 0) end
    return fn(buf, buf.vcs_commit_view)
  end, doc)
end

local function new_history(repo, path)
  local buf = buffer.new(fresh_name("vcs-history", repo.name), { special = true, read_only = true })
  histories[buf] = true
  buf.vcs_repo = repo
  buf.vcs_history = {
    repo = repo, path = path, filter = "", commits = {}, lines = {},
    loading = false, done = false, has_more = false, serial = 0, show_other = false,
  }
  modes.set_major(buf, "vcs-history-mode")
  render_history(buf)
  return buf
end

local function move_commit(buf, st, step)
  local line = history_line(buf, st)
  local i = (buf:byte_to_line(view.current():point()) + 1) + step
  local found
  while st.lines[i] do
    if st.lines[i].kind == "commit" then found = i break end
    i = i + step
  end
  if found then
    view.current():set_point(buf:line_to_byte(found - 1))
    view.current():ensure_visible()
  elseif step > 0 and st.has_more and not st.loading then
    st.after_load = function(b)
      local v = view.current()
      if v.buf ~= b then return end
      local j = (b:byte_to_line(v:point()) + 1) + 1
      while st.lines[j] do
        if st.lines[j].kind == "commit" then
          v:set_point(b:line_to_byte(j - 1))
          v:ensure_visible()
          return
        end
        j = j + 1
      end
    end
    load_page(buf)
  end
  if line and st.show_other then
    local now = history_line(buf, st)
    if now and now.kind == "commit" then show_commit_in_other(buf, st, now.commit) end
  end
end

commands.define("vcs_history", function()
  local repo = repo_for_command()
  local buf = new_history(repo, nil)
  window.display_buffer(buf, { select = true })
  load_page(buf)
end, "Show the commit history of the current repository")

local function current_file_path(buf, repo)
  local path = buf.path
  if not path then return nil end
  local abs = core.file.realpath(path) or buffer.normalize_path(path)
  local prefix = repo.root == "/" and "/" or repo.root .. "/"
  if abs:sub(1, #prefix) ~= prefix then return nil end
  return abs:sub(#prefix + 1)
end

commands.define("vcs_file_history", function()
  local buf = buffer.current()
  local repo = repo_for_command()
  local path = current_file_path(buf, repo)
  if not path then error("Not a file of the repository", 0) end
  local hbuf = new_history(repo, path)
  window.display_buffer(hbuf, { select = true })
  load_page(hbuf)
end, "Show the commit history of the current file")

history_command("vcs_history_next", function(buf, st) move_commit(buf, st, 1) end,
  "Move to the next commit")
history_command("vcs_history_previous", function(buf, st) move_commit(buf, st, -1) end,
  "Move to the previous commit")

function M.open_commit(repo, id)
  local target = commit_buffer(repo)
  window.display_buffer(target, { select = true })
  load_commit(target, id)
end

history_command("vcs_history_visit_commit", function(buf, st)
  local line = history_line(buf, st)
  local c = commit_at_line(line)
  if not c then error("No commit on this line", 0) end
  M.open_commit(st.repo, c.id)
end, "Open the commit at point")

history_command("vcs_history_refresh", function(buf, st)
  reload_history(buf, true)
end, "Read the history again")

history_command("vcs_history_copy_id", function(buf, st)
  local c = commit_at_line(history_line(buf, st))
  if not c then error("No commit on this line", 0) end
  kill.kill(c.id)
  echo.show("Copied commit " .. c.short)
end, "Copy the commit id at point")

history_command("vcs_history_toggle_other", function(buf, st)
  st.show_other = not st.show_other
  st.other_shown_id = nil
  if st.show_other then
    local c = commit_at_line(history_line(buf, st))
    if c then show_commit_in_other(buf, st, c) end
    echo.show("Showing commits in the other window")
  else
    echo.show("No longer showing commits in the other window")
  end
end, "Show the commit at point in the other window while moving")

history_command("vcs_history_filter", function(buf, st)
  local text = prompt.read("Filter log (message or author)", { initial = st.filter })
  if text == nil then return end
  st.filter = text
  reload_history(buf, false)
end, "Filter the history by text in message or author")

history_command("vcs_history_stop", function(buf, st)
  stop_job_state(st)
  st.loading = false
  st.stopped = true
  render_history(buf)
  if buf.vcs_history then
    keymap.clear_prefix()
    commands.clear_prefix_arg()
    view.current():deactivate_mark()
  end
  echo.show("Quit")
end, "Stop reading the history")

commands.define("vcs_history_quit", function()
  window.quit_window()
end, "Quit the history window")

---------------------------------------------------------------------------
-- Commands of the commit view
---------------------------------------------------------------------------

local function commit_line_at(buf, st, pos)
  local p = pos or view.current():point()
  return st.lines[buf:byte_to_line(p) + 1]
end

commit_command("vcs_commit_visit", function(buf, st)
  local line = commit_line_at(buf, st)
  if not (line and line.kind == "diff" and line.path and line.line
      and (line.dkind == "added" or line.dkind == "removed" or line.dkind == "hunk")) then
    error("No diff line on this line", 0)
  end
  local path = (st.repo.root:gsub("/$", "")) .. "/" .. line.path
  if not core.file.stat(path) then
    error(printable(line.path) .. " does not exist in the working tree", 0)
  end
  local target = files.visit(path)
  if target then
    local v = view.current()
    v:set_point(target:line_to_byte(math.min(line.line, target:line_count()) - 1))
    v:ensure_visible()
  end
end, "Visit the file at the line of the diff line at point")

commit_command("vcs_commit_copy_id", function(buf, st)
  local id = st.detail and st.detail.id or st.id
  if not id then error("No commit id yet", 0) end
  kill.kill(id)
  echo.show("Copied commit " .. id:sub(1, 8))
end, "Copy the commit id")

commit_command("vcs_commit_stop", function(buf, st)
  stop_job_state(st)
  st.loading = false
  st.stopped = true
  render_commit(buf)
  keymap.clear_prefix()
  commands.clear_prefix_arg()
  view.current():deactivate_mark()
  echo.show("Quit")
end, "Stop reading the commit")

commands.define("vcs_commit_quit", function()
  window.quit_window()
end, "Quit the commit window")

---------------------------------------------------------------------------
-- Moving, scrolling and closing
---------------------------------------------------------------------------

local function maybe_more(v)
  local buf = v and v.buf
  local st = buf and buf.vcs_history
  if not (st and buf.alive and st.has_more and not st.loading and not st.done and not st.error) then return end
  if not windows_showing(buf)[1] then return end
  local total = buf:line_count()
  local bottom = v.scroll_line + v:visible_lines()
  local at = buf:byte_to_line(v:point()) + 1
  if bottom >= total - 5 or at >= total - 5 then load_page(buf) end
end

local function stop_if_hidden(buf)
  if not buf or not buf.alive then return end
  if windows_showing(buf)[1] then return end
  local st = buf.vcs_history
  if st then
    stop_job_state(st)
    st.loading = false
  end
  local cs = buf.vcs_commit_view
  if cs then
    stop_job_state(cs)
    cs.loading = false
  end
end

hooks.add("view_scrolled", function(v) maybe_more(v) end)
hooks.add("view_set_point", function(v, pos)
  maybe_more(v)
  local buf = v.buf
  local st = buf and buf.vcs_history
  if st and st.show_other then
    local line = st.lines[buf:byte_to_line(pos) + 1]
    if line and line.kind == "commit" then show_commit_in_other(buf, st, line.commit) end
  end
end)
hooks.add("post_command", function()
  if not next(histories) then return end
  local ok, list = pcall(window.list)
  if not ok then return end
  for _, w in ipairs(list) do
    if not w.deleted then maybe_more(w.view) end
  end
end)
hooks.add("window_buffer_hidden", function(buf) stop_if_hidden(buf) end)
hooks.add("buffer_killed", function(buf)
  histories[buf] = nil
  local st = buf.vcs_history
  if st then stop_job_state(st) end
  local cs = buf.vcs_commit_view
  if cs then stop_job_state(cs) end
  local repo = buf.vcs_repo
  if repo and commit_buffers[repo.root] == buf then commit_buffers[repo.root] = nil end
end)

---------------------------------------------------------------------------
-- Modes and keys
---------------------------------------------------------------------------

M.history_map = keymap.new()
for _, b in ipairs {
  { "n", "vcs_history_next" }, { "p", "vcs_history_previous" },
  { "enter", "vcs_history_visit_commit" }, { "g", "vcs_history_refresh" },
  { "w", "vcs_history_copy_id" }, { "o", "vcs_history_toggle_other" },
  { "f", "vcs_history_filter" }, { "q", "vcs_history_quit" },
  { "C-g", "vcs_history_stop" }, { "escape", "vcs_history_stop" },
} do
  keymap.bind(M.history_map, b[1], b[2])
end

modes.define_major("vcs-history-mode", {
  label = "History",
  keymap = M.history_map,
  init = function(buf) header_line.set(buf, history_header) end,
  doc = "Commit history: n/p move, RET opens the commit, g reads again, w copies the id, f filters, o shows commits in the other window, q quits.",
})

M.commit_map = keymap.new()
for _, b in ipairs {
  { "enter", "vcs_commit_visit" }, { "w", "vcs_commit_copy_id" },
  { "q", "vcs_commit_quit" }, { "C-g", "vcs_commit_stop" }, { "escape", "vcs_commit_stop" },
} do
  keymap.bind(M.commit_map, b[1], b[2])
end

modes.define_major("vcs-commit-mode", {
  label = "Commit",
  keymap = M.commit_map,
  init = function(buf) header_line.set(buf, commit_header) end,
  doc = "Commit: RET visits a diff line, w copies the id, q quits.",
})

return M
