-- timer: many Lua timers on top of the single one-shot platform timer.
--
-- API
--   timer.after(ms, fn) -> handle    fn runs once after ms milliseconds (errors go to echo).
--                                     handle.due is the absolute due time (core.sys.now() clock)
--   timer.cancel(handle)             no-op for a timer that already ran or was cancelled
--   timer.fire(now?)                 called by main on every TIMER event: runs every due timer
--                                     once, in due order (ties: creation order), then re-arms the
--                                     platform timer for the nearest remaining one. `now` (ms)
--                                     overrides the clock (tests). Timers created while firing
--                                     run on a later fire, never in the same one.
--   timer.pending() -> number        timers waiting to run
local core = require "core"
local echo = require "echo"

local M = {}
local timers = {}
local counter = 0

local function rearm()
  local nearest
  for i = 1, #timers do
    local due = timers[i].due
    if not nearest or due < nearest then nearest = due end
  end
  if nearest then
    core.sys.set_timer(math.max(1, nearest - core.sys.now()))
  else
    core.sys.set_timer(0)
  end
end

local function remove(h)
  for i = #timers, 1, -1 do
    if timers[i] == h then table.remove(timers, i) return end
  end
end

function M.after(ms, fn)
  if type(ms) ~= "number" or ms < 0 then error("timer.after: ms must be a number >= 0", 2) end
  if type(fn) ~= "function" then error("timer.after: fn must be a function", 2) end
  counter = counter + 1
  local h = { due = core.sys.now() + ms, fn = fn, id = counter, active = true }
  timers[#timers + 1] = h
  rearm()
  return h
end

function M.cancel(h)
  if not h or not h.active then return end
  h.active = false
  remove(h)
  rearm()
end

function M.pending() return #timers end

function M.fire(now)
  now = now or core.sys.now()
  local due = {}
  for i = 1, #timers do
    if timers[i].due <= now then due[#due + 1] = timers[i] end
  end
  table.sort(due, function(a, b)
    if a.due ~= b.due then return a.due < b.due end
    return a.id < b.id
  end)
  for i = 1, #due do remove(due[i]) end
  for i = 1, #due do
    local h = due[i]
    -- An earlier timer of this batch may have cancelled a later one.
    if h.active then
      h.active = false
      local ok, err = require("quit").call(h.fn)
      if not ok then echo.error("timer: " .. tostring(err)) end
    end
  end
  rearm()
end

return M
