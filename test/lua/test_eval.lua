-- Tests for cmd.eval: live eval commands, errors, result formatting, *Messages*, undo,
-- buffer kill, and reload_init.
local H = dofile("test/lua/helpers.lua")
jit.off()

local core = require "core"
local ffi = core.ffi
local buffer = require "buffer"
local view = require "view"
local echo = require "echo"
local vars = require "vars"
local faces = require "faces"
local commands = require "commands"
local hooks = require "hooks"
local keymap = require "keymap"

-- Key bindings for live eval.
H.eq(keymap.lookup("M-:"), "eval_expression", "M-: bound to eval_expression")
H.eq(keymap.lookup("C-x C-e"), "eval_last_sexp", "C-x C-e bound to eval_last_sexp")

-- Global cub table exposes the user-facing modules.
for _, k in ipairs { "faces", "decor", "window", "keymap", "prompt", "timer", "commands", "vars", "modes" } do
  H.eq(type(cub[k]), "table", "cub." .. k .. " exposed")
end
H.eq(cub.faces, faces, "cub.faces is the faces module")
H.eq(cub.commands, commands, "cub.commands is the commands module")

-- 1. eval_expression via M-:, value formatting, *Messages*, multiple values and nil.
do
  H.set_text("", 0)
  H.keys("M-:")
  H.eq(H.minibuffer(), "Eval: ", "M-: opens Eval prompt")
  H.type("1 + 2")
  H.keys("enter")
  H.eq(H.minibuffer(), nil, "Eval prompt closed")
  H.eq(echo.last, "3", "expression result echoed")
  H.eq(echo.last_error, false, "result is not an error")
  local msg = buffer.get("*Messages*")
  H.ok(msg and msg:text():find("3\n", 1, true), "result written to *Messages*")

  -- Readable value formatting: strings quoted, tables formatted.
  H.keys("M-:"); H.type('"hello"'); H.keys("enter")
  H.eq(echo.last, '"hello"', "string quoted")
  H.keys("M-:"); H.type("{ 1, 2, a = \"b\" }"); H.keys("enter")
  H.eq(echo.last, '{ 1, 2, a = "b" }', "table formatted")

  -- Multiple return values and nil.
  H.keys("M-:")
  H.type('return 1, "two", nil, true')
  H.keys("enter")
  H.eq(echo.last, '1, "two", nil, true', "multiple return values all shown")
  H.ok(msg:text():find('1, "two", nil, true\n', 1, true),
    "multiple return values written in full to *Messages*")

  H.keys("M-:"); H.type("nil"); H.keys("enter")
  H.eq(echo.last, "nil", "nil echoed")
  H.keys("M-:"); H.type("local x = 1"); H.keys("enter")
  H.eq(echo.last, "nil", "statement with no results shown as nil")
end

-- 2. Syntax and runtime errors echo chunk name and line, and the command/hook loop completes.
do
  local last_name
  local h = hooks.add("post_command", function(n) last_name = n end)

  H.keys("M-:")
  H.type("local =")
  H.keys("enter")
  H.eq(echo.last_error, true, "syntax error is an error")
  H.ok(echo.last:find("eval:1:", 1, true), "syntax error carries chunk and line: " .. echo.last)
  H.eq(last_name, "eval_expression", "command completed after syntax error")
  H.eq(H.minibuffer(), nil, "no prompt left open after syntax error")

  H.set_text("local a = 1\nerror(\"boom\")", 0)
  H.keys("M-x"); H.type("eval_buffer"); H.keys("enter")
  H.eq(echo.last_error, true, "runtime error is an error")
  H.ok(echo.last:find("eval:2:", 1, true), "runtime error carries chunk and line: " .. echo.last)
  H.ok(echo.last:find("boom", 1, true), "runtime error message shown")
  H.eq(last_name, "eval_buffer", "command completed after runtime error")
  H.eq(H.minibuffer(), nil, "no prompt left open after runtime error")

  -- error(msg, 0) has no location from Lua; eval still reports the chunk line.
  H.set_text("local a = 1\nerror(\"noloc\", 0)", 0)
  H.keys("M-x"); H.type("eval_buffer"); H.keys("enter")
  H.eq(echo.last_error, true, "level-0 error is an error")
  H.ok(echo.last:find("eval:2:", 1, true), "level-0 error gets chunk and line: " .. echo.last)
  H.ok(echo.last:find("noloc", 1, true), "level-0 message shown")

  -- A prompt opened by evaluated code is resolved before the error is reported.
  H.keys("M-:")
  H.type('local t = require("prompt").read("Inner"); error(t .. "!")')
  H.keys("enter")
  H.eq(H.minibuffer(), "Inner: ", "eval can open a prompt")
  H.type("x")
  H.keys("enter")
  H.eq(H.minibuffer(), nil, "inner prompt closed")
  H.eq(echo.last_error, true, "error after prompt is an error")
  H.ok(echo.last:find("eval:1:", 1, true), "post-prompt error has chunk and line: " .. echo.last)
  H.ok(echo.last:find("x!", 1, true), "post-prompt error message shown")
  H.eq(last_name, "eval_expression", "command completed after inner prompt error")

  hooks.remove("post_command", h)
end

-- 3. Eval that edits the buffer is one undo step.
do
  H.set_text("abc", 0)
  H.keys("M-:")
  H.type('local b = cub.buffer.current(); cub.edit.insert(b, 0, "X"); cub.edit.insert(b, 0, "Y")')
  H.keys("enter")
  H.eq(H.text(), "YXabc", "eval edited the buffer with two edits")
  H.eq(echo.last, "nil", "edit statements show nil")
  H.keys("C-/")
  H.eq(H.text(), "abc", "one undo reverts all eval edits")
end

-- 4. Eval that kills the current buffer does not break the command loop.
do
  local victim = buffer.new("zz-eval-victim")
  view.current():set_buffer(victim)
  buffer.set_current(victim)
  H.keys("M-:")
  H.type("cub.buffer.kill(cub.buffer.current())")
  H.keys("enter")
  H.eq(victim.alive, false, "eval killed current buffer")
  H.eq(echo.last, "true", "kill result echoed")
  H.eq(H.minibuffer(), nil, "no prompt left open after kill")
  H.ok(buffer.current() and buffer.current() ~= victim and buffer.current().alive,
    "a live buffer is current after kill")
  H.eq(commands.last, "eval_expression", "eval command finished after buffer kill")
end

-- 5. eval_last_sexp (active region else line before point), eval_region, eval_buffer.
do
  H.set_text("1 + 2\n10 + 20\ndone", 0)
  local line2 = H.text():find("10 + 20", 1, true) - 1
  H.view():set_point(line2 + #"10 + 20")
  H.keys("C-x C-e")
  H.eq(echo.last, "30", "C-x C-e evaluates current line before point")

  -- Active region takes precedence over the line text even when point is its start.
  H.set_text("99 1 + 2", 0)
  H.view():set_point(3)
  H.view():set_mark(8, true)
  H.keys("C-x C-e")
  H.eq(echo.last, "3", "C-x C-e evaluates active region first")
  H.view():deactivate_mark()

  -- eval_region without a region reports an error.
  H.set_text("local y = 5\nreturn y * 2", 0)
  commands.run("eval_region")
  H.eq(echo.last_error, true, "eval_region without selection errors")
  H.eq(echo.last, "No active region", "eval_region message")

  -- eval_region with a selection evaluates the whole selection.
  H.view():set_mark(0, true)
  H.view():set_point(H.buf():len())
  H.keys("M-x"); H.type("eval_region"); H.keys("enter")
  H.eq(echo.last, "10", "eval_region evaluates selected text")
  H.eq(echo.last_error, false, "eval_region success")
  H.view():deactivate_mark()

  -- eval_buffer evaluates the whole buffer.
  H.set_text("local s = 0\nfor i = 1, 10 do s = s + i end\nreturn s", 0)
  H.keys("M-x"); H.type("eval_buffer"); H.keys("enter")
  H.eq(echo.last, "55", "eval_buffer evaluates whole buffer")
end

-- 6. reload_init: reruns the user init file through init.load_user, reapplies config, and
--    adds no cub hooks per run (user hooks pile up, as documented).
do
  pcall(ffi.cdef, "int setenv(const char *name, const char *value, int overwrite);")
  pcall(ffi.cdef, "int unsetenv(const char *name);")
  local old_home = os.getenv("HOME")
  local dir = os.tmpname()
  os.remove(dir)
  assert(os.execute("mkdir -p '" .. dir .. "/.config/cub'") == 0)
  local f = assert(io.open(dir .. "/.config/cub/init.lua", "w"))
  f:write([[
zz_reload_runs = (zz_reload_runs or 0) + 1
cub.hook("post_command", function() end)
cub.config.ui.tab_width = 5
cub.config.ui.colors.fg = zz_reload_runs == 1 and 0x123456 or 0x234567
]])
  f:close()
  assert(ffi.C.setenv("HOME", dir, 1) == 0, "setenv HOME")

  local orig_hook_add = hooks.add
  local orig_cub_hook = cub.hook
  local cub_adds, user_adds = 0, 0
  hooks.add = function(name, fn)
    cub_adds = cub_adds + 1
    return orig_hook_add(name, fn)
  end
  cub.hook = function(name, fn)
    user_adds = user_adds + 1
    return orig_cub_hook(name, fn)
  end

  echo.clear()
  commands.run("reload_init")
  H.eq(zz_reload_runs, 1, "init file ran once")
  H.eq(vars.get("ui.tab_width"), 5, "config value set by init")
  H.eq(faces.get("default").spec.fg, 0x123456, "config.apply pushed new face color")
  H.eq(cub_adds, 0, "cub installed no hooks on reload")
  H.eq(user_adds, 1, "user init hook ran once")

  commands.run("reload_init")
  H.eq(zz_reload_runs, 2, "init file ran twice")
  H.eq(vars.get("ui.tab_width"), 5, "config value still set")
  H.eq(faces.get("default").spec.fg, 0x234567, "config.apply pushed the updated face color")
  H.eq(cub_adds, 0, "cub installed no hooks on second reload")
  H.eq(user_adds, 2, "user hook piled up on reload")
  H.eq(echo.last_error, false, "reload_init reported no error")

  hooks.add = orig_hook_add
  cub.hook = orig_cub_hook
  if old_home then ffi.C.setenv("HOME", old_home, 1) else ffi.C.unsetenv("HOME") end
  os.execute("rm -rf '" .. dir .. "'")
  zz_reload_runs = nil
end
