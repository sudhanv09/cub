-- cmd.wdired: editing Dired file names, plan/conflicts, apply/abort, confirmation, symlinks.
jit.off()
local H = dofile("test/lua/helpers.lua")
local core = require "core"
local buffer = require "buffer"
local dired = require "dired"
local decor = require "decor"
local edit = require "edit"
local faces = require "faces"
local fileops = require "fileops"
local hooks = require "hooks"
local commands = require "commands"
local vars = require "vars"
local window = require "window"
local wdired = require "cmd.wdired"
local modes = require "modes"

-- Leaving wdired returns to dired-mode when cmd/dired.lua defines it, else fundamental-mode.
local function dired_major() return modes.get_major("dired-mode") and "dired-mode" or "fundamental-mode" end

local ROOT = "build/test_wdired_" .. tostring(os.time()) .. "_" .. tostring(math.random(100000, 999999))
local function sh(cmd) assert(os.execute(cmd) == 0, "command failed: " .. cmd) end
sh("mkdir -p '" .. ROOT .. "'")

local function fresh(name)
  local dir = ROOT .. "/" .. name
  sh("mkdir -p '" .. dir .. "'")
  return dired.normalize(dir)
end

local function write(path, content)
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

local function open_dired(dir)
  local buf = assert(dired.open(dir))
  window.set_buffer(window.current(), buf)
  return buf
end

local function enter()
  commands.run("wdired_change_to_wdired_mode")
end

local function finish()
  commands.run("wdired_finish_edit")
end

local function abort()
  commands.run("wdired_abort_changes")
end

local function replace_on_line(buf, line, old, new)
  local text = buf:line_text(line)
  local col = #text - #old + 1
  if col < 1 or text:sub(col, col + #old - 1) ~= old then
    col = text:find(old, 1, true)
  end
  assert(col, "text not found on line " .. line .. ": " .. old)
  local ls = buf:line_to_byte(line)
  local s = ls + col - 1
  edit.replace(buf, s, s + #old, new)
end

local function replace_name(buf, orig, new)
  replace_on_line(buf, assert(dired.line_of(buf, orig)), orig, new)
end

local function span_faces(buf)
  local by_id = {}
  for _, rec in ipairs(faces.list()) do by_id[rec.id] = rec.name end
  local set = {}
  for _, s in ipairs(decor.spans(buf, "wdired")) do
    set[by_id[s.face] or tostring(s.face)] = true
  end
  return set
end

local function has_edited_span(buf)
  return span_faces(buf)["wdired_edited"] == true
end

local function with_confirm(value, fn)
  local prev = vars.get("dired_confirm_renames")
  vars.set("dired_confirm_renames", value)
  local ok, err = pcall(fn)
  vars.set("dired_confirm_renames", prev)
  if not ok then error(err, 0) end
end

local ok, err = pcall(function()
  -- hooks.run_filter: nil keeps, other values replace, false stops
  do
    local seen
    local h1 = hooks.add("wdired_test_filter", function(v)
      seen = v
      return nil
    end)
    local h2 = hooks.add("wdired_test_filter", function(v) return v + 1 end)
    H.eq(hooks.run_filter("wdired_test_filter", 1), 2, "run_filter replaces on non-nil")
    H.eq(seen, 1, "hook saw the value")
    hooks.remove("wdired_test_filter", h1)
    hooks.remove("wdired_test_filter", h2)
    local h3 = hooks.add("wdired_test_filter", function() return false end)
    local ran = false
    local h4 = hooks.add("wdired_test_filter", function() ran = true end)
    H.eq(hooks.run_filter("wdired_test_filter", 5), false, "run_filter false stops")
    H.eq(ran, false, "hook after false not called")
    hooks.remove("wdired_test_filter", h3)
    hooks.remove("wdired_test_filter", h4)
  end

  -- rename one file, confirmation y/n, plan buffer, mode/keymap, edited face
  do
    local dir = fresh("rename")
    write(dir .. "/one.txt", "one")
    local buf = open_dired(dir)
    enter()
    H.eq(buf.major_mode, "wdired-mode", "entered wdired-mode")
    H.eq(buf.read_only, false, "wdired buffer writable")
    H.eq(require("modes").get_major("wdired-mode").label, "Editable Dired", "mode label")

    local line = dired.line_of(buf, "one.txt")
    replace_name(buf, "one.txt", "renamed.txt")
    H.ok(has_edited_span(buf), "wdired_edited span present after edit")

    -- enter is refused
    H.view():set_point(buf:line_to_byte(line))
    H.keys("enter")
    H.eq(H.echo(), "Newlines are not allowed in file names", "newline echo")
    H.eq(buf:line_text(line):find("renamed.txt", 1, true) ~= nil, true, "name intact after enter")

    H.keys("C-c C-c")
    H.eq(H.minibuffer(), "Rename 1 file(s)? (y/n): ", "confirmation prompt")
    H.ok(buffer.get("*Dired Plan*") ~= nil, "plan buffer shown")
    H.ok(H.minibuffer() ~= nil, "prompt active")
    H.type("y")
    H.eq(H.echo(), "Renamed 1 file(s)", "rename echo")
    H.eq(buf.major_mode, dired_major(), "back to the Dired major mode")
    H.eq(buf.read_only, true, "read_only restored")
    H.eq(fileops.exists(dir .. "/one.txt"), false, "old name gone")
    H.eq(read_file(dir .. "/renamed.txt"), "one", "new name content")
    H.eq(buffer.get("*Dired Plan*"), nil, "plan buffer killed")
    H.ok(buf:text():find("renamed.txt", 1, true) ~= nil, "listing refreshed")
    buffer.kill(buf)
  end

  -- typing at name start and end extends the name
  do
    local dir = fresh("edges")
    write(dir .. "/mid.txt", "m")
    local buf = open_dired(dir)
    enter()
    local line = dired.line_of(buf, "mid.txt")
    local text = buf:line_text(line)
    local col = assert(text:find("mid.txt", 1, true))
    local ls = buf:line_to_byte(line)
    local start, finish = ls + col - 1, ls + col - 1 + #"mid.txt"
    H.view():set_point(start)
    H.type("pre-")
    H.eq(buf:line_text(line):find("pre-mid.txt", 1, true) ~= nil, true, "typed at name start")
    -- current name end is finish + #"pre-"
    H.view():set_point(finish + #"pre-")
    H.type("-suf")
    H.ok(buf:line_text(line):find("pre-mid.txt-suf", 1, true) ~= nil, "typed at name end")
    H.ok(has_edited_span(buf), "edited span after typing")
    with_confirm(false, function()
      H.keys("C-c C-c")
    end)
    H.eq(H.echo(), "Renamed 1 file(s)", "edges rename echo")
    H.eq(read_file(dir .. "/pre-mid.txt-suf"), "m", "edges file content")
    buffer.kill(buf)
  end

  -- undo inside wdired only reverts name edits
  do
    local dir = fresh("undo")
    write(dir .. "/u.txt", "u")
    local buf = open_dired(dir)
    enter()
    local line = dired.line_of(buf, "u.txt")
    local text = buf:line_text(line)
    local col = assert(text:find("u.txt", 1, true))
    local ls = buf:line_to_byte(line)
    H.view():set_point(ls + col - 1)
    H.type("X")
    H.ok(buf:line_text(line):find("Xu.txt", 1, true) ~= nil, "typed before name")
    H.ok(has_edited_span(buf), "edited span before undo")
    commands.run("undo")
    H.eq(buf:line_text(line), text, "undo restores name line")
    H.eq(has_edited_span(buf), false, "edited span cleared after undo")
    H.eq(buf:text():find("total 1", 1, true) ~= nil, true, "header unchanged by undo")
    abort()
    buffer.kill(buf)
  end

  -- move into an existing subdirectory via "sub/x"
  do
    local dir = fresh("move")
    write(dir .. "/mov.txt", "mv")
    sh("mkdir -p '" .. dir .. "/sub'")
    local buf = open_dired(dir)
    enter()
    replace_name(buf, "mov.txt", "sub/x")
    with_confirm(false, function() finish() end)
    H.eq(fileops.exists(dir .. "/mov.txt"), false, "moved source gone")
    H.eq(read_file(dir .. "/sub/x"), "mv", "moved target content")
    buffer.kill(buf)
  end

  -- missing parent conflicts
  do
    local dir = fresh("parent")
    write(dir .. "/p.txt", "p")
    local buf = open_dired(dir)
    enter()
    replace_name(buf, "p.txt", "nope/x")
    local plan, conflicts = wdired.plan(buf)
    H.eq(#plan, 0, "no plan with missing parent")
    H.eq(#conflicts, 1, "one parent conflict")
    H.eq(conflicts[1].line, dired.line_of(buf, "p.txt"), "conflict line")
    H.ok(conflicts[1].message:find("Parent", 1, true), "parent message: " .. conflicts[1].message)
    H.view():set_point(0)
    finish()
    H.eq(buf.major_mode, "wdired-mode", "stays in wdired on conflict")
    H.ok(H.echo():find("Parent", 1, true), "echo conflict message")
    H.eq(H.point(), buf:line_to_byte(conflicts[1].line), "point moved to conflict line")
    H.eq(fileops.exists(dir .. "/p.txt"), true, "file untouched")
    abort()
    H.eq(buf:line_text(dired.line_of(buf, "p.txt")):find("p.txt", 1, true) ~= nil, true, "abort restores")
    buffer.kill(buf)
  end

  -- rename whose target parent is itself being renamed conflicts
  do
    local dir = fresh("parent_renamed")
    write(dir .. "/a", "a")
    sh("mkdir -p '" .. dir .. "/sub'")
    local buf = open_dired(dir)
    enter()
    replace_name(buf, "sub", "sub2")
    replace_name(buf, "a", "sub/a")
    local plan, conflicts = wdired.plan(buf)
    H.eq(#plan, 1, "only the dir rename is planned")
    H.eq(#conflicts, 1, "one renamed-parent conflict")
    H.eq(conflicts[1].line, dired.line_of(buf, "a"), "renamed-parent conflict line")
    H.ok(conflicts[1].message:find("parent directory is being renamed", 1, true),
      "renamed-parent message: " .. conflicts[1].message)
    abort()
    buffer.kill(buf)
  end

  -- a target nested under a renamed directory also conflicts (ancestor walk)
  do
    local dir = fresh("ancestor_renamed")
    write(dir .. "/f", "f")
    sh("mkdir -p '" .. dir .. "/d/sub'")
    local buf = open_dired(dir)
    enter()
    replace_name(buf, "d", "d2")
    replace_name(buf, "f", "d/sub/f")
    local plan, conflicts = wdired.plan(buf)
    H.eq(#plan, 1, "only the dir rename is planned in ancestor case")
    H.eq(#conflicts, 1, "one ancestor renamed-parent conflict")
    H.eq(conflicts[1].line, dired.line_of(buf, "f"), "ancestor conflict line")
    H.ok(conflicts[1].message:find("parent directory is being renamed", 1, true),
      "ancestor conflict message: " .. conflicts[1].message)
    abort()
    buffer.kill(buf)
  end

  -- path-equivalent edits are not renames
  do
    local dir = fresh("self_rename")
    write(dir .. "/foo", "foo")
    local buf = open_dired(dir)
    local base = dir:match("([^/]+)$")
    enter()
    replace_name(buf, "foo", "./foo")
    local plan, conflicts = wdired.plan(buf)
    H.eq(#plan, 0, "self rename skipped")
    H.eq(#conflicts, 0, "self rename has no conflicts")
    with_confirm(false, function() finish() end)
    H.eq(H.echo(), "(No changes to be performed)", "self rename no changes echo")
    H.eq(buf.major_mode, dired_major(), "self rename leaves wdired")
    H.eq(read_file(dir .. "/foo"), "foo", "self rename leaves file")
    H.ok(buf:text():find("foo", 1, true) ~= nil, "self rename listing intact")

    enter()
    replace_name(buf, "foo", base .. "/../foo")
    local plan2, conflicts2 = wdired.plan(buf)
    H.eq(#plan2, 0, "dotdot self rename skipped")
    H.eq(#conflicts2, 0, "dotdot self rename has no conflicts")
    abort()
    buffer.kill(buf)
  end

  -- swap a <-> b
  do
    local dir = fresh("swap")
    write(dir .. "/a", "A")
    write(dir .. "/b", "B")
    local buf = open_dired(dir)
    enter()
    replace_name(buf, "a", "b")
    replace_name(buf, "b", "a")
    local plan, conflicts = wdired.plan(buf)
    H.eq(#conflicts, 0, "swap has no conflicts")
    H.eq(#plan, 2, "swap plan has two renames")
    with_confirm(false, function() finish() end)
    H.eq(H.echo(), "Renamed 2 file(s)", "swap echo")
    H.eq(read_file(dir .. "/a"), "B", "swap a gets B")
    H.eq(read_file(dir .. "/b"), "A", "swap b gets A")
    buffer.kill(buf)
  end

  -- chain a -> b, b -> c
  do
    local dir = fresh("chain")
    write(dir .. "/a", "ca")
    write(dir .. "/b", "cb")
    local buf = open_dired(dir)
    enter()
    replace_name(buf, "a", "b")
    replace_name(buf, "b", "c")
    local plan, conflicts = wdired.plan(buf)
    H.eq(#conflicts, 0, "chain has no conflicts")
    H.eq(#plan, 2, "chain plan has two renames")
    with_confirm(false, function() finish() end)
    H.eq(H.echo(), "Renamed 2 file(s)", "chain echo")
    H.eq(fileops.exists(dir .. "/a"), false, "chain a gone")
    H.eq(read_file(dir .. "/b"), "ca", "chain a content at b")
    H.eq(read_file(dir .. "/c"), "cb", "chain b content at c")
    buffer.kill(buf)
  end

  -- duplicate target conflict
  do
    local dir = fresh("dup")
    write(dir .. "/d1", "1")
    write(dir .. "/d2", "2")
    local buf = open_dired(dir)
    enter()
    replace_name(buf, "d1", "same.txt")
    replace_name(buf, "d2", "same.txt")
    local plan, conflicts = wdired.plan(buf)
    H.eq(#conflicts, 1, "one duplicate conflict")
    H.ok(conflicts[1].message:find("Duplicate", 1, true), "duplicate message: " .. conflicts[1].message)
    H.eq(conflicts[1].line, dired.line_of(buf, "d2"), "duplicate conflict line")
    abort()
    buffer.kill(buf)
  end

  -- target exists conflict
  do
    local dir = fresh("exists")
    write(dir .. "/t1", "1")
    write(dir .. "/t2", "2")
    local buf = open_dired(dir)
    enter()
    replace_name(buf, "t1", "t2")
    local plan, conflicts = wdired.plan(buf)
    H.eq(#plan, 0, "no plan for existing target")
    H.eq(#conflicts, 1, "one exists conflict")
    H.eq(conflicts[1].line, dired.line_of(buf, "t1"), "exists conflict line")
    H.ok(conflicts[1].message:find("exists", 1, true), "exists message: " .. conflicts[1].message)
    abort()
    buffer.kill(buf)
  end

  -- empty name conflict
  do
    local dir = fresh("empty")
    write(dir .. "/e.txt", "e")
    local buf = open_dired(dir)
    enter()
    replace_name(buf, "e.txt", "")
    local plan, conflicts = wdired.plan(buf)
    H.eq(#plan, 0, "no plan for empty name")
    H.eq(#conflicts, 1, "one empty conflict")
    H.eq(conflicts[1].line, dired.line_of(buf, "e.txt"), "empty conflict line")
    H.ok(conflicts[1].message:find("Empty", 1, true), "empty message: " .. conflicts[1].message)
    abort()
    buffer.kill(buf)
  end

  -- newline inserted at a name boundary -> structure conflict
  do
    local dir = fresh("newline")
    write(dir .. "/nl.txt", "nl")
    local buf = open_dired(dir)
    enter()
    local line = dired.line_of(buf, "nl.txt")
    local text = buf:line_text(line)
    local col = assert(text:find("nl.txt", 1, true))
    local ls = buf:line_to_byte(line)
    local e = ls + col - 1 + #"nl.txt"
    edit.insert(buf, e, "\n") -- boundary insert is allowed by protection
    local plan, conflicts = wdired.plan(buf)
    H.eq(#plan, 0, "no plan with newline in name")
    H.ok(#conflicts >= 1, "structure conflict")
    H.eq(conflicts[1].line, line, "structure conflict line")
    H.ok(conflicts[1].message:find("tructure", 1, true), "structure message: " .. conflicts[1].message)
    finish()
    H.eq(buf.major_mode, "wdired-mode", "stays in wdired on structure conflict")
    abort()
    H.ok(buf:text():find("nl.txt", 1, true) ~= nil, "abort restores newline case")
    buffer.kill(buf)
  end

  -- typing into columns/header is refused
  do
    local dir = fresh("readonly")
    write(dir .. "/ro.txt", "ro")
    local buf = open_dired(dir)
    enter()
    local before = buf:text()
    local line = dired.line_of(buf, "ro.txt")
    H.view():set_point(buf:line_to_byte(line) + 1)
    require("echo").clear()
    H.type("X")
    H.ok(H.echo():find("Text is read%-only") ~= nil, "columns read-only echo: " .. tostring(H.echo()))
    H.eq(buf:text(), before, "columns unchanged")
    H.view():set_point(buf:line_to_byte(0) + 3)
    require("echo").clear()
    H.type("Y")
    H.ok(H.echo():find("Text is read%-only") ~= nil, "header read-only echo: " .. tostring(H.echo()))
    H.eq(buf:text(), before, "header unchanged")
    abort()
    buffer.kill(buf)
  end

  -- escaped (non-editable) name stays protected
  do
    local dir = fresh("escaped")
    write(dir .. "/bad\nname", "bn")
    local buf = open_dired(dir)
    enter()
    local line = dired.line_of(buf, "bad\nname")
    local text = buf:line_text(line)
    local col = assert(text:find("bad\\nname", 1, true))
    local ls = buf:line_to_byte(line)
    H.view():set_point(ls + col - 1 + 2)
    local before = buf:text()
    require("echo").clear()
    H.type("Z")
    H.ok(H.echo():find("Text is read%-only") ~= nil, "escaped name read-only: " .. tostring(H.echo()))
    H.eq(buf:text(), before, "escaped name unchanged")
    local plan, conflicts = wdired.plan(buf)
    H.eq(#plan, 0, "escaped name cannot be renamed")
    H.eq(#conflicts, 0, "escaped name has no conflicts")
    abort()
    buffer.kill(buf)
  end

  -- symlink retarget
  do
    local dir = fresh("symlink")
    write(dir .. "/old.txt", "old")
    write(dir .. "/new.txt", "new")
    sh("ln -s 'old.txt' '" .. dir .. "/link'")
    local buf = open_dired(dir)
    enter()
    local line = dired.line_of(buf, "link")
    replace_on_line(buf, line, "old.txt", "new.txt")
    local plan, conflicts = wdired.plan(buf)
    H.eq(#conflicts, 0, "retarget no conflicts")
    H.eq(#plan, 1, "retarget plan one op")
    H.eq(plan[1].op, "retarget", "retarget op")
    H.eq(plan[1].from, dir .. "/link", "retarget from")
    H.eq(plan[1].to, "new.txt", "retarget to")
    with_confirm(false, function() finish() end)
    H.eq(H.echo(), "Renamed 1 file(s)", "retarget echo")
    H.eq(core.file.readlink(dir .. "/link"), "new.txt", "link retargeted")
    buffer.kill(buf)
  end

  -- retarget failure after removing the old link restores the old link
  do
    local dir = fresh("retarget_fail")
    write(dir .. "/old.txt", "old")
    sh("ln -s 'old.txt' '" .. dir .. "/link'")
    local buf = open_dired(dir)
    enter()
    local line = dired.line_of(buf, "link")
    replace_on_line(buf, line, "old.txt", string.rep("x", 5000))
    with_confirm(false, function() finish() end)
    H.ok(fileops.exists(dir .. "/link"), "link still exists after failed retarget")
    H.eq(core.file.readlink(dir .. "/link"), "old.txt", "old link restored")
    H.ok(H.echo():find("old link restored", 1, true) ~= nil, "failure echo: " .. tostring(H.echo()))
    buffer.kill(buf)
  end

  -- prompt failure keeps the session, applies nothing, and cleans up the plan window
  do
    local dir = fresh("prompt_error")
    write(dir .. "/pe.txt", "pe")
    local buf = open_dired(dir)
    enter()
    replace_name(buf, "pe.txt", "pe2.txt")
    local prompt = require("prompt")
    local real_yes_no = prompt.yes_no
    prompt.yes_no = function() error("prompt broke") end
    vars.set("dired_confirm_renames", true)
    local pok = pcall(finish)
    prompt.yes_no = real_yes_no
    vars.set("dired_confirm_renames", true)
    H.ok(pok, "finish command survived prompt error")
    H.eq(buf.alive, true, "buffer alive after prompt error")
    H.eq(buf.major_mode, "wdired-mode", "stays in wdired after prompt error")
    H.eq(fileops.exists(dir .. "/pe.txt"), true, "file untouched after prompt error")
    H.eq(fileops.exists(dir .. "/pe2.txt"), false, "no rename after prompt error")
    H.eq(buffer.get("*Dired Plan*"), nil, "plan buffer cleaned after prompt error")
    abort()
    buffer.kill(buf)
  end

  -- abort restores original names and listing
  do
    local dir = fresh("abort")
    write(dir .. "/orig.txt", "o")
    local buf = open_dired(dir)
    enter()
    replace_name(buf, "orig.txt", "changed.txt")
    H.keys("C-c C-k")
    H.eq(H.echo(), "Changes aborted", "abort echo")
    H.eq(buf.major_mode, dired_major(), "abort back to the Dired major mode")
    H.eq(buf.read_only, true, "abort read_only restored")
    H.ok(buf:text():find("orig.txt", 1, true) ~= nil, "abort restores listing")
    H.eq(buf:text():find("changed.txt", 1, true), nil, "abort drops edited name")
    H.eq(fileops.exists(dir .. "/orig.txt"), true, "disk untouched on abort")
    H.eq(fileops.exists(dir .. "/changed.txt"), false, "renamed not created on abort")
    -- C-c escape also aborts
    enter()
    replace_name(buf, "orig.txt", "changed2.txt")
    H.keys("C-c escape")
    H.eq(H.echo(), "Changes aborted", "C-c escape abort echo")
    H.ok(buf:text():find("orig.txt", 1, true) ~= nil, "C-c escape restores listing")
    buffer.kill(buf)
  end

  -- abort when the directory vanished restores the saved listing and echoes the refresh error
  do
    local dir = fresh("abort_gone")
    write(dir .. "/gone.txt", "g")
    local buf = open_dired(dir)
    local original = buf:text()
    enter()
    replace_name(buf, "gone.txt", "changed.txt")
    sh("rm -rf '" .. dir .. "'")
    abort()
    H.eq(buf.alive, true, "buffer alive after vanished-dir abort")
    H.eq(buf.major_mode, dired_major(), "vanished-dir abort returns to dired mode")
    H.eq(buf.read_only, true, "vanished-dir abort restores read_only")
    H.eq(buf:text(), original, "vanished-dir abort restores original listing text")
    H.ok(H.echo() ~= "Changes aborted", "refresh error echoed instead of Changes aborted")
    H.ok(H.echo():find(dir, 1, true) ~= nil, "refresh error names the directory: " .. tostring(H.echo()))
    buffer.kill(buf)
  end

  -- open buffer visiting a renamed file gets its new path
  do
    local dir = fresh("visiting")
    write(dir .. "/buf.txt", "buf")
    local visiting = buffer.new("buf.txt", { path = dir .. "/buf.txt" })
    local buf = open_dired(dir)
    window.set_buffer(window.current(), buf)
    enter()
    replace_name(buf, "buf.txt", "newbuf.txt")
    with_confirm(false, function() finish() end)
    H.eq(visiting.path, dir .. "/newbuf.txt", "visiting buffer path updated")
    buffer.kill(visiting)
    buffer.kill(buf)
  end

  -- dired_before_apply returning false cancels
  do
    local dir = fresh("before")
    write(dir .. "/h.txt", "h")
    local buf = open_dired(dir)
    local seen
    local hook_fn = hooks.add("dired_before_apply", function(plan)
      seen = plan
      return false
    end)
    enter()
    replace_name(buf, "h.txt", "h2.txt")
    finish()
    H.eq(H.minibuffer(), nil, "no prompt when hook cancels")
    H.ok(seen ~= nil and #seen == 1, "before_apply hook saw plan")
    H.eq(buf.major_mode, "wdired-mode", "stays in wdired after cancel")
    H.eq(fileops.exists(dir .. "/h.txt"), true, "file untouched after cancel")
    H.eq(fileops.exists(dir .. "/h2.txt"), false, "no rename after cancel")
    hooks.remove("dired_before_apply", hook_fn)
    abort()
    buffer.kill(buf)
  end

  -- confirmation "n" cancels and stays in wdired
  do
    local dir = fresh("confirm_no")
    write(dir .. "/c.txt", "c")
    local buf = open_dired(dir)
    enter()
    replace_name(buf, "c.txt", "c2.txt")
    vars.set("dired_confirm_renames", true)
    H.keys("C-c C-c")
    H.eq(H.minibuffer(), "Rename 1 file(s)? (y/n): ", "confirmation shown")
    H.type("n")
    H.eq(H.minibuffer(), nil, "prompt closed after n")
    H.eq(buf.major_mode, "wdired-mode", "stays in wdired after n")
    H.eq(fileops.exists(dir .. "/c.txt"), true, "file untouched after n")
    H.eq(fileops.exists(dir .. "/c2.txt"), false, "no rename after n")
    H.eq(buffer.get("*Dired Plan*"), nil, "plan buffer killed after n")
    abort()
    buffer.kill(buf)
  end
end)

os.execute("rm -rf '" .. ROOT .. "'")
if not ok then error(err, 0) end
