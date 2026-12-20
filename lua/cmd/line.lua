-- cmd.line: line editing (D7).
-- SKELETON (wave 4, slice "kill"): replace the implementation, keep the API.
--
-- Commands
--   kill_line            C-k        kills to the end of the line; at the end of a line kills
--                                   the newline; consecutive kills append in the kill ring
--   kill_whole_line      C-S-k      kills the whole line including its newline
--   duplicate_line       C-S-d      duplicates the line (or the selected text) below
--   move_line_up         M-up       moves the line (or the lines touched by the selection)
--   move_line_down       M-down     up/down one line, keeping point's column
--   join_line            C-j        joins the next line onto this one with a single space
--                                   (leading whitespace of the next line removed)
--   open_line_below      C-enter    new empty line below, point on it
--   open_line_above      C-S-enter  new empty line above, point on it
-- M.bind(map)
local M = {}

function M.bind(map) end

return M
