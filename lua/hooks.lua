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
--   pre_event(ev)                              every dispatched event, before it is handled; ev is
--                                              valid only during the call
--   post_event()                               every dispatched event (keys, mouse motion,
--                                              timers ...), before the views are synced
--   before_save(buf) / after_save(buf)
--   buffer_opened(buf)
--   theme_changed(name)                        a theme was applied anew (lua/themes.lua)
local M = {}
local lists = {}

function M.add(name, fn)
  local list = lists[name]
  if not list then
    list = {}
    lists[name] = list
  end
  list[#list + 1] = fn
  return fn
end

function M.remove(name, fn)
  local list = lists[name]
  if not list then return end
  for i = #list, 1, -1 do
    if list[i] == fn then table.remove(list, i) end
  end
end

function M.run(name, ...)
  local list = lists[name]
  if not list or #list == 0 then return end
  -- Copy so hooks may add/remove hooks while running.
  local copy = { unpack(list) }
  for i = 1, #copy do
    local ok, err = pcall(copy[i], ...)
    if not ok then require("echo").error("hook " .. name .. ": " .. tostring(err)) end
  end
end

function M.run_filter(name, value, ...)
  local list = lists[name]
  if not list or #list == 0 then return value end
  local copy = { unpack(list) }
  for i = 1, #copy do
    local ok, res = pcall(copy[i], value, ...)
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
