jit.off()
local H = dofile("test/lua/helpers.lua")
local core = require "core"
local timer = require "timer"
local echo = require "echo"

local armed = {}
local real = core.sys.set_timer
core.sys.set_timer = function(ms) armed[#armed + 1] = ms; real(ms) end

local log = {}
local function rec(n) return function() log[#log + 1] = n end end
local function take() local l = table.concat(log, ","); log = {}; return l end

H.ok(not pcall(timer.after, "x", rec("a")))
H.ok(not pcall(timer.after, 10, nil))

local t0 = core.sys.now()
local a = timer.after(100, rec("a"))
local b = timer.after(50, rec("b"))
local c = timer.after(100, rec("c"))
H.eq(timer.pending(), 3)
H.ok(a.due >= t0 + 100 and a.due < t0 + 1000)
H.ok(armed[#armed] <= 50 and armed[#armed] >= 1, "armed for the nearest timer")

timer.fire(b.due - 1)
H.eq(take(), "")
timer.fire(b.due)
H.eq(take(), "b")
H.eq(timer.pending(), 2)
H.ok(armed[#armed] > 50 and armed[#armed] <= 100, "re-armed for the next one")
timer.fire(c.due + 5)
H.eq(take(), "a,c", "due order, ties by creation")
H.eq(timer.pending(), 0)
H.eq(armed[#armed], 0, "platform timer cleared")
timer.fire(c.due + 1000)
H.eq(take(), "", "timers run once")

-- cancel
local d = timer.after(10, rec("d"))
local e = timer.after(20, rec("e"))
timer.cancel(d)
timer.cancel(d)
H.eq(timer.pending(), 1)
timer.fire(e.due + 1)
H.eq(take(), "e")
timer.cancel(e) -- already ran: no-op
H.eq(timer.pending(), 0)

-- a timer cancelling a later one in the same batch
local later
local first = timer.after(10, function() timer.cancel(later); log[#log + 1] = "first" end)
later = timer.after(10, rec("later"))
timer.fire(later.due + 1)
H.eq(take(), "first")

-- errors are contained
timer.after(10, function() error("tick failed", 0) end)
local ok_t = timer.after(20, rec("after_error"))
timer.fire(ok_t.due + 1)
H.eq(take(), "after_error")
H.eq(echo.last, "timer: tick failed")
H.eq(echo.last_error, true)

-- timers created while firing wait for the next fire
local nested
timer.after(5, function() nested = timer.after(0, rec("nested")) end)
timer.fire(core.sys.now() + 100)
H.eq(take(), "")
H.eq(timer.pending(), 1)
H.ok(armed[#armed] >= 1)
timer.fire(nested.due + 1)
H.eq(take(), "nested")

-- the TIMER event reaches timer.fire
local ev = H.key_event("a")
ev.kind = core.EV.TIMER
timer.after(0, rec("event"))
H.dispatch(ev)
H.eq(take(), "event")
core.sys.set_timer = real
