-- timer: many Lua timers on top of the single one-shot platform timer.
-- SKELETON (wave 2, slice "loop"): replace the implementation, keep the API.
--
-- API
--   timer.after(ms, fn) -> handle    fn runs once after ms milliseconds (errors go to echo)
--   timer.cancel(handle)
--   timer.fire()                     called by main on every TIMER event
local M = {}

function M.after(ms, fn) return {} end
function M.cancel(h) end
function M.fire() end

return M
