-- cmd.dired_vcs: what Git or jj says about the files of a Dired listing, in a column of
-- two characters before the details. The column is inline text (lua/inline.lua): the
-- buffer, wdired and copying know nothing of it. It is there, blank, as soon as the
-- listing of a repository is shown, so nothing moves when the status arrives; the status
-- is the shared one of lua/vcs.lua (vcs.read), read in the background with the listing,
-- and again whenever the repository is invalidated.
--
-- First character: "+" staged. Second: "!" conflicted, else "~" changed, else "?"
-- untracked; "·" ignored. A directory shows what is below it.
--
-- Var: dired_vcs_status (default true).
-- Faces: dired_vcs_staged, dired_vcs_changed, dired_vcs_untracked, dired_vcs_conflict,
--        dired_vcs_ignored.
local core = require "core"
local vcs = require "vcs"
local vars = require "vars"
local faces = require "faces"
local hooks = require "hooks"
local inline = require "inline"
local window = require "window"
local buffer = require "buffer"
local band = bit.band

local GROUP = "vcs"

faces.define("dired_vcs_staged", { fg = 0x98c379 }, "Dired: a staged file.")
faces.define("dired_vcs_changed", { fg = 0xe6b450 }, "Dired: a changed file.")
faces.define("dired_vcs_untracked", { inherit = "shadow" }, "Dired: an untracked file.")
faces.define("dired_vcs_conflict", { fg = 0xe67878, bold = true }, "Dired: a conflicted file.")
faces.define("dired_vcs_ignored", { inherit = "shadow" }, "Dired: an ignored file.")

-- Dired buffer -> { repo, prefix (of its files in the repository), tree, stale }
local states = setmetatable({}, { __mode = "k" })

-- The repository's own directory is none of its files.
local OWN = { [".git"] = true, [".jj"] = true }

local function add(items, pos, tree, path)
  local flags = tree and tree.flags[path]
  if not flags then
    local ignored = tree and vcs.ignored(tree, path)
    items[#items + 1] = { pos = pos, text = ignored and "  ·" or "   ", face = "dired_vcs_ignored" }
    return
  end
  local staged = band(flags, vcs.STAGED) ~= 0
  local char, face = " ", nil
  if band(flags, vcs.CONFLICT) ~= 0 then
    char, face = "!", "dired_vcs_conflict"
  elseif band(flags, vcs.CHANGED) ~= 0 then
    char, face = "~", "dired_vcs_changed"
  elseif band(flags, vcs.UNTRACKED) ~= 0 then
    char, face = "?", "dired_vcs_untracked"
  end
  if not staged then
    items[#items + 1] = { pos = pos, text = "  " .. char, face = face }
    return
  end
  items[#items + 1] = { pos = pos, text = " +", face = "dired_vcs_staged" }
  items[#items + 1] = { pos = pos, text = char, face = face }
end

local function apply(buf)
  local state = states[buf]
  if not (state and buf.alive and buf.dired) then return end
  local listing = buf.dired
  local items, tree = {}, state.tree
  for line = 0, buf:line_count() - 1 do
    local entry = listing.lines[line]
    if entry then
      -- Before the blank after the mark: marking replaces only what is before it.
      local pos = buf:line_to_byte(line) + listing.line_meta[line].mark_len
      add(items, pos, not OWN[entry.name] and tree or nil, state.prefix .. entry.name)
    end
  end
  inline.set(buf, GROUP, items)
end

local function read(buf, snapshot)
  local state = states[buf]
  state.stale = nil
  vcs.read(state.repo, snapshot, function(model)
    if states[buf] ~= state or not buf.alive then return end
    state.tree = model.tree
    apply(buf)
  end)
end

local function detach(buf)
  states[buf] = nil
  if buf.alive then inline.set(buf, GROUP, {}) end
end

-- The listing of `buf` was read: show the column if it is in a repository.
local function attach(buf)
  if not vars.get("dired_vcs_status") then return end
  local dir = buf.dired.dir
  local kind, root = vcs.detect(dir)
  if not kind then return detach(buf) end
  local repo = vcs.repo(kind, root)
  local state = states[buf]
  if state and state.repo == repo then
    -- Read again with the listing (which also tells the others).
    return vcs.invalidate(repo, true)
  end
  local real = core.file.realpath(dir) or dir
  local prefix = real:sub(#(root:gsub("/$", "")) + 2)
  if prefix ~= "" then prefix = prefix .. "/" end
  states[buf] = { repo = repo, prefix = prefix }
  apply(buf)
  read(buf, true)
end

local function shown(buf)
  for _, w in ipairs(window.all()) do
    if not w.deleted and w.view.buf == buf then return true end
  end
  return false
end

vars.define("dired_vcs_status", {
  default = true,
  type = "boolean",
  on_change = function(on)
    for _, buf in ipairs(buffer.list()) do
      if buf.alive and buf.dired then
        if on then attach(buf) else detach(buf) end
      end
    end
  end,
  doc = "Show in Dired which files Git or jj finds changed (+ staged, ~ changed, ? untracked, ! conflicted, · ignored).",
})

vcs.subscribe(function(repo, snapshot)
  for buf, state in pairs(states) do
    if state.repo == repo and buf.alive then
      if shown(buf) then
        read(buf, snapshot)
      else
        state.stale = state.stale or snapshot
      end
    end
  end
end)

hooks.add("dired_after_readin", attach)
hooks.add("dired_rendered", apply)
hooks.add("view_buffer_changed", function(_, buf)
  local state = states[buf]
  if state and state.stale ~= nil then read(buf, state.stale) end
end)
hooks.add("buffer_killed", function(buf) states[buf] = nil end)
