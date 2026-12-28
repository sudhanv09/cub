-- state: named tables stored under $XDG_STATE_HOME/cub/ (or ~/.local/state/cub/),
-- one file each, loaded lazily, merged with the file on disk and written atomically.
--
-- API
--   state.get(name) -> table        the named table; reads its file on first use while enabled
--   state.touch(name)               marks the table changed (written by save_all/periodic/quit)
--   state.save_all()                merges every changed table with disk, then writes each atomically
--   state.is_enabled() -> bool      batch/headless runs are disabled unless CUB_STATE_DIR is set
--   state.dir() -> string|nil       the state directory
--   state.enable(dir?)              enables and resets the cache (tests/feature setup)
--   state.disable()                 disables and resets the cache
--   state.set_dir(dir)              overrides the directory and resets the cache
--   state.reset()                   forgets loaded tables (simulates a new process)
--   state.set_merge(name, fn, saved?)  fn(local, disk) -> merged, mutating local in place;
--                                   fn merges a changed table with the current file on disk;
--                                   saved() runs once the merged table is on disk
--   state.on_save(fn)               registers a capture run at the start of save_all
--   state.read(name) -> table|nil, err   the file as it is now, not cached
--   state.flush(name) -> ok, err    writes one loaded table now
--   state.drop(name)                forgets the loaded table; the next get reads the file
--   state.delete(name)              drops the table and removes its file
--   state.lock(name) -> release | nil, "busy"|message   exclusive lock on NAME.lock that
--                                   the kernel drops when the process ends and that child
--                                   processes do not inherit
--   state.attach()                  installs the quit/periodic flush hook (main.lua)
--
-- Format: a small table literal ( { ... }, [key]=value, strings/numbers/booleans/tables)
-- read by a data-only parser -- files are never executed as Lua code. A corrupt file is
-- renamed to <name>.corrupt with an error message and treated as empty. Writes go to a
-- unique temporary file in the same directory and are renamed over the target, so a crash
-- never leaves a partial table. Before writing a changed table the file on disk is read
-- again and merged, preserving entries written by other running cub processes.
-- The environment variable CUB_STATE_DIR overrides the directory and enables state in
-- headless runs (tests set it to their own temporary directory).
local core = require "core"
local echo = require "echo"
local hooks = require "hooks"
local fileops = require "fileops"

local M = {}

local ffi = core.ffi
ffi.cdef [[
int open(const char* path, int flags, ...);
int flock(int fd, int operation);
int close(int fd);
]]
local LOCK_FLAGS = 0x80042 -- O_RDWR | O_CREAT | O_CLOEXEC
local LOCK_EX_NB = 6
local EWOULDBLOCK = 11

local FLUSH_INTERVAL_MS = 120000 -- changed tables hit the disk at most every two minutes
local MAX_FILE_BYTES = 4 * 1024 * 1024
local FLUSH_TIMER_MS = 120000

local loaded = {}
local dirty = {}
local merges = {}
local saved_hooks = {}
local save_hooks = {}
local override_dir = nil
local attached = false
local last_flush = 0
local temp_counter = 0

local PID = "0"
do
  local f = io.open("/proc/self/stat", "r")
  if f then
    local line = f:read("*l")
    f:close()
    local p = line and line:match("^(%d+)")
    if p then PID = p end
  end
end

local function env_dir()
  local d = os.getenv("CUB_STATE_DIR")
  if d and d ~= "" then return (d:gsub("/+$", "")) end
  return nil
end

local enabled = (not core.sys.headless()) or (env_dir() ~= nil)

local function resolve_dir()
  if override_dir ~= nil then return override_dir end
  local ed = env_dir()
  if ed ~= nil then return ed end
  local xdg = os.getenv("XDG_STATE_HOME")
  if xdg and xdg ~= "" then
    return (xdg:gsub("/+$", "")) .. "/cub"
  end
  local home = os.getenv("HOME")
  if home and home ~= "" then
    return (home:gsub("/+$", "")) .. "/.local/state/cub"
  end
  return nil
end

local function valid_name(name)
  return type(name) == "string" and name ~= "" and name:match("^[%w_.%-]+$") ~= nil
end

local function check_name(name)
  if not valid_name(name) then
    error("state: invalid table name: " .. tostring(name), 3)
  end
end

function M.is_enabled() return enabled end
function M.dir() return resolve_dir() end

---------------------------------------------------------------------------
-- Data encoding (never executed)
---------------------------------------------------------------------------

local function quote(s)
  local out = { '"' }
  for i = 1, #s do
    local b = s:byte(i)
    local c = s:sub(i, i)
    if c == '"' then out[#out + 1] = '\\"'
    elseif c == "\\" then out[#out + 1] = "\\\\"
    elseif b == 10 then out[#out + 1] = "\\n"
    elseif b == 13 then out[#out + 1] = "\\r"
    elseif b == 9 then out[#out + 1] = "\\t"
    elseif b < 32 or b == 127 then out[#out + 1] = string.format("\\%03d", b)
    else out[#out + 1] = c end
  end
  out[#out + 1] = '"'
  return table.concat(out)
end

local function array_len(t)
  local n = 0
  for k in pairs(t) do
    if type(k) ~= "number" or k < 1 or k ~= math.floor(k) then return nil end
    n = n + 1
  end
  if n == 0 then return nil end
  for i = 1, n do
    if t[i] == nil then return nil end
  end
  return n
end

local function encode_value(v, out, seen, depth)
  if depth > 64 then error("table too deep") end
  local t = type(v)
  if t == "string" then
    out[#out + 1] = quote(v)
  elseif t == "boolean" then
    out[#out + 1] = v and "true" or "false"
  elseif t == "number" then
    if v ~= v or v == math.huge or v == -math.huge then
      error("cannot encode non-finite number")
    end
    if v == math.floor(v) and math.abs(v) < 2 ^ 53 then
      out[#out + 1] = string.format("%d", v)
    else
      out[#out + 1] = string.format("%.17g", v)
    end
  elseif t == "table" then
    if seen[v] then error("cyclic table") end
    seen[v] = true
    out[#out + 1] = "{"
    local n = array_len(v)
    if n then
      for i = 1, n do
        if i > 1 then out[#out + 1] = "," end
        encode_value(v[i], out, seen, depth + 1)
      end
    else
      local keys = {}
      for k in pairs(v) do
        local kt = type(k)
        if kt ~= "string" and kt ~= "number" and kt ~= "boolean" then
          error("unsupported key type " .. kt)
        end
        keys[#keys + 1] = k
      end
      table.sort(keys, function(a, b)
        local ta, tb = type(a), type(b)
        if ta ~= tb then return ta < tb end
        if ta == "number" then return a < b end
        return tostring(a) < tostring(b)
      end)
      for i = 1, #keys do
        if i > 1 then out[#out + 1] = "," end
        local k = keys[i]
        out[#out + 1] = "["
        encode_value(k, out, seen, depth + 1)
        out[#out + 1] = "]="
        encode_value(v[k], out, seen, depth + 1)
      end
    end
    out[#out + 1] = "}"
    seen[v] = nil
  else
    error("cannot encode " .. t)
  end
end

local function encode_table(t)
  if type(t) ~= "table" then error("state table must be a table") end
  local out = {}
  encode_value(t, out, {}, 0)
  return table.concat(out)
end

local function parse_data(src)
  local pos = 1
  local len = #src
  local function fail(msg) error({ state_msg = msg or "malformed state data", state_pos = pos }, 0) end
  local function skip()
    while pos <= len do
      local c = src:sub(pos, pos)
      if c == " " or c == "\t" or c == "\n" or c == "\r" then pos = pos + 1 else break end
    end
  end
  local parse_value
  local function parse_string()
    pos = pos + 1
    local out = {}
    while true do
      if pos > len then fail("unterminated string") end
      local c = src:sub(pos, pos)
      if c == '"' then
        pos = pos + 1
        return table.concat(out)
      elseif c == "\\" then
        pos = pos + 1
        if pos > len then fail("bad escape") end
        local e = src:sub(pos, pos)
        if e == "n" then out[#out + 1] = "\n"; pos = pos + 1
        elseif e == "r" then out[#out + 1] = "\r"; pos = pos + 1
        elseif e == "t" then out[#out + 1] = "\t"; pos = pos + 1
        elseif e == "\\" then out[#out + 1] = "\\"; pos = pos + 1
        elseif e == '"' then out[#out + 1] = '"'; pos = pos + 1
        elseif e:match("%d") then
          local d1 = src:sub(pos, pos)
          local d2 = src:sub(pos + 1, pos + 1)
          local d3 = src:sub(pos + 2, pos + 2)
          if not (d2:match("%d") and d3:match("%d")) then fail("bad byte escape") end
          local b = tonumber(d1 .. d2 .. d3, 10)
          if not b or b > 255 then fail("bad byte escape") end
          out[#out + 1] = string.char(b)
          pos = pos + 3
        else
          fail("unknown escape")
        end
      else
        out[#out + 1] = c
        pos = pos + 1
      end
    end
  end
  local function parse_number()
    local start = pos
    local c = src:sub(pos, pos)
    if c == "-" or c == "+" then pos = pos + 1 end
    local digits = false
    while pos <= len and src:sub(pos, pos):match("%d") do
      digits = true
      pos = pos + 1
    end
    if pos <= len and src:sub(pos, pos) == "." then
      pos = pos + 1
      while pos <= len and src:sub(pos, pos):match("%d") do
        digits = true
        pos = pos + 1
      end
    end
    if not digits then fail("bad number") end
    if pos <= len then
      local e = src:sub(pos, pos)
      if e == "e" or e == "E" then
        pos = pos + 1
        local s = src:sub(pos, pos)
        if s == "+" or s == "-" then pos = pos + 1 end
        local ed = false
        while pos <= len and src:sub(pos, pos):match("%d") do
          ed = true
          pos = pos + 1
        end
        if not ed then fail("bad exponent") end
      end
    end
    local num = tonumber(src:sub(start, pos - 1))
    if not num then fail("bad number") end
    return num
  end
  local function parse_table(depth)
    if depth > 64 then fail("table too deep") end
    pos = pos + 1
    local t = {}
    local idx = 0
    skip()
    if pos <= len and src:sub(pos, pos) == "}" then
      pos = pos + 1
      return t
    end
    while true do
      skip()
      if pos > len then fail("unterminated table") end
      local c = src:sub(pos, pos)
      if c == "[" then
        pos = pos + 1
        skip()
        local key = parse_value(depth + 1)
        skip()
        if src:sub(pos, pos) ~= "]" then fail("expected ]") end
        pos = pos + 1
        skip()
        if src:sub(pos, pos) ~= "=" then fail("expected =") end
        pos = pos + 1
        local val = parse_value(depth + 1)
        local kt = type(key)
        if kt ~= "string" and kt ~= "number" and kt ~= "boolean" then fail("bad key") end
        t[key] = val
      else
        idx = idx + 1
        t[idx] = parse_value(depth + 1)
      end
      skip()
      if pos > len then fail("unterminated table") end
      c = src:sub(pos, pos)
      if c == "," then
        pos = pos + 1
        skip()
        if src:sub(pos, pos) == "}" then fail("trailing comma") end
      elseif c == "}" then
        pos = pos + 1
        return t
      else
        fail("expected , or }")
      end
    end
  end
  parse_value = function(depth)
    skip()
    if pos > len then fail("unexpected end") end
    local c = src:sub(pos, pos)
    if c == "{" then return parse_table(depth) end
    if c == '"' then return parse_string() end
    if c == "-" or c == "+" or c:match("%d") then return parse_number() end
    if src:sub(pos, pos + 3) == "true" then
      pos = pos + 4
      return true
    end
    if src:sub(pos, pos + 4) == "false" then
      pos = pos + 5
      return false
    end
    fail("unexpected character")
  end
  local val = parse_value(0)
  skip()
  if pos <= len then fail("trailing data") end
  if type(val) ~= "table" then fail("top-level value is not a table") end
  return val
end

local function parse_file_data(data)
  local ok, res = pcall(parse_data, data)
  if ok then return res end
  if type(res) == "table" and res.state_msg then return nil, res.state_msg end
  return nil, tostring(res)
end

---------------------------------------------------------------------------
-- Files
---------------------------------------------------------------------------

local function choose_corrupt_name(path)
  local dest = path .. ".corrupt"
  local n = 1
  while core.file.lstat(dest) do
    n = n + 1
    dest = path .. ".corrupt." .. n
  end
  return dest
end

local function move_aside(path, reason)
  local dest = choose_corrupt_name(path)
  local ok, err = os.rename(path, dest)
  if ok then
    echo.error("state: corrupt " .. path .. " (" .. reason .. ") moved to " .. dest)
    return true
  end
  echo.error("state: corrupt " .. path .. " (" .. reason .. "); cannot move aside: " .. tostring(err))
  return false
end

-- The table in the file, {} when there is none or it was corrupt (moved aside), or nil and an
-- error when it exists but cannot be read: then it must not be overwritten.
local function read_table(path)
  local st = core.file.stat(path)
  if not st then return {} end
  if st.is_dir then
    move_aside(path, "not a regular file")
    return {}
  end
  local f, err = io.open(path, "rb")
  if not f then return nil, "cannot read " .. path .. ": " .. tostring(err) end
  local size = f:seek("end")
  if not size or size > MAX_FILE_BYTES then
    f:close()
    move_aside(path, "too large")
    return {}
  end
  f:seek("set", 0)
  local data = f:read("*a")
  f:close()
  if not data then
    move_aside(path, "unreadable")
    return {}
  end
  local tbl, perr = parse_file_data(data)
  if not tbl then
    move_aside(path, tostring(perr))
    return {}
  end
  return tbl
end

local function temp_path(path)
  temp_counter = temp_counter + 1
  local addr = tostring({}):match("0x(%x+)") or "0"
  local base = path .. ".tmp." .. PID .. "." .. addr .. "." .. tostring(temp_counter)
  local cand = base
  local n = 1
  while core.file.lstat(cand) do
    n = n + 1
    cand = base .. "." .. n
  end
  return cand
end

local function write_table(path, tbl)
  local ok, encoded = pcall(encode_table, tbl)
  if not ok then return nil, "cannot encode " .. path .. ": " .. tostring(encoded) end
  local dir = resolve_dir()
  if not dir then return nil, "state directory unavailable" end
  local mok, merr = fileops.mkdir_p(dir)
  if not mok then return nil, tostring(merr) end
  local tmp = temp_path(path)
  local f, ferr = io.open(tmp, "wb")
  if not f then return nil, "cannot write " .. tmp .. ": " .. tostring(ferr) end
  local wok, werr = f:write(encoded)
  local cok, cerr = f:close()
  if not wok then
    os.remove(tmp)
    return nil, "cannot write " .. path .. ": " .. tostring(werr)
  end
  if not cok then
    os.remove(tmp)
    return nil, "cannot write " .. path .. ": " .. tostring(cerr)
  end
  core.file.chmod(tmp, 384) -- 0600; best effort
  local rok, rerr = os.rename(tmp, path)
  if not rok then
    os.remove(tmp)
    return nil, "cannot replace " .. path .. ": " .. tostring(rerr)
  end
  return true
end

---------------------------------------------------------------------------
-- Merging
---------------------------------------------------------------------------

local function deep_copy(v)
  if type(v) ~= "table" then return v end
  local out = {}
  for k, val in pairs(v) do out[k] = deep_copy(val) end
  return out
end

local function deep_equal(a, b, depth)
  if a == b then return true end
  if type(a) ~= "table" or type(b) ~= "table" then return false end
  if (depth or 0) > 32 then return false end
  for k, v in pairs(a) do
    if not deep_equal(v, b[k], (depth or 0) + 1) then return false end
  end
  for k in pairs(b) do
    if a[k] == nil then return false end
  end
  return true
end

local function is_sequence(t)
  local n = 0
  for k in pairs(t) do
    if type(k) ~= "number" or k < 1 or k ~= math.floor(k) then return nil end
    n = n + 1
  end
  if n == 0 then return nil end
  for i = 1, n do
    if t[i] == nil then return nil end
  end
  return n
end

-- Merges disk into local: local entries win on a conflict, disk-only keys/entries are
-- kept so changes made by another process are not lost.
local function merge_generic(local_t, disk_t, depth)
  depth = depth or 0
  if depth > 32 then return local_t end
  local ln = is_sequence(local_t)
  local dn = is_sequence(disk_t)
  if ln and dn then
    for i = 1, dn do
      local v = disk_t[i]
      local found = false
      for j = 1, #local_t do
        if deep_equal(local_t[j], v, 0) then found = true; break end
      end
      if not found then local_t[#local_t + 1] = deep_copy(v) end
    end
    return local_t
  end
  if dn and not ln then
    if next(local_t) == nil then
      for i = 1, dn do local_t[i] = deep_copy(disk_t[i]) end
      return local_t
    end
    return local_t
  end
  if ln and not dn then return local_t end
  for k, v in pairs(disk_t) do
    local cur = local_t[k]
    if cur == nil then
      local_t[k] = deep_copy(v)
    elseif type(cur) == "table" and type(v) == "table" then
      merge_generic(cur, v, depth + 1)
    end
  end
  return local_t
end

function M.set_merge(name, fn, saved)
  check_name(name)
  if type(fn) ~= "function" then error("state.set_merge: fn must be a function", 2) end
  merges[name] = fn
  saved_hooks[name] = saved
end

function M.on_save(fn)
  if type(fn) ~= "function" then error("state.on_save: fn must be a function", 2) end
  save_hooks[#save_hooks + 1] = fn
end

---------------------------------------------------------------------------
-- Public state access
---------------------------------------------------------------------------

function M.get(name)
  check_name(name)
  local t = loaded[name]
  if t then return t end
  if not enabled then
    t = {}
    loaded[name] = t
    return t
  end
  local dir = resolve_dir()
  if not dir then
    t = {}
    loaded[name] = t
    return t
  end
  local err
  t, err = read_table(dir .. "/" .. name)
  if not t then
    echo.error("state: " .. err)
    t = {}
  end
  loaded[name] = t
  return t
end

function M.touch(name)
  if not enabled then return end
  check_name(name)
  dirty[name] = true
end

local function flush_name(name, path)
  local local_t = loaded[name]
  if type(local_t) ~= "table" then return nil, "state table " .. name .. " is not a table" end
  local disk_t, rerr = read_table(path)
  if not disk_t then return nil, rerr end
  local merge = merges[name]
  local merged
  if merge then
    merged = merge(local_t, disk_t)
  else
    merged = merge_generic(local_t, disk_t, 0)
  end
  if type(merged) ~= "table" then return nil, "state merge for " .. name .. " returned a non-table" end
  loaded[name] = merged
  return write_table(path, merged)
end

function M.flush(name)
  check_name(name)
  local dir = resolve_dir()
  if not enabled or not dir then return nil, "cannot save " .. name .. ": state is unavailable" end
  local ok, err = flush_name(name, dir .. "/" .. name)
  if ok then
    dirty[name] = nil
    if saved_hooks[name] then saved_hooks[name]() end
  end
  return ok, err
end

function M.read(name)
  check_name(name)
  local dir = resolve_dir()
  if not enabled or not dir then return nil, "state is unavailable" end
  return read_table(dir .. "/" .. name)
end

function M.drop(name)
  loaded[name] = nil
  dirty[name] = nil
end

function M.delete(name)
  check_name(name)
  M.drop(name)
  local dir = resolve_dir()
  if not enabled or not dir then return nil, "state is unavailable" end
  return os.remove(dir .. "/" .. name)
end

function M.lock(name)
  check_name(name)
  local dir = resolve_dir()
  if not enabled or not dir then return nil, "state is unavailable" end
  local mok, merr = fileops.mkdir_p(dir)
  if not mok then return nil, tostring(merr) end
  local path = dir .. "/" .. name .. ".lock"
  local fd = ffi.C.open(path, LOCK_FLAGS, ffi.new("int", 384)) -- 0600
  if fd < 0 then return nil, "cannot open " .. path end
  if ffi.C.flock(fd, LOCK_EX_NB) ~= 0 then
    local errno = ffi.errno()
    ffi.C.close(fd)
    return nil, errno == EWOULDBLOCK and "busy" or "cannot lock " .. path
  end
  -- The file stays: removing it would let a second cub lock a new file of the same name.
  return function() ffi.C.close(fd) end
end

function M.save_all()
  if not enabled then return end
  for i = 1, #save_hooks do
    local ok, err = pcall(save_hooks[i])
    if not ok then echo.error("state: " .. tostring(err)) end
  end
  local names = {}
  for name in pairs(dirty) do names[#names + 1] = name end
  table.sort(names)
  for _, name in ipairs(names) do
    local ok, err = M.flush(name)
    if not ok then echo.error("state: " .. tostring(err)) end
  end
  last_flush = core.sys.now()
end

function M.enable(dir)
  if dir ~= nil then override_dir = dir end
  enabled = true
  M.reset()
end

function M.disable()
  enabled = false
  M.reset()
end

function M.set_dir(dir)
  override_dir = dir
  M.reset()
end

function M.reset()
  loaded = {}
  dirty = {}
end

function M.attach()
  if attached then return end
  attached = true
  last_flush = core.sys.now()
  hooks.add("post_command", function(name)
    if not enabled then return end
    if name == "quit" then
      M.save_all()
      return
    end
    if next(dirty) == nil then return end
    local now = core.sys.now()
    if now - last_flush >= FLUSH_INTERVAL_MS then M.save_all() end
  end)
  if not core.sys.headless() then
    local timer = require "timer"
    local function tick()
      if enabled and next(dirty) ~= nil then M.save_all() end
      timer.after(FLUSH_TIMER_MS, tick)
    end
    timer.after(FLUSH_TIMER_MS, tick)
  end
end

return M
