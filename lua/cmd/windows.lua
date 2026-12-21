-- cmd.windows: window commands. Key bindings live in the keymaps (lua/keys/*.lua).
--
-- Commands: split_window_below, split_window_right, other_window (numeric prefix = count,
-- negative goes back), delete_window, delete_other_windows, balance_windows,
-- scroll_other_window (the next window by its visible lines minus 2, or by the numeric
-- prefix in lines; a bare "-" prefix scrolls a screen back).
local commands = require "commands"
local window = require "window"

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

return M
