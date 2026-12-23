-- vcs: what Git and jj have in common: finding a repository, running their
-- programs one action after another, and reading diffs. Backends: lua/vcs/git.lua
-- and lua/vcs/jj.lua; commands and views: lua/cmd/vcs.lua.
--
-- API
--   vcs.detect(dir) -> kind, root | nil   the nearest directory at or above dir with
--                     ".jj" ("jj", also when ".git" is beside it), else ".git" ("git";
--                     a directory, or a file in a worktree)
--   vcs.repo(kind, root) -> repo          one per root: { kind, root, name, backend }
--   vcs.job(repo) -> job                  a job outside the queue, for reads
--   vcs.enqueue(repo, label, fn) -> job   fn(job) runs after the jobs queued before it;
--                     it ends with job:done(). A label is shown while it runs; without
--                     one the job is silent.
--   vcs.busy(repo) -> bool                a queued job is running or waiting
--   vcs.word(repo) -> label | nil         of the running job
--   vcs.cancel(repo) -> label | nil       kills the running labelled job and drops the
--                     waiting ones; job.on_cancel() runs for each
--   job:run(argv, opts, cb)               proc.start in the repository; cb(r) with
--                     r = { code, out, err } (code 127: could not be started). opts:
--                     stdin, env, parse (LC_ALL=C), log (reported to vcs.on_log),
--                     on_stdout(chunk) (r.out is then ""). A cancelled job calls no
--                     callback and ends. Nothing runs once the repository is gone.
--   job:done()
--   vcs.network_env(job, cb)              cb(env) for a program that may ask for a password:
--                     the askpass when there is one, otherwise ssh in BatchMode
--   vcs.records(each) -> feed(chunk)      each(data, from, to) for the NUL-terminated
--                     records as their chunks arrive, so that a long list is read in
--                     slices; the record is data:sub(from, to)
--   vcs.entry(group, i) -> entry          the i-th of group.entries
--   vcs.parse_diff(text, max) -> lines    { text, kind = "hunk"|"added"|"removed"|nil,
--                     line = 1-based line in the new file } without the file headers
--   vcs.on_log(repo, argv, r), vcs.on_change()   set by cmd.vcs
--
-- A backend:
--   status(job, snapshot, cb(model | nil, message))
--       model = { head, groups = { { name, title, entries = { { path, orig?, word } } } } }
--       An entry may be left as its path (a string) until vcs.entry asks for it,
--       which takes the group's `word`: building tens of thousands is slow.
--   diff(job, group, entry, cb(text | nil, message))
--   commit_info(job, cb(info | nil, message))   info = { files = { line } (at most
--       vcs.SHOWN), count, initial, state (differs when what would be committed does),
--       question? (ask before committing), all?, change?, description? (jj) }
--   commit(job, message, info, cb(r))
--   stage / unstage(job, paths | nil, cb(r))    only where there is an index;
--       nil: everything (not to be used while there are conflicts)
--   pull(job, cb(r))
--   push(job, cb(r, message, question))   r.pushed says what went where. message
--       without r: nothing was run. question = { text, run(job, cb) }: push after a yes
local core = require "core"
local proc = require "proc"
local echo = require "echo"

local M = {}

-- How many files of a group are listed before "N more".
M.SHOWN = 500

local function exists(path) return core.file.stat(path) end

function M.detect(dir)
  dir = core.file.realpath(dir) or dir
  dir = dir:gsub("(.)/+$", "%1")
  while dir ~= "" do
    local prefix = dir == "/" and "/" or dir .. "/"
    local jj = exists(prefix .. ".jj")
    if jj and jj.is_dir then return "jj", dir end
    if exists(prefix .. ".git") then return "git", dir end
    if dir == "/" then return nil end
    dir = dir:match("^(.*)/[^/]*$")
    if dir == "" then dir = "/" end
  end
  return nil
end

local repos = {}

function M.repo(kind, root)
  local repo = repos[root]
  if not repo or repo.kind ~= kind then
    repo = {
      kind = kind, root = root, name = root:match("([^/]+)$") or "/",
      backend = require("vcs." .. kind), queue = {},
    }
    repos[root] = repo
  end
  return repo
end

---------------------------------------------------------------------------
-- Jobs
---------------------------------------------------------------------------

local Job = {}
Job.__index = Job

function M.job(repo)
  return setmetatable({ repo = repo, procs = {} }, Job)
end

local function start_next(repo)
  local job = table.remove(repo.queue, 1)
  repo.current = job
  if job then
    if job.label then echo.show(job.label .. "...") end
    local ok, err = pcall(job.fn, job)
    if not ok then
      echo.error(tostring(err))
      job:done()
    end
  end
  M.on_change()
end

function Job:done()
  if self.finished then return end
  self.finished = true
  -- The word of a finished action must not stay; what it has to say comes after.
  if self.label and echo.last == self.label .. "..." then echo.show("") end
  if self.repo.current == self then start_next(self.repo) end
end

function Job:run(argv, opts, cb)
  if self.cancelled then return self:done() end
  local env = { GIT_TERMINAL_PROMPT = "0" }
  if opts.parse then env.LC_ALL = "C" end
  for k, v in pairs(opts.env or {}) do env[k] = v end
  local out, err = {}, {}
  local function finish(code)
    local r = { code = code, out = table.concat(out), err = table.concat(err) }
    if opts.log then M.on_log(self.repo, argv, r) end
    local ok, message = pcall(cb, r)
    if not ok then
      echo.error(tostring(message))
      self:done()
    end
  end
  -- Without its own directory git would find a repository further up.
  if not exists(self.repo.root .. "/." .. self.repo.kind) then
    err[1] = "The repository is gone: " .. self.repo.root
    return finish(127)
  end
  local p, message
  p, message = proc.start {
    cmd = argv, cwd = self.repo.root, env = env, stdin = opts.stdin,
    on_stdout = opts.on_stdout or function(data) out[#out + 1] = data end,
    on_stderr = function(data) err[#err + 1] = data end,
    on_exit = function(code)
      self.procs[p] = nil
      if not self.cancelled then return finish(code) end
      if not next(self.procs) then self:done() end
    end,
  }
  if not p then
    err[1] = message
    return finish(127)
  end
  self.procs[p] = true
end

function M.enqueue(repo, label, fn)
  local job = M.job(repo)
  job.label, job.fn = label, fn
  repo.queue[#repo.queue + 1] = job
  if not repo.current then start_next(repo) end
  return job
end

function M.busy(repo) return repo.current ~= nil end

function M.word(repo) return repo.current and repo.current.label end

function M.cancel(repo)
  local current = repo.current
  local waiting = repo.queue
  local label = current and current.label or waiting[1] and waiting[1].label
  if not label then return nil end
  repo.queue = {}
  for i = 1, #waiting do
    if waiting[i].on_cancel then waiting[i].on_cancel() end
  end
  if current.label then
    current.cancelled = true
    for p in pairs(current.procs) do p:kill() end
    if current.on_cancel then current.on_cancel() end
    if not next(current.procs) then current:done() end
  end
  return label
end

---------------------------------------------------------------------------
-- Passwords
---------------------------------------------------------------------------

local function shell_quote(s) return "'" .. s:gsub("'", "'\\''") .. "'" end

function M.network_env(job, cb)
  local askpass = os.getenv("SSH_ASKPASS")
  if askpass and askpass ~= "" and exists(askpass) then
    return cb { SSH_ASKPASS_REQUIRE = "force" }
  end
  -- The user's own ssh command stays; ssh takes the first value of an option.
  job:run({ "git", "config", "--get", "core.sshCommand" }, {}, function(r)
    local ssh = os.getenv("GIT_SSH_COMMAND")
      or (r.code == 0 and r.out:match("^([^\n]+)"))
      or (os.getenv("GIT_SSH") and shell_quote(os.getenv("GIT_SSH")))
      or "ssh"
    cb { GIT_SSH_COMMAND = ssh .. " -o BatchMode=yes" }
  end)
end

---------------------------------------------------------------------------
-- Machine-readable lists
---------------------------------------------------------------------------

function M.records(each)
  local rest = ""
  return function(chunk)
    local data = rest .. chunk
    local from = 1
    while true do
      local nul = data:find("\0", from, true)
      if not nul then break end
      each(data, from, nul - 1)
      from = nul + 1
    end
    rest = data:sub(from)
  end
end

function M.entry(group, i)
  local e = group.entries[i]
  if type(e) == "string" then
    e = { path = e, word = group.word }
    group.entries[i] = e
  end
  return e
end

---------------------------------------------------------------------------
-- Diffs
---------------------------------------------------------------------------

-- Header lines worth showing when they are all a file's diff has.
local NOTES = { "^Binary files ", "^old mode ", "^new mode ", "^rename ", "^copy " }

function M.parse_diff(text, max)
  local lines, notes = {}, {}
  local columns, new_line -- columns: of the +/- prefix; 2 and more in a combined diff
  local from, len = 1, #text
  while from <= len do
    local nl = text:find("\n", from, true) or len + 1
    local line = text:sub(from, nl - 1):gsub("\r$", "")
    from = nl + 1
    local ats = line:match("^(@@+) ")
    if line:find("^diff ") then
      columns = nil
    elseif ats then
      columns = #ats - 1
      new_line = tonumber(line:match("%+(%d+)"))
      lines[#lines + 1] = { text = line, kind = "hunk", line = math.max(new_line, 1) }
    elseif columns then
      local prefix = line:sub(1, columns)
      local kind = prefix:find("-", 1, true) and "removed" or prefix:find("+", 1, true) and "added" or nil
      lines[#lines + 1] = { text = line, kind = kind, line = math.max(new_line, 1) }
      if kind ~= "removed" and line:byte(1) ~= 92 then new_line = new_line + 1 end -- "\ No newline"
    else
      for i = 1, #NOTES do
        if line:find(NOTES[i]) then notes[#notes + 1] = { text = line, line = 1 } end
      end
    end
    if #lines >= max then
      if from <= len then lines[#lines + 1] = { text = "(diff cut after " .. max .. " lines)", line = 1 } end
      break
    end
  end
  if #lines == 0 then lines = notes end
  if #lines == 0 then lines = { { text = "(no textual changes)", line = 1 } } end
  return lines
end

return M
