-- cmd.scroll_modes: scroll policy vars, follow/scroll-all modes, fill-column ruler, whitespace.
--
-- Variables
--   scroll_margin          (integer, default 0, min 0)      rows kept visible above/below point
--   scroll_conservatively  (integer, default 10000, min 0)  step minimally when off-screen by <= N rows
--   fill_column            (integer, default 80, min 1)     buffer-local (defined in cmd.text if present)
--   whitespace_style       (table, default {"tabs","trailing"})  buffer-local: "tabs", "trailing", "spaces"
--
-- Minor modes / commands
--   follow_mode                          buffer-local, lighter " Follow"
--   scroll_all_mode                      global,       lighter " ScrollAll"
--   display-fill-column-indicator-mode   buffer-local, lighter ""       (command display_fill_column_indicator_mode)
--   whitespace-mode                      buffer-local, lighter " WS"    (command whitespace_mode)
local core = require "core"
local vars = require "vars"
local modes = require "modes"
local commands = require "commands"
local hooks = require "hooks"
local window = require "window"
local buffer = require "buffer"
local echo = require "echo"
local view = require "view"

local M = {}

local function invalidate_all_windows()
  if not window.current() then return end
  local wins = (window.all or window.list)()
  for i = 1, #wins do wins[i].view:invalidate() end
end

vars.define("scroll_margin", {
  default = 0,
  type = { integer = { min = 0 } },
  on_change = invalidate_all_windows,
  doc = "Number of visual rows kept visible above and below point.",
})

vars.define("scroll_conservatively", {
  default = 10000,
  type = { integer = { min = 0 } },
  doc = "Step minimally when point is off-screen by at most this many rows (0 always recenters).",
})

if not vars.info("fill_column") then
  vars.define("fill_column", {
    default = 80,
    type = { integer = { min = 1 } },
    buffer_local = true,
    doc = "Column at which fill_paragraph wraps lines and the ruler is drawn.",
  })
end

local VALID_WS = { tabs = true, trailing = true, spaces = true }
local WS_BITS = {
  tabs = core.ui.WS.TABS,
  trailing = core.ui.WS.TRAILING,
  spaces = core.ui.WS.SPACES,
}

vars.define("whitespace_style", {
  default = { "tabs", "trailing" },
  type = "table",
  buffer_local = true,
  validate = function(t)
    local n = 0
    for k, val in pairs(t) do
      if type(k) ~= "number" or k < 1 or k ~= math.floor(k) then
        return nil, "must be a list of whitespace style names"
      end
      if type(val) ~= "string" or not VALID_WS[val] then
        return nil, "invalid whitespace style: " .. tostring(val) .. " (expected tabs, trailing, or spaces)"
      end
      n = n + 1
    end
    if n ~= #t then return nil, "must be a dense list of whitespace style names" end
    return true
  end,
  doc = "Whitespace kinds to display in whitespace-mode ('tabs', 'trailing', 'spaces').",
})

local function ws_mask(buf)
  local style = vars.get("whitespace_style", buf)
  if type(style) ~= "table" then return 0 end
  local mask = 0
  for i = 1, #style do
    local b = WS_BITS[style[i]]
    if b then mask = bit.bor(mask, b) end
  end
  return mask
end

---------------------------------------------------------------------------
-- follow_mode: sibling windows showing the same buffer flow continuously
---------------------------------------------------------------------------

local follow_leader = setmetatable({}, { __mode = "k" }) -- buf -> view
local in_follow = false

local function buf_windows(buf)
  local out = {}
  if not window.current() then return out end
  local wins = window.list()
  for i = 1, #wins do
    if wins[i].view.buf == buf then out[#out + 1] = wins[i] end
  end
  return out
end

local function apply_anchor(v, a)
  if v.scroll_line ~= a.line or v.scroll_row_byte ~= a.row_byte or v.scroll_y_px ~= a.y_px or v.follow then
    v:set_anchor(a)
    v.follow = false
    v:push()
  end
end

local function sync_follow(buf, leader)
  if in_follow or not buf or not modes.is_minor_enabled(buf, "follow_mode") then return end
  local wins = buf_windows(buf)
  if #wins < 2 then return end
  local leader_idx = 1
  if leader then
    for i = 1, #wins do
      if wins[i].view == leader then
        leader_idx = i
        break
      end
    end
  end
  in_follow = true
  local ok, err = pcall(function()
    local prev = wins[leader_idx].view
    prev:push()
    for i = leader_idx + 1, #wins do
      local cur = wins[i].view
      local vr = core.ui.visible_range(prev.id)
      local step = (vr.row_count > 0) and vr.row_count or math.max(1, prev:visible_lines())
      local a = core.ui.scroll_by_rows(prev.id, step)
      apply_anchor(cur, a)
      prev = cur
    end
    prev = wins[leader_idx].view
    prev:push()
    for i = leader_idx - 1, 1, -1 do
      local cur = wins[i].view
      local cvr = core.ui.visible_range(cur.id)
      local vis = math.max(1, cur:visible_lines())
      local step = (cvr.row_count > vis) and cvr.row_count or vis
      local a = core.ui.scroll_by_rows(prev.id, -step)
      apply_anchor(cur, a)
      prev = cur
    end
  end)
  in_follow = false
  if not ok then echo.error("follow_mode: " .. tostring(err)) end
end

modes.define_minor("follow_mode", {
  lighter = " Follow",
  global = false,
  doc = "Make sibling windows displaying the same buffer flow continuously.",
  on_enable = function(buf)
    local cur = view.current()
    local leader = (cur and cur.buf == buf) and cur or nil
    follow_leader[buf] = leader
    sync_follow(buf, leader)
  end,
  on_disable = function(buf)
    follow_leader[buf] = nil
  end,
})

commands.define("follow_mode", function()
  local on = modes.toggle_minor(buffer.current(), "follow_mode")
  echo.show("follow_mode" .. (on and " enabled" or " disabled"))
end, "Toggle continuous flow across windows showing the current buffer")

---------------------------------------------------------------------------
-- scroll_all_mode: mirror scroll deltas to all other live windows
---------------------------------------------------------------------------

local in_scroll_all = false

modes.define_minor("scroll_all_mode", {
  lighter = " ScrollAll",
  global = true,
  doc = "Mirror scrolling across all visible windows.",
})

commands.define("scroll_all_mode", function()
  local on = modes.toggle_minor(buffer.current(), "scroll_all_mode")
  echo.show("scroll_all_mode" .. (on and " enabled" or " disabled"))
end, "Toggle synchronized scrolling across all windows")

hooks.add("view_scrolled", function(src, lines, delta_px)
  if in_scroll_all then return end
  if modes.is_minor_enabled(nil, "scroll_all_mode") then
    in_scroll_all = true
    local ok, err = pcall(function()
      local wins = window.list()
      for i = 1, #wins do
        local ov = wins[i].view
        if ov ~= src then
          if delta_px and delta_px ~= 0 then
            ov:scroll_by_px(delta_px)
          elseif lines and lines ~= 0 then
            ov:scroll(lines)
          end
        end
      end
    end)
    in_scroll_all = false
    if not ok then echo.error("scroll_all_mode: " .. tostring(err)) end
  end
  if modes.is_minor_enabled(src.buf, "follow_mode") then
    follow_leader[src.buf] = src
    sync_follow(src.buf, src)
  end
end)

---------------------------------------------------------------------------
-- display-fill-column-indicator-mode & whitespace-mode
---------------------------------------------------------------------------

modes.define_minor("display-fill-column-indicator-mode", {
  lighter = "",
  global = false,
  doc = "Show a vertical ruler at fill_column.",
})

commands.define("display_fill_column_indicator_mode", function()
  local on = modes.toggle_minor(buffer.current(), "display-fill-column-indicator-mode")
  echo.show("display-fill-column-indicator-mode" .. (on and " enabled" or " disabled"))
end, "Toggle the vertical fill-column ruler in the current buffer")

modes.define_minor("whitespace-mode", {
  lighter = " WS",
  global = false,
  doc = "Show whitespace indicators according to whitespace_style.",
})

commands.define("whitespace_mode", function()
  local on = modes.toggle_minor(buffer.current(), "whitespace-mode")
  echo.show("whitespace-mode" .. (on and " enabled" or " disabled"))
end, "Toggle whitespace indicators in the current buffer")

---------------------------------------------------------------------------
-- Hooks
---------------------------------------------------------------------------

hooks.add("view_before_sync", function(v)
  local buf = v.buf
  if not buf then return end
  if type(buf.name) == "string" and buf.name:sub(1, 1) == " " then return end
  v.fill_column = modes.is_minor_enabled(buf, "display-fill-column-indicator-mode")
    and (vars.get("fill_column", buf) or 80) or 0
  v.show_whitespace = modes.is_minor_enabled(buf, "whitespace-mode")
    and ws_mask(buf) or 0
  if modes.is_minor_enabled(buf, "follow_mode") and not in_follow then
    local leader = follow_leader[buf]
    if leader == v then
      if v.follow then v:ensure_visible() end
      sync_follow(buf, v)
    elseif not leader then
      local wins = buf_windows(buf)
      if #wins >= 2 and wins[1].view == v then
        if v.follow then v:ensure_visible() end
        sync_follow(buf, v)
      end
    end
  end
end)

hooks.add("view_set_point", function(v)
  if v.buf and modes.is_minor_enabled(v.buf, "follow_mode") then
    follow_leader[v.buf] = v
  end
end)

hooks.add("view_buffer_changed", function(v, buf, old)
  if old and follow_leader[old] == v then follow_leader[old] = nil end
  if buf and modes.is_minor_enabled(buf, "follow_mode") then
    follow_leader[buf] = v
  end
end)

hooks.add("view_destroyed", function(v)
  if v.buf and follow_leader[v.buf] == v then follow_leader[v.buf] = nil end
end)

hooks.add("post_command", function(name)
  local win = window.current()
  if not win then return end
  local v = win.view
  if v and v.buf and modes.is_minor_enabled(v.buf, "follow_mode") then
    local leader = follow_leader[v.buf]
    if not leader
      or name == "other_window"
      or name == "windmove_left"
      or name == "windmove_right"
      or name == "windmove_up"
      or name == "windmove_down"
    then
      follow_leader[v.buf] = v
      leader = v
    end
    if leader == v and v.follow then v:ensure_visible() end
    sync_follow(v.buf, leader)
  end
end)

M.sync_follow = sync_follow
M.ws_mask = ws_mask

return M
