-- vcs.jj: the jj backend of lua/vcs.lua (its header lists the functions). Output
-- goes through templates with NUL separators. status snapshots the working copy
-- only when asked to; everything else read here uses --ignore-working-copy. There
-- is no index, so no stage or unstage. jj does not list ignored files; in a
-- colocated repository git does.
local core = require "core"
local vcs = require "vcs"
local timer = require "timer"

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


---------------------------------------------------------------------------
-- History, commits, branches
---------------------------------------------------------------------------

local MAX_DIFF_BYTES = 300000

local LOG_T = [[commit_id ++ "\0" ++ commit_id.short(8) ++ "\0"
  ++ bookmarks.map(|b| b.name() ++ if(b.remote(), "@" ++ b.remote(), "")
    ++ if(b.conflict(), "?", "")).join(" ") ++ "\0"
  ++ if(current_working_copy, "@") ++ "\0" ++ description.first_line() ++ "\0"
  ++ author.name() ++ "\0" ++ author.email() ++ "\0" ++ author.timestamp().ago() ++ "\0"
  ++ description ++ "\0"]]

local DETA_T = [[commit_id ++ "\0" ++ change_id.short(8) ++ "\0" ++ commit_id.short(8) ++ "\0"
  ++ description.first_line() ++ "\0" ++ description ++ "\0"
  ++ author.name() ++ "\0" ++ author.email() ++ "\0" ++ author.timestamp() ++ "\0"
  ++ committer.name() ++ "\0" ++ committer.email() ++ "\0" ++ committer.timestamp() ++ "\0"
  ++ parents.map(|p| p.commit_id()).join(" ") ++ "\0"
  ++ if(empty, "1") ++ "\0" ++ if(conflict, "1") ++ "\0"
  ++ self.diff().stat().files().map(|f| f.path() ++ "\0" ++ f.lines_added() ++ "\0"
    ++ f.lines_removed() ++ "\0").join("")]]

local FILES_T = [[path ++ "\0" ++ source.path() ++ "\0" ++ status_char ++ "\0"]]

local BRANCHES_T = [[if(remote,
  "R\0" ++ name ++ "\0" ++ remote ++ "\0" ++ if(conflict, "1", "0") ++ "\0"
    ++ if(normal_target, normal_target.commit_id(), "") ++ "\0"
    ++ if(tracked, tracking_ahead_count.lower(), "0") ++ "\0"
    ++ if(tracked, tracking_behind_count.lower(), "0") ++ "\0",
  "L\0" ++ name ++ "\0" ++ if(conflict, "1", "0") ++ "\0" ++ if(present, "1", "0") ++ "\0"
    ++ if(normal_target, normal_target.commit_id(), "") ++ "\0")]]

local STATUS_WORDS = {
  M = "modified", A = "new file", D = "deleted", R = "renamed", C = "copied",
}

local function stop_job(job)
  for p in pairs(job.procs) do p:kill() end
end

local function rev_string(s)
  return '"' .. s:gsub('[%c\\"]', function(c)
    return ESCAPES[c] or string.format("\\x%02x", c:byte())
  end) .. '"'
end

local function split_nul(s)
  local out = {}
  for field in (s .. "\0"):gmatch("([^%z]*)%z") do out[#out + 1] = field end
  return out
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

local function split_sections(text, files)
  local spans = {}
  for _, f in ipairs(files) do
    local header = "diff --git a/" .. (f.orig or f.path) .. " b/" .. f.path
    local s = find_header(text, header)
    if s then spans[#spans + 1] = { pos = s, file = f } end
  end
  table.sort(spans, function(a, b) return a.pos < b.pos end)
  local diffs = {}
  for i = 1, #spans do
    local stop = (spans[i + 1] and spans[i + 1].pos or #text + 1) - 1
    local f = spans[i].file
    local body = text:sub(spans[i].pos, stop)
    if body:find("Binary files ", 1, true) or body:find("GIT binary patch", 1, true) then f.binary = true end
    diffs[#diffs + 1] = { path = f.path, orig = f.orig, text = body }
  end
  return diffs
end

local function read_bounded(job, argv, cb)
  local parts, bytes, truncated = {}, 0, false
  job:run(argv, { parse = true, on_stdout = function(chunk)
    if truncated then return end
    local room = MAX_DIFF_BYTES - bytes
    if #chunk > room then
      parts[#parts + 1] = chunk:sub(1, room)
      bytes = bytes + room
      truncated = true
      stop_job(job)
    else
      parts[#parts + 1] = chunk
      bytes = bytes + #chunk
    end
  end }, function(r)
    if r.code ~= 0 and not truncated then return cb(nil, failure(r)) end
    cb(table.concat(parts), truncated)
  end)
end

function M.history(job, opts, emit, done)
  opts = opts or {}
  local skip, limit = opts.skip or 0, opts.limit or 100
  local filter = opts.filter and opts.filter ~= "" and opts.filter:lower() or nil
  local rev = opts.rev or "all() ~ root()"
  local argv = read("log", "--no-graph", "-r", rev, "-T", LOG_T)
  if not filter then
    argv[#argv + 1] = "-n"
    argv[#argv + 1] = tostring(skip + limit)
  end
  if opts.path then
    argv[#argv + 1] = "--"
    argv[#argv + 1] = fileset(opts.path)
  end
  local fields, nfields = {}, 0
  local matched, emitted, stopped = 0, 0, false
  local function emit_record(f)
    local subject, author, email, description = f[5], f[6], f[7], f[9]
    if filter then
      local author_key = (author .. " " .. email):lower()
      if not (author_key:find(filter, 1, true) or description:lower():find(filter, 1, true)) then
        return
      end
    end
    matched = matched + 1
    if matched <= skip then return end
    if emitted >= limit then return end
    emitted = emitted + 1
    local labels = {}
    if f[4] == "@" then labels[#labels + 1] = "@" end
    for name in f[3]:gmatch("%S+") do labels[#labels + 1] = name end
    emit {
      id = f[1], short = f[2], refs = labels, subject = subject, author = author, date = f[8],
    }
    if filter and emitted >= limit then
      stopped = true
      stop_job(job)
    end
  end
  local feed = vcs.records(function(data, from, to)
    nfields = nfields + 1
    fields[nfields] = data:sub(from, to)
    if nfields == 9 then
      emit_record(fields)
      fields, nfields = {}, 0
    end
  end)
  job:run(argv, { parse = true, on_stdout = feed }, function(r)
    if stopped or r.code == 0 then return done(nil, emitted) end
    done(failure(r), emitted)
  end)
end

function M.commit_detail(job, id, cb)
  job:run(read("log", "--no-graph", "-r", id, "-T", DETA_T), PARSE, function(r)
    if r.code ~= 0 then return cb(nil, failure(r)) end
    local f = split_nul(r.out)
    if #f < 14 then return cb(nil, "Could not read commit " .. id) end
    local parents = {}
    for parent in f[12]:gmatch("%S+") do
      if not parent:match("^0+$") then parents[#parents + 1] = parent end
    end
    local root = #parents == 0
    local stats = {}
    local i = 15
    while f[i] do
      stats[f[i]] = { added = tonumber(f[i + 1]) or 0, removed = tonumber(f[i + 2]) or 0 }
      i = i + 3
    end
    local from = root and "root()" or parents[1]
    local detail = {
      id = f[1], change = f[2], short = f[3], subject = f[4], message = f[5],
      author = f[6] .. (f[7] ~= "" and (" <" .. f[7] .. ">") or ""), author_date = f[8],
      committer = f[9] .. (f[10] ~= "" and (" <" .. f[10] .. ">") or ""), committer_date = f[11],
      committer_differs = (f[9] ~= f[6] or f[10] ~= f[7]),
      parents = parents, root = root, merge = #parents > 1,
    }
    job:run(read("diff", "--from", from, "--to", id, "-T", FILES_T), PARSE, function(d)
      if d.code ~= 0 then return cb(nil, failure(d)) end
      local records = split_nul(d.out)
      local files = {}
      local j = 1
      while records[j] do
        local path, source, char = records[j], records[j + 1], records[j + 2]
        j = j + 3
        if path and source and char then
          local orig = (char == "R" or char == "C") and source ~= path and source or nil
          local st = stats[path] or { added = 0, removed = 0 }
          files[#files + 1] = {
            path = path, orig = orig, word = STATUS_WORDS[char] or "changed",
            added = st.added, removed = st.removed,
          }
        end
      end
      detail.files = files
      detail.empty = #files == 0
      local diff_argv = read("diff", "--git", "--from", from, "--to", id)
      read_bounded(job, diff_argv, function(text, truncated)
        if not text then return cb(nil, truncated) end
        detail.truncated = truncated
        detail.diffs = split_sections(text or "", files)
        cb(detail)
      end)
    end)
  end)
end

function M.branches(job, cb)
  job:run(read("bookmark", "list", "--all-remotes", "-T", BRANCHES_T), PARSE, function(r)
    if r.code ~= 0 then return cb(nil, failure(r)) end
    local records = split_nul(r.out)
    local list = {}
    local i = 1
    while records[i] do
      local tag = records[i]
      if tag == "L" then
        local name, conflict, present, commit = records[i + 1], records[i + 2], records[i + 3], records[i + 4]
        i = i + 5
        if name and (present == "1" or conflict == "1") then
          local conflicted = conflict == "1"
          list[#list + 1] = {
            display = name .. (conflicted and " (conflict)" or ""),
            kind = "local", name = name,
            ref = "bookmarks(exact:" .. rev_string(name) .. ")",
            id = commit ~= "" and commit or nil, conflict = conflicted,
          }
        end
      elseif tag == "R" then
        local name, remote, conflict, commit = records[i + 1], records[i + 2], records[i + 3], records[i + 4]
        i = i + 7
        if name and remote then
          list[#list + 1] = {
            display = name .. "@" .. remote, kind = "remote", name = name, remote = remote,
            ref = "remote_bookmarks(exact:" .. rev_string(name) .. ", exact:" .. rev_string(remote) .. ")",
            id = commit ~= "" and commit or nil, conflict = conflict == "1",
          }
        end
      else
        i = i + 1
      end
    end
    table.sort(list, function(a, b) return a.display < b.display end)
    cb(list)
  end)
end

function M.switch(job, choice, cb)
  if choice.conflict then
    return cb({ code = 1, err = "Bookmark " .. choice.name .. " is conflicted; resolve it before switching" })
  end
  job:run(read("log", "--no-graph", "-r", choice.ref, "-T", 'commit_id ++ "\\0"'), PARSE, function(r)
    if r.code ~= 0 then return cb(r) end
    local got = r.out:match("^([^%z]+)")
    if got ~= choice.id then
      return cb({ code = 1, err = "Bookmark " .. choice.name .. " has changed since it was listed" })
    end
    job:run(jj("new", "--", choice.ref), { log = true }, cb)
  end)
end

function M.create_branch(job, name, cb)
  job:run(jj("bookmark", "create", "-r", "@", "--", name), { log = true }, cb)
end

---------------------------------------------------------------------------
-- Changed lines and blame
---------------------------------------------------------------------------

local function norm_eol(s)
  if s:find("\r\n", 1, true) then return (s:gsub("\r\n", "\n")) end
  return s
end

local function text_lines(s)
  if s == "" then return 0 end
  local n = select(2, s:gsub("\n", ""))
  return s:sub(-1) == "\n" and n or n + 1
end

function M.base(job, path, cb)
  job:run(read("file", "show", "-r", "@-", "--", path), { parse = true }, function(r)
    if r.code == 0 then return cb(r.out) end
    local message = failure(r)
    if r.code == 127 or not message:find("No such path", 1, true) then return cb(nil, message) end
    -- Not in the parent: a file jj tracks in @ is all new, one it does not list has no marks.
    job:run(read("file", "list", "-r", "@", "-T", [[self.path() ++ "\0"]], "--", path),
      { parse = true }, function(l)
        if l.code == 0 then
          for record in l.out:gmatch("([^%z]*)%z") do
            if record == path then return cb("") end
          end
        end
        cb(nil)
      end)
  end)
end

local BLAME = [[commit.change_id() ++ "\0" ++ commit.commit_id() ++ "\0" ++ commit.author().name()
  ++ "\0" ++ commit.author().timestamp().format("%s") ++ "\0" ++ commit.parents().len() ++ "\0"]]

local UNCOMMITTED = { uncommitted = true, id = nil, author = "", time = nil, has_parent = false }

local function blame_all_uncommitted(content, handlers)
  local n = text_lines(content)
  if n > 0 then
    if handlers.commit then handlers.commit(UNCOMMITTED) end
    handlers.group(0, n, UNCOMMITTED)
  end
  if handlers.flush then handlers.flush() end
  handlers.done(true)
end

local function intervals_from_hunks(hunks, R)
  local out = {}
  local a_pos, b_pos = 1, 1
  for i = 1, #hunks do
    local h = hunks[i]
    local keep = h[1] - a_pos
    if keep > 0 then out[#out + 1] = { b = b_pos - 1, r = a_pos - 1, count = keep } end
    a_pos, b_pos = h[1] + h[2], h[3] + h[4]
  end
  if a_pos <= R then out[#out + 1] = { b = b_pos - 1, r = a_pos - 1, count = R - a_pos + 1 } end
  return out
end

function M.blame(job, path, content, rev, handlers)
  local revset = rev or "@-"
  job:run(read("file", "show", "-r", revset, "--", path), { parse = true }, function(shown)
    if shown.code ~= 0 then
      local message = failure(shown)
      if shown.code == 127 then
        if handlers.flush then handlers.flush() end
        return handlers.done(false, message)
      end
      if message:find("No such path", 1, true) or message:find("No such revision", 1, true)
        or message:find("no such revision", 1, true) then
        return blame_all_uncommitted(content, handlers)
      end
      if handlers.flush then handlers.flush() end
      return handlers.done(false, message)
    end

    local function proceed(intervals, M)
      if M > 0 then
        local covered = 0
        for i = 1, #intervals do
          local iv = intervals[i]
          if iv.b > covered then
            if handlers.commit then handlers.commit(UNCOMMITTED) end
            handlers.group(covered, iv.b - covered, UNCOMMITTED)
          end
          covered = iv.b + iv.count
        end
        if covered < M then
          if handlers.commit then handlers.commit(UNCOMMITTED) end
          handlers.group(covered, M - covered, UNCOMMITTED)
        end
      end

      if #intervals == 0 then
        if handlers.flush then handlers.flush() end
        return handlers.done(true)
      end

      local argv = read("file", "annotate", "-r", revset, "-T", BLAME, "--", path)
      local fields = {}
      local feed
      local metas, line_index = {}, 0
      local iv_i = 1
      local pending
      local function flush_pending()
        if pending then
          handlers.group(pending.first, pending.count, pending.meta)
          pending = nil
        end
      end
      local function take_line()
        local change_id, commit_id, author, epoch, parents = fields[1], fields[2], fields[3], fields[4], fields[5]
        fields = {}
        local key = change_id .. "\0" .. commit_id
        local meta = metas[key]
        if not meta then
          meta = {
            id = change_id, commit_id = commit_id, author = author, time = tonumber(epoch),
            has_parent = tonumber(parents) > 0, boundary = tonumber(parents) == 0,
          }
          metas[key] = meta
          if handlers.commit then handlers.commit(meta) end
        end
        local r = line_index
        line_index = line_index + 1
        while intervals[iv_i] and intervals[iv_i].r + intervals[iv_i].count <= r do iv_i = iv_i + 1 end
        local iv = intervals[iv_i]
        local b
        if iv and r >= iv.r then b = iv.b + (r - iv.r) end
        if b then
          if pending and pending.meta == meta and pending.first + pending.count == b then
            pending.count = pending.count + 1
          else
            flush_pending()
            pending = { first = b, count = 1, meta = meta }
          end
        else
          flush_pending()
        end
      end
      job:run(argv, { parse = true, on_stdout = function(chunk)
        if not feed then
          feed = vcs.records(function(data, from, to)
            fields[#fields + 1] = data:sub(from, to)
            if #fields == 5 then take_line() end
          end)
        end
        feed(chunk)
        flush_pending()
        if handlers.flush then handlers.flush() end
      end }, function(r)
        flush_pending()
        if r.code ~= 0 then
          local message = failure(r)
          if handlers.flush then handlers.flush() end
          return handlers.done(false, message)
        end
        if handlers.flush then handlers.flush() end
        handlers.done(true)
      end)
    end

    local rt, ct = norm_eol(shown.out), norm_eol(content)
    local R, M = text_lines(rt), text_lines(ct)
    if rt == ct then
      local intervals = R > 0 and { { b = 0, r = 0, count = R } } or {}
      return proceed(intervals, M)
    end
    local deadline = 0
    local co = coroutine.create(function()
      return require("diff").lines_steps(rt, ct, function()
        if core.sys.now() >= deadline then coroutine.yield() end
      end)
    end)
    local function step()
      if job.cancelled or job.finished then return end
      deadline = core.sys.now() + 2
      local ok, hunks = coroutine.resume(co)
      if not ok then
        if handlers.flush then handlers.flush() end
        return handlers.done(false, "diff: " .. tostring(hunks))
      end
      if coroutine.status(co) == "dead" then
        return proceed(intervals_from_hunks(hunks, R), M)
      end
      timer.after(1, step)
    end
    step()
  end)
end

function M.commit_message(job, id, cb)
  job:run(read("log", "--no-graph", "-r", id, "-T", "description"), { parse = true }, function(r)
    if r.code ~= 0 then return cb(nil, failure(r)) end
    cb((r.out:gsub("\r\n", "\n"):gsub("\n+$", "")))
  end)
end

return M
