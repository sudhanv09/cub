-- edit: the only module that mutates text. Records undo, keeps markers in
-- place and runs the change hooks.
--
-- API
--   edit.insert(buf, pos, text, opts?) -> end_pos
--   edit.delete(buf, start, finish, opts?) -> removed_text
--   edit.replace(buf, start, finish, text, opts?) -> end_pos
--   opts.undo == false skips undo recording (used by the undo module itself)
--   edit.marker(buf, pos, advance?) -> m      m.pos follows every edit; with advance=true an
--                                              insertion exactly at m.pos moves it to the end
--   edit.release(m)                           stops tracking m (m.pos is left as it was)
--   edit.reset_markers(buf)                   moves every marker of buf to 0; called by
--                                              buffer:load, which replaces the whole text
--   edit.protect(buf, start, finish) -> h     read-only range [start, finish) tracked by markers;
--                                              an insert strictly inside it or a delete overlapping
--                                              it raises "Text is read-only" (inserting at either
--                                              boundary is allowed); opts.force bypasses it
--   edit.unprotect(h) / edit.unprotect_all(buf)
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

local cbuf = core.buf

local M = {}

-- buf -> set of markers (weak keys); the outer table is weak so buffers can be collected.
local marker_sets = setmetatable({}, { __mode = "k" })

local function record(buf, kind, pos, text, opts)
  if opts and opts.undo == false then return end
  -- Lazy: undo applies its inverse edits through this module.
  require("undo").record(buf, kind, pos, text)
end

local function check_writable(buf, opts)
  if buf.read_only and not (opts and opts.force) and not buf._writable_depth then
    error("Buffer is read-only", 3)
  end
end

function M.insert(buf, pos, text, opts)
  local n = #text
  if n == 0 then return pos end
  check_writable(buf, opts)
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

function M.delete(buf, s, e, opts)
  if s == e then return "" end
  check_writable(buf, opts)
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
  hooks.run("after_change", buf, s, s, e - s)
  return removed
end

function M.replace(buf, s, e, text, opts)
  M.delete(buf, s, e, opts)
  return M.insert(buf, s, text, opts)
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
  local set = marker_sets[buf]
  if set then
    for m in pairs(set) do m.pos = 0 end
  end
end

function M.protect(buf, start, finish)
  error("edit.protect: not implemented (0.4 Wave 1)", 2)
end

function M.unprotect(h) end
function M.unprotect_all(buf) end

return M
