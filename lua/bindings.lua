-- bindings: the default keymap. Every command module defines its commands and
-- binds its own keys in `bind(map)`, so features never edit a shared file:
-- adding a module is one line in MODULES (and one in src/lua_embed.c3).
local keymap = require "keymap"

local MODULES = {
  "cmd.basic",   -- typing, deletion, motion, selection, undo/redo
  "cmd.indent",  -- after basic: replaces Enter and Tab
  "cmd.kill",    -- copy / cut / paste, kill ring
  "cmd.word",    -- word motion, kills, case
  "cmd.line",    -- line editing
  "cmd.search",  -- search, query-replace
  "cmd.nav",     -- go to line, brackets, paragraphs, mark ring, recenter
  "cmd.files",   -- save, save as, open, revert, autosave, quit
  "cmd.buffers", -- multi-buffer switching, killing, *Messages*, read-only
}

for _, name in ipairs(MODULES) do
  require(name).bind(keymap.global)
end

return { modules = MODULES }
