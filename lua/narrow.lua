-- narrow: per-buffer narrowing (C-x n n / C-x n w) synced to C3 views.
--
-- API
--   narrow.active(buf) -> bool
--   narrow.bounds(buf) -> lo, hi             0, buf:len() when not narrowed
--   narrow.line_bounds(buf) -> first, last   0-based logical lines of lo and hi
--   narrow.narrow(buf, start, finish)        activates narrowing with marker-tracked bounds
--   narrow.widen(buf) -> bool                clears narrowing and releases markers
--
-- Markers follow Emacs rules: start has advance = false (inserts at lo stay inside),
-- finish has advance = true (inserts at hi expand the narrowed region).
-- Commands: narrow_to_region (C-x n n), widen (C-x n w).
local core = require "core"
local edit = require "edit"
local hooks = require "hooks"
local modes = require "modes"
local commands = require "commands"
local buffer = require "buffer"
local view = require "view"
local echo = require "echo"

local M = {}

-- buf -> { start = marker, finish = marker } (weak keys)
local states = setmetatable({}, { __mode = "k" })
-- v -> { buf, active, lo, hi } (weak keys)
local synced = setmetatable({}, { __mode = "k" })

local function clamp(x, lo, hi)
  if x < lo then return lo end
  if x > hi then return hi end
  return x
end

function M.active(buf)
  return buf ~= nil and states[buf] ~= nil
end

function M.bounds(buf)
  if not buf then return 0, 0 end
  local len = buf:len()
  local st = states[buf]
  if not st then return 0, len end
  local lo = clamp(st.start.pos, 0, len)
  local hi = clamp(st.finish.pos, lo, len)
  return lo, hi
end

function M.line_bounds(buf)
  if not buf then return 0, 0 end
  local lo, hi = M.bounds(buf)
  return buf:byte_to_line(lo), buf:byte_to_line(hi)
end

local function live_views_for(buf)
  local list = {}
  local seen = {}
  local function add(v)
    if v and v.buf == buf and not seen[v] then
      seen[v] = true
      list[#list + 1] = v
    end
  end
  local winmod = package.loaded.window
  local list_fn = winmod and (winmod.all or winmod.list)
  if winmod and winmod.current and winmod.current() and list_fn then
    for _, w in ipairs(list_fn()) do add(w.view) end
  end
  add(view.current())
  return list
end

local function sync_view(v, force, push_first)
  local buf = v.buf
  local active = M.active(buf)
  local lo, hi
  if active then
    lo, hi = M.bounds(buf)
  else
    lo, hi = 0, -1
  end
  local c = synced[v]
  if not force and c and c.buf == buf and c.active == active and c.lo == lo and c.hi == hi then
    return
  end
  if active then
    if push_first then v:push() end
    core.ui.set_narrow(v.id, lo, hi)
  else
    core.ui.set_narrow(v.id, 0, nil)
  end
  synced[v] = { buf = buf, active = active, lo = lo, hi = hi }
end

local function clamp_view(v, lo, hi, first_line, last_line)
  local pt = v:point()
  local active = v.mark_active
  if pt < lo or pt > hi then
    pt = clamp(pt, lo, hi)
    v:set_point(pt)
  end
  local mk = v:raw_mark()
  if mk < lo or mk > hi then
    local cmk = clamp(mk, lo, hi)
    if active and cmk ~= pt then
      v:set_mark(cmk, active == true)
    else
      v._mark.pos = cmk
      v:deactivate_mark()
    end
  elseif active and mk == pt then
    v:deactivate_mark()
  end
  local vis = math.max(1, v:visible_lines())
  if v.scroll_line < first_line or v.scroll_line > last_line then
    v.scroll_line = first_line
    v.scroll_row_byte = 0
    v.scroll_y_px = 0
  elseif v.scroll_line > first_line and (last_line - v.scroll_line + 1) < vis then
    v.scroll_line = math.max(first_line, last_line - vis + 1)
    v.scroll_row_byte = 0
    v.scroll_y_px = 0
  end
end

local function release_state(buf)
  local st = states[buf]
  if not st then return false end
  states[buf] = nil
  edit.release(st.start)
  edit.release(st.finish)
  return true
end

function M.narrow(buf, start, finish)
  local len = buf:len()
  local s = clamp(start, 0, len)
  local e = clamp(finish, 0, len)
  if s > e then s, e = e, s end
  release_state(buf)
  states[buf] = {
    start = edit.marker(buf, s, false),
    finish = edit.marker(buf, e, true),
  }
  local first_line, last_line = buf:byte_to_line(s), buf:byte_to_line(e)
  for _, v in ipairs(live_views_for(buf)) do
    clamp_view(v, s, e, first_line, last_line)
    sync_view(v, true)
    v:invalidate()
  end
  modes.update_mode_line()
end

function M.widen(buf)
  if not release_state(buf) then return false end
  for _, v in ipairs(live_views_for(buf)) do
    sync_view(v, true)
    v:invalidate()
  end
  modes.update_mode_line()
  return true
end

-- Widen before edit.reset_markers (called by buffer:load on reload/revert).
local orig_reset_markers = edit.reset_markers
edit.reset_markers = function(buf)
  M.widen(buf)
  return orig_reset_markers(buf)
end

hooks.add("buffer_killed", function(buf)
  release_state(buf)
end)

hooks.add("view_before_sync", function(v)
  sync_view(v)
end)

hooks.add("view_buffer_changed", function(v, buf, _old)
  synced[v] = nil
  if M.active(buf) then
    local lo, hi = M.bounds(buf)
    local first_line, last_line = buf:byte_to_line(lo), buf:byte_to_line(hi)
    clamp_view(v, lo, hi, first_line, last_line)
    -- Push before set_narrow so C3 validates bounds against the new buffer.
    sync_view(v, true, true)
  else
    sync_view(v, true)
  end
end)

hooks.add("view_destroyed", function(v)
  synced[v] = nil
end)

modes.define_segment("narrow", "right", 60, function(v)
  return M.active(v.buf) and "Narrow" or nil
end)

commands.define("narrow_to_region", function()
  local buf, v = buffer.current(), view.current()
  local s, e = v:selection()
  if not s then
    if not buf._mark_ever_set then
      echo.show("Mark not set")
      return
    end
    s, e = v:raw_mark(), v:point()
    if s > e then s, e = e, s end
  end
  M.narrow(buf, s, e)
  v:deactivate_mark()
end, "Restrict editing and display to the active region")

commands.define("widen", function()
  local buf = buffer.current()
  if M.widen(buf) then
    local v = view.current()
    if v and v.buf == buf then v:ensure_visible() end
  end
end, "Remove narrowing restrictions from the current buffer")

return M
