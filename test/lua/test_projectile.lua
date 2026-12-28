-- Tests for pkgs/projectile: discovery, bookmarks (Harpoon-style), session save/restore,
-- project-grouped global buffer switcher, project-scoped buffer list, and kill buffers.
local H = dofile("test/lua/helpers.lua")

local root_tmp = cub.buffer.normalize_path("build/test_projectile_tmp")
local proj_a = root_tmp .. "/alpha"
local proj_b = root_tmp .. "/beta"
os.execute("rm -rf " .. root_tmp .. " && mkdir -p " .. proj_a .. "/.git " .. proj_a .. "/src "
  .. proj_b .. "/.git " .. proj_b .. "/lib")

local function write(path, text)
  local f = assert(io.open(path, "wb"))
  f:write(text)
  f:close()
end

write(proj_a .. "/src/one.lua", "line 1\nline 2\nlocal target = 42\nline 4\n")
write(proj_a .. "/src/two.lua", "alpha two\nsecond line\n")
write(proj_b .. "/lib/main.lua", "beta main\nhello\n")
write(proj_b .. "/lib/util.lua", "beta util\nworld\n")

-- Load projectile via cub.use with search_paths configured.
local pkg = cub.use("projectile", {
  search_paths = { { path = root_tmp, depth = 2 } },
  group_buffers = true,
  restore_on_start = false,
})
H.ok(pkg ~= nil, "projectile loaded via cub.use")

-- Keybindings
H.eq(cub.keymap.lookup("C-c p p"), "projectile_switch_project", "C-c p p bound")
H.eq(cub.keymap.lookup("C-c p f"), "projectile_find_file", "C-c p f bound")
H.eq(cub.keymap.lookup("C-c p g"), "projectile_rg", "C-c p g bound")
H.eq(cub.keymap.lookup("C-c p b"), "projectile_switch_buffer", "C-c p b bound")
H.eq(cub.keymap.lookup("C-c p c"), "projectile_compile", "C-c p c bound")
H.eq(cub.keymap.lookup("C-c p m"), "projectile_bookmark_add", "C-c p m bound")
H.eq(cub.keymap.lookup("C-c p 1"), "projectile_bookmark_1", "C-c p 1 bound")
H.eq(cub.keymap.lookup("C-x b"), "projectile_switch_to_buffer_grouped", "C-x b bound to grouped switcher")

-- Discovery
local proj_mod = require "project"
cub.commands.run("projectile_discover")
local known = {}
for _, r in ipairs(proj_mod.list()) do known[r] = true end
H.ok(known[proj_a], "discovered alpha")
H.ok(known[proj_b], "discovered beta")

local files = require "cmd.files"
local Session = require "projectile.session"
local Bookmarks = require "projectile.bookmarks"
local tabs = require "tabs"

-- Open files in alpha and beta
local a1 = files.visit(proj_a .. "/src/one.lua")
local a2 = files.visit(proj_a .. "/src/two.lua")
local b1 = files.visit(proj_b .. "/lib/main.lua")
local b2 = files.visit(proj_b .. "/lib/util.lua")

-- ---- Harpoon-style per-project bookmarks
cub.view.current():set_buffer(a1)
cub.buffer.set_current(a1)
-- Place point on "local target = 42" (byte 14)
cub.view.current():set_point(14)
cub.commands.run("projectile_bookmark_add")
H.eq(#Bookmarks.list(proj_a), 1, "pinned slot 1 in alpha")
H.eq(#Bookmarks.list(proj_b), 0, "beta bookmarks isolated from alpha")

cub.view.current():set_buffer(a2)
cub.buffer.set_current(a2)
cub.view.current():set_point(6)
cub.commands.run("projectile_bookmark_add")
H.eq(#Bookmarks.list(proj_a), 2, "pinned slot 2 in alpha")

-- Insert lines at top of a1 to test context relocation on bookmark jump
cub.edit.insert(a1, 0, "-- header 1\n-- header 2\n")
cub.commands.run("projectile_bookmark_1")
H.eq(cub.buffer.current().path, a1.path, "slot 1 jumped to one.lua")
local pt = cub.view.current():point()
H.eq(a1:read(pt, 17), "local target = 42", "bookmark relocated after lines shifted above it")

-- Updating an already-pinned file updates its slot rather than duplicating
cub.view.current():set_point(0)
cub.commands.run("projectile_bookmark_add")
H.eq(#Bookmarks.list(proj_a), 2, "re-pinning same file updates existing slot")

-- Remove bookmark 2
local rem = Bookmarks.remove(proj_a, 2)
H.ok(rem ~= nil and rem.path == a2.path, "removed bookmark 2")
H.eq(#Bookmarks.list(proj_a), 1, "1 bookmark remaining in alpha")

-- ---- Session persistence (multi-split + multi-tab)
-- Build a 2-split tab 1 + a 2nd tab for alpha
cub.window.delete_others()
cub.view.current():set_buffer(a1)
cub.buffer.set_current(a1)
cub.view.current():set_point(12)
local w2 = cub.window.split("right")
cub.window.set_buffer(w2, a2)
w2.view:set_point(4)

tabs.new()
cub.view.current():set_buffer(a2)
cub.buffer.set_current(a2)
tabs.rename("alpha-tab-2")
tabs.select(1)

H.ok(Session.save(proj_a), "saved alpha session")
H.ok(Session.has(proj_a), "alpha session exists")

-- Switch to beta with a single window on b1
tabs.close_others()
cub.window.delete_others()
cub.view.current():set_buffer(b1)
cub.buffer.set_current(b1)
cub.view.current():set_point(5)
H.ok(Session.save(proj_b), "saved beta session")

-- Restore alpha session and verify tabs, splits, buffers, and points
H.ok(Session.restore(proj_a), "restored alpha session")
H.eq(tabs.count(), 2, "alpha 2 tabs restored")
H.eq(tabs.index(), 1, "alpha active tab 1 restored")
H.eq(#cub.window.list(), 2, "alpha 2 splits in tab 1 restored")
local paths = {}
for _, w in ipairs(cub.window.list()) do
  paths[w.view.buf.path] = w.view:point()
end
H.eq(paths[a1.path], 12, "alpha a1 point restored")
H.eq(paths[a2.path], 4, "alpha a2 point restored")

-- Restore beta session and verify single tab / single window
H.ok(Session.restore(proj_b), "restored beta session")
H.eq(tabs.count(), 1, "beta 1 tab restored")
H.eq(#cub.window.list(), 1, "beta 1 window restored")
H.eq(cub.buffer.current().path, b1.path, "beta b1 buffer restored")
H.eq(cub.view.current():point(), 5, "beta b1 point restored")

-- ---- Project-grouped global buffer switcher (C-x b) & project buffer switcher (C-c p b)
-- Open C-x b and press Enter immediately -> switches to 2nd MRU buffer (grouped, active project first)
cub.view.current():set_buffer(b1)
cub.buffer.set_current(b1)
H.keys("C-x b")
H.ok(H.minibuffer() ~= nil, "C-x b opened grouped buffer prompt")
H.keys("enter")
H.eq(cub.buffer.current().path, b2.path, "C-x b grouped puts active project's other buffer first")

-- Project buffer switcher (C-c p b) switches within beta
H.keys("C-c p b")
H.ok(H.minibuffer() ~= nil, "C-c p b opened project buffer prompt")
H.keys("enter")
H.eq(cub.buffer.current().path, b1.path, "C-c p b switches within beta")

-- ---- Kill project buffers (leaves other project's buffers alive)
-- Clean a1 so it won't prompt for dirty confirmation
a1:save()
cub.view.current():set_buffer(a1)
cub.buffer.set_current(a1)
cub.commands.run("projectile_kill_buffers")
H.ok(not a1.alive and not a2.alive, "alpha buffers killed")
H.ok(b1.alive and b2.alive, "beta buffers untouched")

-- ---- Remove project persists across state.save_all() and next session (state.reset()),
-- along with forgotten sessions, last_project, and bookmarks (including last-bookmark removal).
do
  local state = require "state"
  local state_dir = root_tmp .. "/state"
  state.enable(state_dir)
  local proj_c = root_tmp .. "/gamma"
  assert(os.execute("mkdir -p '" .. proj_c .. "/.git'") == 0)

  -- Seed projects, sessions (with proj_a as last_project), and bookmarks on disk.
  proj_mod.remember(proj_b)
  proj_mod.remember(proj_a)
  H.ok(Session.save(proj_b), "saved beta session to state")
  H.ok(Session.save(proj_a), "saved alpha session to state")
  H.eq(Session.last_project(), proj_a, "alpha is last_project before removal")
  Bookmarks.add(proj_a, b1, 0)
  Bookmarks.add(proj_b, b1, 0)
  state.save_all()

  -- Reload, then simulate another process writing proj_c to disk while we remove proj_a.
  state.reset()
  local _ = proj_mod.list() -- load {proj_a, proj_b} before disk gains proj_c
  write(state_dir .. "/projects", string.format('{["list"]={%q,%q,%q}}', proj_c, proj_a, proj_b))
  local orig_read = cub.prompt.read
  cub.prompt.read = function() return proj_a end
  local ok_rm, err_rm = pcall(cub.commands.run, "projectile_remove_project")
  cub.prompt.read = orig_read
  assert(ok_rm, err_rm)
  H.ok(Bookmarks.remove(proj_b, 1) ~= nil, "removed beta's last bookmark")

  -- Save and verify in-memory AND after a simulated restart (state.reset()).
  state.save_all()
  local function check_after_remove(label)
    local set = {}
    for _, r in ipairs(proj_mod.list()) do set[r] = true end
    H.eq(set[proj_a], nil, label .. ": alpha stayed removed from project.list()")
    H.ok(set[proj_b], label .. ": beta preserved in project.list()")
    H.ok(set[proj_c], label .. ": gamma from disk preserved in project.list()")
    H.eq(Session.has(proj_a), false, label .. ": alpha session stayed removed")
    H.ok(Session.has(proj_b), label .. ": beta session preserved")
    H.ok(Session.last_project() ~= proj_a, label .. ": alpha not restored as last_project")
    H.eq(#Bookmarks.list(proj_a), 0, label .. ": alpha bookmarks stayed removed")
    H.eq(#Bookmarks.list(proj_b), 0, label .. ": beta's removed last bookmark stayed removed")
  end
  check_after_remove("after save_all")
  state.reset()
  check_after_remove("after reset (next session)")

  -- Re-adding a previously removed project/session/bookmark works and persists.
  proj_mod.remember(proj_a)
  H.ok(Session.save(proj_a), "re-saved alpha session")
  Bookmarks.add(proj_a, b1, 0)
  state.save_all()
  state.reset()
  local set2 = {}
  for _, r in ipairs(proj_mod.list()) do set2[r] = true end
  H.ok(set2[proj_a], "re-remembered alpha persists across save/reset")
  H.ok(Session.has(proj_a), "re-saved alpha session persists across save/reset")
  H.eq(#Bookmarks.list(proj_a), 1, "re-added alpha bookmark persists across save/reset")

  -- A removal is applied once: what another cub saves for the project afterwards stays.
  local function other_cub(code)
    write(root_tmp .. "/other.lua", string.format([[
      local state, project = require "state", require "project"
      cub.use("projectile", {})
      local Session, Bookmarks = require "projectile.session", require "projectile.bookmarks"
      state.enable(%q)
      local a, b = %q, %q
      local function known(root)
        for _, r in ipairs(project.list()) do if r == root then return true end end
        return false
      end
      local function buf(path) return require("cmd.files").visit(path) end
      %s
    ]], state_dir, proj_a, proj_b, code))
    local exe = require("core").file.readlink("/proc/self/exe")
    local p = assert(io.popen("'" .. exe .. "' --batch '" .. root_tmp .. "/other.lua' 2>&1"))
    local out = p:read("*a")
    p:close()
    return out
  end
  proj_mod.forget(proj_a)
  Session.forget(proj_a)
  Bookmarks.forget(proj_a)
  Bookmarks.remove(proj_b, 1)
  state.save_all()
  local show = [[print("RESULT", known(a), Session.has(a), #Bookmarks.list(a), #Bookmarks.list(b))]]
  H.ok(other_cub(show):find("RESULT\tfalse\tfalse\t0\t0", 1, true), "removed for a new cub")
  other_cub([[
    project.remember(a)
    Session.save(a)
    Bookmarks.add(a, buf(a .. "/src/one.lua"), 0)
    Bookmarks.add(b, buf(b .. "/lib/main.lua"), 0)
    state.save_all()
  ]])
  proj_mod.remember(proj_c)
  Session.save(proj_c)
  Bookmarks.add(proj_c, b1, 0)
  state.save_all()
  local seen = other_cub(show)
  H.ok(seen:find("RESULT\ttrue\ttrue\t1\t1", 1, true), "the other cub's work is kept: " .. seen)

  state.disable()
end

-- Cleanup
Session.forget(proj_a)
Session.forget(proj_b)
Bookmarks.forget(proj_a)
Bookmarks.forget(proj_b)
os.execute("rm -rf " .. root_tmp)
print("test_projectile OK")
