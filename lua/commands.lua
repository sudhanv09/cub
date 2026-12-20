-- commands: named commands and the command loop.
-- SKELETON (wave 2, slice "loop"): replace the implementation, keep the API.
--
-- API
--   commands.define(name, fn, doc)     fn(...) runs inside a coroutine and may call prompt.read
--   commands.get(name) -> { name, fn, doc } | nil
--   commands.run(cmd, ...)             cmd = name or function. Runs pre_command, the command
--                                       (in a coroutine), and when it finishes post_command,
--                                       undo.command_done(buffer.current(), name) and
--                                       view.current():sync(). A command suspended in a prompt
--                                       finishes later, when the prompt resumes it.
--   commands.this / commands.last      name of the running / previously finished command
--   commands.busy() -> bool            a command is suspended (waiting in a prompt)
-- Errors inside a command are shown with echo.error and never propagate.
local M = {}
local registry = {}

function M.define(name, fn, doc)
  registry[name] = { name = name, fn = fn, doc = doc }
end

function M.get(name) return registry[name] end

function M.run(cmd, ...)
  local entry = type(cmd) == "string" and registry[cmd] or { name = "<anonymous>", fn = cmd }
  if not entry or not entry.fn then
    require("echo").error("unknown command: " .. tostring(cmd))
    return
  end
  local ok, err = pcall(entry.fn, ...)
  if not ok then require("echo").error(tostring(err)) end
end

function M.busy() return false end

return M
