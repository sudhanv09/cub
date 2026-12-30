-- project: project roots, remembered projects and the background file list source.
--
-- API
--   project.root(path_or_buf?) -> dir | nil
--     Nearest parent directory holding .jj, .git, .hg or a name from the variable
--     project_markers (a table of names, default {}), or added with project.add.
--     path_or_buf: a path, a buffer (file, Dired or terminal) or nil for the current buffer. Paths and
--     $HOME are canonical (symlinks resolved). The walk stops at $HOME and never looks into its
--     parent. Results are cached per directory, recomputed when the cached root stopped being
--     one, and dropped by add and forget.
--   project.has_marker(dir) -> bool   whether dir itself holds a marker (added folders need none)
--   project.addable(dir) -> root | nil, err
--     The canonical directory project.add would register. Refused: a non-directory, /, $HOME
--     and the parents of $HOME.
--   project.add(dir) -> root | nil, err
--     Register a directory as a project, marker or not, and remember it.
--   project.remember(root)          remember a project, most recent first (lua/state.lua table
--                                   "projects"); called by the buffer_opened hook for every
--                                   file opened in a project
--   project.list() -> { dir, ... }  known projects, most recent first. One whose directory is
--                                   missing (unplugged drive) is hidden but kept; one that lost
--                                   its marker and was not added is forgotten
--   project.forget(root)            forget a remembered or added project
--   project.buffers(root) -> bufs   live non-special buffers visiting a file under root
--   project.file_source(root, list_files?) -> source, stop
--     Streamed completion source (source.start, lua/completion.lua) over the files of root,
--     category "file", styles orderless + partial, preselect "first", shown relative to the
--     root with candidate.data = { path = relative, abs = absolute }. The default lists with
--     `fd --type f --strip-cwd-prefix --print0 --color never` (or fdfind) when it can be
--     started, falling back to a timer-sliced core.file.list walk that skips .git, .jj,
--     node_modules, target and build and does not follow symlinked directories. A custom
--     list_files(root, on_files, done) -> cancel replaces the default. stop() cancels the
--     running job (closing the prompt also cancels it).
-- Variable
--   project_markers   extra marker file/directory names for project.root.
local buffer = require "buffer"
local core = require "core"
local echo = require "echo"
local hooks = require "hooks"
local proc = require "proc"
local state = require "state"
local timer = require "timer"
local vars = require "vars"

local M = {}

local STATE_NAME = "projects"
local BASE_MARKERS = { ".jj", ".git", ".hg" }

vars.define("project_markers", {
  default = {},
  validate = function(v)
    if type(v) == "string" then
      if v == "" then return nil, "marker name must not be empty" end
      return true
    end
    if type(v) ~= "table" then
      return nil, "expected a table of marker names or one marker name"
    end
    for i = 1, #v do
      if type(v[i]) ~= "string" or v[i] == "" then
        return nil, "marker names must be non-empty strings"
      end
    end
    return true
  end,
  doc = "Extra marker file or directory names that mark a project root, besides .jj, .git and .hg.",
})

vars.define("project_auto_remember", {
  default = true,
  validate = function(v)
    if type(v) == "boolean" then return true end
    return nil, "expected true or false"
  end,
  doc = "Remember a project when one of its files is opened; false lists only the folders you added.",
})

local function parent_dir(path)
  if path == "/" or path == "" then return "/" end
  local q = path:gsub("/+$", "")
  if q == "" then return "/" end
  local parent = q:match("^(.*)/[^/]+$")
  if not parent or parent == "" then return "/" end
  return parent
end

local function join_path(dir, name)
  if dir == "/" then return "/" .. name end
  return dir .. "/" .. name
end

local function is_under(path, root)
  if path == root then return true end
  if root == "/" then return path:sub(1, 1) == "/" end
  return path:sub(1, #root + 1) == root .. "/"
end

local function canonical(path)
  if type(path) ~= "string" or path == "" then return nil end
  local real = core.file.realpath(path)
  if real then return real end
  return buffer.normalize_path(path)
end

local function marker_names()
  local names = {}
  for i = 1, #BASE_MARKERS do names[i] = BASE_MARKERS[i] end
  local extra = vars.get("project_markers")
  if type(extra) == "string" then
    if extra ~= "" then names[#names + 1] = extra end
  elseif type(extra) == "table" then
    for i = 1, #extra do
      if type(extra[i]) == "string" and extra[i] ~= "" then names[#names + 1] = extra[i] end
    end
  end
  return names
end

local function state_table()
  local data = state.get(STATE_NAME)
  if type(data.list) ~= "table" then data.list = {} end
  if type(data.added) ~= "table" then data.added = {} end
  return data
end

local function is_dir(path)
  local st = core.file.stat(path)
  return st ~= nil and st.is_dir
end

function M.has_marker(dir)
  local names = marker_names()
  for i = 1, #names do
    local st = core.file.lstat(join_path(dir, names[i]))
    if st then return true end
  end
  return false
end

local function is_root(dir)
  return state_table().added[dir] and is_dir(dir) or M.has_marker(dir)
end

-- Path or buffer -> path string and whether it is a directory.
local function resolve_input(x)
  if x == nil then x = buffer.current() end
  if type(x) == "table" then
    if x.path then return x.path, false end
    if x.dired and x.dired.dir then return x.dired.dir, true end
    if x.terminal then return x.terminal.root, true end
    return nil
  elseif type(x) == "string" then
    if x == "" then return nil end
    return x, x:sub(-1) == "/"
  end
  return nil
end

local cache = {} -- canonical start directory -> root

local function start_dir(path, force_dir)
  local p = buffer.normalize_path(path)
  local real = core.file.realpath(p)
  if real then p = real end
  if p ~= "/" and not force_dir and not is_dir(p) then p = parent_dir(p) end
  return p
end

local function home_dir()
  local home = os.getenv("HOME")
  if not home or home == "" then return nil end
  local real = core.file.realpath(home)
  return real or buffer.normalize_path(home)
end

function M.root(path_or_buf)
  local path, force_dir = resolve_input(path_or_buf)
  if not path then return nil end
  local start = start_dir(path, force_dir)
  local cached = cache[start]
  if cached then
    if is_root(cached) then return cached end
    cache[start] = nil
  end
  local home = home_dir()
  local stop = home and is_under(start, home) and home or nil
  local dir = start
  while true do
    if is_root(dir) then
      cache[start] = dir
      return dir
    end
    if stop and dir == stop then return nil end
    local parent = parent_dir(dir)
    if parent == dir then return nil end
    dir = parent
  end
end

---------------------------------------------------------------------------
-- Remembered projects
---------------------------------------------------------------------------

-- Removed since the last save. Kept no longer: another cub may use the project again.
local forgotten = {}

state.set_merge(STATE_NAME, function(loc, disk)
  if type(loc) ~= "table" then loc = {} end
  local out, seen = {}, {}
  if type(loc.list) == "table" then
    for i = 1, #loc.list do
      local v = loc.list[i]
      if type(v) == "string" and not seen[v] and not forgotten[v] then
        seen[v] = true
        out[#out + 1] = v
      end
    end
  end
  if type(disk) == "table" and type(disk.list) == "table" then
    for i = 1, #disk.list do
      local v = disk.list[i]
      if type(v) == "string" and not seen[v] and not forgotten[v] then
        seen[v] = true
        out[#out + 1] = v
      end
    end
  end
  loc.list = out
  local added = {}
  local function take(set)
    if type(set) ~= "table" then return end
    for v in pairs(set) do
      if type(v) == "string" and not forgotten[v] then added[v] = true end
    end
  end
  take(loc.added)
  take(type(disk) == "table" and disk.added)
  loc.added = added
  cache = {} -- another cub may have added a nearer root
  return loc
end, function() forgotten = {} end)

function M.remember(root)
  if type(root) ~= "string" or root == "" then return end
  root = canonical(root)
  if not root or not is_root(root) then return end
  local data = state_table()
  if not vars.get("project_auto_remember") and not data.added[root] then return end
  forgotten[root] = nil
  local out = { root }
  for i = 1, #data.list do
    local v = data.list[i]
    if type(v) == "string" and v ~= root then out[#out + 1] = v end
  end
  local changed = #out ~= #data.list
  if not changed then
    for i = 1, #out do
      if data.list[i] ~= out[i] then changed = true; break end
    end
  end
  if changed then
    data.list = out
    state.touch(STATE_NAME)
  end
end

function M.addable(dir)
  local root = canonical(dir)
  if not root then return nil, "No directory given" end
  local home = home_dir()
  local why
  if not is_dir(root) then
    why = "it is not a directory"
  elseif root == "/" then
    why = "it is the whole file system"
  elseif root == home then
    why = "it is your home folder"
  elseif home and is_under(home, root) then
    why = "it contains your home folder"
  end
  if why then return nil, "Cannot add " .. root .. " as a project: " .. why end
  return root
end

function M.add(dir)
  local root, err = M.addable(dir)
  if not root then return nil, err end
  local data = state_table()
  if not data.added[root] then
    data.added[root] = true
    state.touch(STATE_NAME)
  end
  cache = {}
  M.remember(root)
  return root
end

function M.forget(root)
  if type(root) ~= "string" or root == "" then return end
  local canon = canonical(root)
  forgotten[root] = true
  if canon then forgotten[canon] = true end
  local data = state_table()
  local removed = false
  for i = #data.list, 1, -1 do
    local v = data.list[i]
    if v == root or (canon and v == canon) then
      table.remove(data.list, i)
      removed = true
    end
  end
  data.added[root] = nil
  if canon then data.added[canon] = nil end
  cache = {}
  if removed or state.is_enabled() then state.touch(STATE_NAME) end
end

function M.list()
  local data = state_table()
  local all = vars.get("project_auto_remember")
  local out, kept, seen = {}, {}, {}
  for i = 1, #data.list do
    local root = data.list[i]
    if type(root) == "string" and not seen[root] then
      seen[root] = true
      if not is_dir(root) then
        kept[#kept + 1] = root
      elseif is_root(root) then
        kept[#kept + 1] = root
        if all or data.added[root] then out[#out + 1] = root end
      else
        forgotten[root] = true
      end
    end
  end
  if #kept ~= #data.list then
    data.list = kept
    state.touch(STATE_NAME)
  end
  return out
end

function M.buffers(root)
  local out = {}
  if type(root) ~= "string" or root == "" then return out end
  local canonical_root = canonical(root)
  if not canonical_root then return out end
  for _, b in ipairs(buffer.list()) do
    if b.alive and not b.special and b.path then
      local p = canonical(b.path)
      if p and is_under(p, canonical_root) then out[#out + 1] = b end
    end
  end
  return out
end

hooks.add("buffer_opened", function(buf)
  if buf and buf.path then
    local root = M.root(buf.path)
    if root then M.remember(root) end
  end
end)

---------------------------------------------------------------------------
-- Background file list source
---------------------------------------------------------------------------

local SKIP_DIRS = {
  [".git"] = true, [".jj"] = true, ["node_modules"] = true,
  ["target"] = true, ["build"] = true,
}
local SLICE_MS = 4

-- Lists every file under root in short timer slices. Symlinked directories are not followed.
local function list_files_slices(root, on_files, done)
  local stack = { { dir = root } }
  local stopped = false
  local handle
  local batch = {}
  local function flush()
    if #batch > 0 then
      on_files(batch)
      batch = {}
    end
  end
  local function step()
    handle = nil
    if stopped then return end
    local deadline = core.sys.now() + SLICE_MS
    local count = 0
    while #stack > 0 do
      local frame = stack[#stack]
      if not frame.names then
        frame.names = core.file.list(frame.dir) or {}
        frame.index = 1
        frame.prefix = frame.dir == "/" and "/" or (frame.dir .. "/")
      end
      local names = frame.names
      while frame.index <= #names do
        local entry = names[frame.index]
        frame.index = frame.index + 1
        local is_dir = entry:sub(-1) == "/"
        local name = is_dir and entry:sub(1, -2) or entry
        local full = frame.prefix .. name
        if is_dir then
          if not SKIP_DIRS[name] then
            local st = core.file.lstat(full)
            if st and st.type == "dir" then
              stack[#stack + 1] = { dir = full }
            end
          end
        else
          batch[#batch + 1] = full
        end
        count = count + 1
        if count % 64 == 0 and core.sys.now() >= deadline then break end
      end
      if frame.index > #names then
        for i = #stack, 1, -1 do
          if stack[i] == frame then
            table.remove(stack, i)
            break
          end
        end
      end
      if core.sys.now() >= deadline then break end
    end
    flush()
    if stopped then return end
    if #stack > 0 then
      handle = timer.after(1, step)
    else
      done()
    end
  end
  handle = timer.after(0, step)
  return function()
    stopped = true
    if handle then
      timer.cancel(handle)
      handle = nil
    end
  end
end

local function is_vcs_dir(rel)
  for part in rel:gmatch("[^/]+") do
    if part == ".git" or part == ".jj" then return true end
  end
  return false
end

function M.file_source(root, list_files)
  root = buffer.normalize_path(root)
  local prefix = root == "/" and "/" or (root .. "/")
  local function rel_of(path)
    if path == root then return "." end
    if path:sub(1, #prefix) == prefix then return path:sub(#prefix + 1) end
    return path
  end
  local current_job
  local source = {
    category = "file",
    sort = "source",
    styles = { "orderless", "partial" },
    -- fd lists the whole project; typing only filters the names received.
    query = function() return "" end,
    annotate = function() return nil end,
  }
  source.start = function(_input, sink)
    local job = {
      canceled = false, proc = nil, timer = nil, stop = nil, raw = "", seen = {},
    }
    function job.cancel()
      if job.canceled then return end
      job.canceled = true
      if job.timer then timer.cancel(job.timer); job.timer = nil end
      if job.proc then job.proc:kill(); job.proc = nil end
      if job.stop then job.stop(); job.stop = nil end
    end
    local function add_paths(paths)
      if job.canceled then return end
      local batch = {}
      for i = 1, #paths do
        local path = paths[i]
        if not job.seen[path] then
          job.seen[path] = true
          local rel = rel_of(path)
          batch[#batch + 1] = {
            text = rel,
            data = { path = rel, abs = path },
          }
        end
      end
      if #batch > 0 then sink.add(batch) end
    end
    if list_files then
      local cancel = list_files(root, add_paths, function()
        if not job.canceled then sink.done() end
      end)
      if type(cancel) == "function" then job.stop = cancel end
      return job
    end
    local function start_timer()
      local cancel = list_files_slices(root, add_paths, function()
        if not job.canceled then sink.done() end
      end)
      if type(cancel) == "function" then job.stop = cancel end
    end
    local function start_fd(name, fallback)
      if job.canceled then return end
      local p, message = proc.start {
        cmd = { name, "--type", "f", "--strip-cwd-prefix", "--print0", "--color", "never" },
        cwd = root,
        on_stdout = function(data)
          if job.canceled then return end
          job.raw = job.raw .. data
          local raw = job.raw
          local from, paths = 1, {}
          while true do
            local z = raw:find("\0", from, true)
            if not z then break end
            local rel = raw:sub(from, z - 1)
            if rel ~= "" and not is_vcs_dir(rel) then
              paths[#paths + 1] = join_path(root, rel)
            end
            from = z + 1
          end
          job.raw = raw:sub(from)
          if #paths > 0 then add_paths(paths) end
        end,
        on_exit = function(code)
          if job.canceled then return end
          if job.raw ~= "" then
            local rest = job.raw
            job.raw = ""
            if rest ~= "" and not is_vcs_dir(rest) then
              add_paths({ join_path(root, rest) })
            end
          end
          job.proc = nil
          if code == 0 or code == 1 then
            sink.done()
          else
            start_timer()
          end
        end,
      }
      if not p then
        if fallback then return start_fd(fallback, nil) end
        if message and message ~= "" then
          echo.show(message .. " (using built-in file listing)")
        end
        start_timer()
        return
      end
      job.proc = p
    end
    start_fd("fd", "fdfind")
    return job
  end
  local function stop()
    local job = current_job
    current_job = nil
    if job and job.cancel then job.cancel() end
  end
  local start = source.start
  source.start = function(input, sink)
    local job = start(input, sink)
    current_job = job
    return job
  end
  return source, stop
end

return M
