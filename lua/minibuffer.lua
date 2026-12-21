-- minibuffer: prompts read in a real buffer shown in the bottom row; nestable.
--
-- Frozen interface (Phase 2 contract; prompt.lua delegates here, keyboard_quit and isearch
-- depend on it):
--   minibuffer.read(label, opts?) -> text | nil      only inside a command (yields until done)
--     opts: same as prompt.read in 0.2 (initial, complete, on_change(text, state),
--           keys = { [key] = fn(state) }, history label = label) plus
--           exclusive = true  single-key mode: no text editing, unbound keys ignored
--                             (yes/no, query-replace answers)
--     state: { text (assignable: replaces the input), error (assignable: prompt drawn with
--             the "error" face), accept(), cancel() }
--   minibuffer.active() -> session | nil              innermost session
--   minibuffer.depth() -> n
--   minibuffer.abort()                                 cancels the innermost session (C-g)
local M = {}

function M.active() return nil end
function M.depth() return 0 end
function M.abort() end

return M
