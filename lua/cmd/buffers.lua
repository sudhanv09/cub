-- cmd.buffers: multi-buffer switching, killing, *Messages*, read-only toggle, and view mode.
--
-- Commands (bound in keymap presets, not here)
--   switch_to_buffer              prompt with completion over live buffers; empty uses 2nd MRU;
--                                 non-existent name creates a new non-special buffer
--   switch_to_buffer_other_window same as switch_to_buffer, displayed in another window (selected)
--   kill_buffer                   kills current buffer (confirms if modified and not special)
--   kill_buffer_and_window        kill the current buffer (confirms when modified) and delete the
--                                 selected window; a sole window is refused before killing
--   rename_buffer                 prompt "Rename buffer" (initial: current name); refuses names
--                                 already used by another live buffer
--   next_buffer / previous_buffer C-x right / C-x left: cycle live non-special buffers in a stable
--                                 order while repeated
--   bury_buffer                   bury the current buffer at the end of the MRU list and switch
--                                 to the most recent other non-special buffer
--   view_messages                 switches to *Messages* buffer
--   read_only_mode                toggles buf.read_only and echoes status
--   view_mode                     toggle minor mode "view-mode" on the current buffer
--   view_mode_search              view-mode /: prompt "Search" and find forward (smart case)
--   view_mode_next_match          view-mode n: find the next occurrence of the last view search
--   view_mode_exit                view-mode q: disable view-mode and restore the earlier read-only state
--   Minor mode view-mode (lighter "View"): makes the buffer read-only while on; space/backspace
--   page, / search, n next match, g/G buffer start/end, q leaves and restores read-only.
local commands = require "commands"
local prompt = require "prompt"
local buffer = require "buffer"
local view = require "view"
local echo = require "echo"
local sources = require "completion_sources"
local window = require "window"
local keymap = require "keymap"
local modes = require "modes"

local M = {}

local preview = require "preview"

local function switch_current(target)
  view.current():set_buffer(target)
  buffer.set_current(target)
end

local function do_switch_to_buffer(other_window)
  local list = buffer.list()
  local default_buf = list[2] or list[1]
  local p = not other_window and preview.start()
  local own = view.current().buf
  local text = prompt.read("switch to buffer", {
    source = sources.buffers(),
    on_select = p and function(name)
      local buf = buffer.get(name)
      if buf and buf ~= own then p.show(buf) else p.reset() end
    end or nil,
    on_done = p and p.finish or nil,
  })
  if text == nil then return end
  local target
  if text == "" then
    target = default_buf
  else
    target = buffer.get(text) or buffer.new(text)
  end
  if target then
    local other = other_window
    if window.take_next_other() then other = true end
    if other then
      window.display_buffer(target, { select = true, other = true })
    else
      switch_current(target)
    end
  end
end

commands.define("switch_to_buffer", function()
  do_switch_to_buffer(false)
end, "Switch to another buffer")

commands.define("switch_to_buffer_other_window", function()
  do_switch_to_buffer(true)
end, "Switch to another buffer in another window")

local function confirm_kill(buf)
  if buf:is_dirty() and not buf.special then
    return prompt.yes_no("Kill modified buffer?")
  end
  if buf.terminal and require("terminal").busy(buf) then
    return prompt.yes_no("A program is running in " .. buf.name .. "; kill it?")
  end
  return true
end

commands.define("kill_buffer", function(buf)
  buf = buf or buffer.current()
  if not confirm_kill(buf) then return end
  buffer.kill(buf)
end, "Kill the current buffer")

commands.define("kill_buffer_and_window", function()
  if #window.list() <= 1 then
    error("Attempt to delete minibuffer or sole ordinary window", 0)
  end
  local buf = buffer.current()
  local win = window.current()
  if not confirm_kill(buf) then return end
  buffer.kill(buf)
  if win and not win.deleted then window.delete(win) end
end, "Kill the current buffer and delete its window")

commands.define("rename_buffer", function(buf)
  buf = buf or buffer.current()
  local name = prompt.read("Rename buffer", { initial = buf.name })
  if name == nil or name == "" or name == buf.name then return end
  local existing = buffer.get(name)
  if existing and existing ~= buf then
    echo.error("Buffer name in use: " .. name)
    return
  end
  buf:rename(name)
  echo.show("Renamed buffer to " .. name)
end, "Rename the current buffer")

---------------------------------------------------------------------------
-- next_buffer / previous_buffer: stable cycle over non-special buffers
---------------------------------------------------------------------------

local cycle_order = nil

local function live_non_special()
  local out = {}
  for _, b in ipairs(buffer.list()) do
    if b.alive and not b.special then out[#out + 1] = b end
  end
  return out
end

local function same_set(order, live)
  if not order or #order ~= #live then return false end
  for i = 1, #live do
    local found = false
    for j = 1, #order do
      if order[j] == live[i] then found = true; break end
    end
    if not found then return false end
  end
  return true
end

local function step_buffer(delta)
  local live = live_non_special()
  if #live == 0 then return end
  if not same_set(cycle_order, live) then cycle_order = live end
  local cur = buffer.current()
  local idx
  for i = 1, #cycle_order do
    if cycle_order[i] == cur then idx = i; break end
  end
  local target
  if #cycle_order == 1 then
    target = cycle_order[1]
  elseif not idx then
    target = delta > 0 and cycle_order[1] or cycle_order[#cycle_order]
  else
    local n = #cycle_order
    target = cycle_order[((idx - 1 + delta) % n) + 1]
  end
  if target and target ~= cur then switch_current(target) end
end

commands.define("next_buffer", function()
  step_buffer(1)
end, "Switch to the next buffer, skipping special buffers")

commands.define("previous_buffer", function()
  step_buffer(-1)
end, "Switch to the previous buffer, skipping special buffers")

commands.define("bury_buffer", function()
  local list = buffer.list()
  if #list <= 1 then return end
  local cur = buffer.current()
  local target
  for _, b in ipairs(list) do
    if b ~= cur and b.alive and not b.special then target = b; break end
  end
  if not target then
    for _, b in ipairs(list) do
      if b ~= cur and b.alive then target = b; break end
    end
  end
  if not target then return end
  -- Reorder through the public MRU API: move cur to the end and target to the front.
  local desired = { target }
  for _, b in ipairs(list) do
    if b ~= cur and b ~= target and b.alive then desired[#desired + 1] = b end
  end
  if cur.alive then desired[#desired + 1] = cur end
  for i = #desired, 1, -1 do buffer.set_current(desired[i]) end
  switch_current(target)
end, "Bury the current buffer at the end of the buffer list and switch away")

commands.define("view_messages", function()
  local msg = buffer.get_or_create("*Messages*", { special = true, read_only = true })
  if window.take_next_other() then
    window.display_buffer(msg, { select = true, other = true })
  else
    switch_current(msg)
  end
end, "Switch to the *Messages* buffer")

commands.define("read_only_mode", function()
  local buf = buffer.current()
  buf._dired_view_restore_ro = nil
  buf.read_only = not buf.read_only
  echo.show(buf.read_only and "Read-only mode enabled" or "Read-only mode disabled")
end, "Toggle read-only mode for the current buffer")

---------------------------------------------------------------------------
-- view-mode (buffer-local read-only pager)
---------------------------------------------------------------------------

local view_search_last = nil

local function view_find(query, next_match)
  local buf, v = buffer.current(), view.current()
  local case_fold = not query:find("%u")
  local from = v:point()
  if next_match then from = from + #query end
  local pos = buf:find(query, from, { case_fold = case_fold })
  if not pos and from > 0 then
    pos = buf:find(query, 0, { case_fold = case_fold })
  end
  if not pos then
    echo.error("Search failed: " .. query)
    return
  end
  v:set_point(pos)
  v:ensure_visible()
end

commands.define("view_mode_search", function()
  local query = prompt.read("Search", { initial = view_search_last or "" })
  if query == nil or query == "" then return end
  view_search_last = query
  view_find(query, false)
end, "Prompt for a search string and move to its next match")

commands.define("view_mode_next_match", function()
  if not view_search_last then
    echo.error("No previous search")
    return
  end
  view_find(view_search_last, true)
end, "Move to the next match of the last view-mode search")

commands.define("view_mode_exit", function()
  local buf = buffer.current()
  if modes.is_minor_enabled(buf, "view-mode") then
    modes.disable_minor(buf, "view-mode")
  end
end, "Leave view-mode and restore the earlier read-only state")

commands.define("view_mode", function()
  local buf = buffer.current()
  if modes.is_minor_enabled(buf, "view-mode") then
    modes.disable_minor(buf, "view-mode")
  else
    modes.enable_minor(buf, "view-mode")
  end
end, "Toggle view-mode on the current buffer")

local view_map = keymap.new()
keymap.bind(view_map, "space", "page_down")
keymap.bind(view_map, "backspace", "page_up")
keymap.bind(view_map, "/", "view_mode_search")
keymap.bind(view_map, "n", "view_mode_next_match")
keymap.bind(view_map, "g", "buffer_start")
keymap.bind(view_map, "S-g", "buffer_end")
keymap.bind(view_map, "q", "view_mode_exit")

modes.define_minor("view-mode", {
  lighter = "View",
  keymap = view_map,
  doc = "Read-only pager: space/backspace page, / searches, n next match, g/G start/end, q exits.",
  on_enable = function(buf)
    if buf._view_mode_prev_read_only == nil then
      buf._view_mode_prev_read_only = buf.read_only and true or false
    end
    buf.read_only = true
    modes.update_mode_line()
  end,
  on_disable = function(buf)
    if buf._view_mode_prev_read_only ~= nil then
      buf.read_only = buf._view_mode_prev_read_only and true or false
      buf._view_mode_prev_read_only = nil
    end
    modes.update_mode_line()
  end,
})

function M.bind(_map) end

return M
