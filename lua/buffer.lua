-- buffer: Lua buffer objects wrapping a core text buffer id.
--
-- API
--   buffer.new(name?) -> buf      fields: id, path (nil|string), name (display name), mtime_ns (nil|int64)
--   buffer.current() -> buf       buffer.set_current(buf)
--   Queries (byte offsets, 0-based lines):
--     buf:len() buf:line_count() buf:line_to_byte(line) buf:byte_to_line(pos)
--     buf:line_bounds(line) -> start, finish   (finish excludes '\n')
--     buf:line_text(line) buf:read(start, len) buf:text()
--     buf:char_index(pos) buf:char_to_byte(ci) buf:next_char(pos) buf:prev_char(pos)
--     buf:find(needle, from, opts) -> pos|nil  (opts.backward, opts.case_fold)
--   Files:
--     buf:load(path) -> true | nil, err         replaces the text, resets undo (clean), sets
--                                               path/name/mtime_ns, moves the buffer's markers to 0;
--                                               on failure (e.g. "not_found") the buffer is unchanged
--     buf:save(path?) -> true | nil, err        runs before_save(buf), writes (path defaults to
--                                               buf.path; nil, "no_path" without either), updates
--                                               path/name/mtime_ns, marks saved, runs after_save(buf).
--                                               On failure nothing is marked and after_save is skipped
--     buf:is_dirty() -> bool
-- Mutations never happen here: use the `edit` module.
local core = require "core"
local hooks = require "hooks"
local cbuf = core.buf

local Buffer = {}
Buffer.__index = Buffer

local M = {}
local current = nil

function M.new(name)
  local b = setmetatable({ id = cbuf.new(), path = nil, name = name or "[scratch]" }, Buffer)
  if current == nil then current = b end
  return b
end

function M.current() return current end
function M.set_current(b) current = b end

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
function Buffer:find(needle, from, opts) return cbuf.find(self.id, needle, from, opts) end

local function refresh_mtime(self)
  local st = core.file.stat(self.path)
  self.mtime_ns = st and st.mtime_ns or nil
end

function Buffer:load(path)
  local ok, err = core.file.load(self.id, path)
  if not ok then return nil, err end
  self.path = path
  self.name = path
  refresh_mtime(self)
  require("edit").reset_markers(self)
  require("undo").reset(self)
  self.gen = (self.gen or 0) + 1
  return true
end

function Buffer:save(path)
  path = path or self.path
  if not path then return nil, "no_path" end
  require("undo").boundary(self) -- hook edits (trim, final newline) get their own undo step
  hooks.run("before_save", self)
  local ok, err = core.file.write(self.id, path)
  if not ok then return nil, err end
  self.path = path
  self.name = path
  refresh_mtime(self)
  require("undo").mark_saved(self)
  hooks.run("after_save", self)
  return true
end

function Buffer:is_dirty() return require("undo").is_dirty(self) end

M.Buffer = Buffer
return M
