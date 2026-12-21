-- cmd.files: save, save as, open, revert, quit, autosave and the window title.
--
-- Commands
--   save     C-s     buffer without a path -> save_as; echo "Saved <path>" or
--                    "Save failed: <err>" (error). When the file's modification time on disk
--                    differs from the one recorded at load/save time (buf.mtime_ns; a file that
--                    appeared since counts too) it asks yes_no "File changed on disk; overwrite?"
--                    first; no (or Escape) echoes "Save cancelled" and writes nothing.
--   save_as  C-S-s   prompt "save as: " (initial: current path); empty answer or Escape echoes
--                    "Save cancelled". Saving to the current path runs the same disk-change check.
--   open_file C-x C-f  prompt "open: " starting with the current file's directory. Tab completes
--                    the last path component with the directory listing: the common prefix of the
--                    matches (directories end with '/'); when it is ambiguous and adds nothing, the
--                    candidates are listed on the echo line. Opening a directory opens a Dired
--                    buffer. If a buffer already visits the file, switches to it without reloading.
--                    Otherwise creates a new buffer (leaving the current buffer untouched), loads
--                    the file into it (missing path -> empty buffer with "(New file)"; other errors
--                    echo "cannot open <path>: <err>" and keep the current buffer), switches to it,
--                    runs buffer_opened, updates the title, and runs recover_autosave. Empty answer
--                    or Escape echoes "Open cancelled".
--   find_file_other_window C-x 4 f
--                    same as open_file, displaying the buffer in another window (selected).
--   revert   C-S-r   reloads the file from disk (dirty buffer: yes_no "Discard unsaved changes?");
--                    point stays where it was (clamped to the new text and to a character start); echo "Reverted <path>"; a refusal
--                    echoes "Revert cancelled". Needs a path ("No file to revert", error).
--   recover_autosave (unbound) if "#<name>#" in the file's directory exists and is newer than the
--                    file (or the file is missing), asks yes_no "Recover autosave?"; yes replaces
--                    the text with the autosave as one undoable edit, so the buffer is dirty. It
--                    runs after open_file and at startup for the file given on the command line.
--   quit     C-q     clean buffer: quit. Dirty: the first quit echoes "Unsaved changes!
--                    Press Ctrl+Q again to quit" (error); a second consecutive quit quits;
--                    any other command in between cancels. Window close runs this command.
--
-- Autosave: a buffer with a path that is dirty is written to "#<name>#" next to its file (the
-- buffer itself is not marked saved) after config.autosave_idle_ms without edits (timer re-armed
-- on every change; 0 = off) or once config.autosave_keystrokes changes have happened since the
-- last autosave (0 = off); the keystroke check runs after the command, never mid-command. The
-- autosave file is written with mode 0600. Declining "Recover autosave?" keeps "#<name>#" and
-- suspends autosave for that buffer (echo hint) until the next save, revert or open. A successful save, save as, revert and a confirmed discard delete the
-- autosave file. A failed autosave echoes "Autosave failed: <err>" (error).
--
-- Window title: core.sys.set_title("<name>[ *] - cub") (" *" when dirty), refreshed after every
-- command, save and open.
-- M.bind(map)
local core = require "core"
local commands = require "commands"
local prompt = require "prompt"
local buffer = require "buffer"
local view = require "view"
local edit = require "edit"
local undo = require "undo"
local hooks = require "hooks"
local timer = require "timer"
local config = require "config"
local echo = require "echo"

local M = {}

---------------------------------------------------------------------------
-- Paths
---------------------------------------------------------------------------

-- Directory part with its trailing '/' ("" for a bare name) and the file name.
local function split(path)
  local dir, name = path:match("^(.*/)([^/]*)$")
  if dir then return dir, name end
  return "", path
end

local function autosave_path(path)
  local dir, name = split(path)
  return dir .. "#" .. name .. "#"
end

local function remove_autosave(path)
  core.file.remove(autosave_path(path))
end

---------------------------------------------------------------------------
-- Window title
---------------------------------------------------------------------------

local last_title_buf, last_title_name, last_title_dirty

local function update_title()
  local buf = buffer.current()
  if not buf then return end
  local dirty = buf:is_dirty()
  if buf == last_title_buf and buf.name == last_title_name and dirty == last_title_dirty then
    return
  end
  last_title_buf, last_title_name, last_title_dirty = buf, buf.name, dirty
  core.sys.set_title(buf.name .. (dirty and " *" or "") .. " - cub")
end

hooks.add("post_command", update_title)

---------------------------------------------------------------------------
-- Autosave
---------------------------------------------------------------------------

local autosave_state = setmetatable({}, { __mode = "k" }) -- buf -> { edits, timer }

local function state_of(buf)
  local st = autosave_state[buf]
  if not st then
    st = { edits = 0 }
    autosave_state[buf] = st
  end
  return st
end

local function stop_autosave_timer(st)
  if st.timer then
    timer.cancel(st.timer)
    st.timer = nil
  end
end

-- Forgets pending autosave work (after a save, load or revert).
local function reset_autosave(buf)
  local st = autosave_state[buf]
  if st then
    st.edits = 0
    st.suspended = nil
    stop_autosave_timer(st)
  end
end

local function autosave(buf)
  reset_autosave(buf)
  if not buf.path or not buf:is_dirty() then return end
  local ok, err = core.file.write(buf.id, autosave_path(buf.path), tonumber("600", 8))
  if not ok then echo.error("Autosave failed: " .. tostring(err)) end
end

hooks.add("after_change", function(buf)
  if not buf.path then return end
  local st = state_of(buf)
  if st.suspended then return end
  st.edits = st.edits + 1
  stop_autosave_timer(st)
  local idle = config.autosave_idle_ms
  if idle > 0 then
    st.timer = timer.after(idle, function()
      st.timer = nil
      autosave(buf)
    end)
  end
end)

hooks.add("post_command", function()
  if next(autosave_state) == nil then return end
  local keystrokes = config.autosave_keystrokes
  if keystrokes <= 0 then return end
  local due = {}
  for buf, st in pairs(autosave_state) do
    if st.edits >= keystrokes then due[#due + 1] = buf end
  end
  for i = 1, #due do autosave(due[i]) end
end)

hooks.add("after_save", function(buf)
  reset_autosave(buf)
  remove_autosave(buf.path)
  update_title()
end)

---------------------------------------------------------------------------
-- Save
---------------------------------------------------------------------------

local function changed_on_disk(buf, path)
  if path ~= buf.path then return false end
  local st = core.file.stat(path)
  return st ~= nil and st.mtime_ns ~= buf.mtime_ns
end

local function save_to(buf, path)
  path = path or buf.path
  if changed_on_disk(buf, path) and not prompt.yes_no("File changed on disk; overwrite?") then
    echo.show("Save cancelled")
    return
  end
  local old = buf.path
  local ok, err = buf:save(path)
  if ok then
    if old and old ~= buf.path then remove_autosave(old) end
    echo.show("Saved " .. buf.path)
  else
    echo.error("Save failed: " .. tostring(err))
  end
end

commands.define("save_as", function()
  local buf = buffer.current()
  local path = prompt.read("save as", { initial = buf.path or "" })
  if path == nil or path == "" then
    echo.show("Save cancelled")
    return
  end
  save_to(buf, path)
end, "save the buffer under a new path")

commands.define("save", function()
  local buf = buffer.current()
  if not buf.path then return commands.run("save_as") end
  save_to(buf)
end, "save the buffer")

---------------------------------------------------------------------------
-- Open, revert, recover
---------------------------------------------------------------------------

local function longest_common_prefix(names)
  local prefix = names[1]
  for i = 2, #names do
    local n = names[i]
    local k = 0
    while k < #prefix and k < #n and prefix:byte(k + 1) == n:byte(k + 1) do k = k + 1 end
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

-- Tab completion for the open prompt.
local function complete_path(text)
  local dir, name = split(text)
  local names = core.file.list(dir == "" and "." or dir)
  if not names then return text end
  local matches = {}
  for _, n in ipairs(names) do
    if n:sub(1, #name) == name then matches[#matches + 1] = n end
  end
  if #matches == 0 then return text end
  local completed = dir .. longest_common_prefix(matches)
  if completed == text and #matches > 1 then
    echo.show("open: " .. text .. "  [" .. table.concat(matches, "  ") .. "]")
  end
  return completed
end

-- Resets the view after the buffer text was replaced wholesale.
local function reset_view(buf)
  local v = view.current()
  if v and v.buf == buf then
    v:set_point(0)
    v.scroll_line, v.scroll_x = 0, 0
  end
  reset_autosave(buf)
end

-- Loads `path` into buf; a missing file gives an empty buffer with that path.
-- Returns true, or nil and an error name (buffer untouched).
local function load_file(buf, path)
  local ok, err = buf:load(path)
  if ok then
    reset_view(buf)
    return true
  end
  if err ~= "not_found" then return nil, err end
  edit.replace(buf, 0, buf:len(), "", { undo = false })
  undo.reset(buf)
  buf:set_path(path)
  buf.mtime_ns = nil
  reset_view(buf)
  echo.show("(New file)")
  return true
end

commands.define("recover_autosave", function()
  local buf = buffer.current()
  if not buf.path then return end
  local apath = autosave_path(buf.path)
  local ast = core.file.stat(apath)
  if not ast or ast.is_dir then return end
  local fst = core.file.stat(buf.path)
  if fst and not (ast.mtime_ns > fst.mtime_ns) then return end
  if not prompt.yes_no("Recover autosave?") then
    state_of(buf).suspended = true
    echo.show("Autosave " .. apath .. " kept; autosave is off for this buffer until it is saved")
    return
  end
  local tmp = core.buf.new()
  local ok, err = core.file.load(tmp, apath)
  local text = ok and core.buf.read(tmp, 0, core.buf.len(tmp))
  core.buf.free(tmp)
  if not ok then
    echo.error("cannot read " .. apath .. ": " .. tostring(err))
    return
  end
  edit.replace(buf, 0, buf:len(), text)
  view.current():set_point(0)
  echo.show("Recovered " .. apath)
end, "restore the text from the autosave file")

local function find_existing_buffer(path)
  local existing = buffer.find_by_path(path)
  if existing then return existing end
  local ok, dired = pcall(require, "dired")
  if not ok or type(dired.normalize) ~= "function" then return nil end
  local norm = dired.normalize(path)
  existing = buffer.find_by_path(norm)
  if existing then return existing end
  for _, b in ipairs(buffer.list()) do
    if b.alive and b.path and dired.normalize(b.path) == norm then
      return b
    end
  end
  return nil
end

local function display_target(target, other_window)
  local window = require "window"
  if other_window then
    window.display_buffer(target, { select = true })
  elseif window.current() then
    window.set_buffer(window.current(), target)
  else
    view.current():set_buffer(target)
    buffer.set_current(target)
  end
end

local function do_open_file(other_window)
  local buf = buffer.current()
  local dir = buf and buf.path and split(buf.path) or ""
  local path = prompt.read("open", { initial = dir, complete = complete_path })
  if path == nil or path == "" then
    echo.show("Open cancelled")
    return
  end
  local st = core.file.stat(path)
  if st and st.is_dir then
    local dired = require "dired"
    local dbuf, err
    if dired.open then
      dbuf, err = dired.open(path)
    end
    if not dbuf then
      echo.error(tostring(err or ("cannot open " .. path .. ": is_dir")))
      return
    end
    display_target(dbuf, other_window)
    if dbuf.dired and dbuf.dired.lines and dired.name_range then
      local v = view.current()
      local cur_line = dbuf:byte_to_line(v and v:point() or dbuf.saved_point or 0)
      if cur_line < 2 then
        for l = 2, dbuf:line_count() - 1 do
          if dbuf.dired.lines[l] then
            local pos = dired.name_range(dbuf, l) or dbuf:line_to_byte(l)
            dbuf.saved_point = pos
            if v and v.buf == dbuf then v:set_point(pos) end
            break
          end
        end
      end
    end
    update_title()
    return
  end
  local existing = find_existing_buffer(path)
  if existing then
    display_target(existing, other_window)
    update_title()
    return
  end
  local target = buffer.new()
  local ok, err = load_file(target, path)
  if not ok then
    buffer.kill(target)
    echo.error("cannot open " .. path .. ": " .. tostring(err))
    return
  end
  display_target(target, other_window)
  hooks.run("buffer_opened", target)
  update_title()
  commands.run("recover_autosave")
end

commands.define("open_file", function()
  do_open_file(false)
end, "open a file")

commands.define("find_file_other_window", function()
  do_open_file(true)
end, "open a file in another window")

commands.define("revert", function()
  local buf = buffer.current()
  if not buf.path then
    echo.error("No file to revert")
    return
  end
  if buf:is_dirty() and not prompt.yes_no("Discard unsaved changes?") then
    echo.show("Revert cancelled")
    return
  end
  local pos = view.current():point()
  local ok, err = buf:load(buf.path)
  if not ok then
    echo.error("Revert failed: " .. tostring(err))
    return
  end
  reset_view(buf)
  view.current():set_point(buf:char_to_byte(buf:char_index(math.min(pos, buf:len()))))
  remove_autosave(buf.path)
  update_title()
  echo.show("Reverted " .. buf.path)
end, "reload the file from disk")

local function any_dirty_buffer()
  if buffer.list then
    for _, b in ipairs(buffer.list()) do
      if not b.special and b:is_dirty() then return true end
    end
    return false
  end
  local cur = buffer.current()
  return cur ~= nil and not cur.special and cur:is_dirty()
end

commands.define("quit", function()
  if not any_dirty_buffer() or commands.last == "quit" then
    core.sys.quit()
  else
    echo.error("Unsaved changes! Press Ctrl+Q again to quit")
  end
end, "quit (twice when there are unsaved changes)")

update_title()

return M
