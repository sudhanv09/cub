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
local M = {}
local lists = {}

-- A list is replaced, never changed, so hooks may add and remove hooks while
-- it runs and running one allocates nothing.
function M.add(name, fn)
  local list = { unpack(lists[name] or {}) }
  list[#list + 1] = fn
  lists[name] = list
  return fn
end

function M.remove(name, fn)
  local old = lists[name]
  if not old then return end
  local list = {}
  for i = 1, #old do
    if old[i] ~= fn then list[#list + 1] = old[i] end
  end
  lists[name] = list
end

function M.run(name, ...)
  local list = lists[name]
  if not list then return end
  for i = 1, #list do
    local ok, err = pcall(list[i], ...)
    if not ok then require("echo").error("hook " .. name .. ": " .. tostring(err)) end
  end
end

function M.run_filter(name, value, ...)
  local list = lists[name]
  if not list then return value end
  for i = 1, #list do
    local ok, res = pcall(list[i], value, ...)
    if not ok then
      require("echo").error("hook " .. name .. ": " .. tostring(res))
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
