-- projectile.unsaved: text that closing a project or a session would lose.
local N = require "projectile.needs"

local M = {}

-- Whether closing `buf` would lose text: a modified file, a commit message being written, or
-- file names edited in Dired.
function M.is(buf)
  if buf.dired then return N.renaming(buf) end
  if buf.vcs_commit then return buf:text() ~= buf.vcs_commit.initial end
  return not buf.special and buf.path ~= nil and buf:is_dirty()
end

-- "save", "discard", with `can_keep` also "keep", or nil when cancelled.
function M.ask(names, can_keep)
  local answer
  local keys = {}
  local function choice(key, value)
    local function pick(state)
      answer = value
      state.accept()
    end
    keys[key], keys["S-" .. key] = pick, pick
  end
  choice("s", "save")
  choice("d", "discard")
  if can_keep then choice("k", "keep") end
  local what = #names <= 3 and table.concat(names, ", ") or (#names .. " files")
  cub.prompt.read("Unsaved: " .. what
    .. (can_keep and ". (s)ave, (d)iscard or (k)eep open?" or ". (s)ave or (d)iscard?"), {
      exclusive = true, keys = keys,
    })
  return answer
end

-- Saves `buf` as C-x C-s does. Returns why it is still unsaved, or nil.
function M.save(buf)
  if buf.vcs_commit then return "not committed" end
  if buf.dired then return "renames not applied" end
  cub.commands.run("save", buf)
  if buf:is_dirty() then return cub.echo.last end
end

return M
