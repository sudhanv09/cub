-- projectile.needs: private cub modules used by projectile.
-- Each entry here is a candidate for the public cub.* API (see WORKING.md).
local core = require "core"
local project = require "project"
local state = require "state"
local tabs = require "tabs"
local preview = require "preview"
local minibuffer = require "minibuffer"
local vcs = require "vcs"
local files = require "cmd.files"
local dired = require "cmd.dired"
local grep = require "cmd.grep"
local vcs_status = require "cmd.vcs"
local vcs_log = require "cmd.vcs_log"

local M = {}

-- Project detection, known-projects list, and streaming file source.
M.project = project

-- The shared "which project?" prompt.
M.ask_root = require("cmd.project").ask_root

-- Persistent state under $XDG_STATE_HOME/cub/<name> (atomic, multi-process merge, locks).
M.state = state

-- Tab management (each tab wraps a window frame).
M.tabs = tabs

-- Live preview in minibuffer prompts.
M.preview = preview

-- Whether a prompt is open (a preview may stand in a window then).
M.minibuffer = minibuffer

-- Visiting files and opening directories with hooks and recovery.
M.visit = files.visit
M.open_dir = dired.open_dir

-- Whether a Dired buffer holds renames that were not applied.
M.renaming = require("cmd.wdired").pending

-- Recognizing repositories and reopening their status and history views.
M.vcs_detect = vcs.detect
M.status_view = vcs_status.status_view
M.history_view = vcs_log.history_view

-- Streaming ripgrep search in an arbitrary directory.
M.rg = grep.search

-- Filesystem inspection for project discovery and validating saved paths.
M.stat = core.file.stat
M.list_dir = core.file.list
M.realpath = core.file.realpath

return M
