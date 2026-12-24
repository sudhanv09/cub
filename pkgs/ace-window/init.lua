-- ace-window: go to a window by typing its label, after github.com/abo-abo/ace-window.
--
--   cub.use("ace-window", { keys = "123456789", bind = true })
--
-- ace_window (M-o unless bind = false) labels every window when there are more than two, and goes
-- to the other one when there are two. Before the label, m swaps that window with this one, x
-- closes it, o closes all others. C-u M-o swaps, C-u C-u M-o closes.
--
-- The labels are avy's: the avy package has to be there, but need not be loaded.
local labels = require "avy.labels"

local ACTIONS = { m = "swap", x = "close", o = "only" }

local function act(window, action)
  if action == "swap" then
    cub.window.swap(cub.window.current(), window)
    cub.window.select(window)
  elseif action == "close" then
    cub.window.delete(window)
  elseif action == "only" then
    cub.window.delete_others(window)
  else
    cub.window.select(window)
  end
end

return {
  doc = "Go to a window by its label",
  setup = function(_, opts)
    cub.command("ace_window", function()
      local prefix = cub.commands.prefix_arg
      local action = type(prefix) == "table" and (prefix[1] >= 16 and "close" or "swap") or nil
      local all, here = cub.window.list(), cub.window.current()
      if #all == 1 then return cub.echo.show("Only one window") end
      if #all == 2 then return act(all[1] == here and all[2] or all[1], action) end
      local places = {}
      for _, w in ipairs(all) do
        local line = math.min(w.view.scroll_line, w.view.buf:line_count() - 1)
        places[#places + 1] = { view = w.view, pos = w.view.buf:line_to_byte(line), window = w }
      end
      local place, chosen = labels.pick(places, { keys = opts.keys or "123456789", actions = ACTIONS, over = false })
      if place then act(place.window, chosen or action) end
    end, "Go to a window by its label; m swaps, x closes, o keeps only that one")
    if opts.bind ~= false then cub.bind("M-o", "ace_window") end
  end,
}
