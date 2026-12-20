-- edit: the only module that mutates text. Records undo, keeps markers in
-- place and runs the change hooks.
-- SKELETON (wave 2, slice "text"): replace the implementation, keep the API.
--
-- API
--   edit.insert(buf, pos, text, opts?) -> end_pos
--   edit.delete(buf, start, finish, opts?) -> removed_text
--   edit.replace(buf, start, finish, text, opts?) -> end_pos
--   opts.undo == false skips undo recording (used by the undo module itself)
--   edit.marker(buf, pos, advance?) -> m      m.pos follows every edit; with advance=true an
--                                              insertion exactly at m.pos moves it to the end
--   edit.release(m)
-- Hooks: before_change(buf, start, finish), after_change(buf, start, new_finish, old_len)
local core = require "core"

local M = {}

function M.insert(buf, pos, text, opts)
  core.buf.insert(buf.id, pos, text)
  return pos + #text
end

function M.delete(buf, s, e, opts)
  local removed = core.buf.read(buf.id, s, e - s)
  core.buf.delete(buf.id, s, e)
  return removed
end

function M.replace(buf, s, e, text, opts)
  M.delete(buf, s, e, opts)
  return M.insert(buf, s, text, opts)
end

function M.marker(buf, pos, advance)
  return { buf = buf, pos = pos, advance = advance and true or false }
end

function M.release(m) end

return M
