-- cmd.tutorial: the C-h t hands-on tutorial and the initial *scratch* buffer text.
--
-- Commands (bound in keymap presets, not here)
--   help_with_tutorial   C-h t   open a writable *Tutorial* buffer with a fresh guide;
--                                if the buffer has unsaved changes, confirm before
--                                replacing it (answering no shows the existing copy)
-- Variable
--   initial_scratch_message   text inserted into the initial *scratch* buffer before
--                             startup hooks run; nil, false or "" disables the text
-- API
--   tutorial.scratch_text() -> string|nil   the text a fresh *scratch* gets, from the
--                                           current initial_scratch_message value
--   tutorial.init_scratch(buf)              fill an untouched empty *scratch* with the
--                                           message and lua-mode (no-op headless)
-- The tutorial text is built when the command runs, looking up the active bindings of the
-- commands it mentions with keymap.where_is, so CUA and user rebindings are reflected.
-- ---------------------------------------------------------------------------
local core = require "core"
local commands = require "commands"
local buffer = require "buffer"
local window = require "window"
local edit = require "edit"
local undo = require "undo"
local modes = require "modes"
local keymap = require "keymap"
local prompt = require "prompt"
local vars = require "vars"

local M = {}

local TUTORIAL_BUF_NAME = "*Tutorial*"

local DEFAULT_SCRATCH_MESSAGE = table.concat({
  "-- Welcome to cub. This buffer is for Lua scratch work.",
  "-- M-x runs a command by name; C-x C-f opens a file; C-h t opens the tutorial.",
  "-- M-: evaluates a Lua expression; C-x C-e evaluates the code before point on this line.",
  "-- Type an expression below, put point at its end, and press C-x C-e.",
  "",
}, "\n")

vars.define("initial_scratch_message", {
  default = DEFAULT_SCRATCH_MESSAGE,
  validate = function(v)
    if v == nil or v == false or v == "" then return true end
    if type(v) ~= "string" then return nil, "must be a string, false or nil" end
    return true
  end,
  doc = "Text placed in the initial *scratch* buffer; false, nil or empty disables the text.",
})

function M.scratch_text()
  local msg = vars.get("initial_scratch_message")
  if msg == nil or msg == false or msg == "" then return nil end
  if type(msg) ~= "string" then return nil end
  return msg
end

-- Fills an untouched startup *scratch* buffer. Batch mode leaves it empty for tests.
function M.init_scratch(buf)
  if core.sys.headless() then return false end
  if not buf or buf.name ~= "*scratch*" or buf.path then return false end
  if buf:len() ~= 0 or buf:is_dirty() then return false end
  local text = M.scratch_text()
  if text then
    edit.replace(buf, 0, buf:len(), text, { undo = false, force = true })
    undo.reset(buf)
  end
  if buf.major_mode ~= "lua-mode" then modes.set_major(buf, "lua-mode") end
  return true
end

---------------------------------------------------------------------------
-- Tutorial text
---------------------------------------------------------------------------

-- Shortest active binding of cmd in buf, or nil.
local function binding_of(cmd, buf)
  local keys = keymap.where_is(cmd, buf)
  local best
  for i = 1, #keys do
    local k = keys[i]
    if not best or #k < #best then best = k end
  end
  return best
end

-- First bound command among cmds, else fallback (default "M-x <first command>").
local function key_for(buf, cmds, fallback)
  for i = 1, #cmds do
    local k = binding_of(cmds[i], buf)
    if k then return k end
  end
  return fallback or ("M-x " .. cmds[1])
end

local function build_text(buf)
  local function k(cmd, fallback)
    return key_for(buf, { cmd }, fallback)
  end
  local function kany(cmds, fallback)
    return key_for(buf, cmds, fallback)
  end

  local fwd = k("forward_char")
  local back = k("backward_char")
  local down = k("next_line")
  local up = k("previous_line")
  local bol = k("line_start")
  local eol = k("line_end")
  local word_fwd = k("forward_word")
  local word_back = k("backward_word")
  local buf_start = k("buffer_start")
  local buf_end = k("buffer_end")
  local page_down = k("page_down")
  local page_up = k("page_up")

  local set_mark = k("set_mark")
  local exchange = k("exchange_point_and_mark")
  local select_all = k("select_all")
  local kill_region = kany({ "kill_region", "cut" })
  local copy_region = kany({ "copy_region", "copy" })
  local paste = k("paste")
  local yank_pop = k("yank_pop")
  local kill_line = k("kill_line")
  local kill_word = k("kill_word")
  local kill_line_end = k("kill_whole_line")

  local undo_key = k("undo")
  local redo_key = k("redo")

  local search = kany({ "search", "isearch_forward" })
  local search_back = k("isearch_backward")
  local query_replace = k("query_replace")
  local cancel = k("keyboard_quit")

  local open_file = k("open_file")
  local save = k("save")
  local save_as = k("save_as")
  local switch_buffer = k("switch_to_buffer")
  local list_buffers = k("list_buffers")
  local kill_buffer = k("kill_buffer")

  local split_below = k("split_window_below")
  local split_right = k("split_window_right")
  local other_window = k("other_window")
  local delete_window = k("delete_window")
  local delete_others = k("delete_other_windows")

  local execute_extended = k("execute_extended_command", "M-x")
  local tutorial_key = k("help_with_tutorial")
  local describe_key = k("describe_key")
  local describe_function = k("describe_function")
  local describe_variable = k("describe_variable")
  local describe_bindings = k("describe_bindings")
  local describe_mode = k("describe_mode")
  local where_is = k("where_is")
  local apropos = k("apropos_command")
  local view_lossage = k("view_lossage")

  local lines = {
    "Cub Tutorial",
    "============",
    "",
    "Welcome to cub. This is a writable copy of the tutorial: type in it, edit it,",
    "and experiment freely. Opening the tutorial again with " .. tutorial_key .. " gives",
    "you a fresh copy after asking before discarding your changes. The key names",
    "below come from your active keymap when the tutorial opened.",
    "",
    "Moving around",
    "-------------",
    "",
    "Move by characters with " .. fwd .. " and " .. back .. ", or with the arrow keys.",
    "Move by lines with " .. down .. " and " .. up .. ", and by words with " .. word_fwd .. " and " .. word_back .. ".",
    "Press " .. bol .. " to reach the start of the line and " .. eol .. " for the end.",
    "Use " .. buf_start .. " for the start of the buffer and " .. buf_end .. " for the end.",
    "Page through long text with " .. page_down .. " and " .. page_up .. ".",
    "",
    "Practice line: the quick brown fox jumps over the lazy dog.",
    "Practice line: move to the end, then to the start, then one word at a time.",
    "",
    "Marking a region",
    "----------------",
    "",
    "Hold Shift while moving with the arrow keys to start a selection, or put point",
    "where the region begins, press " .. set_mark .. ", then move to the other end.",
    "The text between point and mark is the selection. " .. exchange .. " swaps them,",
    "and " .. select_all .. " selects the whole buffer.",
    "",
    "Practice line: select this whole line, then press " .. cancel .. " to clear the selection.",
    "Practice line: mark from the word region to the end of this sentence.",
    "",
    "Killing and yanking",
    "-------------------",
    "",
    "Kill the selection with " .. kill_region .. " and copy it with " .. copy_region .. ".",
    "Paste the most recent kill with " .. paste .. " and cycle older kills with " .. yank_pop .. ".",
    "Kill to the end of the line with " .. kill_line .. ", a whole line with " .. kill_line_end .. ",",
    "or one word forward with " .. kill_word .. ".",
    "",
    "Practice line: delete this line with " .. kill_line .. ", then bring it back with " .. paste .. ".",
    "Practice line: copy these words, move elsewhere, and paste them there.",
    "",
    "Undo",
    "----",
    "",
    "Undo the last edit with " .. undo_key .. ". Redo it again with " .. redo_key .. ".",
    "Each editing command is one undo step; repeated typing is grouped into words.",
    "",
    "Practice line: type something on this line, then undo it and redo it.",
    "Practice line: make several edits in a row and undo them one at a time.",
    "",
    "Searching",
    "---------",
    "",
    "Search forward as you type with " .. search .. ". Search backward with " .. search_back .. ".",
    "Replace text interactively with " .. query_replace .. "; answer y or n for each match.",
    "Press " .. cancel .. " to cancel a search or a prompt.",
    "",
    "Practice line: search for the word practice, then replace practice with exercise.",
    "Practice line: search backward for tutorial from the end of this buffer.",
    "",
    "Files and completion",
    "--------------------",
    "",
    "Open a file with " .. open_file .. ". The files of the directory are listed above the",
    "prompt: type parts of a name to filter them, select with Up and Down, press Enter to",
    "open, or Tab to go into a directory. For a new file press M-Enter, which takes the",
    "name exactly as typed. Save the current buffer with " .. save .. ", or save it under",
    "a new name with " .. save_as .. ".",
    "",
    "Practice: press " .. open_file .. ", type part of a path in this directory, press Tab,",
    "then press Escape to cancel the prompt without opening anything.",
    "Practice line: list a few file names here: foo.txt bar.txt notes.md.",
    "",
    "Buffers",
    "-------",
    "",
    "Switch to another buffer with " .. switch_buffer .. ". Empty input returns to the",
    "previous buffer, or type a name to create a new one. List all buffers with",
    list_buffers .. ", and kill the current buffer with " .. kill_buffer .. ".",
    "",
    "Practice: visit the *Messages* buffer and back with " .. switch_buffer .. ".",
    "Practice line: write a sentence here, switch away, and return to it.",
    "",
    "Windows",
    "-------",
    "",
    "Split the window below with " .. split_below .. " or to the right with " .. split_right .. ".",
    "Move to the other window with " .. other_window .. ". Close this window with " .. delete_window .. ",",
    "or close all other windows with " .. delete_others .. ".",
    "",
    "Practice: split the window, move between the two copies, and close the extra one.",
    "Practice line: scroll one window while staying in the other.",
    "",
    "Commands with M-x",
    "------------------",
    "",
    "Press " .. execute_extended .. " to run any command by name. Type part of a name,",
    "press Tab to complete it, and press Enter to run it. Every command in cub can be",
    "found this way, even if it has no key binding.",
    "",
    "Practice: press " .. execute_extended .. ", type about, complete it, and inspect the",
    "list of commands. Then run this tutorial again from that prompt.",
    "",
    "Help with C-h",
    "-------------",
    "",
    "Ask for help with these keys:",
    "  " .. describe_key .. "     describe a key sequence",
    "  " .. describe_function .. "  describe a command by name",
    "  " .. describe_variable .. "  describe a variable and its value",
    "  " .. describe_bindings .. "  list all active key bindings",
    "  " .. describe_mode .. "      describe the current major and minor modes",
    "  " .. where_is .. "          show the keys bound to a command",
    "  " .. apropos .. "   search commands by name or documentation",
    "  " .. view_lossage .. "     show recent keystrokes and commands",
    "",
    "Practice: press " .. describe_key .. ", then press a key from this tutorial to see",
    "what command it runs. Press " .. cancel .. " to cancel a prompt.",
    "",
    "That is the end of the tour. Edit these practice lines, try the commands above,",
    "and use " .. switch_buffer .. " whenever you want to return to your own work.",
    "",
  }
  return table.concat(lines, "\n")
end

---------------------------------------------------------------------------
-- help_with_tutorial
---------------------------------------------------------------------------

local function show_tutorial(buf, fresh)
  local win = window.display_buffer(buf, { select = true })
  if fresh and win and win.view then win.view:set_point(0) end
  return win
end

commands.define("help_with_tutorial", function()
  local orig = buffer.current()
  local buf = buffer.get(TUTORIAL_BUF_NAME)
  if buf and buf:is_dirty() then
    local replace = prompt.yes_no("Discard changes to *Tutorial*?")
    if not replace then
      show_tutorial(buf, false)
      return
    end
  end
  if not buf then
    buf = buffer.get_or_create(TUTORIAL_BUF_NAME, { special = true, read_only = false })
  end
  buf.special = true
  buf.read_only = false
  local text = build_text(orig)
  edit.replace(buf, 0, buf:len(), text, { undo = false, force = true })
  undo.reset(buf)
  if buf.major_mode ~= "fundamental-mode" then
    modes.set_major(buf, "fundamental-mode")
  end
  show_tutorial(buf, true)
end, "Open the hands-on tutorial in a writable *Tutorial* buffer")

return M
