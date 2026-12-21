-- cmd.wdired: edit file names of a Dired buffer as text (C-x C-q), apply on C-c C-c.
--
-- Frozen interface (0.4 contract):
--   Commands
--     wdired_change_to_wdired_mode   (bound by dired-mode to C-x C-q) makes the name ranges
--                                    editable, protects everything else (edit.protect), switches
--                                    the buffer to "wdired-mode"
--     wdired_finish_edit             C-c C-c / C-x C-s / C-x C-q: builds the plan, refuses on
--                                    conflicts (echo + point on the first bad line), confirms when
--                                    dired_confirm_renames, runs it, returns to dired-mode, refreshes
--     wdired_abort_changes           C-c C-k / C-c ESC: restores the listing, back to dired-mode
--   wdired.plan(buf) -> plan, conflicts
--     plan: array of { op = "rename" | "retarget", from, to, line }   (retarget: symlink target)
--     conflicts: array of { line, message }
--   Hook "dired_before_apply"(plan) may return false (cancel) or a replacement plan;
--   "dired_after_apply"(results) results: array of { op, from, to, ok, err }
--   Vars: dired_confirm_renames (default true)
--   Faces: wdired_edited
local M = {}

return M
