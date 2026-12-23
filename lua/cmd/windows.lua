-- cmd.windows: window commands. Key bindings live in the keymaps (lua/keys/*.lua).
--
-- Commands: split_window_below, split_window_right, other_window (numeric prefix = count,
-- negative goes back), delete_window, delete_other_windows, balance_windows,
-- scroll_other_window (the next window by its visible lines minus 2, or by the numeric
-- prefix in lines; a bare "-" prefix scrolls a screen back),
-- scroll_other_window_down (the same toward the start of the buffer),
-- windmove_left/right/up/down (directional focus through window rects),
-- window_swap (swap the selected window's buffer and view state with the next window),
-- transpose_frame (swap the orientation of every split),
-- enlarge_window (prefix lines, vertical), enlarge_window_horizontally and
-- shrink_window_horizontally (prefix columns), shrink_window_if_larger_than_buffer,
-- other_window_prefix (one-shot: the next command's displayed buffer goes to another window,
-- dropped when that command displays none),
-- text_scale_increase, text_scale_decrease, text_scale_reset,
-- toggle_fullscreen (leaving fullscreen restores the previous size).
local core = require "core"
local commands = require "commands"
local window = require "window"
local config = require "config"
local vars = require "vars"
local echo = require "echo"
local hooks = require "hooks"
local minibuffer = require "minibuffer"

local M = {}

commands.define("split_window_below", function()
  window.split("below")
end, "Split the selected window into two windows, one above the other")

commands.define("split_window_right", function()
  window.split("right")
end, "Split the selected window into two side-by-side windows")

commands.define("other_window", function()
  local n = commands.numeric_prefix(1)
  local win = window.current()
  local step = n < 0 and window.prev or window.next
  for _ = 1, math.abs(n) do win = step(win) end
  window.select(win)
end, "Select another window in cyclic order; a numeric prefix selects the Nth next (or previous)")

commands.define("delete_window", function()
  window.delete()
end, "Delete the selected window; its space goes to a neighbour")

commands.define("delete_other_windows", function()
  window.delete_others()
end, "Make the selected window fill the frame")

commands.define("balance_windows", function()
  window.balance()
end, "Make all windows the same size")

local function windmove(dir)
  if not window.windmove(dir) then echo.show("No window " .. dir) end
end

commands.define("windmove_left", function() windmove("left") end,
  "Select the window to the left of the selected window")
commands.define("windmove_right", function() windmove("right") end,
  "Select the window to the right of the selected window")
commands.define("windmove_up", function() windmove("up") end,
  "Select the window above the selected window")
commands.define("windmove_down", function() windmove("down") end,
  "Select the window below the selected window")

commands.define("window_swap", function()
  window.swap()
end, "Swap the selected window with the next window")

commands.define("transpose_frame", function()
  window.transpose()
end, "Transpose the window layout, swapping horizontal and vertical splits")

commands.define("enlarge_window", function()
  window.enlarge(commands.numeric_prefix(1))
end, "Enlarge the selected window by prefix lines (negative shrinks)")

commands.define("enlarge_window_horizontally", function()
  window.enlarge_horizontally(commands.numeric_prefix(1))
end, "Enlarge the selected window by prefix columns (negative shrinks)")

commands.define("shrink_window_horizontally", function()
  window.enlarge_horizontally(-commands.numeric_prefix(1))
end, "Shrink the selected window by prefix columns")

commands.define("shrink_window_if_larger_than_buffer", function()
  window.shrink_if_larger()
end, "Shrink the selected window if it is larger than its buffer")

commands.define("scroll_other_window_down", function()
  local p = commands.prefix_arg
  local lines
  if p == nil or p == "-" then
    lines = math.max(1, window.next().view:visible_lines() - 2)
    if p == nil then lines = -lines end
  else
    lines = -commands.numeric_prefix(1)
  end
  window.scroll_other(lines)
end, "Scroll the next window toward the start of the buffer")

commands.define("other_window_prefix", function()
  window.set_next_other(true)
end, "Make the next command display its buffer in another window")

hooks.add("post_command", function(name)
  if name == "other_window_prefix" then return end
  if name == "execute_extended_command" then
    local frame = commands.frame()
    if frame and frame.next_cmd then return end
    window.clear_next_other()
    return
  end
  -- Typing into a command's prompt runs ordinary commands while the prompt is active;
  -- they are part of the next command, not a command of their own.
  if minibuffer.active() then return end
  window.clear_next_other()
end)

commands.define("scroll_other_window", function()
  local p = commands.prefix_arg
  local lines
  if p == nil or p == "-" then
    lines = math.max(1, window.next().view:visible_lines() - 2)
    if p == "-" then lines = -lines end
  else
    lines = commands.numeric_prefix(1)
  end
  window.scroll_other(lines)
end, "Scroll the next window by a screen (minus 2 lines), or by the numeric prefix in lines")

local function scale_font(delta)
  local prev = config.font_px
  local px = prev + delta
  if px < 6 then px = 6 end
  if px > 96 then px = 96 end
  config.font_px = px
  local ok = config.apply()
  if not ok then
    config.font_px = prev
    return
  end
  echo.show(string.format("Font size: %gpx", config.font_px))
end

commands.define("text_scale_increase", function()
  scale_font(2 * commands.numeric_prefix(1))
end, "Increase the font size by 2px (multiplied by numeric prefix), clamped to [6, 96]")

commands.define("text_scale_decrease", function()
  scale_font(-2 * commands.numeric_prefix(1))
end, "Decrease the font size by 2px (multiplied by numeric prefix), clamped to [6, 96]")

commands.define("text_scale_reset", function()
  local info = vars.info("font_px")
  local target = config.base_font_px or (info and info.default) or 20
  local prev = config.font_px
  config.font_px = target
  local ok = config.apply()
  if not ok then
    config.font_px = prev
    return
  end
  echo.show(string.format("Font size: %gpx", config.font_px))
end, "Reset the font size to the configured size")

commands.define("toggle_fullscreen", function()
  local info = core.sys.window_info()
  if not info then return end
  local next_state = info.state == core.WIN.FULLSCREEN and core.WIN.NORMAL or core.WIN.FULLSCREEN
  core.sys.window_set_state(next_state)
  require("window_state").note()
end, "Toggle fullscreen; leaving restores the previous size")

return M
