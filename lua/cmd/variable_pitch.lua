-- variable_pitch: variable-pitch (proportional) views.
--
-- Minor mode `variable_pitch_mode` switches a buffer to the prose family
-- (prose_font_family), so glyphs use their own font's advances. The
-- buffer-local `variable_pitch` variable is the source of truth the mode
-- mirrors: a major mode's init may set it, and the mode syncs views from
-- it on view_before_sync. Chrome buffers (leading space) stay monospace.
--
--   variable_pitch_mode   toggles the mode on the current buffer
local vars = require "vars"
local modes = require "modes"
local commands = require "commands"
local echo = require "echo"
local buffer = require "buffer"
local hooks = require "hooks"

local M = {}

local function is_chrome_buf(buf)
  return not buf or (type(buf.name) == "string" and buf.name:sub(1, 1) == " ")
end

-- Syncs the minor mode from the buffer-local variable, and the variable
-- from the mode. Returns true when the view's family may have changed.
local function sync_buffer(buf)
  if is_chrome_buf(buf) then return false end
  local on = vars.info("variable_pitch") and vars.get("variable_pitch", buf) or false
  local enabled = modes.is_minor_enabled(buf, "variable_pitch_mode")
  if on and not enabled then
    modes.enable_minor(buf, "variable_pitch_mode")
  elseif not on and enabled then
    modes.disable_minor(buf, "variable_pitch_mode")
  end
  return true
end

modes.define_minor("variable_pitch_mode", {
  lighter = " Variable Pitch",
  global = false,
  doc = "Draw the buffer in the proportional prose family.",
  on_enable = function(buf)
    if not is_chrome_buf(buf) then vars.set_local(buf, "variable_pitch", true) end
  end,
  on_disable = function(buf)
    if not is_chrome_buf(buf) then vars.set_local(buf, "variable_pitch", false) end
  end,
})

commands.define("variable_pitch_mode", function()
  local buf = buffer.current()
  local on = modes.toggle_minor(buf, "variable_pitch_mode")
  echo.show("variable_pitch_mode" .. (on and " enabled" or " disabled"))
end, "Toggle variable-pitch (proportional) display for the current buffer")

hooks.add("view_before_sync", function(v)
  if v.buf then sync_buffer(v.buf) end
end)
hooks.add("buffer_opened", function(buf)
  if buf then sync_buffer(buf) end
end)

function M.sync(buf) return sync_buffer(buf) end

return M
