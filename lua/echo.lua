-- echo: the one-line message area. Keeps the last message so tests and
-- commands can read it back, and logs non-empty messages into *Messages*.
-- While a minibuffer covers that line the message is drawn after its input
-- (src/api_ui.c3), never part of it, and cleared by the next key, button press
-- or edit (minibuffer.lua).
local core = require "core"

-- `count` goes up with every message shown: has one come since?
local M = { last = "", last_error = false, count = 0 }

local MAX_LINES = 1000
local logging = false

local function log_message(text)
  if logging or text == "" then return end
  logging = true
  pcall(function()
    local buffer = require "buffer"
    local edit = require "edit"
    local msg = buffer.get_or_create("*Messages*", { special = true, read_only = true })
    buffer.with_writable(msg, function()
      edit.insert(msg, msg:len(), text .. "\n", { undo = false, force = true })
      -- Trailing newline produces one extra empty line in line_count().
      local excess = msg:line_count() - (MAX_LINES + 1)
      if excess > 0 then
        edit.delete(msg, 0, msg:line_to_byte(excess), { undo = false, force = true })
      end
    end)
  end)
  logging = false
end

-- quiet: not kept in *Messages* (what only describes the place of point).
function M.show(text, is_error, quiet)
  text = text or ""
  M.last = text
  M.last_error = is_error and true or false
  M.count = M.count + 1
  core.ui.echo(text, is_error)
  if text ~= "" and not quiet then log_message(text) end
end

function M.error(text)
  M.show(text, true)
end

function M.clear()
  M.last = ""
  M.last_error = false
  core.ui.echo("", false)
end

return M
