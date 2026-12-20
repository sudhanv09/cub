-- cmd.kill: copy / cut / paste through the system clipboard (0.1 behavior).
-- SKELETON (wave 3, slice "edit"): replace the implementation, keep the API.
-- Wave 4 (D11) turns this module into the kill ring.
--
-- Commands
--   copy   C-c   copies the selection to the clipboard (echo "Copied N bytes")
--   cut    C-x   copies, then deletes the selection (echo "Cut N bytes")
--   paste  C-v   inserts the clipboard text, replacing an active selection
-- M.bind(map)
local M = {}

function M.bind(map) end

return M
