-- buffer module: queries, load/save round trip, hooks, dirtiness, mtime.
local H = dofile("test/lua/helpers.lua")
local core = require "core"
local buffer = require "buffer"
local edit = require "edit"
local hooks = require "hooks"

local DIR = "build/w2text_tmp"
os.execute("rm -rf " .. DIR)
assert(os.execute("mkdir -p " .. DIR) == 0 or true)

local function write_file(path, content)
  local f = assert(io.open(path, "wb"))
  f:write(content)
  f:close()
end

local function read_file(path)
  local f = assert(io.open(path, "rb"))
  local s = f:read("*a")
  f:close()
  return s
end

local ok, err = pcall(function()
  -- Current buffer management.
  local first = buffer.current()
  H.ok(first ~= nil, "a buffer exists after startup")
  local other = buffer.new("other")
  H.eq(other.name, "other", "name from new")
  H.eq(other.path, nil, "no path yet")
  H.eq(other.mtime_ns, nil, "no mtime yet")
  H.ok(other.id ~= first.id, "distinct core ids")
  H.ok(buffer.current() == first, "new does not change current")
  buffer.set_current(other)
  H.ok(buffer.current() == other, "set_current")
  buffer.set_current(first)
  H.eq(buffer.new().name, "*scratch*<2>", "default name disambiguated")
  local scratch = buffer.new("*scratch*")
  H.ok(scratch.special, "*scratch* is special")
  H.eq(buffer.new("plain").special, false, "named buffer defaults non-special")
  H.ok(buffer.new("ro", { read_only = true }).read_only, "read_only option")

  -- Queries.
  local q = buffer.new("q")
  edit.insert(q, 0, "one\ntwo é\n\nlast")
  H.eq(q:len(), 16, "len")
  H.eq(q:line_count(), 4, "line_count")
  H.eq(q:line_to_byte(1), 4, "line_to_byte")
  H.eq(q:byte_to_line(5), 1, "byte_to_line")
  local s, e = q:line_bounds(1)
  H.eq(s, 4, "line start"); H.eq(e, 10, "line end excludes newline")
  s, e = q:line_bounds(3)
  H.eq(s, 12, "last line start"); H.eq(e, 16, "last line end = len")
  H.eq(q:line_text(1), "two é", "line_text")
  H.eq(q:line_text(2), "", "empty line")
  H.eq(q:read(4, 3), "two", "read")
  H.eq(q:text(), "one\ntwo é\n\nlast", "text")
  H.eq(q:char_index(10), 9, "char_index counts characters")
  H.eq(q:char_to_byte(9), 10, "char_to_byte")
  H.eq(q:next_char(8), 10, "next_char steps over multibyte")
  H.eq(q:prev_char(10), 8, "prev_char steps over multibyte")
  H.eq(q:find("two", 0), 4, "find forward")
  H.eq(q:find("TWO", 0), nil, "find is case sensitive")
  H.eq(q:find("TWO", 0, { case_fold = true }), 4, "find case_fold")
  H.eq(q:find("o", q:len(), { backward = true }), 6, "find backward")
  H.eq(q:find("zzz", 0), nil, "find miss")

  -- Load / save round trip.
  local path = DIR .. "/a.txt"
  write_file(path, "disk é\ncontent\n")
  local b = buffer.new("rt")
  edit.insert(b, 0, "unsaved")
  H.ok(b:is_dirty(), "dirty before load")
  local m = edit.marker(b, 3)
  H.eq(b:load(path), true, "load succeeds")
  H.eq(b:text(), "disk é\ncontent\n", "loaded text")
  H.eq(b.path, path, "path set"); H.eq(b.name, "a.txt", "name = basename")
  H.ok(b.mtime_ns ~= nil, "mtime_ns set after load")
  H.eq(b.mtime_ns, core.file.stat(path).mtime_ns, "mtime_ns matches stat")
  H.ok(not b:is_dirty(), "clean after load")
  H.eq(m.pos, 0, "markers reset by load")
  H.eq(require("undo").undo(b), nil, "load resets undo history")

  edit.insert(b, 0, "new ")
  H.ok(b:is_dirty(), "dirty after edit")
  local log = {}
  local h1 = hooks.add("before_save", function(buf)
    H.ok(buf == b, "before_save buffer")
    log[#log + 1] = "before:" .. tostring(b:is_dirty()) .. ":" .. read_file(path):sub(1, 4)
  end)
  local h2 = hooks.add("after_save", function(buf)
    H.ok(buf == b, "after_save buffer")
    log[#log + 1] = "after:" .. tostring(b:is_dirty()) .. ":" .. read_file(path):sub(1, 4)
  end)
  H.eq(b:save(), true, "save succeeds")
  hooks.remove("before_save", h1); hooks.remove("after_save", h2)
  H.eq(table.concat(log, " "), "before:true:disk after:false:new ", "hooks order and state")
  H.eq(read_file(path), "new disk é\ncontent\n", "file written")
  H.ok(not b:is_dirty(), "clean after save")
  H.eq(b.mtime_ns, core.file.stat(path).mtime_ns, "mtime_ns refreshed by save")

  -- Undo past the save point is dirty; back at it is clean.
  require("undo").undo(b)
  H.ok(b:is_dirty(), "dirty after undoing saved edit")
  require("undo").redo(b)
  H.ok(not b:is_dirty(), "clean after redo to saved state")

  -- Save as: new path and name, old file untouched.
  local path2 = DIR .. "/b.txt"
  H.eq(b:save(path2), true, "save as")
  H.eq(b.path, path2, "path updated"); H.eq(b.name, "b.txt", "name updated to basename")
  H.eq(read_file(path2), "new disk é\ncontent\n", "save-as content")
  H.eq(b.mtime_ns, core.file.stat(path2).mtime_ns, "mtime_ns of new file")

  -- Failed load leaves the buffer untouched.
  local before_text, before_path, before_mtime = b:text(), b.path, b.mtime_ns
  edit.insert(b, 0, "x")
  local r, e1 = b:load(DIR .. "/missing.txt")
  H.eq(r, nil, "missing load fails"); H.eq(e1, "not_found", "error name")
  H.eq(b:text(), "x" .. before_text, "text unchanged by failed load")
  H.eq(b.path, before_path, "path unchanged"); H.eq(b.mtime_ns, before_mtime, "mtime unchanged")
  H.ok(b:is_dirty(), "dirtiness unchanged by failed load")

  -- Failed save: no hooks marking, stays dirty, after_save not run.
  local after_runs = 0
  local h3 = hooks.add("after_save", function() after_runs = after_runs + 1 end)
  local r2, e2 = b:save(DIR .. "/no_such_dir/f.txt")
  hooks.remove("after_save", h3)
  H.eq(r2, nil, "save into missing dir fails")
  H.ok(type(e2) == "string", "error name returned")
  H.eq(after_runs, 0, "after_save skipped on failure")
  H.ok(b:is_dirty(), "still dirty after failed save")
  H.eq(b.path, path2, "path unchanged by failed save")

  -- Saving a buffer without a path.
  local np = buffer.new("np")
  local r3, e3 = np:save()
  H.eq(r3, nil, "save without path fails"); H.eq(e3, "no_path", "no_path error")
end)

os.execute("rm -rf " .. DIR)
if not ok then error(err, 0) end
