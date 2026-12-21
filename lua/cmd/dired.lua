-- cmd.dired: Dired browse commands, entry points and the "dired-mode" major mode + keymap.
--
-- Major mode: "dired-mode" (label "Dired", keymap M.map).
-- Vars: dired_recursive_delete ("ask"|"always"|"never"), dired_kill_on_open (boolean).
-- Entry points: dired, dired_other_window, dired_jump.
-- File operations go through lua/fileops.lua; listing state through lua/dired.lua.
local core = require "core"
local commands = require "commands"
local vars = require "vars"
local modes = require "modes"
local keymap = require "keymap"
local buffer = require "buffer"
local view = require "view"
local prompt = require "prompt"
local echo = require "echo"
local hooks = require "hooks"
local window = require "window"
local dired = require "dired"
local fileops = require "fileops"

local M = {}

---------------------------------------------------------------------------
-- Variables
---------------------------------------------------------------------------

vars.define("dired_recursive_delete", {
  default = "ask",
  type = { enum = { "ask", "always", "never" } },
  doc = "Whether Dired deletes non-empty directories recursively: 'ask', 'always', or 'never'.",
})

vars.define("dired_kill_on_open", {
  default = false,
  type = "boolean",
  doc = "When true, opening a directory from a Dired buffer kills the previous Dired buffer.",
})

---------------------------------------------------------------------------
-- Keymap & major mode
---------------------------------------------------------------------------

M.map = keymap.new()

modes.define_major("dired-mode", {
  label = "Dired",
  keymap = M.map,
  doc = "Major mode for browsing and operating on directories. Press Enter/e/f to open, m/u to mark, d/x/D to delete, C/R/+/M/S/T for file operations, g to refresh, C-x C-q for wdired, or q to quit.",
})

local view_ro_buffers = setmetatable({}, { __mode = "k" })

local function buffer_shown_in_window(buf, exclude_win)
  local wins = window.list()
  for i = 1, #wins do
    local w = wins[i]
    if w ~= exclude_win and not w.deleted and w.view and w.view.buf == buf then
      return true
    end
  end
  return false
end

local function restore_view_ro_if_hidden(buf)
  if not buf or buf._dired_view_restore_ro == nil then return end
  if not buf.alive then
    buf._dired_view_restore_ro = nil
    view_ro_buffers[buf] = nil
    return
  end
  if not buffer_shown_in_window(buf) then
    buf.read_only = buf._dired_view_restore_ro
    buf._dired_view_restore_ro = nil
    view_ro_buffers[buf] = nil
  end
end

local function check_all_view_ro()
  if next(view_ro_buffers) == nil then return end
  local to_check = {}
  for buf in pairs(view_ro_buffers) do
    to_check[#to_check + 1] = buf
  end
  for i = 1, #to_check do
    restore_view_ro_if_hidden(to_check[i])
  end
end

hooks.add("window_buffer_hidden", restore_view_ro_if_hidden)
hooks.add("post_command", check_all_view_ro)
hooks.add("buffer_killed", function(buf)
  if buf then
    buf._dired_view_restore_ro = nil
    view_ro_buffers[buf] = nil
  end
end)

if not commands.get("quit_window") then
  commands.define("quit_window", function()
    local cur = buffer.current()
    window.quit_window()
    if cur then restore_view_ro_if_hidden(cur) end
  end, "Quit the current window")
end

---------------------------------------------------------------------------
-- Path & completion helpers
---------------------------------------------------------------------------

local function split_path(path)
  local dir, name = path:match("^(.*/)([^/]*)$")
  if dir then return dir, name end
  return "", path
end

local function trailing_slash(dir)
  if dir == "" or dir == "/" then return dir end
  if dir:sub(-1) == "/" then return dir end
  return dir .. "/"
end

local function basename_of(dir)
  local stripped = dir:gsub("/+$", "")
  if stripped == "" then return "/" end
  return stripped:match("([^/]+)$") or stripped
end

local function parent_of(dir)
  return dired.normalize(dir .. "/..")
end

local function is_dir_entry(entry)
  return entry ~= nil and (entry.type == "dir" or entry.target_is_dir == true)
end

local function resolve_dest(base_dir, input)
  if input:sub(1, 1) == "/" or input:sub(1, 1) == "~" then
    return dired.normalize(input)
  end
  return dired.normalize(dired.join(base_dir, input))
end

local function longest_common_prefix(names)
  local prefix = names[1]
  for i = 2, #names do
    local n = names[i]
    local k = 0
    while k < #prefix and k < #n and prefix:byte(k + 1) == n:byte(k + 1) do
      k = k + 1
    end
    prefix = prefix:sub(1, k)
  end
  -- Do not stop inside a UTF-8 character.
  local first = names[1]
  while #prefix > 0 do
    local b = first:byte(#prefix + 1)
    if not b or b < 0x80 or b >= 0xC0 then break end
    prefix = prefix:sub(1, -2)
  end
  return prefix
end

local function complete_dir(text)
  local dir, name = split_path(text)
  local search_dir = (dir == "" and "." or dir)
  local names = core.file.list(search_dir)
  if not names then return text end
  local matches = {}
  for i = 1, #names do
    local n = names[i]
    if n:sub(1, #name) == name then
      local full = (search_dir == "." and n or (trailing_slash(search_dir) .. n))
      local st = core.file.stat(full)
      if st and st.is_dir then
        matches[#matches + 1] = n .. "/"
      end
    end
  end
  if #matches == 0 then return text end
  table.sort(matches)
  local completed = dir .. longest_common_prefix(matches)
  if completed == text and #matches > 1 then
    echo.show("Dired: " .. text .. "  [" .. table.concat(matches, "  ") .. "]")
  end
  return completed
end

local function make_name_completer(buf, label)
  return function(text)
    local entries = dired.entries(buf)
    local matches = {}
    for i = 1, #entries do
      local n = entries[i].name
      if n:sub(1, #text) == text then
        matches[#matches + 1] = n
      end
    end
    if #matches == 0 then return text end
    table.sort(matches)
    local completed = longest_common_prefix(matches)
    if completed == text and #matches > 1 then
      echo.show(label .. ": " .. text .. "  [" .. table.concat(matches, "  ") .. "]")
    end
    return completed
  end
end

---------------------------------------------------------------------------
-- Buffer / point / target helpers
---------------------------------------------------------------------------

local function require_dired_buf()
  local buf = buffer.current()
  if not buf or not buf.dired then
    echo.show("Not in a Dired buffer")
    return nil
  end
  return buf
end

local function current_line(buf)
  local v = view.current()
  if v and v.buf == buf then
    return buf:byte_to_line(v:point())
  end
  return buf:byte_to_line(buf.saved_point or 0)
end

local function entry_bounds(buf)
  local d = buf.dired
  if not d or not d.lines then return nil, nil end
  local last = buf:line_count() - 1
  local first_l, last_l
  for l = 2, last do
    if d.lines[l] then
      if not first_l then first_l = l end
      last_l = l
    end
  end
  return first_l, last_l
end

local function move_point_to_line(buf, line)
  if not buf or line == nil then return false end
  local s = dired.name_range(buf, line)
  local pos = s or buf:line_to_byte(line)
  buf.saved_point = pos
  local v = view.current()
  if v and v.buf == buf then
    v:set_point(pos)
  end
  return true
end

local function move_point_to_name(buf, name)
  if not name then return false end
  local line = dired.line_of(buf, name)
  if not line then return false end
  return move_point_to_line(buf, line)
end

local function ensure_point_on_entry(buf, select_name)
  if select_name and move_point_to_name(buf, select_name) then
    return
  end
  local line = current_line(buf)
  if line < 2 then
    local first_l = entry_bounds(buf)
    if first_l then
      move_point_to_line(buf, first_l)
    end
  end
end

local function step_entry_line(buf, start_line, delta)
  local first_l, last_l = entry_bounds(buf)
  if not first_l then return nil end
  local lines = buf.dired.lines
  local cur = start_line
  if cur < first_l then
    cur = first_l
    if delta > 0 then delta = delta - 1 end
  elseif cur > last_l then
    cur = last_l
    if delta < 0 then delta = delta + 1 end
  end
  local step = delta >= 0 and 1 or -1
  local remaining = math.abs(delta)
  while remaining > 0 do
    local nxt = cur + step
    while nxt >= first_l and nxt <= last_l and not lines[nxt] do
      nxt = nxt + step
    end
    if nxt < first_l or nxt > last_l then break end
    cur = nxt
    remaining = remaining - 1
  end
  return cur
end

local function describe_targets(targets)
  if #targets == 1 then
    return targets[1].name
  end
  local names = {}
  local limit = math.min(#targets, 5)
  for i = 1, limit do
    names[i] = targets[i].name
  end
  if #targets <= 5 then
    return string.format("%d files (%s)", #targets, table.concat(names, ", "))
  end
  return string.format("%d files (%s, ...)", #targets, table.concat(names, ", "))
end

local function dired_prompt_initial()
  local buf = buffer.current()
  if buf and buf.dired then
    return trailing_slash(buf.dired.dir)
  end
  if buf and buf.path then
    return split_path(buf.path)
  end
  return ""
end

local function other_dired_dir(buf)
  local cur_win = window.current()
  local wins = window.list()
  for i = 1, #wins do
    local w = wins[i]
    if w ~= cur_win and w.view and w.view.buf and w.view.buf.dired then
      return w.view.buf.dired.dir
    end
  end
  return buf.dired.dir
end

local function refresh_dir(dir)
  local b = dired.buffer_for(dir)
  if b and b.alive then
    dired.refresh(b)
  end
end

local function summarize_results(verb, count, errors)
  if #errors > 0 then
    echo.error(string.format("%s %d; %d failed: %s", verb, count, #errors, errors[1]))
  else
    echo.show(string.format("%s %d %s", verb, count, count == 1 and "entry" or "entries"))
  end
end

local function run_before_apply(plan)
  local res = hooks.run_filter("dired_before_apply", plan)
  if res == false or (type(res) == "table" and res.cancel) then return nil end
  return type(res) == "table" and res or plan
end

local function run_after_apply(results)
  pcall(hooks.run, "dired_after_apply", results)
end

local function has_dired_marks(buf)
  return buf and buf.dired and buf.dired.marks and next(buf.dired.marks) ~= nil
end

local function maybe_kill_dired(old_buf, target)
  if not old_buf or old_buf == target or not old_buf.alive then return end
  if buffer_shown_in_window(old_buf) then return end
  if has_dired_marks(old_buf) then
    if not prompt.yes_no("Dired buffer " .. old_buf.name .. " has marks; kill anyway?") then
      return
    end
  end
  buffer.kill(old_buf)
end

local function open_file_or_dir(entry, opts)
  opts = opts or {}
  if not entry then
    echo.show("No file on this line")
    return nil
  end
  if is_dir_entry(entry) then
    local dbuf, err = dired.open(entry.path)
    if not dbuf then
      echo.error(err or ("Cannot open directory: " .. entry.path))
      return nil
    end
    if opts.other_window then
      window.display_buffer(dbuf, { select = opts.select ~= false })
    else
      window.set_buffer(window.current(), dbuf)
      if opts.kill_dired or opts.kill_dired_always then
        maybe_kill_dired(opts.old_buf, dbuf)
      end
    end
    ensure_point_on_entry(dbuf)
    return dbuf
  end

  local target = buffer.find_by_path(entry.path)
  if not target then
    target = buffer.new()
    local ok, err = target:load(entry.path)
    if not ok then
      buffer.kill(target)
      echo.error("Cannot open " .. entry.path .. ": " .. tostring(err))
      return nil
    end
    hooks.run("buffer_opened", target)
  end
  if opts.read_only then
    if not target.read_only and target._dired_view_restore_ro == nil then
      target._dired_view_restore_ro = false
      view_ro_buffers[target] = true
    end
    target.read_only = true
  end
  if opts.other_window then
    window.display_buffer(target, { select = opts.select ~= false })
  else
    window.set_buffer(window.current(), target)
    if opts.kill_dired_always then
      maybe_kill_dired(opts.old_buf, target)
    end
  end
  return target
end

---------------------------------------------------------------------------
-- Public helper
---------------------------------------------------------------------------

function M.open_dir(dir, opts)
  opts = opts or {}
  local dbuf, err = dired.open(dir, opts)
  if not dbuf then
    echo.error(err or ("Cannot open directory: " .. tostring(dir)))
    return nil, err
  end
  if opts.other_window then
    window.display_buffer(dbuf, { select = opts.select_window ~= false })
  else
    window.set_buffer(window.current(), dbuf)
  end
  ensure_point_on_entry(dbuf, opts.select)
  return dbuf
end

---------------------------------------------------------------------------
-- Entry points
---------------------------------------------------------------------------

commands.define("dired", function()
  local dir = prompt.read("Dired (directory)", {
    initial = dired_prompt_initial(),
    complete = complete_dir,
  })
  if dir == nil or dir == "" then return end
  M.open_dir(dir)
end, "Open a Dired buffer for a directory")

commands.define("dired_other_window", function()
  local dir = prompt.read("Dired (directory)", {
    initial = dired_prompt_initial(),
    complete = complete_dir,
  })
  if dir == nil or dir == "" then return end
  M.open_dir(dir, { other_window = true, select_window = true })
end, "Open a Dired buffer for a directory in another window")

commands.define("dired_jump", function()
  local cur = buffer.current()
  local parent, sel
  if cur and cur.dired then
    parent = parent_of(cur.dired.dir)
    if cur.dired.dir ~= "/" then
      sel = basename_of(cur.dired.dir)
    end
  elseif cur and cur.path then
    local dir, base = split_path(cur.path)
    parent = (dir == "" and "." or dir)
    if base ~= "" then sel = base end
  else
    parent = "."
  end
  M.open_dir(parent, sel and { select = sel } or nil)
end, "Open Dired on the current file's or directory's parent directory")

---------------------------------------------------------------------------
-- Navigation commands
---------------------------------------------------------------------------

commands.define("dired_next_line", function()
  local buf = require_dired_buf()
  if not buf then return end
  local n = commands.numeric_prefix(1)
  local target = step_entry_line(buf, current_line(buf), n)
  if target then move_point_to_line(buf, target) end
end, "Move down to the next Dired entry (supports prefix argument)")

commands.define("dired_previous_line", function()
  local buf = require_dired_buf()
  if not buf then return end
  local n = commands.numeric_prefix(1)
  local target = step_entry_line(buf, current_line(buf), -n)
  if target then move_point_to_line(buf, target) end
end, "Move up to the previous Dired entry (supports prefix argument)")

commands.define("dired_prev_dirline", function()
  local buf = require_dired_buf()
  if not buf then return end
  local line = current_line(buf)
  local lines = buf.dired.lines
  for l = line - 1, 2, -1 do
    local e = lines and lines[l]
    if is_dir_entry(e) then
      move_point_to_line(buf, l)
      return
    end
  end
  echo.show("No previous directory")
end, "Jump to the previous directory entry")

commands.define("dired_next_dirline", function()
  local buf = require_dired_buf()
  if not buf then return end
  local line = current_line(buf)
  local last = buf:line_count() - 1
  local lines = buf.dired.lines
  for l = math.max(2, line + 1), last do
    local e = lines and lines[l]
    if is_dir_entry(e) then
      move_point_to_line(buf, l)
      return
    end
  end
  echo.show("No next directory")
end, "Jump to the next directory entry")

commands.define("dired_goto_file", function()
  local buf = require_dired_buf()
  if not buf then return end
  local name = prompt.read("Goto file", {
    complete = make_name_completer(buf, "Goto file"),
  })
  if name == nil or name == "" then return end
  if not move_point_to_name(buf, name) then
    echo.show("No such file: " .. name)
  end
end, "Jump to a file entry by name")

commands.define("dired_up_directory", function()
  local buf = require_dired_buf()
  if not buf then return end
  local dir = buf.dired.dir
  if dir == "/" then
    echo.show("Already at root directory")
    return
  end
  local parent = parent_of(dir)
  local sel = basename_of(dir)
  local dbuf, err = dired.open(parent, { select = sel })
  if not dbuf then
    echo.error(err or ("Cannot open directory: " .. parent))
    return
  end
  window.set_buffer(window.current(), dbuf)
  if vars.get("dired_kill_on_open") then
    maybe_kill_dired(buf, dbuf)
  end
  ensure_point_on_entry(dbuf, sel)
end, "Open the parent directory in Dired")

commands.define("dired_find_file", function()
  local buf = require_dired_buf()
  if not buf then return end
  local v = view.current()
  local entry = dired.entry_at(buf, v and v:point() or 0)
  open_file_or_dir(entry, {
    kill_dired = vars.get("dired_kill_on_open"),
    old_buf = buf,
  })
end, "Visit the file or directory at point")

commands.define("dired_find_alternate_file", function()
  local buf = require_dired_buf()
  if not buf then return end
  local v = view.current()
  local entry = dired.entry_at(buf, v and v:point() or 0)
  open_file_or_dir(entry, {
    kill_dired_always = true,
    old_buf = buf,
  })
end, "Visit the file or directory at point and kill the current Dired buffer")

local FIND_MARKED_CONFIRM_LIMIT = 10

commands.define("dired_do_find_marked_files", function()
  local buf = require_dired_buf()
  if not buf then return end
  local targets = dired.marked(buf)
  if #targets == 0 then
    echo.show("No file on this line")
    return
  end
  local files = {}
  local skipped_dirs = 0
  for i = 1, #targets do
    if is_dir_entry(targets[i]) then
      skipped_dirs = skipped_dirs + 1
    else
      files[#files + 1] = targets[i]
    end
  end
  if #files == 0 then
    echo.show(skipped_dirs > 0 and string.format("Skipped %d %s", skipped_dirs, skipped_dirs == 1 and "directory" or "directories") or "No file on this line")
    return
  end
  if #files > FIND_MARKED_CONFIRM_LIMIT then
    if not prompt.yes_no(string.format("Open %d files?", #files)) then
      echo.show("Cancelled")
      return
    end
  end
  local opened = 0
  local errors = {}
  local last_buf = nil
  for i = 1, #files do
    local e = files[i]
    local target = buffer.find_by_path(e.path)
    if not target then
      target = buffer.new()
      local ok, err = target:load(e.path)
      if not ok then
        buffer.kill(target)
        errors[#errors + 1] = "Cannot open " .. e.path .. ": " .. tostring(err)
        target = nil
      else
        hooks.run("buffer_opened", target)
      end
    end
    if target then
      last_buf = target
      opened = opened + 1
    end
  end
  if last_buf then
    window.set_buffer(window.current(), last_buf)
  end
  if #errors > 0 then
    echo.error(string.format("Opened %d; %d failed: %s", opened, #errors, errors[1]))
  elseif skipped_dirs > 0 then
    echo.show(string.format("Opened %d %s (skipped %d %s)", opened, opened == 1 and "file" or "files",
      skipped_dirs, skipped_dirs == 1 and "directory" or "directories"))
  else
    echo.show(string.format("Opened %d %s", opened, opened == 1 and "file" or "files"))
  end
end, "Open all marked entries (or the entry at point)")

commands.define("dired_find_file_other_window", function()
  local buf = require_dired_buf()
  if not buf then return end
  local v = view.current()
  local entry = dired.entry_at(buf, v and v:point() or 0)
  open_file_or_dir(entry, { other_window = true, select = true })
end, "Visit the file or directory at point in another window")

commands.define("dired_display_file", function()
  local buf = require_dired_buf()
  if not buf then return end
  local v = view.current()
  local entry = dired.entry_at(buf, v and v:point() or 0)
  open_file_or_dir(entry, { other_window = true, select = false })
end, "Display the file or directory at point in another window without selecting it")

commands.define("dired_view_file", function()
  local buf = require_dired_buf()
  if not buf then return end
  local v = view.current()
  local entry = dired.entry_at(buf, v and v:point() or 0)
  open_file_or_dir(entry, { read_only = true })
end, "Visit the file at point in read-only mode")

commands.define("dired_revert", function()
  local buf = require_dired_buf()
  if not buf then return end
  local ok, err = dired.refresh(buf)
  if not ok then
    echo.error(err or ("Failed to refresh " .. buf.dired.dir))
    return
  end
  echo.show("Refreshed " .. buf.dired.dir)
end, "Re-read the directory listing")

---------------------------------------------------------------------------
-- Mark commands
---------------------------------------------------------------------------

local function mark_and_step(buf, mark_char, count)
  if count == 0 then return end
  local n = math.abs(count)
  if count < 0 then
    -- Emacs semantics: negative prefix to m/u/d steps backward and unmarks.
    for _ = 1, n do
      local nxt = step_entry_line(buf, current_line(buf), -1)
      if nxt then
        move_point_to_line(buf, nxt)
        local entry = buf.dired.lines and buf.dired.lines[nxt]
        if entry then dired.set_mark(buf, entry, nil) end
      end
    end
    return
  end
  for _ = 1, n do
    local line = current_line(buf)
    local entry = buf.dired.lines and buf.dired.lines[line]
    if entry then
      dired.set_mark(buf, entry, mark_char)
    end
    local nxt = step_entry_line(buf, line, 1)
    if nxt then move_point_to_line(buf, nxt) end
  end
end

local function mark_matching(buf, pred, mark_char)
  local entries = dired.entries(buf)
  local count = 0
  for i = 1, #entries do
    local e = entries[i]
    if pred(e) then
      dired.set_mark(buf, e, mark_char)
      count = count + 1
    end
  end
  return count
end

commands.define("dired_mark", function()
  local buf = require_dired_buf()
  if not buf then return end
  mark_and_step(buf, "*", commands.numeric_prefix(1))
end, "Mark the current entry with '*' and move to the next line")

commands.define("dired_unmark", function()
  local buf = require_dired_buf()
  if not buf then return end
  mark_and_step(buf, nil, commands.numeric_prefix(1))
end, "Remove mark from the current entry and move to the next line")

commands.define("dired_unmark_backward", function()
  local buf = require_dired_buf()
  if not buf then return end
  local count = commands.numeric_prefix(1)
  if count == 0 then return end
  local step = count > 0 and -1 or 1
  local n = math.abs(count)
  for _ = 1, n do
    local nxt = step_entry_line(buf, current_line(buf), step)
    if nxt then
      move_point_to_line(buf, nxt)
      local entry = buf.dired.lines and buf.dired.lines[nxt]
      if entry then
        dired.set_mark(buf, entry, nil)
      end
    end
  end
end, "Move to the previous entry and remove its mark")

commands.define("dired_unmark_all_marks", function()
  local buf = require_dired_buf()
  if not buf then return end
  local marks = buf.dired.marks or {}
  local count = 0
  local entries = dired.entries(buf)
  for i = 1, #entries do
    local e = entries[i]
    if marks[e.name] ~= nil then
      dired.set_mark(buf, e, nil)
      count = count + 1
    end
  end
  echo.show(string.format("Removed %d %s", count, count == 1 and "mark" or "marks"))
end, "Remove all marks in the current Dired buffer")

commands.define("dired_toggle_marks", function()
  local buf = require_dired_buf()
  if not buf then return end
  local marks = buf.dired.marks or {}
  local entries = dired.entries(buf)
  for i = 1, #entries do
    local e = entries[i]
    local m = marks[e.name]
    if m == "*" then
      dired.set_mark(buf, e, nil)
    elseif m == nil then
      dired.set_mark(buf, e, "*")
    end
  end
end, "Toggle '*' marks on all entries (leaving other marks untouched)")

commands.define("dired_mark_directories", function()
  local buf = require_dired_buf()
  if not buf then return end
  local n = mark_matching(buf, function(e) return e.type == "dir" end, "*")
  echo.show(string.format("Marked %d %s", n, n == 1 and "directory" or "directories"))
end, "Mark all directory entries with '*'")

commands.define("dired_mark_executables", function()
  local buf = require_dired_buf()
  if not buf then return end
  local n = mark_matching(buf, function(e)
    return e.type == "file" and bit.band(e.mode or 0, 0x49) ~= 0
  end, "*")
  echo.show(string.format("Marked %d %s", n, n == 1 and "executable" or "executables"))
end, "Mark all executable files with '*'")

commands.define("dired_mark_symlinks", function()
  local buf = require_dired_buf()
  if not buf then return end
  local n = mark_matching(buf, function(e) return e.type == "symlink" end, "*")
  echo.show(string.format("Marked %d %s", n, n == 1 and "symlink" or "symlinks"))
end, "Mark all symbolic links with '*'")

commands.define("dired_mark_files_regexp", function()
  local buf = require_dired_buf()
  if not buf then return end
  local pat = prompt.read("Mark files (pattern)")
  if pat == nil or pat == "" then return end
  local ok, err = pcall(string.find, "", pat)
  if not ok then
    echo.error("Invalid pattern: " .. tostring(err))
    return
  end
  local n = mark_matching(buf, function(e)
    return string.find(e.name, pat) ~= nil
  end, "*")
  echo.show(string.format("Marked %d %s", n, n == 1 and "file" or "files"))
end, "Mark all entries whose name matches a Lua pattern")

commands.define("dired_mark_extension", function()
  local buf = require_dired_buf()
  if not buf then return end
  local raw = prompt.read("Mark extension (e.g. lua or .lua)")
  if raw == nil or raw == "" then return end
  local ext = raw:gsub("^%.", "")
  if ext == "" then return end
  local suffix = "." .. ext
  local slen = #suffix
  local n = mark_matching(buf, function(e)
    return e.type ~= "dir" and #e.name >= slen and e.name:sub(-slen) == suffix
  end, "*")
  echo.show(string.format("Marked %d %s", n, n == 1 and "file" or "files"))
end, "Mark all non-directory entries with a given filename extension")

commands.define("dired_change_marks", function()
  local buf = require_dired_buf()
  if not buf then return end
  local old_str = prompt.read("Change marks (old)")
  if old_str == nil or old_str == "" then return end
  local new_str = prompt.read("Change marks (new, empty or space to unmark)")
  if new_str == nil then return end
  local old_ch = old_str:sub(1, 1)
  local new_ch = (new_str == "" or new_str == " ") and nil or new_str:sub(1, 1)
  local marks = buf.dired.marks or {}
  local count = 0
  local entries = dired.entries(buf)
  for i = 1, #entries do
    local e = entries[i]
    if marks[e.name] == old_ch then
      dired.set_mark(buf, e, new_ch)
      count = count + 1
    end
  end
  echo.show(string.format("Changed %d %s", count, count == 1 and "mark" or "marks"))
end, "Change all marks of one character to another")

---------------------------------------------------------------------------
-- Flagging & deletion commands
---------------------------------------------------------------------------

local function plan_paths_match(orig, current)
  if #orig ~= #current then return false end
  for i = 1, #orig do
    local a = orig[i].from
    local b = current[i].from or current[i].path
    if a ~= b then return false end
  end
  return true
end

local function perform_deletes(buf, targets)
  if #targets == 0 then
    echo.show("No file on this line")
    return
  end
  local label = "Delete " .. describe_targets(targets) .. "?"
  if not prompt.yes_no(label) then
    echo.show("Cancelled")
    return
  end

  local orig_plan = {}
  for i = 1, #targets do
    orig_plan[i] = { op = "delete", from = targets[i].path, to = nil, name = targets[i].name, type = targets[i].type }
  end
  local plan = run_before_apply(orig_plan)
  if not plan then
    echo.show("Cancelled")
    return
  end
  if #plan == 0 then
    echo.show("Cancelled")
    return
  end
  if not plan_paths_match(orig_plan, plan) then
    local updated = {}
    for i = 1, #plan do
      local p = plan[i].from or plan[i].path
      updated[i] = { name = basename_of(tostring(p or "")), path = p }
    end
    if not prompt.yes_no("Delete " .. describe_targets(updated) .. "?") then
      echo.show("Cancelled")
      return
    end
  end

  local rec_mode = vars.get("dired_recursive_delete")
  local deleted = 0
  local skipped = 0
  local errors = {}
  local results = {}

  for i = 1, #plan do
    local e = plan[i]
    local target_path = e.from or e.path
    local del_opts = nil
    local skip = false
    -- Always inspect disk with lstat rather than trusting plan metadata; symlinks are never followed.
    local lst = target_path and core.file.lstat(target_path) or nil
    if lst and lst.type == "dir" then
      if rec_mode == "always" then
        del_opts = { recursive = true }
      elseif rec_mode == "never" then
        del_opts = { recursive = false }
      else
        if prompt.yes_no("Recursively delete directory " .. basename_of(target_path) .. "?") then
          del_opts = { recursive = true }
        else
          skip = true
          skipped = skipped + 1
          results[#results + 1] = { op = "delete", from = target_path, to = nil, ok = false, err = "skipped" }
        end
      end
    end
    if not skip then
      local ok, err = fileops.delete(target_path, del_opts)
      if ok then
        deleted = deleted + 1
        results[#results + 1] = { op = "delete", from = target_path, to = nil, ok = true }
        if fileops.visiting then
          local visiting = fileops.visiting(target_path)
          for j = 1, #visiting do
            local vb = visiting[j]
            if vb.alive and vb ~= buf then
              if prompt.yes_no("Kill buffer of " .. vb.name .. ", too?") then
                if not vb:is_dirty() or prompt.yes_no("Buffer " .. vb.name .. " is modified; kill anyway?") then
                  buffer.kill(vb)
                end
              end
            end
          end
        end
      else
        local msg = tostring(err or ("failed to delete " .. target_path))
        errors[#errors + 1] = msg
        results[#results + 1] = { op = "delete", from = target_path, to = nil, ok = false, err = msg }
      end
    end
  end

  run_after_apply(results)
  local ok, rerr = dired.refresh(buf)
  if not ok then
    errors[#errors + 1] = tostring(rerr or ("Failed to refresh " .. buf.dired.dir))
  end

  if #errors > 0 then
    echo.error(string.format("Deleted %d; %d skipped; %d failed: %s", deleted, skipped, #errors, errors[1]))
  elseif skipped > 0 then
    echo.show(string.format("Deleted %d; %d skipped", deleted, skipped))
  else
    echo.show(string.format("Deleted %d %s", deleted, deleted == 1 and "entry" or "entries"))
  end
end

commands.define("dired_flag_file_deletion", function()
  local buf = require_dired_buf()
  if not buf then return end
  mark_and_step(buf, "D", commands.numeric_prefix(1))
end, "Flag the current entry for deletion ('D') and move to the next line")

commands.define("dired_flag_backup_files", function()
  local buf = require_dired_buf()
  if not buf then return end
  local n = mark_matching(buf, function(e)
    return e.type ~= "dir" and e.name:sub(-1) == "~"
  end, "D")
  echo.show(string.format("Flagged %d backup %s", n, n == 1 and "file" or "files"))
end, "Flag backup files (ending with '~') for deletion")

commands.define("dired_flag_auto_save_files", function()
  local buf = require_dired_buf()
  if not buf then return end
  local n = mark_matching(buf, function(e)
    return e.type ~= "dir" and e.name:match("^#.*#$") ~= nil
  end, "D")
  echo.show(string.format("Flagged %d auto-save %s", n, n == 1 and "file" or "files"))
end, "Flag auto-save files (#...#) for deletion")

commands.define("dired_do_flagged_delete", function()
  local buf = require_dired_buf()
  if not buf then return end
  local targets = dired.marked(buf, "D", { fallback = false })
  if #targets == 0 then
    echo.show("No files flagged for deletion")
    return
  end
  perform_deletes(buf, targets)
end, "Delete all entries flagged with 'D'")

commands.define("dired_do_delete", function()
  local buf = require_dired_buf()
  if not buf then return end
  local targets = dired.marked(buf)
  perform_deletes(buf, targets)
end, "Delete marked entries (or the entry at point)")

---------------------------------------------------------------------------
-- File operation commands
---------------------------------------------------------------------------

local function is_same_or_under(path, dir)
  if path == dir then return true end
  if dir == "/" then return path:sub(1, 1) == "/" end
  return path:sub(1, #dir + 1) == dir .. "/"
end

local function compute_dest_paths(buf, targets, raw_dest, op_name)
  local dest = resolve_dest(buf.dired.dir, raw_dest)
  local st = core.file.stat(dest)
  local dest_is_dir = (st ~= nil and st.is_dir)
  if #targets > 1 and not dest_is_dir then
    return nil, "Destination must be a directory"
  end
  local mapping = {}
  local refresh_target_dir
  if #targets > 1 or dest_is_dir or raw_dest:sub(-1) == "/" then
    refresh_target_dir = dest
    for i = 1, #targets do
      mapping[i] = { entry = targets[i], to = dired.join(dest, targets[i].name) }
    end
  else
    local pdir = split_path(dest)
    refresh_target_dir = (pdir ~= "" and dired.normalize(pdir) or buf.dired.dir)
    mapping[1] = { entry = targets[1], to = dest }
  end
  if op_name == "copy" or op_name == "rename" then
    for i = 1, #mapping do
      local e = mapping[i].entry
      if e.type == "dir" then
        local src = dired.normalize(e.path)
        local dst = dired.normalize(mapping[i].to)
        if is_same_or_under(dst, src) then
          return nil, "Cannot " .. op_name .. " directory into itself: " .. e.name
        end
      end
    end
  end
  return mapping, nil, refresh_target_dir
end

local function do_transfer(buf, op_name, prompt_verb, done_verb, fn)
  local targets = dired.marked(buf)
  if #targets == 0 then
    echo.show("No file on this line")
    return
  end
  local default_dir = trailing_slash(other_dired_dir(buf))
  local raw = prompt.read(prompt_verb .. " " .. describe_targets(targets) .. " to", {
    initial = default_dir,
    complete = complete_dir,
  })
  if raw == nil or raw == "" then return end

  local mapping, err, dest_dir = compute_dest_paths(buf, targets, raw, op_name)
  if not mapping then
    echo.error(err)
    return
  end

  local plan = {}
  for i = 1, #mapping do
    plan[i] = { op = op_name, from = mapping[i].entry.path, to = mapping[i].to }
  end
  plan = run_before_apply(plan)
  if not plan then
    echo.show("Cancelled")
    return
  end

  local count = 0
  local errors = {}
  local results = {}
  for i = 1, #plan do
    local m = plan[i]
    local ok, oerr = fn(m.from, m.to)
    if ok then
      count = count + 1
      results[#results + 1] = { op = op_name, from = m.from, to = m.to, ok = true }
    else
      local msg = tostring(oerr or (op_name .. " failed for " .. m.from))
      errors[#errors + 1] = msg
      results[#results + 1] = { op = op_name, from = m.from, to = m.to, ok = false, err = msg }
    end
  end

  run_after_apply(results)
  dired.refresh(buf)
  if dest_dir and dest_dir ~= buf.dired.dir then
    refresh_dir(dest_dir)
  end
  summarize_results(done_verb, count, errors)
end

commands.define("dired_do_copy", function()
  local buf = require_dired_buf()
  if not buf then return end
  do_transfer(buf, "copy", "Copy", "Copied", fileops.copy)
end, "Copy marked entries (or the entry at point) to a destination")

commands.define("dired_do_rename", function()
  local buf = require_dired_buf()
  if not buf then return end
  do_transfer(buf, "rename", "Rename", "Renamed", fileops.move)
end, "Rename or move marked entries (or the entry at point) to a destination")

local function unique_dired_temp(path, used, reserved)
  local p = parent_of(path)
  local n = 1
  while true do
    local cand = dired.join(p, ".dired-tmp-" .. tostring(n))
    if not used[cand] and not reserved[cand] and not fileops.exists(cand) then
      used[cand] = true
      return cand
    end
    n = n + 1
  end
end

local function renamed_ancestor(path, sources, base_dir)
  local p = parent_of(path)
  while p ~= nil do
    if sources[p] then return p end
    if p == "/" or p == base_dir then break end
    local nextp = parent_of(p)
    if nextp == p then break end
    p = nextp
  end
  return nil
end

local function preflight_rename_plan(plan, base_dir)
  local norm_plan = {}
  local sources = {}
  local dest_counts = {}
  local norm_base = dired.normalize(base_dir)
  for i = 1, #plan do
    local m = plan[i]
    local from = dired.normalize(m.from)
    local to = dired.normalize(m.to)
    if from ~= to then
      norm_plan[#norm_plan + 1] = { op = m.op or "rename", from = from, to = to }
      sources[from] = true
      dest_counts[to] = (dest_counts[to] or 0) + 1
    end
  end
  for i = 1, #norm_plan do
    local m = norm_plan[i]
    if dest_counts[m.to] > 1 then
      return nil, "Duplicate destination: " .. m.to
    end
    local lst = core.file.lstat(m.from)
    if lst and lst.type == "dir" and is_same_or_under(m.to, m.from) then
      return nil, "Cannot rename directory into itself: " .. basename_of(m.from)
    end
    if not sources[m.to] and fileops.exists(m.to) then
      return nil, "File already exists: " .. m.to
    end
    local anc = renamed_ancestor(m.to, sources, norm_base)
    if anc then
      return nil, "Parent directory is being renamed: " .. anc
    end
  end
  return norm_plan, nil
end

local function run_rename_plan(buf, plan, errors, extra_dirs)
  if #plan == 0 then
    if #errors > 0 then
      echo.error(string.format("Renamed 0; %d failed: %s", #errors, errors[1]))
    else
      echo.show("No matching files")
    end
    return
  end
  local checked, perr = preflight_rename_plan(plan, buf.dired.dir)
  if not checked then
    echo.error(perr)
    return
  end
  plan = run_before_apply(checked)
  if not plan then
    echo.show("Cancelled")
    return
  end
  checked, perr = preflight_rename_plan(plan, buf.dired.dir)
  if not checked then
    echo.error(perr)
    return
  end
  if #checked == 0 then
    echo.show("No matching files")
    return
  end

  local sources = {}
  local reserved = {}
  for i = 1, #checked do
    sources[checked[i].from] = true
    reserved[checked[i].from] = true
    reserved[checked[i].to] = true
  end
  local vacate = {}
  for i = 1, #checked do
    if sources[checked[i].to] then vacate[checked[i].to] = true end
  end
  local used_temp = {}
  local current_path = {}
  local failed_stage1 = {}
  for i = 1, #checked do
    local m = checked[i]
    if vacate[m.from] then
      local tmp = unique_dired_temp(m.from, used_temp, reserved)
      local ok, err = fileops.move(m.from, tmp)
      if ok then
        current_path[i] = tmp
      else
        failed_stage1[i] = tostring(err or ("rename failed for " .. m.from))
      end
    else
      current_path[i] = m.from
    end
  end

  local count = 0
  local results = {}
  local refresh_dirs = {}
  if extra_dirs then
    for dir in pairs(extra_dirs) do refresh_dirs[dir] = true end
  end
  for i = 1, #checked do
    local m = checked[i]
    local ok, oerr
    if failed_stage1[i] then
      ok, oerr = false, failed_stage1[i]
    else
      ok, oerr = fileops.move(current_path[i], m.to)
    end
    if ok then
      count = count + 1
      results[#results + 1] = { op = "rename", from = m.from, to = m.to, ok = true }
      local pdir = parent_of(m.to)
      if pdir ~= buf.dired.dir then refresh_dirs[pdir] = true end
    else
      local msg = tostring(oerr or ("rename failed for " .. m.from))
      errors[#errors + 1] = msg
      results[#results + 1] = { op = "rename", from = m.from, to = m.to, ok = false, err = msg }
    end
  end
  run_after_apply(results)
  dired.refresh(buf)
  for dir in pairs(refresh_dirs) do
    if dir ~= buf.dired.dir then
      refresh_dir(dir)
    end
  end
  summarize_results("Renamed", count, errors)
end

commands.define("dired_do_rename_regexp", function()
  local buf = require_dired_buf()
  if not buf then return end
  local targets = dired.marked(buf)
  if #targets == 0 then
    echo.show("No file on this line")
    return
  end
  local pat = prompt.read("Rename pattern (Lua)")
  if pat == nil or pat == "" then return end
  local repl = prompt.read("Replacement")
  if repl == nil then return end
  local vok, verr = pcall(string.gsub, "", pat, repl)
  if not vok then
    echo.error("Invalid pattern: " .. tostring(verr))
    return
  end

  local plan = {}
  local errors = {}
  local extra_dirs = {}
  for i = 1, #targets do
    local e = targets[i]
    local gok, new_name = pcall(string.gsub, e.name, pat, repl)
    if not gok then
      errors[#errors + 1] = tostring(new_name)
    elseif new_name ~= e.name then
      if new_name == "" or new_name == "." or new_name == ".." then
        errors[#errors + 1] = "Invalid new name: " .. tostring(new_name)
      else
        local dest = resolve_dest(buf.dired.dir, new_name)
        local valid = true
        if new_name:find("/", 1, true) then
          local pdir = split_path(dest)
          local st = pdir ~= "" and core.file.stat(pdir) or nil
          if not (st and st.is_dir) then
            errors[#errors + 1] = "Invalid destination (parent missing): " .. new_name
            valid = false
          else
            extra_dirs[dired.normalize(pdir)] = true
          end
        end
        if valid then
          plan[#plan + 1] = { op = "rename", from = e.path, to = dest }
        end
      end
    end
  end

  run_rename_plan(buf, plan, errors, extra_dirs)
end, "Rename marked entries (or the entry at point) using a Lua pattern")

local function do_case_rename(buf, transform_fn)
  local targets = dired.marked(buf)
  if #targets == 0 then
    echo.show("No file on this line")
    return
  end
  local plan = {}
  local errors = {}
  for i = 1, #targets do
    local e = targets[i]
    local new_name = transform_fn(e.name)
    if new_name ~= e.name then
      plan[#plan + 1] = { op = "rename", from = e.path, to = dired.join(buf.dired.dir, new_name) }
    end
  end
  run_rename_plan(buf, plan, errors, nil)
end

commands.define("dired_upcase", function()
  local buf = require_dired_buf()
  if not buf then return end
  do_case_rename(buf, string.upper)
end, "Rename marked entries (or the entry at point) to uppercase")

commands.define("dired_downcase", function()
  local buf = require_dired_buf()
  if not buf then return end
  do_case_rename(buf, string.lower)
end, "Rename marked entries (or the entry at point) to lowercase")

local function execute_create_plan(buf, default_op, path)
  local plan = run_before_apply({ { op = default_op, from = path, to = nil } })
  if not plan then
    echo.show("Cancelled")
    return
  end
  local results = {}
  local errors = {}
  local last_created = nil
  local extra_dirs = {}
  for i = 1, #plan do
    local item = plan[i]
    local op = item.op or default_op
    local target = item.from or item.path
    local ok, err
    if op == "touch" then
      ok, err = fileops.touch(target)
    elseif op == "mkdir" then
      ok, err = fileops.mkdir_p(target)
    else
      ok, err = false, "unknown operation: " .. tostring(op)
    end
    if ok then
      last_created = target
      results[#results + 1] = { op = op, from = target, to = nil, ok = true }
      local parent = parent_of(target)
      if parent ~= buf.dired.dir and parent ~= target then
        extra_dirs[parent] = true
      end
    else
      local msg = tostring(err or ("Failed to create: " .. tostring(target)))
      errors[#errors + 1] = msg
      results[#results + 1] = { op = op, from = target, to = nil, ok = false, err = msg }
    end
  end
  run_after_apply(results)
  dired.refresh(buf)
  for dir in pairs(extra_dirs) do
    refresh_dir(dir)
  end
  if last_created and parent_of(last_created) == buf.dired.dir then
    move_point_to_name(buf, basename_of(last_created))
  end
  if #errors > 0 then
    echo.error(errors[1])
  elseif last_created then
    echo.show("Created " .. last_created)
  else
    echo.show("No changes")
  end
end

commands.define("dired_create_empty_file", function()
  local buf = require_dired_buf()
  if not buf then return end
  local raw = prompt.read("Create empty file", {
    initial = trailing_slash(buf.dired.dir),
    complete = complete_dir,
  })
  if raw == nil or raw == "" then return end
  local path = resolve_dest(buf.dired.dir, raw)
  if fileops.exists(path) then
    echo.error("File already exists: " .. path)
    return
  end
  execute_create_plan(buf, "touch", path)
end, "Create a new empty file")

commands.define("dired_create_directory", function()
  local buf = require_dired_buf()
  if not buf then return end
  local raw = prompt.read("Create directory", {
    initial = trailing_slash(buf.dired.dir),
    complete = complete_dir,
  })
  if raw == nil or raw == "" then return end
  local path = resolve_dest(buf.dired.dir, raw)
  execute_create_plan(buf, "mkdir", path)
end, "Create a directory (including missing parent directories)")

commands.define("dired_do_chmod", function()
  local buf = require_dired_buf()
  if not buf then return end
  local targets = dired.marked(buf)
  if #targets == 0 then
    echo.show("No file on this line")
    return
  end
  local spec = prompt.read("Change mode of " .. describe_targets(targets) .. " to")
  if spec == nil or spec == "" then return end

  local plan = {}
  for i = 1, #targets do
    plan[i] = { op = "chmod", from = targets[i].path, to = spec }
  end
  plan = run_before_apply(plan)
  if not plan then
    echo.show("Cancelled")
    return
  end

  local count = 0
  local errors = {}
  local results = {}
  for i = 1, #plan do
    local m = plan[i]
    local ok, err = fileops.chmod(m.from, m.to)
    if ok then
      count = count + 1
      results[#results + 1] = { op = "chmod", from = m.from, to = m.to, ok = true }
    else
      local msg = tostring(err or ("chmod failed for " .. m.from))
      errors[#errors + 1] = msg
      results[#results + 1] = { op = "chmod", from = m.from, to = m.to, ok = false, err = msg }
    end
  end
  run_after_apply(results)
  dired.refresh(buf)
  summarize_results("Changed mode of", count, errors)
end, "Change permissions on marked entries (or the entry at point)")

commands.define("dired_do_symlink", function()
  local buf = require_dired_buf()
  if not buf then return end
  do_transfer(buf, "symlink", "Symlink", "Symlinked", fileops.symlink)
end, "Create symbolic links to marked entries (or the entry at point)")

commands.define("dired_do_touch", function()
  local buf = require_dired_buf()
  if not buf then return end
  local targets = dired.marked(buf)
  if #targets == 0 then
    echo.show("No file on this line")
    return
  end
  local plan = {}
  for i = 1, #targets do
    plan[i] = { op = "touch", from = targets[i].path, to = nil }
  end
  plan = run_before_apply(plan)
  if not plan then
    echo.show("Cancelled")
    return
  end
  local count = 0
  local errors = {}
  local results = {}
  for i = 1, #plan do
    local m = plan[i]
    local ok, err = fileops.touch(m.from)
    if ok then
      count = count + 1
      results[#results + 1] = { op = "touch", from = m.from, to = nil, ok = true }
    else
      local msg = tostring(err or ("touch failed for " .. m.from))
      errors[#errors + 1] = msg
      results[#results + 1] = { op = "touch", from = m.from, to = nil, ok = false, err = msg }
    end
  end
  run_after_apply(results)
  dired.refresh(buf)
  summarize_results("Touched", count, errors)
end, "Update modification time to now on marked entries (or the entry at point) without prompting")

commands.define("dired_copy_filename_as_kill", function()
  local buf = require_dired_buf()
  if not buf then return end
  local targets = dired.marked(buf)
  if #targets == 0 then
    echo.show("No file on this line")
    return
  end
  local use_full = (commands.prefix_arg ~= nil)
  local parts = {}
  for i = 1, #targets do
    parts[i] = use_full and targets[i].path or targets[i].name
  end
  local text = table.concat(parts, " ")
  require("cmd.kill").kill(text)
  echo.show(text)
end, "Copy marked entry names (or full paths with prefix arg) to the kill ring")

commands.define("dired_do_kill_lines", function()
  local buf = require_dired_buf()
  if not buf then return end
  local targets = dired.marked(buf)
  if #targets == 0 then
    echo.show("No file on this line")
    return
  end
  for i = 1, #targets do
    dired.hide(buf, targets[i])
  end
  echo.show(string.format("Hid %d %s", #targets, #targets == 1 and "line" or "lines"))
end, "Hide marked entries (or the entry at point) until the next refresh")

commands.define("dired_show_file_type", function()
  local buf = require_dired_buf()
  if not buf then return end
  local v = view.current()
  local entry = dired.entry_at(buf, v and v:point() or 0)
  if not entry then
    echo.show("No file on this line")
    return
  end
  local mode_str = string.format("%04o", bit.band(entry.mode or 0, 0xFFF))
  local desc
  if entry.type == "dir" then
    desc = string.format("%s: directory, mode %s", entry.name, mode_str)
  elseif entry.type == "symlink" then
    local suffix = (entry.target_is_dir == nil) and " (dangling)" or ""
    desc = string.format("%s: symlink -> %s%s", entry.name, tostring(entry.target or "?"), suffix)
  elseif entry.type == "file" then
    desc = string.format("%s: regular file, %d bytes, mode %s", entry.name, entry.size or 0, mode_str)
  else
    desc = string.format("%s: %s, mode %s", entry.name, tostring(entry.type or "other"), mode_str)
  end
  echo.show(desc)
end, "Display the type and details of the entry at point")

---------------------------------------------------------------------------
-- View toggle commands
---------------------------------------------------------------------------

local SORT_CYCLE = { "name", "time", "size", "extension" }

commands.define("dired_sort_toggle", function()
  local buf = require_dired_buf()
  if not buf then return end
  local cur = buf.dired.options and buf.dired.options.sort or vars.get("dired_sort") or "name"
  local idx = 1
  for i = 1, #SORT_CYCLE do
    if SORT_CYCLE[i] == cur then
      idx = i
      break
    end
  end
  local nxt = SORT_CYCLE[(idx % #SORT_CYCLE) + 1]
  dired.set_option(buf, "sort", nxt)
  echo.show("Sort by: " .. nxt)
end, "Cycle the sort order between name, time, size, and extension")

commands.define("dired_hide_details_mode", function()
  local buf = require_dired_buf()
  if not buf then return end
  local cur = buf.dired.options and buf.dired.options.hide_details or false
  dired.set_option(buf, "hide_details", not cur)
  echo.show(not cur and "Details hidden" or "Details shown")
end, "Toggle hiding metadata columns in the current Dired buffer")

commands.define("dired_toggle_hidden", function()
  local buf = require_dired_buf()
  if not buf then return end
  local cur = buf.dired.options and buf.dired.options.show_hidden
  if cur == nil then cur = true end
  dired.set_option(buf, "show_hidden", not cur)
  echo.show(not cur and "Showing hidden files" or "Hiding dotfiles")
end, "Toggle showing hidden dotfiles in the current Dired buffer")

---------------------------------------------------------------------------
-- Keybindings (dired-mode)
---------------------------------------------------------------------------

local bind = keymap.bind
local map = M.map

-- Navigation
bind(map, "n", "dired_next_line")
bind(map, "space", "dired_next_line")
bind(map, "C-n", "dired_next_line")
bind(map, "down", "dired_next_line")
bind(map, "p", "dired_previous_line")
bind(map, "S-space", "dired_previous_line")
bind(map, "C-p", "dired_previous_line")
bind(map, "up", "dired_previous_line")
bind(map, "<", "dired_prev_dirline")
bind(map, ">", "dired_next_dirline")
bind(map, "j", "dired_goto_file")
bind(map, "^", "dired_up_directory")
bind(map, "-", "dired_up_directory")
bind(map, "enter", "dired_find_file")
bind(map, "e", "dired_find_file")
bind(map, "f", "dired_find_file")
bind(map, "a", "dired_find_alternate_file")
bind(map, "S-f", "dired_do_find_marked_files")
bind(map, "o", "dired_find_file_other_window")
bind(map, "C-o", "dired_display_file")
bind(map, "v", "dired_view_file")
bind(map, "g", "dired_revert")
bind(map, "q", "quit_window")

-- Marks
bind(map, "m", "dired_mark")
bind(map, "u", "dired_unmark")
bind(map, "backspace", "dired_unmark_backward")
bind(map, "delete", "dired_unmark_backward")
bind(map, "S-u", "dired_unmark_all_marks")
bind(map, "t", "dired_toggle_marks")
bind(map, "* /", "dired_mark_directories")
bind(map, "* *", "dired_mark_executables")
bind(map, "* @", "dired_mark_symlinks")
bind(map, "* .", "dired_mark_extension")
bind(map, "% m", "dired_mark_files_regexp")
bind(map, "* c", "dired_change_marks")

-- Flagging & deletion
bind(map, "d", "dired_flag_file_deletion")
bind(map, "~", "dired_flag_backup_files")
bind(map, "#", "dired_flag_auto_save_files")
bind(map, "x", "dired_do_flagged_delete")
bind(map, "S-d", "dired_do_delete")

-- File operations
bind(map, "S-c", "dired_do_copy")
bind(map, "S-r", "dired_do_rename")
bind(map, "% S-r", "dired_do_rename_regexp")
bind(map, "% u", "dired_upcase")
bind(map, "% l", "dired_downcase")
bind(map, "+", "dired_create_directory")
bind(map, "S-m", "dired_do_chmod")
bind(map, "S-s", "dired_do_symlink")
bind(map, "S-t", "dired_do_touch")
bind(map, "w", "dired_copy_filename_as_kill")
bind(map, "k", "dired_do_kill_lines")
bind(map, "y", "dired_show_file_type")

-- View toggles
bind(map, "s", "dired_sort_toggle")
bind(map, "(", "dired_hide_details_mode")
bind(map, ".", "dired_toggle_hidden")

-- wdired
bind(map, "C-x C-q", "wdired_change_to_wdired_mode")

return M
