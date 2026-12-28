-- cmd.vcs: the status view of a Git or jj repository, commits, pull and push.
-- Programs and parsing: lua/vcs.lua and lua/vcs/{git,jj}.lua.
--
-- Commands (keys: C-x g in keys.emacs, the others in "vcs-mode")
--   vcs_status           C-x g  status of the repository of the buffer's file or Dired
--                               directory (else of the working directory) in "*vcs: NAME*"
--   vcs_toggle_diff      TAB    unfold or fold the file's diff; on "N more" (also
--                               RET) list more files of the group
--   vcs_visit            RET    visit the file, on a diff line at that line
--   vcs_next_file, vcs_previous_file   n / p
--   vcs_refresh          g
--   vcs_stage, vcs_unstage             s / u   the file at point, the files of the region,
--                                              or on a group title the group (Git)
--   vcs_stage_all, vcs_unstage_all     S / U   (Git)
--   vcs_commit           c      write the message in "*commit: NAME*"
--   vcs_commit_finish, vcs_commit_abort   C-c C-c / C-c C-k there
--   vcs_pull, vcs_push   F / P  in the background, never forced
--   vcs_cancel           k      stop the running action and drop the waiting ones
--   vcs_log              $      what the actions printed, "*vcs-log: NAME*"
--
-- A status view is read again after its actions, after saving a file of the
-- repository and when cub gets the focus; only the last leaves the jj working
-- copy unsnapshotted. Hidden views are read when shown again.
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
local faces = require "faces"
local vars = require "vars"
local header_line = require "header_line"
local vcs = require "vcs"
local patch = require "vcs.patch"

local M = {}

local MAX_DIFF_LINES = 5000
local MAX_LOG_LINES = 2000

faces.define("vcs_section", { fg = 0xdcd2b4, bold = true }, "Group titles in the version control status.")
faces.define("vcs_chosen", { inherit = "diff_added", bold = true, underline = true },
  "Parts chosen for the next jj commit.")

local DIFF_FACES = { added = "diff_added", removed = "diff_removed", hunk = "diff_hunk" }
local WORD_FACES = {
  modified = "vcs_changed",
  typechange = "vcs_changed",
  ["new file"] = "vcs_added",
  copied = "vcs_added",
  untracked = "vcs_added",
  deleted = "vcs_removed",
  renamed = "diff_hunk",
  conflict = "error",
}

local views = {} -- repository root -> status buffer
local logs = {}  -- repository root -> log buffer
local choices = {} -- repository root -> parts chosen for the next jj commit

local function choice_of(repo)
  local c = choices[repo.root]
  if c and c.files and next(c.files) then return c end
end

local function choice_count(repo)
  local c = choice_of(repo)
  if not c then return 0 end
  local n = 0
  for _, cf in pairs(c.files) do
    if cf.whole then
      n = n + 1
    else
      for _ in pairs(cf.lines or {}) do n = n + 1 end
      for raw in pairs(cf.excluded or {}) do
        if cf.lines and cf.lines[raw] then n = n - 1 end
      end
    end
  end
  return n
end

local function update_choice(repo)
  local c = choice_of(repo)
  repo.choice = c
end

local function file_abs(repo, path) return repo.root .. "/" .. path end

local function fingerprint(path)
  local st = core.file.lstat(path)
  if not st then return { type = "absent" } end
  if st.type == "symlink" then
    return { type = "symlink", target = core.file.readlink(path) or "" }
  end
  if st.type == "file" then
    return { type = "file", mode = tostring(st.mode), hash = tostring(core.file.hash(path)) }
  end
  return { type = st.type, mode = tostring(st.mode) }
end

local function same_fingerprint(a, b)
  if not a or not b or a.type ~= b.type then return false end
  if a.type == "absent" then return true end
  if a.type == "symlink" then return a.target == b.target end
  if a.type == "file" then return a.mode == b.mode and a.hash == b.hash end
  return a.mode == b.mode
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

-- Control characters in file names would break the one line per file.
local ESCAPES = { ["\n"] = "\\n", ["\r"] = "\\r", ["\t"] = "\\t" }
local function printable(name)
  return (name:gsub("%c", function(c) return ESCAPES[c] or string.format("\\x%02x", c:byte()) end))
end

local function entry_text_and_spans(e, chosen)
  local word = string.format("%-11s", e.word)
  local spans = {}
  local wface = WORD_FACES[e.word]
  if wface then spans[#spans + 1] = { 2, 2 + #e.word, wface } end
  local parts = { "  ", word }
  local pos = 2 + #word
  local function add_path(p)
    local pr = printable(p)
    if chosen then
      parts[#parts + 1] = pr
      spans[#spans + 1] = { pos, pos + #pr, "vcs_chosen" }
      pos = pos + #pr
      return
    end
    local dir, base = pr:match("^(.+/)([^/]+)$")
    if dir then
      parts[#parts + 1] = dir
      spans[#spans + 1] = { pos, pos + #dir, "shadow" }
      pos = pos + #dir
      parts[#parts + 1] = base
      pos = pos + #base
    else
      parts[#parts + 1] = pr
      pos = pos + #pr
    end
  end
  if e.orig then
    add_path(e.orig)
    parts[#parts + 1] = " -> "
    spans[#spans + 1] = { pos, pos + 4, chosen and "vcs_chosen" or "shadow" }
    pos = pos + 4
  end
  add_path(e.path)
  return table.concat(parts), spans
end

---------------------------------------------------------------------------
-- The status view
---------------------------------------------------------------------------

local function file_key(group, path) return group .. "\0" .. path end

local function layout(s)
  local lines = {}
  local function add(line) lines[#lines + 1] = line end
  local model = s.model
  local choice = s.repo.kind == "jj" and choice_of(s.repo) or nil
  if not model then
    add { key = "loading", text = "Loading..." }
  elseif model.error then
    for text in (model.error .. "\n"):gmatch("([^\n]*)\n") do
      add { key = "error:" .. #lines, text = text, face = "error" }
    end
  else
    for _, group in ipairs(model.groups) do
      if #group.entries > 0 then
        if #lines > 0 then add { key = "blank:" .. group.name, text = "" } end
        local title = group.title
        local count_text = " (" .. #group.entries .. ")"
        local gface = group.name == "conflicts" and "error" or "vcs_section"
        add {
          key = "group:" .. group.name, kind = "group", group = group,
          text = title .. count_text,
          spans = {
            { 0, #title, gface },
            { #title, #title + #count_text, "shadow" },
          },
        }
        local shown = math.min(#group.entries, s.shown[group.name] or vcs.SHOWN)
        for n = 1, shown do
          local e = vcs.entry(group, n)
          local key = file_key(group.name, e.path)
          local cf = choice and choice.files[e.path]
          local file_chosen = cf and (cf.whole or (cf.lines and next(cf.lines) ~= nil))
          local etext, espans = entry_text_and_spans(e, file_chosen)
          add {
            key = key, kind = "file", group = group, entry = e, text = etext,
            spans = espans,
          }
          local diff = s.diffs[key]
          if diff then
            for i = 1, #diff do
              local d = diff[i]
              local chosen = false
              if cf and d.raw then
                if d.kind == "added" or d.kind == "removed" then
                  if cf.whole then
                    chosen = not (cf.excluded and cf.excluded[d.raw])
                  elseif cf.lines then
                    chosen = cf.lines[d.raw] == true
                  end
                elseif d.kind == "hunk" and d.hunk then
                  local total, got = 0, 0
                  for _, hl in ipairs(d.hunk.lines) do
                    if hl.op == "+" or hl.op == "-" then
                      total = total + 1
                      if cf.whole and not (cf.excluded and cf.excluded[hl.raw]) then
                        got = got + 1
                      elseif not cf.whole and cf.lines and cf.lines[hl.raw] then
                        got = got + 1
                      end
                    end
                  end
                  chosen = total > 0 and got == total
                end
              end
              add {
                key = key .. "\0" .. i, file = key, kind = "diff", dkind = d.kind, group = group, entry = e,
                text = d.text, face = chosen and "vcs_chosen" or DIFF_FACES[d.kind],
                line = d.line, raw = d.raw, op = d.op, hunk = d.hunk,
              }
            end
          end
        end
        local more = #group.entries - shown
        if more > 0 then
          add {
            key = "more:" .. group.name .. ":" .. shown, kind = "more", group = group,
            text = "  " .. more .. " more (TAB lists them)", face = "shadow",
          }
        end
      end
    end
    if #lines == 0 then add { key = "clean", text = model.clean, face = "shadow" } end
  end
  return lines
end

-- The line (0-based) of `new` where the cursor on line `at` of `old` belongs: on the same
-- thing, else on the next file of its group that is left, else at the same height.
local function follow(old, new, index, at)
  local was = old[at + 1]
  if was then
    local found = index[was.key] or was.file and index[was.file]
    if found then return found end
    if was.entry then
      for _, step in ipairs { 1, -1 } do
        local i = at + 1 + step
        while old[i] and old[i].group == was.group do
          if old[i].kind == "file" and index[old[i].key] then return index[old[i].key] end
          i = i + step
        end
      end
    end
    if was.key == "loading" then
      for i = 1, #new do
        if new[i].kind == "file" then return i - 1 end
      end
    end
  end
  return math.max(0, math.min(at, #new - 1))
end

local function render(buf)
  local s = buf.vcs
  local lines = layout(s)
  local texts, spans, index = {}, {}, {}
  local at = 0
  for i = 1, #lines do
    local line = lines[i]
    texts[i] = line.text
    index[line.key] = i - 1
    if line.face and line.text ~= "" then
      spans[#spans + 1] = { start = at, finish = at + #line.text, face = line.face }
    end
    if line.spans then
      for j = 1, #line.spans do
        local sp = line.spans[j]
        spans[#spans + 1] = { start = at + sp[1], finish = at + sp[2], face = sp[3] }
      end
    end
    at = at + #line.text + 1
  end
  local text = table.concat(texts, "\n")
  local old = s.lines
  s.lines = lines
  if text == buf:text() then
    decor.set(buf, "vcs", spans)
    return
  end

  local function place(pos)
    local line = buf:byte_to_line(pos)
    return line, pos - buf:line_to_byte(line)
  end
  local cursors = {}
  for _, w in ipairs(windows_showing(buf)) do
    local line, col = place(w.view:point())
    cursors[#cursors + 1] = { view = w.view, line = line, col = col }
  end
  local saved_line, saved_col = place(math.min(buf.saved_point, buf:len()))

  fill(buf, text)
  decor.set(buf, "vcs", spans)

  local function restore(line, col)
    local to = follow(old, lines, index, line)
    local start, finish = buf:line_bounds(to)
    return math.min(start + col, finish)
  end
  buf.saved_point = restore(saved_line, saved_col)
  for _, c in ipairs(cursors) do
    c.view:set_point(restore(c.line, c.col))
    c.view:deactivate_mark()
    c.view:ensure_visible()
  end
end

local function store_diff(s, key, entry, text, message, cut, diffs, patches, hashes)
  if text then
    local parsed = patch.parse(text, MAX_DIFF_LINES, cut)
    diffs[key] = parsed.lines
    patches[key] = parsed
    hashes[key] = {
      path = fingerprint(file_abs(s.repo, entry.path)),
      orig = entry.orig and fingerprint(file_abs(s.repo, entry.orig)) or nil,
    }
  else
    diffs[key] = { { text = message, line = 1 } }
  end
end

-- Reads the diffs of the unfolded files of s.model, then calls done().
local function load_diffs(job, s, done)
  local diffs, patches, hashes, unfolded, pending = {}, {}, {}, {}, 1
  local function one_less()
    pending = pending - 1
    if pending == 0 then
      s.diffs, s.patches, s.workhash, s.unfolded = diffs, patches, hashes, unfolded
      done()
    end
  end
  for _, group in ipairs(s.model.groups or {}) do
    -- Only listed files can have been unfolded.
    local shown = next(s.unfolded) and math.min(#group.entries, s.shown[group.name] or vcs.SHOWN) or 0
    for n = 1, shown do
      local e = vcs.entry(group, n)
      local key = file_key(group.name, e.path)
      if s.unfolded[key] then
        unfolded[key] = true
        pending = pending + 1
        job.repo.backend.diff(job, group.name, e, function(text, message, cut)
          store_diff(s, key, e, text, message, cut, diffs, patches, hashes)
          one_less()
        end)
      end
    end
  end
  one_less()
end

-- Puts the cursor on the file C-x g came from, listing more of its group if need be.
local function select_file(buf, s)
  local path = s.select
  s.select = nil
  local inside = path .. "/"
  local function wanted(p) return p == path or p:sub(1, #inside) == inside end
  for _, group in ipairs(s.model.groups or {}) do
    for n = 1, #group.entries do
      local e = group.entries[n]
      if wanted(type(e) == "string" and e or e.path) then
        if n > (s.shown[group.name] or vcs.SHOWN) then
          s.shown[group.name] = n + vcs.SHOWN - 1
          render(buf)
        end
        local key = file_key(group.name, vcs.entry(group, n).path)
        for i, line in ipairs(s.lines) do
          if line.key == key then
            local pos = buf:line_to_byte(i - 1)
            buf.saved_point = pos
            for _, w in ipairs(windows_showing(buf)) do
              w.view:set_point(pos)
              w.view:ensure_visible()
            end
            return
          end
        end
      end
    end
  end
end

local function move_to_line(buf, index)
  local pos = buf:line_to_byte(index)
  buf.saved_point = pos
  for _, w in ipairs(windows_showing(buf)) do
    w.view:set_point(pos)
    w.view:ensure_visible()
  end
end

local function pending_position(buf, s)
  local p = s.pending
  if not p then return end
  s.pending = nil
  for i, line in ipairs(s.lines) do
    if line.kind == "diff" and line.dkind == "hunk" and line.file == p.file and line.hunk then
      local start = p.side == "new" and line.hunk.new_start or line.hunk.old_start
      if start >= p.start then
        move_to_line(buf, i - 1)
        return
      end
    end
  end
end

local function refresh(buf, snapshot)
  local s = buf.vcs
  if not buf.alive then return end
  s.stale = nil
  s.serial = s.serial + 1
  local serial = s.serial
  vcs.read(s.repo, snapshot, function(model)
    if not buf.alive or serial ~= s.serial then return end
    s.model = model
    local job = vcs.job(s.repo)
    load_diffs(job, s, function()
      if not buf.alive then return end
      s.head = model.head
      render(buf)
      if s.select then select_file(buf, s) end
      if s.pending then pending_position(buf, s) end
    end)
  end)
end

-- Something changed: read a visible view now, a hidden one when it is shown.
local function outdated(buf, snapshot)
  if windows_showing(buf)[1] then
    refresh(buf, snapshot)
  else
    buf.vcs.stale = buf.vcs.stale or snapshot
  end
end

vcs.subscribe(function(repo, snapshot)
  local buf = views[repo.root]
  if buf and buf.vcs.repo == repo then outdated(buf, snapshot) end
end)

local function status_buffer(repo)
  local buf = views[repo.root]
  if buf and buf.vcs.repo == repo then return buf end
  buf = buffer.new(fresh_name("vcs", repo.name), { special = true, read_only = true })
  buf.vcs_repo = repo
  buf.vcs = {
    repo = repo, unfolded = {}, diffs = {}, patches = {}, workhash = {},
    shown = {}, lines = {}, head = repo.root, serial = 0,
  }
  views[repo.root] = buf
  modes.set_major(buf, "vcs-mode")
  render(buf)
  return buf
end

-- The status view of a repository, read anew but not shown (session restore).
function M.status_view(kind, root)
  local buf = status_buffer(vcs.repo(kind, root))
  refresh(buf, true)
  return buf
end

---------------------------------------------------------------------------
-- The log
---------------------------------------------------------------------------

local function log_buffer(repo)
  local buf = logs[repo.root]
  if not buf then
    buf = buffer.new(fresh_name("vcs-log", repo.name), { special = true, read_only = true })
    buf.vcs_repo = repo
    modes.set_major(buf, "vcs-log-mode")
    logs[repo.root] = buf
  end
  return buf
end

local function to_end(buf)
  for _, w in ipairs(windows_showing(buf)) do
    w.view:set_point(buf:len())
    w.view:ensure_visible()
  end
end

local function on_log(repo, argv, r)
  local words = {}
  for i = 1, #argv do words[i] = printable(argv[i]) end
  local out = (r.out .. r.err):gsub("\r\n?", "\n")
  if out ~= "" and out:sub(-1) ~= "\n" then out = out .. "\n" end
  if r.code ~= 0 then out = out .. "[exit status " .. r.code .. "]\n" end
  local buf = log_buffer(repo)
  buffer.with_writable(buf, function()
    local quiet = { undo = false, force = true }
    edit.insert(buf, buf:len(), "$ " .. table.concat(words, " ") .. "\n" .. out, quiet)
    local excess = buf:line_count() - (MAX_LOG_LINES + 1)
    if excess > 0 then edit.delete(buf, 0, buf:line_to_byte(excess), quiet) end
  end)
  to_end(buf)
end

vcs.on_log = on_log
vcs.on_change = modes.update_mode_line

-- Shows the output of a failed action without taking the focus.
local function failed(repo, label, r)
  local first = vcs.reason(r)
  echo.error(label .. " failed" .. (first and ": " .. first or "") .. "  ($ shows the output)")
  local buf = log_buffer(repo)
  if buf:len() > 0 then
    window.display_buffer(buf)
    to_end(buf)
  end
end

local function check_files()
  if vars.get("auto_revert_mode") then require("autorevert").check_all() end
end

---------------------------------------------------------------------------
-- Commands of the status view
---------------------------------------------------------------------------

local function status_command(name, fn, doc)
  commands.define(name, function()
    local buf = buffer.current()
    if not buf.vcs then error("Not in a version control status buffer", 0) end
    return fn(buf, buf.vcs)
  end, doc)
end

local function buffer_dir()
  local buf = buffer.current()
  if buf.vcs_repo then return buf.vcs_repo.root end
  if buf.dired then return buf.dired.dir end
  if buf.path then return buf.path:match("^(.*)/") end
  return buffer.normalize_path(".")
end

-- The file at point of a Dired buffer, relative to the repository.
local function dired_selection(root)
  local buf = buffer.current()
  if not buf.dired then return nil end
  local entry = require("dired").entry_at(buf, view.current():point())
  if not entry then return nil end
  local path = (core.file.realpath(buf.dired.dir) or buf.dired.dir):gsub("/$", "") .. "/" .. entry.name
  local prefix = root:gsub("/$", "") .. "/"
  if path:sub(1, #prefix) == prefix then return path:sub(#prefix + 1) end
end

commands.define("vcs_status", function()
  local dir = buffer_dir()
  local kind, root = vcs.detect(dir)
  if not kind then error("No Git or jj repository at or above " .. dir, 0) end
  local buf = status_buffer(vcs.repo(kind, root))
  buf.vcs.select = dired_selection(root)
  if buffer.current() ~= buf then window.display_buffer(buf, { select = true }) end
  refresh(buf, true)
end, "Show the Git or jj status of the current file's repository")

status_command("vcs_refresh", function(_, s) vcs.invalidate(s.repo, true) end, "Read the repository status again")

local function line_at(buf, s)
  local n = buf:byte_to_line(view.current():point())
  return s.lines[n + 1], n
end

local function file_at(buf, s)
  local line = line_at(buf, s)
  if not (line and line.entry) then error("No file on this line", 0) end
  return line
end

local function show_more(buf, s)
  local line = line_at(buf, s)
  if not (line and line.kind == "more") then return false end
  local name = line.group.name
  s.shown[name] = (s.shown[name] or vcs.SHOWN) + vcs.SHOWN
  render(buf)
  return true
end

status_command("vcs_toggle_diff", function(buf, s)
  if show_more(buf, s) then return end
  local line = file_at(buf, s)
  local key = file_key(line.group.name, line.entry.path)
  if s.unfolded[key] then
    s.unfolded[key], s.diffs[key], s.patches[key], s.workhash[key] = nil, nil, nil, nil
    return render(buf)
  end
  s.unfolded[key] = true
  s.repo.backend.diff(vcs.job(s.repo), line.group.name, line.entry, function(text, message, cut)
    if not (buf.alive and s.unfolded[key]) then return end
    store_diff(s, key, line.entry, text, message, cut, s.diffs, s.patches, s.workhash)
    render(buf)
  end)
end, "Show or hide the diff of the file at point")

status_command("vcs_visit", function(buf, s)
  if show_more(buf, s) then return end
  local line = file_at(buf, s)
  local path = (s.repo.root:gsub("/$", "")) .. "/" .. line.entry.path
  if not core.file.stat(path) then error(printable(line.entry.path) .. " does not exist any more", 0) end
  local target = require("cmd.files").visit(path)
  if target and line.line then
    local v = view.current()
    v:set_point(target:line_to_byte(math.min(line.line, target:line_count()) - 1))
    v:ensure_visible()
  end
end, "Visit the file at point, at the line of a diff line")

local function move_file(buf, s, step)
  local _, n = line_at(buf, s)
  local i = n + 1 + step
  while s.lines[i] do
    if s.lines[i].kind == "file" then
      view.current():set_point(buf:line_to_byte(i - 1))
      view.current():ensure_visible()
      return
    end
    i = i + step
  end
end

status_command("vcs_next_file", function(buf, s) move_file(buf, s, 1) end, "Move to the next file")
status_command("vcs_previous_file", function(buf, s) move_file(buf, s, -1) end, "Move to the previous file")

---------------------------------------------------------------------------
-- Actions
---------------------------------------------------------------------------

-- Queues `run(job, done)`; done(r) reports a failure, else calls ok(r), and reads again.
local function action(repo, label, run, ok)
  return vcs.enqueue(repo, label, function(job)
    run(job, function(r, ...)
      job:done()
      if r.code ~= 0 then
        failed(repo, label, r)
      elseif ok then
        ok(r, ...)
      end
      vcs.invalidate(repo, true)
    end)
  end)
end

local function index_of(repo)
  if not repo.backend.stage then error("jj has no staging area: c commits the changes", 0) end
  return repo.backend
end

-- The files a stage or unstage command is about: { group = name, entry = entry }.
local function chosen(buf, s)
  local v = view.current()
  local from, to = v:selection()
  local found, seen = {}, {}
  local function take(group, e)
    local key = file_key(group.name, e.path)
    if not seen[key] then
      seen[key] = true
      found[#found + 1] = { group = group.name, entry = e }
    end
  end
  if from and to > from then
    for i = buf:byte_to_line(from), buf:byte_to_line(to - 1) do
      local line = s.lines[i + 1]
      if line and line.entry then take(line.group, line.entry) end
    end
  else
    local line = line_at(buf, s)
    if line and line.kind == "group" then
      for i = 1, #line.group.entries do take(line.group, vcs.entry(line.group, i)) end
    elseif line and line.entry then
      take(line.group, line.entry)
    end
  end
  return found
end

local function name_or_count(names)
  return #names == 1 and printable(names[1]) or #names .. " files"
end

-- Git and jj read the disk: offers to save the changed buffers of `paths` (a set), or of all
-- files that are not ignored.
local function offer_save(s, paths)
  local root = s.repo.root:gsub("/$", "") .. "/"
  local found, names = {}, {}
  for _, buf in ipairs(buffer.list()) do
    if buf.alive and buf.path and buf:is_dirty() then
      local path = core.file.realpath(buf.path) or buf.path
      local name = path:sub(1, #root) == root and path:sub(#root + 1)
      if name and (paths and paths[name]
        or not paths and not (s.model and s.model.tree and vcs.ignored(s.model.tree, name))) then
        found[#found + 1], names[#names + 1] = buf, name
      end
    end
  end
  if #found == 0 then return end
  local answer
  local function reply(value)
    return function(state)
      answer = value
      state.accept()
    end
  end
  local yes, no = reply("y"), reply("n")
  prompt.read("Unsaved changes in " .. name_or_count(names) .. ". Save first? (y/n)", {
    exclusive = true, keys = { y = yes, ["S-y"] = yes, n = no, ["S-n"] = no },
  })
  if not answer then error("Cancelled", 0) end
  if answer == "n" then return end
  for i = 1, #found do
    commands.run("save", found[i])
    if found[i]:is_dirty() then error(printable(names[i]) .. " was not saved", 0) end
  end
end

local function has_markers(path)
  local f = io.open(path, "rb")
  if not f then return false end
  local text = "\n" .. (f:read("*a") or "")
  f:close()
  return text:find("\n<<<<<<<", 1, true) ~= nil and text:find("\n>>>>>>>", 1, true) ~= nil
end

local function stage(s, files)
  local backend = index_of(s.repo)
  local paths, set, unresolved = {}, {}, {}
  for _, f in ipairs(files) do
    if f.group ~= "staged" then
      paths[#paths + 1] = f.entry.path
      paths[#paths + 1] = f.entry.orig
      set[f.entry.path] = true
    end
  end
  if #paths == 0 then error("Nothing to stage here", 0) end
  offer_save(s, set)
  for _, f in ipairs(files) do
    if f.group == "conflicts" and has_markers(file_abs(s.repo, f.entry.path)) then
      unresolved[#unresolved + 1] = f.entry.path
    end
  end
  if #unresolved > 0
    and not prompt.yes_no("Conflict markers left in " .. name_or_count(unresolved) .. ". Mark as resolved?") then
    return
  end
  action(s.repo, "git add", function(job, done) backend.stage(job, paths, done) end)
end

local function unstage(s, files)
  local backend = index_of(s.repo)
  local paths = {}
  for _, f in ipairs(files) do
    if f.group == "staged" then
      paths[#paths + 1] = f.entry.path
      paths[#paths + 1] = f.entry.orig
    end
  end
  if #paths == 0 then error("Nothing to unstage here", 0) end
  action(s.repo, "git reset", function(job, done) backend.unstage(job, paths, done) end)
end

---------------------------------------------------------------------------
-- Whole groups: git names the files itself, however many there are
---------------------------------------------------------------------------

-- Is there anything in the groups of `wanted`? -> the conflicting paths, left alone.
local function whole(s, wanted, verb)
  local conflicts, any = {}, false
  for _, group in ipairs(s.model and s.model.groups or {}) do
    if wanted[group.name] and #group.entries > 0 then any = true end
    if group.name == "conflicts" then
      for i = 1, #group.entries do conflicts[i] = vcs.entry(group, i).path end
    end
  end
  if not any then error("Nothing to " .. verb .. " here", 0) end
  return conflicts
end

local function stage_groups(s, wanted)
  local backend = index_of(s.repo)
  local conflicts = whole(s, wanted, "stage")
  offer_save(s)
  action(s.repo, "git add", function(job, done) backend.stage_groups(job, wanted, conflicts, done) end)
end

local function unstage_all(s)
  local backend = index_of(s.repo)
  local conflicts = whole(s, { staged = true }, "unstage")
  action(s.repo, "git reset", function(job, done) backend.unstage_all(job, conflicts, done) end)
end

local function selected_lines(buf, s, from, to)
  local out = {}
  for i = buf:byte_to_line(from), buf:byte_to_line(to - 1) do
    local line = s.lines[i + 1]
    if line then out[#out + 1] = line end
  end
  return out
end

-- A selection or cursor inside one file's diff: the selected display lines, or
-- the diff line at point.
local function diff_target(buf, s)
  local v = view.current()
  local from, to = v:selection()
  if from and to > from then
    local picked = selected_lines(buf, s, from, to)
    local key, group, entry
    for i = 1, #picked do
      local line = picked[i]
      if line.kind ~= "diff" or not line.file then return nil end
      if key and line.file ~= key then return nil end
      key, group, entry = line.file, line.group, line.entry
    end
    if not key then return nil end
    return { kind = "region", file = key, group = group, entry = entry, lines = picked }
  end
  local line = line_at(buf, s)
  if line and line.kind == "diff" and line.file then
    return { kind = "point", file = line.file, group = line.group, entry = line.entry, line = line }
  end
end

local function target_selection(target, parsed)
  local selected, changed = {}, 0
  local function take(d)
    if (d.op == "+" or d.op == "-") and d.raw then
      selected[d.raw] = true
      changed = changed + 1
    end
  end
  if target.kind == "region" then
    if parsed.binary then error("Binary files cannot be staged by parts", 0) end
    if parsed.combined then error("Combined diffs (conflicts) cannot be staged by parts", 0) end
    for i = 1, #target.lines do take(target.lines[i]) end
  else
    if parsed.binary then error("Binary files cannot be staged by parts", 0) end
    if parsed.combined then error("Combined diffs (conflicts) cannot be staged by parts", 0) end
    local line = target.line
    if line.hunk then
      if not line.hunk.complete then
        error("The diff is cut: the hunk is not fully shown", 0)
      end
      for _, hl in ipairs(line.hunk.lines) do
        if hl.op == "+" or hl.op == "-" then
          selected[hl.raw] = true
          changed = changed + 1
        end
      end
    else
      if parsed.truncated then error("The diff is cut: the hunk is not fully shown", 0) end
      error("No hunk at point", 0)
    end
  end
  if changed == 0 then error("No changed lines selected", 0) end
  for _, h in ipairs(parsed.hunks) do
    local any = false
    for _, hl in ipairs(h.lines) do
      if (hl.op == "+" or hl.op == "-") and selected[hl.raw] then any = true break end
    end
    if any and not h.complete then
      error("The diff is cut: the selected hunk is not fully shown", 0)
    end
  end
  return selected
end

local function change_count(parsed, selected)
  local n = 0
  for _, h in ipairs(parsed.hunks) do
    for _, hl in ipairs(h.lines) do
      if (hl.op == "+" or hl.op == "-") and selected[hl.raw] then n = n + 1 end
    end
  end
  return n
end

-- A link's target is not lines of text: it is staged whole.
local function is_link(parsed)
  return (parsed.mode or parsed.new_mode or parsed.deleted_mode) == "120000"
end

-- Whether s and u on a line of the diff mean the whole file.
local function means_file(target, parsed)
  if not parsed then return target.kind == "point" end
  return is_link(parsed) or target.kind == "point" and not parsed.binary and not parsed.combined
    and not parsed.truncated and #parsed.hunks == 0
end

local function patch_header(parsed, selected, direction, entry)
  if direction == "stage" then
    if entry.word == "new file" then return "new" end -- git add -N
    if entry.word == "deleted" then
      local all, any = true, false
      for _, h in ipairs(parsed.hunks) do
        for _, hl in ipairs(h.lines) do
          if hl.op == "+" then all = false end
          if hl.op == "-" then
            any = true
            if not selected[hl.raw] then all = false end
          end
        end
      end
      if any and all then return "deleted" end
    end
    return "plain"
  end
  if entry.word == "deleted" then return "deleted" end
  if entry.word == "new file" then
    local all, any = true, false
    for _, h in ipairs(parsed.hunks) do
      for _, hl in ipairs(h.lines) do
        if hl.op == "-" then all = false end
        if hl.op == "+" then
          any = true
          if not selected[hl.raw] then all = false end
        end
      end
    end
    if any and all then return "new" end
  end
  return "plain"
end

local function first_selected_hunk(parsed, selected)
  for _, h in ipairs(parsed.hunks) do
    for _, hl in ipairs(h.lines) do
      if (hl.op == "+" or hl.op == "-") and selected[hl.raw] then return h end
    end
  end
end

local function git_patch_action(buf, s, target, direction)
  local group = target.group
  if group.name == "conflicts" then error("Resolve the conflicts first", 0) end
  if direction == "stage" then
    if group.name == "staged" then error("Nothing to stage here", 0) end
    if group.name == "untracked" then
      error("A part of an untracked file cannot be staged; press s on its file line", 0)
    end
    if group.name ~= "unstaged" then error("Nothing to stage here", 0) end
  else
    if group.name ~= "staged" then error("Nothing to unstage here", 0) end
  end
  local parsed = s.patches[target.file]
  if not parsed then error("The diff is not available", 0) end
  if parsed.binary then error("Binary files cannot be staged by parts", 0) end
  if parsed.combined then error("Combined diffs (conflicts) cannot be staged by parts", 0) end
  if parsed.mode == "160000" then error("Submodules cannot be staged by parts", 0) end
  local selected = target_selection(target, parsed)
  local header = patch_header(parsed, selected, direction, target.entry)
  local mode = (header == "new" and parsed.new_mode) or (header == "deleted" and parsed.deleted_mode)
    or nil
  local text, problem = patch.build(parsed, selected, direction,
    { path = target.entry.path, header = header, mode = mode })
  if not text then error(problem, 0) end

  local repo, entry, key = s.repo, target.entry, target.file
  local stored = s.workhash[key]
  if not stored then error("The diff is not available", 0) end
  local h = first_selected_hunk(parsed, selected)
  local pending = {
    file = key, side = direction == "stage" and "new" or "old",
    start = direction == "stage" and h.new_start or h.old_start,
  }
  local reverse = direction == "unstage"
  local function worktree_same()
    if not same_fingerprint(fingerprint(file_abs(repo, entry.path)), stored.path) then return false end
    if entry.orig and not same_fingerprint(fingerprint(file_abs(repo, entry.orig)), stored.orig) then
      return false
    end
    return true
  end
  vcs.enqueue(repo, "git apply", function(job)
    local function finish()
      job:done()
      vcs.invalidate(repo, true)
    end
    if not worktree_same() then
      echo.error("The file changed since the diff was shown; nothing was staged")
      return finish()
    end
    repo.backend.check_diff(job, group.name, entry, parsed, function(ok, message)
      if not ok then
        echo.error(message)
        return finish()
      end
      repo.backend.apply_patch(job, text, reverse, function(r)
        if r.code ~= 0 then
          failed(repo, "git apply", r)
        else
          s.pending = pending
        end
        finish()
      end)
    end)
  end)
end

local function jj_file_kind(s, key, entry)
  local h = s.workhash[key]
  return h and h.path or fingerprint(file_abs(s.repo, entry.path))
end

local function jj_ops(buf, s)
  local target = diff_target(buf, s)
  for _, f in ipairs(target and { { group = target.group.name } } or chosen(buf, s)) do
    if f.group == "refused" then error("Left out by jj: larger than snapshot.max-new-file-size", 0) end
  end
  if target then
    local parsed = s.patches[target.file]
    local shown = jj_file_kind(s, target.file, target.entry)
    if target.kind == "region" then
      if shown.type == "dir" or shown.type == "other" then
        error("Submodules and directories cannot be chosen by parts", 0)
      end
      if shown.type ~= "file" then error("Only regular files can be chosen by parts", 0) end
      if target.entry.orig then error("Renamed files can only be chosen whole", 0) end
      if not parsed then error("The diff is not available", 0) end
      if parsed.binary then error("Binary files can only be chosen whole", 0) end
      if parsed.combined then error("Combined diffs cannot be chosen by parts", 0) end
      local raws, set = {}, {}
      for _, d in ipairs(target.lines) do
        if (d.op == "+" or d.op == "-") and d.raw then
          raws[#raws + 1] = d.raw
          set[d.raw] = true
        end
      end
      if #raws == 0 then error("No changed lines selected", 0) end
      for _, h in ipairs(parsed.hunks) do
        local any = false
        for _, hl in ipairs(h.lines) do
          if (hl.op == "+" or hl.op == "-") and set[hl.raw] then any = true break end
        end
        if any and not h.complete then
          error("The diff is cut: the selected hunk is not fully shown", 0)
        end
      end
      return { { entry = target.entry, file = target.file, parsed = parsed, raws = raws } }
    end
    local line = target.line
    if parsed and not parsed.binary and not parsed.combined and line.hunk then
      if shown.type == "dir" or shown.type == "other" then
        error("Submodules and directories cannot be chosen by parts", 0)
      end
      if shown.type ~= "file" then error("Only regular files can be chosen by parts", 0) end
      if target.entry.orig then error("Renamed files can only be chosen whole", 0) end
      if not line.hunk.complete then
        error("The diff is cut: the hunk is not fully shown", 0)
      end
      local raws = {}
      for _, hl in ipairs(line.hunk.lines) do
        if hl.op == "+" or hl.op == "-" then raws[#raws + 1] = hl.raw end
      end
      if #raws == 0 then error("No changed lines in this hunk", 0) end
      return { { entry = target.entry, file = target.file, parsed = parsed, raws = raws } }
    end
    if shown.type == "dir" or shown.type == "other" then
      error("Submodules and directories cannot be chosen here", 0)
    end
    return { { entry = target.entry, file = target.file, whole = true } }
  end
  local files = chosen(buf, s)
  if #files == 0 then error("No file on this line", 0) end
  local ops = {}
  for i = 1, #files do
    if files[i].group == "conflicts" then error("Resolve the conflicts first", 0) end
    local fp = fingerprint(file_abs(s.repo, files[i].entry.path))
    if fp.type == "dir" or fp.type == "other" then
      error("Submodules and directories cannot be chosen here", 0)
    end
    ops[#ops + 1] = { entry = files[i].entry, whole = true }
  end
  return ops
end

local function jj_toggle(buf, s, mark)
  local ops = jj_ops(buf, s)
  local repo = s.repo
  local c = choices[repo.root]
  if mark then
    if c and c.files and next(c.files) and c.state ~= s.model.state then
      error("The working copy changed since the choice was made; clear the choice first", 0)
    end
    if not (c and c.files and next(c.files)) then
      c = { state = s.model.state, files = {} }
      choices[repo.root] = c
    end
    for i = 1, #ops do
      local op = ops[i]
      local cf = c.files[op.entry.path]
      if not cf then
        cf = { whole = false, lines = {}, excluded = {} }
        c.files[op.entry.path] = cf
      end
      if op.whole then
        cf.whole, cf.lines, cf.excluded, cf.parsed = true, {}, {}, nil
        cf.shown = fingerprint(file_abs(repo, op.entry.path))
        cf.orig = op.entry.orig
        cf.orig_shown = op.entry.orig
          and fingerprint(file_abs(repo, op.entry.orig)) or nil
      else
        if not cf.shown then
          cf.shown = (s.workhash[op.file] and s.workhash[op.file].path)
            or fingerprint(file_abs(repo, op.entry.path))
        end
        if cf.whole then
          cf.parsed = op.parsed
          cf.excluded = cf.excluded or {}
          for j = 1, #op.raws do cf.excluded[op.raws[j]] = nil end
        else
          cf.parsed = op.parsed
          cf.lines = cf.lines or {}
          for j = 1, #op.raws do cf.lines[op.raws[j]] = true end
        end
      end
    end
  else
    if not (c and c.files and next(c.files)) then error("Nothing chosen here", 0) end
    local touched = false
    for i = 1, #ops do
      local op = ops[i]
      local cf = c.files[op.entry.path]
      if cf then
        if op.whole then
          c.files[op.entry.path] = nil
          touched = true
        elseif cf.whole then
          cf.parsed = op.parsed
          cf.excluded = cf.excluded or {}
          for j = 1, #op.raws do cf.excluded[op.raws[j]] = true end
          touched = true
          if cf.parsed and not cf.parsed.truncated and not cf.parsed.combined and not cf.parsed.binary then
            local all, any = patch.changed_lines(cf.parsed), false
            for j = 1, #all do
              if not cf.excluded[all[j]] then any = true break end
            end
            if not any then c.files[op.entry.path] = nil end
          end
        else
          if cf.lines then
            for j = 1, #op.raws do cf.lines[op.raws[j]] = nil end
          end
          if not next(cf.lines or {}) then c.files[op.entry.path] = nil end
          touched = true
        end
      end
    end
    if not touched then error("Nothing chosen here", 0) end
    if not next(c.files) then choices[repo.root] = nil end
  end
  update_choice(repo)
  render(buf)
  header_line.refresh(buf)
end

-- The title of a group on the cursor line (conflicts are resolved file by file).
local function title_at(buf, s)
  local from = view.current():selection()
  if from then return nil end
  local line = line_at(buf, s)
  return line and line.kind == "group" and line.group.name ~= "conflicts" and line.group.name or nil
end

status_command("vcs_stage", function(buf, s)
  if s.repo.kind == "jj" then
    jj_toggle(buf, s, true)
    view.current():deactivate_mark()
    return
  end
  index_of(s.repo)
  local target = diff_target(buf, s)
  if target and not means_file(target, s.patches[target.file]) then
    git_patch_action(buf, s, target, "stage")
    view.current():deactivate_mark()
    return
  end
  local group = title_at(buf, s)
  if group == "staged" then error("Nothing to stage here", 0) end
  if group then stage_groups(s, { [group] = true }) else stage(s, chosen(buf, s)) end
  view.current():deactivate_mark()
end, "Stage the file at point, the files of the region, the group or the hunk/lines of a diff")

status_command("vcs_unstage", function(buf, s)
  if s.repo.kind == "jj" then
    jj_toggle(buf, s, false)
    view.current():deactivate_mark()
    return
  end
  index_of(s.repo)
  local target = diff_target(buf, s)
  if target and not means_file(target, s.patches[target.file]) then
    git_patch_action(buf, s, target, "unstage")
    view.current():deactivate_mark()
    return
  end
  local group = title_at(buf, s)
  if group and group ~= "staged" then error("Nothing to unstage here", 0) end
  if group then unstage_all(s) else unstage(s, chosen(buf, s)) end
  view.current():deactivate_mark()
end, "Unstage the file at point, the files of the region, the group or the hunk/lines of a diff")

status_command("vcs_stage_all", function(_, s)
  stage_groups(s, { unstaged = true, untracked = true })
end, "Stage every changed and untracked file")

status_command("vcs_unstage_all", function(_, s) unstage_all(s) end, "Unstage every staged file")

status_command("vcs_pull", function(_, s)
  local repo = s.repo
  local git = repo.kind == "git"
  action(repo, git and "git pull" or "jj git fetch", function(job, done) repo.backend.pull(job, done) end,
    function()
      echo.show(git and "Pulled" or "Fetched")
      check_files()
    end)
end, "Pull (Git, fast-forward only) or fetch (jj)")

status_command("vcs_push", function(_, s)
  local repo = s.repo
  local label = repo.kind == "git" and "git push" or "jj git push"
  local function pushed(job, r, note)
    job:done()
    if r.code ~= 0 then
      failed(repo, label, r)
    elseif note then
      echo.error("Pushed " .. r.pushed .. ". " .. note)
    else
      echo.show("Pushed " .. r.pushed)
    end
    vcs.invalidate(repo, true)
  end
  vcs.enqueue(repo, label, function(job)
    repo.backend.push(job, function(r, message, question)
      if r then return pushed(job, r, message) end
      job:done()
      if not question then
        echo.error(message)
        return vcs.invalidate(repo, true)
      end
      commands.run(function()
        if not prompt.yes_no(question.text) then return end
        vcs.enqueue(repo, label, function(next_job)
          question.run(next_job, function(result) pushed(next_job, result) end)
        end)
      end)
    end)
  end)
end, "Push to the upstream (Git) or push tracked bookmarks (jj)")

status_command("vcs_cancel", function(_, s)
  local label = vcs.cancel(s.repo)
  if not label then
    echo.show("Nothing to cancel")
    return
  end
  echo.show(label .. " cancelled")
  vcs.invalidate(s.repo, false)
end, "Stop the running pull, push or commit and drop the waiting actions")

commands.define("vcs_log", function()
  local repo = buffer.current().vcs_repo
  if not repo then error("Not in a version control buffer", 0) end
  local buf = log_buffer(repo)
  window.display_buffer(buf, { select = true })
  to_end(buf)
end, "Show what the version control actions printed")

---------------------------------------------------------------------------
-- Commit messages
---------------------------------------------------------------------------

local commits = {} -- repository root -> the message being written

-- Removes the message and its summary; `restore`: brings the windows back.
local function close_commit(c, restore)
  if c.closed then return end
  c.closed = true
  commits[c.repo.root] = nil
  local layout_before = restore and window.prune(c.windows)
  if layout_before then
    window.restore(layout_before)
    window.current().quit_restore = c.quit_restore
  else
    for _, w in ipairs(windows_showing(c.summary)) do
      if w.parent then window.delete(w) end
    end
  end
  if c.msg.alive then buffer.kill(c.msg) end
  if c.summary.alive then buffer.kill(c.summary) end
end

local function summary_text(info)
  local lines = { info.all and "To be committed (every change to a tracked file):" or "To be committed:" }
  for i = 1, #info.files do lines[i + 1] = printable(info.files[i]) end
  if info.count > #info.files then lines[#lines + 1] = "  " .. info.count - #info.files .. " more" end
  if info.note then lines[#lines + 1] = "\n" .. printable(info.note) end
  return table.concat(lines, "\n")
end

local function open_commit(repo, info)
  if commits[repo.root] then
    window.display_buffer(commits[repo.root].msg, { select = true })
    return
  end
  if info.question and not prompt.yes_no(info.question) then return end
  local msg = buffer.new(fresh_name("commit", repo.name), { special = false })
  local summary = buffer.new(fresh_name("commit summary", repo.name), { special = true, read_only = true })
  local c = {
    repo = repo, info = info, initial = info.initial, msg = msg, summary = summary,
    windows = window.snapshot(), quit_restore = window.current().quit_restore,
  }
  commits[repo.root] = c
  msg.vcs_repo, msg.vcs_commit, summary.vcs_repo = repo, c, repo
  msg._visual_line_explicit = true -- prose is not wrapped
  modes.set_major(msg, "commit-message-mode")
  header_line.set(msg, "Commit message: C-c C-c commits, C-c C-k gives up")
  fill(msg, info.initial)
  fill(summary, summary_text(info))

  local win = window.current()
  window.set_buffer(win, msg)
  view.current():set_point(0)
  local ok, other = pcall(window.split, "below", win)
  if not ok then ok, other = pcall(window.split, "right", win) end
  if ok then window.set_buffer(other, summary) end
end

status_command("vcs_commit", function(_, s)
  local repo = s.repo
  if commits[repo.root] then return open_commit(repo) end
  repo.choice = choice_of(repo)
  -- With an index or chosen parts, what is committed was picked before.
  local picked = repo.choice ~= nil
  for _, group in ipairs(s.model and s.model.groups or {}) do
    if group.name == "staged" and #group.entries > 0 then picked = true end
  end
  if not picked then offer_save(s) end
  vcs.enqueue(repo, nil, function(job)
    repo.backend.commit_info(job, function(info, message)
      job:done()
      if not info then
        echo.error(message)
        return vcs.invalidate(repo, true)
      end
      commands.run(open_commit, repo, info)
    end)
  end)
end, "Write a commit message and commit (Git: what is staged)")

local function commit_of_buffer()
  local c = buffer.current().vcs_commit
  if not c then error("Not writing a commit message", 0) end
  return c
end

-- What would be committed is no longer what the summary shows: show what it is now.
-- A description @ got meanwhile (or another change that @ moved to) is taken into the
-- message, so that committing cannot lose it.
local function recheck(c, info)
  local before = c.info
  c.info = info
  if c.summary.alive then fill(c.summary, summary_text(info)) end
  local theirs = info.description
  -- (It is this message when a commit was cancelled between describing @ and leaving it.)
  if theirs and theirs ~= "" and (info.change ~= before.change or theirs ~= before.description)
    and theirs:gsub("%s+$", "") ~= c.msg:text():gsub("%s+$", "") then
    edit.insert(c.msg, c.msg:len(), "\n" .. theirs)
    echo.error("Not committed: @ has another description now, added to the message. C-c C-c again commits")
  else
    echo.error("Not committed: what would be committed has changed. Check the summary, then C-c C-c")
  end
end

commands.define("vcs_commit_finish", function()
  local c = commit_of_buffer()
  local msg, repo = c.msg, c.repo
  if c.committing then error("Already committing", 0) end
  local message = msg:text()
  if not message:find("%S") then error("Empty commit message", 0) end
  if message:sub(-1) ~= "\n" then message = message .. "\n" end
  local label = repo.kind .. " commit"
  local function writable()
    c.committing = false
    msg.read_only = false
    modes.update_mode_line()
  end
  c.committing, msg.read_only = true, true
  repo.choice = choice_of(repo)
  local job = action(repo, label, function(job, done)
    repo.backend.commit_info(job, function(info, problem)
      if info and info.state == c.info.state then
        return repo.backend.commit(job, message, info, function(r)
          writable()
          done(r)
        end)
      end
      writable()
      job:done()
      if info then recheck(c, info) else echo.error("Not committed: " .. problem) end
      vcs.invalidate(repo, true)
    end)
  end, function(r)
    if repo.kind == "jj" then
      choices[repo.root] = nil
      repo.choice = nil
    end
    close_commit(c, buffer.current() == msg)
    -- jj says it on stderr, after its warnings.
    echo.show(r.out:match("[^\n]+") or r.err:match("Working copy[^\n]*") or r.err:match("[^\n]+") or "Committed")
    check_files()
  end)
  job.on_cancel = writable
end, "Commit with this message")

commands.define("vcs_commit_abort", function()
  local c = commit_of_buffer()
  if c.committing then error("Committing: k in the status view cancels", 0) end
  if c.msg:text() ~= c.initial and not prompt.yes_no("Discard the commit message?") then return end
  close_commit(c, true)
end, "Give up writing the commit message")

---------------------------------------------------------------------------
-- Modes, keys and hooks
---------------------------------------------------------------------------

M.map = keymap.new()
for _, b in ipairs {
  { "tab", "vcs_toggle_diff" }, { "enter", "vcs_visit" },
  { "n", "vcs_next_file" }, { "p", "vcs_previous_file" },
  { "g", "vcs_refresh" }, { "q", "quit_window" },
  { "s", "vcs_stage" }, { "u", "vcs_unstage" },
  { "S-s", "vcs_stage_all" }, { "S-u", "vcs_unstage_all" },
  { "c", "vcs_commit" }, { "S-f", "vcs_pull" }, { "S-p", "vcs_push" },
  { "k", "vcs_cancel" }, { "$", "vcs_log" },
  { "l", "vcs_history" }, { "b", "vcs_switch" },
} do
  keymap.bind(M.map, b[1], b[2])
end

modes.define_major("vcs-mode", {
  label = "VCS",
  keymap = M.map,
  init = function(buf)
    header_line.set(buf, function(b)
      local text = "[" .. b.vcs.repo.kind .. "] " .. printable(b.vcs.head)
      local n = choice_count(b.vcs.repo)
      if n > 0 then text = text .. "  " .. n .. " chosen" end
      return text
    end)
  end,
  doc = "Git or jj status: TAB shows a diff, RET visits, s/u stage, c commits, F pulls, P pushes, g reads again, q quits.",
})

local log_map = keymap.new()
keymap.bind(log_map, "q", "quit_window")
modes.define_major("vcs-log-mode", { label = "VCS Log", keymap = log_map, doc = "Output of version control actions." })

local commit_map = keymap.new()
keymap.bind(commit_map, "C-c C-c", "vcs_commit_finish")
keymap.bind(commit_map, "C-c C-k", "vcs_commit_abort")
modes.define_major("commit-message-mode", {
  label = "Commit",
  keymap = commit_map,
  indent_open = {},
  indent_close = {},
  doc = "A commit message. C-c C-c commits, C-c C-k gives up.",
})

modes.define_segment("vcs", "right", 70, function(v)
  local repo = v.buf.vcs_repo
  local word = repo and vcs.word(repo)
  return word and word .. "..." or nil
end)

hooks.add("view_buffer_changed", function(_, buf)
  local s = buf and buf.vcs
  if s and s.stale ~= nil then refresh(buf, s.stale) end
end)

hooks.add("buffer_killed", function(buf)
  local repo = buf.vcs_repo
  if not repo then return end
  if views[repo.root] == buf then views[repo.root] = nil end
  if logs[repo.root] == buf then logs[repo.root] = nil end
  if buf.vcs_commit then close_commit(buf.vcs_commit, false) end
end)

return M
