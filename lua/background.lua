-- background: changing files that may not be on screen.
--
-- API
--   background.open(path) -> buf, opened | nil, reason
--       The buffer visiting path, or one opened without showing it (opened = true: the caller
--       kills it). Refused while a newer autosave waits for its user's decision.
--   background.keep_unsaved(buf) -> reason | nil
--       Why buf must not be saved for its user: changes of its own, a kept autosave, write
--       protection.
--   background.insert(path, place, new_text?) -> "saved" | "unsaved", reason | nil, reason
--       Inserts text and saves the file. place(buf) -> pos, text, or nil and a reason, decides
--       on the buffer as it is then. A missing file is created with new_text, or refused. A
--       file open with reasons to keep it unsaved is changed in its buffer only: "unsaved".
--       On nil the file is as it was and the text is not in its buffer, unless the reason says so.
--   background.still_holds(buf, from, to, text) -> bool
--       Whether the markers from and to still enclose whole lines that start as text does. A
--       save hook that replaces lines can leave them elsewhere.
local buffer = require "buffer"
local core = require "core"
local edit = require "edit"
local hooks = require "hooks"
local undo = require "undo"

local M = {}

local function waiting_autosave(path)
  local files = require "cmd.files"
  if files.newer_autosave(path) or files.newer_autosave(core.file.realpath(path) or path) then
    return "there is an autosave of " .. path .. "; open the file and decide first"
  end
end

function M.open(path)
  local buf = buffer.find_by_path(path)
  if buf then return buf, false end
  local waiting = waiting_autosave(path)
  if waiting then return nil, waiting end
  buf = buffer.new()
  local ok, err = buf:load(path)
  if not ok then
    buffer.kill(buf)
    return nil, "cannot open " .. path .. ": " .. tostring(err)
  end
  hooks.run("buffer_opened", buf)
  return buf, true
end

function M.keep_unsaved(buf)
  return buf:is_dirty() and "the file had unsaved changes"
    or require("cmd.files").autosave_declined(buf) and "an autosave of the file is kept"
    or core.file.lstat(buf.path) and not core.file.writable(buf.path) and "the file is write-protected"
    or nil
end

function M.still_holds(buf, from, to, text)
  local first = text:match("^\n*[^\n]*"):gsub("[ \t\r]+$", "")
  return from.pos + #first <= to.pos and buf:read(from.pos, #first) == first
    and (to.pos == buf:len() or buf:read(to.pos - 1, 1) == "\n" or buf:read(to.pos, 1) == "\n")
end

function M.insert(path, place, new_text)
  local buf, opened
  if core.file.lstat(path) or buffer.find_by_path(path) then
    buf, opened = M.open(path)
    if not buf then return nil, opened end
  elseif new_text then
    local waiting = waiting_autosave(path)
    if waiting then return nil, waiting end
    buf, opened = buffer.new(path:match("([^/]+)$")), true
    buf:visit_new(path)
    edit.insert(buf, 0, new_text, { undo = false })
    hooks.run("buffer_opened", buf)
  else
    return nil, path .. " does not exist"
  end

  local function refuse(reason)
    if opened then buffer.kill(buf) end
    return nil, reason
  end
  if buf.binary then return refuse(buf.name .. " is not a text file") end
  if buf.read_only and not buf.file_locked then return refuse(buf.name .. " is read-only") end
  if buf:disk_state() ~= "same" then return refuse(buf.name .. " changed on disk; open and revert it first") end
  local created = opened and new_text and not core.file.lstat(path)
  local keep = not created and M.keep_unsaved(buf)
  if keep and (opened or buf.read_only) then return refuse(keep) end
  local pos, text = place(buf)
  if not pos then return refuse(text) end

  undo.boundary(buf)
  edit.insert(buf, pos, text, { allow_outside_narrow = true })
  undo.boundary(buf)
  -- Save hooks may change the text above, or the inserted text itself.
  local from, to = edit.marker(buf, pos, true), edit.marker(buf, pos + #text)
  if keep then return "unsaved", keep end
  local called, ok, err = pcall(buf.save, buf)
  if called and ok then
    if opened then buffer.kill(buf) end
    return "saved"
  end
  if not called then err = ok end
  local reason = "cannot save " .. path .. ": " .. tostring(err)
  if not opened then
    if M.still_holds(buf, from, to, text) then
      edit.delete(buf, from.pos, to.pos, { allow_outside_narrow = true })
    else
      reason = reason .. "; a copy is left in the buffer " .. buf.name
    end
  end
  return refuse(reason)
end

return M
