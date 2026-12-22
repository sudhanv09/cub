-- completion_list: the *Completions* window of the innermost minibuffer session.
--
-- Frozen interface (0.4.2 contract)
--   list.show(owner, result)   shows result.items in *Completions* without selecting its window;
--                              owner is the minibuffer session. Replaces a list already shown.
--   list.hide()                kills the buffer and restores the window it was shown in
--   list.owner() -> session | nil
--   list.move(delta) -> cand | nil   moves the highlight (wraps), returns the candidate
--   list.current() -> cand | nil     the highlighted candidate
--   list.page(dir)             scrolls the list by a page (1 down, -1 up), wrapping
-- Buffer text: a header line, a blank line, then one candidate per line.
local buffer = require "buffer"
local edit = require "edit"
local window = require "window"

local M = {}

local NAME = "*Completions*"
local shown = nil -- { owner, result, buf, win }

function M.owner() return shown and shown.owner end

function M.show(owner, result)
  M.hide()
  local buf = buffer.get_or_create(NAME, { special = true })
  local lines = { #result.items .. " possible completions:", "" }
  for _, c in ipairs(result.items) do lines[#lines + 1] = c.text end
  edit.replace(buf, 0, buf:len(), table.concat(lines, "\n"), { undo = false })
  shown = { owner = owner, result = result, buf = buf, win = window.display_buffer(buf) }
end

function M.hide()
  local s = shown
  if not s then return end
  shown = nil
  if not s.win.deleted and s.win.view.buf == s.buf then window.quit_window(s.win) end
  buffer.kill(s.buf)
end

function M.move() end
function M.current() end
function M.page() end

return M
