-- cmd.nav: navigation and the mark ring (D9).
-- SKELETON (wave 4, slice "indent"): replace the implementation, keep the API.
--
-- Commands
--   goto_line           M-g        prompt "goto line: "; 1-based, clamped; bad input echoes an error
--   matching_bracket    C-]        jumps between ()[]{} pairs (point on or just after a bracket);
--                                  echo "No matching bracket" when none
--   forward_paragraph   C-down / C-S-down   to the next blank line (or buffer end)
--   backward_paragraph  C-up / C-S-up       to the previous blank line (or buffer start)
--   jump_back           M-,        pops the mark ring (echo "Mark ring empty" when empty)
--   recenter            C-l        scrolls so point's line is in the middle of the view
-- Mark ring: jumps push the position they left. A jump is any of buffer_start, buffer_end,
-- search, goto_line, matching_bracket that moved point (detect with pre/post_command hooks;
-- do not edit other modules). Ring size 16.
-- M.bind(map)
local M = {}

function M.bind(map) end

return M
