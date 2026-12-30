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
  bind("M-r", "move_to_window_line")
  bind("M-{", "backward_paragraph")
  bind("M-}", "forward_paragraph")
  bind("M-,", "jump_back")
  bind("C-x C-/", "goto_last_change")
  bind("M-g ;", "goto_last_change")
  bind("C-x C-?", "goto_last_change_reverse")
  bind("M-g :", "goto_last_change_reverse")
  bind("C-M-,", "jump_forward")

  -- Language servers: everything under C-c l (which-key lists it), the frequent
  -- commands on keys of their own too.
  bind("M-.", "lsp_definition")
  bind("M-?", "lsp_references")
  bind("M-g n", "lsp_next_diagnostic")
  bind("M-g p", "lsp_previous_diagnostic")
  bind("C-c c", "compile")
  bind("C-c t", "terminal")
  bind("C-c S-t", "new_terminal")
  bind("M-g M-n", "next_error")
  bind("M-g M-p", "previous_error")
  bind("C-x `", "next_error")
  bind("M-g d", "lsp_search_diagnostics")
  bind("M-g i", "lsp_symbols")
  bind("C-c l d", "lsp_definition")
  bind("C-c l x", "lsp_references")
  bind("C-c l S-d", "lsp_declaration")
  bind("C-c l i", "lsp_implementation")
  bind("C-c l t", "lsp_type_definition")
  bind("C-c l h", "lsp_hover")
  bind("C-c l s", "lsp_symbols")
  bind("C-c l S-s", "lsp_workspace_symbols")
  bind("C-c l r", "lsp_rename")
  bind("C-c l a", "lsp_code_action")
  bind("C-c l f", "lsp_format")
  bind("C-c l n", "lsp_next_diagnostic")
  bind("C-c l p", "lsp_previous_diagnostic")
  bind("C-c l g", "lsp_search_diagnostics")
  bind("C-c l e", "lsp_diagnostics")
  bind("C-c l S-e", "lsp_project_diagnostics")
  bind("C-c l S-i", "lsp_info")
  bind("C-c l S-r", "lsp_restart")
  bind("C-c l q", "lsp_stop")
  bind("C-c l y", "lsp_answer")
  bind("C-]", "matching_bracket")
  bind("M-m", "back_to_indentation")
  bind("C-M-f", "forward_sexp")
  bind("C-M-b", "backward_sexp")
  bind("C-M-u", "backward_up_list")
  bind("C-M-d", "down_list")
  bind("C-M-space", "mark_sexp")
  bind("C-=", "expand_region")
  bind("C--", "contract_region")
  bind("M-@", "mark_word")
  bind("M-h", "mark_paragraph")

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
  bind("M-space", "cycle_spacing")
  bind("M-\\", "delete_horizontal_space")
  bind("C-x C-o", "delete_blank_lines")
  bind("C-t", "transpose_chars")
  bind("M-t", "transpose_words")
  bind("C-x C-t", "transpose_lines")
  bind("M-z", "zap_to_char")
  bind("C-q", "quoted_insert")
  bind("C-x z", "repeat")
  bind("C-M-k", "kill_sexp")
  bind("M-q", "fill_paragraph")
  bind("C-x =", "what_cursor_position")
  bind("M-=", "count_words")
  bind("C-x 8 enter", "insert_char")
  bind("M-(", "insert_parentheses")
  bind("C-c s c", "change_pair")
  bind("C-c s d", "delete_pair")
  bind("C-c s w", "wrap_pair")
  -- Structural editing: paredit's keys, and all of them under C-c s.
  for _, m in ipairs {
    { ")", "slurp_forward" }, { "(", "slurp_backward" },
    { "}", "barf_forward" }, { "{", "barf_backward" },
  } do
    bind("C-" .. m[1], m[2])
    bind("C-c s " .. m[1], m[2])
  end
  bind("M-S-s", "split_sexp")
  bind("M-S-j", "join_sexps")
  bind("C-c s s", "split_sexp")
  bind("C-c s j", "join_sexps")
  bind("C-c s r", "raise_sexp")
  bind("C-M-t", "transpose_sexps")

  -- Indentation & comments.
  bind("C-M-\\", "indent_region")
  bind("C-x tab", "indent_rigidly")
  bind("M-;", "comment_dwim")
  bind("C-x C-;", "comment_line")

  -- Code folding.
  bind("C-c f f", "fold_toggle")
  bind("C-c tab", "fold_toggle")
  -- The agenda.
  bind("C-c a a", "org_agenda")
  bind("C-c a t", "org_todo_list")
  -- Notes (Denote-style names): everything under C-c n.
  bind("C-c n n", "notes_new")
  bind("C-c n j", "notes_journal")
  bind("C-c n f", "notes_find")
  bind("C-c n s", "notes_search")
  bind("C-c n l", "notes_insert_link")
  bind("C-c n r", "notes_rename")
  bind("C-c n u", "notes_update_name")
  bind("C-c n c", "notes_capture")
  bind("C-c n b", "notes_backlinks")
  bind("C-c f c", "fold_close")
  bind("C-c f o", "fold_open")
  bind("C-c f S-m", "fold_close_all")
  bind("C-c f S-r", "fold_open_all")

  -- Region.
  bind("C-space", "set_mark")
  bind("C-x C-space", "pop_global_mark")
  bind("C-x C-x", "exchange_point_and_mark")
  bind("C-x h", "select_all")

  -- Narrowing.
  bind("C-x n n", "narrow_to_region")
  bind("C-x n w", "widen")

  -- Kill / yank / word.
  bind("C-w", "kill_region")
  bind("M-w", "copy_region")
  bind("C-y", "paste")
  bind("M-y", "yank_pop")
  bind("C-x C-u", "upcase_region")
  bind("C-x C-l", "downcase_region")
  bind("C-k", "kill_line")
  bind("C-S-backspace", "kill_whole_line")
  bind("M-d", "kill_word")
  bind("M-backspace", "backward_kill_word")
  bind("C-backspace", "backward_kill_word")
  bind("C-delete", "kill_word")
  bind("M-u", "upcase_word")
  bind("M-l", "downcase_word")
  bind("M-c", "capitalize_word")

  -- Completion popup (opens by itself while typing).
  bind("C-M-i", "complete_at_point")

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
  bind("M-s l", "search_lines")
  bind("M-s S-l", "search_lines_all")
  bind("M-s r", "search_files")
  bind("M-s f", "find_file_in_project")
  bind("M-s h .", "highlight_symbol_at_point")
  bind("M-s h n", "highlight_next_occurrence")
  bind("M-s h p", "highlight_previous_occurrence")
  bind("M-s h r", "highlight_pattern")
  bind("M-s h u", "unhighlight_pattern")

  -- Files & buffers.
  bind("C-x C-f", "open_file")
  bind("C-x 4 f", "find_file_other_window")
  bind("C-x C-s", "save")
  bind("C-x C-w", "save_as")
  bind("C-x b", "switch_to_buffer")
  bind("C-x 4 b", "switch_to_buffer_other_window")
  bind("C-x 4 0", "kill_buffer_and_window")
  bind("C-x 4 4", "other_window_prefix")
  bind("C-x k", "kill_buffer")
  bind("C-x right", "next_buffer")
  bind("C-x left", "previous_buffer")
  bind("C-x i", "insert_file")
  bind("C-x C-v", "find_alternate_file")
  bind("C-x C-r", "recent_files")
  bind("C-x C-q", "read_only_mode")
  bind("C-x C-c", "quit")
  bind("C-x C-b", "list_buffers")
  bind("C-x d", "dired")
  bind("C-x C-j", "dired_jump")
  bind("C-x g", "vcs_status")
  bind("C-x v l", "vcs_history")
  bind("C-x v f", "vcs_file_history")
  bind("C-x v b", "vcs_switch")
  bind("C-x v c", "vcs_create_branch")
  bind("C-x v n", "vcs_next_change")
  bind("C-x v p", "vcs_previous_change")
  bind("C-x v d", "vcs_show_change")
  bind("C-x v r", "vcs_revert_change")
  bind("C-x v g", "vcs_blame")
  bind("C-x v m", "vcs_blame_message")
  bind("C-x v <", "vcs_blame_before_commit")
  bind("C-x v >", "vcs_blame_back")
  bind("C-x 4 d", "dired_other_window")

  -- Projects.
  bind("C-x p p", "project_switch")
  bind("C-x p b", "project_buffer")
  bind("C-x p d", "project_dired")
  bind("C-x p k", "project_kill_buffers")
  bind("C-x p f", "find_file_in_project")
  bind("C-x p t", "project_open_terminal")

  -- Saving several files.
  bind("C-x s", "save_some_buffers")

  -- Windows (commands defined in Phase 2 Track A).
  bind("C-x 2", "split_window_below")
  bind("C-x 3", "split_window_right")
  bind("C-x o", "other_window")
  bind("C-x 0", "delete_window")
  bind("C-x 1", "delete_other_windows")
  bind("C-x 4 s", "window_swap")
  bind("C-x 4 t", "transpose_frame")
  bind("C-x C-left", "windmove_left")
  bind("C-x C-right", "windmove_right")
  bind("C-x C-up", "windmove_up")
  bind("C-x C-down", "windmove_down")
  bind("C-x ^", "enlarge_window")
  bind("C-x }", "enlarge_window_horizontally")
  bind("C-x {", "shrink_window_horizontally")
  bind("C-x -", "shrink_window_if_larger_than_buffer")
  bind("C-x +", "balance_windows")
  bind("C-c left", "winner_undo")
  bind("C-c right", "winner_redo")

  -- Tabs.
  bind("C-x t 2", "tab_new")
  bind("C-x t 0", "tab_close")
  bind("C-x t 1", "tab_close_others")
  bind("C-x t o", "tab_next")
  bind("C-x t S-o", "tab_previous")
  bind("C-x t r", "tab_rename")
  bind("C-x t b", "switch_to_buffer_other_tab")
  bind("C-x t f", "find_file_other_tab")
  bind("C-tab", "tab_next")
  bind("C-S-tab", "tab_previous")
  bind("C-M-v", "scroll_other_window")
  bind("C-M-S-v", "scroll_other_window_down")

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
  bind("C-.", "actions_at_point")
  bind("C-g", "keyboard_quit")
  bind("escape", "keyboard_quit")
  bind("C-h t", "help_with_tutorial")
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
  bind("f11", "toggle_fullscreen")
end

return M
