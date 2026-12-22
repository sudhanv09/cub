-- keys.emacs: default Emacs keybinding preset (cub.config.keys = "emacs").
local keymap = require "keymap"

local M = {}

function M.apply(map)
  local function bind(keys, cmd) keymap.bind(map, keys, cmd) end

  -- Motion.
  bind("C-f", "forward_char")
  bind("C-b", "backward_char")
  bind("C-n", "next_line")
  bind("C-p", "previous_line")
  bind("C-a", "line_start")
  bind("C-e", "line_end")
  bind("M-f", "forward_word")
  bind("M-b", "backward_word")
  bind("M-<", "buffer_start")
  bind("M->", "buffer_end")
  bind("C-v", "page_down")
  bind("M-v", "page_up")
  bind("M-g g", "goto_line")
  bind("M-g M-g", "goto_line")
  bind("C-l", "recenter")
  bind("M-{", "backward_paragraph")
  bind("M-}", "forward_paragraph")
  bind("M-,", "jump_back")
  bind("C-]", "matching_bracket")

  -- Arrows + Shift-selection preserved.
  for _, m in ipairs {
    { "right", "forward_char" }, { "left", "backward_char" },
    { "down", "next_line" }, { "up", "previous_line" },
    { "home", "line_start" }, { "end", "line_end" },
    { "pageup", "page_up" }, { "pagedown", "page_down" },
    { "C-right", "forward_word" }, { "C-left", "backward_word" },
    { "C-home", "buffer_start" }, { "C-end", "buffer_end" },
  } do
    bind(m[1], m[2])
    bind(keymap.normalize("S-" .. m[1]), m[2])
  end

  -- Editing & indentation.
  bind("enter", "newline_and_indent")
  bind("S-enter", "newline_and_indent")
  bind("C-m", "newline_and_indent")
  bind("C-j", "newline_and_indent")
  bind("tab", "indent")
  bind("S-tab", "dedent")
  bind("backspace", "delete_backward")
  bind("S-backspace", "delete_backward")
  bind("delete", "delete_forward")
  bind("S-delete", "delete_forward")
  bind("C-d", "delete_forward")
  bind("C-o", "open_line")
  bind("M-^", "join_line")
  bind("M-up", "move_line_up")
  bind("M-down", "move_line_down")

  -- Indentation & comments.
  bind("C-M-\\", "indent_region")
  bind("C-x tab", "indent_rigidly")
  bind("M-;", "comment_dwim")
  bind("C-x C-;", "comment_line")

  -- Region.
  bind("C-space", "set_mark")
  bind("C-x C-space", "pop_global_mark")
  bind("C-x C-x", "exchange_point_and_mark")
  bind("C-x h", "select_all")

  -- Kill / yank / word.
  bind("C-w", "kill_region")
  bind("M-w", "copy_region")
  bind("C-y", "paste")
  bind("M-y", "yank_pop")
  bind("C-k", "kill_line")
  bind("C-S-backspace", "kill_whole_line")
  bind("M-d", "kill_word")
  bind("M-backspace", "backward_kill_word")
  bind("C-backspace", "backward_kill_word")
  bind("C-delete", "kill_word")
  bind("M-u", "upcase_word")
  bind("M-l", "downcase_word")
  bind("M-c", "capitalize_word")

  -- Dynamic abbreviation.
  bind("M-/", "dabbrev_expand")
  bind("C-M-/", "dabbrev_completion")

  -- Undo.
  bind("C-/", "undo")
  bind("C-_", "undo")
  bind("C-x u", "undo")
  bind("C-?", "redo")
  bind("M-_", "redo")

  -- Search.
  bind("C-s", "isearch_forward")
  bind("C-r", "isearch_backward")
  bind("M-%", "query_replace")
  bind("C-M-s", "isearch_forward_pattern")
  bind("C-M-r", "isearch_backward_pattern")
  bind("C-M-%", "query_replace_pattern")
  bind("M-s .", "isearch_symbol_at_point")
  bind("M-s o", "occur")

  -- Files & buffers.
  bind("C-x C-f", "open_file")
  bind("C-x 4 f", "find_file_other_window")
  bind("C-x C-s", "save")
  bind("C-x C-w", "save_as")
  bind("C-x b", "switch_to_buffer")
  bind("C-x 4 b", "switch_to_buffer_other_window")
  bind("C-x k", "kill_buffer")
  bind("C-x C-q", "read_only_mode")
  bind("C-x C-c", "quit")
  bind("C-x C-b", "list_buffers")
  bind("C-x d", "dired")
  bind("C-x C-j", "dired_jump")
  bind("C-x 4 d", "dired_other_window")

  -- Windows (commands defined in Phase 2 Track A).
  bind("C-x 2", "split_window_below")
  bind("C-x 3", "split_window_right")
  bind("C-x o", "other_window")
  bind("C-x 0", "delete_window")
  bind("C-x 1", "delete_other_windows")
  bind("C-M-v", "scroll_other_window")

  -- Font zoom.
  bind("C-x C-+", "text_scale_increase")
  bind("C-x C-=", "text_scale_increase")
  bind("C-x C--", "text_scale_decrease")
  bind("C-x C-0", "text_scale_reset")

  -- Prefix, M-x, quit & help.
  bind("C-u", "universal_argument")
  for digit = 0, 9 do bind("M-" .. digit, "digit_argument") end
  bind("M--", "negative_argument")
  bind("M-x", "execute_extended_command")
  bind("C-g", "keyboard_quit")
  bind("escape", "keyboard_quit")
  bind("C-h k", "describe_key")
  bind("C-h f", "describe_function")
  bind("C-h v", "describe_variable")
  bind("C-h b", "describe_bindings")
  bind("C-h m", "describe_mode")
  bind("C-h w", "where_is")
  bind("C-h a", "apropos_command")
  bind("C-h l", "view_lossage")
  bind("C-h e", "view_messages")

  -- Live Lua eval.
  bind("M-:", "eval_expression")
  bind("C-x C-e", "eval_last_sexp")

  -- Keyboard macros.
  bind("f3", "start_macro_or_insert_counter")
  bind("f4", "end_or_call_macro")
  bind("C-x (", "start_kbd_macro")
  bind("C-x )", "end_kbd_macro")
  bind("C-x e", "call_last_kbd_macro")
  bind("C-x C-k n", "name_last_kbd_macro")
  bind("C-x C-k r", "apply_macro_to_region_lines")

  -- Registers & bookmarks.
  bind("C-x r space", "point_to_register")
  bind("C-x r j", "jump_to_register")
  bind("C-x r s", "copy_to_register")
  bind("C-x r i", "insert_register")
  bind("C-x r w", "window_configuration_to_register")
  bind("C-x r n", "number_to_register")
  bind("C-x r +", "increment_register")
  bind("C-x r m", "bookmark_set")
  bind("C-x r b", "bookmark_jump")
  bind("C-x r l", "list_bookmarks")

  -- Rectangles.
  bind("C-x space", "rectangle_mark_mode")
  bind("C-x r k", "kill_rectangle")
  bind("C-x r d", "delete_rectangle")
  bind("C-x r y", "yank_rectangle")
  bind("C-x r t", "string_rectangle")
  bind("C-x r o", "open_rectangle")
  bind("C-x r c", "clear_rectangle")
  bind("C-x r M-w", "copy_rectangle_as_kill")
  bind("C-x r S-n", "rectangle_number_lines")

  -- Kill ring.
  bind("C-M-w", "append_next_kill")
end

return M
