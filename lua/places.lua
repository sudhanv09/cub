-- places: lists of places in files (*Grep*, *Occur*, *Compile*), one line each, and what
-- is done with them: visit, preview, next, previous, run again, quit.
--
-- Commands
--   next_error       M-g M-n, C-x `   visit the next place of the list used last, from any
--                                     buffer (N: the Nth further)
--   previous_error   M-g M-p          the previous one
-- In a list (name_visit, name_preview, name_next, name_prev, name_rerun, name_quit):
--   RET visit in another window, C-o show it there and stay, n / p next / previous entry
--   (wrapping), g run again, q close the window
--
-- API
--   places.list(name, spec) -> keymap       defines the name_* commands
--       spec.mode, spec.title
--       spec.entries(buf) -> { [line] = entry } | nil, lines 0-based
--       spec.locate(buf, line, column) -> { buf = b | path = p, pos = function(b) -> byte,
--                                           shown = function(b)? }  | nil
--           where the place on that line is; `column` is point's, 0 from next_error. Says
--           itself why when there is none
--       spec.rerun(buf)
--   places.used(buf)        buf is the list next_error works on from now
local buffer = require "buffer"
local commands = require "commands"
local echo = require "echo"
local keymap = require "keymap"
local view = require "view"
local window = require "window"

local M = {}

local lists = {}  -- major mode -> spec
local recent = {} -- list buffers, the one used last at the end

function M.used(buf)
  for i = #recent, 1, -1 do
    if recent[i] == buf or not recent[i].alive then table.remove(recent, i) end
  end
  recent[#recent + 1] = buf
end

-- The list the current window shows: buffer, view, point's line, its entry, its spec.
local function context()
  local buf, v = buffer.current(), view.current()
  local spec = buf and lists[buf.major_mode]
  if not spec or not v or v.buf ~= buf then return nil end
  local line = buf:byte_to_line(math.min(v:point(), buf:len()))
  local entries = spec.entries(buf)
  return buf, v, line, entries and entries[line], spec
end

local function window_showing(buf)
  local current = window.current()
  if current.view.buf == buf then return current end
  for _, w in ipairs(window.list()) do
    if w.view.buf == buf then return w end
  end
end

-- Shows a located place: in the window that has it, else in another one when the list is
-- the current window, else here. `stay` leaves the list selected.
local function show(at, stay)
  local from = window.current()
  local other = lists[from.view.buf.major_mode] ~= nil
  local target = at.buf or buffer.find_by_path(at.path)
  local win = target and window_showing(target)
  if target and not win then
    if other then
      win = window.display_buffer(target, { select = false })
    else
      from.view:set_buffer(target)
      buffer.set_current(target)
      win = from
    end
  elseif not target then
    target = require("cmd.files").visit(at.path, other)
    if not target then return end
    win = window.current()
  end
  if not win or not win.view then return end
  local buf = win.view.buf
  win.view:set_point(at.pos(buf))
  win.view:ensure_visible()
  window.select(stay and from or win)
  if at.shown then at.shown(buf) end
end

local function visit(buf, spec, line, column, stay)
  local at = spec.locate(buf, line, column)
  if not at then return end
  buf.place_line = line
  M.used(buf)
  show(at, stay)
end

-- The nearest line with an entry after `line` in direction dir; with `wrap`, around.
local function entry_line(buf, entries, line, dir, wrap)
  local n = buf:line_count()
  local i = line
  for _ = 1, n do
    i = i + dir
    if i < 0 or i >= n then
      if not wrap then return nil end
      i = i % n
    end
    if entries[i] then return i end
  end
end

local function step(dir)
  local buf, v, line, _, spec = context()
  if not buf then return end
  local entries = spec.entries(buf)
  local target = entries and entry_line(buf, entries, line, dir, true)
  if target then
    M.used(buf)
    v:set_point(buf:line_to_byte(target))
    v:ensure_visible()
  end
end

local function here(stay)
  local buf, v, line, entry, spec = context()
  if not buf then return end
  if not entry then return echo.show(spec.none) end
  visit(buf, spec, line, v:point() - buf:line_to_byte(line), stay)
end

local function error_step(n)
  while recent[1] and not recent[#recent].alive do table.remove(recent) end
  local buf = recent[#recent]
  local spec = buf and lists[buf.major_mode]
  local entries = spec and spec.entries(buf)
  if not entries then return echo.show("No list of places") end
  local line = buf.place_line or -1
  if line >= buf:line_count() then line = -1 end
  local target
  for _ = 1, math.abs(n) do
    local next = entry_line(buf, entries, target or line, n > 0 and 1 or -1, false)
    if not next then break end
    target = next
  end
  if n == 0 then target = entries[line] and line end
  if not target then
    return echo.show(n < 0 and "No previous place in " .. buf.name
      or "No further place in " .. buf.name)
  end
  -- The list follows, wherever it is shown.
  local pos = buf:line_to_byte(target)
  buf.saved_point = pos
  for _, w in ipairs(window.list()) do
    if w.view.buf == buf then
      w.view:set_point(pos)
      w.view:ensure_visible()
    end
  end
  visit(buf, spec, target, 0)
end

commands.define("next_error", function() error_step(commands.numeric_prefix(1)) end,
  "Visit the next place of the *Grep*, *Occur* or *Compile* list used last")
commands.define("previous_error", function() error_step(-commands.numeric_prefix(1)) end,
  "Visit the previous place of the list used last")

function M.list(name, spec)
  lists[spec.mode] = spec
  spec.none = spec.none or "No " .. name .. " entry on this line"
  local t = spec.title
  local map = keymap.new()
  for _, c in ipairs {
    { "visit", "enter", "Visit the " .. t .. " entry on this line", function() here(false) end },
    { "preview", "C-o", "Show the " .. t .. " entry on this line and stay in the list",
      function() here(true) end },
    { "next", "n", "Move to the next " .. t .. " entry", function() step(1) end },
    { "prev", "p", "Move to the previous " .. t .. " entry", function() step(-1) end },
    { "rerun", "g", "Run " .. t .. " again", function()
      local buf, _, _, _, s = context()
      if buf then
        M.used(buf)
        s.rerun(buf)
      end
    end },
    { "quit", "q", "Close the " .. t .. " window", function()
      local buf = buffer.current()
      if not buf or not lists[buf.major_mode] then
        return echo.show("Not in " .. spec.article .. " " .. t .. " buffer")
      end
      window.quit_window()
    end },
  } do
    commands.define(name .. "_" .. c[1], c[4], c[3])
    keymap.bind(map, c[2], name .. "_" .. c[1])
  end
  return map
end

return M
