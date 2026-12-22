-- H1 acceptance sweep: dynamically runs every registered editing/motion command
-- while narrowed and verifies hidden prefix/suffix stay byte-identical across
-- the command itself, undo, and redo.
local H = dofile("test/lua/helpers.lua")
local commands = require "commands"
local narrow = require "narrow"
local mini = require "minibuffer"
local kill = require "cmd.kill"
local undo = require "undo"
local modes = require "modes"
local buffer = require "buffer"
local window = require "window"

local PREFIX = "PREFIX_HIDDEN_1\nPREFIX_HIDDEN_2\n"
local BODY = "visible alpha (beta) gamma\nvisible delta epsilon\nvisible zeta eta"
local SUFFIX = "\nSUFFIX_HIDDEN_1\nSUFFIX_HIDDEN_2\n"
local FULL = PREFIX .. BODY .. SUFFIX
local LO = #PREFIX
local HI = #PREFIX + #BODY

-- Minimal, explicit skip list for commands that intentionally remove narrowing,
-- exit the editor, manage files/buffers/windows/tabs/themes/help/macros, or
-- open external/interactive flows unsuitable for a headless command sweep.
local SKIP = {}
for w in ([[
  quit
  widen
  narrow_to_region
  kill_buffer
  open_file
  find_file_other_window
  save
  save_as
  save_some_buffers
  write_region
  recover_autosave
  revert
  reload_init
  eval_buffer
  eval_expression
  eval_last_sexp
  eval_region
  execute_extended_command
  split_window_below
  split_window_right
  delete_window
  delete_other_windows
  other_window
  switch_to_buffer
  switch_to_buffer_other_window
  list_buffers
  buffer_menu_kill
  buffer_menu_visit
  quit_window
  quit_list_window
  winner_undo
  winner_redo
  tab_new
  tab_close
  tab_other_close
  tab_next
  tab_prev
  tab_select
  tab_rename
  tab_move
  universal_argument
  digit_argument
  negative_argument
  view_messages
  view_lossage
  list_faces
  list_registers
  list_bookmarks
  occur
  occur_quit
  occur_visit
  read_only_mode
  set_variable
  load_theme
  customize_theme
  list_themes
  tutorial
  kmacro_start_macro
  kmacro_end_macro
  kmacro_call_macro
  kmacro_end_and_call_macro
  repeat
  indent_rigidly
  zap_to_char
  zap_up_to_char
  quoted_insert
  bookmark_set
  bookmark_jump
  bookmark_delete
  point_to_register
  jump_to_register
  copy_to_register
  insert_register
  number_to_register
  increment_register
  window_configuration_to_register
]]):gmatch("%S+") do
  SKIP[w] = true
end

local function is_skipped(name)
  if SKIP[name] then return true end
  if name:match("^dired") or name:match("^wdired") or name:match("^describe")
      or name:match("^help") or name:match("^apropos") or name:match("^text_scale")
      or name:match("^bookmark_menu") or name:match("^kmacro") or name:match("^buffer_menu")
      or name:match("^occur_") or name:match("^font_") or name:match("^mouse_")
      or name:match("^hi_lock") or name:match("^highlight_") or name:match("^unhighlight_")
      or name:match("^scroll_") then
    return true
  end
  return false
end

local all_names = commands.list()
table.sort(all_names)

local names = {}
local skipped = 0
for _, name in ipairs(all_names) do
  if is_skipped(name) then
    skipped = skipped + 1
  else
    names[#names + 1] = name
  end
end

local buf = H.buf()
modes.set_major(buf, "lua-mode")

local function abort_mini()
  local guard = 0
  while mini.active() and guard < 6 do
    H.keys("C-g")
    guard = guard + 1
  end
end

local function reset_state(pt, region_mode)
  abort_mini()
  commands.prefix_arg = nil
  commands.last = nil
  if buffer.current() ~= buf or #window.list() > 1 then
    window.delete_others(window.current())
    window.set_buffer(window.current(), buf)
    buffer.set_current(buf)
  end
  narrow.widen(buf)
  buf.read_only = false
  H.set_text(FULL, pt)
  undo.reset(buf)
  local v = H.view()
  v:deactivate_mark()
  -- Put mark outside before narrowing for the "outside_mark" case to verify clamping.
  if region_mode == "outside_mark" then
    v:set_mark(0, true)
    v:set_point(pt)
    narrow.narrow(buf, LO, HI)
  elseif region_mode == "region" then
    narrow.narrow(buf, LO, HI)
    v:set_point(pt)
    local other = (pt == LO) and HI or LO
    v:set_mark(other, true)
    v:set_point(pt)
  else
    narrow.narrow(buf, LO, HI)
    v:set_point(pt)
  end
  kill.kill("SWEEP_KILL\nLINE")
  return v
end

local function check_invariants(name, phase, ctx, v)
  if v.buf ~= buf then return end
  local now = buf:text()
  local ok_prefix = now:sub(1, #PREFIX) == PREFIX
  local ok_suffix = now:sub(-#SUFFIX) == SUFFIX
  local ok_len = #now >= #PREFIX + #SUFFIX
  if not (ok_prefix and ok_suffix and ok_len) then
    error(string.format("narrow sweep FAILED: %s [%s] %s damaged hidden text:\n  text=%q",
      name, phase, ctx, now), 0)
  end
  if not narrow.active(buf) then
    error(string.format("narrow sweep FAILED: %s [%s] %s widened buffer", name, phase, ctx), 0)
  end
  local nlo, nhi = narrow.bounds(buf)
  local p = v:point()
  if p < nlo or p > nhi then
    error(string.format("narrow sweep FAILED: %s [%s] %s point %d outside [%d, %d]",
      name, phase, ctx, p, nlo, nhi), 0)
  end
  local s, e = v:selection()
  if s and (s < nlo or e > nhi) then
    error(string.format("narrow sweep FAILED: %s [%s] %s selection [%d, %d] outside [%d, %d]",
      name, phase, ctx, s, e, nlo, nhi), 0)
  end
end

local positions = { LO, math.floor((LO + HI) / 2), HI }
local prefixes = { false, 5, -5 }
local regions = { false, "region", "outside_mark" }

local tested_cases = 0
for _, name in ipairs(names) do
  for _, pt in ipairs(positions) do
    for _, pre in ipairs(prefixes) do
      for _, reg in ipairs(regions) do
        local v = reset_state(pt, reg)
        local ctx = string.format("pt=%d pre=%s reg=%s", pt, tostring(pre), tostring(reg))
        commands.prefix_arg = pre or nil
        pcall(commands.run, name)
        commands.prefix_arg = nil
        abort_mini()
        check_invariants(name, "cmd", ctx, v)

        -- Undo must also keep hidden prefix/suffix byte-identical.
        pcall(commands.run, "undo")
        abort_mini()
        check_invariants(name, "undo", ctx, v)

        -- Redo must also keep hidden prefix/suffix byte-identical.
        pcall(commands.run, "redo")
        abort_mini()
        check_invariants(name, "redo", ctx, v)

        tested_cases = tested_cases + 1
      end
    end
  end
end

-- Clean up any leftover special buffers (e.g. *Completions*).
abort_mini()
narrow.widen(buf)
H.ok(#names >= 50, "expected >= 50 commands swept, got " .. #names)
print(string.format("narrow_sweep: tested %d commands (%d skipped, %d cases)",
  #names, skipped, tested_cases))
