-- tabs: window layouts kept side by side, and the tab bar (tab_bar_mode).
--
-- API
--   tabs.count() -> n               tabs.index() -> i        the tab on screen
--   tabs.label(i) -> string         the name given by rename, else the name of the buffer in
--                                   the tab's selected window
--   tabs.select(i)                  puts tab i on screen
--   tabs.new()                      a tab after the current one with one window showing what
--                                   the selected window shows, selected
--   tabs.close(i?)                  default the current tab; closing it selects the most
--                                   recently used other one; error on the last tab
--   tabs.close_others()
--   tabs.rename(name)               names the current tab; "" returns to the buffer name
--   tabs.snapshots() -> { { name?, tree } }   every tab's given name and window snapshot,
--                                   without putting any on screen
--   tabs.at(x, y) -> i | nil        the tab whose label is at pixel (x, y) of the tab bar
--
-- A tab is a window frame (window.new_frame) plus a label, so tabs that are not on screen
-- keep their windows, points and scroll and are never synced or drawn. Before the tab on
-- screen changes, an open minibuffer is cancelled and which-key closes.
--
-- The bar is one line above the windows, shown with two or more tabs while the global minor
-- mode tab_bar_mode is on. It is a view of its own on a hidden buffer: never current and not
-- a window. Labels are cut to fit; with too many tabs for even that, a run of tabs around
-- the current one shows, with < and > where tabs are left out.
local buffer = require "buffer"
local commands = require "commands"
local core = require "core"
local decor = require "decor"
local echo = require "echo"
local edit = require "edit"
local faces = require "faces"
local minibuffer = require "minibuffer"
local modes = require "modes"
local vars = require "vars"
local view = require "view"
local which_key = require "which_key"
local window = require "window"

local M = {}

local NAME = " *tab-bar*"
local NS = "tab_bar"
local MIN_LABEL = 3 -- columns a cut label keeps before tabs are left out instead

faces.define("tab_bar", { inherit = "mode_line_inactive", extend = true },
  "The tab bar and the tabs that are not on screen.")
faces.define("tab_bar_tab", { inherit = "default", bold = true },
  "The tab on screen.")

local list = {} -- { frame, name?, used }; empty until a second tab is asked for
local current = 1
local clock = 0

local bar_view = nil
local width = 0 -- pixels of the bar
local drawn = {} -- what the bar shows: the label of every tab
local drawn_current = nil
local segments = {} -- { from, to, tab } pixel ranges of the labels drawn

local function entries()
  if #list == 0 then list[1] = { frame = window.frame(), used = 0 } end
  return list
end

function M.count() return math.max(1, #list) end
function M.index() return current end

local function label_of(tab)
  return tab.name or tab.frame.selected.view.buf.name
end

function M.label(i)
  return label_of(entries()[i])
end

---------------------------------------------------------------------------
-- The bar
---------------------------------------------------------------------------

local function columns_of(text)
  return core.text.width(text)
end

-- text cut to at most `cols` columns, ending in "…" when cut.
local function cut(text, cols)
  if columns_of(text) <= cols then return text end
  return text:sub(1, core.text.fit(text, cols - 1)) .. "…"
end

-- The longest label width with which `names` fit `room` columns, or nil when even MIN_LABEL
-- is too wide. A tab takes its label plus a space either side, and a column between tabs.
local function label_cap(names, room)
  local free = room - 3 * #names + 1
  local widths, longest = {}, 0
  for i, name in ipairs(names) do
    widths[i] = columns_of(name)
    longest = math.max(longest, widths[i])
  end
  for cap = longest, math.min(longest, MIN_LABEL), -1 do
    local total = 0
    for i = 1, #widths do total = total + math.min(widths[i], cap) end
    if total <= free then return cap end
  end
  return nil
end

-- The bar text and the byte ranges { from, to, tab } of its labels for `cols` columns.
local function compose(names, cols)
  local first, last = 1, #names
  local cap = label_cap(names, cols)
  if not cap then
    -- A run around the current tab, each label MIN_LABEL wide, between "<" and ">" marks.
    local fit = math.max(1, math.floor((cols - 4 + 1) / (MIN_LABEL + 3)))
    first = math.max(1, math.min(current - math.floor(fit / 2), #names - fit + 1))
    last = math.min(#names, first + fit - 1)
    cap = math.max(1, math.min(MIN_LABEL, cols - 6))
  end
  local parts, ranges, at = {}, {}, 0
  local function add(s)
    parts[#parts + 1] = s
    at = at + #s
  end
  if first > 1 then add("< ") end
  for i = first, last do
    if i > first then add("|") end
    local from = at
    add(" " .. cut(names[i], cap) .. " ")
    ranges[#ranges + 1] = { from = from, to = at, tab = i }
  end
  if last < #names then add(" >") end
  return table.concat(parts), ranges
end

local function draw()
  local names = {}
  for i, tab in ipairs(list) do
    drawn[i] = label_of(tab)
    names[i] = drawn[i]:gsub("%c", " ")
  end
  for i = #list + 1, #drawn do drawn[i] = nil end
  drawn_current = current

  local char_w = core.ui.metrics().char_w
  local text, ranges = compose(names, math.floor(width / char_w))
  local buf = bar_view.buf
  edit.replace(buf, 0, buf:len(), text .. "\n", { undo = false, force = true })
  local spans = { { start = 0, finish = #text + 1, face = "tab_bar", priority = 0 } }
  -- Where each label lands, measured in the drawn line so hit testing agrees with it.
  local function x_of(pos)
    bar_view:set_point(pos)
    bar_view:push()
    return core.ui.point_x(bar_view.id)
  end
  segments = {}
  for _, r in ipairs(ranges) do
    if r.tab == current then
      spans[#spans + 1] = { start = r.from, finish = r.to, face = "tab_bar_tab", priority = 1 }
    end
    segments[#segments + 1] = { from = x_of(r.from), to = x_of(r.to), tab = r.tab }
  end
  bar_view:set_point(0)
  bar_view:push()
  decor.set(buf, NS, spans)
  decor.slice_and_push(bar_view)
end

local function stale()
  if drawn_current ~= current or #drawn ~= #list then return true end
  for i = 1, #list do
    if drawn[i] ~= label_of(list[i]) then return true end
  end
  return false
end

window.set_bar({
  visible = function()
    return #list > 1 and modes.is_minor_enabled(nil, "tab_bar_mode")
  end,
  place = function(w, h, ids)
    if not bar_view or not bar_view.buf.alive then
      bar_view = view.new(buffer.new(NAME, { special = true }))
    end
    -- The view starts pad_x left of the frame, so its text origin is the frame's left edge.
    local pad_x = core.ui.scale_px(vars.get("ui.pad_x"))
    core.ui.set_rect(bar_view.id, { x = -pad_x, y = 0, w = w + pad_x, h = h, flags = 0 })
    bar_view:invalidate()
    ids[#ids + 1] = bar_view.id
    width = w
    draw()
  end,
  sync = function()
    if stale() then draw() else decor.slice_and_push(bar_view) end
  end,
})

function M.at(x, y)
  window.ensure_layout()
  if #list < 2 or not modes.is_minor_enabled(nil, "tab_bar_mode") then return nil end
  if y < 0 or y >= core.ui.metrics().line_h then return nil end
  if stale() then draw() end
  for _, s in ipairs(segments) do
    if x >= s.from and x < s.to then return s.tab end
  end
  return nil
end

---------------------------------------------------------------------------
-- Tabs
---------------------------------------------------------------------------

local function close_transients()
  which_key.hide()
  -- Cancelling resumes the command that asked, which may prompt again.
  for _ = 1, 16 do
    if not minibuffer.active() then break end
    minibuffer.abort()
  end
end

local function show(i)
  clock = clock + 1
  list[current].used = clock
  current = i
  window.show_frame(list[i].frame)
end

-- Closes prompts before tab i is acted on. The command that asked goes on then and may close
-- tabs itself: returns where the tab is now, or nil.
local function settle(i)
  local tab = list[i]
  close_transients()
  for j = 1, #list do
    if list[j] == tab then return j end
  end
end

function M.select(i)
  entries()
  if not list[i] then error("No such tab: " .. tostring(i), 0) end
  if i == current then return end
  i = settle(i)
  if i and i ~= current then show(i) end
end

function M.new()
  entries()
  close_transients()
  table.insert(list, current + 1, { frame = window.new_frame(), used = 0 })
  show(current + 1)
end

function M.close(i)
  entries()
  i = i or current
  if not list[i] then error("No such tab: " .. tostring(i), 0) end
  if #list == 1 then error("Attempt to delete the sole tab", 0) end
  i = settle(i)
  if not i or #list == 1 then return end
  if i == current then
    local recent
    for j, tab in ipairs(list) do
      if j ~= i and (not recent or tab.used > list[recent].used) then recent = j end
    end
    show(recent)
  end
  local gone = table.remove(list, i)
  if current > i then current = current - 1 end
  window.delete_frame(gone.frame)
end

function M.close_others()
  entries()
  close_transients()
  for i = #list, 1, -1 do
    if i ~= current then M.close(i) end
  end
end

function M.rename(name)
  entries()[current].name = name ~= "" and name or nil
end

function M.snapshots()
  local out = {}
  for i, tab in ipairs(entries()) do
    out[i] = { name = tab.name, tree = window.snapshot(tab.frame) }
  end
  return out
end

---------------------------------------------------------------------------
-- Mode
---------------------------------------------------------------------------

modes.define_minor("tab_bar_mode", {
  global = true,
  doc = "Show the tab bar while there are two or more tabs.",
})
modes.enable_minor(nil, "tab_bar_mode")

commands.define("tab_bar_mode", function()
  local on = modes.toggle_minor(buffer.current(), "tab_bar_mode")
  echo.show("tab_bar_mode" .. (on and " enabled" or " disabled"))
end, "Toggle the tab bar")

return M
