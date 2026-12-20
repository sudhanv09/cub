-- cmd.word: word motion, word kills and case changes (D5).
-- SKELETON (wave 4, slice "kill"): replace the implementation, keep the API.
-- A word is a run of characters for which config.word_char(ch) is true.
--
-- Commands (motion extends the selection when Shift is held, like cmd.basic)
--   forward_word         C-right / C-S-right   to the end of the next word
--   backward_word        C-left / C-S-left     to the start of the previous word
--   kill_word            C-delete              kills to the end of the next word (kill ring)
--   backward_kill_word   C-backspace           kills to the start of the previous word
--   upcase_word          M-u                   upper-cases from point to the end of the next
--   downcase_word        M-l                   word (ASCII letters only) and moves past it
--   capitalize_word      M-c
-- M.bind(map)
local M = {}

function M.bind(map) end

return M
