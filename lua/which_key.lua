-- which_key: transient *which-key* list of the child bindings of a pending prefix.
--
-- Variable
--   which_key_delay   seconds a prefix must stay pending before the list appears (default 1.0);
--                     false disables which-key
-- Behaviour
--   When keymap.pending() is set and no key arrives for which_key_delay seconds, the child
--   bindings of all active maps for that prefix (shadowing respected, as keymap.active_bindings)
--   are shown with their command names in a read-only special buffer *which-key*, in a window
--   at the bottom of the frame without selecting it. The window is sized to its lines, and its
--   layout, points and scroll are restored exactly when it closes; the candidate list steps
--   aside while it is shown. The list disappears on the next key or text event, on C-g, or
--   on a mouse press; the event
--   is always passed on to keymap/mouse unchanged. It also works while a minibuffer is open
--   (the minibuffer overlay map and the global maps are active there).
--   Driven by the pre_event and post_event hooks; loaded by lua/bindings.lua.
--
-- API
--   which_key.visible() -> bool
--   which_key.name(prefix, label)  name the keys behind a prefix, shown as "+label"
--   which_key.name_of(prefix) -> label or nil
--   which_key.hide()
--   which_key.show_list(title, cells, opts?)  show a list of { key, cmd } cells at once,
--                                      without waiting for a prefix; opts.sticky = true keeps it
--                                      up on key events until hide() is called (lua/actions.lua)
local buffer = require "buffer"
local core = require "core"
local edit = require "edit"
local hooks = require "hooks"
local keymap = require "keymap"
local timer = require "timer"
local vars = require "vars"
local window = require "window"

local M = {}
local names = {} -- normalized prefix -> what its keys are about

-- Name the keys behind a prefix: name("C-c f", "files").
function M.name(prefix, label) names[keymap.normalize(prefix)] = label end
function M.name_of(prefix) return names[keymap.normalize(prefix)] end

local NAME = "*which-key*"
local FIRST_LINE = 2 -- buffer line of the first binding row
local GUTTER = 8 -- characters the line numbers and scrollbar may take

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

-- { buf, win, prefix, kept = scroll state of the window the list was taken from, rows = count,
--   sticky = not hidden by pre_event }
local shown = nil
local armed = nil -- timer handle for the current pending prefix
local armed_prefix = nil

function M.visible()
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

-- Cells { key, cmd } for the keys that can follow the prefix, in binding order. Keys behind a
-- further prefix are one cell "4  +3 keys", or "4  +files" if it has a name; an unnamed further
-- prefix with a single key is spelled out.
local function child_cells(prefix)
  local head = prefix .. " "
  local cells, groups = {}, {}
  for _, b in ipairs(keymap.active_bindings()) do
    if b.keys:sub(1, #head) == head then
      local rest = b.keys:sub(#head + 1)
      local cmd = type(b.cmd) == "string" and b.cmd or "<function>"
      local first = rest:match("^(%S+) ")
      local group = first and groups[first]
      local name = first and names[head .. first]
      if group then
        group.count = group.count + 1
        group.key, group.cmd = first, "+" .. (name or group.count .. " keys")
      else
        local cell = { key = name and first or rest, cmd = name and "+" .. name or cmd, count = 1 }
        if first then groups[first] = cell end
        cells[#cells + 1] = cell
      end
    end
  end
  return cells
end

-- Lays the cells out in columns, filled top to bottom, `width` characters wide.
local function layout_rows(cells, width)
  local key_w, cmd_w = 0, 0
  for _, c in ipairs(cells) do
    key_w, cmd_w = math.max(key_w, #c.key), math.max(cmd_w, #c.cmd)
  end
  local cell_w = key_w + 2 + cmd_w + 3
  local cols = math.max(1, math.floor((width + 3) / cell_w))
  local count = math.ceil(#cells / cols)
  local rows = {}
  for r = 1, count do
    local parts = {}
    for i = r, #cells, count do
      local c = cells[i]
      parts[#parts + 1] = string.format("%-" .. key_w .. "s  %-" .. cmd_w .. "s", c.key, c.cmd)
    end
    rows[r] = (table.concat(parts, "   "):gsub("%s+$", ""))
  end
  return rows
end

local function fill(buf, text)
  edit.replace(buf, 0, buf:len(), text, { undo = false, force = true })
end

-- Cuts s in the middle with "…" when it is wider than cols display columns.
local function cut_middle(s, cols)
  if cols <= 0 then return "" end
  if core.text.width(s) <= cols then return s end
  if cols == 1 then return "…" end
  local left = math.floor((cols - 1) / 2)
  local right = cols - 1 - left
  local prefix = s:sub(1, core.text.fit(s, left))
  local suffix = s
  while #suffix > 0 and core.text.width(suffix) > right do
    local b = suffix:byte(1)
    local len = b < 0x80 and 1 or (b < 0xE0 and 2 or (b < 0xF0 and 3 or 4))
    suffix = suffix:sub(len + 1)
  end
  return prefix .. "…" .. suffix
end

-- Sizes the window display_buffer split off (below its sibling) to the lines it shows.
local function fit(s)
  local win, qr = s.win, s.win.quit_restore
  local node = win.parent
  if not (qr and qr.kind == "window" and node and node.b == win and node.a.view) then return end
  if not win.rect then window.layout() end
  local m = core.ui.metrics()
  local total = node.a.rect.h + win.rect.h
  local want = (FIRST_LINE + s.rows) * m.line_h + 2 * core.ui.scale_px(vars.get("ui.pad_y")) + m.mode_h
  local ratio = math.max(0.5, (total - want) / total)
  if ratio ~= node.ratio then
    node.ratio = ratio
    window.layout()
  end
end

local function show_cells(title, cells, sticky)
  if #cells == 0 then return end
  M.hide()
  local from = window.current()
  if #window.list() > 1 then from = window.next(from) end
  if not from.rect then window.layout() end
  local cols = math.floor(from.rect.w / core.ui.metrics().char_w) - GUTTER
  local rows = layout_rows(cells, cols)
  local view = from.view
  local kept = {
    win = from, buf = view.buf, point = view:point(),
    scroll_line = view.scroll_line, scroll_x = view.scroll_x, follow = view.follow,
  }
  local buf = buffer.get_or_create(NAME, { special = true, read_only = true })
  buf.special = true
  buf.read_only = true
  local head = cut_middle(title, math.max(0, cols - 1))
  fill(buf, head .. ":\n\n" .. table.concat(rows, "\n"))
  local win = window.display_buffer(buf)
  shown = { buf = buf, win = win, prefix = title, kept = kept, rows = #rows, sticky = sticky }
  fit(shown)
  window.layout() -- the candidate list steps aside while which-key is shown
end

local function show(prefix)
  show_cells(prefix, child_cells(prefix), false)
end

function M.show_list(title, cells, opts)
  if #cells == 0 then return end
  show_cells(title, cells, opts and opts.sticky)
end

local function schedule()
  local prefix = keymap.pending()
  if not prefix then
    if armed then cancel_timer() end
    return
  end
  cancel_timer()
  local delay = vars.get("which_key_delay")
  if delay == false or delay == nil then return end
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

local key_event = false -- the event being dispatched is a key or text

hooks.add("pre_event", function(ev)
  key_event = ev.kind == core.EV.KEY or ev.kind == core.EV.TEXT
  if (key_event or ev.kind == core.EV.MOUSE_DOWN) and not (shown and shown.sticky) then M.hide() end
end)

hooks.add("post_event", function()
  if key_event then schedule() end
end)

hooks.add("window_buffer_hidden", function(buf)
  if shown and shown.buf == buf and not M.visible() then M.hide() end
end)

hooks.add("buffer_killed", function(buf)
  if shown and shown.buf == buf then
    shown = nil
    cancel_timer()
  end
end)

return M
