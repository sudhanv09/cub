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
local failure = vcs.failure

local function read_file(path)
  local f = io.open(path, "rb")
  if not f then return nil end
  local s = f:read("*a")
  f:close()
  return s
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

-- What git is in the middle of, by the file it keeps meanwhile. A rebase also has some of the
-- later ones.
local UNDER_WAY = {
  { "rebase-apply/applying", "applying patches" }, { "rebase-apply", "rebasing" },
  { "rebase-merge", "rebasing" }, { "MERGE_HEAD", "merging" },
  { "CHERRY_PICK_HEAD", "cherry-picking" }, { "REVERT_HEAD", "reverting" }, { "BISECT_LOG", "bisecting" },
}

local function under_way(root)
  local dir = root .. "/.git"
  local st = core.file.stat(dir)
  if st and not st.is_dir then -- a worktree or submodule
    dir = (read_file(dir) or ""):match("^gitdir: ([^\n]+)") or dir
    if dir:sub(1, 1) ~= "/" then dir = root .. "/" .. dir end
  end
  for i = 1, #UNDER_WAY do
    if core.file.stat(dir .. "/" .. UNDER_WAY[i][1]) then return "  (" .. UNDER_WAY[i][2] .. ")" end
  end
  return ""
end

local function status(job, cb)
  local feed, head, tree, unstaged, staged, untracked, conflicts = status_parser()
  job:run(read("status", "--porcelain=v2", "-z", "--branch", "--untracked-files=all", "--renames",
    "--ignored=matching"),
    { parse = true, on_stdout = feed },
    function(r)
      if r.code ~= 0 then return cb(nil, failure(r)) end
      cb({
        head = head_line(head) .. under_way(job.repo.root),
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
  local argv = read("diff", "--no-ext-diff", "--no-textconv", "--no-color", "--submodule=short",
    "--full-index", "--src-prefix=a/", "--dst-prefix=b/", "--unified=3")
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
  -- "-" would be the standard input.
  argv[#argv + 1] = group == "untracked" and entry.path == "-" and "./-" or entry.path
  -- --no-index exits with 1 when the files differ.
  job:run_bounded(argv, vcs.DIFF_BYTES, group == "untracked" and 1 or 0, cb)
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

local function zero_hash(hash) return hash == "" or hash:match("^0+$") ~= nil end

-- The index has an empty file for one added with "git add -N", which a diff shows as missing.
-- For a file that really is empty there, git apply refuses to create it.
local EMPTY_BLOB = {
  e69de29bb2d1d6434b8b29ae775ad8c2e48c5391 = true,
  ["473a0f4c3be8a93681a267e3b1e9a7dcda1185436fe141f7749120a303721813"] = true, -- SHA-256
}

local function index_hash(job, path, cb)
  job:run(read("ls-files", "-s", "-z", "--", path), PARSE, function(r)
    if r.code ~= 0 then return cb(nil, failure(r)) end
    local hash, stage = r.out:match("^%d+ (%x+) (%d+)\t")
    if not hash then return cb("") end
    if stage ~= "0" then return cb(nil, "The file has unresolved conflicts") end
    cb(hash)
  end)
end

local function head_hash(job, path, cb)
  job:run(read("rev-parse", "-q", "--verify", "HEAD"), PARSE, function(h)
    if h.code ~= 0 then return cb("") end
    job:run(read("ls-tree", "-z", "HEAD", "--", path), PARSE, function(r)
      if r.code ~= 0 then return cb(nil, failure(r)) end
      cb(r.out:match("^%S+ %S+ (%x+)\t") or "")
    end)
  end)
end

-- Checks that the index (and HEAD for a staged diff, and the worktree for an
-- unstaged one) still matches the diff whose index line named `hashes`.
function M.check_diff(job, group, entry, hashes, cb)
  local old, new = hashes.index_old, hashes.index_new
  local function mismatch(what)
    return cb(false, "The " .. what .. " changed since the diff was shown; nothing was staged")
  end
  index_hash(job, entry.path, function(hash, message)
    if hash == nil then return cb(false, message) end
    local want = group == "staged" and new or old
    if zero_hash(want) then
      if hash ~= "" and not (group == "unstaged" and EMPTY_BLOB[hash]) then return mismatch("index") end
    elseif hash ~= want then
      return mismatch("index")
    end
    if group == "staged" then
      return head_hash(job, entry.orig or entry.path, function(head, hmessage)
        if head == nil then return cb(false, hmessage) end
        if zero_hash(old) then
          if head ~= "" then return mismatch("HEAD") end
        elseif head ~= old then
          return mismatch("HEAD")
        end
        cb(true)
      end)
    end
    if zero_hash(new) then
      if core.file.lstat(job.repo.root .. "/" .. entry.path) then return mismatch("file") end
      return cb(true)
    end
    job:run(read("hash-object", "--", entry.path), PARSE, function(r)
      if r.code ~= 0 then return mismatch("file") end
      local hash = r.out:match("^(%x+)")
      if hash ~= new then return mismatch("file") end
      cb(true)
    end)
  end)
end

-- Applies a patch to the index, all or nothing (git apply refuses the whole input).
function M.apply_patch(job, text, reverse, cb)
  local argv = git("apply", "--cached", "--whitespace=nowarn")
  if reverse then argv[#argv + 1] = "--reverse" end
  job:run(argv, { stdin = text, log = true }, cb)
end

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

-- The tree "git commit -a" would make, worked out in a copy of the index.
local TREE_OF_ALL = [[
index=$(mktemp) || exit 1
trap 'rm -f "$index" "$index.lock"' EXIT
trap 'exit 1' HUP INT TERM
cp "$(git rev-parse --git-path index)" "$index" || exit 1
export GIT_INDEX_FILE="$index"
git add -u && git write-tree]]

-- The tree a commit would have now, on top of which commit: cb(state).
local function commit_state(job, all, cb)
  job:run(read("rev-parse", "-q", "--verify", "HEAD"), PARSE, function(head)
    local function tree(argv)
      job:run(argv, PARSE, function(r)
        if r.code ~= 0 then return cb(nil, failure(r)) end
        cb(head.out .. r.out)
      end)
    end
    tree(all and { "sh", "-c", TREE_OF_ALL } or git("write-tree"))
  end)
end

function M.commit_info(job, cb)
  status(job, function(model, message)
    if not model then return cb(nil, message) end
    if #entries(model, "conflicts") > 0 then return cb(nil, "Resolve and stage the conflicts first") end
    job:run(read("rev-parse", "--git-path", "MERGE_HEAD", "--git-path", "MERGE_MSG", "--git-path", "SQUASH_MSG"),
        PARSE, function(r)
      local head_path, msg_path, squash_path = r.out:match("^([^\n]*)\n([^\n]*)\n([^\n]*)")
      local function absolute(p) return p:sub(1, 1) == "/" and p or job.repo.root .. "/" .. p end
      local merging = head_path and core.file.stat(absolute(head_path)) ~= nil
      local info = { files = {}, initial = "" }
      -- Of a merge, cherry-pick, revert or squash that waits for its commit.
      local prepared = head_path and (read_file(absolute(msg_path)) or read_file(absolute(squash_path)))
      if prepared then info.initial = prepared:gsub("\n#[^\n]*", ""):gsub("%s+$", "") .. "\n" end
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
-- History, commits, branches
---------------------------------------------------------------------------

local LOG_FMT = "%H%x00%h%x00%an%x00%ae%x00%at%x00%s%x00%B%x00%P%x00"
local DETA_FMT = "%H%x00%h%x00%an%x00%ae%x00%aI%x00%cn%x00%ce%x00%cI%x00%P%x00%D%x00%B"
local MAX_DIFF_BYTES = 300000

local COMMIT_WORDS = {
  M = "modified", T = "typechange", A = "new file", D = "deleted", R = "renamed", C = "copied",
}

local function relative_date(ts)
  if not ts then return "" end
  local d = os.time() - ts
  if d < 0 then d = 0 end
  local function unit(n, word) return n .. " " .. word .. (n == 1 and " ago" or "s ago") end
  if d < 60 then return "just now" end
  if d < 3600 then return unit(math.floor(d / 60), "minute") end
  if d < 86400 then return unit(math.floor(d / 3600), "hour") end
  if d < 604800 then return unit(math.floor(d / 86400), "day") end
  if d < 2592000 then return unit(math.floor(d / 604800), "week") end
  if d < 31536000 then return unit(math.floor(d / 2592000), "month") end
  return unit(math.floor(d / 31536000), "year")
end

local function stop_job(job)
  for p in pairs(job.procs) do p:kill() end
end

-- A diff's own lines; those of the file start with "+", "-" or a space.
local function is_binary(diff)
  return diff:find("\nBinary files ", 1, true) ~= nil or diff:find("\nGIT binary patch", 1, true) ~= nil
end

-- git's C-style quoting of a path in diff headers, with core.quotePath=false.
local QESC = {
  ["\a"] = "\\a", ["\b"] = "\\b", ["\t"] = "\\t", ["\n"] = "\\n", ["\v"] = "\\v",
  ["\f"] = "\\f", ["\r"] = "\\r", ['"'] = '\\"', ["\\"] = "\\\\",
}

local function git_quote(s)
  local need = false
  for i = 1, #s do
    local b = s:byte(i)
    if b < 0x20 or b == 0x7f or b == 0x22 or b == 0x5c then need = true break end
  end
  if not need then return s end
  local out = { '"' }
  for i = 1, #s do
    local c = s:sub(i, i)
    local esc = QESC[c]
    local b = s:byte(i)
    if esc then out[#out + 1] = esc
    elseif b < 0x20 or b == 0x7f then out[#out + 1] = string.format("\\%03o", b)
    else out[#out + 1] = c end
  end
  out[#out + 1] = '"'
  return table.concat(out)
end

local function find_header(text, header, from)
  from = from or 1
  while true do
    local s = text:find(header, from, true)
    if not s then return nil end
    if s == 1 or text:byte(s - 1) == 10 then return s end
    from = s + 1
  end
end

local function split_sections(text, files, header_for)
  local spans = {}
  for _, f in ipairs(files) do
    local h = header_for(f)
    local s = find_header(text, h)
    if s then spans[#spans + 1] = { pos = s, file = f } end
  end
  table.sort(spans, function(a, b) return a.pos < b.pos end)
  local diffs = {}
  for i = 1, #spans do
    local stop = (spans[i + 1] and spans[i + 1].pos or #text + 1) - 1
    local f = spans[i].file
    local body = text:sub(spans[i].pos, stop)
    if is_binary(body) then f.binary = true end
    diffs[#diffs + 1] = { path = f.path, orig = f.orig, text = body }
  end
  return diffs
end

local function load_refs(job, cb)
  job:run(read("for-each-ref", "--format=%(refname)%00%(objectname)%00%(*objectname)%00",
    "refs/heads", "refs/tags", "refs/remotes"), PARSE, function(r)
    if r.code ~= 0 then return cb(nil, failure(r)) end
    local refs = {}
    local function add(oid, label, kind)
      local list = refs[oid]
      if not list then list = {}; refs[oid] = list end
      list[#list + 1] = { label = label, kind = kind }
    end
    for line in r.out:gmatch("([^\n]*)\n") do
      local name, oid, peeled = line:match("^([^%z]*)%z([^%z]*)%z([^%z]*)%z$")
      if name then
        if peeled ~= "" then oid = peeled end
        local branch = name:match("^refs/heads/(.+)$")
        local tag = name:match("^refs/tags/(.+)$")
        local remote = name:match("^refs/remotes/(.+)$")
        if branch then add(oid, branch, "local")
        elseif tag then add(oid, "tag: " .. tag, "tag")
        elseif remote then add(oid, remote, "remote") end
      end
    end
    job:run(read("symbolic-ref", "-q", "HEAD"), PARSE, function(h)
      local branch = h.code == 0 and h.out:match("^refs/heads/(.-)\n?$") or nil
      if branch then return cb(refs, branch, nil) end
      job:run(read("rev-parse", "-q", "--verify", "HEAD"), PARSE, function(o)
        cb(refs, nil, o.code == 0 and o.out:match("^(%x+)\n?$") or nil)
      end)
    end)
  end)
end

function M.history(job, opts, emit, done)
  opts = opts or {}
  local skip, limit = opts.skip or 0, opts.limit or 100
  local filter = opts.filter and opts.filter ~= "" and opts.filter:lower() or nil
  local client_skip = filter ~= nil or opts.path ~= nil or opts.rev ~= nil
  local function run(refs, head_branch, head_oid)
    local argv = read("log", "--no-show-signature", "--no-color", "--date-order",
      "--pretty=format:" .. LOG_FMT)
    local server_limit = false
    if opts.path then
      argv[#argv + 1] = "--follow"
      argv[#argv + 1] = "--find-renames"
      if not filter then
        argv[#argv + 1] = "-n"
        argv[#argv + 1] = tostring(skip + limit)
        server_limit = true
      end
    elseif opts.rev then
      if not filter then
        argv[#argv + 1] = "-n"
        argv[#argv + 1] = tostring(skip + limit)
        server_limit = true
      end
    else
      argv[#argv + 1] = "--exclude=refs/stash" -- the two commits git makes for one are no history
      argv[#argv + 1] = "--all"
      if not filter then
        argv[#argv + 1] = "--skip=" .. skip
        argv[#argv + 1] = "-n"
        argv[#argv + 1] = tostring(limit)
        server_limit = true
      end
    end
    if opts.rev then argv[#argv + 1] = opts.rev end
    if opts.path then
      argv[#argv + 1] = "--"
      argv[#argv + 1] = opts.path
    end
    local fields, nfields = {}, 0
    local matched, emitted, stopped = 0, 0, false
    local function emit_record(f)
      local author_key = (f[3] .. " " .. f[4]):lower()
      local body = f[7]
      if filter and not (author_key:find(filter, 1, true) or body:lower():find(filter, 1, true)) then
        return
      end
      matched = matched + 1
      if client_skip and matched <= skip then return end
      if emitted >= limit then return end
      emitted = emitted + 1
      local labels, ref_items = {}, {}
      local is_current = false
      local source = refs[f[1]]
      if source then
        for i = 1, #source do
          local item = source[i]
          local label, kind = item.label, item.kind
          if head_branch and kind == "local" and label == head_branch then
            label = "HEAD -> " .. label
            kind = "head"
            is_current = true
          end
          labels[#labels + 1] = label
          ref_items[#ref_items + 1] = { label = label, kind = kind }
        end
      end
      if not head_branch and head_oid == f[1] then
        table.insert(labels, 1, "HEAD")
        table.insert(ref_items, 1, { label = "HEAD", kind = "head" })
        is_current = true
      end
      local parents = {}
      for parent in (f[8] or ""):gmatch("%S+") do parents[#parents + 1] = parent end
      emit {
        id = f[1], short = f[2], refs = labels, ref_items = ref_items,
        current = is_current, parents = parents,
        subject = f[6], author = f[3],
        date = relative_date(tonumber(f[5])),
      }
      if filter and emitted >= limit then
        stopped = true
        stop_job(job)
      end
    end
    local feed = vcs.records(function(data, from, to)
      local value = data:sub(from, to)
      if nfields == 0 and value:sub(1, 1) == "\n" then value = value:sub(2) end
      nfields = nfields + 1
      fields[nfields] = value
      if nfields == 8 then
        emit_record(fields)
        fields, nfields = {}, 0
      end
    end)
    job:run(argv, { parse = true, on_stdout = feed }, function(r)
      if stopped or (r.code == 0) then return done(nil, emitted) end
      if opts.path and not filter and (r.err:find("does not have any commits yet", 1, true)
        or r.err:find("bad default revision", 1, true)) then
        return done(nil, emitted)
      end
      done(failure(r), emitted)
    end)
  end
  if opts.rev and not opts.path then
    -- A branch preview needs no refs of the whole repository.
    return run({}, nil, nil)
  end
  load_refs(job, function(refs, head_branch, head_oid)
    if not refs then
      if opts.rev then return run({}, nil, nil) end
      return done("Could not read the references of the repository", 0)
    end
    run(refs, head_branch, head_oid)
  end)
end

local function split_nul(s)
  local out = {}
  for field in (s .. "\0"):gmatch("([^%z]*)%z") do out[#out + 1] = field end
  return out
end

local function parse_diff_tree(out)
  local records = split_nul(out)
  local files, by_key = {}, {}
  local i = 1
  while i <= #records and records[i]:sub(1, 1) == ":" do
    local header = records[i]
    local status = header:match("(%S+)$") or ""
    local letter = status:sub(1, 1)
    local orig, path
    if letter == "R" or letter == "C" then
      orig, path = records[i + 1], records[i + 2]
      i = i + 3
    else
      path = records[i + 1]
      i = i + 2
    end
    if path then
      local f = { path = path, orig = orig, word = COMMIT_WORDS[letter] or "changed" }
      files[#files + 1] = f
      by_key[(orig or "") .. "\0" .. path] = f
      if not orig then by_key[path] = f end
    end
  end
  while i <= #records do
    local rec = records[i]
    if rec ~= "" then
      local added, removed, path = rec:match("^(%-*%d*)\t(%-*%d*)\t(.*)$")
      local orig
      if added and path == "" then
        orig, path = records[i + 1], records[i + 2]
        i = i + 3
      else
        i = i + 1
      end
      if added then
        local f = (orig and by_key[(orig or "") .. "\0" .. (path or "")]) or by_key[path or ""]
        if f then
          if added == "-" or removed == "-" then
            f.binary = true
            f.added, f.removed = 0, 0
          else
            f.added, f.removed = tonumber(added) or 0, tonumber(removed) or 0
          end
        end
      end
    else
      i = i + 1
    end
  end
  return files
end

local REF_KINDS = { heads = "local", remotes = "remote", tags = "tag" }

-- The refs in a full decoration (%D): "HEAD -> refs/heads/main, tag: refs/tags/v1, grafted".
-- What is no ref (grafted, replaced) is left out.
local function decoration_items(text)
  local items = {}
  for raw in (text .. ", "):gmatch("(.-), ") do
    local head, ref = raw:match("^(HEAD %-> )(.*)$")
    ref = ref or raw:match("^tag: (.*)$") or raw
    local space, name = ref:match("^refs/([^/]+)/(.+)$")
    if raw == "HEAD" then
      items[#items + 1] = { label = "HEAD", kind = "head" }
    elseif space then
      items[#items + 1] = {
        label = (head or space == "tags" and "tag: " or "") .. name,
        kind = head and "head" or REF_KINDS[space] or "remote",
      }
    end
  end
  return items
end

function M.commit_detail(job, id, cb)
  job:run(read("show", "-s", "--no-show-signature", "--no-color", "--decorate=full",
      "--format=" .. DETA_FMT, id, "--"),
    PARSE, function(r)
      if r.code ~= 0 then return cb(nil, failure(r)) end
      local f = split_nul(r.out)
      if #f < 11 then return cb(nil, "Could not read commit " .. id) end
      local message = f[11]
      local subject = message:match("^([^\n]*)") or ""
      local parents = {}
      for parent in f[9]:gmatch("%S+") do parents[#parents + 1] = parent end
      local root = #parents == 0
      local author = f[3] .. (f[4] ~= "" and (" <" .. f[4] .. ">") or "")
      local committer = f[6] .. (f[7] ~= "" and (" <" .. f[7] .. ">") or "")
      local detail = {
        id = f[1], short = f[2], subject = subject, message = message,
        author = author, author_date = f[5],
        committer = committer, committer_date = f[8],
        committer_differs = (f[3] ~= f[6] or f[4] ~= f[7]),
        parents = parents, root = root, merge = #parents > 1,
        ref_items = decoration_items(f[10]),
      }
      local tree_argv = read("-c", "core.quotePath=false", "diff-tree", "-r", "--no-commit-id",
        "--raw", "--numstat", "-z", "--find-renames", "--no-ext-diff", "--no-textconv",
        "--submodule=short")
      if root then
        tree_argv[#tree_argv + 1] = "--root"
      else
        tree_argv[#tree_argv + 1] = parents[1]
      end
      tree_argv[#tree_argv + 1] = id
      job:run(tree_argv, PARSE, function(t)
        if t.code ~= 0 then return cb(nil, failure(t)) end
        local files = parse_diff_tree(t.out)
        detail.files = files
        detail.empty = #files == 0
        local diff_argv = read("-c", "core.quotePath=false", "diff-tree", "-r", "-p",
          "--no-commit-id", "--find-renames", "--no-ext-diff", "--no-textconv", "--no-color",
          "--submodule=short", "--src-prefix=a/", "--dst-prefix=b/")
        if root then
          diff_argv[#diff_argv + 1] = "--root"
        else
          diff_argv[#diff_argv + 1] = parents[1]
        end
        diff_argv[#diff_argv + 1] = id
        job:run_bounded(diff_argv, MAX_DIFF_BYTES, 0, function(text, message, truncated)
          if not text then return cb(nil, message) end
          detail.truncated = truncated
          detail.diffs = split_sections(text or "", files, function(file)
            return "diff --git " .. git_quote("a/" .. (file.orig or file.path))
              .. " " .. git_quote("b/" .. file.path)
          end)
          cb(detail)
        end)
      end)
    end)
end

function M.branches(job, cb)
  job:run(read("for-each-ref", "--format=%(refname)%00%(objectname)%00%(symref)%00%(HEAD)%00",
    "refs/heads", "refs/remotes"), PARSE, function(r)
    if r.code ~= 0 then return cb(nil, failure(r)) end
    local list = {}
    for line in r.out:gmatch("([^\n]*)\n") do
      local refname, oid, symref, head = line:match("^([^%z]*)%z([^%z]*)%z([^%z]*)%z([^%z]*)%z$")
      if refname and symref == "" then
        local local_name = refname:match("^refs/heads/(.+)$")
        if local_name then
          list[#list + 1] = {
            display = local_name, kind = "local", name = local_name, ref = refname,
            id = oid, current = head == "*",
          }
        else
          local remote_part = refname:match("^refs/remotes/(.+)$")
          local remote, branch
          if remote_part then remote, branch = remote_part:match("^([^/]+)/(.+)$") end
          if remote and branch and branch ~= "HEAD" then
            list[#list + 1] = {
              display = remote .. "/" .. branch, kind = "remote", name = branch,
              remote = remote, ref = refname, id = oid,
            }
          end
        end
      end
    end
    cb(list)
  end)
end

local function verify_ref(job, ref, expected, what, cb)
  job:run(read("rev-parse", "--verify", "--quiet", ref .. "^{commit}"), PARSE, function(r)
    if r.code ~= 0 then
      return cb({ code = 1, err = what .. " no longer exists" })
    end
    local oid = r.out:match("^(%x+)\n?$")
    if oid ~= expected then
      return cb({ code = 1, err = what .. " has changed since it was listed" })
    end
    cb(nil)
  end)
end

function M.switch(job, choice, cb)
  local what = (choice.kind == "remote" and choice.display or choice.name)
  verify_ref(job, choice.ref, choice.id, "Branch " .. what, function(err)
    if err then return cb(err) end
    local argv
    if choice.kind == "remote" then
      argv = git("switch", "--track", "--", choice.remote .. "/" .. choice.name)
    else
      argv = git("switch", "--", choice.name)
    end
    job:run(argv, { log = true }, cb)
  end)
end

function M.create_branch(job, name, cb)
  job:run(git("switch", "-c", name), { log = true }, cb)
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
    local m = zero_hash(pending.sha) and UNCOMMITTED or known[pending.sha]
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
    meta = not zero_hash(sha) and not known[sha] and { id = sha, author = "", time = nil, has_parent = true } or nil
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
