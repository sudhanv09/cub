-- prompt: minibuffer-style prompts on the echo line, implemented with coroutines.
-- SKELETON (wave 2, slice "loop"): replace the implementation, keep the API.
--
-- API
--   prompt.read(label, opts) -> text|nil   only inside a command (it yields until answered)
--     opts.initial                 starting text
--     opts.complete(text) -> text  Tab completion
--     opts.on_change(text)         after every edit of the text (incremental search)
--     opts.keys = { [key] = function(state) }   extra bindings; state = { text, accept(), cancel() }
--     Enter accepts, Escape / C-g cancel (nil), Backspace deletes one character.
--     Shows "label: text" on the echo line; history per label.
--   prompt.yes_no(label) -> bool          single key y / n (Escape = false)
--   prompt.active() -> bool
local M = {}

function M.read(label, opts) return nil end
function M.yes_no(label) return false end
function M.active() return false end

return M
