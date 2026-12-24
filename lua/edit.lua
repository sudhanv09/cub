-- edit: the only module that mutates text. Records undo, keeps markers in
-- place and runs the change hooks.
--
-- API
--   edit.insert(buf, pos, text, opts?) -> end_pos
--   edit.delete(buf, start, finish, opts?) -> removed_text
--   edit.replace(buf, start, finish, text, opts?) -> end_pos
--   edit.replace_changed(buf, start, finish, text, opts?)
--       as replace, but touches only what differs between its first and last changed character,
--       so that points and markers in the rest stay where they are
--   opts.undo == false skips undo recording (used by the undo module itself)
--   edit.marker(buf, pos, advance?) -> m      m.pos follows every edit; with advance=true an
--                                              insertion exactly at m.pos moves it to the end
--   edit.release(m)                           stops tracking m (m.pos is left as it was)
--   edit.reset_markers(buf)                   moves every marker of buf to 0; called by
--                                              buffer:load, which replaces the whole text
--   edit.protect(buf, start, finish) -> h     read-only range [start, finish) tracked by markers;
--                                              an insert strictly inside it or a delete overlapping
--                                              it raises "Text is read-only" (inserting at either
--                                              boundary is allowed); opts.force and
--                                              opts.undo == false (undo/redo replaying history)
--                                              bypass protection
--   opts.force / opts.allow_outside_narrow     bypass narrowing checks (used by save hooks,
--                                              recovery, and forced special-buffer updates).
--                                              opts.undo == false does NOT bypass narrowing.
--   edit.unprotect(h) / edit.unprotect_all(buf)
--   edit.set_guard(fn)                         fn(buf) runs before every change that records
--                                              undo; it may prompt (commands are coroutines),
--                                              and an error from it cancels the change
--   edit.check_guard(buf)                      runs the guard ahead of changes made with
--                                              opts.undo == false (undo, redo)
-- Empty edits (empty insert text, start == finish delete) do nothing: no hooks, no undo entry.
-- Markers are held weakly: one nobody references any more is dropped by the GC.
-- Marker rules for an insert of n bytes at pos: m.pos > pos moves by +n; m.pos == pos moves
-- only if m.advance. For a delete of [s, e): m.pos >= e moves by -(e - s); s < m.pos < e
-- collapses to s. Markers are updated before after_change runs.
-- Hooks: before_change(buf, start, finish), after_change(buf, start, new_finish, old_len)
-- replace is a delete followed by an insert, so it runs the hooks of both.
-- buf.gen increases on every change to the text (also bumped by buffer:load), so caches
-- (view:sync) can tell whether the text changed.
local core = require "core"
local hooks = require "hooks"
local quit = require "quit"

local cbuf = core.buf

local M = {}

-- buf -> set of markers (weak keys); the outer table is weak so buffers can be collected.
local marker_sets = setmetatable({}, { __mode = "k" })
-- buf -> array of protected ranges { start = marker, finish = marker }; weak keys. The list
-- keeps markers (and so the buffer) alive, so buffer_killed clears it explicitly.
local protect_sets = setmetatable({}, { __mode = "k" })

hooks.add("buffer_killed", function(buf)
  M.unprotect_all(buf)
end)

local guard

function M.set_guard(fn) guard = fn end

function M.check_guard(buf)
  if guard then guard(buf) end
end

local undo_mod
local function record(buf, kind, pos, text, opts)
  if opts and opts.undo == false then return end
  -- Lazy once: undo applies its inverse edits through this module.
  if not undo_mod then undo_mod = require "undo" end
  undo_mod.record(buf, kind, pos, text, opts)
end

local function check_writable(buf, opts)
  if buf.read_only and not (opts and opts.force) and not buf._writable_depth then
    error("Buffer is read-only", 0)
  end
end

-- Narrowing restricts ALL mutations (including undo/redo with opts.undo == false) unless
-- bypassed explicitly with opts.force or opts.allow_outside_narrow.
local function check_narrow(buf, opts, insert_pos, del_s, del_e)
  if opts and (opts.force or opts.allow_outside_narrow) then return end
  local narrow = package.loaded.narrow
  if not (narrow and narrow.active and narrow.active(buf)) then return end
  local lo, hi = narrow.bounds(buf)
  if insert_pos then
    if insert_pos < lo or insert_pos > hi then
      error("Text is outside the narrowed part", 0)
    end
  else
    if del_s > del_e then del_s, del_e = del_e, del_s end
    if del_s < lo or del_e > hi then
      error("Text is outside the narrowed part", 0)
    end
  end
end

-- Drop protected ranges that collapsed to empty after a delete (e.g. forced or undo/redo).
local function drop_empty_protections(buf)
  local list = protect_sets[buf]
  if not list then return end
  for i = #list, 1, -1 do
    local r = list[i]
    if r.start.pos >= r.finish.pos then
      table.remove(list, i)
      M.release(r.start)
      M.release(r.finish)
    end
  end
  if #list == 0 then protect_sets[buf] = nil end
end

-- Undo and redo apply inverse edits with opts.undo == false; they must be able to revert
-- history recorded before a range was protected, so that flag also bypasses protection.
local function check_unprotected(buf, opts, insert_pos, del_s, del_e)
  if opts and (opts.force or opts.undo == false) then return end
  local list = protect_sets[buf]
  if not list then return end
  if insert_pos then
    for i = 1, #list do
      local r = list[i]
      local s, e = r.start.pos, r.finish.pos
      if s < e and insert_pos > s and insert_pos < e then
        error("Text is read-only", 0)
      end
    end
  else
    for i = 1, #list do
      local r = list[i]
      local s, e = r.start.pos, r.finish.pos
      if s < e and del_s < e and s < del_e then
        error("Text is read-only", 0)
      end
    end
  end
end

local function do_insert(buf, pos, text, opts)
  local n = #text
  hooks.run("before_change", buf, pos, pos)
  cbuf.insert(buf.id, pos, text)
  buf.gen = (buf.gen or 0) + 1
  record(buf, "insert", pos, text, opts)
  local set = marker_sets[buf]
  if set then
    for m in pairs(set) do
      if m.pos > pos or (m.pos == pos and m.advance) then m.pos = m.pos + n end
    end
  end
  hooks.run("after_change", buf, pos, pos + n, 0)
  return pos + n
end

function M.insert(buf, pos, text, opts)
  if #text == 0 then return pos end
  check_writable(buf, opts)
  check_narrow(buf, opts, pos)
  check_unprotected(buf, opts, pos)
  if guard and not (opts and opts.undo == false) then guard(buf) end
  local was = quit.close(true)
  local ok, res = pcall(do_insert, buf, pos, text, opts)
  quit.reopen(was)
  if not ok then error(res, 0) end
  return res
end

local function do_delete(buf, s, e, opts)
  hooks.run("before_change", buf, s, e)
  local removed = cbuf.read(buf.id, s, e - s)
  cbuf.delete(buf.id, s, e)
  buf.gen = (buf.gen or 0) + 1
  record(buf, "delete", s, removed, opts)
  local set = marker_sets[buf]
  if set then
    local len = e - s
    for m in pairs(set) do
      if m.pos >= e then
        m.pos = m.pos - len
      elseif m.pos > s then
        m.pos = s
      end
    end
  end
  drop_empty_protections(buf)
  hooks.run("after_change", buf, s, s, e - s)
  return removed
end

function M.delete(buf, s, e, opts)
  if s == e then return "" end
  check_writable(buf, opts)
  check_narrow(buf, opts, nil, s, e)
  check_unprotected(buf, opts, nil, s, e)
  if guard and not (opts and opts.undo == false) then guard(buf) end
  local was = quit.close(true)
  local ok, res = pcall(do_delete, buf, s, e, opts)
  quit.reopen(was)
  if not ok then error(res, 0) end
  return res
end

function M.replace(buf, s, e, text, opts)
  if s ~= e or #text > 0 then
    check_narrow(buf, opts, nil, s, e)
  end
  M.delete(buf, s, e, opts)
  return M.insert(buf, s, text, opts)
end

function M.replace_changed(buf, s, e, text, opts)
  local old = buf:read(s, e - s)
  if old == text then return end
  local most = math.min(#old, #text)
  local head, tail = 0, 0
  while head < most and old:byte(head + 1) == text:byte(head + 1) do head = head + 1 end
  while tail < most - head and old:byte(#old - tail) == text:byte(#text - tail) do tail = tail + 1 end
  -- Never through the middle of a character.
  local function inside(str, at)
    local b = str:byte(at)
    return b ~= nil and b >= 0x80 and b < 0xC0
  end
  while head > 0 and (inside(old, head + 1) or inside(text, head + 1)) do head = head - 1 end
  while tail > 0 and (inside(old, #old - tail + 1) or inside(text, #text - tail + 1)) do tail = tail - 1 end
  M.replace(buf, s + head, e - tail, text:sub(head + 1, #text - tail), opts)
end

function M.marker(buf, pos, advance)
  local m = { buf = buf, pos = pos, advance = advance and true or false }
  local set = marker_sets[buf]
  if not set then
    set = setmetatable({}, { __mode = "k" })
    marker_sets[buf] = set
  end
  set[m] = true
  return m
end

function M.release(m)
  local set = marker_sets[m.buf]
  if set then set[m] = nil end
end

function M.reset_markers(buf)
  M.unprotect_all(buf)
  local set = marker_sets[buf]
  if set then
    for m in pairs(set) do m.pos = 0 end
  end
end

function M.protect(buf, start, finish)
  -- The start marker advances: an insert at the start stays before the range. The finish
  -- marker does not: an insert at the end stays after it.
  local r = {
    start = M.marker(buf, start, true),
    finish = M.marker(buf, finish),
  }
  local list = protect_sets[buf]
  if not list then
    list = {}
    protect_sets[buf] = list
  end
  list[#list + 1] = r
  return r
end

function M.unprotect(h)
  local buf = h and h.start and h.start.buf
  local list = buf and protect_sets[buf]
  if not list then return end
  for i = 1, #list do
    if list[i] == h then
      table.remove(list, i)
      if #list == 0 then protect_sets[buf] = nil end
      M.release(h.start)
      M.release(h.finish)
      return
    end
  end
end

function M.unprotect_all(buf)
  local list = protect_sets[buf]
  if not list then return end
  protect_sets[buf] = nil
  for i = 1, #list do
    M.release(list[i].start)
    M.release(list[i].finish)
  end
end

return M
