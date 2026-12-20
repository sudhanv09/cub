-- echo: the one-line message area. Keeps the last message so tests and
-- commands can read it back.
local core = require "core"

local M = { last = "", last_error = false }

function M.show(text, is_error)
  text = text or ""
  M.last = text
  M.last_error = is_error and true or false
  core.ui.echo(text, is_error)
end

function M.error(text)
  M.show(text, true)
end

function M.clear()
  M.show("", false)
end

return M
