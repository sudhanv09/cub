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
  ++ self.conflicted_files().map(|e| e.path() ++ "\0").join("") ++ self.commit_id() ++ "\0"]]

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
    c.commit = fields()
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
        state = working and working.commit,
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

local function choice_signature(choice)
  local files = {}
  for path, cf in pairs(choice.files) do
    local ids = {}
    if cf.whole then ids[#ids + 1] = "W" end
    for raw in pairs(cf.lines or {}) do ids[#ids + 1] = "+" .. raw end
    for raw in pairs(cf.excluded or {}) do ids[#ids + 1] = "-" .. raw end
    table.sort(ids)
    files[#files + 1] = path .. "=" .. table.concat(ids, ",")
  end
  table.sort(files)
  return table.concat(files, ";")
end

local function has_choice(choice)
  return choice ~= nil and choice.files ~= nil and next(choice.files) ~= nil
end

function M.commit_info(job, cb)
  local choice = job.repo.choice
  M.status(job, true, function(model, message)
    if not model then return cb(nil, message) end
    if has_choice(choice) then
      if choice.state ~= model.state then
        return cb(nil, "The working copy changed since the choice was made; the choice is still shown")
      end
      for _, group in ipairs(model.groups) do
        if group.name == "conflicts" and #group.entries > 0 then
          return cb(nil, "Resolve the conflicts first")
        end
      end
    end
    job:run(read("log", "--no-graph", "-r", "@", "-T", NOW), PARSE, function(r)
      if r.code ~= 0 then return cb(nil, failure(r)) end
      local change, commit, description = r.out:match("^(%w+)%z(%w+)%z(.*)$")
      local files, count = {}, 0
      local chosen = has_choice(choice) and choice or nil
      for _, group in ipairs(model.groups) do
        for _, e in ipairs(group.entries) do
          if not chosen or chosen.files[e.path] then
            count = count + 1
            if count <= vcs.SHOWN then
              files[count] = string.format("  %-11s%s%s", e.word, e.orig and (e.orig .. " -> ") or "", e.path)
            end
          end
        end
      end
      if count == 0 and not chosen and description == "" then return cb(nil, "Nothing to commit") end
      if chosen and count == 0 then return cb(nil, "Nothing chosen to commit") end
      local state = change .. commit
      if chosen then state = state .. ":" .. choice_signature(chosen) end
      cb({
        files = files, count = count, initial = description, description = description,
        change = change, state = state, model = model,
      })
    end)
  end)
end

local function read_bytes(path)
  local f = io.open(path, "rb")
  if not f then return nil end
  local data = f:read("*a")
  f:close()
  return data
end

local function toml_string(s)
  local map = { ["\\"] = "\\\\", ['"'] = '\\"', ["\n"] = "\\n", ["\r"] = "\\r", ["\t"] = "\\t" }
  return '"' .. s:gsub('[%c\\"]', function(c)
    return map[c] or string.format("\\u%04x", c:byte())
  end) .. '"'
end

local APPLY_LUA = [[
local core = require "core"
local fileops = require "fileops"
local prep, right = cub_args[1], cub_args[3]
local function read_all(path)
  local f = assert(io.open(path, "rb"))
  local data = f:read("*a")
  f:close()
  return data
end
local function copy_file(from, to)
  local f = assert(io.open(from, "rb"))
  local g = assert(io.open(to, "wb"))
  while true do
    local chunk = f:read(65536)
    if not chunk then break end
    g:write(chunk)
  end
  f:close()
  g:close()
end
local removes = read_all(prep .. "/remove")
for path in removes:gmatch("([^%z]*)%z") do
  if path ~= "" then
    local dst = right .. "/" .. path
    local st = core.file.lstat(dst)
    if st then
      if st.type == "dir" then error("not a file: " .. dst) end
      assert(core.file.remove(dst))
    end
  end
end
local copy = read_all(prep .. "/copy")
local pos = 1
while pos <= #copy do
  local z1 = copy:find("\0", pos, true)
  if not z1 then break end
  local path = copy:sub(pos, z1 - 1)
  local z2 = copy:find("\0", z1 + 1, true)
  if not z2 then break end
  local index = copy:sub(z1 + 1, z2 - 1)
  pos = z2 + 1
  local dst = right .. "/" .. path
  local dir = dst:match("^(.*)/[^/]*$")
  if dir and dir ~= "" then
    local ok, err = fileops.mkdir_p(dir)
    if not ok then error(err) end
  end
  local st = core.file.stat(dst)
  if st and st.is_dir then error("not a file: " .. dst) end
  copy_file(prep .. "/files/" .. index, dst)
end
]]

local function temp_dir()
  local path = os.tmpname()
  os.remove(path)
  local ok, err = core.file.mkdir(path, 448) -- 0700
  if not ok then return nil, err or "cannot create temporary directory" end
  return path
end

local function cleanup(dir)
  if not dir then return end
  local ok, fileops = pcall(require, "fileops")
  if ok then pcall(fileops.delete, dir, { recursive = true }) end
end

-- Builds the commit tree for `choice` from the parent's files and the chosen
-- lines, lays it out in a temporary directory and lets `jj commit -i` copy it
-- into the right side through the diff editor program.
local function commit_chosen(job, message, info, choice, cb)
  local patch = require "vcs.patch"
  local repo = job.repo
  local prep, prep_err = temp_dir()
  if not prep then return cb({ code = 1, out = "", err = prep_err }) end
  local files_dir = prep .. "/files"
  if not core.file.mkdir(files_dir, 448) then
    cleanup(prep)
    return cb({ code = 1, out = "", err = "cannot create the prepared directory" })
  end
  local script = prep .. "/apply.lua"
  local sf = io.open(script, "wb")
  if not sf then cleanup(prep); return cb({ code = 1, out = "", err = "cannot write the helper program" }) end
  sf:write(APPLY_LUA); sf:close()

  local copies, removes = {}, {}
  local copy_count = 0
  local entries = {}
  for _, group in ipairs(info.model.groups) do
    if group.name ~= "conflicts" then
      for _, e in ipairs(group.entries) do entries[#entries + 1] = e end
    end
  end

  local function fail(message)
    cleanup(prep)
    return cb({ code = 1, out = "", err = message })
  end

  local function parent_content(path, done)
    job:run(read("file", "show", "-r", "@-", "--", path), PARSE, function(r)
      if r.code == 0 then return done(r.out) end
      if r.err:find("No such path", 1, true) then return done(nil) end
      return done(nil, failure(r))
    end)
  end

  local function add_target(entry, present, content)
    if not present then
      removes[#removes + 1] = entry.path .. "\0"
      return true
    end
    copy_count = copy_count + 1
    local name = prep .. "/files/" .. copy_count
    local f, err = io.open(name, "wb")
    if not f then return nil, err or "cannot write prepared file" end
    f:write(content or "")
    f:close()
    copies[#copies + 1] = entry.path .. "\0" .. copy_count .. "\0"
    return true
  end

  local function step(i)
    if i > #entries then
      local cf = io.open(prep .. "/copy", "wb")
      local rf = io.open(prep .. "/remove", "wb")
      if not cf or not rf then
        if cf then cf:close() end
        if rf then rf:close() end
        return fail("cannot write the prepared list")
      end
      cf:write(table.concat(copies)); cf:close()
      rf:write(table.concat(removes)); rf:close()
      local exe = core.file.readlink("/proc/self/exe")
      if not exe then return fail("cannot find the cub program") end
      local args = { exe, "--batch", script, prep, "$left", "$right" }
      local quoted = {}
      for j = 1, #args do quoted[j] = toml_string(args[j]) end
      local config = "ui.diff-editor=[" .. table.concat(quoted, ", ") .. "]"
      local argv = jj("commit", "-i", "-m", message, "--config", config,
        "--config", "ui.diff-instructions=false")
      job:run(argv, { log = true }, function(r)
        cleanup(prep)
        cb(r)
      end)
      return
    end
    local entry = entries[i]
    local cf = choice.files[entry.path]
    local function next_entry()
      return step(i + 1)
    end
    if cf and cf.whole and not next(cf.excluded or {}) then
      local abs = repo.root .. "/" .. entry.path
      local st = core.file.lstat(abs)
      if not st then
        local ok, err = add_target(entry, false)
        if not ok then return fail(err) end
        return next_entry()
      end
      local content = read_bytes(abs)
      if content == nil then return fail("cannot read " .. entry.path) end
      local ok, err = add_target(entry, true, content)
      if not ok then return fail(err) end
      return next_entry()
    end
    if cf and (cf.whole or next(cf.lines or {})) then
      local parsed = cf.parsed
      if not parsed then return fail("No diff for the chosen lines of " .. entry.path) end
      local selected, count = {}, 0
      if cf.whole then
        if parsed.truncated then
          return fail("The diff of " .. entry.path .. " is cut; clear its choice and choose whole file or fewer lines")
        end
        local all = patch.changed_lines(parsed)
        for j = 1, #all do selected[all[j]] = true; count = count + 1 end
        for raw in pairs(cf.excluded or {}) do
          if selected[raw] then selected[raw] = nil; count = count - 1 end
        end
      else
        for raw in pairs(cf.lines) do selected[raw] = true; count = count + 1 end
      end
      if count == 0 then return fail("Nothing chosen in " .. entry.path) end
      return parent_content(entry.path, function(parent, perr)
        if perr then return fail(perr) end
        local target, terr = patch.apply_stage(parsed, selected, parent or "")
        if not target then return fail(terr) end
        local present = true
        if entry.word == "new file" then
          present = count > 0
        elseif entry.word == "deleted" then
          present = target ~= ""
        end
        local ok, err = add_target(entry, present, target)
        if not ok then return fail(err) end
        next_entry()
      end)
    end
    return parent_content(entry.path, function(parent, perr)
      if perr then return fail(perr) end
      local ok, err = add_target(entry, parent ~= nil, parent or "")
      if not ok then return fail(err) end
      next_entry()
    end)
  end
  step(1)
end

-- "jj commit" takes its message as an argument or from an editor only; these two
-- steps are the same, with the message on stdin. Both name the change the summary
-- showed, so that no other change can get the message.
function M.commit(job, message, info, cb)
  local choice = job.repo.choice
  if not has_choice(choice) then
    job:run(jj("describe", "--stdin", "-r", info.change), { stdin = message, log = true }, function(r)
      if r.code ~= 0 then return cb(r) end
      job:run(jj("new", info.change), { log = true }, cb)
    end)
    return
  end
  job:run(read("log", "--no-graph", "-r", "@", "-T", 'change_id ++ "\\0" ++ commit_id'),
    PARSE, function(r)
      if r.code ~= 0 then return cb(r) end
      local change, commit = r.out:match("^(%w+)%z(%w+)")
      if change ~= info.change or (info.model and commit ~= info.model.state) then
        return cb({ code = 1, out = "", err = "The working copy changed since the choice was made" })
      end
      commit_chosen(job, message, info, choice, cb)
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
