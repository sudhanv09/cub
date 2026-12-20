-- cmd.files: save, save as and quit (0.1 behavior).
-- SKELETON (wave 3, slice "files"): replace the implementation, keep the API.
-- Wave 4 (D10) adds open, revert, external-change detection, autosave and the title here.
--
-- Commands
--   save     C-s     buffer without a path -> save_as; echo "Saved <path>" or
--                    "Save failed: <err>" (error)
--   save_as  C-S-s   prompt "save as: " (initial: current path); empty answer echoes
--                    "Save cancelled"
--   quit     C-q     clean buffer: quit. Dirty: the first quit echoes "Unsaved changes!
--                    Press Ctrl+Q again to quit" (error); a second consecutive quit quits;
--                    any other command in between cancels. Window close runs this command.
-- M.bind(map)
local M = {}

function M.bind(map) end

return M
