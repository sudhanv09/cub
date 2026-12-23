-- vcs.git: the Git backend of lua/vcs.lua (its header lists the functions).
-- Reads take no locks and ask for machine-readable output; paths are literal and
-- go through stdin where there can be many. Nothing forces, rewrites or deletes.
local core = require "core"
local vcs = require "vcs"

local M = {}

local function git(...)
  return { "git", "--no-pager", "--literal-pathspecs", "-c", "color.ui=false", ... }
end

local function read(...)
  return git("--no-optional-locks", ...)
end

local PARSE = { parse = true }

local function failure(r)
  local message = r.err ~= "" and r.err or r.out
  return (message:gsub("%s+$", ""))
end

local WORDS = {
  M = "modified", T = "typechange", A = "new file", D = "deleted", R = "renamed", C = "copied",
}

-- `status --porcelain=v2 -z --branch`
local function parse_status(out)
  local head = {}
  local unstaged, staged, untracked, conflicts = {}, {}, {}, {}
  local records = out:gmatch("([^%z]*)%z")
  for record in records do
    local kind = record:sub(1, 1)
    if kind == "#" then
      local key, value = record:match("^# branch%.(%S+) (.*)$")
      if key then head[key] = value end
    elseif kind == "?" then
      untracked[#untracked + 1] = { path = record:sub(3), word = "untracked" }
    elseif kind == "u" then
      local path = record:match("^u %S+ %S+ %S+ %S+ %S+ %S+ %S+ %S+ %S+ (.*)$")
      conflicts[#conflicts + 1] = { path = path, word = "conflict" }
    elseif kind == "1" or kind == "2" then
      local x, y, path, orig
      if kind == "1" then
        x, y, path = record:match("^1 (.)(.) %S+ %S+ %S+ %S+ %S+ %S+ (.*)$")
      else
        x, y, path = record:match("^2 (.)(.) %S+ %S+ %S+ %S+ %S+ %S+ %S+ (.*)$")
        orig = records()
      end
      if x ~= "." then
        staged[#staged + 1] = { path = path, orig = (x == "R" or x == "C") and orig or nil, word = WORDS[x] }
      end
      if y ~= "." then
        unstaged[#unstaged + 1] = { path = path, orig = (y == "R" or y == "C") and orig or nil, word = WORDS[y] }
      end
    end
  end
  return head, unstaged, staged, untracked, conflicts
end

local function head_line(head)
  local oid = head.oid
  if head.head == "(detached)" then
    return "HEAD detached at " .. oid:sub(1, 8)
  end
  local line = head.head
  if oid == "(initial)" then return line .. "  (no commits yet)" end
  if not head.upstream then return line .. "  (no upstream)" end
  line = line .. " -> " .. head.upstream
  if not head.ab then return line .. "  (upstream is gone)" end
  local ahead, behind = head.ab:match("^%+(%d+) %-(%d+)$")
  if ahead == "0" and behind == "0" then return line .. "  (up to date)" end
  return line .. "  (ahead " .. ahead .. ", behind " .. behind .. ")"
end

local function status(job, cb)
  job:run(read("status", "--porcelain=v2", "-z", "--branch", "--untracked-files=all", "--renames"), PARSE,
    function(r)
      if r.code ~= 0 then return cb(nil, failure(r)) end
      local head, unstaged, staged, untracked, conflicts = parse_status(r.out)
      cb({
        head = head_line(head),
        branch = head.head ~= "(detached)" and head.head or nil,
        upstream = head.upstream,
        clean = "Nothing to commit, working tree clean",
        groups = {
          { name = "conflicts", title = "Conflicts", entries = conflicts },
          { name = "unstaged", title = "Unstaged changes", entries = unstaged },
          { name = "staged", title = "Staged changes", entries = staged },
          { name = "untracked", title = "Untracked files", entries = untracked },
        },
      })
    end)
end

function M.status(job, _, cb) status(job, cb) end

function M.diff(job, group, entry, cb)
  local argv = read("diff", "--no-ext-diff", "--no-textconv", "--no-color", "--submodule=short")
  if group == "untracked" then
    if entry.path:sub(-1) == "/" then return cb("Binary files: a directory with its own repository") end
    argv[#argv + 1] = "--no-index"
  elseif group == "staged" then
    argv[#argv + 1] = "--cached"
    argv[#argv + 1] = "--find-renames"
  end
  argv[#argv + 1] = "--"
  if group == "untracked" then argv[#argv + 1] = "/dev/null" end
  argv[#argv + 1] = entry.orig
  argv[#argv + 1] = entry.path
  job:run(argv, PARSE, function(r)
    -- --no-index exits with 1 when the files differ.
    if r.code > (group == "untracked" and 1 or 0) then return cb(nil, failure(r)) end
    cb(r.out)
  end)
end

local function nul_list(paths)
  return table.concat(paths, "\0") .. "\0"
end

local function on_paths(job, paths, argv, cb)
  argv[#argv + 1] = "--pathspec-from-file=-"
  argv[#argv + 1] = "--pathspec-file-nul"
  job:run(argv, { stdin = nul_list(paths), log = true }, cb)
end

function M.stage(job, paths, cb) on_paths(job, paths, git("add", "-A"), cb) end

-- "reset" with paths leaves a merge in progress alone and works before the first commit.
function M.unstage(job, paths, cb) on_paths(job, paths, git("reset", "-q"), cb) end

local function entries(model, name)
  for _, group in ipairs(model.groups) do
    if group.name == name then return group.entries end
  end
end

local function summary(files, list)
  for _, e in ipairs(list) do
    files[#files + 1] = string.format("  %-11s%s%s", e.word, e.orig and (e.orig .. " -> ") or "", e.path)
  end
end

local function read_file(path)
  local f = io.open(path, "rb")
  if not f then return nil end
  local s = f:read("*a")
  f:close()
  return s
end

function M.commit_info(job, cb)
  status(job, function(model, message)
    if not model then return cb(nil, message) end
    if #entries(model, "conflicts") > 0 then return cb(nil, "Resolve and stage the conflicts first") end
    job:run(read("rev-parse", "--git-path", "MERGE_HEAD", "--git-path", "MERGE_MSG"), PARSE, function(r)
      local head_path, msg_path = r.out:match("^([^\n]*)\n([^\n]*)")
      local function absolute(p) return p:sub(1, 1) == "/" and p or job.repo.root .. "/" .. p end
      local merging = head_path and core.file.stat(absolute(head_path)) ~= nil
      local info = { files = {}, initial = "" }
      if merging then
        info.initial = (read_file(absolute(msg_path)) or ""):gsub("\n#[^\n]*", ""):gsub("%s+$", "") .. "\n"
      end
      local staged, unstaged = entries(model, "staged"), entries(model, "unstaged")
      if #staged > 0 or merging then
        summary(info.files, staged)
      elseif #unstaged > 0 then
        info.all = true
        info.question = "Nothing staged. Commit all changes to tracked files?"
        summary(info.files, unstaged)
      else
        return cb(nil, "Nothing to commit (untracked files have to be staged)")
      end
      cb(info)
    end)
  end)
end

function M.commit(job, message, info, cb)
  local argv = git("commit", "-F", "-")
  if info.all then argv[#argv + 1] = "-a" end
  job:run(argv, { stdin = message, log = true }, cb)
end

local function network(job, argv, cb)
  vcs.network_env(job, function(env)
    job:run(argv, { env = env, log = true }, cb)
  end)
end

function M.pull(job, cb)
  network(job, git("pull", "--no-rebase", "--ff-only", "--no-autostash"), cb)
end

function M.push(job, cb)
  status(job, function(model, message)
    if not model then return cb(nil, message) end
    local branch = model.branch
    if not branch then return cb(nil, "Not on a branch: nothing to push") end
    local ref = "refs/heads/" .. branch
    if not model.upstream then
      return cb(nil, nil, {
        text = "No upstream; push " .. branch .. " to origin and set it as upstream?",
        run = function(next_job, done)
          network(next_job, git("push", "--set-upstream", "origin", ref .. ":" .. ref), done)
        end,
      })
    end
    local function config(key, got)
      job:run(git("config", "--get", "branch." .. branch .. "." .. key), PARSE, function(r)
        if r.code ~= 0 then return cb(nil, "branch." .. branch .. "." .. key .. " is not set") end
        got((r.out:gsub("\n$", "")))
      end)
    end
    config("remote", function(remote)
      config("merge", function(merge)
        network(job, git("push", remote, ref .. ":" .. merge), cb)
      end)
    end)
  end)
end

return M
