-- vcs.git: the Git backend of lua/vcs.lua (its header lists the functions).
-- Reads take no locks and ask for machine-readable output; paths are literal and
-- go through stdin where there can be many. Nothing forces, rewrites or deletes.
local core = require "core"
local vcs = require "vcs"

local M = {}

local function git(...)
  return { "git", "--no-pager", "--literal-pathspecs", "-c", "color.ui=false", ... }
end

-- For the few commands that leave paths out by pathspec magic.
local function git_magic(...)
  return { "git", "--no-pager", "-c", "color.ui=false", ... }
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

-- Takes the records of `status --porcelain=v2 -z --branch` one at a time.
local function status_parser()
  local head = {}
  local unstaged, staged, untracked, conflicts = {}, {}, {}, {}
  local tree, tree_add = vcs.tree(), vcs.tree_add
  local renamed -- the entries of a "2" record, whose old name is the next record
  local function each(data, from, to)
    if renamed then
      local orig = data:sub(from, to)
      for i = 1, #renamed do
        renamed[i].orig = orig
        tree_add(tree, orig, renamed[i].flag)
      end
      renamed = nil
      return
    end
    if data:byte(from) == 63 then -- "?": only the path is kept, there can be very many
      local path = data:sub(from + 2, to)
      untracked[#untracked + 1] = path
      tree_add(tree, path, vcs.UNTRACKED)
      return
    end
    if data:byte(from) == 33 then -- "!"
      tree.ignored[(data:sub(from + 2, to):gsub("/$", ""))] = true
      return
    end
    local record = data:sub(from, to)
    local kind = record:sub(1, 1)
    if kind == "#" then
      local key, value = record:match("^# branch%.(%S+) (.*)$")
      if key then head[key] = value end
    elseif kind == "u" then
      local path = record:match("^u %S+ %S+ %S+ %S+ %S+ %S+ %S+ %S+ %S+ (.*)$")
      conflicts[#conflicts + 1] = { path = path, word = "conflict" }
      tree_add(tree, path, vcs.CONFLICT)
    elseif kind == "1" or kind == "2" then
      local x, y, path
      if kind == "1" then
        x, y, path = record:match("^1 (.)(.) %S+ %S+ %S+ %S+ %S+ %S+ (.*)$")
      else
        x, y, path = record:match("^2 (.)(.) %S+ %S+ %S+ %S+ %S+ %S+ %S+ (.*)$")
        renamed = {}
      end
      local function add(list, letter, flag)
        if letter == "." then return end
        local entry = { path = path, word = WORDS[letter] }
        list[#list + 1] = entry
        tree_add(tree, path, flag)
        if renamed and (letter == "R" or letter == "C") then
          entry.flag = flag
          renamed[#renamed + 1] = entry
        end
      end
      add(staged, x, vcs.STAGED)
      add(unstaged, y, vcs.CHANGED)
    end
  end
  return vcs.records(each), head, tree, unstaged, staged, untracked, conflicts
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
  local feed, head, tree, unstaged, staged, untracked, conflicts = status_parser()
  job:run(read("status", "--porcelain=v2", "-z", "--branch", "--untracked-files=all", "--renames",
    "--ignored=matching"),
    { parse = true, on_stdout = feed },
    function(r)
      if r.code ~= 0 then return cb(nil, failure(r)) end
      cb({
        head = head_line(head),
        tree = tree,
        branch = head.head ~= "(detached)" and head.head or nil,
        clean = "Nothing to commit, working tree clean",
        groups = {
          { name = "conflicts", title = "Conflicts", entries = conflicts },
          { name = "unstaged", title = "Unstaged changes", entries = unstaged },
          { name = "staged", title = "Staged changes", entries = staged },
          { name = "untracked", title = "Untracked files", entries = untracked, word = "untracked" },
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

-- What git lists for each group, but for the paths in `skip`, onto `into`.
local LISTS = {
  unstaged = { "diff", "--name-only", "-z", "--no-renames", "--no-ext-diff" },
  untracked = { "ls-files", "-o", "--exclude-standard", "-z" },
}

local function list(job, group, skip, into, done)
  local feed = vcs.records(function(data, from, to)
    local path = data:sub(from, to)
    if not skip[path] then into[#into + 1] = path end
  end)
  job:run(read(unpack(LISTS[group])), { parse = true, on_stdout = feed }, done)
end

-- "git add" resolves a conflicted file even where a pathspec excludes it, so with
-- conflicts (and for untracked files alone) the paths are git's own lists.
function M.stage_groups(job, wanted, conflicts, cb)
  if #conflicts == 0 and wanted.unstaged then
    return job:run(git("add", wanted.untracked and "-A" or "-u", "--", "."), { log = true }, cb)
  end
  local skip, paths = {}, {}
  for i = 1, #conflicts do skip[conflicts[i]] = true end
  local groups = {}
  if wanted.unstaged then groups[#groups + 1] = "unstaged" end
  if wanted.untracked then groups[#groups + 1] = "untracked" end
  local function step(i)
    list(job, groups[i], skip, paths, function(r)
      if r.code ~= 0 then return cb(r) end
      if groups[i + 1] then return step(i + 1) end
      if #paths == 0 then return cb(r) end
      M.stage(job, paths, cb)
    end)
  end
  step(1)
end

-- "reset" does honour excluding pathspecs: conflicts keep their stages.
function M.unstage_all(job, conflicts, cb)
  local specs = { "." }
  for i = 1, #conflicts do specs[i + 1] = ":(exclude,literal)" .. conflicts[i] end
  on_paths(job, specs, git_magic("reset", "-q"), cb)
end

local function entries(model, name)
  for _, group in ipairs(model.groups) do
    if group.name == name then return group.entries end
  end
end

local function summary(info, list)
  local files = info.files
  info.count = #list
  for i = 1, math.min(#list, vcs.SHOWN) do
    local e = list[i]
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

-- A name for the commit "stash create" makes and drops; the user's may be missing.
local STASHER = {
  GIT_AUTHOR_NAME = "cub", GIT_AUTHOR_EMAIL = "cub@localhost",
  GIT_COMMITTER_NAME = "cub", GIT_COMMITTER_EMAIL = "cub@localhost",
}

-- The tree a commit would have now, on top of which commit: cb(state).
local function commit_state(job, all, cb)
  job:run(read("rev-parse", "-q", "--verify", "HEAD"), PARSE, function(head)
    local function tree(argv)
      job:run(argv, PARSE, function(r)
        if r.code ~= 0 then return cb(nil, failure(r)) end
        cb(head.out .. r.out)
      end)
    end
    if not all then return tree(git("write-tree")) end
    job:run(git("stash", "create"), { parse = true, env = STASHER }, function(r)
      if r.code ~= 0 then return cb(nil, failure(r)) end
      if r.out == "" then return cb(head.out) end
      tree(git("rev-parse", (r.out:gsub("\n$", "")) .. "^{tree}"))
    end)
  end)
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
        summary(info, staged)
      elseif #unstaged > 0 then
        info.all = true
        info.question = "Nothing staged. Commit all changes to tracked files?"
        summary(info, unstaged)
      else
        return cb(nil, "Nothing to commit (untracked files have to be staged)")
      end
      commit_state(job, info.all, function(state, problem)
        if not state then return cb(nil, problem) end
        info.state = state .. (info.all and "all" or "") .. (merging and "merge" or "")
        cb(info)
      end)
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

-- The configuration as git sees it: values by key (the last one wins) and the remotes.
local function config(job, cb)
  job:run(git("config", "--list", "-z"), PARSE, function(r)
    if r.code ~= 0 then return cb(nil, failure(r)) end
    local values, remotes = {}, {}
    for record in r.out:gmatch("([^%z]*)%z") do
      local key, value = record:match("^([^\n]*)\n(.*)$")
      if not key then key, value = record, "true" end
      local remote = key:match("^remote%.(.+)%.url$")
      if remote and not values[key] then remotes[#remotes + 1] = remote end
      values[key] = value
    end
    cb(values, remotes)
  end)
end

local TRUE = { ["true"] = true, yes = true, on = true, ["1"] = true }

-- Where plain "git push" would take `branch`, always with the refspec spelt out. Where
-- it would refuse under push.default=simple for want of a destination, this asks.
local function push_branch(job, branch, values, remotes, cb)
  local prefix = "branch." .. branch .. "."
  local upstream, merge = values[prefix .. "remote"], values[prefix .. "merge"]
  local fallback = #remotes == 1 and remotes[1] or "origin"
  local fetch = upstream or fallback
  local remote = values[prefix .. "pushremote"] or values["remote.pushdefault"] or fetch
  local mode = values["push.default"] or "simple"
  if mode == "tracking" then mode = "upstream" end
  local auto = TRUE[values["push.autosetupremote"]]
  local ref = "refs/heads/" .. branch

  local function send(next_job, to, refspec, what, set_upstream, done)
    local argv = git("push")
    if set_upstream then argv[#argv + 1] = "--set-upstream" end
    argv[#argv + 1] = to
    argv[#argv + 1] = refspec
    network(next_job, argv, function(r)
      r.pushed = what
      done(r)
    end)
  end
  local function same_name(set_upstream)
    send(job, remote, ref .. ":" .. ref, branch .. " to " .. remote .. "/" .. branch, set_upstream, cb)
  end
  local function ask()
    local to = remote == "." and fallback or remote
    local from = merge and "Upstream is " .. upstream .. "/" .. merge:gsub("^refs/heads/", "") or "No upstream"
    cb(nil, nil, {
      text = from .. "; push " .. branch .. " to " .. to .. "/" .. branch .. " and set it as upstream?",
      run = function(next_job, done)
        send(next_job, to, ref .. ":" .. ref, branch .. " to " .. to .. "/" .. branch, true, done)
      end,
    })
  end

  if mode == "nothing" then return cb(nil, "push.default is nothing: not pushed") end
  if mode == "matching" then
    return send(job, remote, ":", "matching branches to " .. remote, false, cb)
  end
  if mode == "current" then return same_name(auto and not merge) end
  if mode == "upstream" then
    if remote ~= fetch then
      return cb(nil, "push.default is upstream, but " .. remote .. " is not the remote " .. branch .. " follows")
    end
    if not merge then
      if auto then return same_name(true) end
      return ask()
    end
    return send(job, remote, ref .. ":" .. merge,
      branch .. " to " .. remote .. "/" .. merge:gsub("^refs/heads/", ""), false, cb)
  end
  -- simple: pushing elsewhere than where one pulls from goes to the same name.
  if remote ~= fetch or merge == ref then return same_name(false) end
  if not merge and auto then return same_name(true) end
  return ask()
end

function M.push(job, cb)
  status(job, function(model, message)
    if not model then return cb(nil, message) end
    if not model.branch then return cb(nil, "Not on a branch: nothing to push") end
    config(job, function(values, remotes)
      if not values then return cb(nil, remotes) end
      push_branch(job, model.branch, values, remotes, cb)
    end)
  end)
end

---------------------------------------------------------------------------
-- Changed lines and blame
---------------------------------------------------------------------------

-- The index's copy of path; nil when it has none (untracked, ignored, deleted, gitlink).
function M.base(job, path, cb)
  job:run(git("ls-files", "--stage", "-z", "--", path), { parse = true }, function(r)
      if r.code ~= 0 then return cb(nil, failure(r)) end
      local chosen
      for record in r.out:gmatch("([^%z]*)%z") do
        local head, name = record:match("^([^\t]*)\t(.*)$")
        if name == path then
          local mode, sha, stage = head:match("^(%S+) (%x+) (%S+)$")
          if mode and mode ~= "160000" then
            if stage == "0" then
              chosen = { sha = sha, rank = 3 }
            elseif stage == "2" and (not chosen or chosen.rank < 2) then
              chosen = { sha = sha, rank = 2 }
            elseif stage == "3" and not chosen then
              chosen = { sha = sha, rank = 1 }
            end
          end
        end
      end
      if not chosen then return cb(nil) end
      job:run(git("cat-file", "blob", chosen.sha), { parse = true }, function(b)
        if b.code ~= 0 then return cb(nil, failure(b)) end
        cb(b.out)
      end)
    end)
end

local ZERO = string.rep("0", 40)
local UNCOMMITTED = { uncommitted = true, id = nil, author = "", time = nil, has_parent = false }

local function line_count(text)
  if text == "" then return 0 end
  local n = select(2, text:gsub("\n", ""))
  return text:sub(-1) == "\n" and n or n + 1
end

local function blame_fallback(content, handlers)
  local n = line_count(content)
  if n > 0 then
    if handlers.commit then handlers.commit(UNCOMMITTED) end
    handlers.group(0, n, UNCOMMITTED)
  end
  if handlers.flush then handlers.flush() end
  handlers.done(true)
end

-- git blame --porcelain --incremental: a group header, then the commit's metadata the first
-- time (author, author-time, boundary, ...); there are no content lines.
function M.blame(job, path, content, rev, handlers)
  local argv = git("-c", "blame.ignoreRevsFile=", "-c", "blame.markIgnoredLines=false",
    "blame", "--porcelain", "--incremental", "--no-progress")
  if rev then argv[#argv + 1] = rev end
  argv[#argv + 1] = "--contents"
  argv[#argv + 1] = "-"
  argv[#argv + 1] = "--"
  argv[#argv + 1] = path

  local rest = ""
  local known = {}
  local pending -- { sha, first, count }
  local meta -- metadata being collected for pending.sha
  local function finish_pending()
    if not pending then return end
    local m = pending.sha == ZERO and UNCOMMITTED or known[pending.sha]
    if not m then
      m = meta or { id = pending.sha, author = "", time = nil, has_parent = true }
      known[pending.sha] = m
      if handlers.commit then handlers.commit(m) end
    end
    handlers.group(pending.first, pending.count, m)
    pending = nil
  end
  local function header(sha, orig, final, count)
    finish_pending()
    pending = { sha = sha, first = tonumber(final) - 1, count = tonumber(count) }
    meta = sha ~= ZERO and not known[sha] and { id = sha, author = "", time = nil, has_parent = true } or nil
  end
  local function metadata(line)
    if not meta then return end
    if line == "boundary" then
      meta.boundary = true
      meta.has_parent = false
      return
    end
    local key, value = line:match("^(%S+) (.*)$")
    if not key then return end
    if key == "author" then
      meta.author = value
    elseif key == "author-time" then
      meta.time = tonumber(value)
    elseif key == "previous" then
      if meta.boundary == nil then meta.has_parent = true end
    end
  end
  local function each_line(line)
    local sha, orig, final, count = line:match("^(%x+) (%d+) (%d+) (%d+)$")
    if sha then
      if meta then
        known[meta.id] = meta
        if handlers.commit then handlers.commit(meta) end
        meta = nil
      end
      header(sha, orig, final, count)
    elseif pending then
      metadata(line)
    end
  end
  job:run(argv, { parse = true, stdin = content, on_stdout = function(chunk)
    local data = rest .. chunk
    local from = 1
    while true do
      local nl = data:find("\n", from, true)
      if not nl then break end
      each_line(data:sub(from, nl - 1):gsub("\r$", ""))
      from = nl + 1
    end
    rest = data:sub(from)
    if handlers.flush then handlers.flush() end
  end }, function(r)
    if rest ~= "" then each_line(rest:gsub("\r$", "")) end
    if meta then
      known[meta.id] = meta
      if handlers.commit then handlers.commit(meta) end
      meta = nil
    end
    finish_pending()
    if r.code ~= 0 then
      local message = failure(r)
      if message:find("no such path", 1, true) or message:find("no such ref", 1, true)
        or message:find("bad revision", 1, true) or message:find("unknown revision", 1, true)
        or message:find("Not a valid object name", 1, true) then
        return blame_fallback(content, handlers)
      end
      if handlers.flush then handlers.flush() end
      return handlers.done(false, message)
    end
    if handlers.flush then handlers.flush() end
    handlers.done(true)
  end)
end

function M.commit_message(job, id, cb)
  job:run(git("show", "-s", "--no-patch", "--format=%B", id, "--"), { parse = true }, function(r)
    if r.code ~= 0 then return cb(nil, failure(r)) end
    cb((r.out:gsub("\r\n", "\n"):gsub("\n+$", "")))
  end)
end

return M
