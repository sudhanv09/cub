jit.off()
local H = dofile("test/lua/helpers.lua")
local modes = require "modes"
local keymap = require "keymap"
local hooks = require "hooks"
local buffer = require "buffer"

-- Built-in starter major modes are registered
for _, name in ipairs {
  "fundamental-mode", "text-mode", "messages-mode", "lua-mode", "c3-mode",
  "c-mode", "json-mode", "toml-mode", "yaml-mode", "markdown-mode",
  "python-mode", "rust-mode", "go-mode",
} do
  local spec = modes.get_major(name)
  H.ok(spec ~= nil, "missing built-in major mode: " .. name)
  H.ok(type(spec.keymap) == "table", "major mode has keymap: " .. name)
  H.ok(spec.keymap.name == name, "major mode keymap tagged with name: " .. name)
  H.ok(type(spec.source_file) == "string", "source_file captured for: " .. name)
  H.ok(type(spec.source_line) == "number" and spec.source_line > 0, "source_line captured for: " .. name)
end

local majors = modes.list_majors()
H.ok(#majors >= 5, "list_majors returns starter modes")
for i = 2, #majors do
  H.ok(majors[i - 1] <= majors[i], "list_majors is sorted")
end

-- Custom major mode with init, cleanup, hook, auto_mode
local events = {}
local custom_map = keymap.new()
keymap.bind(custom_map, "f6", "custom_cmd")

local custom_spec = modes.define_major("test-alpha-mode", {
  label = "Alpha",
  keymap = custom_map,
  doc = "Alpha test mode",
  auto_mode = { "%.alpha$", "%.alp$" },
  init = function(b) events[#events + 1] = "init:" .. b.name end,
  cleanup = function(b) events[#events + 1] = "cleanup:" .. b.name end,
})
H.ok(custom_spec.source_file and custom_spec.source_file:match("test_modes%.lua$"), "define_major captures caller file")
H.ok(type(custom_spec.source_line) == "number", "define_major captures caller line")

modes.define_major("test-beta-mode", {
  label = "Beta",
  init = function(b) events[#events + 1] = "beta_init:" .. b.name end,
})
-- Omitted keymap creates an empty keymap automatically
H.ok(type(modes.get_major("test-beta-mode").keymap) == "table", "auto keymap created")
H.eq(modes.get_major("test-beta-mode").keymap.name, "test-beta-mode")

local hook_fn = hooks.add("test-alpha-mode_hook", function(b)
  events[#events + 1] = "hook:" .. b.name
end)

local buf = buffer.new("foo.alpha")
modes.set_major(buf, "test-alpha-mode")
H.eq(buf.major_mode, "test-alpha-mode")
H.eq(table.concat(events, ","), "init:foo.alpha,hook:foo.alpha")
H.eq(modes.mode_line(buf), "(Alpha)")

events = {}
modes.set_major(buf, "test-beta-mode")
H.eq(buf.major_mode, "test-beta-mode")
H.eq(table.concat(events, ","), "cleanup:foo.alpha,beta_init:foo.alpha")
H.eq(modes.mode_line(buf), "(Beta)")

hooks.remove("test-alpha-mode_hook", hook_fn)

-- Unknown mode errors
H.ok(not pcall(modes.set_major, buf, "no-such-mode"))

-- auto_mode matching against buf.path and buf.name, fallback to fundamental-mode
local b_lua = buffer.new("main.lua")
H.eq(modes.auto_mode(b_lua), "lua-mode")
H.eq(b_lua.major_mode, "lua-mode")
H.eq(modes.mode_line(b_lua), "(Lua)")

local b_c3 = buffer.new("rope.c3i")
H.eq(modes.auto_mode(b_c3), "c3-mode")
H.eq(b_c3.major_mode, "c3-mode")

local b_txt = buffer.new("notes.txt")
H.eq(modes.auto_mode(b_txt), "text-mode")
H.eq(b_txt.major_mode, "text-mode")
local b_md = buffer.new("notes.md")
H.eq(modes.auto_mode(b_md), "markdown-mode")
H.eq(modes.auto_mode(buffer.new("main.c")), "c-mode")
H.eq(modes.auto_mode(buffer.new("data.json")), "json-mode")
H.eq(modes.auto_mode(buffer.new("Cargo.toml")), "toml-mode")
H.eq(modes.auto_mode(buffer.new("cfg.yaml")), "yaml-mode")
H.eq(modes.auto_mode(buffer.new("cfg.yml")), "yaml-mode")
H.eq(modes.auto_mode(buffer.new("app.py")), "python-mode")
H.eq(modes.auto_mode(buffer.new("lib.rs")), "rust-mode")
H.eq(modes.auto_mode(buffer.new("main.go")), "go-mode")

local b_path = buffer.new("weird-name")
b_path.path = "/tmp/script.lua"
H.eq(modes.auto_mode(b_path), "lua-mode", "auto_mode prefers buf.path")

local b_unk = buffer.new("Makefile")
H.eq(modes.auto_mode(b_unk), "fundamental-mode")
H.eq(modes.mode_line(b_unk), "(Fundamental)")

-- buffer_opened hook sets auto_mode when buf.major_mode is nil
local b_opened = buffer.new("hello.c3")
hooks.run("buffer_opened", b_opened)
H.eq(b_opened.major_mode, "c3-mode")

-- buffer_opened hook preserves pre-set major_mode
local b_preset = buffer.new("hello.lua")
b_preset.major_mode = "messages-mode"
hooks.run("buffer_opened", b_preset)
H.eq(b_preset.major_mode, "messages-mode")

-- Minor modes: buffer-local & global, activation order, lighters, keymaps_for
local minor_events = {}
local m_ro_map = keymap.new()
keymap.bind(m_ro_map, "q", "quit_ro")
local m_fill_map = keymap.new()
keymap.bind(m_fill_map, "f7", "fill_cmd")
local m_glob_map = keymap.new()
keymap.bind(m_glob_map, "f8", "glob_cmd")

modes.define_minor("ro-test-mode", {
  lighter = "RO",
  keymap = m_ro_map,
  on_enable = function(b) minor_events[#minor_events + 1] = "ro+" end,
  on_disable = function(b) minor_events[#minor_events + 1] = "ro-" end,
})
modes.define_minor("fill-test-mode", {
  lighter = " Fill", -- leading space handled without double-space
  keymap = m_fill_map,
})
modes.define_minor("empty-test-mode", {
  lighter = "E",
  -- no keymap
})
modes.define_minor("glob-test-mode", {
  lighter = "G",
  global = true,
  keymap = m_glob_map,
  on_enable = function() minor_events[#minor_events + 1] = "g+" end,
  on_disable = function() minor_events[#minor_events + 1] = "g-" end,
})

local minors = modes.list_minors()
H.ok(#minors >= 4, "list_minors returns registered minor modes")

local b1 = buffer.new("a.lua")
modes.set_major(b1, "lua-mode")
local b2 = buffer.new("b.txt")
modes.set_major(b2, "text-mode")

-- Bind into lua-mode's auto-created keymap
keymap.bind(modes.get_major("lua-mode").keymap, "f9", "lua_cmd")

H.eq(modes.is_minor_enabled(b1, "ro-test-mode"), false)
H.eq(modes.enable_minor(b1, "ro-test-mode"), true)
H.eq(modes.enable_minor(b1, "ro-test-mode"), false, "double enable is no-op")
H.eq(modes.is_minor_enabled(b1, "ro-test-mode"), true)
H.eq(modes.is_minor_enabled(b2, "ro-test-mode"), false, "buffer-local does not leak")
H.eq(modes.mode_line(b1), "(Lua RO)")

H.eq(modes.enable_minor(b1, "fill-test-mode"), true)
H.eq(modes.mode_line(b1), "(Lua RO Fill)", "activation order & no double space")
H.eq(table.concat(b1.minor_modes, ","), "ro-test-mode,fill-test-mode")

H.eq(modes.toggle_minor(b1, "empty-test-mode"), true)
H.eq(modes.mode_line(b1), "(Lua RO Fill E)")

-- Global minor mode applies to both buffers
H.eq(modes.enable_minor(b1, "glob-test-mode"), true)
H.eq(modes.is_minor_enabled(b1, "glob-test-mode"), true)
H.eq(modes.is_minor_enabled(b2, "glob-test-mode"), true)
H.eq(modes.mode_line(b1), "(Lua RO Fill E G)")
H.eq(modes.mode_line(b2), "(Text G)")

-- keymaps_for returns non-empty maps: minor (most recent first), global minor, major
local km1 = modes.keymaps_for(b1)
H.eq(#km1, 4, "empty-test-mode omitted; fill, ro, glob, lua included")
H.eq(km1[1], m_fill_map)
H.eq(km1[2], m_ro_map)
H.eq(km1[3], m_glob_map)
H.eq(km1[4], modes.get_major("lua-mode").keymap)

-- text-mode has empty keymap so it is omitted
local km2 = modes.keymaps_for(b2)
H.eq(#km2, 1)
H.eq(km2[1], m_glob_map)

-- Disable & toggle
H.eq(modes.disable_minor(b1, "ro-test-mode"), true)
H.eq(modes.disable_minor(b1, "ro-test-mode"), false)
H.eq(modes.is_minor_enabled(b1, "ro-test-mode"), false)
H.eq(modes.mode_line(b1), "(Lua Fill E G)")

H.eq(modes.toggle_minor(b1, "glob-test-mode"), false)
H.eq(modes.is_minor_enabled(b2, "glob-test-mode"), false)
H.eq(table.concat(minor_events, ","), "ro+,g+,ro-,g-")

-- keymaps_for caches per buffer on modes.gen and invalidates on mode or mode-map change
local km_c1 = modes.keymaps_for(b1)
local km_c2 = modes.keymaps_for(b1)
H.ok(km_c1 == km_c2, "keymaps_for returns cached array when modes.gen is unchanged")
modes.disable_minor(b1, "fill-test-mode")
local km_c3 = modes.keymaps_for(b1)
H.ok(km_c3 ~= km_c1, "keymaps_for invalidates cache on minor mode change")
H.eq(#km_c3, 1, "only major mode map remains")
modes.set_major(b1, "text-mode")
local km_c4 = modes.keymaps_for(b1)
H.ok(km_c4 ~= km_c3, "keymaps_for invalidates cache on major mode change")
H.eq(#km_c4, 0, "text-mode has empty keymap")
keymap.bind(modes.get_major("text-mode").keymap, "f10", "txt_cmd")
local km_c5 = modes.keymaps_for(b1)
H.ok(km_c5 ~= km_c4, "keymaps_for invalidates cache on dynamic mode keymap bind")
H.eq(#km_c5, 1, "text-mode map now included after bind")
keymap.unbind(modes.get_major("text-mode").keymap, "f10")

-- Only mode-owned maps bump modes.gen: prompt overlays must not invalidate caches.
do
  local commands = require "commands"
  local prompt = require "prompt"
  local before = modes.gen
  commands.run(function() prompt.read("perf") end)
  H.eq(prompt.active(), true)
  H.eq(modes.gen, before, "opening a prompt does not bump modes.gen")
  H.keys("C-g")
  H.eq(prompt.active(), false)
  H.eq(modes.gen, before, "cancelling a prompt does not bump modes.gen")
end

do
  local bm = buffer.new("minor-lookup")
  local mperf = keymap.new()
  modes.define_minor("zz-keymap-perf-minor", { keymap = mperf })
  modes.enable_minor(bm, "zz-keymap-perf-minor")
  buffer.set_current(bm)
  H.eq(keymap.lookup("f7"), nil, "unbound minor key")
  local before = modes.gen
  keymap.bind(mperf, "f7", "perf_cmd")
  H.ok(modes.gen > before, "binding a minor mode map bumps modes.gen")
  H.eq(keymap.lookup("f7"), "perf_cmd", "new minor binding is found through lookup")
end
