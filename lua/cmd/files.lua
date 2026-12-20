-- cmd.files: save, save as and quit (0.1 behavior).
-- Wave 4 (D10) adds open, revert, external-change detection, autosave and the title here.
--
-- Commands
--   save     C-s     buffer without a path -> save_as; echo "Saved <path>" or
--                    "Save failed: <err>" (error)
--   save_as  C-S-s   prompt "save as: " (initial: current path); empty answer or Escape echoes
--                    "Save cancelled"
--   quit     C-q     clean buffer: quit. Dirty: the first quit echoes "Unsaved changes!
--                    Press Ctrl+Q again to quit" (error); a second consecutive quit quits;
--                    any other command in between cancels. Window close runs this command.
-- M.bind(map)
local core = require "core"
local keymap = require "keymap"
local commands = require "commands"
local prompt = require "prompt"
local buffer = require "buffer"
local echo = require "echo"

local M = {}

local function save_to(buf, path)
  local ok, err = buf:save(path)
  if ok then
    echo.show("Saved " .. buf.path)
  else
    echo.error("Save failed: " .. tostring(err))
  end
end

commands.define("save_as", function()
  local buf = buffer.current()
  local path = prompt.read("save as", { initial = buf.path or "" })
  if path == nil or path == "" then
    echo.show("Save cancelled")
    return
  end
  save_to(buf, path)
end, "save the buffer under a new path")

commands.define("save", function()
  local buf = buffer.current()
  if not buf.path then return commands.run("save_as") end
  save_to(buf)
end, "save the buffer")

commands.define("quit", function()
  if not buffer.current():is_dirty() or commands.last == "quit" then
    core.sys.quit()
  else
    echo.error("Unsaved changes! Press Ctrl+Q again to quit")
  end
end, "quit (twice when there are unsaved changes)")

function M.bind(map)
  keymap.bind(map, "C-s", "save")
  keymap.bind(map, "C-S-s", "save_as")
  keymap.bind(map, "C-q", "quit")
end

return M
