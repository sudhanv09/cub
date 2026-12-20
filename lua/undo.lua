-- undo: per-buffer edit log, entirely in Lua.
-- SKELETON (wave 2, slice "text"): replace the implementation, keep the API.
--
-- API
--   undo.record(buf, kind, pos, text)   kind "insert" | "delete"; called by edit only
--   undo.boundary(buf)                  ends the current undo step
--   undo.command_done(buf, name)        called by the command loop after every command:
--                                        consecutive "self_insert" commands are merged into one
--                                        step (at most 20 characters, split when switching between
--                                        whitespace and non-whitespace); anything else ends the step
--   undo.undo(buf) -> pos|nil           reverts one step; returns where point should go
--   undo.redo(buf) -> pos|nil           redo is cleared by any new edit
--   undo.mark_saved(buf)  undo.is_dirty(buf) -> bool  undo.reset(buf)
local M = {}

function M.record(buf, kind, pos, text) end
function M.boundary(buf) end
function M.command_done(buf, name) end
function M.undo(buf) return nil end
function M.redo(buf) return nil end
function M.mark_saved(buf) end
function M.is_dirty(buf) return false end
function M.reset(buf) end

return M
