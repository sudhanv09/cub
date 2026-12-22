-- Multi-buffer registry, uniquify, read-only, *Messages*, undo.take_touched,
-- view:set_buffer / 3-state mark_active / raw_mark, cmd.buffers, and buffer-aware mark ring.
local H = dofile("test/lua/helpers.lua")
jit.off()

local buffer = require "buffer"
local edit = require "edit"
local undo = require "undo"
local echo = require "echo"
local view = require "view"
local commands = require "commands"
local hooks = require "hooks"
require "cmd.buffers"
require "cmd.nav"

local DIR = "build/slice2_tmp"
os.execute("rm -rf " .. DIR)
assert(os.execute("mkdir -p " .. DIR .. "/a/sub " .. DIR .. "/b/sub") == 0 or true)

local function write_file(path, content)
  local f = assert(io.open(path, "wb"))
  f:write(content)
  f:close()
end

local ok, err = pcall(function()
  -- 1. MRU ordering, get, find_by_path, get_or_create, buffer fields.
  do
    local b1 = buffer.new("mru-one")
    local b2 = buffer.new("mru-two")
    H.eq(b1.gen, 0, "gen starts at 0")
    H.eq(b1.read_only, false, "read_only default false")
    H.eq(b1.special, false, "special default false")
    H.eq(b1.major_mode, nil, "major_mode nil")
    H.eq(type(b1.minor_modes), "table", "minor_modes table")
    H.eq(type(b1.locals), "table", "locals table")
    H.eq(b1.saved_point, 0, "saved_point 0")
    H.eq(b1.saved_mark, 0, "saved_mark 0")
    H.eq(b1.saved_mark_active, false, "saved_mark_active false")
    H.eq(type(b1.mark_ring), "table", "mark_ring table")
    H.eq(b1.alive, true, "alive true")

    local orig_cur = buffer.current()
    buffer.set_current(b1)
    H.ok(buffer.list()[1] == b1, "b1 at MRU front")
    buffer.set_current(b2)
    local lst = buffer.list()
    H.ok(lst[1] == b2 and lst[2] == b1, "MRU order after set_current")
    -- Shallow copy: mutating returned list does not affect registry.
    lst[1] = nil
    H.ok(buffer.list()[1] == b2, "buffer.list returns shallow copy")

    H.ok(buffer.get("mru-one") == b1, "buffer.get exact match")
    H.eq(buffer.get("mru-missing"), nil, "buffer.get miss")
    H.ok(buffer.get_or_create("mru-one") == b1, "get_or_create returns existing")
    local b3 = buffer.get_or_create("mru-three", { special = true })
    H.ok(b3.special, "get_or_create forwards opts")

    buffer.set_current(orig_cur)
    buffer.kill(b1); buffer.kill(b2); buffer.kill(b3)
  end

  -- 2. Non-file disambiguation (<2>, <3>).
  do
    local d1 = buffer.new("dup")
    local d2 = buffer.new("dup")
    local d3 = buffer.new("dup")
    H.eq(d1.name, "dup", "first non-file name")
    H.eq(d2.name, "dup<2>", "second non-file name")
    H.eq(d3.name, "dup<3>", "third non-file name")
    buffer.kill(d1); buffer.kill(d2); buffer.kill(d3)
  end

  -- 3. File basename + Emacs uniquify disambiguation + un-disambiguation on kill.
  do
    local p1 = DIR .. "/a/sub/item.lua"
    local p2 = DIR .. "/b/sub/item.lua"
    local p3 = DIR .. "/a/item.lua"
    write_file(p1, "one")
    write_file(p2, "two")
    write_file(p3, "three")

    local f1 = buffer.new()
    H.eq(f1:load(p1), true, "load p1")
    H.eq(f1.name, "item.lua", "bare basename without collision")
    H.ok(buffer.find_by_path(p1) == f1, "find_by_path")

    local f2 = buffer.new()
    H.eq(f2:load(p2), true, "load p2")
    H.eq(f1.name, "item.lua<a/sub>", "deepened unique suffix f1")
    H.eq(f2.name, "item.lua<b/sub>", "deepened unique suffix f2")

    local f3 = buffer.new()
    H.eq(f3:load(p3), true, "load p3")
    H.eq(f3.name, "item.lua<a>", "unique 1-dir suffix f3")

    buffer.kill(f2)
    H.eq(f1.name, "item.lua<sub>", "f1 simplifies after f2 killed")
    H.eq(f3.name, "item.lua<a>", "f3 stays unique")

    buffer.kill(f3)
    H.eq(f1.name, "item.lua", "f1 simplifies back to bare basename")
    H.eq(f2.alive, false, "killed buffer marked dead")
    H.eq(buffer.find_by_path(p2), nil, "find_by_path skips killed buffer")
    buffer.kill(f1)
  end

  -- 4. buffer.kill switches current & view to next MRU; killing last spawns *scratch*.
  do
    local v = view.current()
    local a = buffer.new("kill-a")
    local b = buffer.new("kill-b")
    v:set_buffer(a); buffer.set_current(a)
    v:set_buffer(b); buffer.set_current(b)
    buffer.kill(b)
    H.ok(buffer.current() == a, "current moved to next MRU")
    H.ok(v.buf == a, "view moved to next MRU")
    buffer.kill(a)
  end

  -- 5. Read-only enforcement & with_writable (including error recovery).
  do
    local ro = buffer.new("ro-test", { read_only = true })
    local ok_ins, err_ins = pcall(edit.insert, ro, 0, "x")
    H.ok(not ok_ins, "insert blocked on read_only")
    H.ok(tostring(err_ins):find("Buffer is read%-only"), "read-only error message")

    edit.insert(ro, 0, "forced", { force = true })
    H.eq(ro:text(), "forced", "opts.force bypasses read_only")

    local ok_del = pcall(edit.delete, ro, 0, 2)
    H.ok(not ok_del, "delete blocked on read_only")

    buffer.with_writable(ro, function()
      edit.insert(ro, ro:len(), "!")
    end)
    H.eq(ro:text(), "forced!", "with_writable permits edits")
    H.eq(ro.read_only, true, "with_writable restores read_only")

    local ok_boom = pcall(buffer.with_writable, ro, function()
      edit.insert(ro, ro:len(), "?")
      error("boom")
    end)
    H.ok(not ok_boom, "with_writable propagates error")
    H.eq(ro.read_only, true, "with_writable restores read_only after error")
    H.eq(ro:text(), "forced!?", "edit inside failed with_writable ran")
    buffer.kill(ro)
  end

  -- 6. *Messages* logging, clear does not log, line cap at 1000.
  do
    local old_msg = buffer.get("*Messages*")
    if old_msg then buffer.kill(old_msg) end
    echo.show("hello world")
    local msg = buffer.get("*Messages*")
    H.ok(msg ~= nil, "*Messages* lazily created")
    H.ok(msg.special and msg.read_only, "*Messages* is special and read_only")
    H.eq(msg:text(), "hello world\n", "message appended")
    echo.error("bad thing")
    H.eq(msg:text(), "hello world\nbad thing\n", "error appended")
    echo.clear()
    H.eq(echo.last, "", "echo cleared")
    H.eq(msg:text(), "hello world\nbad thing\n", "clear does not log")

    for i = 1, 1005 do
      echo.show("msg " .. i)
    end
    H.eq(msg:line_count(), 1001, "capped at 1000 lines (+ trailing empty)")
    H.eq(msg:line_text(0), "msg 6", "oldest lines dropped (2 initial + 1005 = 1007 -> drop 7: 2 initial + msg 1..5)")
    H.eq(msg:line_text(999), "msg 1005", "newest line kept")
    echo.clear()
  end

  -- 7. undo.take_touched & cleanup on buffer_killed.
  do
    undo.take_touched() -- drain any prior edits
    local u1 = buffer.new("u1")
    local u2 = buffer.new("u2")
    edit.insert(u1, 0, "a")
    edit.insert(u2, 0, "b")
    edit.insert(u1, 1, "c")
    local t = undo.take_touched()
    H.eq(#t, 2, "two distinct touched buffers")
    H.ok((t[1] == u1 and t[2] == u2) or (t[1] == u2 and t[2] == u1), "touched buffers match")
    H.eq(#undo.take_touched(), 0, "take_touched clears list")

    edit.insert(u1, 0, "z")
    edit.insert(u2, 0, "y")
    buffer.kill(u1)
    local t2 = undo.take_touched()
    H.eq(#t2, 1, "killed buffer removed from touched")
    H.ok(t2[1] == u2, "surviving buffer kept")
    buffer.kill(u2)
  end

  -- 8. view:set_buffer marker migration, raw_mark, and 3-state mark_active.
  do
    local v = view.current()
    local a = buffer.new("va")
    local b = buffer.new("vb")
    edit.insert(a, 0, "abcdef")
    edit.insert(b, 0, "0123456789")

    v:set_buffer(a); buffer.set_current(a)
    v:set_mark(1, true)
    v:set_point(4)
    H.eq(v.mark_active, true, "persistent mark stays active across plain motion")
    H.eq(v:raw_mark(), 1, "raw_mark returns active mark")
    v:deactivate_mark()
    H.eq(v:mark(), nil, "mark() nil when inactive")
    H.eq(v:raw_mark(), 1, "raw_mark returns mark even when inactive")

    v:set_mark(2) -- default "shift"
    H.eq(v.mark_active, "shift", "default set_mark mode is shift")
    v:set_point(3)
    H.eq(v.mark_active, false, "plain motion clears shift mark")

    v:set_mark(2, true)
    v:set_point(5)
    v:set_buffer(b); buffer.set_current(b)
    H.eq(a.saved_point, 5, "saved_point saved on old buffer")
    H.eq(a.saved_mark, 2, "saved_mark saved on old buffer")
    H.eq(a.saved_mark_active, true, "saved_mark_active saved on old buffer")
    H.eq(v:point(), 0, "new buffer starts at saved_point 0")

    v:set_point(7)
    v:set_buffer(a); buffer.set_current(a)
    H.eq(v:point(), 5, "restored saved_point")
    H.eq(v:raw_mark(), 2, "restored saved_mark")
    H.eq(v.mark_active, true, "restored saved_mark_active")

    -- Marker follows edits on current buffer, not old buffer.
    edit.insert(b, 0, "XXX")
    H.eq(v:point(), 5, "unaffected by edits in old buffer")
    edit.insert(a, 0, "YY")
    H.eq(v:point(), 7, "point marker tracks edits in new buffer")

    buffer.kill(a); buffer.kill(b)
  end

  -- 9. cmd.buffers: read_only_mode, view_messages, switch_to_buffer, kill_buffer.
  do
    local v = view.current()
    local b = buffer.new("cmd-buf")
    v:set_buffer(b); buffer.set_current(b)
    commands.run("read_only_mode")
    H.eq(b.read_only, true, "read_only enabled")
    H.eq(echo.last, "Read-only mode enabled", "read_only echo on")
    commands.run("read_only_mode")
    H.eq(b.read_only, false, "read_only disabled")
    H.eq(echo.last, "Read-only mode disabled", "read_only echo off")

    commands.run("view_messages")
    H.eq(buffer.current().name, "*Messages*", "view_messages switches to *Messages*")
    H.ok(v.buf == buffer.current(), "view updated to *Messages*")

    commands.run("switch_to_buffer")
    H.eq(H.minibuffer(), "switch to buffer: ", "switch prompt shown")
    H.type("cmd-b")
    H.keys("tab")
    H.eq(H.minibuffer(), "switch to buffer: cmd-buf", "tab completion")
    H.keys("enter")
    H.ok(buffer.current() == b, "switched back to cmd-buf")

    -- Empty enter switches to 2nd MRU (*Messages*).
    commands.run("switch_to_buffer")
    H.keys("enter")
    H.eq(buffer.current().name, "*Messages*", "empty input switches to 2nd MRU")

    -- Non-existent name creates a new non-special buffer.
    commands.run("switch_to_buffer")
    H.type("brand-new-buf")
    H.keys("enter")
    H.eq(buffer.current().name, "brand-new-buf", "created new buffer")
    H.eq(buffer.current().special, false, "created buffer is non-special")

    -- kill_buffer on dirty non-special prompts.
    edit.insert(buffer.current(), 0, "dirty")
    local bn = buffer.current()
    commands.run("kill_buffer")
    H.eq(H.minibuffer(), "Kill modified buffer? (y/n): ", "prompts on dirty buffer")
    H.type("n")
    H.eq(bn.alive, true, "n cancels kill")
    commands.run("kill_buffer")
    H.type("y")
    H.eq(bn.alive, false, "y kills buffer")

    -- switch_to_buffer_other_window opens target buffer in another window and selects it.
    local window = require "window"
    window.delete_others()
    local first_win = window.current()
    local ob = buffer.new("other-win-buf")
    view.current():set_buffer(b); buffer.set_current(b)
    commands.run("switch_to_buffer_other_window")
    H.eq(H.minibuffer(), "switch to buffer: ", "other-window switch prompt shown")
    H.type("other-win-buf")
    H.keys("enter")
    H.eq(#window.list(), 2, "switch_to_buffer_other_window splits window")
    H.ok(window.current() ~= first_win, "other window selected")
    H.ok(buffer.current() == ob, "target buffer active in other window")
    H.ok(first_win.view.buf == b, "original window keeps previous buffer")
    window.delete_others()
    first_win = window.current()
    -- switch_to_buffer_other_window when target is already in selected window splits it.
    commands.run("switch_to_buffer_other_window")
    H.type("other-win-buf")
    H.keys("enter")
    H.eq(#window.list(), 2, "switch_to_buffer_other_window splits when target is in selected window")
    H.ok(window.current() ~= first_win, "other window selected even when already showing target")
    H.ok(buffer.current() == ob, "target buffer active in other window")
    window.delete_others()
    buffer.kill(ob)

    -- Normalized lookup via buffer.find_by_path.
    local norm_b = buffer.new("norm-test", { path = "/tmp/cub_norm_dir/file.txt" })
    H.ok(buffer.find_by_path("/tmp/cub_norm_dir/sub/../file.txt") == norm_b,
      "buffer.find_by_path normalizes path")
    buffer.kill(norm_b)

    buffer.kill(b)
  end

  -- 10. Buffer-aware mark ring (switches buffer, skips killed buffers).
  do
    local v = view.current()
    -- Drain any prior ring entries.
    for _ = 1, 20 do
      commands.run("jump_back")
      if echo.last == "Mark ring empty" then break end
    end
    H.eq(echo.last, "Mark ring empty", "mark ring drained")

    local a = buffer.new("ring-a")
    local b = buffer.new("ring-b")
    edit.insert(a, 0, "one\ntwo\nthree")
    edit.insert(b, 0, "alpha\nbeta\ngamma")

    v:set_buffer(a); buffer.set_current(a)
    v:set_point(4)
    commands.run("buffer_end")
    H.eq(v:point(), a:len(), "jumped in a")

    v:set_buffer(b); buffer.set_current(b)
    v:set_point(6)
    commands.run("buffer_start")
    H.eq(v:point(), 0, "jumped in b")

    -- Kill b; jump_back should skip b's entry and jump back to a!
    buffer.kill(b)
    commands.run("jump_back")
    H.ok(buffer.current() == a, "jump_back skipped dead b and switched to a")
    H.eq(v:point(), 4, "restored point in a")

    buffer.kill(a)
  end

  -- 11. next_buffer / previous_buffer: stable cycle over non-special buffers.
  do
    local v = view.current()
    for _, b in ipairs(buffer.list()) do
      if not b.special then buffer.kill(b) end
    end
    local a = buffer.new("cyc-a")
    local b = buffer.new("cyc-b")
    local c = buffer.new("cyc-c")
    local sp = buffer.new("*cyc-special*", { special = true })
    v:set_buffer(a); buffer.set_current(a)
    commands.run("next_buffer")
    H.eq(buffer.current(), b, "next_buffer goes to next non-special")
    commands.run("next_buffer")
    H.eq(buffer.current(), c, "next_buffer repeats in stable order")
    commands.run("next_buffer")
    H.eq(buffer.current(), a, "next_buffer cycles back")
    commands.run("previous_buffer")
    H.eq(buffer.current(), c, "previous_buffer goes backwards")
    H.keys("C-x left")
    H.eq(buffer.current(), b, "C-x left previous_buffer key")
    H.keys("C-x right")
    H.eq(buffer.current(), c, "C-x right next_buffer key")
    H.eq(sp.alive, true, "special buffer untouched")
    buffer.kill(a); buffer.kill(b); buffer.kill(c); buffer.kill(sp)
  end

  -- 12. bury_buffer moves current to the end of the MRU list and switches away.
  do
    local v = view.current()
    for _, b in ipairs(buffer.list()) do
      if not b.special then buffer.kill(b) end
    end
    local a = buffer.new("bury-a")
    local b = buffer.new("bury-b")
    local c = buffer.new("bury-c")
    v:set_buffer(a); buffer.set_current(a)
    commands.run("bury_buffer")
    H.eq(buffer.current(), b, "bury_buffer switches to most recent other buffer")
    H.ok(v.buf == b, "view shows the selected buffer")
    local list = buffer.list()
    H.eq(list[#list], a, "buried buffer is last in MRU order")
    H.eq(list[1], b, "selected buffer is first")
    H.ok(c.alive, "other buffers survive")
    buffer.kill(a); buffer.kill(b); buffer.kill(c)
  end

  -- 13. rename_buffer: prompt, collision, cancel.
  do
    local v = view.current()
    local a = buffer.new("rename-a")
    local b = buffer.new("rename-b")
    v:set_buffer(a); buffer.set_current(a)
    commands.run("rename_buffer")
    H.ok(H.minibuffer() and H.minibuffer():find("Rename buffer:", 1, true), "rename prompt")
    H.keys("C-a C-k")
    H.type("renamed-a")
    H.keys("enter")
    H.eq(a.name, "renamed-a", "buffer renamed")
    commands.run("rename_buffer")
    H.keys("C-a C-k")
    H.type("rename-b")
    H.keys("enter")
    H.eq(a.name, "renamed-a", "collision refused")
    H.ok(echo.last_error and echo.last:find("in use", 1, true), "collision echoed")
    commands.run("rename_buffer")
    H.keys("C-a C-k")
    H.type("cancelled-name")
    H.keys("escape")
    H.eq(a.name, "renamed-a", "cancel keeps name")
    buffer.kill(a); buffer.kill(b)
  end

  -- 14. view_mode: read-only pager, page/search/next/start/end/quit and read-only restore.
  do
    local modes = require "modes"
    local v = view.current()
    for _, b in ipairs(buffer.list()) do
      if not b.special and b ~= v.buf then buffer.kill(b) end
    end
    local lines = {}
    for i = 1, 100 do
      if i == 10 or i == 60 then lines[i] = "marker line " .. i
      else lines[i] = "line " .. i end
    end
    local buf = buffer.new("view-mode-test")
    edit.insert(buf, 0, table.concat(lines, "\n"), { undo = false })
    undo.reset(buf)
    v:set_buffer(buf); buffer.set_current(buf)
    v:set_point(0)
    commands.run("view_mode")
    H.eq(modes.is_minor_enabled(buf, "view-mode"), true, "view-mode enabled")
    H.eq(buf.read_only, true, "view-mode makes buffer read-only")
    H.ok(modes.mode_line(buf):find("View", 1, true), "View lighter shown")
    local before = buf:text()
    commands.run("self_insert", "x")
    H.ok(echo.last_error and echo.last:find("read%-only") ~= nil, "view-mode refuses edits")
    H.eq(buf:text(), before, "text unchanged in view-mode")

    local p0 = v:point()
    H.keys("space")
    H.ok(v:point() > p0, "space pages forward")
    local p1 = v:point()
    H.keys("backspace")
    H.ok(v:point() < p1, "backspace pages back")

    H.keys("/")
    H.ok(H.minibuffer() and H.minibuffer():find("Search:", 1, true), "view-mode / search prompt")
    H.type("marker")
    H.keys("enter")
    local first_pos = before:find("marker", 1, true) - 1
    H.eq(v:point(), first_pos, "view-mode search finds first match")
    H.keys("n")
    local second_pos = before:find("marker", first_pos + 2, true) - 1
    H.eq(v:point(), second_pos, "n moves to next match")
    H.keys("g")
    H.eq(v:point(), 0, "g goes to buffer start")
    H.type("G")
    H.eq(v:point(), #before, "G goes to buffer end")
    H.keys("q")
    H.eq(modes.is_minor_enabled(buf, "view-mode"), false, "q leaves view-mode")
    H.eq(buf.read_only, false, "q restores read-only false")

    -- earlier read-only true is restored when leaving
    buf.read_only = true
    commands.run("view_mode")
    H.eq(buf.read_only, true, "view-mode keeps read-only true")
    H.keys("q")
    H.eq(buf.read_only, true, "q restores earlier read-only true")
    buf.read_only = false
    buffer.kill(buf)
  end

  -- 15. *Buffer List*: marks d/s/u, execute x (save then kill), o other window, g refresh.
  do
    local keymap = require "keymap"
    local window = require "window"
    local prompt = require "prompt"
    local menu = require "cmd.help"
    for _, b in ipairs(buffer.list()) do
      if not b.special then buffer.kill(b) end
    end
    local f1 = DIR .. "/menu_save.txt"
    local f2 = DIR .. "/menu_kill.txt"
    local f3 = DIR .. "/menu_dirty.txt"
    write_file(f1, "old\n")
    write_file(f2, "stay\n")
    write_file(f3, "dirtybase\n")
    local bsave = buffer.new("menu-save"); assert(bsave:load(f1))
    undo.reset(bsave)
    edit.insert(bsave, bsave:len(), "new\n")
    local bkill = buffer.new("menu-kill"); assert(bkill:load(f2))
    undo.reset(bkill)
    local bdirty = buffer.new("menu-dirty"); assert(bdirty:load(f3))
    undo.reset(bdirty)
    edit.insert(bdirty, 0, "changed ")
    local bclean = buffer.new("menu-clean")
    edit.insert(bclean, 0, "clean")
    undo.reset(bclean)
    bsave.saved_point = 0
    window.delete_others(window.list()[1])
    commands.run("list_buffers")
    local mb = buffer.current()
    local menu_win = window.current()
    H.eq(mb.name, "*Buffer List*", "buffer list open")
    H.eq(keymap.lookup("d"), "buffer_menu_mark_delete", "d marks delete")
    H.eq(keymap.lookup("s"), "buffer_menu_mark_save", "s marks save")
    H.eq(keymap.lookup("u"), "buffer_menu_unmark", "u unmarks")
    H.eq(keymap.lookup("x"), "buffer_menu_execute", "x executes")
    H.eq(keymap.lookup("o"), "buffer_menu_other_window", "o other window")
    H.eq(keymap.lookup("g"), "buffer_menu_refresh", "g refreshes")
    H.eq(keymap.lookup("k"), "buffer_menu_kill", "k kills")

    local function line_of(target)
      for line, b in pairs(mb._menu_entries) do
        if b == target then return line end
      end
      error("buffer not in menu")
    end
    local function point_line(target)
      view.current():set_point(mb:line_to_byte(line_of(target)))
    end

    -- mark/unmark
    point_line(bkill)
    H.keys("d")
    local del, save = mb._menu_mark_delete, mb._menu_mark_save
    H.eq(del[bkill], true, "d marks deletion")
    H.ok(mb:text():find("D", 1, true), "D flag rendered")
    H.keys("u")
    H.eq(del[bkill], nil, "u removes delete mark")
    point_line(bsave)
    H.keys("s")
    H.eq(save[bsave], true, "s marks save")
    point_line(bsave)
    H.keys("u")
    H.eq(save[bsave], nil, "u removes save mark")

    -- x saves marked buffers through the save command and refreshes
    point_line(bsave)
    H.keys("s")
    H.keys("x")
    H.eq(H.buf(), mb, "x returns to buffer list")
    local fh = io.open(f1, "rb"); local disk = fh:read("*a"); fh:close()
    H.eq(disk, "old\nnew\n", "x saved marked buffer")
    H.eq(bsave:is_dirty(), false, "saved buffer no longer dirty")

    -- x kills clean marked buffers; file on disk remains
    point_line(bkill)
    H.keys("d")
    H.keys("x")
    H.eq(bkill.alive, false, "x killed clean marked buffer")
    H.eq(io.open(f2, "rb") ~= nil, true, "killing buffer mark leaves disk file")

    -- modified marked buffer asks before being killed
    point_line(bdirty)
    H.keys("d")
    H.keys("x")
    H.ok(H.minibuffer() and H.minibuffer():find("Kill modified buffer%?", 1), "modified kill asks")
    H.type("n")
    H.eq(bdirty.alive, true, "n keeps modified buffer")
    point_line(bdirty)
    H.keys("d")
    H.keys("x")
    H.type("y")
    H.eq(bdirty.alive, false, "y kills modified buffer")

    -- o shows the buffer in another window
    point_line(bclean)
    H.keys("o")
    H.eq(#window.list(), 2, "o uses the other window")
    H.ok(window.current() ~= menu_win, "o selects the other window")
    H.eq(window.current().view.buf, bclean, "other window shows chosen buffer")
    H.eq(menu_win.view.buf, mb, "buffer list stays in its window")
    window.select(menu_win)
    window.delete_others(menu_win)
    H.eq(window.current(), menu_win, "back to menu window")

    -- g refreshes: a buffer killed externally disappears
    buffer.kill(bclean)
    point_line(bsave)
    H.keys("g")
    H.ok(not mb:text():find("menu-clean", 1, true), "g refreshed after buffer killed")

    window.quit_window()
    H.ok(buffer.current() ~= mb, "quit left buffer list")
    for _, b in ipairs { bsave, bkill, bdirty, bclean } do
      if b.alive then buffer.kill(b) end
    end
    if mb.alive then buffer.kill(mb) end
    menu = nil
    prompt = nil
  end
end)

os.execute("rm -rf " .. DIR)
if not ok then error(err, 0) end

-- A renamed file buffer keeps its name when other file buffers come and go.
do
  local b = buffer.new("x")
  b:set_path("/tmp/cub_rename/one.txt")
  b:rename("notes")
  local other = buffer.new("y")
  other:set_path("/tmp/cub_rename/sub/one.txt")
  H.eq(b.name, "notes")
  H.eq(other.name, "one.txt")
  local clash = buffer.new("z")
  clash:set_path("/tmp/cub_rename/notes")
  H.eq(b.name, "notes")
  H.eq(clash.name, "notes<2>", "a file does not take a given name")
  buffer.kill(clash)
  buffer.kill(other)
  H.eq(b.name, "notes")
  b:set_path("/tmp/cub_rename/two.txt")
  H.eq(b.name, "two.txt", "a new path names the buffer again")
  buffer.kill(b)
end
