-- cmd.files: save, save as, save-some-buffers, open, revert, write region, quit, autosave
-- and the window title. Checking files that change on disk is `autorevert`'s job.
--
-- Commands
--   save     C-s     buffer without a path -> save_as; echo "Saved <path>" or
--                    "Save failed: <err>" (error). When the file's modification time or size
--                    on disk differs from what was loaded or saved (a file that appeared
--                    since counts too) it asks yes_no "File changed on disk; overwrite?"
--                    first; a file without write permission asks "File <path> is
--                    write-protected; try to save anyway?". No (or Escape) echoes "Save
--                    cancelled" and writes nothing.
--   save_as  C-S-s   prompt "save as: " (initial: current path, with file completion); the
--                    accepted path is expanded. Empty answer or Escape echoes "Save cancelled".
--                    Saving to the current path (however spelled) runs the same disk-change
--                    check; another existing file asks "File <path> exists; overwrite?"; another
--                    name of the buffer's own file (symlink, hard link) is refused.
--   save_some_buffers C-x s
--                    asks "Save file <path>? (y, n, !, d, q)" for every modified file
--                    buffer: y (space) save, n skip, ! save this and all the rest, d show
--                    the differences to the file in *Diff* (C-v / M-v scroll it) with the
--                    question still open, q (enter) ask no more, C-g cancel. A failed or
--                    cancelled save stops. With a prefix argument saves all without asking.
--   quit     C-q     the questions of save_some_buffers, then, when unsaved buffers remain,
--                    yes_no "Modified buffers exist; exit anyway?". C-g, a failed save or a
--                    "no" keeps the editor running. Window close runs this command.
--   open_file C-x C-f  prompt "open: " starting with the current file's directory, with file
--                    completion (directories end with '/'; M-enter takes a new name as typed).
--                    The accepted path is expanded ("~/" -> $HOME; text before
--                    the last "//" or "/~/" is dropped) and visited. When the text around
--                    point names an existing file (absolute, "~/" or relative to the buffer's
--                    directory; current line only), M-n past the newest history entry inserts
--                    it, and with find_file_at_point it is the initial text; a ":LINE" after
--                    the name becomes the line to go to. Empty answer or Escape echoes "Open
--                    cancelled".
--   find_file_other_window C-x 4 f
--                    same as open_file, displaying the buffer in another window (selected).
--   write_region     prompt "write region: " and write the selection (else the whole buffer)
--                    there, asking before overwriting. The buffer keeps its path and dirty
--                    state. A write-protected target is refused.
--   revert   C-S-r   reloads the file from disk (dirty buffer: yes_no "Discard unsaved changes?");
--                    point stays where it was (clamped to the new text and to a character start); echo "Reverted <path>"; a refusal
--                    echoes "Revert cancelled". Needs a path ("No file to revert", error).
--   recover_autosave (unbound) looks for autosaves next to the file, in autosave_dir and in
--                    the fallback directory; if the newest one is newer than the file (or the
--                    file is missing), asks yes_no "Recover autosave?"; yes replaces the text
--                    with it as one undoable edit, so the buffer is dirty. Line endings follow
--                    the file (a missing file takes the autosave's). It runs after a file is
--                    visited and at startup for the files given on the command line.
--
-- Autosave: a buffer with a path that is dirty is written (the buffer itself is not marked
-- saved) after config.autosave_idle_ms without edits (timer re-armed on every change; 0 =
-- off) or once config.autosave_keystrokes changes have happened since the last autosave
-- (0 = off); the keystroke check runs after the command, never mid-command. It goes to
-- "#<name>#" next to the file, or, with autosave_dir set, there under the file's absolute
-- path with "!" for "/". When the file's directory is not writable it goes to
-- $XDG_STATE_HOME/cub/autosave/ (~/.local/state/cub/autosave/; headless runs use it only
-- with XDG_STATE_HOME set). The autosave file has mode 0600. Binary files are never
-- autosaved. Declining "Recover autosave?" keeps the autosave and suspends autosave for that
-- buffer (echo hint) until the next save; revert and saving under another name leave the
-- declined autosave alone. A successful save, save as, revert and a confirmed discard
-- otherwise delete the autosave files. An autosave name that is taken by something other
-- than a regular file (a symlink) is not written. A failed autosave echoes
-- "Autosave failed: <err>" (error).
--
-- Window title: core.sys.set_title("<name>[ *] - cub") (" *" when dirty), refreshed after every
-- command, save and open.
--
-- API
--   M.visit(path, other_window?) -> buf | nil   shows the buffer visiting `path` (an
--                                    expanded path), loading it first when there is none
-- Mode line segment: "Binary" for a buffer of a binary file.
local core = require "core"
local commands = require "commands"
local prompt = require "prompt"
local buffer = require "buffer"
local view = require "view"
local edit = require "edit"
local undo = require "undo"
local hooks = require "hooks"
local fileops = require "fileops"
local timer = require "timer"
local config = require "config"
local echo = require "echo"
local sources = require "completion_sources"
local vars = require "vars"
local modes = require "modes"
local autorevert = require "autorevert"
require "editorconfig" -- its variables must exist before the user's init file runs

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

vars.define("autosave_dir", {
  default = nil,
  type = { nullable = "string" },
  doc = "Directory autosave files are written to (nil: next to the file).",
})

vars.define("find_file_at_point", {
  default = false,
  type = "boolean",
  doc = "Start the open_file prompt with the file named at point.",
})

---------------------------------------------------------------------------
-- Autosave locations
---------------------------------------------------------------------------

local function next_to(path)
  local dir, name = split(path)
  return dir .. "#" .. name .. "#"
end

-- The file name of an autosave kept away from its file: the absolute path with '!' doubled
-- and '/' written '!' (Emacs), shortened with a hash past the file name limit.
local function encoded(path)
  local full = buffer.normalize_path(path)
  local name = full:gsub("!", "!!"):gsub("/", "!")
  if #name > 253 then
    local hash = 0
    for i = 1, #full do hash = bit.tobit(hash * 33 + full:byte(i)) end
    name = bit.tohex(hash) .. name:sub(-240)
  end
  return "#" .. name .. "#"
end

local function custom_dir()
  local dir = vars.get("autosave_dir")
  if not dir or dir == "" then return nil end
  return buffer.normalize_path(dir) .. "/"
end

local function fallback_dir()
  local state = os.getenv("XDG_STATE_HOME")
  if not state or state == "" then
    local home = os.getenv("HOME")
    -- A headless run touches the user's state only when pointed at it.
    if not home or core.sys.headless() then return nil end
    state = home .. "/.local/state"
  end
  return state .. "/cub/autosave/"
end

local function make_dirs(dir)
  for slash in dir:gmatch("()/") do
    if slash > 1 then core.file.mkdir(dir:sub(1, slash - 1), tonumber("700", 8)) end
  end
end

-- Every place an autosave of `path` may be.
local function autosave_paths(path)
  local paths = { next_to(path) }
  local custom, fallback = custom_dir(), fallback_dir()
  if custom then paths[#paths + 1] = custom .. encoded(path) end
  if fallback then paths[#paths + 1] = fallback .. encoded(path) end
  return paths
end

local function autosave_target(path)
  local dir = custom_dir()
  if not dir then
    local parent = split(path)
    if core.file.writable(parent == "" and "." or parent) then return next_to(path) end
    dir = fallback_dir()
    if not dir then return next_to(path) end
  end
  make_dirs(dir)
  return dir .. encoded(path)
end

local function remove_autosave(path)
  for _, p in ipairs(autosave_paths(path)) do core.file.remove(p) end
end
M.remove_autosave = remove_autosave

---------------------------------------------------------------------------
-- Window title
---------------------------------------------------------------------------

local last_title_buf, last_title_name, last_title_dirty

-- A prompt does not change the title: it keeps naming the buffer the prompt was opened from.
local function update_title()
  if prompt.active() then return end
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
-- What ends in the background (a commit) changes the buffer outside any command.
hooks.add("post_event", update_title)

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

-- Forgets pending autosave work (after a save, load or revert). A declined autosave stays
-- declined: only saving ends that.
local function reset_autosave(buf)
  local st = autosave_state[buf]
  if st then
    st.edits = 0
    stop_autosave_timer(st)
  end
end

local function declined(buf)
  local st = autosave_state[buf]
  return st ~= nil and st.suspended == true
end
M.autosave_declined = declined

local function autosave(buf)
  reset_autosave(buf)
  if not buf.path or buf.binary or not buf:is_dirty() then return end
  local target = autosave_target(buf.path)
  -- A write follows links: one planted under this name would overwrite another file.
  local there = core.file.lstat(target)
  if there and there.type ~= "file" then
    echo.error("Autosave failed: " .. target .. " is not a regular file")
    return
  end
  local ok, err = core.file.write(buf.id, target, tonumber("600", 8))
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

-- A reload from disk leaves nothing to autosave; a suspension stays, the kept autosave is
-- still the user's.
hooks.add("after_revert", function(buf)
  local st = autosave_state[buf]
  if st then
    st.edits = 0
    stop_autosave_timer(st)
  end
end)

hooks.add("after_save", function(buf)
  if autosave_state[buf] then autosave_state[buf].suspended = nil end
  reset_autosave(buf)
  remove_autosave(buf.path)
  update_title()
end)

---------------------------------------------------------------------------
-- Save
---------------------------------------------------------------------------

-- Writes buf to `path` (default its own), asking about a file changed on disk or
-- write-protected. Returns whether it was saved.
local function save_to(buf, path)
  path = path or buf.path
  if buf.path and path ~= buf.path and fileops.same_file(path, buf.path) then
    if buffer.normalize_path(path) ~= buffer.normalize_path(buf.path) then
      echo.error("Save refused: " .. path .. " is another name of " .. buf.path)
      return false
    end
    path = buf.path
  end
  local subject = buf == buffer.current() and "File" or "File " .. path
  if path == buf.path and buf:disk_state() == "changed" then
    -- Until the buffer holds what is on disk: the file may change while the view is open.
    repeat
      local merged, err
      if vars.get("revert_conflict") ~= "ask" then merged, err = autorevert.merge_file(buf, true) end
      if err == "cancelled" or err == "busy" then
        echo.show("Save cancelled: "
          .. (err == "busy" and "a clash view is open" or "file on disk differs"))
        return false
      end
      if not merged then
        if not prompt.yes_no(subject .. " changed on disk; overwrite?") then
          echo.show("Save cancelled")
          return false
        end
        break
      end
    until buf:disk_state() == "same"
  end
  local st = core.file.stat(path)
  if (path ~= buf.path and st and not st.is_dir
        and not prompt.yes_no("File " .. path .. " exists; overwrite?"))
      or (st and not st.is_dir and not core.file.writable(path)
        and not prompt.yes_no("File " .. path .. " is write-protected; try to save anyway?")) then
    echo.show("Save cancelled")
    return false
  end
  local old, kept = buf.path, declined(buf)
  local ok, err = buf:save(path)
  if not ok then
    echo.error("Save failed: " .. tostring(err))
    return false
  end
  if old and old ~= buf.path and not kept then remove_autosave(old) end
  echo.show("Saved " .. buf.path)
  return true
end

-- Path text a file prompt starts with; "//" in it would read as a restart (sources.substitute).
local function prefill(path)
  return (path:gsub("//+", "/"))
end

commands.define("save_as", function(buf)
  buf = buf or buffer.current()
  local path = prompt.read("save as", {
    initial = prefill(buf.path or ""),
    source = sources.files({ preselect = "prompt" }),
  })
  if path == nil or path == "" then
    echo.show("Save cancelled")
    return
  end
  save_to(buf, sources.expand(path))
end, "save the buffer under a new path")

commands.define("save", function(buf)
  buf = buf or buffer.current()
  if not buf.path then return commands.run("save_as", buf) end
  save_to(buf)
end, "save the buffer")

---------------------------------------------------------------------------
-- Open, revert, recover
---------------------------------------------------------------------------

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
  edit.replace(buf, 0, buf:len(), "", { undo = false, allow_outside_narrow = true })
  undo.reset(buf)
  buf:visit_new(path)
  reset_view(buf)
  echo.show("(New file)")
  return true
end

-- The newest autosave of a file that is newer than the file itself, and the file's stat.
function M.newer_autosave(path)
  local fst = core.file.stat(path)
  local apath, ast
  for _, p in ipairs(autosave_paths(path)) do
    local st = core.file.stat(p)
    if st and not st.is_dir and (not fst or st.mtime_ns > fst.mtime_ns)
        and (not ast or st.mtime_ns > ast.mtime_ns) then
      apath, ast = p, st
    end
  end
  return apath, fst
end

commands.define("recover_autosave", function()
  local buf = buffer.current()
  if not buf.path then return end
  local apath, fst = M.newer_autosave(buf.path)
  if not apath then return end
  if not prompt.yes_no("Recover autosave?") then
    state_of(buf).suspended = true
    echo.show("Autosave " .. apath .. " kept; autosave is off for this buffer until it is saved")
    return
  end
  local tmp = core.buf.new()
  local ok, err = core.file.load(tmp, apath)
  local text = ok and core.buf.read(tmp, 0, core.buf.len(tmp))
  local crlf = ok and core.buf.crlf(tmp)
  core.buf.free(tmp)
  if not ok then
    echo.error("cannot read " .. apath .. ": " .. tostring(err))
    return
  end
  if not fst then
    core.buf.set_crlf(buf.id, crlf)
  elseif crlf and not core.buf.crlf(buf.id) then
    -- The file is not CRLF, so the autosave's "\r" belong to the text.
    text = text:gsub("\n", "\r\n")
  end
  if autosave_state[buf] then autosave_state[buf].suspended = nil end
  local narrow = package.loaded.narrow
  if narrow and narrow.widen then narrow.widen(buf) end
  -- The user said yes: a read-only verdict on the file does not stand in the way.
  buffer.with_writable(buf, function()
    edit.replace(buf, 0, buf:len(), text, { allow_outside_narrow = true })
  end)
  view.current():set_point(0)
  echo.show("Recovered " .. apath)
end, "restore the text from the autosave file")

local function display_target(target, other_window)
  local window = require "window"
  if other_window then
    window.display_buffer(target, { select = true, other = true })
  elseif window.current() then
    window.set_buffer(window.current(), target)
  else
    view.current():set_buffer(target)
    buffer.set_current(target)
  end
end

local function visit_dir(path, other_window)
  local ok_req, dired = pcall(require, "dired")
  local dbuf, err
  if ok_req and dired.open then
    dbuf, err = dired.open(path)
  end
  if not dbuf then
    echo.error(tostring(err or ("cannot open " .. path .. ": is_dir")))
    return nil
  end
  display_target(dbuf, other_window)
  if dbuf.dired and dbuf.dired.lines and dired.name_range then
    local v = view.current()
    local cur_line = dbuf:byte_to_line(v and v.buf == dbuf and v:point() or dbuf.saved_point or 0)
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
  return dbuf
end

function M.visit(path, other_window)
  local st = core.file.stat(path)
  if st and st.is_dir then return visit_dir(path, other_window) end
  local existing = buffer.find_by_path(path)
  if existing then
    display_target(existing, other_window)
    update_title()
    return existing
  end
  local target = buffer.new()
  local ok, err = load_file(target, path)
  if not ok then
    buffer.kill(target)
    if err == "cancelled" then
      echo.show("Open cancelled")
    else
      echo.error("cannot open " .. path .. ": " .. tostring(err))
    end
    return nil
  end
  display_target(target, other_window)
  hooks.run("buffer_opened", target)
  update_title()
  commands.run("recover_autosave")
  return target
end

---------------------------------------------------------------------------
-- File at point
---------------------------------------------------------------------------

local AT_POINT = 1024 -- bytes of the line examined on each side of point
local NAME_STOP = "%s\"'`<>()%[%]{},;|="
local NAME_TAIL = "^[^" .. NAME_STOP .. "]*"

-- `name` as prompt text when it names an existing file, seen from directory `dir`.
local function existing_file(name, dir)
  if not name:find("[%w_~]") then return nil end
  local full = name
  if name:sub(1, 1) ~= "/" and name ~= "~" and name:sub(1, 2) ~= "~/" then full = dir .. name end
  full = prefill(full)
  if core.file.stat(sources.expand(full)) then return full end
  return nil
end

-- The existing file named by the text around point, and the line a ":LINE" after it asks for.
local function file_at_point()
  local buf, v = buffer.current(), view.current()
  local dir = ""
  if buf.path then
    dir = split(buf.path)
  elseif buf.dired then
    dir = buf.dired.dir:gsub("/*$", "/")
  end
  local pos = v:point()
  local s, e = buf:line_bounds(buf:byte_to_line(pos))
  local from = math.max(s, pos - AT_POINT)
  local text = buf:read(from, math.min(e, pos + AT_POINT) - from)
  local at = pos - from
  local word = text:sub(1, at):reverse():match(NAME_TAIL):reverse() .. text:sub(at + 1):match(NAME_TAIL)
  local found = existing_file(word, dir) or existing_file((word:gsub("[.:]+$", "")), dir)
  if found then return found end
  local name, line = word:match("^([^:]+):(%d+)%f[^%d]")
  found = name and existing_file(name, dir)
  if found then return found, tonumber(line) end
  return nil
end

local function do_open_file(other_window)
  local buf = buffer.current()
  local dir = buf and buf.path and prefill(split(buf.path)) or ""
  local guess, line = file_at_point()
  local keys
  if guess then
    keys = {
      -- Emacs "future history": past the newest entry comes the file at point.
      ["M-n"] = function(state)
        local before = state.text
        state.newer()
        if state.text == before then state.text = guess end
      end,
    }
  end
  local path = prompt.read("open", {
    initial = guess and vars.get("find_file_at_point") and guess or dir,
    source = sources.files(),
    keys = keys,
  })
  if path == nil or path == "" then
    echo.show("Open cancelled")
    return
  end
  path = sources.expand(path)
  local target = M.visit(path, other_window)
  if target and line and path == sources.expand(guess) then
    local v = view.current()
    v:set_point(target:line_to_byte(math.max(0, math.min(line, target:line_count()) - 1)))
  end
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
  view.current():set_point(buf:cluster_start(math.min(pos, buf:len())))
  if not declined(buf) then remove_autosave(buf.path) end
  update_title()
  echo.show("Reverted " .. buf.path)
end, "reload the file from disk")

---------------------------------------------------------------------------
-- Write region
---------------------------------------------------------------------------

commands.define("write_region", function()
  local buf = buffer.current()
  local from, to = view.current():selection()
  if not from then from, to = 0, buf:len() end
  local text, crlf = buf:read(from, to - from), core.buf.crlf(buf.id)
  local path = prompt.read("write region", {
    initial = buf.path and prefill(split(buf.path)) or "",
    source = sources.files({ preselect = "prompt" }),
  })
  if path == nil or path == "" then
    echo.show("Write cancelled")
    return
  end
  path = sources.expand(path)
  local st = core.file.stat(path)
  if st then
    if st.is_dir or not core.file.writable(path) then
      echo.error("Write failed: " .. path .. (st.is_dir and " is a directory" or " is write-protected"))
      return
    end
    if not prompt.yes_no("File " .. path .. " exists; overwrite?") then
      echo.show("Write cancelled")
      return
    end
  end
  local tmp = core.buf.new()
  if text ~= "" then core.buf.insert(tmp, 0, text) end
  core.buf.set_crlf(tmp, crlf)
  local ok, err = core.file.write(tmp, path)
  core.buf.free(tmp)
  if ok then
    echo.show("Wrote " .. path)
  else
    echo.error("Write failed: " .. tostring(err))
  end
end, "write the region (or the whole buffer) to a file")

---------------------------------------------------------------------------
-- Diff of a buffer against its file
---------------------------------------------------------------------------

local DIFF_MAX_BYTES = 4 * 1024 * 1024 -- differing text, both sides together
local DIFF_MAX_LINES = 20000           -- differing lines per side
local DIFF_MAX_EDITS = 1000            -- lines added plus removed
local DIFF_CONTEXT = 3
local TOO_DIFFERENT = "The buffer and the file differ too much to show a diff.\n"

-- Lines with their newlines, or nil when there are too many.
local function lines_of(text)
  local lines, from = {}, 1
  while from <= #text do
    if #lines == DIFF_MAX_LINES then return nil end
    local nl = text:find("\n", from, true) or #text
    lines[#lines + 1] = text:sub(from, nl)
    from = nl + 1
  end
  return lines
end

-- Myers' shortest edit script from lines a to lines b as { {" " | "-" | "+", line}... },
-- nil when it takes more than DIFF_MAX_EDITS.
local function line_diff(a, b)
  local n, m = #a, #b
  local v, trace = { [1] = 0 }, {}
  local edits
  for d = 0, math.min(n + m, DIFF_MAX_EDITS) do
    local row = {}
    trace[d] = row
    for k = -d, d, 2 do
      local x
      if k == -d or (k ~= d and v[k - 1] < v[k + 1]) then x = v[k + 1] else x = v[k - 1] + 1 end
      local y = x - k
      while x < n and y < m and a[x + 1] == b[y + 1] do x, y = x + 1, y + 1 end
      v[k], row[k] = x, x
      if x >= n and y >= m then
        edits = d
        break
      end
    end
    if edits then break end
  end
  if not edits then return nil end
  local reversed, x, y = {}, n, m
  local function emit(tag, line) reversed[#reversed + 1] = { tag, line } end
  for d = edits, 1, -1 do
    local k, prev = x - y, trace[d - 1]
    local insert = k == -d or (k ~= d and prev[k - 1] < prev[k + 1])
    local px = insert and prev[k + 1] or prev[k - 1]
    local py = px - (insert and k + 1 or k - 1)
    local sx = insert and px or px + 1
    while x > sx do
      emit(" ", a[x])
      x, y = x - 1, y - 1
    end
    emit(insert and "+" or "-", insert and b[y] or a[x])
    x, y = px, py
  end
  while x > 0 do
    emit(" ", a[x])
    x = x - 1
  end
  local ops = {}
  for i = #reversed, 1, -1 do ops[#ops + 1] = reversed[i] end
  return ops
end

-- Unified hunks of `ops`, whose first lines are line `first` of both texts.
local function hunks(ops, first, out)
  local i, old_line, new_line = 1, first, first
  local function advance(upto)
    while i < upto do
      local tag = ops[i][1]
      if tag ~= "+" then old_line = old_line + 1 end
      if tag ~= "-" then new_line = new_line + 1 end
      i = i + 1
    end
  end
  local change = 1
  while true do
    while change <= #ops and ops[change][1] == " " do change = change + 1 end
    if change > #ops then return end
    local last = change
    for j = change + 1, #ops do
      if ops[j][1] ~= " " then
        if j - last - 1 > 2 * DIFF_CONTEXT then break end
        last = j
      end
    end
    local from, to = math.max(i, change - DIFF_CONTEXT), math.min(#ops, last + DIFF_CONTEXT)
    advance(from)
    local old_count, new_count, body = 0, 0, {}
    for j = from, to do
      local tag, line = ops[j][1], ops[j][2]
      if tag ~= "+" then old_count = old_count + 1 end
      if tag ~= "-" then new_count = new_count + 1 end
      body[#body + 1] = tag .. line
      if line:sub(-1) ~= "\n" then body[#body + 1] = "\n\\ No newline at end of file\n" end
    end
    out[#out + 1] = string.format("@@ -%d,%d +%d,%d @@\n", old_count == 0 and old_line - 1 or old_line,
      old_count, new_count == 0 and new_line - 1 or new_line, new_count)
    out[#out + 1] = table.concat(body)
    change = to + 1
  end
end

local function diff_text(buf)
  local tmp = core.buf.new()
  local ok, err = core.file.load(tmp, buf.path)
  local old = ok and core.buf.read(tmp, 0, core.buf.len(tmp)) or ""
  local crlf = ok and core.buf.crlf(tmp)
  core.buf.free(tmp)
  if not ok and err ~= "not_found" then return "Cannot read " .. buf.path .. ": " .. err .. "\n" end
  local new = buf:text()
  if old == new then
    if ok and crlf ~= core.buf.crlf(buf.id) then return "Only the line endings differ.\n" end
    return ok and "No differences.\n" or "The file does not exist and the buffer is empty.\n"
  end
  -- Only the differing middle, widened to whole lines of context, is split and compared.
  local head, tail = autorevert.common_affixes(old, new)
  local first = buf:byte_to_line(head)
  local start_line = math.max(0, first - DIFF_CONTEXT)
  local start = buf:line_to_byte(start_line)
  local last = buf:byte_to_line(buf:len() - tail) + DIFF_CONTEXT + 1
  local finish = last < buf:line_count() and buf:line_to_byte(last) or buf:len()
  local old_finish = finish + #old - #new
  if (finish - start) + (old_finish - start) > DIFF_MAX_BYTES then return TOO_DIFFERENT end
  local a, b = lines_of(old:sub(start + 1, old_finish)), lines_of(new:sub(start + 1, finish))
  local ops = a and b and line_diff(a, b)
  if not ops then return TOO_DIFFERENT end
  local out = { "--- " .. buf.path .. " (on disk)\n", "+++ " .. buf.path .. " (buffer)\n" }
  hunks(ops, start_line + 1, out)
  return table.concat(out)
end

-- Shows the diff in another window and returns that window.
local function show_diff(buf)
  local text = diff_text(buf)
  local out = buffer.get_or_create("*Diff*", { special = true, read_only = true })
  local narrow = package.loaded.narrow
  if narrow and narrow.widen then narrow.widen(out) end
  buffer.with_writable(out, function()
    edit.replace(out, 0, out:len(), text, { undo = false, force = true })
  end)
  undo.reset(out)
  local win = require("window").display_buffer(out)
  win.view:set_point(0)
  win.view.scroll_line = 0
  return win
end

---------------------------------------------------------------------------
-- Save some buffers, quit
---------------------------------------------------------------------------

local function modified_file(buf)
  return buf.alive and not buf.special and buf.path and buf:is_dirty()
end

-- "y" | "n" | "!" | "q", or nil when cancelled.
local function ask_save(buf)
  local answer, diff_win
  local function reply(value)
    return function(state)
      answer = value
      state.accept()
    end
  end
  local function scroll(direction)
    return function()
      if diff_win then diff_win.view:scroll(direction * math.max(1, diff_win.view:visible_lines() - 2)) end
    end
  end
  local yes, no, stop = reply("y"), reply("n"), reply("q")
  prompt.read("Save file " .. buf.path .. "? (y, n, !, d, q)", {
    exclusive = true,
    keys = {
      y = yes, ["S-y"] = yes, space = yes,
      n = no, ["S-n"] = no, backspace = no, delete = no,
      ["!"] = reply("!"),
      q = stop, ["S-q"] = stop, enter = stop,
      d = function() diff_win = show_diff(buf) end,
      ["C-v"] = scroll(1), ["M-v"] = scroll(-1),
    },
  })
  if diff_win and not diff_win.deleted then require("window").quit_window(diff_win) end
  return answer
end

-- Asks about each modified file buffer (`all`: saves them without asking). False when
-- cancelled or a save did not happen.
local function save_some(all)
  for _, buf in ipairs(buffer.list()) do
    if modified_file(buf) then
      local answer = "!"
      if not all then answer = ask_save(buf) end
      if not answer then
        echo.show("Quit")
        return false
      end
      if answer == "q" then break end
      all = all or answer == "!"
      if answer ~= "n" and not save_to(buf) then return false end
    end
  end
  return true
end

local function any_buffer(pred)
  for _, buf in ipairs(buffer.list()) do
    if pred(buf) then return true end
  end
  return false
end

commands.define("save_some_buffers", function()
  local all = commands.prefix_arg ~= nil
  if not any_buffer(modified_file) then
    echo.show("(No files need saving)")
    return
  end
  save_some(all)
end, "save modified file buffers, asking about each")

local function unsaved(buf)
  return not buf.special and buf:is_dirty()
end

local quitting = false

local function quit()
  if not save_some(commands.prefix_arg ~= nil) then return end
  if any_buffer(unsaved) and not prompt.yes_no("Modified buffers exist; exit anyway?") then
    echo.show("Quit cancelled")
    return
  end
  local busy = require("terminal").busy()
  if busy and not prompt.yes_no("A program is running in " .. busy.name .. "; exit anyway?") then
    echo.show("Quit cancelled")
    return
  end
  hooks.run("quit")
  core.sys.quit()
end

commands.define("quit", function()
  -- Closing the window again while a question is open must not ask a second time over it.
  if quitting then return end
  quitting = true
  local ok, err = pcall(quit)
  quitting = false
  if not ok then error(err, 0) end
end, "quit, asking about unsaved buffers")

modes.define_segment("binary", "right", 55, function(v)
  if v.buf.binary then return "Binary" end
end)

update_title()

return M
