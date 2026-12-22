-- which_key: transient *which-key* list of the child bindings of a pending prefix.
--
-- Variable
--   which_key_delay   seconds a prefix must stay pending before the list appears (default 1.0);
--                     false disables which-key
-- Behaviour
--   When keymap.pending() is set and no key arrives for which_key_delay seconds, the child
--   bindings of all active maps for that prefix (shadowing respected, as keymap.active_bindings)
--   are shown with their command names in a read-only special buffer *which-key*, in a window
--   at the bottom of the frame without selecting it. The window is sized to its lines like
--   *Completions*, and its layout, points and scroll are restored exactly when it closes.
--   The list disappears on the next key or text event, on C-g, or on a mouse press; the event
--   is always passed on to keymap/mouse unchanged. It also works while a minibuffer is open
--   (the minibuffer overlay map and the global maps are active there).
--   This module hooks keymap.handle and mouse.handle once when required (lua/bindings.lua).
local buffer = require "buffer"
local core = require "core"
local edit = require "edit"
local hooks = require "hooks"
local keymap = require "keymap"
local mouse = require "mouse"
local timer = require "timer"
local vars = require "vars"
local window = require "window"

local M = {}

local NAME = "*which-key*"
local FIRST_LINE = 2 -- buffer line of the first binding row

vars.define("which_key_delay", {
  default = 1.0,
  validate = function(v)
    if v == false then return true end
    if type(v) ~= "number" or v ~= v or v < 0 or v == math.huge then
      return nil, "must be a number >= 0 or false"
    end
    return true
  end,
  doc = "Seconds a prefix key must stay pending before which-key shows its bindings; false disables it.",
})

-- { buf, win, prefix, kept = scroll state of the window the list was taken from, rows = count }
local shown = nil
local armed = nil -- timer handle for the current pending prefix
local armed_prefix = nil

local function visible()
  return shown ~= nil and not shown.win.deleted and shown.win.view.buf == shown.buf
end

local function cancel_timer()
  if armed then
    timer.cancel(armed)
    armed = nil
    armed_prefix = nil
  end
end

function M.hide()
  cancel_timer()
  local s = shown
  if not s then return end
  shown = nil
  if not s.win.deleted and s.win.view.buf == s.buf then window.quit_window(s.win) end
  if s.buf.alive then buffer.kill(s.buf) end
  local kept = s.kept
  local view = not kept.win.deleted and kept.win.view
  if view and view.buf == kept.buf and view:point() == kept.point then
    view.scroll_line, view.scroll_x, view.follow = kept.scroll_line, kept.scroll_x, kept.follow
  end
end

-- Rows are the active bindings whose key sequence extends the prefix.
local function child_rows(prefix)
  local bindings = keymap.active_bindings()
  local head = prefix .. " "
  local rows = {}
  for i = 1, #bindings do
    local b = bindings[i]
    if b.keys:sub(1, #head) == head then
      rows[#rows + 1] = {
        keys = b.keys,
        cmd = type(b.cmd) == "string" and b.cmd or "<function>",
      }
    end
  end
  return rows
end

local function fill(buf, text)
  edit.replace(buf, 0, buf:len(), text, { undo = false, force = true })
end

-- Sizes the window display_buffer split off (below its sibling) to the lines it shows.
local function fit(s)
  local win, qr = s.win, s.win.quit_restore
  local node = win.parent
  if not (qr and qr.kind == "window" and node and node.b == win and node.a.view) then return end
  if not win.rect then window.layout() end
  local m = core.ui.metrics()
  local total = node.a.rect.h + win.rect.h
  local want = (FIRST_LINE + s.rows) * m.line_h + 2 * vars.get("ui.pad_y") + m.mode_h
  local ratio = math.max(0.5, (total - want) / total)
  if ratio ~= node.ratio then
    node.ratio = ratio
    window.layout()
  end
end

local function show(prefix)
  local rows = child_rows(prefix)
  if #rows == 0 then return end
  local key_w = 0
  for i = 1, #rows do
    if #rows[i].keys > key_w then key_w = #rows[i].keys end
  end
  local lines = { prefix .. ":", "" }
  for i = 1, #rows do
    local r = rows[i]
    lines[#lines + 1] = "  " .. r.keys .. string.rep(" ", key_w - #r.keys + 2) .. r.cmd
  end
  M.hide()
  local from = window.current()
  if #window.list() > 1 then from = window.next(from) end
  local view = from.view
  local kept = {
    win = from, buf = view.buf, point = view:point(),
    scroll_line = view.scroll_line, scroll_x = view.scroll_x, follow = view.follow,
  }
  local buf = buffer.get_or_create(NAME, { special = true, read_only = true })
  buf.special = true
  buf.read_only = true
  fill(buf, table.concat(lines, "\n"))
  local win = window.display_buffer(buf)
  shown = { buf = buf, win = win, prefix = prefix, kept = kept, rows = #rows }
  fit(shown)
end

local function schedule()
  cancel_timer()
  local delay = vars.get("which_key_delay")
  if delay == false or delay == nil then return end
  local prefix = keymap.pending()
  if not prefix then return end
  if type(delay) ~= "number" or delay ~= delay or delay < 0 then return end
  armed_prefix = prefix
  armed = timer.after(delay * 1000, function()
    armed = nil
    armed_prefix = nil
    if keymap.pending() ~= prefix then return end
    if vars.get("which_key_delay") == false then return end
    show(prefix)
  end)
end

local orig_key_handle = keymap.handle
keymap.handle = function(ev)
  M.hide()
  local result = orig_key_handle(ev)
  schedule()
  return result
end

local orig_mouse_handle = mouse.handle
mouse.handle = function(ev)
  if ev.kind == core.EV.MOUSE_DOWN or ev.kind == core.EV.MOUSE_UP then
    M.hide()
  end
  return orig_mouse_handle(ev)
end

hooks.add("window_buffer_hidden", function(buf)
  if shown and shown.buf == buf and not visible() then M.hide() end
end)

hooks.add("buffer_killed", function(buf)
  if shown and shown.buf == buf then
    shown = nil
    cancel_timer()
  end
end)

return M
