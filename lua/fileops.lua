-- fileops: higher-level file operations on top of core.file, shared by Dired commands and
-- wdired. Synchronous. Every function returns true or nil, err (a message naming the path).
--
-- Frozen interface (0.4 contract):
--   fileops.move(from, to)          rename; on "xdev" falls back to copy + delete; never
--                                   overwrites ("exists"). Open buffers visiting `from` (or files
--                                   under it when it is a directory) get their path updated.
--   fileops.copy(from, to)          files: core.file.copy; directories: recursive (symlinks copied
--                                   as links, never followed); never overwrites
--   fileops.delete(path, opts?)     files and symlinks: remove; directories: rmdir, or recursive
--                                   when opts.recursive (never follows symlinks); open buffers are
--                                   left untouched (use visiting to find them)
--   fileops.visiting(path) -> buffers  live buffers whose path is `path` or under `path/`
--   fileops.mkdir_p(path)           creates missing parents
--   fileops.symlink(target, link)
--   fileops.chmod(path, spec)       spec: number (mode) or string "644" / "u+x,go-w"
--   fileops.touch(path)
--   fileops.exists(path) -> bool    lstat-based (dangling symlinks exist)
--   fileops.same_file(a, b) -> bool both name the same existing file (device and inode), through
--                                   symlinks, hard links and other spellings
local core = require "core"

local M = {}

local function fail(path, err)
  return nil, path .. ": " .. tostring(err)
end

-- Trailing slashes make lstat follow a symlink to a directory; strip them (keep "/").
local function strip_slashes(path)
  if path == "" then return path end
  local p = path:gsub("/+$", "")
  if p == "" then return "/" end
  return p
end

-- Lexical absolute form: joins relative paths with PWD, collapses "//", "/./" and "dir/..".
local function absolute(path)
  local p = path
  if p:sub(1, 1) ~= "/" then
    local cwd = os.getenv("PWD") or "/"
    if cwd:sub(1, 1) ~= "/" then cwd = "/" .. cwd end
    p = cwd .. "/" .. p
  end
  local parts = {}
  for seg in p:gmatch("[^/]+") do
    if seg == "." then
      -- skip
    elseif seg == ".." then
      if #parts > 0 then parts[#parts] = nil end
    else
      parts[#parts + 1] = seg
    end
  end
  return "/" .. table.concat(parts, "/")
end

function M.same_file(a, b)
  local x, y = core.file.stat(a), core.file.stat(b)
  return x ~= nil and y ~= nil and x.dev == y.dev and x.ino == y.ino
end

-- Whether `to`, resolved, is `dir` or lies inside it.
local function inside(to, dir)
  local p = core.file.realpath(to) or to
  while p do
    if M.same_file(p, dir) then return true end
    p = p:match("^(.+)/[^/]*$")
  end
  return false
end

local function is_under(path, dir)
  if path == dir then return true end
  if dir == "/" then return path:sub(1, 1) == "/" end
  return path:sub(1, #dir + 1) == dir .. "/"
end

local function update_buffer_paths(from, to)
  local from_abs = absolute(from)
  local to_abs = absolute(to)
  local buffer = require "buffer"
  for _, b in ipairs(buffer.list()) do
    if b.alive and b.path then
      local bp = absolute(b.path)
      if bp == from_abs then
        b:set_path(to_abs)
      elseif is_under(bp, from_abs) then
        local suffix = from_abs == "/" and bp or bp:sub(#from_abs + 1)
        b:set_path(to_abs .. suffix)
      end
    end
  end
end

function M.visiting(path)
  local target = absolute(path)
  local buffer = require "buffer"
  local found = {}
  for _, b in ipairs(buffer.list()) do
    if b.alive and b.path and is_under(absolute(b.path), target) then
      found[#found + 1] = b
    end
  end
  return found
end

local function parent_of(path)
  local p = path:gsub("/+$", "")
  if p == "" or p == "/" or p == "." then return nil end
  local parent = p:match("^(.*)/[^/]+$")
  if not parent then return "." end
  if parent == "" then return "/" end
  return parent
end

local function copy_dir(from, to, mode)
  -- Create writable first so a read-only source mode cannot block copying children;
  -- the source mode is applied last.
  local ok, err = core.file.mkdir(to, bit.bor(mode, 0x1c0))
  if not ok then return fail(to, err) end
  local names, lerr = core.file.list(from)
  if not names then
    M.delete(to, { recursive = true })
    return fail(from, lerr)
  end
  for _, entry in ipairs(names) do
    local name = entry:gsub("/+$", "")
    local ok2, err2 = M.copy(from .. "/" .. name, to .. "/" .. name)
    if not ok2 then
      M.delete(to, { recursive = true })
      return nil, err2
    end
  end
  local cok, cerr = core.file.chmod(to, mode)
  if not cok then
    M.delete(to, { recursive = true })
    return fail(to, cerr)
  end
  return true
end

local function delete_dir(path)
  local names, err = core.file.list(path)
  if not names then return fail(path, err) end
  for _, entry in ipairs(names) do
    local name = entry:gsub("/+$", "")
    local child = path .. "/" .. name
    local st, serr = core.file.lstat(child)
    if not st then return fail(child, serr) end
    local ok, derr
    if st.type == "dir" then
      ok, derr = delete_dir(child)
    else
      ok, derr = core.file.remove(child)
      if not ok then
        local _, msg = fail(child, derr)
        return nil, msg
      end
    end
    if not ok then return nil, derr end
  end
  local ok, rerr = core.file.rmdir(path)
  if not ok then return fail(path, rerr) end
  return true
end

local function delete_path(path, recursive)
  local st, err = core.file.lstat(path)
  if not st then return fail(path, err) end
  if st.type == "dir" then
    if recursive then return delete_dir(path) end
    local ok, rerr = core.file.rmdir(path)
    if not ok then return fail(path, rerr) end
    return true
  end
  local ok, rerr = core.file.remove(path)
  if not ok then return fail(path, rerr) end
  return true
end

function M.move(from, to)
  from = strip_slashes(from)
  to = strip_slashes(to)
  local ok, err = core.file.rename(from, to)
  if ok then
    update_buffer_paths(from, to)
    return true
  end
  if err == "xdev" then
    local existed = core.file.lstat(to) ~= nil
    local cok, cerr = M.copy(from, to)
    if not cok then
      if not existed then delete_path(to, true) end
      return nil, cerr
    end
    local dok, derr = delete_path(from, true)
    if not dok then return nil, derr end
    update_buffer_paths(from, to)
    return true
  end
  return nil, from .. " -> " .. to .. ": " .. tostring(err)
end

function M.copy(from, to)
  from = strip_slashes(from)
  to = strip_slashes(to)
  local st, err = core.file.lstat(from)
  if not st then return fail(from, err) end
  if st.type == "dir" then
    if is_under(absolute(to), absolute(from)) or inside(to, from) then
      return nil, to .. ": cannot copy a directory into itself"
    end
    return copy_dir(from, to, st.mode)
  end
  if st.type == "symlink" then
    local target, rerr = core.file.readlink(from)
    if not target then return fail(from, rerr) end
    local ok, serr = core.file.symlink(target, to)
    if not ok then return fail(to, serr) end
    return true
  end
  if st.type == "file" then
    local ok, cerr = core.file.copy(from, to)
    if not ok then return fail(from .. " -> " .. to, cerr) end
    return true
  end
  return fail(from, "unsupported file type")
end

function M.delete(path, opts)
  path = strip_slashes(path)
  return delete_path(path, opts and opts.recursive)
end

function M.mkdir_p(path)
  if path == "" then return fail(path, "invalid") end
  local ok, err = core.file.mkdir(path)
  if ok then return true end
  if err == "exists" then
    local st = core.file.stat(path)
    if st and st.is_dir then return true end
    return fail(path, "exists")
  end
  if err == "not_found" then
    local parent = parent_of(path)
    if parent then
      local pok, perr = M.mkdir_p(parent)
      if not pok then return nil, perr end
      ok, err = core.file.mkdir(path)
      if ok then return true end
      if err == "exists" then
        local st = core.file.stat(path)
        if st and st.is_dir then return true end
      end
      return fail(path, err)
    end
  end
  return fail(path, err)
end

function M.symlink(target, link)
  link = strip_slashes(link)
  local ok, err = core.file.symlink(target, link)
  if not ok then return fail(link, err) end
  return true
end

-- Applies a symbolic spec (u/g/o/a, +-=, rwxX) to mode; returns nil on a bad spec.
local function apply_symbolic(spec, mode, is_dir)
  local U, G, O = 0x1c0, 0x38, 0x7       -- 0700, 0070, 0007
  local R, W, X = 0x124, 0x92, 0x49      -- 0444, 0222, 0111
  local result = mode
  local pos = 1
  while true do
    local comma = spec:find(",", pos, true)
    local clause = spec:sub(pos, (comma or #spec + 1) - 1)
    if clause == "" then return nil end
    local who, op, perms = clause:match("^([ugoa]*)([+=-])([rwxX]*)$")
    if not who then return nil end
    local wm
    if who == "" or who:find("a", 1, true) then
      wm = 0x1ff
    else
      wm = 0
      if who:find("u", 1, true) then wm = bit.bor(wm, U) end
      if who:find("g", 1, true) then wm = bit.bor(wm, G) end
      if who:find("o", 1, true) then wm = bit.bor(wm, O) end
    end
    local has_x = is_dir or bit.band(result, X) ~= 0
    local pm = 0
    for ch in perms:gmatch(".") do
      if ch == "r" then pm = bit.bor(pm, R)
      elseif ch == "w" then pm = bit.bor(pm, W)
      elseif ch == "x" then pm = bit.bor(pm, X)
      elseif ch == "X" then if has_x then pm = bit.bor(pm, X) end
      else return nil end
    end
    pm = bit.band(pm, wm)
    if op == "+" then
      result = bit.bor(result, pm)
    elseif op == "-" then
      result = bit.band(result, bit.bnot(pm))
    else
      result = bit.bor(bit.band(result, bit.bnot(wm)), pm)
    end
    if not comma then break end
    pos = comma + 1
  end
  return result
end

function M.chmod(path, spec)
  path = strip_slashes(path)
  local mode
  if type(spec) == "number" then
    if spec < 0 or spec > 4095 or spec ~= math.floor(spec) then
      return fail(path, "invalid mode")
    end
    mode = spec
  elseif type(spec) == "string" then
    if spec:match("^[0-7]+$") then
      mode = tonumber(spec, 8)
      if not mode or mode > 4095 then return fail(path, "invalid mode") end
    else
      local st, err = core.file.stat(path)
      if not st then return fail(path, err) end
      mode = apply_symbolic(spec, st.mode, st.is_dir)
      if not mode then return fail(path, "invalid mode") end
    end
  else
    return fail(path, "invalid mode")
  end
  local ok, err = core.file.chmod(path, mode)
  if not ok then return fail(path, err) end
  return true
end

function M.touch(path)
  path = strip_slashes(path)
  local ok, err = core.file.touch(path)
  if not ok then return fail(path, err) end
  return true
end

function M.exists(path)
  path = strip_slashes(path)
  local st = core.file.lstat(path)
  return st ~= nil
end

return M
