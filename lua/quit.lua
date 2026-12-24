-- quit: which Lua code a C-g may stop while it is stuck (src/quit.c3; experiment).
--
-- Every event starts closed: cub's own code runs to its end, so its state is never left half
-- changed. Code of packages, commands and the user runs open. No instruction of this file is
-- ever interrupted. C-g stops open package/user code; cub's own @lua/ functions and closed
-- regions (including edits) are never interrupted by impatient repeated C-g presses.
--
-- API
--   quit.call(fn, a, b, c, d) pcall with fn open when it is not a function of cub itself
--                             (fixed arity up to 4 args to stay JIT-compiled on hot paths)
--   quit.resume(co, ...)      coroutine.resume with co open
--   quit.close(edit?) -> was  closes the code up to quit.reopen(was) or quit.finish(was);
--                             edit = true marks an edit region (allow = -1)
--   quit.reopen(was)          restores allow to was (and re-raises if again was set)
--   quit.finish(was)          restores allow to was
--   quit.whole(fn) -> fn      fn run closed as an edit
local ffi = require "ffi"
ffi.cdef [[
typedef struct { int allow, quitting, again, presses, raised, waited; char msg[256]; } CubQuit;
CubQuit* cub_quit_state(void);
void cub_quit_test(int count);
]]
local Q = ffi.C.cub_quit_state()
local pcall, resume = pcall, coroutine.resume

local M = {}

local ours = setmetatable({}, { __mode = "k" })

local function is_ours(fn)
  local known = ours[fn]
  if known == nil then
    local info = type(fn) == "function" and debug.getinfo(fn, "S")
    known = not info or info.source:sub(1, 5) == "@lua/"
    ours[fn] = known
  end
  return known
end

M.is_ours = is_ours

-- Fixed parameters instead of varargs (`...` is NYI in LuaJIT and aborts traces
-- across every hook on the keystroke path). A quit caught inside an open callback
-- below a closed/edit region (e.g. a stuck after_change hook) ends with that callback
-- instead of aborting the enclosing edit; if quitting was already active before the
-- callback started, keep it active so the enclosing open loop is still stopped.
function M.call(fn, a, b, c, d)
  if is_ours(fn) then return pcall(fn, a, b, c, d) end
  local was = Q.allow
  local was_quitting = Q.quitting
  Q.allow = 1
  local ok, res = pcall(fn, a, b, c, d)
  Q.allow = was
  if Q.quitting ~= 0 and was_quitting == 0 and was ~= 1 then
    Q.quitting = 0
  end
  return ok, res
end

function M.resume(co, a, b, c, d, e, f)
  local was = Q.allow
  local was_quitting = Q.quitting
  Q.allow = 1
  local r1, r2, r3, r4 = resume(co, a, b, c, d, e, f)
  Q.allow = was
  if Q.quitting ~= 0 and was_quitting == 0 and was ~= 1 then
    Q.quitting = 0
  end
  return r1, r2, r3, r4
end

function M.close(edit)
  local was = Q.allow
  if was >= 0 then Q.allow = edit and -1 or 0 end
  return was
end

local function raise()
  Q.again, Q.quitting, Q.raised = 0, 1, 0
  error(ffi.string(Q.msg), 0)
end

function M.reopen(was)
  Q.allow = was
  if was == 1 and Q.again ~= 0 then raise() end
end

function M.finish(was)
  Q.allow = was
  if was == 1 and Q.presses > 1 then raise() end
end

local function close_whole(was, ok, ...)
  Q.allow = was
  if not ok then error((...), 0) end
  M.reopen(was)
  return ...
end

function M.whole(fn)
  return function(...)
    return close_whole(M.close(true), pcall(fn, ...))
  end
end

return M
