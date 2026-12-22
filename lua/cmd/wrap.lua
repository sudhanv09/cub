-- cmd.wrap: soft word wrapping via buffer-local visual-line-mode.
--
-- Auto-enabled on *Help* (help-mode), *Messages* (messages-mode or *Messages*),
-- and Markdown files (*.md, *.markdown), unless the user explicitly toggled it.
--
-- Commands
--   visual_line_mode      toggles visual-line-mode on the current buffer
--   next_visual_line      C-n / down / S-down   moves down one visual row (keeps goal_x)
--   previous_visual_line  C-p / up / S-up       moves up one visual row (keeps goal_x)
--   visual_line_start     C-a / home / S-home   moves to the start of the visual row
--   visual_line_end       C-e / end / S-end     moves to the end of the visual row
--   kill_visual_line      C-k                   kills to the end of the visual row (or N rows)
local core = require "core"
local commands = require "commands"
local buffer = require "buffer"
local view = require "view"
local edit = require "edit"
local keymap = require "keymap"
local modes = require "modes"
local hooks = require "hooks"
local echo = require "echo"
local kill = require "cmd.kill"

local MODE_NAME = "visual-line-mode"
local M = {}

local function is_chrome_buf(buf)
  return not buf or (type(buf.name) == "string" and buf.name:sub(1, 1) == " ")
end

local function sync_view_wrap(v)
  if not v or not v.buf then return end
  local want = not is_chrome_buf(v.buf) and modes.is_minor_enabled(v.buf, MODE_NAME)
  if v.wrap ~= want then
    v.wrap = want
    if want then
      v.scroll_x = 0
    else
      v.scroll_row_byte = 0
    end
    v:invalidate()
  end
end

local function invalidate_buf_views(buf)
  local seen = {}
  local win_mod = package.loaded.window
  local list_fn = win_mod and (win_mod.all or win_mod.list)
  if win_mod and win_mod.current and win_mod.current() and list_fn then
    for _, w in ipairs(list_fn()) do
      local v = w.view
      if v and v.buf == buf and not seen[v] then
        seen[v] = true
        sync_view_wrap(v)
        v:invalidate()
      end
    end
  end
  local cur = view.current()
  if cur and cur.buf == buf and not seen[cur] then
    sync_view_wrap(cur)
    cur:invalidate()
  end
end

local function is_markdown(buf)
  local target = buf.path or buf.name
  if type(target) ~= "string" then return false end
  local lower = target:lower()
  return lower:match("%.md$") ~= nil or lower:match("%.markdown$") ~= nil
end

local function should_auto_wrap(buf)
  if is_chrome_buf(buf) then return false end
  if buf.major_mode == "help-mode" then return true end
  if buf.major_mode == "messages-mode" or buf.name == "*Messages*" then return true end
  return is_markdown(buf)
end

local function maybe_auto_enable(buf)
  if not buf or buf._visual_line_explicit then return end
  if should_auto_wrap(buf) and not modes.is_minor_enabled(buf, MODE_NAME) then
    modes.enable_minor(buf, MODE_NAME)
  end
end

local function visual_vertical(delta)
  local v = view.current()
  v:push()
  local goal = v.goal_x
  local n = commands.numeric_prefix()
  local dst, out_x = core.ui.visual_move(v.id, v:point(), delta * n, goal or -1)
  v:set_point(dst, { extend = keymap.shift_held(), keep_goal = true })
  v.goal_x = goal or out_x
end

commands.define("next_visual_line", function()
  visual_vertical(1)
end, "Move down one visual row")

commands.define("previous_visual_line", function()
  visual_vertical(-1)
end, "Move up one visual row")

commands.define("visual_line_start", function()
  local v = view.current()
  v:push()
  local s = core.ui.visual_line_bounds(v.id, v:point())
  v:set_point(s, { extend = keymap.shift_held() })
end, "Move to the start of the visual row")

commands.define("visual_line_end", function()
  local v = view.current()
  v:push()
  local _, e = core.ui.visual_line_bounds(v.id, v:point())
  v:set_point(e, { extend = keymap.shift_held() })
end, "Move to the end of the visual row")

commands.define("kill_visual_line", function()
  local buf, v = buffer.current(), view.current()
  local pos = v:point()
  local len = buf:len()
  v:push()
  local target, prepend
  if commands.prefix_arg == nil then
    if pos == len then return end
    local _, e = core.ui.visual_line_bounds(v.id, pos)
    local _, line_end = buf:line_bounds(buf:byte_to_line(pos))
    if e == line_end then
      local rest = buf:read(pos, line_end - pos)
      if rest:find("[^ \t]") then
        target = line_end
      else
        target = line_end < len and line_end + 1 or line_end
      end
    elseif pos < e then
      target = e
    elseif pos == e and e < len and buf:read(e, 1) == "\n" then
      target = e + 1
    else
      return
    end
  else
    local n = commands.numeric_prefix(1)
    local cur_s = core.ui.visual_line_bounds(v.id, pos)
    if n > 0 then
      local p = cur_s
      local reached_end = false
      for _ = 1, n do
        local nxt = core.ui.visual_move(v.id, p, 1, 0)
        local nxt_s = core.ui.visual_line_bounds(v.id, nxt)
        if nxt_s <= p then
          reached_end = true
          break
        end
        p = nxt_s
      end
      target = reached_end and len or p
    else
      local p = cur_s
      for _ = 1, -n do
        local prv = core.ui.visual_move(v.id, p, -1, 0)
        local prv_s = core.ui.visual_line_bounds(v.id, prv)
        if prv_s >= p then break end
        p = prv_s
      end
      target = p
    end
    prepend = target < pos
  end
  if target == pos then return end
  local s, e = pos, target
  if e < s then s, e = e, s end
  kill.kill(edit.delete(buf, s, e), prepend)
  v:set_point(s)
end, "Kill to the end of the visual row, or N visual rows with a prefix argument")

kill.kill_commands.kill_visual_line = true

local wrap_map = keymap.new()
wrap_map.name = MODE_NAME
keymap.bind(wrap_map, "C-n", "next_visual_line")
keymap.bind(wrap_map, "down", "next_visual_line")
keymap.bind(wrap_map, "S-down", "next_visual_line")
keymap.bind(wrap_map, "C-p", "previous_visual_line")
keymap.bind(wrap_map, "up", "previous_visual_line")
keymap.bind(wrap_map, "S-up", "previous_visual_line")
keymap.bind(wrap_map, "C-a", "visual_line_start")
keymap.bind(wrap_map, "home", "visual_line_start")
keymap.bind(wrap_map, "S-home", "visual_line_start")
keymap.bind(wrap_map, "C-e", "visual_line_end")
keymap.bind(wrap_map, "end", "visual_line_end")
keymap.bind(wrap_map, "S-end", "visual_line_end")
keymap.bind(wrap_map, "C-k", "kill_visual_line")

modes.define_minor(MODE_NAME, {
  lighter = " Wrap",
  keymap = wrap_map,
  doc = "Wrap long lines at word boundaries and move/edit by visual row.",
  on_enable = invalidate_buf_views,
  on_disable = invalidate_buf_views,
})

commands.define("visual_line_mode", function()
  local buf = buffer.current()
  buf._visual_line_explicit = true
  local enabled = modes.toggle_minor(buf, MODE_NAME)
  invalidate_buf_views(buf)
  local v = view.current()
  if v and v.buf == buf then
    sync_view_wrap(v)
    v:sync()
  end
  echo.show(enabled and "Visual-Line mode enabled" or "Visual-Line mode disabled")
end, "Toggle visual-line-mode soft wrapping on the current buffer")

hooks.add("buffer_opened", maybe_auto_enable)
hooks.add("help-mode_hook", maybe_auto_enable)
hooks.add("messages-mode_hook", maybe_auto_enable)
hooks.add("text-mode_hook", maybe_auto_enable)
hooks.add("view_buffer_changed", function(v, buf)
  maybe_auto_enable(buf)
  sync_view_wrap(v)
end)
hooks.add("view_before_sync", sync_view_wrap)

M.keymap = wrap_map
M.should_auto_wrap = should_auto_wrap
return M
