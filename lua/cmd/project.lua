-- cmd.project: project commands on the C-x p map.
--
-- Commands
--   project_switch       C-x p p   choose a project and open its directory in Dired
--   project_buffer       C-x p b   switch to a buffer of this project, with preview like C-x b
--   project_dired        C-x p d   Dired at the project root
--   project_kill_buffers C-x p k   kill the project's buffers; asks once for modified ones
--   project_find_file    C-x p f   find a file by name in the project
-- Outside a project these commands ask for one ("Project root": known projects first when
-- there are any, otherwise file completion over directories).
-- project_find_file uses project.file_source, whose default list_files walks the directory
-- tree in short timer slices; the prompt opens at once and its list grows without moving the
-- selection.
local buffer = require "buffer"
local commands = require "commands"
local echo = require "echo"
local preview = require "preview"
local project = require "project"
local prompt = require "prompt"
local sources = require "completion_sources"
local view = require "view"

local M = {}

-- The current project's root, or a prompt for one when outside a project (always prompts
-- when `always` is true).
local function ask_root(always)
  if not always then
    local root = project.root()
    if root then return root end
  end
  local known = project.list()
  local files = sources.files({ dirs_only = true })
  local source = {
    category = "file",
    boundary = files.boundary,
    styles = files.styles,
    sort = "none",
    preselect = #known > 0 and "first" or nil,
    candidates = function(prefix, field, match)
      if prefix == "" and field == "" and #known > 0 then
        local out = {}
        for i = 1, #known do out[i] = { text = known[i] } end
        local more = files.candidates(prefix, field, match)
        if more then
          for i = 1, #more do out[#out + 1] = more[i] end
        end
        return out
      end
      return files.candidates(prefix, field, match)
    end,
  }
  local text = prompt.read("Project root", { source = source })
  if text == nil or text == "" then return nil end
  local path = sources.expand(text)
  return project.root(path) or buffer.normalize_path(path)
end

local function open_dired(dir)
  local dired = require("cmd.dired")
  local dbuf, err = dired.open_dir(dir)
  if not dbuf then
    echo.error(err or ("Cannot open directory: " .. tostring(dir)))
  end
  return dbuf
end

commands.define("project_switch", function()
  local root = ask_root(true)
  if not root then return end
  open_dired(root)
end, "Choose a project and open its directory in Dired")

local function project_buffer_names(root)
  local names = {}
  for _, b in ipairs(project.buffers(root)) do
    if b.alive and b.name:sub(1, 1) ~= " " then
      names[#names + 1] = b.name
    end
  end
  if #names > 1 then
    local first = table.remove(names, 1)
    names[#names + 1] = first
  end
  return names
end

commands.define("project_buffer", function()
  local root = ask_root(false)
  if not root then return end
  local source = {
    category = "buffer",
    sort = "none",
    preselect = "first",
    candidates = function()
      local names = project_buffer_names(root)
      local out = {}
      for i = 1, #names do out[i] = { text = names[i] } end
      return out
    end,
  }
  local own = view.current().buf
  local p = preview.start()
  local text = prompt.read("switch to buffer", {
    source = source,
    on_select = function(name)
      local buf = buffer.get(name)
      if buf and buf ~= own then p.show(buf) else p.reset() end
    end,
    on_done = function() p.finish() end,
  })
  if text == nil then return end
  local target
  if text == "" then
    local list = project.buffers(root)
    target = list[2] or list[1]
  else
    target = buffer.get(text) or buffer.new(text)
  end
  if target then
    view.current():set_buffer(target)
    buffer.set_current(target)
  end
end, "Switch to another buffer of this project")

commands.define("project_dired", function()
  local root = ask_root(false)
  if not root then return end
  open_dired(root)
end, "Open Dired at the project root")

commands.define("project_kill_buffers", function()
  local root = ask_root(false)
  if not root then return end
  local bufs = project.buffers(root)
  if #bufs == 0 then
    echo.show("No project buffers")
    return
  end
  local modified = 0
  for _, b in ipairs(bufs) do
    if b.alive and b:is_dirty() and not b.special then modified = modified + 1 end
  end
  if modified > 0 then
    local q = modified == 1 and "Kill modified buffer?"
      or ("Kill " .. modified .. " modified buffers?")
    if not prompt.yes_no(q) then
      echo.show("Kill cancelled")
      return
    end
  end
  local n = 0
  for _, b in ipairs(bufs) do
    if b.alive then
      buffer.kill(b)
      n = n + 1
    end
  end
  echo.show("Killed " .. n .. (n == 1 and " buffer" or " buffers"))
end, "Kill the buffers visiting files of this project")

commands.define("project_find_file", function()
  local root = ask_root(false)
  if not root then return end
  local source, stop = project.file_source(root)
  local answer = prompt.read("find file in project", {
    source = source,
    on_done = function() stop() end,
  })
  stop()
  if answer == nil or answer == "" then return end
  local path = answer
  if path:sub(1, 1) ~= "/" then
    path = root == "/" and ("/" .. path) or (root .. "/" .. path)
  end
  path = buffer.normalize_path(sources.expand(path))
  require("cmd.files").visit(path)
end, "Find a file by name in the project")

return M
