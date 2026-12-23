-- cmd.file_ops: insert/alternate/rename/delete/copy commands, recent files, save place,
-- persistent minibuffer histories, bounds, and command-line position precedence.
local H = dofile("test/lua/helpers.lua")
jit.off()
local core = require "core"
local buffer = require "buffer"
local view = require "view"
local edit = require "edit"
local commands = require "commands"
local prompt = require "prompt"
local vars = require "vars"
local state = require "state"
local hooks = require "hooks"
local keymap = require "keymap"
local echo = require "echo"

local DIR = "build/fo" -- short enough that full recent-file paths fit the 76-column row
os.execute("rm -rf " .. DIR)
assert(os.execute("mkdir -p " .. DIR) == 0 or true)

local function write_file(path, content)
  local f = assert(io.open(path, "wb"))
  f:write(content)
  f:close()
end

local function read_file(path)
  local f = io.open(path, "rb")
  if not f then return nil end
  local s = f:read("*a")
  f:close()
  return s
end

local function exists(path)
  local f = io.open(path, "rb")
  if f then f:close(); return true end
  return false
end

local function abspath(p)
  if p:sub(1, 1) == "/" then return p end
  local pwd = io.popen("pwd"):read("*l")
  return pwd .. "/" .. p
end

local function prompt_replace(text)
  H.keys("C-a")
  H.keys("C-k")
  H.type(text)
  H.keys("enter")
end

local function open_via_keys(path)
  H.keys("C-x C-f")
  prompt_replace(path)
end

local function make_scratch_current()
  local v = view.current()
  local s = buffer.get("*scratch*") or buffer.get_or_create("*scratch*", { special = true })
  v:set_buffer(s)
  buffer.set_current(s)
  return s
end

-- Key bindings for the new commands.
H.eq(keymap.lookup("C-x i"), "insert_file", "C-x i insert_file")
H.eq(keymap.lookup("C-x C-v"), "find_alternate_file", "C-x C-v find_alternate_file")
H.eq(keymap.lookup("C-x C-r"), "recent_files", "C-x C-r recent_files")
H.eq(keymap.lookup("C-x right"), "next_buffer", "C-x right next_buffer")
H.eq(keymap.lookup("C-x left"), "previous_buffer", "C-x left previous_buffer")

-- insert_file: inserts at point as one undo step; missing file leaves the buffer unchanged.
do
  local src = DIR .. "/insert_src.txt"
  write_file(src, "INSERTED\nline2\n")
  local buf = buffer.new("insert-target")
  view.current():set_buffer(buf)
  buffer.set_current(buf)
  H.set_text("head\ntail\n", 5)
  commands.run("insert_file")
  H.eq(H.minibuffer(), "Insert file: ", "insert prompt")
  H.type(src)
  H.keys("enter")
  H.eq(buf:text(), "head\nINSERTED\nline2\ntail\n", "file text inserted at point")
  H.eq(view.current():point(), 5 + #"INSERTED\nline2\n", "point after inserted text")
  H.keys("C-/")
  H.eq(buf:text(), "head\ntail\n", "insert is one undo step")
  commands.run("insert_file")
  H.type(DIR .. "/no_such_insert.txt")
  H.keys("enter")
  H.ok(echo.last_error and echo.last:find("no_such_insert", 1, true), "missing insert errors")
  H.eq(buf:text(), "head\ntail\n", "buffer unchanged on insert failure")
  buffer.kill(buf)
end

-- find_alternate_file: clean replacement kills the old buffer; modified asks first;
-- failures keep the old buffer.
do
  local f1 = DIR .. "/alt1.txt"
  local f2 = DIR .. "/alt2.txt"
  write_file(f1, "one\n")
  write_file(f2, "two\n")
  make_scratch_current()
  open_via_keys(f1)
  local old = H.buf()
  H.eq(H.text(), "one\n", "alt1 opened")
  H.keys("C-x C-v")
  H.ok(H.minibuffer() and H.minibuffer():find("Find alternate file:", 1, true), "alt prompt")
  prompt_replace(f2)
  H.eq(buffer.normalize_path(H.buf().path), abspath(f2), "alternate file visited")
  H.eq(H.text(), "two\n", "alternate text")
  H.eq(old.alive, false, "old buffer killed")

  -- modified old buffer: n keeps it, y replaces it
  H.type("X")
  H.eq(H.buf():is_dirty(), true, "buffer dirty")
  local cur = H.buf()
  H.keys("C-x C-v")
  prompt_replace(f1)
  H.ok(H.minibuffer() and H.minibuffer():find("modified", 1, true) or
       H.minibuffer() and H.minibuffer():find("Discard", 1, true), "modified confirmation")
  H.type("n")
  H.eq(H.buf(), cur, "n keeps current buffer")
  H.eq(cur.alive, true, "old buffer stays alive")
  H.keys("C-x C-v")
  prompt_replace(f1)
  H.type("y")
  H.eq(buffer.normalize_path(H.buf().path), abspath(f1), "y replaces with alternate")
  H.eq(buffer.get("alt2.txt") == nil, true, "modified old buffer killed")

  -- failed load keeps old current buffer
  local bad = DIR .. "/unreadable.txt"
  write_file(bad, "secret\n")
  H.eq(core.file.chmod(bad, tonumber("000", 8)), true, "chmod unreadable")
  local alive = H.buf()
  H.keys("C-x C-v")
  prompt_replace(bad)
  H.eq(H.buf(), alive, "failed alternate keeps old buffer")
  H.eq(alive.alive, true, "old buffer alive after failure")
  H.ok(echo.last_error and echo.last:find("cannot open", 1, true), "load error echoed")
  H.eq(core.file.chmod(bad, tonumber("644", 8)), true, "restore unreadable")
  buffer.kill(alive)
end

-- rename_file_and_buffer: move, refuse overwrite without asking, overwrite after yes,
-- and leave buffer/disk untouched on failure.
do
  local from = DIR .. "/ren_from.txt"
  local to = DIR .. "/ren_to.txt"
  write_file(from, "content A\n")
  make_scratch_current()
  open_via_keys(from)
  local buf = H.buf()
  commands.run("rename_file_and_buffer")
  H.ok(H.minibuffer():find("Rename file:", 1, true), "rename prompt")
  prompt_replace(to)
  H.eq(exists(from), false, "source removed")
  H.eq(read_file(to), "content A\n", "target has content")
  H.eq(buf.path, abspath(to), "buffer path updated")
  H.eq(buf.name, "ren_to.txt", "buffer name updated")

  -- overwrite: no keeps both, yes replaces target
  local other = DIR .. "/ren_other.txt"
  write_file(other, "content B\n")
  commands.run("rename_file_and_buffer")
  prompt_replace(other)
  H.ok(H.minibuffer() and H.minibuffer():find("overwrite", 1, true), "overwrite confirmation")
  H.type("n")
  H.eq(exists(to), true, "no keeps source file")
  H.eq(read_file(other), "content B\n", "no keeps target content")
  H.eq(buf.path, abspath(to), "no keeps buffer path")
  commands.run("rename_file_and_buffer")
  prompt_replace(other)
  H.type("y")
  H.eq(exists(to), false, "yes removes source")
  H.eq(read_file(other), "content A\n", "yes overwrites target")
  H.eq(buf.path, abspath(other), "buffer points at overwritten target")
  local leftovers = false
  for _, name in ipairs(core.file.list(DIR) or {}) do
    if name:find("overwrite%-backup") or name:find("overwrite.backup") then leftovers = true end
  end
  H.eq(leftovers, false, "overwrite backup removed")

  -- failure: target directory missing; both file and buffer stay unchanged
  local ghost = DIR .. "/no_dir/ghost.txt"
  local before = buf.path
  commands.run("rename_file_and_buffer")
  prompt_replace(ghost)
  H.ok(echo.last_error and echo.last:find("Rename failed", 1, true), "rename failure echoed")
  H.eq(buf.path, before, "buffer path unchanged after failed rename")
  H.eq(exists(other), true, "source still on disk after failed rename")
  buffer.kill(buf)
end

-- delete_file_and_buffer: asks; n cancels, y deletes and kills; failure keeps buffer.
do
  local path = DIR .. "/del_me.txt"
  write_file(path, "bye\n")
  make_scratch_current()
  open_via_keys(path)
  local buf = H.buf()
  commands.run("delete_file_and_buffer")
  H.ok(H.minibuffer() and H.minibuffer():find("del_me.txt and kill its buffer", 1, true), "delete asks")
  H.type("n")
  H.eq(exists(path), true, "n keeps file")
  H.eq(buf.alive, true, "n keeps buffer")
  -- read-only parent makes delete fail
  local rodir = DIR .. "/del_ro"
  os.execute("mkdir -p " .. rodir)
  local rofile = rodir .. "/keep.txt"
  write_file(rofile, "x\n")
  make_scratch_current()
  open_via_keys(rofile)
  local robuf = H.buf()
  H.eq(core.file.chmod(rodir, tonumber("555", 8)), true, "chmod del dir")
  commands.run("delete_file_and_buffer")
  H.type("y")
  H.ok(echo.last_error and echo.last:find("Delete failed", 1, true), "delete failure echoed")
  H.eq(robuf.alive, true, "failed delete keeps buffer")
  H.eq(exists(rofile), true, "failed delete keeps file")
  H.eq(core.file.chmod(rodir, tonumber("755", 8)), true, "restore del dir")
  buffer.kill(robuf)
  make_scratch_current()
  open_via_keys(path)
  buf = H.buf()
  commands.run("delete_file_and_buffer")
  H.type("y")
  H.eq(exists(path), false, "y deletes file")
  H.eq(buf.alive, false, "y kills buffer")
end

-- copy_buffer_path: copies the absolute path; unnamed buffers report an error.
do
  local path = DIR .. "/copy_me.txt"
  write_file(path, "x\n")
  make_scratch_current()
  open_via_keys(path)
  core.sys.clip_set("keep")
  commands.run("copy_buffer_path")
  H.eq(core.sys.clip_get(), abspath(path), "clipboard has absolute buffer path")
  local scratch = make_scratch_current()
  core.sys.clip_set("keep")
  commands.run("copy_buffer_path")
  H.eq(core.sys.clip_get(), "keep", "unnamed buffer leaves clipboard")
  H.ok(echo.last_error, "unnamed copy errors")
  buffer.kill(scratch.alive and scratch or H.buf())
end

-- save_place: recorded at save time, restored on open; bound to 200 files;
-- save_place=false disables; a command-line +LINE wins over the saved place.
do
  local dir = DIR .. "/state_place"
  local file = DIR .. "/place.txt"
  local lines = {}
  for i = 1, 30 do lines[i] = string.format("line %02d", i) end
  write_file(file, table.concat(lines, "\n") .. "\n")
  local fabs = abspath(file)
  vars.set("save_place", true)
  state.enable(dir)
  make_scratch_current()
  open_via_keys(file)
  local buf = H.buf()
  commands.run("goto_line")
  H.type("20")
  H.keys("enter")
  commands.run("recenter")
  local saved_point = view.current():point()
  local saved_scroll = view.current().scroll_line
  H.ok(saved_scroll > 0, "recenter scrolled the view")
  state.save_all()
  local st = state.get("save_place")[fabs]
  H.ok(st and st.point == saved_point, "point stored in save_place")
  H.eq(st.scroll_line, saved_scroll, "scroll stored in save_place")
  buffer.kill(buf)
  make_scratch_current()
  state.reset()
  open_via_keys(file)
  H.eq(view.current():point(), saved_point, "point restored on open")
  H.eq(view.current().scroll_line, saved_scroll, "scroll restored on open")
  H.eq(view.current().follow, st.follow, "follow restored")
  local restored_buf = H.buf()

  -- save_place variable off: neither record nor restore
  vars.set("save_place", false)
  buffer.kill(restored_buf)
  make_scratch_current()
  open_via_keys(file)
  H.eq(view.current():point(), 0, "save_place=false does not restore point")
  state.save_all()
  H.eq(state.get("save_place")[fabs].point, saved_point, "save_place=false does not overwrite")
  vars.set("save_place", true)
  buffer.kill(H.buf())
  make_scratch_current()

  -- bound: 200 entries; a new file evicts the oldest stamp
  state.enable(dir)
  state.reset()
  local places = state.get("save_place")
  for i = 1, 200 do
    places["/tmp/bounded-place-" .. i] = { point = i, scroll_line = 0, scroll_x = 0, follow = true, stamp = i }
  end
  places[fabs] = nil
  state.touch("save_place")
  state.save_all()
  -- Opening a fresh file records it on the next save.
  local newfile = DIR .. "/bound_new.txt"
  write_file(newfile, "new\n")
  open_via_keys(newfile)
  commands.run("buffer_end")
  state.save_all()
  local count = 0
  for _ in pairs(state.get("save_place")) do count = count + 1 end
  H.ok(count <= 200, "save_place bounded to 200 files, got " .. count)
  H.ok(state.get("save_place")[abspath(newfile)] ~= nil, "newest place kept")
  H.eq(state.get("save_place")["/tmp/bounded-place-1"], nil, "oldest place evicted")
  buffer.kill(H.buf())
  make_scratch_current()

  -- command-line +LINE beats the saved place in a fresh process
  state.enable(dir)
  state.reset()
  local child_state = dir
  local s1 = DIR .. "/place_child.lua"
  write_file(s1, [[
local buffer, view = require "buffer", require "view"
local v = view.current()
assert(buffer.current().path == ]] .. string.format("%q", fabs) .. [[, "opened command-line file")
assert(v:point() == ]] .. tostring(saved_point) .. [[, "saved point restored, got " .. tostring(v:point()))
assert(v.scroll_line == ]] .. tostring(saved_scroll) .. [[, "saved scroll restored, got " .. tostring(v.scroll_line))
assert(v.follow == ]] .. tostring(st.follow) .. [[, "saved follow restored")
]])
  H.eq(os.execute("CUB_STATE_DIR='" .. child_state .. "' ./build/cub --batch " .. s1 .. " '" .. fabs .. "'"), 0,
    "child restores save_place")
  local s2 = DIR .. "/place_child_line.lua"
  write_file(s2, [[
local buffer, view = require "buffer", require "view"
local v = view.current()
assert(buffer.current().path == ]] .. string.format("%q", fabs) .. [[, "opened command-line file")
assert(buffer.current():byte_to_line(v:point()) == 9, "command-line +10 wins, line " .. tostring(buffer.current():byte_to_line(v:point()) + 1))
]])
  H.eq(os.execute("CUB_STATE_DIR='" .. child_state .. "' ./build/cub --batch " .. s2 .. " +10 '" .. fabs .. "'"), 0,
    "command-line line overrides saved place")
end

-- recentf: records opened/saved files, persists and is bounded to 100; recent_files
-- prompts with completion and opens the chosen file; recentf=false turns it off.
do
  local dir = DIR .. "/state_recent"
  local r1 = DIR .. "/recent_one.txt"
  local r2 = DIR .. "/recent_two.txt"
  write_file(r1, "one\n")
  write_file(r2, "two\n")
  vars.set("recentf", true)
  state.enable(dir)
  state.reset()
  make_scratch_current()
  open_via_keys(r1)
  open_via_keys(r2)
  local list = state.get("recentf")
  H.eq(list[1], abspath(r2), "newest recent first")
  H.eq(list[2], abspath(r1), "older recent second")
  state.save_all()
  buffer.kill(buffer.get("recent_one.txt"))
  buffer.kill(buffer.get("recent_two.txt"))
  make_scratch_current()

  -- completion lists both recent files; choosing one opens it
  H.keys("C-x C-r")
  H.ok(H.minibuffer() and H.minibuffer():find("Recent files:", 1, true), "recent prompt")
  H.type(abspath(DIR) .. "/recent_")
  H.ok(H.completions() and H.completions():find("recent_one.txt", 1, true), "recent completion lists one")
  H.ok(H.completions() and H.completions():find("recent_two.txt", 1, true), "recent completion lists two")
  H.keys("escape")
  H.keys("C-x C-r")
  H.type(abspath(DIR) .. "/recent_one.txt")
  H.keys("enter")
  H.eq(H.buf().path, abspath(r1), "recent_files opened chosen file")
  buffer.kill(H.buf())

  -- bounded at 100
  state.reset()
  state.enable(dir)
  for i = 1, 105 do
    local b = buffer.new("recent-bound-" .. i, { path = "/tmp/cub-recent-bound-" .. i })
    hooks.run("buffer_opened", b)
    buffer.kill(b)
  end
  local rlist = state.get("recentf")
  H.eq(#rlist, 100, "recentf bounded to 100")
  H.eq(rlist[1], "/tmp/cub-recent-bound-105", "newest bounded entry first")
  state.touch("recentf")
  state.save_all()
  state.reset()
  H.eq(#state.get("recentf"), 100, "bounded list persists")

  -- recentf=false does not record
  vars.set("recentf", false)
  state.reset()
  state.enable(dir)
  local saved = state.get("recentf")
  local n = #saved
  local b = buffer.new("recent-off", { path = "/tmp/cub-recent-off" })
  hooks.run("buffer_opened", b)
  buffer.kill(b)
  H.eq(#state.get("recentf"), n, "recentf=false records nothing")
  vars.set("recentf", true)
  make_scratch_current()
end

-- Minibuffer histories: per label, persisted across processes, bounded to 100 per label,
-- Eval is not kept, and minibuffer_history=false turns persistence off.
do
  local dir = DIR .. "/state_hist"
  state.enable(dir)
  state.reset()
  vars.set("minibuffer_history", true)
  local function ask(label, text)
    local result
    commands.run(function() result = prompt.read(label) end)
    if text then H.type(text) end
    H.keys("enter")
    return result
  end
  H.eq(ask("PersistHist", "alpha"), "alpha", "first history prompt")
  H.eq(ask("PersistHist", "beta"), "beta", "second history prompt")
  state.save_all()
  local hist = state.get("history")["PersistHist"]
  H.ok(hist and #hist == 2 and hist[1] == "alpha" and hist[2] == "beta", "history per label stored")

  local script = DIR .. "/hist_child.lua"
  write_file(script, [[
local H = dofile("test/lua/helpers.lua")
local commands, prompt = require "commands", require "prompt"
local state = require "state"
local got
commands.run(function() got = prompt.read("PersistHist") end)
H.eq(H.minibuffer(), "PersistHist: ", "child prompt")
H.keys("up")
H.eq(H.minibuffer(), "PersistHist: beta", "history loaded from disk")
H.keys("up")
H.eq(H.minibuffer(), "PersistHist: alpha", "older history entry")
H.keys("down")
H.eq(H.minibuffer(), "PersistHist: beta", "newer history entry")
H.keys("enter")
H.eq(got, "beta", "accepted persisted entry")
commands.run(function() got = prompt.read("PersistHist") end)
H.keys("C-a C-k")
H.type("gamma")
H.keys("enter")
H.eq(got, "gamma", "new history entry")
state.save_all()
]])
  H.eq(os.execute("CUB_STATE_DIR='" .. dir .. "' ./build/cub --batch " .. script), 0,
    "child reads and updates persistent history")
  state.reset()
  local merged = state.get("history")["PersistHist"]
  H.ok(merged and #merged == 3, "merged history has three entries")
  H.eq(merged[3], "gamma", "newest entry last")
  H.eq(merged[2], "beta", "beta in merged history")

  -- Eval prompt content is not persisted
  H.keys("M-:")
  H.type("1 + 1")
  H.keys("enter")
  state.save_all()
  H.eq(state.get("history")["Eval"], nil, "Eval history not kept")

  -- history bound of 100 per label
  local hdata = state.get("history")
  local arr = {}
  for i = 1, 100 do arr[i] = "old" .. i end
  hdata["BoundHist"] = arr
  state.touch("history")
  state.save_all()
  ask("BoundHist", "newest")
  state.save_all()
  local bh = state.get("history")["BoundHist"]
  H.eq(#bh, 100, "history bounded to 100")
  H.eq(bh[100], "newest", "new entry kept at newest end")
  H.eq(bh[1], "old2", "oldest entry evicted")

  -- variable turns persistent histories off
  vars.set("minibuffer_history", false)
  ask("NoPersistHist", "secret")
  state.save_all()
  H.eq(state.get("history")["NoPersistHist"], nil, "minibuffer_history=false keeps nothing")
  vars.set("minibuffer_history", true)
  make_scratch_current()
end

os.execute("rm -rf " .. DIR)
