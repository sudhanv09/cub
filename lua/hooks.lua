-- hooks: named lists of functions run by the editor at fixed points.
-- An error in one hook is shown on the echo line; the other hooks and the
-- caller keep running.
--
-- API
--   hooks.add(name, fn) -> fn
--   hooks.remove(name, fn)
--   hooks.run(name, ...)                 calls every hook with (...); return values are ignored
--   hooks.run_filter(name, value, ...) -> value
--                                        calls each hook as fn(value, ...); nil keeps the current
--                                        value, any other return replaces it; false stops and is
--                                        returned; errors are echoed and that hook is skipped
--   hooks.clear(name)
--
-- Hook names used by the editor:
--   before_change(buf, start, finish)          text in [start, finish) is about to change
--   after_change(buf, start, new_finish, old_len)
--   pre_command(name) / post_command(name)
--   newline(false, buf, view)                  a filter: true when RET did something else than
--                                              inserting a newline
--   pre_event(ev)                              every dispatched event, before it is handled; ev is
--                                              valid only during the call
--   post_event()                               every dispatched event (keys, mouse motion,
--                                              timers ...), before the views are synced
--   before_save(buf) / after_save(buf)
--   buffer_opened(buf)
--   buffer_loaded(buf)                         buf:load replaced the text without change hooks
--   theme_changed(name)                        a theme was applied anew (lua/themes.lua)
--   exit()                                     cub is leaving (core.sys.quit)
local quit = require "quit"

local M = {}
local lists = {}

-- A list is replaced, never changed, so hooks may add and remove hooks while
-- it runs and running one allocates nothing.
-- list.open is true iff at least one hook in the list is not cub's own @lua/ code,
-- allowing hot-path hook dispatch to call pcall directly when all hooks are built-in.
function M.add(name, fn)
  local old = lists[name]
  local list = { unpack(old or {}) }
  list[#list + 1] = fn
  list.open = (old and old.open) or not quit.is_ours(fn)
  lists[name] = list
  return fn
end

function M.remove(name, fn)
  local old = lists[name]
  if not old then return end
  local list = {}
  local open = false
  for i = 1, #old do
    local f = old[i]
    if f ~= fn then
      list[#list + 1] = f
      if not open and not quit.is_ours(f) then open = true end
    end
  end
  list.open = open
  lists[name] = list
end

local echo_mod
local function report(msg)
  if not echo_mod then echo_mod = require "echo" end
  echo_mod.error(msg)
end

-- Fixed parameters instead of varargs (`...` is NYI in LuaJIT and aborts traces
-- across every hook on the keystroke path; every hook in cub takes at most 4 args).
function M.run(name, a, b, c, d)
  local list = lists[name]
  if not list then return end
  if not list.open then
    for i = 1, #list do
      local ok, err = pcall(list[i], a, b, c, d)
      if not ok then report("hook " .. name .. ": " .. tostring(err)) end
    end
    return
  end
  for i = 1, #list do
    local ok, err = quit.call(list[i], a, b, c, d)
    if not ok then report("hook " .. name .. ": " .. tostring(err)) end
  end
end

function M.run_filter(name, value, a, b, c)
  local list = lists[name]
  if not list then return value end
  if not list.open then
    for i = 1, #list do
      local ok, res = pcall(list[i], value, a, b, c)
      if not ok then
        report("hook " .. name .. ": " .. tostring(res))
      elseif res == false then
        return false
      elseif res ~= nil then
        value = res
      end
    end
    return value
  end
  for i = 1, #list do
    local ok, res = quit.call(list[i], value, a, b, c)
    if not ok then
      report("hook " .. name .. ": " .. tostring(res))
    elseif res == false then
      return false
    elseif res ~= nil then
      value = res
    end
  end
  return value
end

function M.clear(name)
  lists[name] = nil
end

return M
