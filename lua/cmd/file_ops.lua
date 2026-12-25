-- cmd.file_ops: file and buffer convenience commands, recent files, and save-place state.
--
-- Commands
--   insert_file           C-x i     prompt "Insert file" (file completion) and insert its text at
--                                   point as one undo step; errors are echoed and the buffer
--                                   is unchanged
--   find_alternate_file   C-x C-v   prompt "Find alternate file" then replace the current
--                                   buffer with the chosen file; a modified buffer asks
--                                   "Discard unsaved changes?" first; an existing buffer is
--                                   visited and the old one killed (special buffers stay);
--                                   a load failure leaves the old buffer current
--   rename_file_and_buffer          prompt "Rename file" (initial: current path) and move the
--                                   current buffer's file with fileops.move, updating the buffer
--                                   path/name; a directory as target takes the file, as mv
--                                   does; an existing target asks "File <to> exists; overwrite?"
--                                   first, and a failed move leaves buffer and disk unchanged
--   delete_file_and_buffer          asks "Delete <path> and kill its buffer?" (adding ", losing
--                                   its unsaved changes"), then deletes the current buffer's
--                                   file with fileops.delete and kills the buffer; a
--                                   failure keeps both
--   copy_buffer_path                copy the current buffer's absolute file path to the clipboard
--   recent_files          C-x C-r   prompt "Recent files" with completion over the recent files
--                                   list and visit the chosen file
--
-- Variables
--   save_place   (boolean, default true) remember point and scroll per file between sessions
--   recentf      (boolean, default true) keep the recent files list between sessions
--
-- State tables: "save_place" (path -> { point, scroll_line, scroll_x, follow, stamp },
-- bounded to 200 files, least recently used evicted) and "recentf" (newest-first array of
-- absolute paths, bounded to 100). Both merge with disk before writing and are ignored when
-- their variable is false. Places are restored when a buffer is opened, so a command-line
-- "+LINE" (applied after buffer_opened) still wins.
local core = require "core"
local commands = require "commands"
local prompt = require "prompt"
local buffer = require "buffer"
local view = require "view"
local window = require "window"
local edit = require "edit"
local echo = require "echo"
local vars = require "vars"
local hooks = require "hooks"
local fileops = require "fileops"
local state = require "state"
local sources = require "completion_sources"

local M = {}

local MAX_PLACES = 200
local MAX_RECENT = 100

vars.define("save_place", {
  default = true,
  type = "boolean",
  doc = "Remember point and scroll position per file between sessions.",
})

vars.define("recentf", {
  default = true,
  type = "boolean",
  doc = "Keep and update the recent files list between sessions.",
})

---------------------------------------------------------------------------
-- Save place
---------------------------------------------------------------------------

local place_table = nil
local place_clock = 0

local function place_data()
  if not state.is_enabled() or not vars.get("save_place") then return nil end
  local t = state.get("save_place")
  if t ~= place_table then
    place_table = t
    local maxstamp = 0
    for _, e in pairs(t) do
      if type(e) == "table" and type(e.stamp) == "number" and e.stamp > maxstamp then
        maxstamp = e.stamp
      end
    end
    local now = core.sys.now()
    if now > place_clock then place_clock = now end
    if maxstamp >= place_clock then place_clock = maxstamp + 1 end
  end
  return t
end

local function next_stamp()
  local now = core.sys.now()
  if now > place_clock then place_clock = now else place_clock = place_clock + 1 end
  return place_clock
end

local function prune_places(t, max)
  local entries = {}
  for path, entry in pairs(t) do
    if type(path) == "string" and type(entry) == "table" then
      entries[#entries + 1] = path
    else
      t[path] = nil
    end
  end
  if #entries > max then
    table.sort(entries, function(a, b)
      local sa = tonumber(t[a].stamp) or 0
      local sb = tonumber(t[b].stamp) or 0
      if sa ~= sb then return sa > sb end
      return a < b
    end)
    for i = max + 1, #entries do t[entries[i]] = nil end
  end
end

state.set_merge("save_place", function(local_t, disk_t)
  for path, dent in pairs(disk_t) do
    if type(path) == "string" and type(dent) == "table" then
      local lent = local_t[path]
      if type(lent) ~= "table" then
        local copy = {}
        for k, v in pairs(dent) do copy[k] = v end
        local_t[path] = copy
      else
        local ls = tonumber(lent.stamp) or 0
        local ds = tonumber(dent.stamp) or 0
        if ds > ls then
          for k in pairs(lent) do lent[k] = nil end
          for k, v in pairs(dent) do lent[k] = v end
        end
      end
    end
  end
  prune_places(local_t, MAX_PLACES)
  return local_t
end)

local function norm_path(buf)
  local p = buf.path
  if buf._place_path_src ~= p then
    buf._place_path_src = p
    buf._place_path = buffer.normalize_path(p)
  end
  return buf._place_path
end

local function record_place(buf, v)
  if not buf or not buf.alive or buf.special or not buf.path then return end
  if not v or v.buf ~= buf then return end
  local t = place_data()
  if not t then return end
  local path = norm_path(buf)
  local point = v:point()
  local scroll_line = v.scroll_line
  local scroll_x = v.scroll_x
  local follow = v.follow and true or false
  local e = t[path]
  if type(e) ~= "table" then
    local count = 0
    for _ in pairs(t) do count = count + 1 end
    if count >= MAX_PLACES then
      local oldest_path, oldest_stamp
      for p, ent in pairs(t) do
        local stamp = type(ent) == "table" and tonumber(ent.stamp) or -1
        if not oldest_stamp or stamp < oldest_stamp then
          oldest_path, oldest_stamp = p, stamp
        end
      end
      if oldest_path then t[oldest_path] = nil end
    end
    e = {}
    t[path] = e
  elseif e.point == point and e.scroll_line == scroll_line
      and e.scroll_x == scroll_x and e.follow == follow then
    return
  end
  e.point = point
  e.scroll_line = scroll_line
  e.scroll_x = scroll_x
  e.follow = follow
  e.stamp = next_stamp()
  state.touch("save_place")
end

local function restore_place(buf)
  if not buf or buf.special or not buf.path then return end
  if not state.is_enabled() or not vars.get("save_place") then return end
  local t = state.get("save_place")
  local e = t[buffer.normalize_path(buf.path)]
  if type(e) ~= "table" then return end
  local v = view.current()
  if not v or v.buf ~= buf then return end
  local len = buf:len()
  local point = tonumber(e.point) or 0
  if point < 0 then point = 0 elseif point > len then point = len end
  point = buf:cluster_start(point)
  local lines = buf:line_count()
  local scroll_line = tonumber(e.scroll_line) or 0
  if scroll_line < 0 then
    scroll_line = 0
  elseif scroll_line > lines - 1 then
    scroll_line = math.max(0, lines - 1)
  end
  local scroll_x = tonumber(e.scroll_x) or 0
  if scroll_x < 0 then scroll_x = 0 end
  v:set_point(point)
  v.scroll_line = scroll_line
  v.scroll_x = scroll_x
  v.follow = e.follow ~= false
  v:invalidate()
end

hooks.add("buffer_opened", restore_place)

state.on_save(function()
  if not vars.get("save_place") then return end
  local seen = {}
  for _, w in ipairs(window.all()) do
    local v = w.view
    if v and v.buf and not v.buf.special and v.buf.path then
      if v.follow then v:ensure_visible() end
      record_place(v.buf, v)
      seen[v.buf] = true
    end
  end
  local v = view.current()
  if v and v.buf and not v.buf.special and v.buf.path and not seen[v.buf] then
    if v.follow then v:ensure_visible() end
    record_place(v.buf, v)
  end
end)

hooks.add("pre_event", function()
  if not state.is_enabled() or not vars.get("save_place") then return end
  local buf, v = buffer.current(), view.current()
  if buf and not buf.special and buf.path then record_place(buf, v) end
end)

hooks.add("pre_command", function()
  if not state.is_enabled() or not vars.get("save_place") then return end
  local buf, v = buffer.current(), view.current()
  if buf and not buf.special and buf.path then record_place(buf, v) end
end)

hooks.add("post_command", function(name)
  if not state.is_enabled() or not vars.get("save_place") then return end
  if name == "quit" then
    for _, w in ipairs(window.all()) do
      local v = w.view
      if v and v.buf and v.buf.path then record_place(v.buf, v) end
    end
  end
  local buf, v = buffer.current(), view.current()
  if buf and not buf.special and buf.path then record_place(buf, v) end
end)

---------------------------------------------------------------------------
-- Recent files
---------------------------------------------------------------------------

local function recent_data()
  if not state.is_enabled() or not vars.get("recentf") then return nil end
  return state.get("recentf")
end

local function note_recent(path)
  if not path then return end
  local t = recent_data()
  if not t then return end
  local norm = buffer.normalize_path(path)
  local idx
  for i = 1, #t do
    if t[i] == norm then
      idx = i
      break
    end
  end
  if idx == 1 then return end
  if idx then
    table.remove(t, idx)
  elseif #t >= MAX_RECENT then
    table.remove(t, #t)
  end
  table.insert(t, 1, norm)
  state.touch("recentf")
end

state.set_merge("recentf", function(local_t, disk_t)
  local out, seen = {}, {}
  local function add(v)
    if type(v) == "string" and not seen[v] then
      seen[v] = true
      out[#out + 1] = v
    end
  end
  local in_disk, in_local = {}, {}
  for i = 1, #disk_t do
    local v = disk_t[i]
    if type(v) == "string" then in_disk[v] = true end
  end
  for i = 1, #local_t do
    local v = local_t[i]
    if type(v) == "string" then in_local[v] = true end
  end
  -- Entries only one process knows about are the newest additions; keep them before
  -- shared history so the bound evicts old shared entries instead of fresh ones.
  for i = 1, #local_t do
    local v = local_t[i]
    if type(v) == "string" and not in_disk[v] then add(v) end
  end
  for i = 1, #disk_t do
    local v = disk_t[i]
    if type(v) == "string" and not in_local[v] then add(v) end
  end
  for i = 1, #local_t do add(local_t[i]) end
  for i = 1, #disk_t do add(disk_t[i]) end
  while #out > MAX_RECENT do table.remove(out) end
  for k in pairs(local_t) do local_t[k] = nil end
  for i = 1, #out do local_t[i] = out[i] end
  return local_t
end)

hooks.add("buffer_opened", function(buf)
  if buf and buf.path then note_recent(buf.path) end
end)

hooks.add("after_save", function(buf)
  if buf and buf.path then note_recent(buf.path) end
end)

---------------------------------------------------------------------------
-- Opening a path (shared by recent_files and find_alternate_file)
---------------------------------------------------------------------------

local function show_in_current_window(target)
  local w = window.current()
  if w then
    window.set_buffer(w, target)
  else
    view.current():set_buffer(target)
    buffer.set_current(target)
  end
end

-- Loads path into the current window, reusing an existing buffer. Returns the buffer and
-- true when it was newly opened; nil on failure.
local function open_target(path)
  path = sources.expand(path)
  local st = core.file.stat(path)
  if st and st.is_dir then
    local dired = require "dired"
    local dbuf, err
    if dired.open then dbuf, err = dired.open(path) end
    if not dbuf then
      echo.error("cannot open " .. path .. ": " .. tostring(err or "is_dir"))
      return nil
    end
    show_in_current_window(dbuf)
    return dbuf, false
  end
  local existing = buffer.find_by_path(path)
  if existing then
    show_in_current_window(existing)
    return existing, false
  end
  local target = buffer.new()
  local ok, err = target:load(path)
  if ok then
    show_in_current_window(target)
    hooks.run("buffer_opened", target)
    if commands.get("recover_autosave") then commands.run("recover_autosave") end
    return target, true
  elseif err == "not_found" then
    target:set_path(path)
    show_in_current_window(target)
    echo.show("(New file)")
    hooks.run("buffer_opened", target)
    return target, true
  end
  buffer.kill(target)
  echo.error("cannot open " .. path .. ": " .. tostring(err))
  return nil
end

commands.define("recent_files", function()
  if not vars.get("recentf") then
    echo.show("Recent files disabled")
    return
  end
  local t = state.get("recentf")
  local names = {}
  for i = 1, #t do names[#names + 1] = t[i] end
  if #names == 0 then
    echo.show("No recent files")
    return
  end
  local text = prompt.read("Recent files", {
    source = sources.names(function() return names end, "none"),
  })
  if text == nil or text == "" then
    echo.show("Open cancelled")
    return
  end
  local path = sources.expand(text)
  open_target(path)
end, "Prompt with completion over recently visited files and open the chosen file")

---------------------------------------------------------------------------
-- Insert file
---------------------------------------------------------------------------

commands.define("insert_file", function()
  local text = prompt.read("Insert file", { source = sources.files() })
  if text == nil or text == "" then
    echo.show("Insert cancelled")
    return
  end
  local path = sources.expand(text)
  local tmp = buffer.new(" *insert*", { special = true })
  local ok, err = tmp:load(path)
  if not ok then
    buffer.kill(tmp)
    echo.error("cannot insert " .. path .. ": " .. tostring(err))
    return
  end
  local content = tmp:text()
  buffer.kill(tmp)
  local buf, v = buffer.current(), view.current()
  local pos = edit.insert(buf, v:point(), content)
  v:set_point(pos)
  echo.show("Inserted " .. path)
end, "Insert the contents of a file at point")

---------------------------------------------------------------------------
-- Find alternate file
---------------------------------------------------------------------------

commands.define("find_alternate_file", function()
  local buf = buffer.current()
  local text = prompt.read("Find alternate file", {
    initial = buf.path or "",
    source = sources.files(),
  })
  if text == nil or text == "" then
    echo.show("Find alternate file cancelled")
    return
  end
  if buf:is_dirty() and not buf.special then
    if not prompt.yes_no("Discard unsaved changes?") then
      echo.show("Find alternate file cancelled")
      return
    end
  end
  local path = sources.expand(text)
  local existing = buffer.find_by_path(path)
  if existing == buf then return end
  local old = buf
  local target = open_target(path)
  if not target then return end
  if old and old ~= target and old.alive and not old.special then
    buffer.kill(old)
  end
end, "Replace the current buffer with another file")

---------------------------------------------------------------------------
-- Rename, delete, copy path
---------------------------------------------------------------------------

local function backup_path(to)
  local base = to .. ".cub-overwrite-backup"
  if not fileops.exists(base) then return base end
  local n = 1
  while fileops.exists(base .. "." .. n) do n = n + 1 end
  return base .. "." .. n
end

commands.define("rename_file_and_buffer", function(path)
  if path == nil then
    local buf = buffer.current()
    path = buf and buf.path
  end
  if not path then
    echo.error("Buffer is not visiting a file")
    return
  end
  local from = path
  local text = prompt.read("Rename file", {
    initial = from,
    source = sources.files({ preselect = "prompt" }),
  })
  if text == nil or text == "" then
    echo.show("Rename cancelled")
    return
  end
  local to = sources.expand(text)
  -- Onto a directory: into it, as mv does.
  local dst = core.file.stat(to)
  if dst and dst.is_dir then
    to = to:gsub("/+$", "") .. "/" .. from:match("[^/]*$")
  elseif to:sub(-1) == "/" then
    echo.error("Rename failed: " .. to .. " is not a directory")
    return
  end
  if to == from then return end
  if fileops.same_file(from, to) then
    echo.error("Rename refused: " .. to .. " is the same file as " .. from)
    return
  end
  if buffer.normalize_path(to) == buffer.normalize_path(from) then return end
  local backup
  local there = core.file.lstat(to)
  if there then
    if there.type == "dir" then
      echo.error("Rename failed: " .. to .. " is a directory")
      return
    end
    if not prompt.yes_no("File " .. to .. " exists; overwrite?") then
      echo.show("Rename cancelled")
      return
    end
    -- Not fileops.move: a buffer visiting `to` stays on that name, never on the backup.
    backup = backup_path(to)
    local bok, berr = core.file.rename(to, backup)
    if not bok then
      echo.error("Rename failed: " .. to .. ": " .. tostring(berr))
      return
    end
  end
  local ok, err = fileops.move(from, to)
  if not ok then
    if backup then core.file.rename(backup, to) end
    echo.error("Rename failed: " .. tostring(err))
    return
  end
  if backup then
    local dok, derr = fileops.delete(backup)
    if not dok then echo.error("Rename cleaned up with backup left at " .. backup .. ": " .. tostring(derr)) end
  end
  echo.show("Renamed " .. from .. " to " .. to)
end, "Rename the current buffer's file on disk and update the buffer")

commands.define("delete_file_and_buffer", function(path)
  local buf
  if path == nil then
    buf = buffer.current()
    path = buf and buf.path
  end
  if not path then
    echo.error("Buffer is not visiting a file")
    return
  end
  local target = path
  local question = "Delete " .. buffer.normalize_path(target) .. " and kill its buffer"
  for _, b in ipairs(buf and { buf } or fileops.visiting(target)) do
    if b:is_dirty() then
      question = question .. ", losing its unsaved changes"
      break
    end
  end
  if not prompt.yes_no(question .. "?") then
    echo.show("Delete cancelled")
    return
  end
  local ok, err = fileops.delete(target)
  if not ok then
    echo.error("Delete failed: " .. tostring(err))
    return
  end
  if buf then
    if buf.alive then buffer.kill(buf) end
  else
    for _, b in ipairs(fileops.visiting(target)) do
      if b.alive then buffer.kill(b) end
    end
  end
  echo.show("Deleted " .. target)
end, "Delete the current buffer's file and kill the buffer")

commands.define("copy_buffer_path", function(buf)
  buf = buf or buffer.current()
  if not buf.path then
    echo.error("Buffer is not visiting a file")
    return
  end
  local path = buffer.normalize_path(buf.path)
  core.sys.clip_set(path)
  echo.show("Copied " .. path)
end, "Copy the current buffer's file path to the clipboard")

return M
