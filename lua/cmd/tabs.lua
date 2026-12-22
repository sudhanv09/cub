-- cmd.tabs: tab commands (tabs.lua holds the tabs and draws the bar). Key bindings live in the
-- keymaps (lua/keys/*.lua).
--
-- Commands: tab_new (C-x t 2), tab_close (C-x t 0), tab_close_others (C-x t 1),
-- tab_next (C-x t o, C-tab) and tab_previous (C-x t O, C-S-tab), both taking a numeric
-- prefix as the number of tabs to move; tab_rename (C-x t r, empty input returns to the buffer
-- name), switch_to_buffer_other_tab (C-x t b) and find_file_other_tab (C-x t f), which open
-- in a new tab; tab_bar_mode (defined by tabs.lua) toggles the bar.
local buffer = require "buffer"
local commands = require "commands"
local files = require "cmd.files"
local prompt = require "prompt"
local sources = require "completion_sources"
local tabs = require "tabs"
local window = require "window"

local M = {}

commands.define("tab_new", function()
  tabs.new()
end, "Open a new tab showing the current buffer")

commands.define("tab_close", function()
  tabs.close()
end, "Close the current tab")

commands.define("tab_close_others", function()
  tabs.close_others()
end, "Close every tab but the current one")

local function step(n)
  tabs.select((tabs.index() - 1 + n) % tabs.count() + 1)
end

commands.define("tab_next", function()
  step(commands.numeric_prefix(1))
end, "Select the next tab; a numeric prefix selects the Nth next (or previous)")

commands.define("tab_previous", function()
  step(-commands.numeric_prefix(1))
end, "Select the previous tab; a numeric prefix selects the Nth previous (or next)")

commands.define("tab_rename", function()
  local name = prompt.read("rename tab (empty for automatic)")
  if name then tabs.rename(name) end
end, "Name the current tab; an empty name follows the current buffer again")

commands.define("switch_to_buffer_other_tab", function()
  local list = buffer.list()
  local default_buf = list[2] or list[1]
  local text = prompt.read("switch to buffer in other tab", { source = sources.buffers() })
  if text == nil then return end
  local target = text == "" and default_buf or buffer.get(text) or buffer.new(text)
  tabs.new()
  window.set_buffer(window.current(), target)
end, "Show a buffer in a new tab")

commands.define("find_file_other_tab", function()
  local buf = buffer.current()
  local dir = buf.path and buf.path:match("^(.*/)") or buf.dired and buf.dired.dir .. "/" or ""
  local path = prompt.read("open in other tab",
    { initial = (dir:gsub("//+", "/")), source = sources.files() })
  if path == nil or path == "" then return end
  tabs.new()
  local opened = tabs.index()
  if not files.visit(sources.expand(path)) then tabs.close(opened) end
end, "Open a file or directory in a new tab")

return M
