-- project: project roots, remembered projects and the background file list source.
--
-- API
--   project.root(path_or_buf?) -> dir | nil
--     Nearest parent directory holding .jj, .git, .hg or a name from the variable
--     project_markers (a table of names, default {}). path_or_buf: a path, a buffer (file or
--     Dired) or nil for the current buffer. Paths and $HOME are canonical (symlinks resolved).
--     The walk stops at $HOME and never looks into its parent. Results are cached per directory
--     and recomputed when the marker of the cached root vanished.
--   project.remember(root)          remember a project, most recent first (lua/state.lua table
--                                   "projects"); called by the buffer_opened hook for every
--                                   file opened in a project
--   project.list() -> { dir, ... }  known projects, most recent first, without vanished ones
--                                   (missing directory or marker); vanished ones are forgotten
--   project.buffers(root) -> bufs   live non-special buffers visiting a file under root
--   project.file_source(root, list_files?) -> source, stop
--     Completion source (category "file", styles orderless + partial, sort "source") over the
--     files of root, shown relative to the root with candidate.data = absolute path. Files
--     arrive in growing batches without slowing the prompt; minibuffer.refresh keeps the
--     selection on the same candidate. list_files(root, on_files, done) -> cancel: a function
--     that lists files, calling on_files(paths) with batches and done() at the end. The default
--     walks the tree with core.file.list in short timer slices, skipping .git, .jj,
--     node_modules, target and build, and not following symlinked directories. stop() cancels
--     the listing.
-- Variable
--   project_markers   extra marker file/directory names for project.root.
local buffer = require "buffer"
local core = require "core"
local hooks = require "hooks"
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

local function is_root(dir)
  local names = marker_names()
  for i = 1, #names do
    local st = core.file.lstat(join_path(dir, names[i]))
    if st then return true end
  end
  return false
end

-- Path or buffer -> path string and whether it is a directory.
local function resolve_input(x)
  if x == nil then x = buffer.current() end
  if type(x) == "table" then
    if x.path then return x.path, false end
    if x.dired and x.dired.dir then return x.dired.dir, true end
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
  if p ~= "/" then
    local st = core.file.stat(p)
    local is_dir = force_dir or (st and st.is_dir)
    if not is_dir then p = parent_dir(p) end
  end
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

local function state_table()
  local data = state.get(STATE_NAME)
  if type(data.list) ~= "table" then data.list = {} end
  return data
end

function M.remember(root)
  if type(root) ~= "string" or root == "" then return end
  root = canonical(root)
  if not root or not is_root(root) then return end
  local data = state_table()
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

function M.list()
  local data = state_table()
  local out, seen, changed = {}, {}, false
  for i = 1, #data.list do
    local root = data.list[i]
    if type(root) == "string" and not seen[root] and is_root(root) then
      seen[root] = true
      out[#out + 1] = root
    else
      changed = true
    end
  end
  if changed then
    data.list = out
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

function M.file_source(root, list_files)
  root = buffer.normalize_path(root)
  local items = {}
  local seen = {}
  local stopped = false
  local cancel_listing
  local source = {
    category = "file",
    sort = "source",
    styles = { "orderless", "partial" },
    candidates = function() return items end,
  }
  local function add_batch(paths)
    if stopped then return end
    local added = false
    for i = 1, #paths do
      local path = paths[i]
      if not seen[path] then
        seen[path] = true
        local rel = path
        local prefix = root == "/" and "/" or (root .. "/")
        if path == root then
          rel = "."
        elseif path:sub(1, #prefix) == prefix then
          rel = path:sub(#prefix + 1)
        end
        items[#items + 1] = { text = rel, data = path }
        added = true
      end
    end
    if added then require("minibuffer").refresh(source) end
  end
  local lister = list_files or list_files_slices
  local cancel = lister(root, add_batch, function() cancel_listing = nil end)
  cancel_listing = cancel
  local function stop()
    if stopped then return end
    stopped = true
    if type(cancel_listing) == "function" then cancel_listing() end
    cancel_listing = nil
  end
  return source, stop
end

return M
