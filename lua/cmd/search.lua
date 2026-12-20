-- cmd.search: incremental search (0.1 behavior).
-- SKELETON (wave 3, slice "files"): replace the implementation, keep the API.
-- Wave 4 (D8) adds backward search, smart case, highlights and query-replace here.
--
-- Commands
--   search  C-f   prompt "find: "; every change searches forward from where the search
--                 started, wrapping to the buffer start; a match is selected (mark at its
--                 start, point at its end); a miss shows the prompt as an error. Enter or C-f
--                 jumps to the next match after the current one; Escape / C-g end the search
--                 keeping the current match selected.
-- M.bind(map)
local M = {}

function M.bind(map) end

return M
