-- bindings: loads all command modules and applies the active keybinding preset
-- ("emacs" by default, or "cua"). Adding a command module is one line in MODULES
-- (and one in src/lua_embed.c3).
local keymap = require "keymap"

local MODULES = {
  "cmd.basic",   -- typing, deletion, motion, selection, region, undo/redo
  "cmd.indent",  -- newline_and_indent, indent, dedent, save hooks
  "cmd.kill",    -- copy / cut / paste, kill_region, copy_region, kill ring
  "cmd.word",    -- word motion, kills, case
  "cmd.dabbrev", -- dynamic abbreviation (M-/, C-M-/)
  "completion_popup", -- completions at the cursor while typing (C-M-i)
  "cmd.line",    -- line editing
  "cmd.search",  -- search, query-replace
  "cmd.hi_lock", -- persistent highlights (M-s h)
  "cmd.hl_todo",  -- TODO, FIXME in comments
  "cmd.merge",    -- merge conflicts (merge_mode)
  "cmd.nav",     -- go to line, brackets, paragraphs, mark ring, recenter
  "cmd.files",   -- save, save as, open, revert, autosave, quit
  "cmd.project", -- project roots, switching, project buffers and files (C-x p)
  "cmd.buffers", -- multi-buffer switching, killing, *Messages*, read-only
  "cmd.windows", -- splits, window focus, scroll-other-window
  "cmd.fonts",   -- set_font
  "cmd.help",    -- M-x, help-mode, describe-*, where-is, apropos, lossage, list-buffers
  "cmd.eval",    -- live Lua eval, result formatting, reload_init
  "cmd.tutorial", -- C-h t tutorial and initial *scratch* text
  "cmd.dired",   -- Dired browse commands, dired-mode
  "cmd.dired_tools", -- Dired: shell commands, diff, compress, search and replace
  "cmd.pairs",
  "cmd.comment",
  "cmd.text",
  "cmd.scroll_modes", -- scroll policy, follow/scroll-all, ruler, whitespace
  "cmd.sexp",
  "cmd.occur",
  "cmd.doc_edit",
  "cmd.doc_looks", -- hidden markers and bullets in Org and Markdown
  "cmd.org_todo",
  "cmd.org_agenda", -- the agenda and todo list (C-c a)
  "cmd.org_refile", -- moving headings to other files, the archive
  "cmd.search_lines",
  "cmd.grep",    -- rg and fd (M-s r, M-s f)
  "cmd.compile",  -- shell commands and their places (C-c c)
  "terminal",    -- programs in a terminal (C-c t)
  "cmd.notes",   -- Denote-style notes (C-c n)
  "cmd.macro",
  "cmd.register",
  "cmd.rect",
  "cmd.themes",  -- load_theme
  "cmd.file_ops",
  "cmd.wdired",  -- editable Dired file names
  "cmd.wrap",    -- soft wrap visual-line-mode
  "cmd.variable_pitch", -- variable_pitch_mode (proportional views)
  "cmd.vcs",     -- Git and jj: status, commit, pull, push
  "cmd.vcs_log", -- Git and jj: history and commit views
  "cmd.vcs_branches", -- Git and jj: switch and create branches/bookmarks
  "cmd.vcs_marks", -- added, changed and removed lines beside the text
  "cmd.vcs_blame", -- blame column per line
  "cmd.dired_vcs", -- Git and jj status column in Dired
  "fold",        -- code folding with provider interface
  "narrow",      -- narrowing (C-x n n / C-x n w)
  "cmd.tabs",    -- tabs and the tab bar
  "winner",      -- undo and redo of window layouts
  "lsp",         -- language servers (lsp_info, lsp_restart, lsp_stop, lsp_answer)
  "lsp.completion", -- what language servers offer, in the completion popup
  "lsp.diagnostics", -- underlines, counts, next/previous and lists
  "lsp.navigate",    -- definition, references, symbols
  "lsp.hover",       -- documentation popup, signature help
  "lsp.refactor",    -- rename, code actions, format
}

for _, name in ipairs(MODULES) do
  require(name)
end

require "which_key"
require "actions"

local PRESETS = {
  emacs = "keys.emacs",
  cua = "keys.cua",
}

local M = { modules = MODULES, active = nil }

function M.apply(scheme)
  scheme = scheme or "emacs"
  local mod_name = PRESETS[scheme]
  if not mod_name then
    error("unknown keybinding scheme: " .. tostring(scheme), 2)
  end
  keymap.preset.keys = {}
  require(mod_name).apply(keymap.preset)
  M.active = scheme
end

M.apply("emacs")

return M
