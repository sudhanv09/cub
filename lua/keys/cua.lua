-- keys.cua: 0.2 CUA keybinding preset (opt-in via cub.config.keys = "cua").
local keymap = require "keymap"

local M = {}

function M.apply(map)
  local function bind(keys, cmd) keymap.bind(map, keys, cmd) end

  -- Basic editing, motion, selection, undo/redo.
  bind("enter", "newline_and_indent")
  bind("S-enter", "newline_and_indent")
  bind("tab", "indent")
  bind("S-tab", "dedent")
  bind("backspace", "delete_backward")
  bind("S-backspace", "delete_backward")
  bind("delete", "delete_forward")
  bind("S-delete", "delete_forward")
  for _, m in ipairs {
    { "right", "forward_char" }, { "left", "backward_char" },
    { "down", "next_line" }, { "up", "previous_line" },
    { "home", "line_start" }, { "end", "line_end" },
    { "pagedown", "page_down" }, { "pageup", "page_up" },
    { "C-home", "buffer_start" }, { "C-end", "buffer_end" },
    { "C-right", "forward_word" }, { "C-left", "backward_word" },
    { "C-down", "forward_paragraph" }, { "C-up", "backward_paragraph" },
  } do
    bind(m[1], m[2])
    bind(keymap.normalize("S-" .. m[1]), m[2])
  end
  bind("C-a", "select_all")
  bind("C-S-a", "select_all")
  bind("C-g", "keyboard_quit")
  bind("C-S-g", "keyboard_quit")
  bind("escape", "keyboard_quit")
  bind("C-z", "undo")
  bind("C-S-z", "redo")
  bind("C-y", "redo")
  bind("C-S-y", "redo")

  -- Kill / clipboard.
  bind("C-c", "copy")
  bind("C-S-c", "copy")
  bind("C-x", "cut")
  bind("C-S-x", "cut")
  bind("C-v", "paste")
  bind("C-S-v", "paste")
  bind("M-y", "yank_pop")

  -- Word kills & case.
  bind("C-delete", "kill_word")
  bind("C-backspace", "backward_kill_word")
  bind("M-u", "upcase_word")
  bind("M-l", "downcase_word")
  bind("M-c", "capitalize_word")

  -- Line editing.
  bind("C-k", "kill_line")
  bind("C-S-k", "kill_whole_line")
  bind("C-S-d", "duplicate_line")
  bind("M-up", "move_line_up")
  bind("M-down", "move_line_down")
  bind("C-j", "join_line")
  bind("C-enter", "open_line_below")
  bind("C-S-enter", "open_line_above")

  -- Search & navigation.
  bind("C-f", "search")
  bind("C-S-f", "search")
  bind("C-h", "query_replace")
  bind("M-g", "goto_line")
  bind("C-]", "matching_bracket")
  bind("M-,", "jump_back")
  bind("C-M-,", "jump_forward")
  bind("M-.", "lsp_definition")
  bind("M-?", "lsp_references")
  bind("f12", "lsp_definition")
  bind("S-f12", "lsp_references")
  bind("f8", "lsp_next_diagnostic")
  bind("S-f8", "lsp_previous_diagnostic")
  bind("f4", "next_error")
  bind("S-f4", "previous_error")
  bind("f2", "lsp_rename")
  bind("C-.", "actions_at_point")
  bind("C-l", "recenter")

  -- Files.
  bind("C-s", "save")
  bind("C-S-s", "save_as")
  bind("C-o", "open_file")
  bind("C-S-o", "dired")
  bind("C-S-r", "revert")
  bind("C-q", "quit")
  bind("C-S-q", "quit")
  bind("f11", "toggle_fullscreen")
end

return M
