-- cmd.indent: indentation (D6). Listed after cmd.basic in bindings, so its Enter and
-- Tab bindings replace cmd.basic's.
-- SKELETON (wave 4, slice "indent"): replace the implementation, keep the API.
-- Settings: config.indent_width, config.indent_with_tabs, config.trim_trailing_whitespace,
-- config.ensure_final_newline (tab stops themselves are config.ui.tab_width, rendered by C3).
--
-- Commands
--   newline_and_indent   enter      newline, then the previous line's leading whitespace
--   indent               tab        with a selection: indent every touched line by one unit;
--                                   without: insert one indent unit at point (spaces up to
--                                   the next multiple of indent_width, or '\t')
--   dedent               S-tab      remove up to one indent unit from the line / selected lines
-- before_save hooks (installed by this module): trim trailing whitespace and/or ensure a
-- final newline when the settings are on; each save stays one undo step.
-- M.bind(map)
local M = {}

function M.bind(map) end

return M
