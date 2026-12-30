-- meow: modal editing after github.com/meow-edit/meow, with its QWERTY keys.
--
-- Select first, then act: "w s" kills a word, "x x c" changes two lines. NORMAL runs commands,
-- INSERT (i a I A c) types, Escape goes back. SPC is the keypad (meow.keypad). G grabs the
-- selection, and selecting inside the grab edits many places at once (meow.beacon). Lists such as
-- Dired are in MOTION: their own keys, with j, k and SPC from meow.
--
-- Options, all of them optional:
--   cub.use("meow", {
--     cursor = { normal = "block", insert = "bar", motion = "block" },
--     hints = 10,             -- how many number hints a selection shows; 0 for none
--     motion = true,          -- false leaves lists alone
--     qwerty = true,          -- false starts from empty keymaps
--     normal = { ["S-z"] = "redo", q = false },   -- key -> command or function; false: nothing
--     motion_keys = { ... },
--     insert = { ... },
--     leader = { f = "find_file" },               -- SPC f
--   })
--
-- This package uses nothing but the global `cub`.
local S = require "meow.state"
local C = require "meow.commands"
local K = require "meow.keypad"
local B = require "meow.beacon"

local keymap, modes = cub.keymap, cub.modes

local QWERTY = {
  ["-"] = "meow_negative_argument", [";"] = "meow_reverse", ["'"] = "repeat",
  [","] = "meow_inner_of_thing", ["."] = "meow_bounds_of_thing",
  ["["] = "meow_beginning_of_thing", ["]"] = "meow_end_of_thing",
  a = "meow_append", ["S-a"] = "meow_open_below",
  b = "meow_back_word", ["S-b"] = "meow_back_symbol",
  c = "meow_change",
  d = "meow_delete", ["S-d"] = "meow_backward_delete",
  e = "meow_next_word", ["S-e"] = "meow_next_symbol",
  f = "meow_find",
  g = "meow_cancel_selection", ["S-g"] = "meow_grab",
  h = "meow_left", ["S-h"] = "meow_left_expand",
  i = "meow_insert", ["S-i"] = "meow_open_above",
  j = "meow_next", ["S-j"] = "meow_next_expand",
  k = "meow_prev", ["S-k"] = "meow_prev_expand",
  l = "meow_right", ["S-l"] = "meow_right_expand",
  m = "meow_join",
  n = "meow_search",
  o = "meow_block", ["S-o"] = "meow_to_block",
  p = "meow_yank",
  q = "meow_quit", ["S-q"] = "meow_goto_line",
  r = "meow_replace", ["S-r"] = "meow_swap_grab",
  s = "meow_kill",
  t = "meow_till",
  u = "meow_undo", ["S-u"] = "meow_undo_in_selection",
  v = "meow_visit",
  w = "meow_mark_word", ["S-w"] = "meow_mark_symbol",
  x = "meow_line", ["S-x"] = "meow_goto_line",
  y = "meow_save", ["S-y"] = "meow_sync_grab",
  z = "meow_pop_selection",
}
for d = 0, 9 do QWERTY[tostring(d)] = "meow_expand_" .. d end

-- The fixed keys, then a layout, then the user's.
local function map_of(...)
  local all = {}
  for _, keys in ipairs { ... } do
    for key, command in pairs(keys) do all[keymap.normalize(key)] = command end
  end
  local map = keymap.new()
  for key, command in pairs(all) do
    if command then keymap.bind(map, key, command) end
  end
  return map, all
end

return {
  doc = "Modal editing: select, then act",
  setup = function(_, opts)
    local o = S.options
    for name, style in pairs(opts.cursor or {}) do o.cursor[name] = style end
    if opts.hints then o.hints = opts.hints end
    if opts.motion == false then o.motion = false end
    for key, command in pairs(opts.leader or {}) do K.leader[keymap.normalize(key)] = command end

    local faces = cub.faces
    faces.define("meow_hint", { fg = 0x101014, bg = 0xe0b050, bold = true }, "Meow: where a digit extends the selection to.")
    faces.define("meow_grab", { bg = 0x2c3d2f }, "Meow: the grabbed text.")
    faces.define("meow_beacon_selection", { bg = 0x4a3a5e }, "Meow: the other selections in BEACON.")
    faces.define("meow_beacon_cursor", { fg = 0x101014, bg = 0xb48ead }, "Meow: the other cursors in BEACON.")

    C.define()
    B.define()
    cub.command("meow_keypad", K.run, "Type a key sequence without Ctrl or Alt")
    cub.command("meow_insert_exit", B.leave_insert, "Back to NORMAL")

    local qwerty = opts.qwerty ~= false
    local normal, bound = map_of(
      { space = "meow_keypad", escape = "meow_cancel_selection", f4 = "meow_end_or_call_macro",
        ["C-x )"] = "meow_end_or_call_macro" },
      qwerty and QWERTY or {}, opts.normal or {})
    -- Characters without a command must not type themselves.
    normal.text = function() keymap.ding() end

    local beacon = { f3 = "meow_beacon_record", ["C-x ("] = "meow_beacon_record",
      f4 = "meow_beacon_apply_macro", ["C-x )"] = "meow_beacon_apply_macro" }
    for key, command in pairs(bound) do
      if B.REMAP[command] then beacon[key] = B.REMAP[command] end
    end

    modes.define_minor(S.NORMAL, { lighter = "Normal", keymap = normal, doc = "Meow: keys are commands" })
    modes.define_minor(S.INSERT, { lighter = "Insert", doc = "Meow: keys type",
      keymap = map_of({ escape = "meow_insert_exit" }, opts.insert or {}) })
    modes.define_minor(S.MOTION, { lighter = "Motion", doc = "Meow: a list with its own keys",
      keymap = map_of({ space = "meow_keypad" }, qwerty and { j = "next_line", k = "previous_line" } or {},
        opts.motion_keys or {}) })
    modes.define_minor(S.BEACON, { lighter = "Beacon", keymap = map_of(beacon), doc = "Meow: edits happen at every cursor" })

    -- No hook runs when a buffer becomes current, so its state is looked at after every command.
    cub.hook("pre_command", S.clear_hints)
    cub.hook("post_command", function()
      S.ensure(cub.buffer.current())
      B.check_job()
      C.draw_grab()
      B.update()
    end)
    cub.hook("buffer_opened", S.ensure)
    cub.hook("terminal_state", S.ensure)
    -- Every key can go to the program: S-escape and SPC lead to all of cub's.
    if cub.vars.get("terminal.cub_keys") == "C-x M-x" then cub.vars.set("terminal.cub_keys", "") end
    S.ensure(cub.buffer.current())
  end,
}
