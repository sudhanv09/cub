-- projectile sessions across real cub processes: create, autosave, restart, restore, the one
-- owner lock, unsaved files, odd names, missing files and folders, and the old data import.
local H = dofile("test/lua/helpers.lua")
local core = require "core"

local T = cub.buffer.normalize_path("build/test_projectile_session_tmp")
local exe = core.file.readlink("/proc/self/exe")
os.execute("rm -rf " .. T .. " && mkdir -p " .. T)

local function sh(cmd) assert(os.execute(cmd) == 0, cmd) end

local function write(path, text)
  local f = assert(io.open(path, "wb"))
  f:write(text)
  f:close()
end

local function read(path)
  local f = io.open(path, "rb")
  if not f then return nil end
  local s = f:read("*a")
  f:close()
  return s
end

-- A project folder with files of a few lines each.
local function project(name, ...)
  local root = T .. "/" .. name
  sh("mkdir -p '" .. root .. "/.git'")
  for _, f in ipairs({ ... }) do
    write(root .. "/" .. f, "first line of " .. f .. "\nsecond line\nthird line\n")
  end
  return root
end

local PRELUDE = [==[
local H = dofile("test/lua/helpers.lua")
local core = require "core"
local state = require "state"
local tabs = require "tabs"
local files = require "cmd.files"
local dired = require "cmd.dired"
local T, ROOT, OPTS = %q, %q, %s
cub.use("projectile", OPTS)
local Session, Bookmarks = require "projectile.session", require "projectile.bookmarks"

local function run(cmd) cub.commands.run("projectile_" .. cmd) end
local function answer(text) H.type(text) H.keys("enter") end
local function new(name) run("new_session") answer(name) end
local function open(name) run("open_session") answer(name) end
local function quit() H.keys("C-x C-c") end
local function echo() return tostring(H.echo()) end
local function visit(path) return assert(files.visit(path)) end
local function buffer(path) return cub.buffer.find_by_path(path) end

local function what(b)
  if b.dired then return "dired:" .. b.dired.dir end
  if b.vcs then return "status:" .. b.vcs.repo.root end
  if b.vcs_history then return "history:" .. b.vcs_history.repo.root end
  return b.path
end

-- What is open: the buffers sessions keep in list order (with the position of hidden ones)
-- and every tab's tree.
local function describe()
  local out, shown = {}, {}
  local function tree(n)
    if n.dir then return "(" .. n.dir .. " " .. tree(n.a) .. " " .. tree(n.b) .. ")" end
    shown[n.buf] = true
    return (what(n.buf) or n.buf.name) .. "@" .. n.point .. (n.selected and "!" or "")
  end
  for i, t in ipairs(tabs.snapshots()) do
    out[i] = "tab " .. tostring(t.name) .. " " .. tree(t.tree)
  end
  out[#out + 1] = "active " .. tabs.index()
  for _, b in ipairs(cub.buffer.list()) do
    local w = what(b)
    if w then out[#out + 1] = w .. ((b.path and not shown[b]) and ("@" .. b.saved_point) or "") end
  end
  return table.concat(out, "\n")
end
]==]

local serial = 0
local function script(state, body, opts)
  serial = serial + 1
  local path = T .. "/child" .. serial .. ".lua"
  write(path, PRELUDE:format(T, state, opts or "{}") .. body .. '\nprint("CHILD OK")\nio.stdout:flush()\n')
  return "CUB_STATE_DIR='" .. state .. "' timeout 60 '" .. exe .. "' --batch '" .. path .. "' 2>&1", path
end

-- Runs `body` in a cub of its own over the state directory `state`.
local function cub_run(state, body, opts)
  local p = assert(io.popen((script(state, body, opts))))
  local out = p:read("*a")
  p:close()
  return out
end

local function ok_run(state, body, opts)
  local out = cub_run(state, body, opts)
  if not out:find("CHILD OK", 1, true) then error("child failed:\n" .. out, 2) end
  return out
end

-- Code by which a child ends itself without any chance to clean up.
local KILL = [==[
print("CHILD OK")
io.stdout:flush()
os.execute("kill -9 $PPID")
]==]

local function session_files(state)
  local out = {}
  for _, f in ipairs(core.file.list(state) or {}) do
    if f:match("^session%-[%w_%-]*$") or f:match("^session%-[%w_%-]*%.%x+$") then out[#out + 1] = f end
  end
  table.sort(out)
  return out
end

---------------------------------------------------------------------------
-- No session: nothing about buffers, layout or bookmarks is written.
---------------------------------------------------------------------------
do
  local state = T .. "/state-none"
  local root = project("none", "a.txt", "b.txt")
  ok_run(state, ([==[
    visit(%q)
    cub.window.split("right")
    visit(%q)
    tabs.new()
    run("bookmark_add")
    H.eq(#Bookmarks.list(%q), 1, "bookmarks work without a session")
    run("save_session")
    H.ok(echo():find("projectile_new_session", 1, true), "save says how to make one: " .. echo())
    state.save_all()
    quit()
  ]==]):format(root .. "/a.txt", root .. "/b.txt", root))
  H.eq(#session_files(state), 0, "no session files")
  H.eq(read(state .. "/projectile_sessions"), nil, "no old session table")
  H.eq(read(state .. "/projectile_bookmarks"), nil, "bookmarks not saved")
end

---------------------------------------------------------------------------
-- Create, quit, restart, restore: background buffers, tabs and splits, Dired, Git views,
-- positions, bookmarks.
---------------------------------------------------------------------------
do
  local state = T .. "/state-main"
  local root = project("main", "a.txt", "b.txt", "c.txt", "hidden.txt")
  sh("rmdir '" .. root .. "/.git' && git -C '" .. root .. "' init -q"
    .. " && git -C '" .. root .. "' add a.txt"
    .. " && git -C '" .. root .. "' -c user.name=t -c user.email=t@t commit -qm one")
  local expect = T .. "/expect"
  ok_run(state, ([==[
    local root, expect = %q, %q
    -- Buffers opened before the session exists become part of it.
    visit(root .. "/hidden.txt")
    cub.view.current():set_point(7)
    visit(root .. "/a.txt")
    cub.view.current():set_point(12)
    run("bookmark_add")
    new("work")
    H.eq(Session.current(), "work", echo())
    H.eq(#Bookmarks.list(root), 1, "the new session took the bookmarks over")

    cub.commands.run("vcs_status")
    cub.commands.run("vcs_history")
    cub.window.delete_others()
    cub.view.current():set_buffer(buffer(root .. "/a.txt"))
    local w = cub.window.split("right")
    cub.window.set_buffer(w, assert(dired.open_dir(root)) and cub.buffer.current())
    cub.window.select(w)
    visit(root .. "/b.txt")
    cub.view.current():set_point(3)
    cub.window.split("below")
    assert(dired.open_dir(root))
    tabs.new()
    cub.window.delete_others()
    visit(root .. "/c.txt")
    cub.view.current():set_point(20)
    tabs.rename("second")
    tabs.select(1)
    cub.buffer.set_current(cub.view.current().buf)

    -- Capturing shows nothing: no tab switch, no window change, no buffer hooks.
    local fired = 0
    for _, hook in ipairs({ "view_buffer_changed", "buffer_opened", "window_buffer_hidden" }) do
      cub.hook(hook, function() fired = fired + 1 end)
    end
    local win, index = cub.window.current(), tabs.index()
    state.save_all()
    H.eq(fired, 0, "capture fired hooks")
    H.eq(tabs.index(), index, "capture switched tabs")
    H.eq(cub.window.current(), win, "capture changed the window")

    local f = assert(io.open(expect, "wb"))
    f:write(describe())
    f:close()
    quit()
  ]==]):format(root, expect))

  ok_run(state, ([==[
    local root, expect = %q, %q
    open("work")
    H.eq(Session.current(), "work", echo())
    local f = assert(io.open(expect, "rb"))
    local want = f:read("*a")
    f:close()
    H.eq(describe(), want, "restored workspace")
    local marks = Bookmarks.list(root)
    H.eq(#marks, 1, "bookmark restored")
    H.eq(marks[1].pos, 12, "bookmark position")
    H.ok(want:find("status:" .. root, 1, true) and want:find("history:" .. root, 1, true), "views were there")
  ]==]):format(root, expect))
end

---------------------------------------------------------------------------
-- Autosave: a killed buffer reaches the disk without any other change, and SIGKILL keeps
-- the last autosave.
---------------------------------------------------------------------------
do
  local state = T .. "/state-auto"
  local root = project("auto", "a.txt", "b.txt")
  local a, b = root .. "/a.txt", root .. "/b.txt"
  ok_run(state, ([==[
    local a, b = %q, %q
    new("auto")
    visit(a)
    visit(b)
    state.save_all()
    cub.buffer.kill(buffer(b))
    -- Nothing else happens; a command after the flush interval is all that runs.
    local now = core.sys.now
    core.sys.now = function() return now() + 200000 end
    cub.commands.run("forward_char")
  ]==] .. KILL):format(a, b))
  ok_run(state, ([==[
    open("auto")
    H.eq(Session.current(), "auto", echo())
    H.ok(buffer(%q), "a restored")
    H.ok(not buffer(%q), "killed buffer came back")
  ]==]):format(a, b))

  -- auto_save = false: quitting writes nothing, leaving does.
  ok_run(state, ([==[
    open("auto")
    visit(%q)
    state.save_all()
    quit()
  ]==]):format(b), "{ auto_save = false }")
  ok_run(state, ([==[
    open("auto")
    H.ok(not buffer(%q), "quit saved despite auto_save = false")
    visit(%q)
    run("close_session")
    H.eq(Session.current(), nil, "closed")
    H.ok(not buffer(%q), "its buffers are closed")
    open("auto")
    H.ok(buffer(%q), "leaving saved")
  ]==]):format(b, b, b, b), "{ auto_save = false }")
end

---------------------------------------------------------------------------
-- Unsaved files when leaving: cancel, discard, save; new and open ask too.
---------------------------------------------------------------------------
do
  local state = T .. "/state-unsaved"
  local root = project("unsaved", "a.txt", "loose.txt")
  local a, loose = root .. "/a.txt", root .. "/loose.txt"
  local original = read(a)
  ok_run(state, ([==[
    local a, loose = %q, %q
    local function on_disk()
      local f = assert(io.open(a, "rb"))
      local s = f:read("*a")
      f:close()
      return s
    end
    local original = on_disk()
    new("other")
    run("close_session")
    new("edit")
    local buf = visit(a)
    cub.edit.insert(buf, 0, "changed ")

    for _, cmd in ipairs({ "close_session", "new_session", "open_session" }) do
      run(cmd)
      if cmd == "new_session" then answer("third") end
      if cmd == "open_session" then answer("other") end
      H.ok((H.minibuffer() or ""):find("Unsaved: a.txt", 1, true), cmd .. " asks: " .. tostring(H.minibuffer()))
      H.keys("C-g")
      H.ok(not H.minibuffer(), "prompt closed")
      H.eq(Session.current(), "edit", cmd .. " cancelled")
      H.ok(buf.alive and buf:is_dirty(), "buffer untouched")
      H.eq(on_disk(), original, "file untouched")
    end
    -- The cancelled new session left no trace and no lock.
    new("third")
    H.keys("d")
    H.eq(Session.current(), "third", echo())
    H.ok(not buf.alive, "discarded buffer closed")
    H.eq(on_disk(), original, "discard does not write")
    H.ok(not buffer(a), "the new session starts empty")

    open("edit")
    buf = assert(buffer(a), "file restored")
    cub.edit.insert(buf, 0, "kept ")
    open("other")
    H.keys("s")
    H.eq(Session.current(), "other", echo())
    H.eq(on_disk(), "kept " .. original, "saved on leaving")

    -- Buffers opened without a session stay open and join the one opened next.
    run("close_session")
    local mine = visit(loose)
    cub.edit.insert(mine, 0, "dirty ")
    open("edit")
    H.ok(not H.minibuffer(), "nothing to leave, nothing to ask")
    H.ok(mine.alive and mine:is_dirty(), "loose buffer stays")
    H.ok(buffer(a), "session file open")
    run("close_session")
    H.keys("d")
    H.ok(not mine.alive, "the joined buffer closes with the session")
  ]==]):format(a, loose))
  H.eq(read(a), "kept " .. original, "file on disk")

  -- Typed in another file while saving waits in the clash view: the session stays open.
  write(a, "one\n")
  write(loose, "two\n")
  ok_run(state, ([==[
    local a, loose = %q, %q
    new("clash")
    local first, second = visit(a), visit(loose)
    cub.edit.insert(first, 0, "mine ")
    local f = assert(io.open(a, "wb"))
    f:write("theirs, and longer\n")
    f:close()
    run("close_session")
    H.keys("s")
    H.ok(echo():find("Conflict 1/1", 1, true), echo())
    local clash = cub.buffer.current()
    cub.edit.insert(second, 0, "typed meanwhile ")
    cub.view.current():set_buffer(clash)
    cub.buffer.set_current(clash)
    H.keys("t f")
    H.eq(Session.current(), "clash", "the session stays open")
    H.ok(second.alive and second:text():find("typed meanwhile", 1, true), "the text is kept")
    H.ok(echo():find("changed meanwhile", 1, true), echo())
  ]==]):format(a, loose))

  -- A commit message being written is unsaved text too.
  local repo = T .. "/message"
  sh("mkdir -p '" .. repo .. "' && cd '" .. repo .. "' && git init -q && echo x > f && git add f")
  ok_run(state, ([==[
    local proc = require "proc"
    new("message")
    visit(%q)
    cub.commands.run("vcs_status")
    H.ok(proc.wait(nil, 20000), "status read")
    H.keys("c")
    H.ok(proc.wait(nil, 20000), "summary read")
    local msg = cub.buffer.current()
    H.ok(msg.vcs_commit, "a commit message: " .. msg.name .. " " .. echo())
    cub.edit.insert(msg, 0, "half written")
    run("close_session")
    H.ok((H.minibuffer() or ""):find("Unsaved: " .. msg.name, 1, true), "asks: " .. tostring(H.minibuffer()))
    H.keys("s")
    H.eq(Session.current(), "message", "cannot be saved, so the session stays open")
    H.ok(echo():find("not committed", 1, true), echo())
    H.ok(msg.alive and msg:text():find("half written", 1, true), "the message is kept")
    run("close_session")
    H.keys("d")
    H.eq(Session.current(), nil, "discard closes it")
    H.ok(not msg.alive, "with the message")
  ]==]):format(repo .. "/f"))
end

---------------------------------------------------------------------------
-- One owner.
---------------------------------------------------------------------------
do
  local state = T .. "/state-lock"
  local root = project("lock", "a.txt")
  local a = root .. "/a.txt"
  ok_run(state, ([==[
    new("shared")
    visit(%q)
    state.save_all()
    quit()
  ]==]):format(a))

  -- While one cub has it open, another can neither open, delete nor take its name.
  local second = ([==[
    open("shared")
    print("OPEN", tostring(Session.current()), echo())
    run("delete_session") answer("shared")
    print("DELETE", echo())
    new("shared")
    print("NEW", tostring(Session.current()), echo())
  ]==])
  local _, second_path = script(state, second)
  local out = ok_run(state, ([==[
    open("shared")
    H.eq(Session.current(), "shared", echo())
    local exe = core.file.readlink("/proc/self/exe")
    local p = assert(io.popen("timeout 60 '" .. exe .. "' --batch %s 2>&1"))
    io.write(p:read("*a"))
    p:close()
    H.ok(state.read("session-shared").name == "shared", "still there")
  ]==]):format(second_path))
  local refused = "Session shared is open in another cub"
  H.ok(out:find("OPEN\tnil\t" .. refused, 1, true), "open refused: " .. out)
  H.ok(out:find("DELETE\t" .. refused, 1, true), "delete refused: " .. out)
  H.ok(out:find("NEW\tnil\t" .. refused, 1, true), "new refused: " .. out)

  -- A child process that outlives a SIGKILLed cub does not keep the lock.
  local pidfile = T .. "/sleeper"
  ok_run(state, ([==[
    open("shared")
    H.eq(Session.current(), "shared", echo())
    os.execute("sleep 40 >/dev/null 2>&1 & echo $! > %s")
  ]==] .. KILL):format(pidfile))
  local pid = assert(read(pidfile)):match("%d+")
  ok_run(state, [==[
    open("shared")
    H.eq(Session.current(), "shared", "openable at once after SIGKILL: " .. echo())
  ]==])
  H.eq(os.execute("kill " .. pid), 0, "the sleeper was still running")

  -- Cubs opening it at the same moment: one wins.
  local N = 4
  local cmds = {}
  for i = 1, N do
    local cmd = script(state, ([==[
      local i, n = %d, %d
      open("shared")
      print("GOT", Session.current() == "shared", echo())
      io.stdout:flush()
      io.open(T .. "/tried" .. i, "wb"):close()
      -- Stay alive until every cub has tried.
      for _ = 1, 400 do
        local all = true
        for j = 1, n do all = all and core.file.stat(T .. "/tried" .. j) ~= nil end
        if all then break end
        os.execute("sleep 0.05")
      end
    ]==]):format(i, N))
    cmds[#cmds + 1] = "(" .. cmd .. " > " .. T .. "/race" .. i .. ") &"
  end
  sh(table.concat(cmds, " ") .. " wait")
  local won, refused_count = 0, 0
  for i = 1, N do
    local r = read(T .. "/race" .. i)
    H.ok(r:find("CHILD OK", 1, true), r)
    if r:find("GOT\ttrue", 1, true) then won = won + 1 end
    if r:find(refused, 1, true) then refused_count = refused_count + 1 end
  end
  H.eq(won, 1, "one winner")
  H.eq(refused_count, N - 1, "the others are told")

  -- restore_on_start: the most recent session, or a notice when another cub has it.
  local start = [==[
    require("timer").fire(core.sys.now() + 10)
    print("START", tostring(Session.current()), echo())
  ]==]
  out = ok_run(state, start, "{ restore_on_start = true }")
  H.ok(out:find("START\tshared", 1, true), "restored on start: " .. out)
  local _, start_path = script(state, start, "{ restore_on_start = true }")
  out = ok_run(state, ([==[
    open("shared")
    local exe = core.file.readlink("/proc/self/exe")
    local p = assert(io.popen("timeout 60 '" .. exe .. "' --batch %s 2>&1"))
    io.write(p:read("*a"))
    p:close()
  ]==]):format(start_path))
  H.ok(out:find("START\tnil\t" .. refused, 1, true), "locked at start: " .. out)

  -- Deleting a session that nobody has open.
  ok_run(state, [==[
    run("delete_session") answer("shared")
    H.keys("n")
    H.ok(state.read("session-shared").name == "shared", "declined")
    run("delete_session") answer("shared")
    H.keys("y")
  ]==])
  H.eq(#session_files(state), 0, "deleted")
end

---------------------------------------------------------------------------
-- Names
---------------------------------------------------------------------------
do
  local state = T .. "/state-names/state"
  local names = { "a/b", "../x", "with some spaces", "Ünï 日本語", ("very long "):rep(40) .. "one",
    ("very long "):rep(40) .. "two" }
  local list = {}
  for i, n in ipairs(names) do list[i] = string.format("%q", n) end
  local literal = "{ " .. table.concat(list, ", ") .. " }"
  local root = project("names", "1", "2", "3", "4", "5", "6")
  ok_run(state, ([==[
    local names, root = %s, %q
    new("")
    H.eq(Session.current(), nil, "empty name refused")
    H.ok(echo():find("empty", 1, true), echo())
    for i, name in ipairs(names) do
      new(name)
      H.eq(Session.current(), name, echo())
      visit(root .. "/" .. i)
    end
    run("close_session")
    new(names[1])
    H.eq(Session.current(), nil, "existing name refused")
    H.ok(echo():find("already exists", 1, true), echo())
  ]==]):format(literal, root))
  H.eq(#session_files(state), #names, "one file each")
  H.eq(#(core.file.list(T .. "/state-names") or {}), 1, "nothing written outside the state directory")
  ok_run(state, ([==[
    local names, root = %s, %q
    for i, name in ipairs(names) do
      open(name)
      H.eq(Session.current(), name, echo())
      H.ok(buffer(root .. "/" .. i), "content of " .. name)
    end
  ]==]):format(literal, root))
end

---------------------------------------------------------------------------
-- A missing file is dropped; what is on a missing folder is kept.
---------------------------------------------------------------------------
do
  local state = T .. "/state-missing"
  local here = project("here", "keep.txt", "gone.txt")
  local drive = project("drive", "far.txt")
  ok_run(state, ([==[
    new("m")
    visit(%q)
    visit(%q)
    visit(%q)
    cub.window.split("right")
    visit(%q)
    quit()
  ]==]):format(here .. "/gone.txt", drive .. "/far.txt", here .. "/keep.txt", drive .. "/far.txt"))
  sh("rm '" .. here .. "/gone.txt' && mv '" .. drive .. "' '" .. T .. "/unplugged'")
  ok_run(state, ([==[
    open("m")
    H.ok(buffer(%q), "kept file restored")
    H.ok(not buffer(%q) and not buffer(%q), "missing ones skipped")
    H.eq(#cub.window.list(), 1, "the split without its file collapsed")
    quit()
  ]==]):format(here .. "/keep.txt", here .. "/gone.txt", drive .. "/far.txt"))
  sh("mv '" .. T .. "/unplugged' '" .. drive .. "'")
  write(here .. "/gone.txt", "back\n")
  ok_run(state, ([==[
    open("m")
    H.ok(buffer(%q), "the unplugged file is back")
    H.ok(not buffer(%q), "the deleted file was dropped")
    quit()
  ]==]):format(drive .. "/far.txt", here .. "/gone.txt"))

  -- Skipped on restore, then opened and killed while the session is open: gone for good.
  sh("mv '" .. drive .. "' '" .. T .. "/unplugged'")
  ok_run(state, ([==[
    open("m")
    H.ok(not buffer(%q), "skipped")
    H.eq(os.execute(%q), 0)
    cub.buffer.kill(visit(%q))
    quit()
  ]==]):format(drive .. "/far.txt", "mv '" .. T .. "/unplugged' '" .. drive .. "'", drive .. "/far.txt"))
  ok_run(state, ([==[
    open("m")
    H.ok(not buffer(%q), "a killed file does not come back")
  ]==]):format(drive .. "/far.txt"))
end

---------------------------------------------------------------------------
-- A damaged session file says so and leaves the others usable.
---------------------------------------------------------------------------
do
  local state = T .. "/state-corrupt"
  ok_run(state, [==[
    new("good")
    new("bad")
    quit()
  ]==])
  write(state .. "/session-bad", "{ not a table")
  local out = ok_run(state, [==[
    run("open_session")
    print("LIST", H.completions())
    H.ok(cub.buffer.get("*Messages*"):text():find("corrupt", 1, true), "the damage is reported")
    answer("good")
    H.eq(Session.current(), "good", echo())
  ]==])
  H.ok(out:find("LIST\tgood\n", 1, true), "only the good one is offered: " .. out)
  H.eq(read(state .. "/session-bad.corrupt"), "{ not a table", "the damaged file is kept")
end

---------------------------------------------------------------------------
-- Opening that is interrupted (C-g) leaves the saved session and its lock alone; bookmarks
-- pinned without a session join the one opened.
---------------------------------------------------------------------------
do
  local state = T .. "/state-interrupt"
  local root = project("interrupt", "a.txt", "b.txt")
  ok_run(state, ([==[
    local root = %q
    new("whole")
    visit(root .. "/a.txt")
    Bookmarks.add(root, visit(root .. "/b.txt"), 0)
    run("close_session")
    local restore = cub.window.restore
    cub.window.restore = function() error("Quit: test", 0) end
    open("whole")
    cub.window.restore = restore
    H.eq(Session.current(), nil, "not open")
    for _, name in ipairs({ "a.txt", "b.txt" }) do
      local buf = buffer(root .. "/" .. name)
      if buf then cub.buffer.kill(buf) end
    end
    state.save_all()
    Bookmarks.add(root, visit(root .. "/a.txt"), 0)
    cub.buffer.kill(buffer(root .. "/a.txt"))
    open("whole")
    H.eq(Session.current(), "whole", "opens afterwards: " .. echo())
    H.ok(buffer(root .. "/a.txt") and buffer(root .. "/b.txt"), "with everything in it")
    H.eq(#Bookmarks.list(root), 2, "its bookmark and the one pinned before")
  ]==]):format(root))
end

---------------------------------------------------------------------------
-- The per-project sessions and bookmarks of earlier versions are imported once.
---------------------------------------------------------------------------
do
  local one = project("old/app", "a.txt", "b.txt")
  local two = project("new/app", "c.txt")
  local marked = project("marked", "d.txt")
  local function old_data(state)
    sh("mkdir -p '" .. state .. "'")
    write(state .. "/projectile_sessions", string.format(
      '{["last_project"]=%q,["sessions"]={'
      .. '[%q]={["active_tab"]=2,["saved_at"]=50,["tabs"]={'
      .. '{["label"]="split",["tree"]={["dir"]="right",["ratio"]=0.5,'
      .. '["a"]={["path"]=%q,["point"]=3},["b"]={["dired_dir"]=%q}}},'
      .. '{["label"]="other",["tree"]={["path"]=%q,["point"]=5,["selected"]=true}}}},'
      .. '[%q]={["active_tab"]=1,["saved_at"]=10,["tabs"]={{["tree"]={["path"]=%q}}}}}}',
      one, one, one .. "/a.txt", one, one .. "/b.txt", two, two .. "/c.txt"))
    write(state .. "/projectile_bookmarks", string.format(
      '{[%q]={{["path"]=%q,["pos"]=2,["line"]=0}}}', marked, marked .. "/d.txt"))
  end

  local state = T .. "/state-import"
  old_data(state)
  -- Cubs starting together import once.
  local cmds = {}
  for i = 1, 3 do
    cmds[i] = "(" .. script(state, "") .. " > " .. T .. "/import" .. i .. ") &"
  end
  sh(table.concat(cmds, " ") .. " wait")
  H.eq(table.concat(session_files(state), " "), "session-app session-app_3c2_3e session-marked",
    "a session per project, names made unique")
  H.eq(read(state .. "/projectile_sessions"), nil, "old sessions moved aside")
  H.ok(read(state .. "/projectile_sessions.imported"), "old sessions kept")
  H.ok(read(state .. "/projectile_bookmarks.imported"), "old bookmarks kept")
  ok_run(state, ([==[
    local one, marked = %q, %q
    run("open_session")
    H.keys("enter") -- the most recent: what was the last project
    H.ok(buffer(one .. "/a.txt") and buffer(one .. "/b.txt"), "last project's files: " .. describe())
    H.eq(tabs.count(), 2, "tabs")
    H.eq(tabs.index(), 2, "active tab")
    H.eq(cub.view.current():point(), 5, "point")
    tabs.select(1)
    H.eq(#cub.window.list(), 2, "split")
    open("marked")
    H.eq(#Bookmarks.list(marked), 1, "bookmarks imported")
  ]==]):format(one, marked))
  H.eq(#session_files(state), 3, "not imported twice")

  -- A failed import keeps the old files.
  local broken = T .. "/state-broken"
  old_data(broken)
  sh("chmod 000 '" .. broken .. "/projectile_bookmarks'")
  ok_run(broken, "")
  sh("chmod 600 '" .. broken .. "/projectile_bookmarks'")
  H.ok(read(broken .. "/projectile_sessions") and read(broken .. "/projectile_bookmarks"), "old files kept")
  H.eq(#session_files(broken), 0, "nothing half imported")
  ok_run(broken, "")
  H.eq(#session_files(broken), 3, "imported on the next start")

  -- A damaged entry does not hold up the others.
  local junk = T .. "/state-junk"
  sh("mkdir -p '" .. junk .. "'")
  write(junk .. "/projectile_sessions", string.format(
    '{["sessions"]={["/x/number"]=5,["/x/tabs"]={["tabs"]="junk"},'
    .. '[%q]={["active_tab"]="no",["tabs"]={7,{["tree"]={["path"]=%q}}}}}}', two, two .. "/c.txt"))
  ok_run(junk, ([==[
    open("app")
    H.eq(Session.current(), "app", echo())
    H.ok(buffer(%q), "the good entry is imported")
  ]==]):format(two .. "/c.txt"))
end

os.execute("rm -rf " .. T)
print("test_projectile_session OK")
