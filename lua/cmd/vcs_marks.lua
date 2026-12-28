-- cmd.vcs_marks: added, changed and removed lines beside the text of a file under
-- version control (Git: the index; jj: the parent of the working copy), and the
-- commands to move between changes, show and revert one.
--
-- The base text is read once per file and again after vcs.invalidate. Comparing it
-- with the buffer uses lua/diff.lua on a timer: after a pause in typing, sliced into
-- short steps so no event takes long. Marks follow edits while the comparison waits.
-- Files over the limit, binary, untracked and ignored files have no marks.
--
-- Commands (keys: C-x v in keys.emacs)
--   vcs_next_change, vcs_previous_change    move to the start of a change
--   vcs_show_change                         the old text of the change at point, inline
--   vcs_revert_change                       put the old text back as one undoable edit
--
-- Var: vcs_marks (boolean, default on in a window, off in --batch).
-- Faces: vcs_added, vcs_changed, vcs_removed.
local core = require "core"
local ffi = core.ffi
local vcs = require "vcs"
local vars = require "vars"
local faces = require "faces"
local hooks = require "hooks"
local timer = require "timer"
local diff = require "diff"
local edit = require "edit"
local echo = require "echo"
local buffer = require "buffer"
local window = require "window"
local inline = require "inline"
local view = require "view"
local commands = require "commands"
local popup = require "popup"

local M = {}

faces.define("vcs_added", { fg = 0x98c379 }, "Added line beside the text.")
faces.define("vcs_changed", { fg = 0xe6b450 }, "Changed line beside the text.")
faces.define("vcs_removed", { fg = 0xe67878 }, "Line whose old text was removed.")
local FACE = {
  added = faces.id("vcs_added"),
  changed = faces.id("vcs_changed"),
  removed = faces.id("vcs_removed"),
}

local MAX_BYTES = 8 * 1024 * 1024
local PAUSE_MS = 120
local SLICE_MS = 1

local states = setmetatable({}, { __mode = "k" }) -- buf -> state
local any_marks = false
local gc_stopped = 0

local function stop_gc(st)
  if st.gc_stopped then return end
  st.gc_stopped = true
  if gc_stopped == 0 then collectgarbage("stop") end
  gc_stopped = gc_stopped + 1
end

local function allow_gc(st)
  if not st.gc_stopped then return end
  st.gc_stopped = nil
  gc_stopped = gc_stopped - 1
  if gc_stopped == 0 then collectgarbage("restart") end
end

local arr_cap = 0
local arr -- CubLineMark[?]

local function ensure_arr(n)
  if n <= arr_cap then return end
  arr_cap = math.max(64, arr_cap * 2)
  while arr_cap < n do arr_cap = arr_cap * 2 end
  arr = ffi.new("CubLineMark[?]", arr_cap)
end

local function clear_inline(buf)
  inline.clear(buf, "vcs_change")
end

local function bump(st)
  st.gen = (st.gen or 0) + 1
end

local function views_of(buf)
  local out = {}
  for _, w in ipairs(window.all()) do
    if not w.deleted and w.view.buf == buf then out[#out + 1] = w.view end
  end
  return out
end

local pushed = setmetatable({}, { __mode = "k" }) -- view -> last push { buf_id, lo, hi, gen, n }

local function push_view(view)
  local buf = view.buf
  local st = states[buf]
  local last = pushed[view]
  if not st or not st.active or not st.ranges then
    if last and last.n > 0 then
      core.ui.set_marks(view.id, nil, 0)
      last.n = 0
    end
    return
  end
  -- An edit within a line leaves the same lines in view: nothing to ask or to push.
  if last and last.buf_id == buf.id and last.gen == st.gen and last.text_gen ~= buf.gen
    and last.scroll_line == view.scroll_line and last.line_count == buf:line_count() then
    last.text_gen = buf.gen
    return
  end
  local vr
  local ok, res = pcall(core.ui.visible_range, view.id)
  if ok then vr = res end
  local first_line, last_line
  if vr and vr.row_count > 0 then
    first_line, last_line = vr.first_line, vr.last_line
  else
    first_line = view.scroll_line or 0
    last_line = math.min(buf:line_count() - 1, first_line + (view:visible_lines() or 0))
  end
  local page = view:visible_lines() or 0
  local lo = math.max(0, first_line - page)
  local hi = math.min(buf:line_count() - 1, last_line + page)
  if last then
    last.text_gen, last.scroll_line, last.line_count = buf.gen, view.scroll_line, buf:line_count()
    if last.buf_id == buf.id and last.lo == lo and last.hi == hi and last.gen == st.gen then return end
  end
  local n = 0
  local ranges = st.ranges
  for i = 1, #ranges do
    local r = ranges[i]
    if r.first > hi then break end
    if r.last >= lo then
      local a = math.max(r.first, lo)
      local b = math.min(r.last, hi)
      for line = a, b do
        ensure_arr(n + 1)
        local m = arr[n]
        m.line = line
        m.face = FACE[r.kind]
        m.reserved = 0
        n = n + 1
      end
    end
  end
  if last == nil then
    last = { n = 0 }
    pushed[view] = last
  end
  last.buf_id, last.lo, last.hi, last.gen = buf.id, lo, hi, st.gen
  if n > 0 or last.n > 0 then
    core.ui.set_marks(view.id, n > 0 and arr or nil, n)
  end
  last.n = n
end

local function before_sync(view)
  local st = states[view.buf]
  if st then
    if st.active then push_view(view) end
  else
    local last = pushed[view]
    if last and last.n > 0 then
      core.ui.set_marks(view.id, nil, 0)
      last.n = 0
    end
  end
end

local sync_hooked = false
local function hook_sync(on)
  if on == sync_hooked then return end
  sync_hooked = on
  if on then hooks.add("view_before_sync", before_sync)
  else hooks.remove("view_before_sync", before_sync) end
end

local function clear_views(buf)
  for _, v in ipairs(views_of(buf)) do
    local last = pushed[v]
    if last and last.n > 0 then
      core.ui.set_marks(v.id, nil, 0)
      last.n = 0
    end
  end
end

---------------------------------------------------------------------------
-- Paths and the base text
---------------------------------------------------------------------------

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
    if rel and rel ~= "" then return vcs.repo(kind, root), rel, real end
  end
  local normalized = buffer.normalize_path(buf.path)
  local ndir = normalized:match("^(.*)/") or "/"
  kind, root = vcs.detect(ndir)
  if kind then
    local rel = relative_to(root, normalized)
    if rel and rel ~= "" then return vcs.repo(kind, root), rel, normalized end
  end
end

local function normalize_eol(s)
  if s:find("\r\n", 1, true) then return (s:gsub("\r\n", "\n")) end
  return s
end

local function cancel_diff(st)
  allow_gc(st)
  if st.edit_timer then
    timer.cancel(st.edit_timer)
    st.edit_timer = nil
  end
  if st.slice_timer then
    timer.cancel(st.slice_timer)
    st.slice_timer = nil
  end
  st.co = nil
  st.seq = (st.seq or 0) + 1
end

local function cancel_base(st)
  if st.base_job then
    st.base_job:kill()
    st.base_job = nil
  end
end

local function ranges_from_hunks(buf, hunks)
  local ranges = {}
  local last_line = buf:line_count() - 1
  for i = 1, #hunks do
    local h = hunks[i]
    local first, last, kind
    if h[4] > 0 then
      first = h[3] - 1
      last = first + h[4] - 1
      kind = h[2] == 0 and "added" or "changed"
    else
      first = math.max(0, math.min(h[3] - 1, last_line))
      last = first
      kind = "removed"
    end
    ranges[#ranges + 1] = { first = first, last = last, kind = kind, h = h }
  end
  table.sort(ranges, function(a, b)
    if a.first ~= b.first then return a.first < b.first end
    return a.last < b.last
  end)
  return ranges
end

local function set_ranges(buf, st, ranges)
  st.ranges = ranges
  st.valid_gen = buf.gen
  bump(st)
end

local function start_diff(buf, st, seq)
  if states[buf] ~= st or st.seq ~= seq or not buf.alive then return end
  local text = buf:text()
  local base = st.base
  local too_big = #text > MAX_BYTES or (base and #base > MAX_BYTES)
  if buf.binary or too_big or text:find("\0", 1, true) or (base and base:find("\0", 1, true)) then
    set_ranges(buf, st, {})
    return
  end
  if not st.base_loaded or base == nil then
    set_ranges(buf, st, {})
    return
  end
  local base_text = normalize_eol(base)
  local deadline = 0
  local co = coroutine.create(function()
    return diff.lines_steps(base_text, text, function()
      if core.sys.now() >= deadline then coroutine.yield() end
    end)
  end)
  st.co = co
  stop_gc(st)
  local function step()
    st.slice_timer = nil
    if states[buf] ~= st or st.seq ~= seq or not buf.alive then return end
    deadline = core.sys.now() + SLICE_MS
    local ok, result = coroutine.resume(co)
    if not ok then
      st.co = nil
      allow_gc(st)
      echo.error("vcs marks: " .. tostring(result))
      return
    end
    if coroutine.status(co) == "dead" then
      st.co = nil
      allow_gc(st)
      if states[buf] == st and st.seq == seq then
        set_ranges(buf, st, ranges_from_hunks(buf, result or {}))
      end
    else
      st.slice_timer = timer.after(1, step)
    end
  end
  st.slice_timer = timer.after(0, step)
end

local function schedule_diff(buf, st, delay)
  cancel_diff(st)
  local seq = st.seq
  st.edited = false
  local function due()
    st.edit_timer = nil
    -- Typed since: another pause, instead of a new timer for every letter.
    if st.edited then
      st.edited = false
      st.edit_timer = timer.after(PAUSE_MS, due)
    else
      start_diff(buf, st, seq)
    end
  end
  st.edit_timer = timer.after(delay, due)
end

local function load_base(buf, st, force)
  cancel_base(st)
  if not force and st.base_loaded and st.base_version == st.repo.version then
    if st.valid_gen ~= buf.gen then schedule_diff(buf, st, 0) end
    return
  end
  local job = vcs.job(st.repo)
  st.base_job = job
  st.repo.backend.base(job, st.path, function(text, message)
    if states[buf] ~= st or st.base_job ~= job then return end
    st.base_job = nil
    if not buf.alive then return end
    local old = st.base
    local was_loaded = st.base_loaded
    st.base = text
    st.base_loaded = true
    st.base_version = st.repo.version
    if was_loaded and old == text and st.valid_gen == buf.gen and st.ranges then
      return
    end
    if st.edit_timer then return end
    st.seq = st.seq
    schedule_diff(buf, st, 0)
  end)
end

local function attach(buf)
  if not vars.get("vcs_marks") then return end
  if not buf or not buf.alive or not buf.path then return end
  local repo, path, real = repo_for(buf)
  local old = states[buf]
  if old then
    if old.repo == repo and old.path == path then return end
    states[buf] = nil
    cancel_diff(old)
    cancel_base(old)
    clear_views(buf)
  end
  if not repo then return end
  local st = {
    repo = repo, path = path, abs = real, gen = 0, seq = 0,
    ranges = {}, active = true, base_loaded = false,
  }
  states[buf] = st
  any_marks = true
  hook_sync(true)
  load_base(buf, st, true)
end

local function detach(buf)
  local st = states[buf]
  if not st then return end
  states[buf] = nil
  cancel_diff(st)
  cancel_base(st)
  clear_inline(buf)
  clear_views(buf)
  local left = false
  for _ in pairs(states) do left = true break end
  if not left then any_marks = false; hook_sync(false) end
end

local function detach_all()
  for buf in pairs(states) do detach(buf) end
  for _, w in ipairs(window.all()) do
    if not w.deleted then
      local last = pushed[w.view]
      if last and last.n > 0 then
        core.ui.set_marks(w.view.id, nil, 0)
        last.n = 0
      end
    end
  end
  any_marks = false
  hook_sync(false)
end

vars.define("vcs_marks", {
  default = not core.sys.headless(),
  type = "boolean",
  on_change = function(on)
    if on then
      for _, buf in ipairs(buffer.list()) do attach(buf) end
    else
      detach_all()
    end
  end,
  doc = "Mark added, changed and removed lines beside the text of files under version control.",
})

hooks.add("buffer_opened", attach)
hooks.add("buffer_loaded", function(buf)
  local st = states[buf]
  if st then load_base(buf, st, true) else attach(buf) end
end)
hooks.add("buffer_killed", function(buf)
  local st = states[buf]
  if st then
    states[buf] = nil
    cancel_diff(st)
    cancel_base(st)
    local left = false
    for _ in pairs(states) do left = true break end
    if not left then any_marks = false; hook_sync(false) end
  end
end)

vcs.subscribe(function(repo, snapshot)
  for buf, st in pairs(states) do
    if st.repo == repo and buf.alive then
      st.active = true
      load_base(buf, st, true)
    end
  end
end)

---------------------------------------------------------------------------
-- Edits: shift what is shown until the comparison catches up
---------------------------------------------------------------------------

local function shift_ranges(st, pre_line, pre_col, dl, new_lines)
  local ranges = st.ranges
  if not ranges or #ranges == 0 then return end
  local out, n = {}, 0
  for i = 1, #ranges do
    local r = ranges[i]
    local first, last = r.first, r.last
    if last >= pre_line then
      if first > pre_line then
        first, last = first + dl, last + dl
      elseif dl > 0 then
        if first == pre_line and pre_col == 0 then
          first, last = first + dl, last + dl
        else
          last = last + dl
        end
      elseif dl < 0 then
        last = last + dl
      end
      if first < 0 then first = 0 end
      if last >= new_lines then last = new_lines - 1 end
      if last >= first then
        n = n + 1
        r.first, r.last = first, last
        out[n] = r
      end
    else
      n = n + 1
      out[n] = r
    end
  end
  st.ranges = out
end

hooks.add("before_change", function(buf, start)
  local st = states[buf]
  if not st then return end
  st.pre_lines = buf:line_count()
  st.pre_line = buf:byte_to_line(start)
  st.pre_col = start - buf:line_to_byte(st.pre_line)
end)

hooks.add("after_change", function(buf, start, new_finish, old_len)
  local st = states[buf]
  if not st then return end
  clear_inline(buf)
  if st.pre_lines then
    local dl = buf:line_count() - st.pre_lines
    if dl ~= 0 then
      shift_ranges(st, st.pre_line, st.pre_col, dl, buf:line_count())
      bump(st)
    end
    st.pre_lines, st.pre_line, st.pre_col = nil, nil, nil
  end
  if st.edit_timer then
    st.edited = true
  else
    schedule_diff(buf, st, PAUSE_MS)
  end
end)

---------------------------------------------------------------------------
-- Changes at point, the old text, and revert
---------------------------------------------------------------------------

local function fresh(buf)
  local st = states[buf]
  if not st then error("No version control marks in this buffer", 0) end
  if not st.active then error("Version control marks are off", 0) end
  if not st.base_loaded then error("Reading the base text: try again in a moment", 0) end
  if st.valid_gen ~= buf.gen or st.co or st.edit_timer then
    error("The changes are being compared: try again in a moment", 0)
  end
  return st
end

local function change_at(buf, line)
  local st = states[buf]
  if not st or not st.ranges then return nil end
  local ranges = st.ranges
  local lo, hi = 1, #ranges
  while lo <= hi do
    local mid = math.floor((lo + hi) / 2)
    local r = ranges[mid]
    if line < r.first then
      hi = mid - 1
    elseif line > r.last then
      lo = mid + 1
    else
      return r
    end
  end
end

local function line_slice(text, start1, count)
  if count <= 0 then return "" end
  local out, n, from = {}, 0, 1
  local len = #text
  local stop = start1 + count - 1
  while from <= len and n < stop do
    local nl = text:find("\n", from, true)
    local line = nl and text:sub(from, nl) or text:sub(from, len)
    n = n + 1
    if n >= start1 and n <= stop then out[#out + 1] = line end
    if not nl then break end
    from = nl + 1
  end
  return table.concat(out)
end

local function old_text_of(st, r)
  local h = r.h
  if h[2] <= 0 then return "" end
  return line_slice(normalize_eol(st.base or ""), h[1], h[2])
end

local function current_line(buf)
  return buf:byte_to_line(view.current():point())
end

function M.marks(buf)
  local st = states[buf]
  local out = {}
  if not st or not st.ranges then return out end
  for i = 1, #st.ranges do
    local r = st.ranges[i]
    for line = r.first, r.last do out[line] = r.kind end
  end
  return out
end

function M.busy(buf)
  local st = states[buf]
  return st ~= nil and not st.active and false or (st ~= nil and (st.base_job ~= nil or st.edit_timer ~= nil or st.slice_timer ~= nil or st.co ~= nil))
end

function M.ranges(buf)
  local st = states[buf]
  local out = {}
  if not st or not st.ranges then return out end
  for i = 1, #st.ranges do
    local r = st.ranges[i]
    out[i] = { first = r.first, last = r.last, kind = r.kind }
  end
  return out
end

function M.change_at(buf, line)
  local r = change_at(buf, line)
  if not r then return nil end
  return { first = r.first, last = r.last, kind = r.kind, h = r.h }
end

function M.old_text(buf, line)
  local st = fresh(buf)
  local r = change_at(buf, line)
  if not r then return nil end
  return old_text_of(st, r)
end

commands.define("vcs_next_change", function()
  local buf = buffer.current()
  local st = fresh(buf)
  local cur = current_line(buf)
  local ranges = st.ranges
  local target, cur_range
  for i = 1, #ranges do
    local r = ranges[i]
    if cur >= r.first and cur <= r.last then
      cur_range = i
      break
    elseif r.first > cur then
      target = i
      break
    end
  end
  if not target and cur_range then target = ranges[cur_range + 1] and cur_range + 1 end
  if not target then error("No next change", 0) end
  local v = view.current()
  v:set_point(buf:line_to_byte(ranges[target].first))
  v:ensure_visible()
end, "Move to the next added, changed or removed line")

commands.define("vcs_previous_change", function()
  local buf = buffer.current()
  local st = fresh(buf)
  local cur = current_line(buf)
  local ranges = st.ranges
  local target, cur_range
  for i = 1, #ranges do
    local r = ranges[i]
    if cur >= r.first and cur <= r.last then
      cur_range = i
      break
    elseif r.first > cur then
      target = i - 1
      break
    end
  end
  if cur_range then
    target = cur_range - 1
  elseif not target then
    target = #ranges
  end
  if not target or target < 1 or target > #ranges then error("No previous change", 0) end
  local v = view.current()
  v:set_point(buf:line_to_byte(ranges[target].first))
  v:ensure_visible()
end, "Move to the previous added, changed or removed line")

commands.define("vcs_show_change", function()
  local buf = buffer.current()
  local st = fresh(buf)
  local line = current_line(buf)
  local r = change_at(buf, line)
  if not r then error("No change on this line", 0) end
  local old = old_text_of(st, r)
  inline.clear(buf, "vcs_change")
  if old == "" then
    echo.show("The lines are new: there is no old text")
    return
  end
  local source = {}
  local body = old:sub(-1) == "\n" and old:sub(1, -2) or old
  for line in (body .. "\n"):gmatch("([^\n]*)\n") do
    source[#source + 1] = { text = line, spans = { { s = 0, e = #line, face = "diff_removed" } } }
  end
  local pos = buf:line_to_byte(math.min(r.h[3] - 1, buf:line_count() - 1))
  popup.open {
    view = view.current(), pos = pos, source = source, ns = "vcs_change",
    keep = function(name) return name == "vcs_show_change" end,
  }
end, "Show the old text of the change at point in a popup")

commands.define("vcs_revert_change", function()
  local buf = buffer.current()
  local st = fresh(buf)
  local line = current_line(buf)
  local r = change_at(buf, line)
  if not r then error("No change on this line", 0) end
  local old = old_text_of(st, r)
  local h = r.h
  if h[4] == 0 then
    local at_line = h[3] - 1
    if at_line >= buf:line_count() then
      local pos = buf:len()
      local ins = old
      if pos > 0 and buf:read(pos - 1, 1) ~= "\n" then
        ins = "\n" .. ins
      end
      edit.insert(buf, pos, ins)
    else
      local pos = buf:line_to_byte(math.max(0, at_line))
      edit.insert(buf, pos, old)
    end
  else
    local start_line = math.max(0, h[3] - 1)
    local end_line = start_line + h[4]
    if start_line >= buf:line_count() then start_line = buf:line_count() - 1 end
    local from = buf:line_to_byte(start_line)
    local to = end_line < buf:line_count() and buf:line_to_byte(end_line) or buf:len()
    edit.replace(buf, from, to, old)
  end
  inline.clear(buf, "vcs_change")
  echo.show("Change reverted")
end, "Put the old text of the change at point back into the buffer")

return M
