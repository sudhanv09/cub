-- buffer: Lua buffer objects wrapping a core text buffer id, with MRU registry,
-- Emacs naming/uniquify disambiguation, and special/read-only flags.
--
-- API
--   buffer.new(name?, opts?) -> buf
--     opts = { read_only = bool, special = bool, path = string, hidden = bool }
--             hidden: not added to the registry and never made current; the caller
--             owns it and calls buffer.kill (previewing an unopened file)
--     fields: id, name, path, mtime_ns, gen, read_only, special,
--             major_mode, minor_modes, locals, saved_point, saved_mark,
--             saved_mark_active, mark_ring, alive
--   buffer.current() -> buf           buffer.set_current(buf)
--   buffer.list() -> buf[]            shallow copy in MRU order (newest first)
--   buffer.get(name) -> buf|nil       exact name match among live buffers
--   buffer.find_by_path(path) -> buf|nil  the buffer visiting the same file: symlinks are
--                                     resolved (a link and its target are one file), hard
--                                     links are different files
--   buffer.large_file(path) -> bytes|nil  size of a file above large_file_warning_bytes
--   buffer.get_or_create(name, opts?) -> buf
--   buffer.kill(buf) -> bool          frees core buffer, runs buffer_killed hook
--   buffer.with_writable(buf, fn)     temporarily allows writes to a read_only buffer
--   Queries (byte offsets, 0-based lines):
--     buf:len() buf:line_count() buf:line_to_byte(line) buf:byte_to_line(pos)
--     buf:line_bounds(line) -> start, finish   (finish excludes '\n')
--     buf:line_text(line) buf:read(start, len) buf:text()
--     buf:char_index(pos) buf:char_to_byte(ci) buf:next_char(pos) buf:prev_char(pos)
--     buf:column(pos, tw) buf:at_column(line, col, tw) buf:cluster_start(pos) buf:cluster_count(s, e)
--     buf:find(needle, from, opts) -> pos|nil  (opts.backward, opts.case_fold)
--   Files:
--     buf:load(path) -> true | nil, err   a CRLF file (every line ends "\r\n") is held with
--                                         "\n" and marked CRLF (core.buf.crlf). Inside a
--                                         command, a large file not yet visited by buf is
--                                         asked about first (err "cancelled")
--     buf:visit_new(path)                 sets the path of a file that does not exist yet
--     buf:save(path?) -> true | nil, err  writes "\r\n" for a CRLF buffer
--     buf:disk_state() -> "same"|"changed"|"deleted", stat?   the file against what was
--                                         last loaded or saved (buf.mtime_ns, buf.disk_size)
--     buf:stamp(st)                       records `st` (core.file.stat) as that state
--     buf:apply_file_properties()         after the text was read from buf.path: buf.binary (a
--                                         NUL in the first 8 KB), read-only for a binary or
--                                         unwritable file, project settings (editorconfig).
--                                         read_only changes only when that verdict does, so a
--                                         manual toggle survives a reload
--     buf:is_dirty() -> bool
-- Mutations never happen here: use the `edit` module.
local core = require "core"
local hooks = require "hooks"
local vars = require "vars"
local cbuf = core.buf

local BINARY_SNIFF = 8192

vars.define("large_file_warning_bytes", {
  default = 50 * 1024 * 1024,
  type = { integer = { min = 0 } },
  doc = "Ask before opening a file larger than this many bytes (0 never asks).",
})

local Buffer = {}
Buffer.__index = Buffer

local M = {}
local buffers = {} -- MRU order: index 1 is most recently current
local current = nil

local function basename(path)
  local stripped = path:gsub("/+$", "")
  if stripped == "" then return "/" end
  return stripped:match("([^/]+)$") or stripped
end

local function dir_parts(path)
  local stripped = path:gsub("/+$", "")
  local dir = stripped:match("^(.*)/[^/]+$") or ""
  local parts = {}
  for p in dir:gmatch("[^/]+") do parts[#parts + 1] = p end
  return parts
end

local function name_taken(name, exclude)
  for _, b in ipairs(buffers) do
    if b ~= exclude and b.name == name then return true end
  end
  return false
end

local function unique_non_file_name(base, exclude)
  if not name_taken(base, exclude) then return base end
  local n = 2
  while name_taken(base .. "<" .. n .. ">", exclude) do n = n + 1 end
  return base .. "<" .. n .. ">"
end

-- Emacs uniquify-style disambiguation for all live buffers that have a path, except those
-- the user renamed (given_name).
local function recompute_file_names()
  local groups = {}
  for _, b in ipairs(buffers) do
    if b.path and not b.given_name then
      local base = basename(b.path)
      local g = groups[base]
      if not g then
        g = {}
        groups[base] = g
      end
      g[#g + 1] = b
    end
  end

  local assigned = {}
  for base, g in pairs(groups) do
    if #g == 1 then
      assigned[g[1]] = base
    else
      local info = {}
      for i, b in ipairs(g) do
        info[i] = { buf = b, parts = dir_parts(b.path), depth = 1 }
      end
      -- Iteratively deepen any colliding suffix group until unique or out of parent dirs.
      while true do
        local buckets = {}
        local changed = false
        for _, entry in ipairs(info) do
          local parts = entry.parts
          local n = #parts
          local d = math.min(entry.depth, n)
          local suffix = ""
          if d > 0 then
            suffix = table.concat(parts, "/", n - d + 1, n)
          end
          entry.suffix = suffix
          local bk = buckets[suffix]
          if not bk then
            bk = {}
            buckets[suffix] = bk
          end
          bk[#bk + 1] = entry
        end
        for _, bk in pairs(buckets) do
          if #bk > 1 then
            for _, entry in ipairs(bk) do
              if entry.depth < #entry.parts then
                entry.depth = entry.depth + 1
                changed = true
              end
            end
          end
        end
        if not changed then break end
      end

      -- Assign resolved names; if identical paths still collide, fall back to <2>, <3>...
      local used = {}
      for _, entry in ipairs(info) do
        local candidate = entry.suffix ~= "" and (base .. "<" .. entry.suffix .. ">") or base
        if not used[candidate] then
          used[candidate] = true
          assigned[entry.buf] = candidate
        else
          local n = 2
          while used[candidate .. "<" .. n .. ">"] do n = n + 1 end
          local final = candidate .. "<" .. n .. ">"
          used[final] = true
          assigned[entry.buf] = final
        end
      end
    end
  end

  for b, name in pairs(assigned) do
    b.name = name
  end
  for b, name in pairs(assigned) do
    b.name = unique_non_file_name(name, b)
  end
end

local function move_to_front(b)
  for i = 1, #buffers do
    if buffers[i] == b then
      if i > 1 then
        table.remove(buffers, i)
        table.insert(buffers, 1, b)
      end
      return
    end
  end
end

function M.new(name, opts)
  opts = opts or {}
  local raw_name = name or "*scratch*"
  local special
  if opts.special ~= nil then
    special = opts.special and true or false
  elseif name == nil or name == "*scratch*" then
    special = true
  else
    special = false
  end
  local b = setmetatable({
    id = cbuf.new(),
    name = raw_name,
    path = opts.path or nil,
    mtime_ns = nil,
    gen = 0,
    read_only = opts.read_only and true or false,
    special = special,
    major_mode = nil,
    minor_modes = {},
    locals = {},
    saved_point = 0,
    saved_mark = 0,
    saved_mark_active = false,
    mark_ring = {},
    alive = true,
  }, Buffer)
  if opts.hidden then
    b.name = raw_name
    return b
  end
  if current == nil then
    current = b
    table.insert(buffers, 1, b)
  else
    buffers[#buffers + 1] = b
  end
  if b.path then
    recompute_file_names()
  else
    b.name = unique_non_file_name(raw_name, b)
  end
  return b
end

function M.current() return current end

function M.set_current(b)
  current = b
  if b and b.alive then move_to_front(b) end
end

function M.list()
  local copy = {}
  for i = 1, #buffers do copy[i] = buffers[i] end
  return copy
end

function M.get(name)
  for _, b in ipairs(buffers) do
    if b.alive and b.name == name then return b end
  end
  return nil
end

local function cwd()
  local p = os.getenv("PWD")
  if p and p ~= "" then return p end
  local f = io.popen("pwd")
  if not f then return "." end
  local s = f:read("*l")
  f:close()
  return s or "."
end

function M.normalize_path(path)
  if path == nil then return nil end
  local p = tostring(path)
  if p == "~" or p:sub(1, 2) == "~/" then
    local home = os.getenv("HOME") or "~"
    p = home .. p:sub(2)
  end
  if p == "" then p = cwd() end
  if p:sub(1, 1) ~= "/" then
    local base = cwd()
    p = base == "/" and ("/" .. p) or (base .. "/" .. p)
  end
  local parts = {}
  for seg in p:gmatch("[^/]+") do
    if seg == ".." then
      if #parts > 0 then parts[#parts] = nil end
    elseif seg ~= "." then
      parts[#parts + 1] = seg
    end
  end
  if #parts == 0 then return "/" end
  return "/" .. table.concat(parts, "/")
end

-- What `path` names on disk, with symlinks resolved.
local function identity(path)
  if path:sub(1, 1) == "~" then path = M.normalize_path(path) end
  return core.file.realpath(path) or M.normalize_path(path)
end

function M.find_by_path(path)
  if not path then return nil end
  for _, b in ipairs(buffers) do
    if b.alive and b.path == path then return b end
  end
  local id = identity(path)
  for _, b in ipairs(buffers) do
    if b.alive and b.path and identity(b.path) == id then return b end
  end
  return nil
end

function M.large_file(path)
  local limit = vars.get("large_file_warning_bytes")
  if limit == 0 then return nil end
  local st = core.file.stat(path)
  if st and not st.is_dir and st.size > limit then return st.size end
  return nil
end

function M.get_or_create(name, opts)
  local existing = M.get(name)
  if existing then return existing end
  return M.new(name, opts)
end

function M.kill(b)
  if not b or not b.alive then return false end
  local was_current = (b == current)
  for i = 1, #buffers do
    if buffers[i] == b then
      table.remove(buffers, i)
      break
    end
  end
  b.alive = false
  cbuf.free(b.id)
  recompute_file_names()
  hooks.run("buffer_killed", b)

  if was_current then
    if #buffers > 0 then
      current = buffers[1]
    else
      current = nil
      M.new()
    end
  end

  local vmod = package.loaded["view"]
  if vmod then
    local v = vmod.current()
    if v and v.buf == b and current then
      v:set_buffer(current)
    end
  end
  return true
end

function M.with_writable(b, fn)
  local prev_ro = b.read_only
  b._writable_depth = (b._writable_depth or 0) + 1
  b.read_only = false
  local ok, r1, r2, r3 = pcall(fn)
  b._writable_depth = b._writable_depth - 1
  if b._writable_depth == 0 then
    b._writable_depth = nil
    b.read_only = prev_ro
  end
  if not ok then error(r1, 0) end
  return r1, r2, r3
end

function Buffer:len() return cbuf.len(self.id) end
function Buffer:line_count() return cbuf.line_count(self.id) end
function Buffer:line_to_byte(l) return cbuf.line_to_byte(self.id, l) end
function Buffer:byte_to_line(p) return cbuf.byte_to_line(self.id, p) end
function Buffer:line_bounds(l) return cbuf.line_bounds(self.id, l) end
function Buffer:line_text(l) return cbuf.line_text(self.id, l) end
function Buffer:read(s, n) return cbuf.read(self.id, s, n) end
function Buffer:text() return cbuf.read(self.id, 0, cbuf.len(self.id)) end
function Buffer:char_index(p) return cbuf.char_index(self.id, p) end
function Buffer:char_to_byte(c) return cbuf.char_to_byte(self.id, c) end
function Buffer:next_char(p) return cbuf.next_char(self.id, p) end
function Buffer:prev_char(p) return cbuf.prev_char(self.id, p) end
function Buffer:column(p, tw) return cbuf.column(self.id, p, tw) end
function Buffer:at_column(line, col, tw) return cbuf.at_column(self.id, line, col, tw) end
function Buffer:cluster_count(s, e) return cbuf.cluster_count(self.id, s, e) end
function Buffer:cluster_start(p) return cbuf.cluster_start(self.id, p) end
function Buffer:find(needle, from, opts) return cbuf.find(self.id, needle, from, opts) end
function Buffer:find_range(needle, lo, hi, opts) return cbuf.find_range(self.id, needle, lo, hi, opts) end

-- Gives the buffer a name of the user's choice, kept until it gets another path.
function Buffer:rename(name)
  self.name = name
  self.given_name = true
end

function Buffer:set_path(path)
  self.path = path
  self.given_name = nil
  if path then self.special = false end
  recompute_file_names()
end

-- Remembers the file as `st` found it. The hash settles what the stat alone cannot: whether
-- a file with the same size and time but another inode or ctime still has this content.
function Buffer:stamp(st)
  self.mtime_ns = st and st.mtime_ns or nil
  self.disk_size = st and st.size or nil
  self.disk_dev, self.disk_ino = st and st.dev, st and st.ino
  self.disk_ctime = st and st.ctime_ns
  self.disk_hash = st and not st.is_dir and core.file.hash(self.path) or nil
  self.disk_reported = nil
end

function Buffer:disk_state()
  local st = core.file.stat(self.path)
  if not st then return self.mtime_ns and "deleted" or "same" end
  if st.mtime_ns ~= self.mtime_ns or st.size ~= self.disk_size then return "changed", st end
  if st.ino == self.disk_ino and st.dev == self.disk_dev and st.ctime_ns == self.disk_ctime then
    return "same", st
  end
  -- chmod, rename, link and the like, or content replaced with its time put back.
  if not self.disk_hash or core.file.hash(self.path) ~= self.disk_hash then return "changed", st end
  self.disk_dev, self.disk_ino, self.disk_ctime = st.dev, st.ino, st.ctime_ns
  return "same", st
end

function Buffer:apply_file_properties()
  local head = cbuf.read(self.id, 0, math.min(cbuf.len(self.id), BINARY_SNIFF))
  self.binary = head:find("\0", 1, true) ~= nil
  local locked = self.binary or not core.file.writable(self.path)
  if locked ~= (self.file_locked or false) then
    self.read_only, self.file_locked = locked, locked
  end
  require("editorconfig").apply(self, self.path, true)
end

-- Prompts only inside a command; elsewhere (startup, timers) the file is loaded.
local function confirm_large(path)
  local size = M.large_file(path)
  if not size or not require("commands").running() then return true end
  return require("prompt").yes_no(string.format("File %s is large (%.1f MB), really open?",
    basename(path), size / 1048576))
end

function Buffer:load(path)
  if path ~= self.path and not confirm_large(path) then return nil, "cancelled" end
  -- Before reading, so that a change made while reading shows up as one.
  local st = core.file.stat(path)
  local ok, err = core.file.load(self.id, path)
  if not ok then return nil, err end
  self:set_path(path)
  self:stamp(st)
  self.base_text, self.disk_clash = nil, nil
  require("edit").reset_markers(self)
  require("undo").reset(self)
  self.gen = (self.gen or 0) + 1
  require("hooks").run("buffer_loaded", self)
  self:apply_file_properties()
  return true
end

function Buffer:visit_new(path)
  self:set_path(path)
  self:stamp(nil)
  self.base_text, self.disk_clash = nil, nil
  self.binary, self.file_locked = false, false
  require("editorconfig").apply(self, path, true)
end

-- What is shown of the text: all of it, or the narrowed part (lua/narrow.lua).
function Buffer:bounds()
  local narrow = package.loaded.narrow
  if narrow and narrow.bounds then return narrow.bounds(self) end
  return 0, self:len()
end

-- The same as first and last line.
function Buffer:line_range()
  local narrow = package.loaded.narrow
  if narrow and narrow.line_bounds then return narrow.line_bounds(self) end
  return 0, self:line_count() - 1
end

function Buffer:save(path)
  path = path or self.path
  if not path then return nil, "no_path" end
  local old = self.path
  -- The new name's settings apply to this save already.
  local settings = path ~= old and require "editorconfig"
  if settings then settings.apply(self, path) end
  require("undo").boundary(self) -- hook edits (trim, final newline) get their own undo step
  local before = core.file.stat(path)
  self.saving = true
  hooks.run("before_save", self)
  self.saving = nil
  -- A hook may wait for a program: what another one wrote meanwhile is not overwritten.
  local now, ok, err = core.file.stat(path), false, "the file changed on disk while saving"
  if (before and before.mtime_ns) == (now and now.mtime_ns)
      and (before and before.size) == (now and now.size)
      and (before and before.ino) == (now and now.ino) then
    ok, err = core.file.write(self.id, path)
  end
  if not ok then
    if settings then settings.apply(self, old) end
    return nil, err
  end
  self:set_path(path)
  self:stamp(core.file.stat(path))
  if path ~= old and self.file_locked and not self.binary and core.file.writable(path) then
    self.read_only, self.file_locked = false, false
  end
  require("undo").mark_saved(self)
  self.base_text = nil
  hooks.run("after_save", self)
  return true
end

function Buffer:is_dirty() return require("undo").is_dirty(self) end

M.Buffer = Buffer
return M
