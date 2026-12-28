-- Tests for pkgs/projectile: discovery, bookmarks (Harpoon-style), project switching,
-- project-grouped global buffer switcher, project-scoped buffer list, and close project.
-- Sessions are in test_projectile_session.lua.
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
H.eq(cub.keymap.lookup("C-c p n"), "projectile_new_session", "C-c p n bound")
H.eq(cub.keymap.lookup("C-c p o"), "projectile_open_session", "C-c p o bound")
H.eq(cub.keymap.lookup("C-c p s"), "projectile_save_session", "C-c p s bound")
H.eq(cub.keymap.lookup("C-c p S-s"), nil, "no separate restore")
H.eq(cub.keymap.lookup("C-x b"), "projectile_switch_to_buffer_grouped", "C-x b bound to grouped switcher")

-- Discovery
local proj_mod = require "project"
cub.commands.run("projectile_discover")
local known = {}
for _, r in ipairs(proj_mod.list()) do known[r] = true end
H.ok(known[proj_a], "discovered alpha")
H.ok(known[proj_b], "discovered beta")

local files = require "cmd.files"
local Bookmarks = require "projectile.bookmarks"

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

-- ---- Switching projects shows the most recently used open buffer, or asks for a file
local function switch_to(root)
  H.keys("C-c p p")
  H.type(root)
  H.keys("enter")
end
files.visit(a2.path)
files.visit(b1.path)
switch_to(proj_a)
H.eq(cub.buffer.current(), a2, "alpha's last used buffer")
H.ok(not H.minibuffer(), "nothing more to ask")
switch_to(proj_b)
H.eq(cub.buffer.current(), b1, "beta's last used buffer")
local proj_empty = root_tmp .. "/empty"
os.execute("mkdir -p " .. proj_empty .. "/.git")
write(proj_empty .. "/f.txt", "x\n")
switch_to(proj_empty)
H.ok((H.minibuffer() or ""):find("Find file (empty)", 1, true), "asks for a file: " .. tostring(H.minibuffer()))
H.keys("C-g")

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

-- ---- Close project (leaves other project's buffers alive)
-- Clean a1 so it won't prompt for dirty confirmation
a1:save()
cub.view.current():set_buffer(a1)
cub.buffer.set_current(a1)
cub.commands.run("projectile_close_project")
H.ok(not a1.alive and not a2.alive, "alpha buffers killed")
H.ok(b1.alive and b2.alive, "beta buffers untouched")

-- ---- Remove project persists across state.save_all() and the next run (state.reset()),
-- and deletes the project's bookmarks.
do
  local state = require "state"
  local state_dir = root_tmp .. "/state"
  state.enable(state_dir)
  local proj_c = root_tmp .. "/gamma"
  assert(os.execute("mkdir -p '" .. proj_c .. "/.git'") == 0)

  -- Seed projects on disk, and bookmarks.
  proj_mod.remember(proj_b)
  proj_mod.remember(proj_a)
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
  H.eq(#Bookmarks.list(proj_a), 0, "alpha bookmarks deleted")
  H.eq(#Bookmarks.list(proj_b), 1, "beta bookmarks kept")

  -- Save and verify in-memory AND after a simulated restart (state.reset()).
  state.save_all()
  local function check_after_remove(label)
    local set = {}
    for _, r in ipairs(proj_mod.list()) do set[r] = true end
    H.eq(set[proj_a], nil, label .. ": alpha stayed removed from project.list()")
    H.ok(set[proj_b], label .. ": beta preserved in project.list()")
    H.ok(set[proj_c], label .. ": gamma from disk preserved in project.list()")
  end
  check_after_remove("after save_all")
  state.reset()
  check_after_remove("after reset (next session)")

  -- Re-adding a previously removed project works and persists.
  proj_mod.remember(proj_a)
  state.save_all()
  state.reset()
  local set2 = {}
  for _, r in ipairs(proj_mod.list()) do set2[r] = true end
  H.ok(set2[proj_a], "re-remembered alpha persists across save/reset")

  -- A removal is applied once: what another cub saves for the project afterwards stays.
  local function other_cub(code)
    write(root_tmp .. "/other.lua", string.format([[
      local state, project = require "state", require "project"
      state.enable(%q)
      local a = %q
      local function known(root)
        for _, r in ipairs(project.list()) do if r == root then return true end end
        return false
      end
      %s
    ]], state_dir, proj_a, code))
    local exe = require("core").file.readlink("/proc/self/exe")
    local p = assert(io.popen("'" .. exe .. "' --batch '" .. root_tmp .. "/other.lua' 2>&1"))
    local out = p:read("*a")
    p:close()
    return out
  end
  proj_mod.forget(proj_a)
  state.save_all()
  local show = [[print("RESULT", known(a))]]
  H.ok(other_cub(show):find("RESULT\tfalse", 1, true), "removed for a new cub")
  other_cub([[
    project.remember(a)
    state.save_all()
  ]])
  proj_mod.remember(proj_c)
  state.save_all()
  local seen = other_cub(show)
  H.ok(seen:find("RESULT\ttrue", 1, true), "the other cub's work is kept: " .. seen)

  state.disable()
end

-- Cleanup
os.execute("rm -rf " .. root_tmp)
print("test_projectile OK")
