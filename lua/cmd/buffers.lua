-- cmd.buffers: multi-buffer switching, killing, *Messages*, and read-only toggle.
--
-- Commands (bound in keymap presets, not here)
--   switch_to_buffer              prompt with Tab completion over live buffers; empty uses 2nd MRU;
--                                 non-existent name creates a new non-special buffer
--   switch_to_buffer_other_window same as switch_to_buffer, displayed in another window (selected)
--   kill_buffer                   kills current buffer (confirms if modified and not special)
--   view_messages                 switches to *Messages* buffer
--   read_only_mode                toggles buf.read_only and echoes status
local commands = require "commands"
local prompt = require "prompt"
local buffer = require "buffer"
local view = require "view"
local echo = require "echo"

local M = {}

local function common_prefix(names)
  local prefix = names[1]
  for i = 2, #names do
    local s = names[i]
    local max = math.min(#prefix, #s)
    local k = 0
    while k < max and prefix:byte(k + 1) == s:byte(k + 1) do k = k + 1 end
    prefix = prefix:sub(1, k)
  end
  return prefix
end

local function complete_buffer(text)
  local matches = {}
  for _, b in ipairs(buffer.list()) do
    if b.name:sub(1, #text) == text then
      matches[#matches + 1] = b.name
    end
  end
  if #matches == 0 then return nil end
  if #matches == 1 then return matches[1] end
  return common_prefix(matches)
end

local function do_switch_to_buffer(other_window)
  local list = buffer.list()
  local default_buf = list[2] or list[1]
  local text = prompt.read("switch to buffer", { complete = complete_buffer })
  if text == nil then return end
  local target
  if text == "" then
    target = default_buf
  else
    target = buffer.get(text) or buffer.new(text)
  end
  if target then
    if other_window then
      require("window").display_buffer(target, { select = true, other = true })
    else
      view.current():set_buffer(target)
      buffer.set_current(target)
    end
  end
end

commands.define("switch_to_buffer", function()
  do_switch_to_buffer(false)
end, "Switch to another buffer")

commands.define("switch_to_buffer_other_window", function()
  do_switch_to_buffer(true)
end, "Switch to another buffer in another window")

commands.define("kill_buffer", function()
  local buf = buffer.current()
  if buf:is_dirty() and not buf.special then
    if not prompt.yes_no("Kill modified buffer?") then return end
  end
  buffer.kill(buf)
end, "Kill the current buffer")

commands.define("view_messages", function()
  local msg = buffer.get_or_create("*Messages*", { special = true, read_only = true })
  view.current():set_buffer(msg)
  buffer.set_current(msg)
end, "Switch to the *Messages* buffer")

commands.define("read_only_mode", function()
  local buf = buffer.current()
  buf._dired_view_restore_ro = nil
  buf.read_only = not buf.read_only
  echo.show(buf.read_only and "Read-only mode enabled" or "Read-only mode disabled")
end, "Toggle read-only mode for the current buffer")

function M.bind(_map) end

return M
