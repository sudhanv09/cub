-- Tests for cmd.help: M-x, help-mode, *Help*, describe-*, where-is, apropos, lossage, list_buffers.
local H = dofile("test/lua/helpers.lua")
jit.off()

local commands = require "commands"
local vars = require "vars"
local modes = require "modes"
local keymap = require "keymap"
local buffer = require "buffer"
local view = require "view"
local edit = require "edit"
local echo = require "echo"
local hooks = require "hooks"
local window = require "window"
require "cmd.help"

local function cleanup_help_buffers()
  for _, name in ipairs { "*Help*", "*Buffer List*" } do
    local b = buffer.get(name)
    if b then buffer.kill(b) end
  end
end

-- 1. M-x (execute_extended_command): Tab completion, prefix-arg preservation, unknown command.
do
  local seen_prefix
  local ran = 0
  commands.define("zz_help_alpha", function()
    ran = ran + 1
    seen_prefix = commands.numeric_prefix()
  end, "Alpha test command for help")
  commands.define("zz_help_beta", function()
    ran = ran + 1
  end, "Beta test command for help")

  -- Tab completion (common prefix -> ambiguous list -> unique match)
  commands.run("execute_extended_command")
  H.eq(H.minibuffer(), "M-x: ", "M-x prompt shown")
  H.type("zz_help_")
  H.keys("tab")
  H.ok(H.completions() and H.completions():find("zz_help_alpha", 1, true), "ambiguous tab lists alpha")
  H.ok(H.completions() and H.completions():find("zz_help_beta", 1, true), "ambiguous tab lists beta")
  H.type("a")
  H.keys("tab")
  H.eq(H.minibuffer(), "M-x: zz_help_alpha", "unique tab completes command")
  H.keys("enter")
  H.eq(ran, 1, "M-x ran zz_help_alpha")
  H.eq(seen_prefix, 1, "default numeric prefix is 1")

  -- Prefix-arg preservation + top-level execution (C-u 5 M-x zz_help_alpha)
  local hook_log = {}
  local pre_h = hooks.add("pre_command", function(n) hook_log[#hook_log + 1] = "pre:" .. n end)
  local post_h = hooks.add("post_command", function(n) hook_log[#hook_log + 1] = "post:" .. n end)
  commands.set_prefix_arg(5)
  commands.run("execute_extended_command")
  H.type("zz_help_alpha")
  H.keys("enter")
  hooks.remove("pre_command", pre_h)
  hooks.remove("post_command", post_h)
  H.eq(ran, 2, "M-x ran with prefix arg")
  H.eq(seen_prefix, 5, "M-x preserved prefix_arg = 5")
  H.eq(commands.prefix_arg, nil, "prefix_arg cleared after command finishes")
  H.eq(commands.last, "zz_help_alpha", "M-x records chosen command as commands.last")
  H.ok(table.concat(hook_log, ","):find("pre:zz_help_alpha,post:zz_help_alpha", 1, true),
    "M-x fires pre_command/post_command for chosen command")

  -- Unknown command error
  commands.run("execute_extended_command")
  H.type("no_such_command_xyz")
  H.keys("enter")
  H.eq(echo.last, "Unknown command: no_such_command_xyz", "unknown command echoed")
  H.eq(echo.last_error, true, "unknown command is an error")
end

-- 2. describe_function + help-mode read-only + source link + decor hook + window split + stale link clear.
do
  local captured_spans
  local cleared_ns
  local fake_decor = {
    set = function(_buf, ns, spans)
      if ns == "help" then captured_spans = spans end
    end,
    clear = function(_buf, ns)
      cleared_ns = ns
    end,
  }
  local old_decor = package.loaded.decor
  package.loaded.decor = fake_decor

  local orig = buffer.new("orig-doc.lua")
  view.current():set_buffer(orig)
  buffer.set_current(orig)
  keymap.bind(keymap.global, "f7", "zz_help_alpha")
  local wins_before = #window.list()

  commands.run("describe_function")
  H.type("zz_help_alpha")
  H.keys("enter")

  local hb = buffer.current()
  H.eq(hb.name, "*Help*", "switched to *Help*")
  H.eq(#window.list(), wins_before + 1, "*Help* opened in split window")
  H.eq(view.current():point(), 0, "*Help* point reset to 0")
  H.eq(hb.major_mode, "help-mode", "help-mode set")
  H.eq(hb.special, true, "*Help* is special")
  H.eq(hb.read_only, true, "*Help* is read-only")
  H.ok(hb:text():find("zz_help_alpha", 1, true), "command name shown")
  H.ok(hb:text():find("f7", 1, true), "binding f7 shown")
  H.ok(hb:text():find("Alpha test command for help", 1, true), "docstring shown")
  H.ok(hb:text():find("Defined in:", 1, true), "source location shown")
  H.ok(captured_spans and #captured_spans > 0, "decor.set called with spans")
  local info = commands.get("zz_help_alpha")
  H.ok(info.source_file and not info.source_file:find("...", 1, true), "source_file not truncated")

  -- Read-only protection
  local ok_ro = pcall(edit.insert, hb, 0, "x")
  H.ok(not ok_ro, "*Help* blocks direct edit")

  -- External edit after disabling read_only clears stale links and decor
  H.ok(hb._help_links and #hb._help_links > 0, "links present before edit")
  hb.read_only = false
  edit.insert(hb, 0, "!")
  H.eq(hb._help_links, nil, "after_change cleared stale _help_links")
  H.eq(cleared_ns, "help", "after_change called decor.clear(buf, 'help')")
  hb.read_only = true

  -- help-mode keymap has q, enter, tab, S-tab
  H.eq(keymap.lookup("q"), "help_quit", "q bound to help_quit in help-mode")
  H.eq(keymap.lookup("enter"), "help_follow", "enter bound to help_follow")
  H.eq(keymap.lookup("tab"), "help_next_link", "tab bound to help_next_link")
  H.eq(keymap.lookup("S-tab"), "help_prev_link", "S-tab bound to help_prev_link")

  -- help_quit closes split window and restores previous buffer
  commands.run("help_quit")
  H.eq(#window.list(), wins_before, "help_quit closed split window")
  H.ok(buffer.current() == orig, "help_quit restores orig buffer")

  -- help_quit guard on normal editing buffer
  commands.run("help_quit")
  H.eq(echo.last, "Not in a help or menu buffer", "help_quit guarded on normal buffer")
  H.ok(buffer.current() == orig and orig.alive, "normal buffer untouched by help_quit")

  package.loaded.decor = old_decor
  keymap.unbind(keymap.global, "f7")
  cleanup_help_buffers()
  buffer.kill(orig)
end

-- 3. describe_variable (including buffer-local override display).
do
  vars.define("zz_test_var", {
    default = 4,
    type = "integer",
    buffer_local = true,
    doc = "Test buffer-local width variable.",
  })
  local b = buffer.new("var-test")
  vars.set_local(b, "zz_test_var", 2)
  view.current():set_buffer(b)
  buffer.set_current(b)

  commands.run("describe_variable", "zz_test_var")
  local txt = buffer.current():text()
  H.eq(buffer.current().name, "*Help*", "describe_variable opens *Help*")
  H.ok(txt:find("zz_test_var", 1, true), "var name shown")
  H.ok(txt:find("Value:        4", 1, true), "global value shown")
  H.ok(txt:find("Local value:  2", 1, true), "buffer-local value shown")
  H.ok(txt:find("Default:      4", 1, true), "default value shown")
  H.ok(txt:find("integer", 1, true), "type shown")
  H.ok(txt:find("Buffer-local: yes", 1, true), "buffer-local yes shown")
  H.ok(txt:find("Test buffer-local width variable.", 1, true), "var doc shown")

  commands.run("help_quit")

  -- Multi-line string variable value stays on a single line with escaped \n.
  vars.define("zz_multiline_var", {
    default = "line1\nline2",
    type = "string",
    doc = "Multiline test variable.",
  })
  commands.run("describe_variable", "zz_multiline_var")
  local mtxt = buffer.current():text()
  H.ok(mtxt:find('Value:        "line1\\nline2"\n', 1, true), "multi-line value escaped on one line")
  H.ok(mtxt:find('Default:      "line1\\nline2"\n', 1, true), "multi-line default escaped on one line")
  commands.run("help_quit")

  cleanup_help_buffers()
  buffer.kill(b)
end

-- 4. describe_key: single key, prefix sequence, shadowed binding, unbound key, cancel.
do
  local b = buffer.new("dkey-test")
  local major_map = keymap.new()
  keymap.bind(keymap.global, "f8", "zz_help_alpha")
  keymap.bind(keymap.global, "C-x z", "zz_help_beta")
  keymap.bind(major_map, "f8", "zz_help_beta")
  modes.define_major("zz-dkey-mode", { label = "ZDKey", keymap = major_map, doc = "Shadow test mode." })
  modes.set_major(b, "zz-dkey-mode")
  view.current():set_buffer(b)
  buffer.set_current(b)

  -- Shadowed binding (major mode shadows global f8)
  commands.run("describe_key")
  H.eq(echo.last, "Describe key: ", "describe_key prompts")
  H.keys("f8")
  H.eq(buffer.current().name, "*Help*", "describe_key opens *Help*")
  local txt = buffer.current():text()
  H.ok(txt:find("f8", 1, true), "shows key f8")
  H.ok(txt:find("zz_help_beta", 1, true), "shows shadowing command zz_help_beta")
  H.ok(txt:find("zz-dkey-mode", 1, true), "shows owner map zz-dkey-mode")
  commands.run("help_quit")

  -- Prefix sequence C-x z
  commands.run("describe_key")
  H.keys("C-x z")
  H.eq(buffer.current().name, "*Help*", "describe_key prefix opens *Help*")
  H.ok(buffer.current():text():find("C-x z", 1, true), "shows prefix sequence")
  H.ok(buffer.current():text():find("zz_help_beta", 1, true), "shows prefix command")
  commands.run("help_quit")

  -- Unbound key
  commands.run("describe_key")
  H.keys("f11")
  H.eq(echo.last, "f11 is undefined", "unbound key echoed")
  H.ok(buffer.current() == b, "unbound key stays in orig buffer")

  -- Cancel on first key (C-h k C-g)
  commands.run("describe_key")
  H.keys("C-g")
  H.eq(echo.last, "Quit", "C-g on first key cancels describe_key")
  H.ok(buffer.current() == b, "C-g on first key stays in orig buffer")

  -- Cancel mid-prefix
  commands.run("describe_key")
  H.keys("C-x C-g")
  H.eq(echo.last, "Quit", "cancelled describe_key echoes Quit")
  H.ok(buffer.current() == b, "cancelled describe_key stays in orig buffer")

  keymap.unbind(keymap.global, "f8")
  keymap.unbind(keymap.global, "C-x z")
  cleanup_help_buffers()
  buffer.kill(b)
end

-- 5. describe_bindings, describe_mode, tab/S-tab link cycling, enter follow link.
do
  local b = buffer.new("dmode-test.lua")
  local min_map = keymap.new()
  keymap.bind(min_map, "f10", "zz_help_alpha")
  modes.define_minor("zz-help-minor", { lighter = "ZHM", keymap = min_map, doc = "Minor mode for help test." })
  modes.set_major(b, "lua-mode")
  modes.enable_minor(b, "zz-help-minor")
  view.current():set_buffer(b)
  buffer.set_current(b)

  -- describe_bindings captures orig_buf before switching to *Help*
  commands.run("describe_bindings")
  local btxt = buffer.current():text()
  H.ok(btxt:find("Active Keybindings (dmode-test.lua)", 1, true), "describe_bindings uses orig_buf")
  H.ok(btxt:find("f10", 1, true), "minor mode binding listed")
  H.ok(btxt:find("zz_help_alpha", 1, true), "minor mode command listed")

  -- Tab / S-tab cycle links in *Help*, Enter follows command link
  local links = buffer.current()._help_links
  H.ok(links and #links >= 1, "links recorded in *Help*")
  H.keys("tab")
  H.eq(view.current():point(), links[1].start, "tab jumps to first link")
  H.keys("S-tab")
  H.eq(view.current():point(), links[#links].start, "S-tab wraps to last link")

  -- Find the zz_help_alpha link and press Enter to follow it
  for i = 1, #links do
    if links[i].kind == "command" and links[i].target == "zz_help_alpha" then
      view.current():set_point(links[i].start)
      break
    end
  end
  H.keys("enter")
  local ftxt = buffer.current():text()
  H.ok(ftxt:find("Alpha test command for help", 1, true), "enter followed command link")
  H.ok(ftxt:find("f10", 1, true), "following link preserves originating buffer keymaps")
  commands.run("help_quit")

  -- describe_mode
  commands.run("describe_mode")
  local mtxt = buffer.current():text()
  H.ok(mtxt:find("lua-mode", 1, true), "major mode shown")
  H.ok(mtxt:find("zz-help-minor", 1, true), "active minor mode shown")
  H.ok(mtxt:find("ZHM", 1, true), "minor mode lighter shown")
  commands.run("help_quit")

  modes.disable_minor(b, "zz-help-minor")
  cleanup_help_buffers()
  buffer.kill(b)
end

-- 6. where_is, apropos_command, view_lossage.
do
  keymap.bind(keymap.global, "f12", "zz_help_alpha")
  commands.run("where_is", "zz_help_alpha")
  H.ok(echo.last:find("zz_help_alpha is on f12", 1, true), "where_is reports binding")

  commands.run("where_is", "zz_help_beta")
  H.eq(echo.last, "zz_help_beta is not on any key", "where_is reports unbound")

  commands.run("apropos_command", "alpha test")
  H.eq(buffer.current().name, "*Help*", "apropos opens *Help*")
  H.ok(buffer.current():text():find("zz_help_alpha", 1, true), "apropos matches docstring case-insensitively")
  commands.run("help_quit")

  -- view_lossage
  H.keys("f12")
  commands.run("view_lossage")
  H.eq(buffer.current().name, "*Help*", "view_lossage opens *Help*")
  H.ok(buffer.current():text():find("Recent Keystrokes", 1, true), "lossage heading shown")
  H.ok(buffer.current():text():find("f12", 1, true), "lossage contains recent key")
  commands.run("help_quit")

  keymap.unbind(keymap.global, "f12")
  cleanup_help_buffers()
end

-- 7. list_buffers & buffer-menu-mode: flags, sizes, modes, hidden skip, dirty confirm, enter visits, d/k kills, q quits.
do
  local a = buffer.new("menu-alpha")
  local b = buffer.new("menu-beta", { read_only = true })
  local hidden = buffer.new(" *Minibuf-1*", { special = true })
  edit.insert(a, 0, "hello")
  modes.set_major(a, "lua-mode")
  view.current():set_buffer(a)
  buffer.set_current(a)

  commands.run("list_buffers")
  local mb = buffer.current()
  H.eq(mb.name, "*Buffer List*", "opened *Buffer List*")
  H.eq(mb.major_mode, "buffer-menu-mode", "buffer-menu-mode active")
  H.eq(mb.read_only, true, "*Buffer List* is read-only")
  local txt = mb:text()
  H.ok(txt:find("menu-alpha", 1, true), "lists menu-alpha")
  H.ok(txt:find("menu-beta", 1, true), "lists menu-beta")
  H.ok(not txt:find(" *Minibuf-1*", 1, true), "hidden leading-space buffer omitted")
  H.ok(not txt:find("*Buffer List*", 1, true), "*Buffer List* itself omitted (no stale size)")
  H.ok(txt:find("*", 1, true), "dirty flag shown")
  H.ok(txt:find("%", 1, true), "read-only flag shown")
  H.ok(txt:find("Lua", 1, true), "major mode label shown")
  H.ok(txt:find("5", 1, true), "buffer size shown")

  -- Verify buffer-menu-mode keymap bindings
  H.eq(keymap.lookup("enter"), "buffer_menu_visit", "enter visits")
  H.eq(keymap.lookup("d"), "buffer_menu_kill", "d kills")
  H.eq(keymap.lookup("k"), "buffer_menu_kill", "k kills")
  H.eq(keymap.lookup("q"), "help_quit", "q quits")

  -- Killing dirty non-special buffer prompts yes/no; n keeps it alive, y kills it.
  local dirty_line
  for line, buf in pairs(mb._menu_entries) do
    if buf == a then dirty_line = line break end
  end
  H.ok(dirty_line ~= nil, "menu-alpha line indexed")
  view.current():set_point(mb:line_to_byte(dirty_line))
  H.keys("d")
  H.ok(H.minibuffer() and H.minibuffer():find("Kill modified buffer?", 1, true),
    "d on dirty buffer prompts yes/no")
  H.type("n")
  H.eq(a.alive, true, "answering n keeps dirty buffer alive")
  H.keys("d")
  H.type("y")
  H.eq(a.alive, false, "answering y kills dirty buffer")
  H.ok(not mb:text():find("menu-alpha", 1, true), "killed dirty buffer removed from list")

  -- Move point to menu-beta line and visit it via Enter
  local beta_line
  for line, buf in pairs(mb._menu_entries) do
    if buf == b then beta_line = line break end
  end
  H.ok(beta_line ~= nil, "menu-beta line indexed")
  view.current():set_point(mb:line_to_byte(beta_line))
  H.keys("enter")
  H.ok(buffer.current() == b, "enter visited menu-beta")

  -- Reopen list_buffers, kill menu-beta, verify list refreshes
  commands.run("list_buffers")
  mb = buffer.current()
  for line, buf in pairs(mb._menu_entries) do
    if buf == b then
      view.current():set_point(mb:line_to_byte(line))
      break
    end
  end
  commands.run("buffer_menu_kill")
  H.eq(b.alive, false, "menu-beta killed")
  H.ok(buffer.current() == mb, "stayed in *Buffer List* after kill")
  H.ok(not mb:text():find("menu-beta", 1, true), "killed buffer removed from list")

  -- Quit via live 'q' key restores previous buffer (or next MRU)
  H.keys("q")
  H.ok(buffer.current() ~= mb, "live 'q' left *Buffer List*")

  cleanup_help_buffers()
  buffer.kill(hidden)
end

-- 8. Source link resolution: follow real source link & non-followable (built-in) fallback.
do
  commands.run("describe_function", "execute_extended_command")
  local hb = buffer.current()
  H.eq(hb.name, "*Help*", "opened *Help* for execute_extended_command")
  local src_link
  for _, l in ipairs(hb._help_links or {}) do
    if l.kind == "source" then src_link = l break end
  end
  H.ok(src_link ~= nil, "real repo source link is clickable")
  view.current():set_point(src_link.start)
  H.keys("enter")
  local opened = buffer.current()
  H.eq(opened.path, src_link.target, "following source link opened lua/cmd/help.lua")
  H.eq(opened:byte_to_line(view.current():point()) + 1, src_link.line, "jumped to exact source line")
  buffer.kill(opened)

  -- A command whose source file does not exist on disk renders (built-in) without a broken link.
  local info = commands.get("zz_help_alpha")
  local saved_file = info.source_file
  info.source_file = "nonexistent/builtin_only.lua"
  commands.run("describe_function", "zz_help_alpha")
  hb = buffer.current()
  H.ok(hb:text():find("nonexistent/builtin_only.lua", 1, true), "source path shown")
  H.ok(hb:text():find("(built-in)", 1, true), "unresolvable source marked (built-in)")
  local bad_src = nil
  for _, l in ipairs(hb._help_links or {}) do
    if l.kind == "source" then bad_src = l end
  end
  H.eq(bad_src, nil, "unresolvable source is not a clickable link")
  info.source_file = saved_file
  cleanup_help_buffers()
end
