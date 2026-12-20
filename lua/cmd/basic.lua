-- cmd.basic: 0.1 editing, motion, selection and undo commands.
-- SKELETON (wave 3, slice "edit"): replace the implementation, keep the API.
--
-- Commands (name -> default keys). Motion commands extend the selection when the
-- triggering key had Shift (keymap.shift_held()), so each is bound with and without S-.
--   self_insert(text)  TEXT events       replaces an active selection
--   newline            enter
--   insert_tab         tab
--   delete_backward    backspace         deletes the selection if active, else one character
--   delete_forward     delete            idem, forward
--   forward_char       right / S-right   backward_char  left / S-left    (UTF-8 aware)
--   next_line          down / S-down     previous_line  up / S-up        (goal column)
--   line_start         home / S-home     line_end       end / S-end
--   page_down          pagedown / S-pagedown            page_up  pageup / S-pageup
--   buffer_start       C-home / C-S-home buffer_end     C-end / C-S-end
--   select_all         C-a
--   keyboard_quit      C-g / escape      clears the selection and the echo line
--   undo               C-z               redo  C-S-z / C-y
-- M.bind(map) binds the keys above.
local M = {}

function M.bind(map) end

return M
