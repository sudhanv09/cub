-- popup: a floating panel near a place in a view, shared by hover and the VCS
-- commands. It shows pre-wrapped lines (each { text, spans = { { s, e, face } } }),
-- scrolls with C-v / M-v and the page keys, closes on escape / C-g, a click outside,
-- focus loss, buffer/point changes, or the next command (unless the opener keeps it).
--
-- API
--   popup.open(opts) -> bool
--     opts: { view, pos, source, keep = fn(command_name), max_rows?, max_cols?,
--             ns = "popup", name = " *popup*", fixed = false }
--     fixed: only the opener closes it, and it takes no keys; for a panel beside a prompt
--   popup.update(source)             replaces what a fixed popup shows
--   popup.close(), popup.active() -> bool
--   popup.state() -> { lines (all, wrapped), top, rows, rect } | nil
--   popup.contains(x, y) -> bool     popup.scroll(rows)
--   popup.wrap(lines, cols) -> lines
local buffer = require "buffer"
local commands = require "commands"
local core = require "core"
local decor = require "decor"
local edit = require "edit"
local faces = require "faces"
local hooks = require "hooks"
local keymap = require "keymap"
local popup_place = require "popup_place"
local view = require "view"
local which_key = require "which_key"
local window = require "window"

local M = {}

local MAX_ROWS, MAX_COLS = 15, 80
local VIEW = core.ui.VIEW
local VIEW_FLAGS = VIEW.HIDE_CURSOR + VIEW.OPAQUE

-- { view, buf, pos, gen, point, source, lines, cols, top, rows, rect, ns, keep }
local current
local pop_buf, pop_view

local map = keymap.new()
map.name = "popup"
for key, command in pairs {
  ["C-v"] = "popup_scroll_down", pagedown = "popup_scroll_down",
  ["M-v"] = "popup_scroll_up", pageup = "popup_scroll_up",
  escape = "popup_close", ["C-g"] = "popup_close",
} do
  keymap.bind(map, key, command)
end

function M.close()
  if not current then return end
  local fixed = current.fixed
  current = nil
  if not fixed then keymap.pop(map) end
  window.panel_changed()
end

function M.active() return current ~= nil end

local function ensure_view()
  if pop_view then return end
  pop_buf = buffer.new(" *popup*", { special = true, read_only = true })
  pop_view = view.new(pop_buf)
  pop_view.wrap = false
  pop_view.fill_column = 0
  pop_view.show_whitespace = 0
  pop_view.family = 0
  pop_view.follow = false
end

-- Lines no wider than `cols`, cut after a space where there is one.
function M.wrap(lines, cols)
  local out = {}
  for _, line in ipairs(lines) do
    local text, from = line.text, 1
    repeat
      local i, width, space = from, 0, nil
      while i <= #text do
        local byte = text:byte(i)
        local n = byte < 0xC0 and 1 or byte < 0xE0 and 2 or byte < 0xF0 and 3 or 4
        local w = core.text.width(text:sub(i, i + n - 1))
        if width + w > cols and i > from then break end
        width = width + w
        if byte == 32 then space = i end
        i = i + n
      end
      local stop, after = i - 1, i
      if i <= #text and space and space > from and text:byte(i) ~= 32 then
        stop, after = space - 1, space + 1
      elseif text:byte(i) == 32 then
        after = i + 1
      end
      local spans = {}
      for _, span in ipairs(line.spans) do
        local s, e = math.max(span.s, from - 1), math.min(span.e, stop)
        if e > s then spans[#spans + 1] = { s = s - from + 1, e = e - from + 1, face = span.face } end
      end
      out[#out + 1] = { text = text:sub(from, stop), spans = spans }
      from = after
    until from > #text
  end
  return out
end

local function fill(rows)
  local p = current
  p.rows = rows
  p.top = math.max(1, math.min(p.top, #p.lines - rows + 1))
  local out, spans, cols, at = {}, {}, 1, 0
  for r = 1, rows do
    local line = p.lines[p.top + r - 1]
    out[r] = line.text
    cols = math.max(cols, core.text.width(line.text))
    for _, span in ipairs(line.spans) do
      spans[#spans + 1] = { start = at + span.s, finish = at + span.e, face = span.face }
    end
    at = at + #line.text + 1
  end
  local text = table.concat(out, "\n")
  if pop_buf:text() ~= text then edit.replace(pop_buf, 0, pop_buf:len(), text, { undo = false, force = true }) end
  decor.set(pop_buf, p.ns, spans)
  return cols
end

local function sync()
  local p = current
  if not p then return end
  local m = core.ui.metrics()
  local pad_x, pad_y = core.ui.scale_px(popup_place.PAD_X), core.ui.scale_px(popup_place.PAD_Y)
  local max_cols = math.max(1, math.min(p.max_cols, math.floor((m.fb_w - 2 * pad_x) / m.char_w)))
  if p.cols ~= max_cols then
    p.cols, p.lines = max_cols, M.wrap(p.source, max_cols)
  end
  local rect = popup_place.place(p.view.id, p.pos, math.min(p.max_rows, #p.lines), fill, max_cols)
  p.rect = rect
  if not rect then
    core.ui.set_rect(pop_view.id, { x = 0, y = 0, w = 0, h = 0, flags = VIEW_FLAGS })
    return
  end
  core.ui.set_style(pop_view.id, faces.id("completion_popup"), pad_x, pad_y)
  core.ui.set_rect(pop_view.id, { x = rect.x, y = rect.y, w = rect.w, h = rect.h, flags = VIEW_FLAGS })
  pop_view:invalidate()
  pop_view:sync()
end

window.add_panel({
  visible = function() return current ~= nil and not which_key.visible() end,
  place = function(_, ids)
    ensure_view()
    ids[#ids + 1] = pop_view.id
  end,
  sync = sync,
})

function M.open(opts)
  M.close()
  if not opts or not opts.source or #opts.source == 0 then return false end
  local v = opts.view or view.current()
  current = {
    view = v, buf = v.buf, pos = opts.pos, gen = v.buf.gen, point = v:point(),
    source = opts.source, top = 1, ns = opts.ns or "popup",
    max_rows = opts.max_rows or MAX_ROWS, max_cols = opts.max_cols or MAX_COLS,
    keep = opts.keep, fixed = opts.fixed,
  }
  if not opts.fixed then keymap.push(map) end
  window.panel_changed()
  return true
end

function M.update(source)
  if not current or not current.fixed then return end
  current.source, current.cols = source, nil
  window.panel_changed()
end

function M.state()
  local p = current
  if not p or not p.lines then return nil end
  return { lines = p.lines, top = p.top, rows = p.rows, rect = p.rect }
end

function M.contains(x, y)
  local r = current and current.rect
  return r ~= nil and x >= r.x and x < r.x + r.w and y >= r.y and y < r.y + r.h
end

function M.scroll(rows)
  if not current or not current.lines then return end
  current.top = math.max(1, math.min(current.top + rows, #current.lines - current.rows + 1))
end

local function page() return current and current.rows and math.max(1, current.rows - 1) or 1 end

commands.define("popup_scroll_down", function() M.scroll(page()) end, "scroll the popup down")
commands.define("popup_scroll_up", function() M.scroll(-page()) end, "scroll the popup up")
commands.define("popup_close", function() M.close() end, "close the popup")

local function kept(name)
  if name == "popup_scroll_down" or name == "popup_scroll_up" or name == "popup_close" then return true end
  local p = current
  return p and p.keep and p.keep(name) or false
end

hooks.add("post_command", function(name)
  if current and not current.fixed and not kept(name) then M.close() end
end)

hooks.add("post_event", function()
  local p = current
  if p and not p.fixed and (view.current() ~= p.view or p.view.buf ~= p.buf or p.buf.gen ~= p.gen or p.view:point() ~= p.point) then
    M.close()
  end
end)

hooks.add("pre_event", function(ev)
  if not current or current.fixed then return end
  if ev.kind == core.EV.FOCUS and ev.button == 0 then
    M.close()
  elseif ev.kind == core.EV.MOUSE_DOWN and not M.contains(ev.x, ev.y) then
    M.close()
  end
end)

return M
