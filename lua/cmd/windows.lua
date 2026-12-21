-- cmd.windows: window commands. Key bindings live in the keymaps (lua/keys/*.lua).
--
-- Commands: split_window_below, split_window_right, other_window (numeric prefix = count,
-- negative goes back), delete_window, delete_other_windows, balance_windows,
-- scroll_other_window (the next window by its visible lines minus 2, or by the numeric
-- prefix in lines; a bare "-" prefix scrolls a screen back),
-- text_scale_increase, text_scale_decrease, text_scale_reset.
local commands = require "commands"
local window = require "window"
local config = require "config"
local vars = require "vars"
local echo = require "echo"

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

return M
