-- cmd.kill: copy / cut / paste through the system clipboard (0.1 behavior).
-- Wave 4 (D11) turns this module into the kill ring.
--
-- Commands
--   copy   C-c   copies the selection to the clipboard (echo "Copied N bytes")
--   cut    C-x   copies, then deletes the selection (echo "Cut N bytes")
--   paste  C-v   inserts the clipboard text, replacing an active selection
-- M.bind(map)
local core = require "core"
local commands = require "commands"
local keymap = require "keymap"
local buffer = require "buffer"
local view = require "view"
local echo = require "echo"
local basic = require "cmd.basic"

local M = {}

-- Copies the selection to the clipboard; returns its byte count or nil without a selection.
local function copy_selection()
  local s, e = view.current():selection()
  if not s then return nil end
  core.sys.clip_set(buffer.current():read(s, e - s))
  return e - s
end

commands.define("copy", function()
  local n = copy_selection()
  if n then echo.show(string.format("Copied %d bytes", n)) end
end, "Copy the selection to the clipboard")

commands.define("cut", function()
  local n = copy_selection()
  if not n then return end
  basic.delete_selection()
  echo.show(string.format("Cut %d bytes", n))
end, "Cut the selection to the clipboard")

commands.define("paste", function()
  local text = core.sys.clip_get()
  if text ~= "" then basic.insert_text(text) end
end, "Paste the clipboard text")

function M.bind(map)
  keymap.bind(map, "C-c", "copy")
  keymap.bind(map, "C-x", "cut")
  keymap.bind(map, "C-v", "paste")
end

return M
