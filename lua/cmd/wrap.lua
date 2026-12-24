-- cmd.wrap: soft word wrapping via buffer-local visual-line-mode.
--
-- Auto-enabled on *Help* (help-mode), *Messages* (messages-mode or *Messages*),
-- and Markdown files (*.md, *.markdown), unless the user explicitly toggled it.
--
-- Commands
--   visual_line_mode      toggles visual-line-mode on the current buffer
--   toggle_wrap_at_fill_column  rows end at fill_column or at the window's edge, in this buffer
--   next_visual_line      remaps next_line keys     moves down one visual row (keeps goal_x)
--   previous_visual_line  remaps previous_line keys moves up one visual row (keeps goal_x)
--   visual_line_start     remaps line_start keys    moves to the start of the visual row
--   visual_line_end       remaps line_end keys      moves to the end of the visual row
--   visual_page_down      remaps page_down keys     pages down by visual rows
--   visual_page_up        remaps page_up keys       pages up by visual rows
--   kill_visual_line      remaps kill_line keys     kills to the end of the visual row (or N rows)
local core = require "core"
local commands = require "commands"
local buffer = require "buffer"
local view = require "view"
local edit = require "edit"
local keymap = require "keymap"
local modes = require "modes"
local hooks = require "hooks"
local echo = require "echo"
local vars = require "vars"
local kill = require "cmd.kill"

local MODE_NAME = "visual-line-mode"
local M = {}

vars.define("wrap_at_fill_column", {
  default = false,
  type = "boolean",
  buffer_local = true,
  doc = "Whether visual_line_mode wraps at fill_column in windows that are wider.",
})

local VISUAL_REMAP = {
  next_line = "next_visual_line",
  previous_line = "previous_visual_line",
  line_start = "visual_line_start",
  line_end = "visual_line_end",
  kill_line = "kill_visual_line",
  page_down = "visual_page_down",
  page_up = "visual_page_up",
}

local wrap_map = keymap.new()
wrap_map.name = MODE_NAME
local last_wrap_sig = nil
local bindings_hooked = false

local function collect_base_bindings(node, prefix, out)
  if type(node) ~= "table" or type(node.keys) ~= "table" then return end
  for k, val in pairs(node.keys) do
    local full = prefix == "" and k or (prefix .. " " .. k)
    if type(val) == "table" then
      collect_base_bindings(val, full, out)
    else
      out[full] = val
    end
  end
end

-- What the wrap map was last built from; this runs on every redisplay.
local seen_gen, seen_preset, seen_global

local function refresh_wrap_map()
  if keymap.gen == seen_gen and keymap.preset.keys == seen_preset and keymap.global.keys == seen_global then
    return
  end
  seen_gen, seen_preset, seen_global = keymap.gen, keymap.preset.keys, keymap.global.keys
  local merged = {}
  collect_base_bindings(keymap.preset, "", merged)
  collect_base_bindings(keymap.global, "", merged)

  local desired = {}
  local sig_parts = {}
  for seq, cmd in pairs(merged) do
    local mapped = type(cmd) == "string" and VISUAL_REMAP[cmd]
    if mapped then
      desired[seq] = mapped
      sig_parts[#sig_parts + 1] = seq .. "=" .. mapped
    end
  end
  table.sort(sig_parts)
  local sig = table.concat(sig_parts, "\n")
  if sig == last_wrap_sig then return end

  wrap_map.keys = {}
  for seq, mapped in pairs(desired) do
    keymap.bind(wrap_map, seq, mapped)
  end
  last_wrap_sig = sig
  if modes.gen ~= nil then modes.gen = modes.gen + 1 end
end

local function ensure_bindings_hook()
  if bindings_hooked then return end
  local b = package.loaded.bindings
  if b and type(b.apply) == "function" then
    bindings_hooked = true
    local orig_apply = b.apply
    b.apply = function(...)
      local r = orig_apply(...)
      refresh_wrap_map()
      return r
    end
  end
end

local function is_chrome_buf(buf)
  return not buf or (type(buf.name) == "string" and buf.name:sub(1, 1) == " ")
end

local function sync_view_wrap(v)
  ensure_bindings_hook()
  refresh_wrap_map()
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
  local column = want and vars.get("wrap_at_fill_column", v.buf) and vars.get("fill_column", v.buf) or 0
  if v.wrap_column ~= column then
    v.wrap_column = column
    v:invalidate()
  end
end

local function invalidate_buf_views(buf)
  ensure_bindings_hook()
  refresh_wrap_map()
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
  ensure_bindings_hook()
  refresh_wrap_map()
  if not buf or buf._visual_line_explicit then return end
  if should_auto_wrap(buf) and not modes.is_minor_enabled(buf, MODE_NAME) then
    modes.enable_minor(buf, MODE_NAME)
  end
end

local function narrow_bounds(buf)
  local narrow = package.loaded.narrow
  if narrow and narrow.bounds then return narrow.bounds(buf) end
  return 0, buf:len()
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

local function visual_page(dir)
  local v = view.current()
  local buf = v.buf
  local n = commands.numeric_prefix()
  local count = dir * n
  if count == 0 then return end
  local step = math.max(1, v:page_rows(count > 0 and 1 or -1))
  local delta_rows = count * step
  local pt = v:point()
  local goal = v.goal_x
  v:push()
  local moved, out_x = core.ui.visual_move(v.id, pt, delta_rows, goal or -1)
  -- The screen scrolls along with point; where rows of other heights leave point's row
  -- outside, the next sync scrolls the rest of the way.
  v:set_anchor(core.ui.scroll_by_rows(v.id, delta_rows))
  local lo, hi = narrow_bounds(buf)
  v:set_point(math.max(lo, math.min(moved, hi)), { extend = keymap.shift_held(), keep_goal = true })
  v.goal_x = goal or out_x
end

commands.define("next_visual_line", function()
  visual_vertical(1)
end, "Move down one visual row")

commands.define("previous_visual_line", function()
  visual_vertical(-1)
end, "Move up one visual row")

commands.define("visual_page_down", function()
  visual_page(1)
end, "Move down one page of visual rows")

commands.define("visual_page_up", function()
  visual_page(-1)
end, "Move up one page of visual rows")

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
  local lo, hi = narrow_bounds(buf)
  local pos = v:point()
  local len = buf:len()
  v:push()
  local target, prepend
  if commands.prefix_arg == nil then
    if pos >= hi then return end
    local cur_s, e = core.ui.visual_line_bounds(v.id, pos)
    local _, line_end = buf:line_bounds(buf:byte_to_line(pos))
    local eff_line_end = math.min(line_end, hi)
    if e >= eff_line_end then
      local rest = buf:read(pos, eff_line_end - pos)
      if rest:find("[^ \t]") then
        target = eff_line_end
      else
        target = eff_line_end < hi and eff_line_end + 1 or eff_line_end
      end
    else
      -- On a hard-split non-whitespace row, kill through the start of the next visual row
      -- so no single trailing character is left behind (merge-safe whether visual_line_bounds
      -- stops before or at row_end).
      local end_target = e
      local nxt = core.ui.visual_move(v.id, cur_s, 1, 0)
      local nxt_s = core.ui.visual_line_bounds(v.id, nxt)
      if nxt_s > e and e < eff_line_end then
        local ch = buf:read(e, 1)
        if ch ~= " " and ch ~= "\t" and ch ~= "\n" then
          end_target = math.min(nxt_s, eff_line_end)
        end
      end
      if pos < end_target then
        target = end_target
      elseif pos == end_target and end_target < hi and buf:read(end_target, 1) == "\n" then
        target = end_target + 1
      else
        return
      end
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
        if nxt_s <= p or nxt_s >= hi then
          reached_end = true
          break
        end
        p = nxt_s
      end
      target = reached_end and hi or p
    else
      local p = cur_s
      for _ = 1, -n do
        local prv = core.ui.visual_move(v.id, p, -1, 0)
        local prv_s = core.ui.visual_line_bounds(v.id, prv)
        if prv_s >= p or prv_s <= lo then
          if prv_s < lo then p = lo end
          break
        end
        p = prv_s
      end
      target = p
    end
    prepend = target < pos
  end
  target = math.max(lo, math.min(target, hi))
  if target == pos then return end
  local s, e = pos, target
  if e < s then s, e = e, s end
  s = math.max(lo, s)
  e = math.min(hi, e)
  if e <= s then return end
  kill.kill(edit.delete(buf, s, e), prepend)
  v:set_point(s)
end, "Kill to the end of the visual row, or N visual rows with a prefix argument")

kill.kill_commands.kill_visual_line = true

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

commands.define("toggle_wrap_at_fill_column", function()
  local buf = buffer.current()
  local on = not (vars.get("wrap_at_fill_column", buf) and modes.is_minor_enabled(buf, MODE_NAME))
  vars.set_local(buf, "wrap_at_fill_column", on)
  if on and not modes.is_minor_enabled(buf, MODE_NAME) then
    buf._visual_line_explicit = true
    modes.enable_minor(buf, MODE_NAME)
  end
  invalidate_buf_views(buf)
  echo.show(on and "Lines wrap at column " .. vars.get("fill_column", buf) or "Lines wrap at the window's edge")
end, "Wrap long lines at fill_column, or at the window's edge again")

hooks.add("buffer_opened", maybe_auto_enable)
hooks.add("help-mode_hook", maybe_auto_enable)
hooks.add("messages-mode_hook", maybe_auto_enable)
hooks.add("text-mode_hook", maybe_auto_enable)
hooks.add("view_buffer_changed", function(v, buf)
  maybe_auto_enable(buf)
  sync_view_wrap(v)
end)
hooks.add("view_before_sync", sync_view_wrap)
hooks.add("pre_command", function()
  ensure_bindings_hook()
  refresh_wrap_map()
end)

M.keymap = wrap_map
M.refresh_keymap = refresh_wrap_map
M.should_auto_wrap = should_auto_wrap
return M
