-- vcs.jj: the jj backend of lua/vcs.lua (its header lists the functions). Output
-- goes through templates with NUL separators. status snapshots the working copy
-- only when asked to; everything else read here uses --ignore-working-copy. There
-- is no index, so no stage or unstage. jj does not list ignored files; in a
-- colocated repository git does.
local core = require "core"
local vcs = require "vcs"

local M = {}

local function jj(...)
  return { "jj", "--no-pager", "--color=never", ... }
end

local function read(...)
  return jj("--ignore-working-copy", ...)
end

local PARSE = { parse = true }

local function failure(r)
  local message = r.err ~= "" and r.err or r.out
  return (message:gsub("%s+$", ""))
end

local HEAD = [[change_id.short(8) ++ "\0" ++ bookmarks.join(" ") ++ "\0"
  ++ if(current_working_copy, "@") ++ "\0" ++ if(empty, "empty") ++ "\0" ++ if(conflict, "conflict") ++ "\0"
  ++ description.first_line() ++ "\0" ++ self.conflicted_files().len() ++ "\0"
  ++ self.conflicted_files().map(|e| e.path() ++ "\0").join("")]]

local CHANGES = [[status_char ++ "\0" ++ source.path() ++ "\0" ++ target.path() ++ "\0"]]

local WORDS = { M = "modified", A = "new file", D = "deleted", R = "renamed", C = "copied" }

local function parse_head(out)
  local fields = out:gmatch("([^%z]*)%z")
  local working, parents, conflicts = nil, {}, {}
  for change in fields do
    local c = {
      change = change, bookmarks = fields(), working = fields() == "@", empty = fields() ~= "",
      conflict = fields() ~= "", description = fields(),
    }
    for _ = 1, tonumber(fields()) do
      local path = fields()
      if c.working then conflicts[#conflicts + 1] = { path = path, word = "conflict" } end
    end
    if c.working then working = c else parents[#parents + 1] = c end
  end
  return working, parents, conflicts
end

local function commit_text(c)
  local text = c.change
  if c.bookmarks ~= "" then text = text .. " " .. c.bookmarks end
  if c.conflict then text = text .. " (conflict)" end
  if c.description ~= "" then return text .. " " .. c.description end
  return text .. (c.empty and " (empty)" or "") .. " (no description)"
end

-- Takes the fields of CHANGES one at a time, leaving out the paths in `skip`.
local function changes_parser(skip, tree)
  local changes, char, source = {}, nil, nil
  return vcs.records(function(data, from, to)
    local field = data:sub(from, to)
    if not char then
      char = field
    elseif not source then
      source = field
    else
      if not skip[field] then
        changes[#changes + 1] = {
          path = field, orig = (char == "R" or char == "C") and source or nil, word = WORDS[char] or char,
        }
        vcs.tree_add(tree, field, vcs.CHANGED)
        if char == "R" then vcs.tree_add(tree, source, vcs.CHANGED) end
      end
      char, source = nil, nil
    end
  end), changes
end

local function add_ignored(job, tree, done)
  if not core.file.stat(job.repo.root .. "/.git") then return done() end
  local feed = vcs.records(function(data, from, to)
    tree.ignored[(data:sub(from, to):gsub("/$", ""))] = true
  end)
  job:run({ "git", "--no-pager", "--no-optional-locks", "ls-files", "-z", "--others", "--ignored",
    "--exclude-standard", "--directory" }, { parse = true, on_stdout = feed }, done)
end

function M.status(job, snapshot, cb)
  local argv = (snapshot and jj or read)("log", "--no-graph", "-r", "@ | parents(@)", "-T", HEAD)
  job:run(argv, PARSE, function(r)
    if r.code ~= 0 then return cb(nil, failure(r)) end
    local working, parents, conflicts = parse_head(r.out)
    local head = "@ " .. commit_text(working)
    for _, parent in ipairs(parents) do head = head .. "  |  parent " .. commit_text(parent) end
    local skip, tree = {}, vcs.tree()
    for _, e in ipairs(conflicts) do
      skip[e.path] = true
      vcs.tree_add(tree, e.path, vcs.CONFLICT)
    end
    local feed, changes = changes_parser(skip, tree)
    job:run(read("diff", "-r", "@", "-T", CHANGES), { parse = true, on_stdout = feed }, function(d)
      if d.code ~= 0 then return cb(nil, failure(d)) end
      local model = {
        head = head,
        tree = tree,
        clean = "The working copy has no changes",
        groups = {
          { name = "conflicts", title = "Conflicts", entries = conflicts },
          { name = "changes", title = "Changes", entries = changes },
        },
      }
      add_ignored(job, tree, function() cb(model) end)
    end)
  end)
end

local ESCAPES = { ["\\"] = "\\\\", ['"'] = '\\"', ["\n"] = "\\n", ["\r"] = "\\r", ["\t"] = "\\t" }

local function fileset(path)
  return 'root-file:"' .. path:gsub('[%c\\"]', function(c)
    return ESCAPES[c] or string.format("\\x%02x", c:byte())
  end) .. '"'
end

function M.diff(job, _, entry, cb)
  local argv = read("diff", "--git", "-r", "@", "--", fileset(entry.path))
  if entry.orig then argv[#argv + 1] = fileset(entry.orig) end
  job:run(argv, PARSE, function(r)
    if r.code ~= 0 then return cb(nil, failure(r)) end
    cb(r.out)
  end)
end

-- The change and commit id of @ (the latter differs with every change of its tree,
-- description or parents) and its description.
local NOW = [[change_id ++ "\0" ++ commit_id ++ "\0" ++ description]]

function M.commit_info(job, cb)
  M.status(job, true, function(model, message)
    if not model then return cb(nil, message) end
    job:run(read("log", "--no-graph", "-r", "@", "-T", NOW), PARSE, function(r)
      if r.code ~= 0 then return cb(nil, failure(r)) end
      local change, commit, description = r.out:match("^(%w+)%z(%w+)%z(.*)$")
      local files, count = {}, 0
      for _, group in ipairs(model.groups) do
        for _, e in ipairs(group.entries) do
          count = count + 1
          if count <= vcs.SHOWN then
            files[count] = string.format("  %-11s%s%s", e.word, e.orig and (e.orig .. " -> ") or "", e.path)
          end
        end
      end
      if count == 0 and description == "" then return cb(nil, "Nothing to commit") end
      cb({
        files = files, count = count, initial = description, description = description,
        change = change, state = change .. commit,
      })
    end)
  end)
end

-- "jj commit" takes its message as an argument or from an editor only; these two
-- steps are the same, with the message on stdin. Both name the change the summary
-- showed, so that no other change can get the message.
function M.commit(job, message, info, cb)
  job:run(jj("describe", "--stdin", "-r", info.change), { stdin = message, log = true }, function(r)
    if r.code ~= 0 then return cb(r) end
    job:run(jj("new", info.change), { log = true }, cb)
  end)
end

function M.pull(job, cb)
  vcs.network_env(job, function(env)
    job:run(jj("git", "fetch"), { env = env, log = true }, cb)
  end)
end

-- One line per local bookmark and per tracked remote one.
local BOOKMARKS = [[if(remote,
  if(tracked, "R\0" ++ name ++ "\0" ++ remote ++ "\0" ++ tracking_ahead_count.lower() ++ "\0"
    ++ tracking_behind_count.lower() ++ "\0"),
  if(present && !conflict, "L\0" ++ name ++ "\0"))]]

-- Which tracked bookmarks may be pushed where. A remote bookmark that is "ahead"
-- has commits the local one lacks: pushing would move it sideways or back. A
-- deleted local bookmark is left alone.
local function parse_bookmarks(out)
  local fields = out:gmatch("([^%z]*)%z")
  local locals, remotes = {}, {}
  for tag in fields do
    local name = fields()
    if tag == "L" then
      locals[name] = true
    else
      remotes[#remotes + 1] = { name = name, remote = fields(), ahead = tonumber(fields()), behind = tonumber(fields()) }
    end
  end
  local push, order, refused = {}, {}, {}
  for _, b in ipairs(remotes) do
    if b.remote ~= "git" and locals[b.name] then
      if b.ahead > 0 then
        refused[#refused + 1] = b.name .. "@" .. b.remote
      elseif b.behind > 0 then
        if not push[b.remote] then
          push[b.remote] = {}
          order[#order + 1] = b.remote
        end
        table.insert(push[b.remote], b.name)
      end
    end
  end
  return order, push, refused
end

function M.push(job, cb)
  job:run(jj("bookmark", "list", "--all-remotes", "-T", BOOKMARKS), PARSE, function(r)
    if r.code ~= 0 then return cb(r) end
    local order, push, refused = parse_bookmarks(r.out)
    local note = #refused > 0
      and "Not pushed, the remote has commits the bookmark lacks: " .. table.concat(refused, " ") or nil
    if #order == 0 then return cb(nil, note or "Nothing to push: no tracked bookmark is ahead") end
    vcs.network_env(job, function(env)
      local function step(i)
        local argv = jj("git", "push", "--remote", order[i])
        for _, name in ipairs(push[order[i]]) do
          argv[#argv + 1] = "--bookmark"
          argv[#argv + 1] = "exact:" .. name
        end
        job:run(argv, { env = env, log = true }, function(p)
          if p.code == 0 and order[i + 1] then return step(i + 1) end
          local went = {}
          for _, to in ipairs(order) do went[#went + 1] = table.concat(push[to], " ") .. " to " .. to end
          p.pushed = table.concat(went, ", ")
          cb(p, note)
        end)
      end
      step(1)
    end)
  end)
end

return M
