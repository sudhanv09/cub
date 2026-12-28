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
local failure = vcs.failure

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

-- jj leaves large new files out and only warns, each time it takes a snapshot.
local function refused_files(err)
  local list = {}
  if err:find("Refused to snapshot", 1, true) then
    for path in err:gmatch("\n  ([^\n]-): [%d.]+%a+ %(%d+ bytes%); the maximum") do
      list[#list + 1] = { path = path, word = "too large" }
    end
  end
  return list
end

function M.status(job, snapshot, cb)
  local argv = (snapshot and jj or read)("log", "--no-graph", "-r", "@ | parents(@)", "-T", HEAD)
  job:run(argv, PARSE, function(r)
    if r.code ~= 0 then return cb(nil, failure(r)) end
    local working, parents, conflicts = parse_head(r.out)
    local refused = {}
    if snapshot then job.repo.refused = refused_files("\n" .. r.err) end
    for _, e in ipairs(job.repo.refused or {}) do
      if core.file.lstat(job.repo.root .. "/" .. e.path) then refused[#refused + 1] = e end
    end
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
          { name = "refused", title = "Left out by jj, too large", entries = refused },
        },
      }
      add_ignored(job, tree, function() cb(model) end)
    end)
  end)
end

local ESCAPES = { ["\\"] = "\\\\", ['"'] = '\\"', ["\n"] = "\\n", ["\r"] = "\\r", ["\t"] = "\\t" }

function M.fileset(path)
  return 'root-file:"' .. path:gsub('[%c\\"]', function(c)
    return ESCAPES[c] or string.format("\\x%02x", c:byte())
  end) .. '"'
end

function M.diff(job, group, entry, cb)
  if group == "refused" then
    return cb(nil, "Not in the working copy commit. To add it: jj config set --repo snapshot.max-new-file-size BYTES")
  end
  local argv = read("diff", "--git", "-r", "@", "--", M.fileset(entry.path))
  if entry.orig then argv[#argv + 1] = M.fileset(entry.orig) end
  job:run_bounded(argv, vcs.DIFF_BYTES, 0, cb)
end

-- The change and commit id of @ (the latter differs with every change of its tree,
-- description or parents), whether another commit has the same change id, and its description.
local NOW = [[change_id ++ "\0" ++ commit_id ++ "\0" ++ if(divergent, "1") ++ "\0" ++ description]]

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
      local change, commit, divergent, description = r.out:match("^(%w+)%z(%w+)%z(1?)%z(.*)$")
      local files, count, left_out = {}, 0, {}
      local chosen = has_choice(choice) and choice or nil
      for _, group in ipairs(model.groups) do
        for _, e in ipairs(group.entries) do
          if group.name == "refused" then
            left_out[#left_out + 1] = e.path
          elseif not chosen or chosen.files[e.path] then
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
        target = divergent == "1" and "@" or change, -- its change id would name two commits
        note = #left_out > 0 and "NOT committed, too large for jj: " .. table.concat(left_out, ", ") or nil,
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
local bit = require "bit"
local prep, left, right = cub_args[1], cub_args[2], cub_args[3]

local function read_all(path)
  local f = assert(io.open(path, "rb"))
  local data = f:read("*a")
  f:close()
  return data
end

local function fields(text)
  local out, pos = {}, 1
  while pos <= #text do
    local z = text:find("\0", pos, true)
    if not z then break end
    out[#out + 1] = text:sub(pos, z - 1)
    pos = z + 1
  end
  return out
end

local function fail(message)
  local f = io.open(prep .. "/error", "wb")
  if f then f:write(message); f:close() end
  io.stderr:write(message .. "\n")
  os.exit(1)
end

local function mkdirs(dir)
  if not dir or dir == "" then return end
  local ok, err = fileops.mkdir_p(dir)
  if not ok then error(err or ("cannot create " .. dir)) end
end

local function remove_path(path)
  local st = core.file.lstat(path)
  if not st then return end
  if st.type == "dir" then
    local ok, err = fileops.delete(path, { recursive = true })
    if not ok then error(err or ("cannot remove " .. path)) end
  else
    local ok, err = core.file.remove(path)
    if not ok then error(err or ("cannot remove " .. path)) end
  end
end

local function prune(path, stop)
  local dir = path:match("^(.*)/[^/]*$")
  while dir and #dir >= #stop and dir ~= stop do
    local entries = core.file.list(dir)
    if not entries or #entries > 0 then break end
    pcall(fileops.delete, dir)
    dir = dir:match("^(.*)/[^/]*$")
  end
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

local function copy_entry(src, dst, from_left)
  local st = core.file.lstat(src)
  if not st then remove_path(dst); return end
  local old = core.file.lstat(dst)
  if old then remove_path(dst) end
  if st.type == "dir" then
    mkdirs(dst)
    core.file.chmod(dst, 493)
    for _, name in ipairs(core.file.list(src) or {}) do
      local child = name:sub(-1) == "/" and name:sub(1, -2) or name
      copy_entry(src .. "/" .. child, dst .. "/" .. child, from_left)
    end
  elseif st.type == "symlink" then
    local target = assert(core.file.readlink(src))
    local ok, err = core.file.symlink(target, dst)
    if not ok then error(err or ("cannot create link " .. dst)) end
  elseif st.type == "file" then
    mkdirs((dst:match("^(.*)/[^/]*$")))
    copy_file(src, dst)
    local mode = bit.band(st.mode, 4095)
    if from_left then
      mode = bit.band(st.mode, 73) ~= 0 and 493 or 420
    end
    core.file.chmod(dst, mode)
  else
    error("unsupported file type: " .. st.type)
  end
end

local function check_fp(base, path, typ, mode, data)
  local st = core.file.lstat(base .. "/" .. path)
  if typ == "absent" then return st == nil end
  if not st or st.type ~= typ then return false end
  if typ == "file" then
    if tostring(st.mode) ~= mode then return false end
    return tostring(core.file.hash(base .. "/" .. path)) == data
  end
  if typ == "symlink" then
    return (core.file.readlink(base .. "/" .. path) or "") == data
  end
  return false
end

local function same_file(a, b)
  local fa = io.open(a, "rb")
  local fb = io.open(b, "rb")
  if not fa or not fb then
    if fa then fa:close() end
    if fb then fb:close() end
    return false
  end
  local same = true
  while true do
    local x = fa:read(65536)
    local y = fb:read(65536)
    if x ~= y then same = false; break end
    if not x then break end
  end
  fa:close()
  fb:close()
  return same
end

local ok, err = pcall(function()
  local whole = fields(read_all(prep .. "/whole"))
  local partial = fields(read_all(prep .. "/partial"))
  local keeps = {}
  local i = 1
  while i <= #whole do
    local path, typ, mode, data = whole[i], whole[i + 1], whole[i + 2], whole[i + 3]
    local orig, ot, om, od = whole[i + 4], whole[i + 5], whole[i + 6], whole[i + 7]
    i = i + 8
    if not check_fp(right, path, typ, mode, data) then
      return fail("The working copy changed since the choice was made")
    end
    if orig ~= "" and not check_fp(right, orig, ot, om, od) then
      return fail("The working copy changed since the choice was made")
    end
    if typ ~= "absent" then
      local keep = prep .. "/keep/" .. (#keeps + 1)
      mkdirs(prep .. "/keep")
      copy_entry(right .. "/" .. path, keep)
      keeps[#keeps + 1] = { path = path, keep = keep, orig = orig }
    else
      keeps[#keeps + 1] = { path = path, keep = nil, orig = orig }
    end
  end
  i = 1
  while i <= #partial do
    local path = partial[i]
    local rt, rm, rd = partial[i + 1], partial[i + 2], partial[i + 3]
    local pt, pfile = partial[i + 4], partial[i + 5]
    local present, tfile, tmode = partial[i + 6], partial[i + 7], partial[i + 8]
    i = i + 9
    if not check_fp(right, path, rt, rm, rd) then
      return fail("The working copy changed since the choice was made")
    end
    local lst = core.file.lstat(left .. "/" .. path)
    if pt == "absent" then
      if lst then return fail("The working copy changed since the choice was made") end
    elseif pt == "file" then
      local expected = prep .. "/files/" .. pfile
      if not lst or lst.type ~= "file"
        or not same_file(left .. "/" .. path, expected) then
        return fail("The working copy changed since the choice was made")
      end
    else
      return fail("The working copy changed since the choice was made")
    end
  end

  -- Right becomes left, then only the chosen parts are put back.
  local right_entries = core.file.list(right)
  if not right_entries then error("cannot list the right side") end
  for _, name in ipairs(right_entries) do
    local child = name:sub(-1) == "/" and name:sub(1, -2) or name
    remove_path(right .. "/" .. child)
  end
  for _, name in ipairs(core.file.list(left) or {}) do
    local child = name:sub(-1) == "/" and name:sub(1, -2) or name
    copy_entry(left .. "/" .. child, right .. "/" .. child, true)
  end

  for j = 1, #keeps do
    local k = keeps[j]
    local dst = right .. "/" .. k.path
    if k.keep then
      remove_path(dst)
      mkdirs((dst:match("^(.*)/[^/]*$")))
      copy_entry(k.keep, dst)
    else
      remove_path(dst)
      prune(dst, right)
    end
    if k.orig and k.orig ~= "" then
      local old = right .. "/" .. k.orig
      remove_path(old)
      prune(old, right)
    end
  end

  i = 1
  while i <= #partial do
    local path = partial[i]
    local present, tfile, tmode = partial[i + 6], partial[i + 7], partial[i + 8]
    i = i + 9
    local dst = right .. "/" .. path
    if present == "1" then
      mkdirs((dst:match("^(.*)/[^/]*$")))
      local old = core.file.lstat(dst)
      if old and old.type ~= "file" then remove_path(dst) end
      copy_file(prep .. "/files/" .. tfile, dst)
      if tmode ~= "0" and tmode ~= "" then
        local m = tonumber(tmode)
        if m then core.file.chmod(dst, bit.band(m, 4095)) end
      end
    else
      remove_path(dst)
      prune(dst, right)
    end
  end
end)
if not ok then fail(tostring(err)) end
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
local function fp_fields(fp)
  if fp.type == "file" then return "file", fp.mode, fp.hash end
  if fp.type == "symlink" then return "symlink", "", fp.target end
  if fp.type == "absent" then return "absent", "", "" end
  return fp.type, fp.mode or "", ""
end

local function write_file(path, data)
  local f = assert(io.open(path, "wb"))
  f:write(data or "")
  f:close()
end

-- Of a merge the text before it is on the left side that jj lays out for a diff program;
-- no revision has it. "1" and the text, "0" when @ adds the file, nothing when it leaves it alone.
local LEFT_SIDE = [[if [ -e "$1/$CUB_PATH" ]; then printf 1; cat "$1/$CUB_PATH"; elif [ -e "$2/$CUB_PATH" ]; then printf 0; fi]]

local function is_merge(message) return message:find("resolved to more than one revision", 1, true) ~= nil end

-- The text of path below @: cb(text), cb(nil) when it is not there, or cb(nil, message).
local function parent_text(job, path, cb)
  local fs = M.fileset(path)
  local function show(rev, other)
    job:run(read("file", "show", "-r", rev, "--", fs), PARSE, function(r)
      if r.code == 0 then return cb(r.out) end
      local message = failure(r)
      if r.code ~= 127 and message:find("No such path", 1, true) then return cb(nil) end
      if other and is_merge(message) then return other() end
      cb(nil, message)
    end)
  end
  show("@-", function()
    job:run(read("diff", "-r", "@", "--tool", "cub-left",
      "--config", 'merge-tools.cub-left.program="sh"',
      "--config", 'merge-tools.cub-left.diff-args=["-c", ' .. toml_string(LEFT_SIDE) .. ', "sh", "$left", "$right"]',
      "--", fs), { parse = true, env = { CUB_PATH = path } }, function(r)
        if r.code ~= 0 then return cb(nil, failure(r)) end
        if r.out == "" then return show("@") end
        cb(r.out:sub(1, 1) == "1" and r.out:sub(2) or nil)
      end)
  end)
end

local function commit_chosen(job, message, info, choice, cb)
  local patch = require "vcs.patch"
  local repo = job.repo
  local prep, prep_err = temp_dir()
  if not prep then return cb({ code = 1, out = "", err = prep_err }) end
  local function cleanup_prep()
    cleanup(prep)
  end
  local prev_cancel = job.on_cancel
  job.on_cancel = function()
    cleanup_prep()
    if prev_cancel then prev_cancel() end
  end
  local function fail(message)
    cleanup_prep()
    return cb({ code = 1, out = "", err = message })
  end
  local files_dir = prep .. "/files"
  if not core.file.mkdir(files_dir, 448) then
    return fail("cannot create the prepared directory")
  end
  local script = prep .. "/apply.lua"
  local sf = io.open(script, "wb")
  if not sf then return fail("cannot write the helper program") end
  sf:write(APPLY_LUA); sf:close()

  local entries = {}
  for _, group in ipairs(info.model.groups) do
    for _, e in ipairs(group.entries) do entries[e.path] = e end
  end
  local whole, partial = {}, {}
  local file_count = 0
  local function add_field(t, value) t[#t + 1] = value .. "\0" end
  local function add_prepared(data)
    file_count = file_count + 1
    write_file(prep .. "/files/" .. file_count, data)
    return tostring(file_count)
  end

  local paths = {}
  for path in pairs(choice.files) do paths[#paths + 1] = path end
  table.sort(paths)

  local function step(i)
    if i > #paths then
      write_file(prep .. "/whole", table.concat(whole))
      write_file(prep .. "/partial", table.concat(partial))
      -- By process id, which still works when cub was rebuilt or updated meanwhile.
      local exe = M.program or "/proc/" .. core.file.readlink("/proc/self") .. "/exe"
      local args = { exe, "--batch", script, prep, "$left", "$right" }
      local quoted = {}
      for j = 1, #args do quoted[j] = toml_string(args[j]) end
      local config = "ui.diff-editor=[" .. table.concat(quoted, ", ") .. "]"
      local argv = jj("commit", "-i", "-m", message, "--config", config,
        "--config", "ui.diff-instructions=false")
      job:run(argv, { log = true, env = { CUB_STATE_DIR = "" } }, function(r)
        local error_file = prep .. "/error"
        local ef = io.open(error_file, "rb")
        if r.code ~= 0 and ef then
          local text = ef:read("*a")
          ef:close()
          r.err = text ~= "" and text or r.err
        elseif ef then
          ef:close()
        end
        cleanup_prep()
        cb(r)
      end)
      return
    end
    local path = paths[i]
    local cf = choice.files[path]
    local entry = entries[path]
    if not entry then return fail("A chosen file is no longer changed: " .. path) end
    local is_whole = cf.whole and not next(cf.excluded or {})
    if is_whole then
      local fp = cf.shown
      if not fp then return fail("The working copy changed since the choice was made") end
      local typ, mode, data = fp_fields(fp)
      local orig, ot, om, od = "", "", "", ""
      -- The source of a copy stays; only that of a rename goes with it.
      if entry.word == "renamed" then
        orig = entry.orig
        ot, om, od = fp_fields(cf.orig_shown or { type = "absent" })
      end
      add_field(whole, path); add_field(whole, typ); add_field(whole, mode); add_field(whole, data)
      add_field(whole, orig); add_field(whole, ot); add_field(whole, om); add_field(whole, od)
      return step(i + 1)
    end
    local parsed = cf.parsed
    if not parsed then return fail("No diff for the chosen lines of " .. path) end
    if cf.shown and cf.shown.type ~= "file" then
      return fail("Only regular files can be chosen by parts")
    end
    local selected, count = {}, 0
    if cf.whole then
      if parsed.truncated then
        return fail("The diff of " .. path .. " is cut; clear its choice and choose whole file or fewer lines")
      end
      local all = patch.changed_lines(parsed)
      for j = 1, #all do selected[all[j]] = true; count = count + 1 end
      for raw in pairs(cf.excluded or {}) do
        if selected[raw] then selected[raw] = nil; count = count - 1 end
      end
    else
      for raw in pairs(cf.lines) do selected[raw] = true; count = count + 1 end
    end
    if count == 0 then return fail("Nothing chosen in " .. path) end
    if parsed.mode == "160000" then return fail("Submodules cannot be chosen by parts") end
    return parent_text(job, path, function(parent, perr)
      if perr then return fail(perr) end
      local target, terr = patch.apply_stage(parsed, selected, parent or "")
      if not target then return fail(terr) end
      local present = true
      if entry.word == "new file" then
        present = count > 0
      elseif entry.word == "deleted" then
        present = target ~= ""
      end
      local rt, rm, rd = fp_fields(cf.shown)
      local pt, pfile = "absent", ""
      if parent ~= nil then
        pt = "file"
        pfile = add_prepared(parent)
      end
      local tfile, tmode = "", "0"
      if present then
        tfile = add_prepared(target)
        if parent == nil and cf.shown and cf.shown.mode then tmode = cf.shown.mode end
      end
      add_field(partial, path)
      add_field(partial, rt); add_field(partial, rm); add_field(partial, rd)
      add_field(partial, pt); add_field(partial, pfile)
      add_field(partial, present and "1" or "0")
      add_field(partial, tfile); add_field(partial, tmode)
      step(i + 1)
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
    job:run(jj("describe", "--stdin", "-r", info.target), { stdin = message, log = true }, function(r)
      if r.code ~= 0 then return cb(r) end
      job:run(jj("new", info.target), { log = true }, cb)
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


---------------------------------------------------------------------------
-- History, commits, branches
---------------------------------------------------------------------------

local MAX_DIFF_BYTES = 300000

local LOG_T = [[commit_id ++ "\0" ++ commit_id.short(8) ++ "\0"
  ++ bookmarks.map(|b| b.name() ++ if(b.remote(), "@" ++ b.remote(), "")
    ++ if(b.conflict(), "?", "")).join("\n") ++ "\0"
  ++ if(current_working_copy, "@") ++ "\0" ++ description.first_line() ++ "\0"
  ++ author.name() ++ "\0" ++ author.email() ++ "\0" ++ author.timestamp().ago() ++ "\0"
  ++ description ++ "\0"
  ++ change_id.short(8) ++ "\0" ++ change_id.shortest(1).prefix() ++ "\0"
  ++ parents.map(|p| p.commit_id()).join(" ") ++ "\0"
  ++ working_copies ++ "\0"
  ++ tags.map(|t| t.name()).join("\n") ++ "\0"
  ++ if(immutable, "1", "0") ++ "\0"
  ++ if(empty, "1", "0") ++ if(conflict, "1", "0") ++ "\0"]]

local DETA_T = [[commit_id ++ "\0" ++ change_id.short(8) ++ "\0" ++ commit_id.short(8) ++ "\0"
  ++ description.first_line() ++ "\0" ++ description ++ "\0"
  ++ author.name() ++ "\0" ++ author.email() ++ "\0" ++ author.timestamp() ++ "\0"
  ++ committer.name() ++ "\0" ++ committer.email() ++ "\0" ++ committer.timestamp() ++ "\0"
  ++ parents.map(|p| p.commit_id()).join(" ") ++ "\0"
  ++ if(empty, "1") ++ "\0" ++ if(conflict, "1") ++ "\0"
  ++ bookmarks.map(|b| b.name() ++ if(b.remote(), "@" ++ b.remote(), "")
    ++ if(b.conflict(), "?", "")).join("\n") ++ "\0"
  ++ tags.map(|t| t.name()).join("\n") ++ "\0"
  ++ if(current_working_copy, "@") ++ "\0"
  ++ self.diff().stat().files().map(|f| f.path() ++ "\0" ++ f.lines_added() ++ "\0"
    ++ f.lines_removed() ++ "\0").join("")]]

local FILES_T = [[path ++ "\0" ++ source.path() ++ "\0" ++ status_char ++ "\0"]]

-- stringify: a name by itself is quoted where a revset needs it.
local BRANCHES_T = [[if(remote,
  "R\0" ++ stringify(name) ++ "\0" ++ stringify(remote) ++ "\0" ++ if(conflict, "1", "0") ++ "\0"
    ++ if(normal_target, normal_target.commit_id(), "") ++ "\0"
    ++ if(tracked, tracking_ahead_count.lower(), "0") ++ "\0"
    ++ if(tracked, tracking_behind_count.lower(), "0") ++ "\0",
  "L\0" ++ stringify(name) ++ "\0" ++ if(conflict, "1", "0") ++ "\0" ++ if(present, "1", "0") ++ "\0"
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
    -- The lines of the file start with "+", "-" or a space.
    if body:find("\nBinary files ", 1, true) or body:find("\nGIT binary patch", 1, true) then f.binary = true end
    diffs[#diffs + 1] = { path = f.path, orig = f.orig, text = body }
  end
  return diffs
end

-- jj counts the lines of a merge against its merged parents, but it is shown against the first.
local function count_lines(files, diffs)
  local by_path = {}
  for _, f in ipairs(files) do by_path[f.path] = f end
  for _, d in ipairs(diffs) do
    local added, removed = 0, 0
    local body = d.text:match("\n(@@ .*)$") or ""
    for sign in body:gmatch("\n([+-])") do
      if sign == "+" then added = added + 1 else removed = removed + 1 end
    end
    by_path[d.path].added, by_path[d.path].removed = added, removed
  end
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
    argv[#argv + 1] = M.fileset(opts.path)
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
    local labels, ref_items = {}, {}
    local is_current = (f[4] == "@")
    if is_current then
      labels[#labels + 1] = "@"
      ref_items[#ref_items + 1] = { label = "@", kind = "head" }
    end
    for name in f[3]:gmatch("[^\n]+") do
      labels[#labels + 1] = name
      local kind = name:find("@", 1, true) and "remote" or "local"
      ref_items[#ref_items + 1] = { label = name, kind = kind }
    end
    for tag in f[14]:gmatch("[^\n]+") do
      labels[#labels + 1] = "tag: " .. tag
      ref_items[#ref_items + 1] = { label = "tag: " .. tag, kind = "tag" }
    end
    if not is_current then
      -- "one@ two@"; a name with a space is quoted: "\"a b\"@".
      local rest = f[13]
      while rest:find("%S") do
        local ws, after = rest:match('^%s*("[^"]*"@)(.*)$')
        if not ws then ws, after = rest:match("^%s*(%S+)(.*)$") end
        labels[#labels + 1] = ws
        ref_items[#ref_items + 1] = { label = ws, kind = "workspace" }
        rest = after
      end
    end
    local parents = {}
    for parent in f[12]:gmatch("%S+") do
      if not parent:match("^0+$") then parents[#parents + 1] = parent end
    end
    local flags = f[16] or ""
    emit {
      id = f[1], short = f[2], change = f[10], change_prefix = f[11],
      refs = labels, ref_items = ref_items,
      current = is_current,
      immutable = (f[15] == "1"),
      empty = (flags:sub(1, 1) == "1"),
      conflict = (flags:sub(2, 2) == "1"),
      parents = parents,
      subject = subject, author = author, date = f[8],
    }
    if filter and emitted >= limit then
      stopped = true
      stop_job(job)
    end
  end
  local feed = vcs.records(function(data, from, to)
    nfields = nfields + 1
    fields[nfields] = data:sub(from, to)
    if nfields == 16 then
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
    if #f < 17 then return cb(nil, "Could not read commit " .. id) end
    local parents = {}
    for parent in f[12]:gmatch("%S+") do
      if not parent:match("^0+$") then parents[#parents + 1] = parent end
    end
    local root = #parents == 0
    local ref_items = {}
    if f[17] == "@" then ref_items[#ref_items + 1] = { label = "@", kind = "head" } end
    for name in f[15]:gmatch("[^\n]+") do
      ref_items[#ref_items + 1] = { label = name, kind = name:find("@", 1, true) and "remote" or "local" }
    end
    for tag in f[16]:gmatch("[^\n]+") do
      ref_items[#ref_items + 1] = { label = "tag: " .. tag, kind = "tag" }
    end
    local stats = {}
    local i = 18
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
      empty = (f[13] == "1"), conflict = (f[14] == "1"),
      ref_items = ref_items,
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
      job:run_bounded(diff_argv, MAX_DIFF_BYTES, 0, function(text, message, truncated)
        if not text then return cb(nil, message) end
        detail.truncated = truncated
        detail.diffs = split_sections(text, files)
        if detail.merge then count_lines(files, detail.diffs) end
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

-- As a string literal where jj would not take the name for a symbol.
local function bookmark_arg(name)
  if name:find("[^%w_/.+%-\128-\255]") or name:find("^[.+-]") or name:find("[.+-]$") or name:find("[.+-][.+-]") then
    return rev_string(name)
  end
  return name
end

function M.create_branch(job, name, cb)
  job:run(jj("bookmark", "create", "-r", "@", "--", bookmark_arg(name)), { log = true }, cb)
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
  parent_text(job, path, function(text, message)
    if text or message then return cb(text, message) end
    -- Not in the parent: a file jj tracks in @ is all new, one it does not list has no marks.
    job:run(read("file", "list", "-r", "@", "-T", [[self.path() ++ "\0"]], "--", M.fileset(path)),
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
  ++ "\0" ++ commit.author().timestamp().format("%s") ++ "\0" ++ commit.parents().len() ++ "\0"
  ++ if(commit.current_working_copy(), "@") ++ "\0"]]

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

-- `merged`: @ has several parents, so its own lines are read too and count as not committed.
local function blame(job, path, content, rev, handlers, merged)
  local revset = merged and "@" or rev or "@-"
  job:run(read("file", "show", "-r", revset, "--", M.fileset(path)), { parse = true }, function(shown)
    if shown.code ~= 0 then
      local message = failure(shown)
      if not rev and not merged and is_merge(message) then
        return blame(job, path, content, nil, handlers, true)
      end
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
        local own = merged and fields[6] == "@"
        fields = {}
        local key = change_id .. "\0" .. commit_id
        local meta = metas[key] or own and UNCOMMITTED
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
            if #fields == 6 then take_line() end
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

function M.blame(job, path, content, rev, handlers)
  blame(job, path, content, rev, handlers, false)
end

function M.commit_message(job, id, cb)
  job:run(read("log", "--no-graph", "-r", id, "-T", "description"), { parse = true }, function(r)
    if r.code ~= 0 then return cb(nil, failure(r)) end
    cb((r.out:gsub("\r\n", "\n"):gsub("\n+$", "")))
  end)
end

return M
