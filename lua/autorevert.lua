-- autorevert: keeps file buffers in step with the disk, and merges file changes into
-- modified buffers without losing either side.
--
-- auto_revert_mode (global, on by default): on focus-in, and every auto_revert_interval_ms
-- while focused, reloads unmodified file buffers whose modification time or size changed,
-- and re-reads Dired listings whose directory changed. No timer runs while unfocused (or
-- when no buffer visits anything), and nothing is checked while a prompt is open. A deleted
-- file is reported once. A reload is one undoable edit of the differing middle; point,
-- mark and scroll keep their line and column.
--
-- revert_conflict (default "merge"): when a modified buffer's file changed on disk, the
-- buffer's last-read-or-written text (buf.base_text, kept from the first change while
-- unmodified buffers keep no copy) is merged with the disk text:
--   "merge"  changes on one side only are combined into the buffer as one undo step
--            (point, marks and scroll follow their text; the buffer stays modified; a
--            message says how many changes came from disk). Clashing changes open the
--            side-by-side view below.
--   "diff"   always opens that view, even when no clash exists.
--   "ask"    today's behaviour: modified buffers are left alone on auto-revert, and
--            saving asks whether to overwrite; large files (revert_conflict_max_bytes)
--            always behave this way.
-- The view shows the current clash in two side-by-side windows and buffers (*Conflict:
-- yours*, *Conflict: disk*) with minor mode revert-conflict-mode: y takes yours, t
-- theirs, b both, n / p move between clashes, f finishes, c / C-g cancels. Cancel leaves
-- the buffer as it was and says the file on disk differs. Finishing applies the chosen
-- merge as one undoable edit. Saving over a changed file runs the same merge first, so
-- unseen disk changes are never overwritten without a choice.
--
-- Before the first change of a clean buffer whose file changed on disk, asks once: y edit
-- anyway, r revert, n / C-g cancel. The question is asked from inside the edit
-- (edit.set_guard): commands are coroutines, so it can wait there, and the disk is looked
-- at only when a clean buffer is about to become modified. Edits outside a command pass.
--
-- API
--   autorevert.reload(buf) -> true | nil, err     replaces the text with the file's
--   autorevert.merge_file(buf, opts?) -> true | "same" | nil, err
--                                                 brings disk changes into buf. opts.mode
--                                                 defaults to revert_conflict; opts.saving
--                                                 resolves clashes inside the caller's
--                                                 command (nil, "cancelled" when cancelled).
--                                                 Without opts.saving clashes start a command.
--   autorevert.check_all()                        one round over all buffers
--   autorevert.common_affixes(a, b) -> head, tail bytes the two strings share at each end,
--                                                 not overlapping, on UTF-8 boundaries
-- Commands: auto_revert_mode (toggle); revert_conflict_ours/theirs/both/next/prev/finish/cancel
-- Minor mode: revert-conflict-mode
-- Hooks run: after_revert(buf)
local core = require "core"
local hooks = require "hooks"
local vars = require "vars"
local commands = require "commands"
local prompt = require "prompt"
local buffer = require "buffer"
local view = require "view"
local edit = require "edit"
local undo = require "undo"
local timer = require "timer"
local echo = require "echo"
local modes = require "modes"
local keymap = require "keymap"
local diff = require "diff"

local M = {}

local CHUNK = 4096

local function continuation(byte)
  return byte ~= nil and byte >= 128 and byte < 192
end

function M.common_affixes(a, b)
  local n = math.min(#a, #b)
  local head = 0
  while head + CHUNK <= n and a:sub(head + 1, head + CHUNK) == b:sub(head + 1, head + CHUNK) do
    head = head + CHUNK
  end
  while head < n and a:byte(head + 1) == b:byte(head + 1) do head = head + 1 end
  while head > 0 and (continuation(a:byte(head + 1)) or continuation(b:byte(head + 1))) do
    head = head - 1
  end
  local tail, room = 0, n - head
  while tail + CHUNK <= room
      and a:sub(#a - tail - CHUNK + 1, #a - tail) == b:sub(#b - tail - CHUNK + 1, #b - tail) do
    tail = tail + CHUNK
  end
  while tail < room and a:byte(#a - tail) == b:byte(#b - tail) do tail = tail + 1 end
  while tail > 0 and continuation(a:byte(#a - tail + 1)) do tail = tail - 1 end
  return head, tail
end

---------------------------------------------------------------------------
-- Positions by line and column
---------------------------------------------------------------------------

local function line_col(buf, pos)
  pos = math.min(pos, buf:len())
  local line = buf:byte_to_line(pos)
  return { line, buf:char_index(pos) - buf:char_index(buf:line_to_byte(line)) }
end

local function position(buf, at)
  local s, e = buf:line_bounds(math.min(at[1], buf:line_count() - 1))
  return buf:char_to_byte(math.min(buf:char_index(s) + at[2], buf:char_index(e)))
end

local function save_positions(buf)
  local saved = {
    point = line_col(buf, buf.saved_point or 0),
    mark = line_col(buf, buf.saved_mark or 0),
    views = {},
  }
  local views = { view.current() }
  local window = require "window"
  if window.current() then
    for _, win in ipairs(window.all()) do
      if win.view ~= views[1] then views[#views + 1] = win.view end
    end
  end
  for _, v in ipairs(views) do
    if v.buf == buf then
      saved.views[#saved.views + 1] = {
        view = v,
        point = line_col(buf, v:point()),
        mark = line_col(buf, v:raw_mark()),
        active = v.mark_active,
        follow = v.follow,
        scroll = v.scroll_line,
      }
    end
  end
  return saved
end

local function restore_positions(buf, saved)
  buf.saved_point, buf.saved_mark = position(buf, saved.point), position(buf, saved.mark)
  for _, s in ipairs(saved.views) do
    local v = s.view
    v:set_point(position(buf, s.point))
    v:set_mark(position(buf, s.mark))
    v.mark_active, v.follow = s.active, s.follow
    v.scroll_line = math.min(s.scroll, buf:line_count() - 1)
  end
end

---------------------------------------------------------------------------
-- Reload
---------------------------------------------------------------------------

function M.reload(buf)
  local st = core.file.stat(buf.path)
  local tmp = core.buf.new()
  local ok, err = core.file.load(tmp, buf.path)
  local text = ok and core.buf.read(tmp, 0, core.buf.len(tmp))
  local crlf = ok and core.buf.crlf(tmp)
  core.buf.free(tmp)
  if not ok then return nil, err end
  local old = buf:text()
  if old ~= text then
    local head, tail = M.common_affixes(old, text)
    local saved = save_positions(buf)
    local narrow = package.loaded.narrow
    if narrow and narrow.active and narrow.active(buf) then
      local lo, hi = narrow.bounds(buf)
      local s, e = head, #old - tail
      if (s < lo and e > lo) or (s < hi and e > hi) or (lo == hi and s <= lo and e > hi) then
        narrow.widen(buf)
      end
    end
    undo.boundary(buf)
    buf.reverting = true
    edit.replace(buf, head, #old - tail, text:sub(head + 1, #text - tail), { force = true })
    buf.reverting = nil
    undo.boundary(buf)
    restore_positions(buf, saved)
  end
  core.buf.set_crlf(buf.id, crlf)
  undo.mark_saved(buf)
  buf:stamp(st)
  buf:apply_file_properties()
  modes.update_mode_line()
  hooks.run("after_revert", buf)
  return true
end

---------------------------------------------------------------------------
-- Base text, merging and the conflict view
---------------------------------------------------------------------------

vars.define("revert_conflict", {
  default = "merge",
  type = { enum = { "merge", "diff", "ask" } },
  doc = "How a modified buffer and a file changed on disk are combined: \"merge\" combines "
    .. "one-sided changes and shows clashes, \"diff\" always shows the side-by-side view, "
    .. "\"ask\" keeps the old prompts.",
})

vars.define("revert_conflict_max_bytes", {
  default = 8 * 1024 * 1024,
  type = { integer = { min = 0 } },
  doc = "Buffers larger than this many bytes keep no base text for merging; saving over "
    .. "a changed file asks as before.",
})

-- What the file looked like when the buffer was last read or saved. Unmodified buffers
-- keep no copy (their text is the base); at the first change from clean the string is
-- stored once and kept while dirty. Too-large buffers are not stored.
hooks.add("before_change", function(buf)
  if not buf.path or buf.special or buf.base_text ~= nil or buf.reverting or buf.saving then
    return
  end
  if buf:len() > vars.get("revert_conflict_max_bytes") then return end
  if undo.is_dirty(buf) then return end
  buf.base_text = buf:text()
end)

hooks.add("after_change", function(buf)
  if buf.base_text ~= nil and not buf.reverting and not buf.saving and not undo.is_dirty(buf) then
    buf.base_text = nil
  end
end)

hooks.add("after_save", function(buf)
  buf.base_text = nil
  buf.merge_declined = nil
end)

-- Byte offsets after each line of `text`: offsets[i] is the byte before line i + 1
-- (0-based), offsets[0] = 0 and offsets[line_count] = #text.
local function line_offsets(text)
  local off = { [0] = 0 }
  local n, from, idx = #text, 1, 0
  while from <= n do
    local nl = string.find(text, "\n", from, true)
    idx = idx + 1
    if not nl then
      off[idx] = n
      break
    end
    off[idx] = nl
    from = nl + 1
  end
  return off
end

-- Replaces the buffer's text with `new_text` as one undo step, applying only the
-- differing lines so point, marks and scroll stay with their text.
local function apply_text(buf, new_text)
  local old = buf:text()
  if old == new_text then return 0 end
  local hunks = diff.lines(old, new_text)
  local old_off = line_offsets(old)
  local new_off = line_offsets(new_text)
  local window = require "window"
  local narrow = package.loaded.narrow
  if narrow and narrow.active and narrow.active(buf) then
    local lo, hi = narrow.bounds(buf)
    for i = 1, #hunks do
      local h = hunks[i]
      local s, e = old_off[h[1] - 1], old_off[h[1] - 1 + h[2]]
      if s < lo or e > hi then
        narrow.widen(buf)
        break
      end
    end
  end
  local views, seen = {}, {}
  for _, win in ipairs(window.all()) do
    local v = win.view
    if v.buf == buf and not seen[v] then
      seen[v] = true
      views[#views + 1] = v
    end
  end
  local cur = view.current()
  if cur and cur.buf == buf and not seen[cur] then
    seen[cur] = true
    views[#views + 1] = cur
  end
  local saved_point = edit.marker(buf, buf.saved_point or 0)
  local saved_mark = edit.marker(buf, buf.saved_mark or 0)
  local scroll_markers = {}
  for i = 1, #views do
    local v = views[i]
    local line = math.max(0, math.min(v.scroll_line or 0, buf:line_count() - 1))
    scroll_markers[i] = edit.marker(buf, buf:line_to_byte(line), true)
  end
  undo.boundary(buf)
  buf.reverting = true
  local ok, err = pcall(function()
    for i = #hunks, 1, -1 do
      local h = hunks[i]
      local s = old_off[h[1] - 1]
      local e = old_off[h[1] - 1 + h[2]]
      local ns = new_off[h[3] - 1]
      local ne = new_off[h[3] - 1 + h[4]]
      edit.replace(buf, s, e, string.sub(new_text, ns + 1, ne), { force = true })
    end
  end)
  buf.reverting = nil
  undo.boundary(buf)
  buf.saved_point = saved_point.pos
  buf.saved_mark = saved_mark.pos
  for i = 1, #views do
    local v = views[i]
    local line = buf:byte_to_line(scroll_markers[i].pos)
    v.scroll_line = math.min(line, math.max(0, buf:line_count() - 1))
    v.scroll_row_byte, v.scroll_y_px = 0, 0
    v:invalidate()
  end
  edit.release(saved_point)
  edit.release(saved_mark)
  for i = 1, #scroll_markers do edit.release(scroll_markers[i]) end
  if not ok then error(err, 0) end
  return #hunks
end

local function read_disk(path)
  local tmp = core.buf.new()
  local ok, err = core.file.load(tmp, path)
  local text = ok and core.buf.read(tmp, 0, core.buf.len(tmp))
  local crlf = ok and core.buf.crlf(tmp)
  core.buf.free(tmp)
  if not ok then return nil, nil, err end
  return text, crlf
end

local active_session
local pending_sessions = {}

local function join_pieces(pieces)
  local out = {}
  for i = 1, #pieces do
    local p = pieces[i]
    if p.text ~= nil then out[#out + 1] = p.text end
  end
  return table.concat(out)
end

local function make_clashes(session)
  session.clashes = {}
  session.piece_clash = {}
  for i = 1, #session.pieces do
    local p = session.pieces[i]
    if p.ours ~= nil then
      local c = { index = i, ours = p.ours, base = p.base, theirs = p.theirs }
      session.clashes[#session.clashes + 1] = c
      session.piece_clash[i] = c
    end
  end
  session.current = 1
end

local function assemble_session(s)
  local out = {}
  for i = 1, #s.pieces do
    local p = s.pieces[i]
    if p.text ~= nil then
      out[#out + 1] = p.text
    else
      local c = s.piece_clash[i]
      local choice = c and c.choice
      if choice == "ours" then
        out[#out + 1] = p.ours
      elseif choice == "theirs" then
        out[#out + 1] = p.theirs
      elseif choice == "both" then
        out[#out + 1] = p.ours .. p.theirs
      else
        return nil
      end
    end
  end
  return table.concat(out)
end

local function set_special_text(b, text)
  if b:text() == text then return end
  buffer.with_writable(b, function()
    edit.replace(b, 0, b:len(), text, { undo = false, force = true })
  end)
  undo.reset(b)
  local window = require "window"
  for _, win in ipairs(window.all()) do
    local v = win.view
    if v.buf == b then v:set_point(0) end
  end
end

local function show_session(s)
  if not s.shown then return end
  if s.review then
    set_special_text(s.left_buf, s.ours)
    set_special_text(s.right_buf, s.disk)
    echo.show("Changes from disk: f finish, c cancel")
    return
  end
  local c = s.clashes[s.current]
  set_special_text(s.left_buf, c.ours)
  set_special_text(s.right_buf, c.theirs)
  local chosen = c.choice and (" [" .. c.choice .. "]") or ""
  echo.show(string.format("Conflict %d/%d%s (y ours, t theirs, b both, n/p, f finish, c cancel)",
    s.current, #s.clashes, chosen))
end

local function current_clash()
  local s = active_session
  if not s then
    echo.show("No clash to resolve")
    return nil, nil
  end
  if s.review or #s.clashes == 0 then
    echo.show("No clash here: f finishes, c cancels")
    return s, nil
  end
  return s, s.clashes[s.current]
end

commands.define("revert_conflict_ours", function()
  local s, c = current_clash()
  if c then c.choice = "ours"; show_session(s) end
end, "Choose the buffer's text for the current revert clash")

commands.define("revert_conflict_theirs", function()
  local s, c = current_clash()
  if c then c.choice = "theirs"; show_session(s) end
end, "Choose the disk's text for the current revert clash")

commands.define("revert_conflict_both", function()
  local s, c = current_clash()
  if c then c.choice = "both"; show_session(s) end
end, "Keep both sides of the current revert clash")

commands.define("revert_conflict_next", function()
  local s = active_session
  if not s or s.review or #s.clashes == 0 then return end
  s.current = s.current % #s.clashes + 1
  show_session(s)
end, "Move to the next revert clash")

commands.define("revert_conflict_prev", function()
  local s = active_session
  if not s or s.review or #s.clashes == 0 then return end
  s.current = (s.current - 2) % #s.clashes + 1
  show_session(s)
end, "Move to the previous revert clash")

commands.define("revert_conflict_finish", function()
  local s = active_session
  if not s then return end
  if not s.review then
    for i = 1, #s.clashes do
      if not s.clashes[i].choice then
        echo.show("Choose yours (y), theirs (t) or both (b) for every clash")
        return
      end
    end
  end
  s.finished = true
end, "Apply the chosen resolutions to the buffer")

commands.define("revert_conflict_cancel", function()
  if active_session then active_session.cancelled = true end
end, "Leave the buffer as it was when the revert clash started")

local conflict_map = keymap.new()
keymap.bind(conflict_map, "y", "revert_conflict_ours")
keymap.bind(conflict_map, "t", "revert_conflict_theirs")
keymap.bind(conflict_map, "b", "revert_conflict_both")
keymap.bind(conflict_map, "n", "revert_conflict_next")
keymap.bind(conflict_map, "p", "revert_conflict_prev")
keymap.bind(conflict_map, "f", "revert_conflict_finish")
keymap.bind(conflict_map, "c", "revert_conflict_cancel")
keymap.bind(conflict_map, "C-g", "revert_conflict_cancel")

modes.define_minor("revert-conflict-mode", {
  lighter = "Conflict",
  keymap = conflict_map,
  doc = "Resolve changes from disk: y ours, t theirs, b both, n/p next/previous clash, "
    .. "f finish, c cancel.",
})

local conflict_commands = {
  revert_conflict_ours = true, revert_conflict_theirs = true, revert_conflict_both = true,
  revert_conflict_next = true, revert_conflict_prev = true, revert_conflict_finish = true,
  revert_conflict_cancel = true,
}

local function close_session_view(s)
  if not s.shown then return end
  s.shown = nil
  local window = require "window"
  if s.snap then window.restore(s.snap) end
  if s.left_buf and s.left_buf.alive then buffer.kill(s.left_buf) end
  if s.right_buf and s.right_buf.alive then buffer.kill(s.right_buf) end
  s.left_buf, s.right_buf = nil, nil
end

local function apply_session(s)
  local final = assemble_session(s)
  local n = #diff.lines(s.buf:text(), final)
  apply_text(s.buf, final)
  s.buf.base_text = s.disk
  if s.st then s.buf:stamp(s.st) end
  s.buf.merge_declined = nil
  if #s.clashes > 0 then
    echo.show(string.format("Merged %d change%s from disk; resolved %d clash%s",
      n, n == 1 and "" or "s", #s.clashes, #s.clashes == 1 and "" or "es"))
  else
    echo.show("Merged " .. n .. " change" .. (n == 1 and "" or "s") .. " from disk")
  end
end

local function run_session(s)
  active_session = s
  local window = require "window"
  s.snap = window.snapshot()
  s.left_buf = buffer.new("*Conflict: yours*", { special = true, read_only = true })
  s.right_buf = buffer.new("*Conflict: disk*", { special = true, read_only = true })
  modes.enable_minor(s.left_buf, "revert-conflict-mode")
  modes.enable_minor(s.right_buf, "revert-conflict-mode")
  if s.review then
    set_special_text(s.left_buf, s.ours)
    set_special_text(s.right_buf, s.disk)
  else
    local c = s.clashes[1]
    set_special_text(s.left_buf, c.ours)
    set_special_text(s.right_buf, c.theirs)
  end
  window.restore({
    dir = "right", ratio = 0.5,
    a = { buf = s.left_buf, point = 0, scroll_line = 0, scroll_x = 0, follow = true, selected = true },
    b = { buf = s.right_buf, point = 0, scroll_line = 0, scroll_x = 0, follow = true },
  })
  s.shown = true
  show_session(s)
  while not s.finished and not s.cancelled do
    local seq, binding = keymap.read_key_sequence()
    if not seq then
      s.cancelled = true
    elseif binding and conflict_commands[binding] then
      commands.run(binding)
    else
      echo.show("Conflict: y ours, t theirs, b both, n/p move, f finish, c cancel")
      keymap.ding()
    end
  end
  active_session = nil
  close_session_view(s)
  if s.cancelled then
    if s.st then s.buf.merge_declined = s.st.mtime_ns end
    echo.show("Cancelled: file on disk differs")
    return nil, "cancelled"
  end
  apply_session(s)
  return true
end

commands.define("resolve_revert_conflict", function()
  local s = pending_sessions[1]
  if not s then return end
  table.remove(pending_sessions, 1)
  run_session(s)
end, "Resolve clashes between the buffer and its file")

-- Brings the file's changes on disk into `buf`. Returns true when the disk's text was
-- merged (or already equals the base), nil and an error name otherwise.
function M.merge_file(buf, opts)
  opts = opts or {}
  local mode = opts.mode or vars.get("revert_conflict")
  if mode == "ask" then return nil, "ask" end
  if not buf.path then return nil, "no_path" end
  if buf:len() > vars.get("revert_conflict_max_bytes") then return nil, "unavailable" end
  local base = buf.base_text
  if base == nil then
    if buf:is_dirty() then return nil, "unavailable" end
    base = buf:text()
  end
  local st = core.file.stat(buf.path)
  if not st then return nil, "deleted" end
  if st.is_dir then return nil, "is_dir" end
  local disk, _, err = read_disk(buf.path)
  if not disk then return nil, err end
  if disk == base then
    if buf:disk_state() == "changed" then buf:stamp(st) end
    return "same"
  end
  local ours = buf:text()
  local pieces, conflicts = diff.merge(base, ours, disk)
  local session = {
    buf = buf, base = base, ours = ours, disk = disk, st = st,
    pieces = pieces, mode = mode, saving = opts.saving,
  }
  make_clashes(session)
  if conflicts == 0 and mode == "merge" then
    local merged = join_pieces(pieces)
    local n = #diff.lines(ours, merged)
    apply_text(buf, merged)
    buf.base_text = disk
    buf:stamp(st)
    buf.merge_declined = nil
    echo.show("Merged " .. n .. " change" .. (n == 1 and "" or "s") .. " from disk")
    return true
  end
  session.review = conflicts == 0 and mode == "diff"
  if opts.saving then
    return run_session(session)
  end
  pending_sessions[#pending_sessions + 1] = session
  if not active_session then
    commands.run("resolve_revert_conflict")
  end
  return "pending"
end

local function check(buf)
  if buf.dired then
    -- A wdired buffer is being edited; only a plain listing is re-read.
    if buf.major_mode ~= "dired-mode" then return end
    local st = core.file.stat(buf.dired.dir)
    if st and st.mtime_ns ~= buf.dired_mtime then
      buf.dired_mtime = st.mtime_ns
      require("dired").refresh(buf)
    end
    return
  end
  if not buf.path or buf.special then return end
  local state, st = buf:disk_state()
  if state == "deleted" then
    if not buf.disk_reported then
      buf.disk_reported = true
      echo.show("File " .. buf.path .. " was deleted on disk")
    end
    return
  end
  buf.disk_reported = nil
  if state == "same" or st.is_dir then return end
  if buf:is_dirty() then
    local mode = vars.get("revert_conflict")
    if mode == "ask" then return end
    if buf.merge_declined ~= nil and buf.merge_declined == st.mtime_ns then return end
    if not buf.path or buf.special then return end
    if buf.base_text == nil then return end -- too large or no recorded base: old behaviour
    M.merge_file(buf, { mode = mode, saving = false })
    return
  end
  local ok, err = M.reload(buf)
  if ok then
    buf.reload_failed = nil
    echo.show("Reverted " .. buf.path)
  elseif buf.reload_failed ~= st.mtime_ns then
    buf.reload_failed = st.mtime_ns
    echo.error("Cannot revert " .. buf.path .. ": " .. tostring(err))
  end
end

function M.check_all()
  -- A suspended command or running macro may hold positions in any buffer.
  local macro = package.loaded["cmd.macro"]
  if not vars.get("auto_revert_mode") or commands.busy() or (macro and macro.running()) then
    return
  end
  for _, buf in ipairs(buffer.list()) do
    if buf.alive then
      check(buf)
      if commands.busy() then break end
    end
  end
end

---------------------------------------------------------------------------
-- Triggers
---------------------------------------------------------------------------

local focused = not core.sys.headless()
local pending

local function disarm()
  if pending then
    timer.cancel(pending)
    pending = nil
  end
end

local function arm()
  if pending or not focused or not vars.get("auto_revert_mode") then return end
  for _, buf in ipairs(buffer.list()) do
    if buf.dired or (buf.path and not buf.special) then
      pending = timer.after(vars.get("auto_revert_interval_ms"), function()
        pending = nil
        M.check_all()
        arm()
      end)
      return
    end
  end
end

vars.define("auto_revert_mode", {
  default = true,
  type = "boolean",
  on_change = function(on)
    if on then arm() else disarm() end
  end,
  doc = "Reload unmodified buffers whose files changed on disk.",
})

vars.define("auto_revert_interval_ms", {
  default = 5000,
  type = { integer = { min = 100 } },
  doc = "Milliseconds between checks for changed files while the window has focus.",
})

hooks.add("pre_event", function(ev)
  if ev.kind ~= core.EV.FOCUS then return end
  focused = ev.button == 1
  if focused then
    M.check_all()
    arm()
  else
    disarm()
  end
end)

hooks.add("buffer_opened", arm)
hooks.add("after_save", arm)
hooks.add("dired_after_readin", function(buf)
  local st = core.file.stat(buf.dired.dir)
  buf.dired_mtime = st and st.mtime_ns
  arm()
end)

commands.define("auto_revert_mode", function()
  local on = not vars.get("auto_revert_mode")
  vars.set("auto_revert_mode", on)
  echo.show("auto_revert_mode " .. (on and "enabled" or "disabled"))
end, "toggle reloading unmodified buffers when their files change")

---------------------------------------------------------------------------
-- Editing a file that changed on disk
---------------------------------------------------------------------------

local function ask(buf)
  local answer
  local function reply(value)
    return function(state)
      answer = value
      state.accept()
    end
  end
  local function no(state) state.cancel() end
  prompt.read(buf.name .. " changed on disk; really edit the buffer? (y, n, r)", {
    exclusive = true,
    keys = {
      y = reply("y"), ["S-y"] = reply("y"), r = reply("r"), ["S-r"] = reply("r"),
      n = no, ["S-n"] = no,
    },
  })
  return answer
end

edit.set_guard(function(buf)
  if not buf.path or buf.reverting or buf.saving or undo.is_dirty(buf)
      or not commands.running() then
    return
  end
  local state, st = buf:disk_state()
  if state ~= "changed" or st.mtime_ns == buf.edit_anyway then return end
  local answer = ask(buf)
  if answer == "y" then
    buf.edit_anyway = st.mtime_ns
    return
  end
  if answer == "r" then
    local ok, err = M.reload(buf)
    error(ok and "Buffer reverted from disk" or "Revert failed: " .. tostring(err), 0)
  end
  error("Edit cancelled: file changed on disk", 0)
end)

return M
