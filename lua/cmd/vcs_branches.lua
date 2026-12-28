-- cmd.vcs_branches: switching branches (Git) / bookmarks (jj) and creating one.
--
-- Commands
--   vcs_switch         prompt listing local and remote branches (bookmarks) with the
--                      last commits of the selected one as preview; switching to a
--                      Git remote branch creates the local tracking branch; in jj it
--                      runs jj new on the bookmark
--   vcs_create_branch  ask for a name and start it at the current commit
-- Nothing is deleted, renamed, moved or forced. The chosen branch is checked again
-- before switching; a refusal from git or jj is shown and changes nothing.
local core = require "core"
local commands = require "commands"
local buffer = require "buffer"
local window = require "window"
local prompt = require "prompt"
local echo = require "echo"
local edit = require "edit"
local undo = require "undo"
local decor = require "decor"
local vars = require "vars"
local preview = require "preview"
local vcs = require "vcs"

local M = {}

local ESCAPES = { ["\n"] = "\\n", ["\r"] = "\\r", ["\t"] = "\\t" }
local function printable(name)
  return (name:gsub("%c", function(c) return ESCAPES[c] or string.format("\\x%02x", c:byte()) end))
end

local function fresh_name(kind, name)
  local full, n = "*" .. kind .. ": " .. name .. "*", 2
  while buffer.get(full) do
    full, n = "*" .. kind .. ": " .. name .. "<" .. n .. ">*", n + 1
  end
  return full
end

local function fill(buf, text)
  buffer.with_writable(buf, function()
    edit.replace(buf, 0, buf:len(), text, { undo = false, force = true })
  end)
  undo.reset(buf)
end

local function stop_job(job)
  if not job or job.finished then return end
  job.cancelled = true
  for p in pairs(job.procs) do p:kill() end
end

local function repo_of_buffer(buf)
  if buf.vcs_repo then return buf.vcs_repo end
  if buf.vcs_history then return buf.vcs_history.repo end
  if buf.vcs_commit_view then return buf.vcs_commit_view.repo end
  local dir
  if buf.dired then dir = buf.dired.dir
  elseif buf.path then dir = buf.path:match("^(.*)/") end
  dir = dir or buffer.normalize_path(".")
  local kind, root = vcs.detect(dir)
  if kind then return vcs.repo(kind, root) end
end

local function repo_for_command()
  local repo = repo_of_buffer(buffer.current())
  if not repo then error("Not in a Git or jj repository", 0) end
  return repo
end

local function check_open_files()
  if vars.get("auto_revert_mode") then require("autorevert").check_all() end
end

local function log_buffer_of(repo)
  for _, b in ipairs(buffer.list()) do
    if b.alive and b.major_mode == "vcs-log-mode"
        and b.vcs_repo and b.vcs_repo.root == repo.root then
      return b
    end
  end
end

local function show_failure(repo, label, r)
  local first = vcs.reason(r)
  echo.error(label .. " failed" .. (first and ": " .. first or "") .. "  ($ shows the output)")
  local log = log_buffer_of(repo)
  if log and log:len() > 0 then
    window.display_buffer(log)
    for _, w in ipairs(window.all()) do
      if not w.deleted and w.view.buf == log then
        w.view:set_point(log:len())
        w.view:ensure_visible()
      end
    end
  end
end

local function queue_action(repo, label, run, ok)
  return vcs.enqueue(repo, label, function(job)
    run(job, function(r)
      job:done()
      if r.code ~= 0 then
        show_failure(repo, label, r)
      elseif ok then
        ok(r)
      end
      vcs.invalidate(repo, true)
    end)
  end)
end

local function switch_label(repo)
  if repo.kind == "jj" then
    return "Switch bookmark (jj new: new working copy above it)"
  end
  return "Switch branch (remote creates a local tracking branch)"
end

local function branch_note(c)
  local parts = {}
  if c.current then parts[#parts + 1] = "current"
  elseif c.conflict then parts[#parts + 1] = "conflict"
  elseif c.kind == "remote" then parts[#parts + 1] = "remote"
  else parts[#parts + 1] = "local" end
  if c.id and c.id ~= "" then parts[#parts + 1] = c.id:sub(1, 8) end
  return table.concat(parts, "  ")
end

local function choose_and_switch(repo, list)
  local by_display = {}
  local candidates = {}
  for _, c in ipairs(list) do
    if not by_display[c.display] then by_display[c.display] = c end
    candidates[#candidates + 1] = { text = c.display, id = c.display, note = branch_note(c) }
  end
  if #candidates == 0 then
    echo.error("No branches to switch to")
    return
  end
  local p = preview.start()
  local pb = buffer.new(fresh_name("branch preview", repo.name),
    { hidden = true, special = true, read_only = true })
  local state = { serial = 0, job = nil }
  local function stop_preview()
    if state.job then
      stop_job(state.job)
      state.job = nil
    end
  end
  local function show_preview(choice)
    stop_preview()
    state.serial = state.serial + 1
    local serial = state.serial
    if not pb.alive then return end
    fill(pb, "Loading " .. printable(choice.display) .. "...")
    decor.set(pb, "vcs_branch_preview", { { start = 0, finish = pb:len(), face = "shadow" } })
    p.show(pb)
    local job = vcs.job(repo)
    state.job = job
    local lines, row_spans = {}, {}
    repo.backend.history(job, { rev = choice.ref, limit = 20, skip = 0 }, function(c)
      local parts, sp, len = {}, {}, 0
      local function add(s, face)
        if not s or s == "" then return end
        parts[#parts + 1] = s
        if face then sp[#sp + 1] = { len, len + #s, face } end
        len = len + #s
      end
      if c.change and c.change ~= "" then
        local pref = c.change_prefix or ""
        if pref ~= "" and c.change:sub(1, #pref) == pref then
          add(pref, "vcs_id")
          add(c.change:sub(#pref + 1), "vcs_id_rest")
        else
          add(c.change, "vcs_id")
        end
      else
        add(c.short, "vcs_id")
      end
      add("  ")
      if c.subject ~= "" then
        add(printable(c.subject))
      else
        add("(no description)", "shadow")
      end
      add("  ")
      add(printable(c.author), "vcs_author")
      add("  ")
      add(printable(c.date), "vcs_date")
      lines[#lines + 1] = table.concat(parts)
      row_spans[#row_spans + 1] = sp
    end, function(err)
      if state.serial ~= serial or not pb.alive then return end
      state.job = nil
      local spans = {}
      if err then
        lines = { err }
        spans[1] = { start = 0, finish = #err, face = "error" }
      elseif #lines == 0 then
        lines = { "(no commits)" }
        spans[1] = { start = 0, finish = #lines[1], face = "shadow" }
      else
        local at = 0
        for i = 1, #lines do
          for _, s in ipairs(row_spans[i]) do
            spans[#spans + 1] = { start = at + s[1], finish = at + s[2], face = s[3] }
          end
          at = at + #lines[i] + 1
        end
      end
      fill(pb, table.concat(lines, "\n"))
      decor.set(pb, "vcs_branch_preview", spans)
      p.show(pb)
    end)
  end
  local source = {
    category = "name",
    sort = "none",
    preselect = "first",
    candidates = function() return candidates end,
  }
  local text = prompt.read(switch_label(repo), {
    source = source,
    on_select = function(selected)
      local choice = by_display[selected]
      if choice then
        show_preview(choice)
      else
        stop_preview()
        p.reset()
      end
    end,
    on_done = function()
      stop_preview()
      p.finish()
      if pb.alive then buffer.kill(pb) end
    end,
  })
  if text == nil then return end
  local choice = by_display[text]
  if not choice then
    echo.error("Unknown branch: " .. printable(text))
    return
  end
  local label = repo.kind == "git" and "git switch" or "jj new"
  queue_action(repo, label, function(job, done)
    repo.backend.switch(job, choice, done)
  end, function()
    echo.show(repo.kind == "git" and ("Switched to " .. choice.display)
      or ("New working copy above " .. choice.display))
    check_open_files()
  end)
end

commands.define("vcs_switch", function()
  local repo = repo_for_command()
  local job = vcs.job(repo)
  repo.backend.branches(job, function(list, message)
    if not list then
      echo.error(message or "Could not list the branches")
      return
    end
    commands.run(function() choose_and_switch(repo, list) end)
  end)
end, "Switch to a branch or bookmark, with a preview of its last commits")

commands.define("vcs_create_branch", function()
  local repo = repo_for_command()
  local what = repo.kind == "jj" and "bookmark" or "branch"
  local name = prompt.read("Create " .. what .. " at the current commit", { initial = "" })
  if name == nil or name == "" then return end
  local label = repo.kind == "git" and "git switch -c" or "jj bookmark create"
  queue_action(repo, label, function(job, done)
    repo.backend.create_branch(job, name, done)
  end, function()
    echo.show("Created " .. what .. " " .. printable(name))
  end)
end, "Create a branch or bookmark at the current commit")

return M
