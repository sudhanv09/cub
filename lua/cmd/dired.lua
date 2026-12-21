-- cmd.dired: Dired browse commands, entry points and the "dired-mode" major mode + keymap.
--
-- Frozen interface (0.4 contract):
--   modes.define_major("dired-mode", { label = "Dired", keymap = M.map, ... })
--   Entry points: dired (prompt for a directory, Tab completion), dired_jump (current file's
--     directory, point on it), dired_other_window; find-file and `cub DIR` on a directory open
--     dired (cmd/files.lua calls require("dired").open + window.set_buffer)
--   Commands (bound in M.map, see WORKING.md "Browse"): dired_next_line, dired_previous_line,
--     dired_find_file, dired_find_file_other_window, dired_display_file, dired_view_file,
--     dired_up_directory, dired_goto_file, dired_next_dirline, dired_prev_dirline, dired_revert,
--     dired_mark, dired_unmark, dired_unmark_all_marks, dired_unmark_backward, dired_toggle_marks,
--     dired_mark_directories, dired_mark_executables, dired_mark_symlinks, dired_mark_files_regexp,
--     dired_change_marks, dired_flag_file_deletion, dired_flag_backup_files,
--     dired_flag_auto_save_files, dired_do_flagged_delete, dired_do_delete, dired_do_copy,
--     dired_do_rename, dired_create_directory, dired_do_chmod, dired_do_symlink, dired_do_touch,
--     dired_copy_filename_as_kill, dired_do_kill_lines, dired_show_file_type, dired_sort_toggle,
--     dired_hide_details_mode, dired_toggle_hidden, quit_window (q)
--   C-x C-q in M.map runs "wdired_change_to_wdired_mode" (cmd/wdired.lua)
--   Vars: dired_recursive_delete ("ask"|"always"|"never"), dired_kill_on_open
--   File operations go through lua/fileops.lua; listing state through lua/dired.lua.
local M = {}

return M
