-- bindings: the default keymap. Every command module defines its commands and
-- binds its own keys in `bind(map)`, so features never edit a shared file:
-- adding a module is one line in MODULES (and one in src/lua_embed.c3).
local keymap = require "keymap"

local MODULES = {
  "cmd.basic",   -- typing, deletion, motion, selection, undo/redo
  "cmd.kill",    -- copy / cut / paste (system clipboard; kill ring in D11)
  "cmd.search",  -- incremental search
  "cmd.files",   -- save, save as, quit
}

for _, name in ipairs(MODULES) do
  require(name).bind(keymap.global)
end

return { modules = MODULES }
