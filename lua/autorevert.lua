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
-- revert_conflict (default "merge"): what happens when a modified buffer's file changed
-- on disk. The buffer's last-read-or-written text (buf.base_text, taken at the first
-- change; unmodified buffers keep no copy) is merged with the disk text:
--   "merge"  changes on one side only are combined into the buffer as one undo step
--            (point, marks and scroll follow their text). Line endings: the disk's where only
--            the disk changed them; with mixed endings in any version each line's bytes are
--            merged as they are, and the result is read like a file
--   "diff"   the combination is only made through the view below
--   "ask"    modified buffers are left alone and saving asks whether to overwrite; files
--            above revert_conflict_max_bytes always behave this way
-- After a merge only a state equal to the disk text counts as saved. The checks on focus
-- and on the timer merge clash-free changes (not while a prompt, command or macro is
-- active, nor within a second of an edit) and otherwise only say so once per disk
-- version, with "Disk-changed" in the mode line (buf.disk_clash). They never open a view.
-- To stay under 8 ms per event, files above 1 MiB are only reported, not reloaded, and
-- merges only happen up to 256 KiB and 4000 lines.
-- Undoing a merge or reload makes the disk's version unseen again (the next save merges or
-- asks); redoing it ends that.
--
-- The view, from resolve_revert_conflict or saving: two side-by-side windows (*Conflict:
-- yours*, *Conflict: disk*) with the current clash highlighted among numbered context
-- lines (with "diff" and no clash: both whole texts), in minor mode revert-conflict-mode:
-- y yours, t theirs, b both, n / p move between clashes, f finish, c / C-g cancel. Killing
-- its buffers or losing its windows cancels too. The windows come back on every way out;
-- cancel leaves the buffer as it was. Saving merges again while the disk keeps changing,
-- and asks before overwriting when the file cannot be read any more.
--
-- Before the first change of a clean buffer whose file changed on disk, asks once: y edit
-- anyway, r revert, n / C-g cancel. The question is asked from inside the edit
-- (edit.set_guard): commands are coroutines, so it can wait there, and the disk is looked
-- at only when a clean buffer is about to become modified. Edits outside a command pass.
--
-- API
--   autorevert.reload(buf) -> true | nil, err     replaces the text with the file's
--   autorevert.merge_file(buf, interactive) -> true | "same" | nil, err
--                                                 brings the disk's changes into buf.
--                                                 interactive (inside a command) may open
--                                                 the view; otherwise err is "clash" or
--                                                 "changed" when that would be needed.
--                                                 Other errs: "cancelled", "busy",
--                                                 "unavailable", "deleted", a load error
--   autorevert.check_all()                        one round over all buffers, as far as fits
--                                                 one event; the rest follows on a timer
--   autorevert.common_affixes(a, b) -> head, tail bytes the two strings share at each end,
--                                                 not overlapping, on UTF-8 boundaries
-- Commands: auto_revert_mode (toggle), resolve_revert_conflict,
--           revert_conflict_ours/theirs/both/next/prev/finish/cancel (the view's keys)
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
local decor = require "decor"

local M = {}

local CHUNK = 4096
local QUIET_MS = 1000 -- a background merge waits this long after the buffer's last edit
-- What a check on focus or on the timer does by itself, to block for under 8 ms per event.
-- A merge costs about four reloads of the same size, and grows with the number of lines.
local BACKGROUND_BYTES = 1024 * 1024 -- reload of one file, and of all files of one event
local MERGE_BYTES, MERGE_LINES = BACKGROUND_BYTES / 4, 4000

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

local disk_step -- defined with the merging below

function M.reload(buf)
  local st = core.file.stat(buf.path)
  local tmp = core.buf.new()
  local ok, err = core.file.load(tmp, buf.path)
  local text = ok and core.buf.read(tmp, 0, core.buf.len(tmp))
  local crlf = ok and core.buf.crlf(tmp)
  core.buf.free(tmp)
  if not ok then return nil, err end
  local old = buf:text()
  if old ~= text or crlf ~= core.buf.crlf(buf.id) then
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
    local before = { delta = #old <= vars.get("revert_conflict_max_bytes") and { 0, 0, "" } or nil,
      crlf = core.buf.crlf(buf.id) }
    disk_step(buf, head, st, before, nil)
    edit.replace(buf, head, #old - tail, text:sub(head + 1, #text - tail), { force = true })
    undo.set_crlf(buf, crlf, head)
    buf.reverting = nil
    undo.boundary(buf)
    restore_positions(buf, saved)
  end
  undo.mark_saved(buf)
  buf.base_text, buf.disk_clash = nil, nil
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

-- buf.base_text is the last-read-or-written text while the buffer may differ from it:
--   nil    the text is that version (no second copy of unmodified buffers)
--   string a copy of it
--   false  too large to keep
-- It is taken before the first change and only dropped once a whole command left the
-- buffer at its saved state, so the order of undo's bookkeeping and edits does not matter.
local holders = setmetatable({}, { __mode = "k" })

-- base_crlf is the line ending that goes with base_text.
local function keep_base(buf, text, crlf)
  buf.base_text, buf.base_crlf = text, crlf
  holders[buf] = true
end

local function capture_base(buf)
  if buf.base_text ~= nil or buf.reverting or not buf.path or buf.special then return end
  local text = buf:len() <= vars.get("revert_conflict_max_bytes") and buf:text()
  keep_base(buf, text, core.buf.crlf(buf.id))
end

hooks.add("before_change", capture_base)
hooks.add("before_crlf", capture_base)

hooks.add("after_change", function(buf)
  if buf.path and not buf.reverting then buf.edited_at = core.sys.now() end
end)

hooks.add("post_command", function()
  for buf in pairs(holders) do
    if not buf.alive or buf.base_text == nil then
      holders[buf] = nil
    elseif not undo.is_dirty(buf) then
      buf.base_text = nil
      holders[buf] = nil
    end
  end
end)

-- buf.disk_clash = { mtime_ns, size }: the version on disk that waits for the user.
local function set_clash(buf, st)
  local new = st and { mtime_ns = st.mtime_ns, size = st.size }
  if not new and not buf.disk_clash then return end
  buf.disk_clash = new
  modes.update_mode_line()
end

-- After a save the disk holds what was written: older disk steps of the undo history no
-- longer say anything about it.
hooks.add("after_save", function(buf)
  set_clash(buf, nil)
  buf.disk_token, buf.disk_epoch = nil, (buf.disk_epoch or 0) + 1
end)

modes.define_segment("disk_changed", "right", 56, function(v)
  if v.buf.disk_clash then return "Disk-changed" end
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

-- The edit that turns `from` into `to`: what differs between the ends they share.
local function delta(from, to)
  local head, tail = M.common_affixes(from, to)
  return { head, #from - tail, to:sub(head + 1, #to - tail) }
end

local function patch(text, edit_)
  return text:sub(1, edit_[1]) .. edit_[3] .. text:sub(edit_[2] + 1)
end

local last_token = 0

-- Makes the disk version `st`, which the buffer is taking in, part of the current undo
-- step. Undone, the file counts as changed and unseen again, with the base from before, so
-- the next save merges or asks; redone, it counts as seen. `old` and `new` are the bases
-- before and after as { delta = the edit from the text before this step, crlf }; old.delta is
-- nil for a base too large to keep, `new` is nil when the text becomes the disk's.
function disk_step(buf, pos, st, old, new)
  last_token = last_token + 1
  local token, previous, epoch = last_token, buf.disk_token, buf.disk_epoch
  buf.disk_token = token
  undo.on_step(buf, pos, function(b, forward)
    if b.disk_epoch ~= epoch then return end
    if forward == nil then
      b:stamp(nil)
      keep_base(b, false, old.crlf)
      set_clash(b, core.file.stat(b.path))
    elseif not forward and b.disk_token == token then
      b.disk_token = previous
      b:stamp(nil)
      keep_base(b, old.delta and patch(b:text(), old.delta) or false, old.crlf)
      -- Not merged again behind the user's back.
      set_clash(b, core.file.stat(b.path))
    elseif forward and b.disk_token == previous then
      b.disk_token = token
      b:stamp(st)
      if new then keep_base(b, patch(b:text(), new.delta), new.crlf) else b.base_text = nil end
      set_clash(b, nil)
    end
  end)
end

-- Replaces the buffer's text with `new_text` and sets its line ending as one undo step,
-- applying only the differing lines so point, marks and scroll stay with their text.
-- `record` runs first inside that step.
local function apply_text(buf, new_text, crlf, record, hunks)
  local old = buf:text()
  local old_crlf = core.buf.crlf(buf.id)
  if old == new_text and crlf == old_crlf then return end
  hunks = hunks or diff.lines(old, new_text)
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
    if record then record() end
    for i = #hunks, 1, -1 do
      local h = hunks[i]
      local s = old_off[h[1] - 1]
      local e = old_off[h[1] - 1 + h[2]]
      local ns = new_off[h[3] - 1]
      local ne = new_off[h[3] - 1 + h[4]]
      edit.replace(buf, s, e, string.sub(new_text, ns + 1, ne), { force = true })
    end
    if crlf ~= old_crlf then
      -- As after reading the file, the project's end_of_line setting has the last word.
      core.buf.set_crlf(buf.id, crlf)
      buf:apply_file_properties()
      local final = core.buf.crlf(buf.id)
      core.buf.set_crlf(buf.id, old_crlf)
      local cur = view.current()
      undo.set_crlf(buf, final, cur and cur.buf == buf and cur:point() or buf.saved_point or 0)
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
end

local function read_disk(path)
  local tmp = core.buf.new()
  local ok, err = core.file.load(tmp, path)
  local text = ok and core.buf.read(tmp, 0, core.buf.len(tmp))
  local crlf = ok and core.buf.crlf(tmp)
  core.buf.free(tmp)
  if not ok then return nil, err end
  return text, crlf
end

-- The bytes of a file holding `text`, and back the way reading a file takes them apart:
-- CRLF when every line ends "\r\n", else byte for byte.
local function to_bytes(text, crlf)
  if crlf then return (text:gsub("\n", "\r\n")) end
  return text
end

local function from_bytes(bytes)
  local _, lines = bytes:gsub("\n", "")
  local _, crlf_lines = bytes:gsub("\r\n", "")
  if lines > 0 and lines == crlf_lines then return (bytes:gsub("\r\n", "\n")), true end
  return bytes, false
end

-- Concatenates the chunks of a merge. A chunk without a final newline that gets more
-- text behind it keeps its own line.
local function join(chunks)
  local out, open = {}, false
  for i = 1, #chunks do
    local c = chunks[i]
    if c ~= "" then
      if open then out[#out + 1] = "\n" end
      out[#out + 1] = c
      open = c:sub(-1) ~= "\n"
    end
  end
  return table.concat(out)
end

local function assemble(pieces)
  local chunks = {}
  for i = 1, #pieces do
    local p = pieces[i]
    if p.text then
      chunks[#chunks + 1] = p.text
    else
      if p.choice ~= "theirs" then chunks[#chunks + 1] = p.ours end
      if p.choice ~= "ours" then chunks[#chunks + 1] = p.theirs end
    end
  end
  return join(chunks)
end

-- A merge of the disk's version into the buffer: `base`, `ours` and `theirs` are what
-- diff.merge gets. With one line ending per version they are the texts and the endings are
-- merged on their own (the disk's where only the disk changed them); with mixed endings
-- anywhere they are the files' bytes, so each line keeps its own.
local function prepare(buf, base, base_crlf, disk, disk_crlf)
  local m = {
    buf = buf, ours = buf:text(), base = base, base_crlf = base_crlf,
    disk = disk, disk_crlf = disk_crlf,
    base_side = base, disk_side = disk,
  }
  m.ours_side = m.ours
  local ours_crlf = core.buf.crlf(buf.id)
  if base:find("\r\n", 1, true) or m.ours:find("\r\n", 1, true) or disk:find("\r\n", 1, true) then
    m.bytes = true
    m.base_side = to_bytes(base, base_crlf)
    m.ours_side = to_bytes(m.ours, ours_crlf)
    m.disk_side = to_bytes(disk, disk_crlf)
  else
    -- A file without a line break says nothing about line endings.
    if not disk:find("\n", 1, true) then m.disk_crlf = base_crlf end
    m.crlf = ours_crlf
    if ours_crlf == base_crlf then m.crlf = m.disk_crlf end
  end
  return m
end

-- Puts the merged `result` into the buffer and returns what to say about it. No older
-- state of the text counts as saved afterwards: only the disk's does.
local function take_disk(m, result, st)
  local buf, disk = m.buf, m.disk
  local hunks = diff.lines(m.ours_side, result)
  local n = #hunks
  local merged, crlf = result, m.crlf
  if m.bytes then merged, crlf = from_bytes(result) end
  local old_crlf = core.buf.crlf(buf.id)
  local old = { delta = m.base and delta(m.ours, m.base), crlf = m.base_crlf }
  local new = merged ~= disk and { delta = delta(m.ours, disk), crlf = m.disk_crlf } or nil
  keep_base(buf, disk, m.disk_crlf)
  apply_text(buf, merged, crlf, function()
    disk_step(buf, view.current() and view.current().buf == buf and view.current():point()
      or buf.saved_point or 0, st, old, new)
  end, not m.bytes and hunks or nil)
  local now_crlf = core.buf.crlf(buf.id)
  if merged == disk and (now_crlf == m.disk_crlf or not disk:find("\n", 1, true)) then
    undo.mark_saved(buf)
    buf.base_text = nil
  else
    undo.forget_saved(buf)
  end
  buf:stamp(st)
  set_clash(buf, nil)
  modes.update_mode_line()
  local msg = "Merged " .. n .. " change" .. (n == 1 and "" or "s") .. " from disk"
  if now_crlf ~= old_crlf then
    local name = now_crlf and "CRLF" or (merged:find("\r\n", 1, true) and "mixed" or "LF")
    msg = msg .. "; line endings are now " .. name
  end
  return msg
end

---------------------------------------------------------------------------
-- The clash view
---------------------------------------------------------------------------

local CONTEXT = 3
local NS = "revert_conflict"

-- The open view: { buf, merge, st, pieces, clashes, current, ours_side, disk_side, left,
-- right, frame, snap, co, done = "finish" | "cancel" }.
local active

local function side_of(text)
  return { text = text, off = line_offsets(text) }
end

-- Shows the clash's `count` lines from line `first` of one side with numbered context;
-- `above` rows come before the clash on both sides.
local function show_side(b, side, first, count, above)
  local off = side.off
  local out, len = {}, 0
  local function add(s)
    out[#out + 1] = s
    len = len + #s
  end
  local from = math.max(1, first - CONTEXT)
  for _ = 1, above - (first - from) do add("\n") end
  local function line(i)
    local s = side.text:sub(off[i - 1] + 1, off[i])
    add(string.format("%6d  %s%s", i, s, s:sub(-1) == "\n" and "" or "\n"))
  end
  for i = from, first - 1 do line(i) end
  local start = len
  if count == 0 then add("        (no lines)\n") end
  for i = first, first + count - 1 do line(i) end
  local finish = len
  for i = first + count, math.min(#off, first + count + CONTEXT - 1) do line(i) end
  buffer.with_writable(b, function()
    edit.replace(b, 0, b:len(), table.concat(out), { undo = false, force = true })
  end)
  undo.reset(b)
  decor.set(b, NS, { { start = start, finish = finish, face = "match" } })
end

local function line_count(text)
  local _, n = text:gsub("\n", "")
  if text ~= "" and text:sub(-1) ~= "\n" then n = n + 1 end
  return n
end

local function top_of_views(s)
  local window = require "window"
  for _, win in ipairs(window.all()) do
    local v = win.view
    if v.buf == s.left or v.buf == s.right then
      v:set_point(0)
      v.scroll_line, v.scroll_x = 0, 0
    end
  end
end

local function show_clash(s)
  local c = s.clashes[s.current]
  local above = math.min(CONTEXT, math.max(c.ours_line, c.theirs_line) - 1)
  show_side(s.left, s.ours_side, c.ours_line, line_count(c.ours), above)
  show_side(s.right, s.disk_side, c.theirs_line, line_count(c.theirs), above)
  top_of_views(s)
  echo.show(string.format("Conflict %d/%d, line %d%s (y ours, t theirs, b both, n/p, f finish, c cancel)",
    s.current, #s.clashes, c.ours_line, c.choice and (" [" .. c.choice .. "]") or ""))
end

local function open_view(s)
  local window = require "window"
  s.frame, s.snap = window.frame(), window.snapshot()
  s.left = buffer.new("*Conflict: yours*", { special = true, read_only = true })
  s.right = buffer.new("*Conflict: disk*", { special = true, read_only = true })
  modes.enable_minor(s.left, "revert-conflict-mode")
  modes.enable_minor(s.right, "revert-conflict-mode")
  window.restore({
    dir = "right", ratio = 0.5,
    a = { buf = s.left, point = 0, scroll_line = 0, scroll_x = 0, follow = true, selected = true },
    b = { buf = s.right, point = 0, scroll_line = 0, scroll_x = 0, follow = true },
  })
  if #s.clashes == 0 then
    for b, text in pairs({ [s.left] = s.merge.ours_side, [s.right] = s.merge.disk_side }) do
      buffer.with_writable(b, function()
        edit.replace(b, 0, 0, text, { undo = false, force = true })
      end)
      undo.reset(b)
    end
    top_of_views(s)
    echo.show("Changes from disk: f finish, c cancel")
  else
    s.ours_side, s.disk_side = side_of(s.merge.ours_side), side_of(s.merge.disk_side)
    show_clash(s)
  end
end

-- Gives the frame the view was opened in its windows back and drops the view's buffers.
local function close_view(s)
  local window = require "window"
  local shown = window.frame()
  if s.snap and (s.frame == shown or not s.frame.selected.deleted) then
    if s.frame ~= shown then window.show_frame(s.frame) end
    local snap = window.prune(s.snap)
    if snap then window.restore(snap) end
    if s.frame ~= shown then window.show_frame(shown) end
  end
  if s.left and s.left.alive then buffer.kill(s.left) end
  if s.right and s.right.alive then buffer.kill(s.right) end
end

local function visible(b)
  if not b.alive then return false end
  for _, win in ipairs(require("window").all()) do
    if win.view.buf == b then return true end
  end
  return false
end

-- The command that opened the view waits until a key ends it, or one of its windows or
-- buffers is gone (killed, deleted, switched away), however that happened.
hooks.add("post_event", function()
  local s = active
  if not s or not s.co or require("minibuffer").active() then return end
  if not s.done and s.buf.alive and visible(s.left) and visible(s.right) then return end
  local co = s.co
  s.co = nil
  commands.resume(co)
end)

-- Inside a command: shows the view and applies the choices. Returns true, or nil and
-- "cancelled"; windows are restored and the view is over on every way out.
local function run_session(s)
  active = s
  local ok, err = pcall(function()
    open_view(s)
    s.co = commands.running()
    coroutine.yield()
  end)
  active, s.co = nil, nil
  close_view(s)
  if not ok then error(err, 0) end
  local m = s.merge
  if s.done ~= "finish" or not s.buf.alive or s.buf:text() ~= m.ours then
    if s.buf.alive then set_clash(s.buf, s.st) end
    echo.show("Cancelled: file on disk differs")
    return nil, "cancelled"
  end
  local msg = take_disk(m, assemble(s.pieces), s.st)
  local n = #s.clashes
  if n > 0 then msg = msg .. "; resolved " .. n .. " clash" .. (n == 1 and "" or "es") end
  echo.show(msg)
  return true
end

-- A command of the view; an error in it ends the view.
local function view_command(name, fn, doc)
  commands.define(name, function()
    local s = active
    if not s then
      echo.show("No clash view open")
      return
    end
    local ok, err = pcall(fn, s)
    if not ok then
      s.done = "cancel"
      error(err, 0)
    end
  end, doc)
end

local function choose(choice)
  return function(s)
    local c = s.clashes[s.current]
    if not c then
      echo.show("No clash here: f finishes, c cancels")
      return
    end
    c.choice = choice
    show_clash(s)
  end
end

local function move(delta)
  return function(s)
    if #s.clashes == 0 then return end
    s.current = (s.current - 1 + delta) % #s.clashes + 1
    show_clash(s)
  end
end

view_command("revert_conflict_ours", choose("ours"), "Choose the buffer's text for the current clash")
view_command("revert_conflict_theirs", choose("theirs"), "Choose the disk's text for the current clash")
view_command("revert_conflict_both", choose("both"), "Keep both sides of the current clash, yours first")
view_command("revert_conflict_next", move(1), "Move to the next clash")
view_command("revert_conflict_prev", move(-1), "Move to the previous clash")

view_command("revert_conflict_finish", function(s)
  for _, c in ipairs(s.clashes) do
    if not c.choice then
      echo.show("Choose yours (y), theirs (t) or both (b) for every clash")
      return
    end
  end
  s.done = "finish"
end, "Apply the chosen resolutions to the buffer")

view_command("revert_conflict_cancel", function(s)
  s.done = "cancel"
end, "Close the clash view and leave the buffer as it was")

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

---------------------------------------------------------------------------
-- Merging a file into its buffer
---------------------------------------------------------------------------

function M.merge_file(buf, interactive)
  local base = buf.base_text
  if base == false or (base == nil and buf:len() > vars.get("revert_conflict_max_bytes")) then
    return nil, "unavailable"
  end
  local base_crlf = buf.base_crlf
  if not base then base, base_crlf = buf:text(), core.buf.crlf(buf.id) end
  -- Before reading, so that a change made while reading shows up as one.
  local st = core.file.stat(buf.path)
  if not st then return nil, "deleted" end
  if st.is_dir then return nil, "is_dir" end
  local disk, disk_crlf = read_disk(buf.path)
  if not disk then return nil, disk_crlf end
  if disk == base and disk_crlf == base_crlf then
    buf:stamp(st)
    set_clash(buf, nil)
    return "same"
  end
  local m = prepare(buf, base, base_crlf, disk, disk_crlf)
  local pieces, conflicts = diff.merge(m.base_side, m.ours_side, m.disk_side)
  local review = vars.get("revert_conflict") == "diff"
  if conflicts == 0 and not review then
    echo.show(take_disk(m, assemble(pieces), st))
    return true
  end
  if not interactive then return nil, conflicts > 0 and "clash" or "changed" end
  if active then return nil, "busy" end
  local clashes = {}
  for i = 1, #pieces do
    if not pieces[i].text then clashes[#clashes + 1] = pieces[i] end
  end
  return run_session({ buf = buf, merge = m, st = st, pieces = pieces, clashes = clashes, current = 1 })
end

commands.define("resolve_revert_conflict", function()
  local buf = buffer.current()
  if not buf.path or buf.special then
    echo.show("This buffer visits no file")
    return
  end
  if active then
    echo.show("A clash view is already open")
    return
  end
  local state = buf:disk_state()
  if state ~= "changed" then
    echo.show(state == "deleted" and "File " .. buf.path .. " was deleted on disk"
      or "The file on disk has not changed")
    return
  end
  local ok, err
  if buf:is_dirty() then
    ok, err = M.merge_file(buf, true)
  else
    ok, err = M.reload(buf)
    if ok then echo.show("Reverted " .. buf.path) end
  end
  if not ok and err ~= "cancelled" then
    echo.error("Cannot merge " .. buf.path .. ": "
      .. (err == "unavailable" and "too large; save to choose" or tostring(err)))
  end
end, "Merge the file's changes on disk into the modified buffer, choosing where they clash")

-- A check on focus or on the timer: merges what does not clash once the user paused, and
-- only reports the rest, and files too large to merge between two keystrokes. It never
-- opens the view.
local function report(buf, st, clash)
  set_clash(buf, st)
  echo.show(buf.name .. " changed on disk" .. (clash and " and clashes with your changes" or "")
    .. "; M-x resolve_revert_conflict" .. (buf:is_dirty() and ", or save" or ""))
end

local function seen(buf, st)
  local clash = buf.disk_clash
  return clash and clash.mtime_ns == st.mtime_ns and clash.size == st.size
end

-- Returns what the check cost, in bytes of reloading.
local function check_modified(buf, st)
  local macro = package.loaded["cmd.macro"]
  if (macro and macro.recording())
      or (buf.edited_at and core.sys.now() - buf.edited_at < QUIET_MS) then
    return 0
  end
  if st.size > MERGE_BYTES or buf:len() > MERGE_BYTES or buf:line_count() > MERGE_LINES then
    report(buf, st)
    return 0
  end
  local ok, err = M.merge_file(buf, false)
  if not ok and (err == "clash" or err == "changed") then report(buf, st, err == "clash") end
  return 4 * st.size
end

-- Looks after one buffer; `room` is what this event may still cost. Returns the cost, or
-- nil when the buffer has to wait for the next event.
local function check(buf, room)
  if buf.dired then
    -- A wdired buffer is being edited; only a plain listing is re-read.
    if buf.major_mode ~= "dired-mode" then return 0 end
    local st = core.file.stat(buf.dired.dir)
    if st and st.mtime_ns ~= buf.dired_mtime then
      buf.dired_mtime = st.mtime_ns
      require("dired").refresh(buf)
    end
    return 0
  end
  if not buf.path or buf.special then return 0 end
  local state, st = buf:disk_state()
  if state == "deleted" then
    if not buf.disk_reported then
      buf.disk_reported = true
      echo.show("File " .. buf.path .. " was deleted on disk")
    end
    return 0
  end
  buf.disk_reported = nil
  if state == "same" then
    set_clash(buf, nil)
    return 0
  end
  if st.is_dir or seen(buf, st) then return 0 end
  local dirty = buf:is_dirty()
  if dirty and vars.get("revert_conflict") == "ask" then return 0 end
  local need = dirty and 4 * st.size or st.size -- beyond BACKGROUND_BYTES it is only reported
  if need <= BACKGROUND_BYTES and need > room then return nil end
  if dirty then return check_modified(buf, st) end
  if st.size > BACKGROUND_BYTES or buf:len() > BACKGROUND_BYTES then
    report(buf, st)
    return 0
  end
  local ok, err = M.reload(buf)
  if ok then
    buf.reload_failed = nil
    echo.show("Reverted " .. buf.path)
  elseif buf.reload_failed ~= st.mtime_ns then
    buf.reload_failed = st.mtime_ns
    echo.error("Cannot revert " .. buf.path .. ": " .. tostring(err))
  end
  return ok and st.size or 0
end

local continuing

-- One event's work; what does not fit is left to the next one.
function M.check_all()
  -- A suspended command or running macro may hold positions in any buffer.
  local macro = package.loaded["cmd.macro"]
  if not vars.get("auto_revert_mode") or commands.busy() or (macro and macro.running()) then
    return
  end
  local room = BACKGROUND_BYTES
  for _, buf in ipairs(buffer.list()) do
    if buf.alive then
      local cost = check(buf, room)
      if cost then
        room = room - cost
      elseif not continuing then
        continuing = timer.after(1, function()
          continuing = nil
          M.check_all()
        end)
      end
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
