-- cmd.vcs_blame: a blame column per line of the current file, shown as inline text
-- before each line (so the buffer and its undo are untouched).
--
-- Git blames the buffer's current contents (`git blame --porcelain --incremental
-- --contents -`); jj annotates the parent of the working copy (`jj file annotate` with
-- a template) and maps the lines that differ from the parent to uncommitted. Results
-- are shown as chunks arrive. An edit ends blame with a message.
--
-- Commands (keys: C-x v in keys.emacs; RET in blame-mode)
--   vcs_blame                    toggle the blame column of the current buffer
--   vcs_blame_message            show the whole commit message of the line at point
--   vcs_blame_open_commit        RET: open the commit of the line at point
--   vcs_blame_before_commit      blame again as of before that commit
--   vcs_blame_back               go back to the previous blame revision
--
-- Faces: vcs_blame_recent, vcs_blame_mid, vcs_blame_old, vcs_blame_uncommitted.
local core = require "core"
local vcs = require "vcs"
local faces = require "faces"
local hooks = require "hooks"
local echo = require "echo"
local buffer = require "buffer"
local window = require "window"
local view = require "view"
local inline = require "inline"
local modes = require "modes"
local keymap = require "keymap"
local commands = require "commands"
local popup = require "popup"

local M = {}

faces.define("vcs_blame_recent", { fg = 0x98c379 }, "Blame: a line changed within the last month.")
faces.define("vcs_blame_mid", { fg = 0xe6b450 }, "Blame: a line changed within the last year.")
faces.define("vcs_blame_old", { fg = 0x61afef }, "Blame: an older line.")
faces.define("vcs_blame_uncommitted", { fg = 0xe67878 }, "Blame: a line that is not committed.")

local ID_W, AUTHOR_W, DATE_W = 13, 10, 10
local COL_W = ID_W + 1 + AUTHOR_W + 1 + DATE_W + 2

local states = setmetatable({}, { __mode = "k" })
local any_blame = false
local pushed = setmetatable({}, { __mode = "k" }) -- view -> { buf_id, lo, hi, gen }

local function views_of(buf)
  local out = {}
  for _, w in ipairs(window.all()) do
    if not w.deleted and w.view.buf == buf then out[#out + 1] = w.view end
  end
  return out
end

local function bump(st)
  st.gen = (st.gen or 0) + 1
end

local function pad(text, cols)
  local w = core.text.width(text)
  if w >= cols then return text end
  return text .. string.rep(" ", cols - w)
end

local function clip(text, cols)
  if core.text.width(text) <= cols then return text end
  local n = core.text.fit(text, cols - 1)
  return text:sub(1, n) .. "…"
end

local function column(meta, now)
  if not meta then return string.rep(" ", COL_W) end
  local id = meta.uncommitted and "not committed" or (meta.id or ""):sub(1, 8)
  local author = meta.uncommitted and "" or clip(meta.author or "", AUTHOR_W)
  local date = ""
  if not meta.uncommitted and meta.time then date = os.date("!%Y-%m-%d", meta.time) end
  return pad(clip(id, ID_W), ID_W) .. " " .. pad(author, AUTHOR_W) .. " "
    .. pad(date, DATE_W) .. "  "
end

local function face_of(meta, now)
  if not meta then return "shadow" end
  if meta.uncommitted then return "vcs_blame_uncommitted" end
  if not meta.time then return "vcs_blame_old" end
  local age = now - meta.time
  if age <= 30 * 86400 then return "vcs_blame_recent" end
  if age <= 365 * 86400 then return "vcs_blame_mid" end
  return "vcs_blame_old"
end

local function update_view(v)
  local buf = v.buf
  local st = states[buf]
  local last = pushed[v]
  if not st or not st.active then
    if last then
      inline.clear(v, "vcs_blame")
      pushed[v] = nil
    end
    return
  end
  local vr
  local ok, res = pcall(core.ui.visible_range, v.id)
  if ok then vr = res end
  local first_line, last_line
  if vr and vr.row_count > 0 then
    first_line, last_line = vr.first_line, vr.last_line
  else
    first_line = v.scroll_line or 0
    last_line = math.min(buf:line_count() - 1, first_line + (v:visible_lines() or 0))
  end
  local page = v:visible_lines() or 0
  local lo = math.max(0, first_line - page)
  local hi = math.min(buf:line_count() - 1, last_line + page)
  if last and last.buf_id == buf.id and last.lo == lo and last.hi == hi and last.gen == st.gen then
    return
  end
  local now = os.time()
  local items = {}
  local blank = string.rep(" ", COL_W)
  local prev, prev_line
  for line = lo, hi do
    local pos = buf:line_to_byte(line)
    if pos < buf:len() or (line == 0 and buf:len() == 0) then
      local meta = st.lines[line]
      local text, face
      if meta and prev and prev_line == line - 1 and meta == prev then
        text, face = blank, "shadow"
      else
        text, face = column(meta, now), face_of(meta, now)
      end
      items[#items + 1] = { pos = pos, text = text, face = face, kind = "at" }
      prev, prev_line = meta, line
    end
  end
  inline.set(v, "vcs_blame", items)
  pushed[v] = { buf_id = buf.id, lo = lo, hi = hi, gen = st.gen }
end

local function before_sync(v)
  update_view(v)
end

local sync_hooked = false
local function hook_sync(on)
  if on == sync_hooked then return end
  sync_hooked = on
  if on then hooks.add("view_before_sync", before_sync)
  else hooks.remove("view_before_sync", before_sync) end
end

local function relative_to(root, path)
  local prefix = root == "/" and "/" or root .. "/"
  if path:sub(1, #prefix) == prefix then return path:sub(#prefix + 1) end
end

local function repo_for(buf)
  if not buf.path or not buf.alive then return nil end
  local real = core.file.realpath(buf.path) or buf.path
  local dir = real:match("^(.*)/") or "/"
  local kind, root = vcs.detect(dir)
  if kind then
    local rel = relative_to(root, real) or relative_to(root, buf.path)
    if rel and rel ~= "" then return vcs.repo(kind, root), rel end
  end
  local normalized = buffer.normalize_path(buf.path)
  local ndir = normalized:match("^(.*)/") or "/"
  kind, root = vcs.detect(ndir)
  if kind then
    local rel = relative_to(root, normalized)
    if rel and rel ~= "" then return vcs.repo(kind, root), rel end
  end
end

local function end_blame(buf, message)
  local st = states[buf]
  if not st then return end
  states[buf] = nil
  if st.job then st.job:kill(); st.job = nil end
  if st.aux_job then st.aux_job:kill(); st.aux_job = nil end
  if modes.is_minor_enabled(buf, "vcs-blame-mode") then modes.disable_minor(buf, "vcs-blame-mode") end
  for _, v in ipairs(views_of(buf)) do
    inline.clear(v, "vcs_blame")
    pushed[v] = nil
  end
  local left = false
  for _ in pairs(states) do left = true break end
  if not left then any_blame = false; hook_sync(false) end
  if message then echo.show(message) end
end

local function run_blame(buf, st)
  if st.job then st.job:kill(); st.job = nil end
  st.lines = {}
  bump(st)
  local job = vcs.job(st.repo)
  st.job = job
  local content = buf:text()
  if core.buf.crlf(buf.id) then content = content:gsub("\n", "\r\n") end
  local dirty = false
  local function flush()
    if dirty then
      dirty = false
      if states[buf] == st and st.job == job then bump(st) end
    end
  end
  st.repo.backend.blame(job, st.path, content, st.rev, {
    commit = function(meta) end,
    group = function(first, count, meta)
      if states[buf] ~= st or st.job ~= job then return end
      local n = buf:line_count()
      for line = first, first + count - 1 do
        if line >= 0 and line < n then st.lines[line] = meta end
      end
      dirty = true
    end,
    flush = flush,
    done = function(ok, message)
      if states[buf] ~= st or st.job ~= job then return end
      st.job = nil
      if not ok then
        end_blame(buf, nil)
        echo.error(message or "Blame failed")
        return
      end
      flush()
      bump(st)
    end,
  })
end

local function start_blame(buf)
  if buf.binary then error("Cannot blame a binary file", 0) end
  local repo, path = repo_for(buf)
  if not repo then error("No Git or jj repository for this buffer", 0) end
  local st = {
    repo = repo, path = path, active = true, lines = {}, gen = 0,
    rev = nil, stack = {}, job = nil, aux_job = nil,
  }
  states[buf] = st
  any_blame = true
  hook_sync(true)
  bump(st)
  modes.enable_minor(buf, "vcs-blame-mode")
  run_blame(buf, st)
end

local function meta_at_point(buf)
  local st = states[buf]
  if not st or not st.active then error("Blame is not shown in this buffer", 0) end
  local line = buf:byte_to_line(view.current():point())
  local meta = st.lines[line]
  if not meta then error("No blame for this line", 0) end
  return st, meta
end

function M.state(buf) return states[buf] end

-- One small function for opening a commit from blame; until the commit view is
-- merged it shows the id in the echo area.
function M.open_commit(repo, id, meta)
  echo.show(id)
end

commands.define("vcs_blame", function()
  local buf = buffer.current()
  if states[buf] then
    end_blame(buf, "Blame off")
  else
    start_blame(buf)
    echo.show("Blame on")
  end
end, "Toggle the blame column of the current file")

commands.define("vcs_blame_message", function()
  local buf = buffer.current()
  local st, meta = meta_at_point(buf)
  if meta.uncommitted then
    echo.show("Not committed")
    return
  end
  if st.aux_job then st.aux_job:kill(); st.aux_job = nil end
  local line = buf:byte_to_line(view.current():point())
  local job = vcs.job(st.repo)
  st.aux_job = job
  st.repo.backend.commit_message(job, meta.id, function(text, message)
    if states[buf] ~= st or st.aux_job ~= job then return end
    st.aux_job = nil
    if not buf.alive then return end
    if not text then
      echo.error(message or "No commit message")
      return
    end
    local source = {}
    for l in (text .. "\n"):gmatch("([^\n]*)\n") do
      source[#source + 1] = { text = l, spans = {} }
    end
    popup.open {
      view = view.current(), pos = buf:line_to_byte(line), source = source, ns = "vcs_blame",
      keep = function(name) return name == "vcs_blame_message" end,
    }
  end)
end, "Show the whole commit message of the line at point")

commands.define("vcs_blame_open_commit", function()
  local buf = buffer.current()
  local st, meta = meta_at_point(buf)
  if meta.uncommitted then error("Not committed", 0) end
  M.open_commit(st.repo, meta.id, meta)
end, "Open the commit of the line at point")

commands.define("vcs_blame_before_commit", function()
  local buf = buffer.current()
  local st, meta = meta_at_point(buf)
  if meta.uncommitted then error("Not committed: no earlier commit", 0) end
  if meta.boundary or meta.has_parent == false then error("No commit before this one", 0) end
  local rev = st.repo.kind == "git" and (meta.id .. "^") or (meta.id .. "-")
  st.stack[#st.stack + 1] = { rev = st.rev }
  st.rev = rev
  run_blame(buf, st)
  echo.show("Blame before " .. meta.id:sub(1, 8))
end, "Blame the file again as of before the commit at point")

commands.define("vcs_blame_back", function()
  local buf = buffer.current()
  local st = states[buf]
  if not st then error("Blame is not shown in this buffer", 0) end
  if #st.stack == 0 then error("Already blaming the current file", 0) end
  local prev = table.remove(st.stack)
  st.rev = prev.rev
  run_blame(buf, st)
  echo.show("Blame back")
end, "Go back to the previous blame revision")

local blame_map = keymap.new()
blame_map.name = "vcs-blame-mode"
keymap.bind(blame_map, "enter", "vcs_blame_open_commit")
modes.define_minor("vcs-blame-mode", {
  lighter = " Blame",
  keymap = blame_map,
  doc = "A blame column is shown: RET opens the commit at point.",
})

hooks.add("after_change", function(buf)
  if states[buf] then end_blame(buf, "Blame ended: the buffer changed") end
end)
hooks.add("buffer_killed", function(buf)
  local st = states[buf]
  if st then
    states[buf] = nil
    if st.job then st.job:kill() end
    if st.aux_job then st.aux_job:kill() end
    local left = false
    for _ in pairs(states) do left = true break end
    if not left then any_blame = false; hook_sync(false) end
  end
end)
hooks.add("view_destroyed", function(v)
  local last = pushed[v]
  if not last then return end
  local buf = v.buf
  local st = states[buf]
  if st and not views_of(buf)[1] and st.job then
    -- the last view is gone: stop the program, keep the state for when it is shown
    st.job:kill()
    st.job = nil
  end
  pushed[v] = nil
end)
hooks.add("view_buffer_changed", function(v)
  pushed[v] = nil
end)

return M
