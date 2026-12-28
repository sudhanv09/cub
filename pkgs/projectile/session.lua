-- projectile.session: named workspaces.
--
-- What is open is what is saved: every buffer that can be reopened (files, Dired, VCS status
-- and history views) in buffer-list order, all tabs with their splits, and the bookmarks.
-- Without an open session none of it is written.
--
-- Each session is a state table of its own, "session-<encoded name>", holding { name, used,
-- buffers = entries, tabs = { { name?, tree } }, active_tab, bookmarks }. An entry is
-- { kind = "file"|"dired"|"status"|"history", path, file?, point }. The cub that has a
-- session open holds a lock on it, so it is the only writer and never merges with the disk.
local N = require "projectile.needs"
local Bookmarks = require "projectile.bookmarks"
local Unsaved = require "projectile.unsaved"

local M = {}

M.auto_save = true

local MAX_PLAIN = 100 -- longer encoded names are cut and hashed to stay a legal file name
local HASH = ("%x"):rep(16)

-- The open session: { name, key, release, held = entries whose folder is missing, restoring }.
local active = nil

---------------------------------------------------------------------------
-- Names and files
---------------------------------------------------------------------------

local function hash(s)
  local h = 0xcbf29ce484222325ULL -- FNV-1a
  for i = 1, #s do h = bit.bxor(h, s:byte(i)) * 0x100000001b3ULL end
  return bit.tohex(h)
end

-- The state table name of a session: any typed name, safe as a file name.
local function key_of(name)
  local enc = name:gsub("[^A-Za-z0-9%-]", function(c) return string.format("_%02x", c:byte()) end)
  if #enc > MAX_PLAIN then enc = enc:sub(1, 80) .. "." .. hash(name) end
  return "session-" .. enc
end

local function exists(key)
  return N.stat(N.state.dir() .. "/" .. key) ~= nil
end

-- Saved sessions, most recently written first.
local function saved()
  local dir = N.state.is_enabled() and N.state.dir()
  local out = {}
  for _, f in ipairs(dir and N.list_dir(dir) or {}) do
    if f:match("^session%-[%w_%-]*$") or f:match("^session%-[%w_%-]*%." .. HASH .. "$") then
      local data = N.state.read(f)
      local st = data and type(data.name) == "string" and key_of(data.name) == f and N.stat(dir .. "/" .. f)
      if st then out[#out + 1] = { name = data.name, used = tonumber(data.used) or 0, mtime = st.mtime_ns } end
    end
  end
  table.sort(out, function(a, b)
    if a.used ~= b.used then return a.used > b.used end
    if a.mtime ~= b.mtime then return a.mtime > b.mtime end
    return a.name < b.name
  end)
  for i = 1, #out do out[i] = out[i].name end
  return out
end

-- Locks session `name`; returns its key and the release function, or nil after saying why.
local function claim(name)
  local key = key_of(name)
  local release, err = N.state.lock(key)
  if release then return key, release end
  cub.echo.error(err == "busy" and ("Session " .. name .. " is open in another cub") or err)
end

---------------------------------------------------------------------------
-- Capture
---------------------------------------------------------------------------

-- What reopens `buf`, or nil for a buffer sessions do not keep.
local function entry_of(buf)
  if buf.dired then return { kind = "dired", path = buf.dired.dir } end
  if buf.vcs then return { kind = "status", path = buf.vcs.repo.root } end
  if buf.vcs_history then
    local st = buf.vcs_history
    return { kind = "history", path = st.repo.root, file = st.path }
  end
  if buf.path and buf.path ~= "" then return { kind = "file", path = buf.path } end
end

local function id_of(e)
  return e.kind .. "\0" .. e.path .. "\0" .. (e.file or "")
end

-- A window snapshot as plain data; notes in `points` where each buffer is being looked at.
local function plain(node, points, on_screen)
  if node.dir then
    return {
      dir = node.dir, ratio = node.ratio,
      a = plain(node.a, points, on_screen), b = plain(node.b, points, on_screen),
    }
  end
  local buf = node.buf
  local leaf = entry_of(buf) or { special = buf.name }
  leaf.point, leaf.scroll_line, leaf.scroll_x = node.point, node.scroll_line, node.scroll_x
  leaf.follow, leaf.selected = node.follow, node.selected
  if not points[buf] or (on_screen and node.selected) then points[buf] = node.point end
  return leaf
end

local function capture(data)
  local points = {}
  -- With a prompt open a preview may stand in a window: keep the layout captured before.
  if not N.minibuffer.active() then
    local current = N.tabs.index()
    local tabs = {}
    for i, tab in ipairs(N.tabs.snapshots()) do
      tabs[i] = { name = tab.name, tree = plain(tab.tree, points, i == current) }
    end
    data.tabs, data.active_tab = tabs, current
  end
  local buffers, seen = {}, {}
  for _, buf in ipairs(cub.buffer.list()) do
    local e = entry_of(buf)
    if e then
      e.point = points[buf] or buf.saved_point
      buffers[#buffers + 1] = e
      seen[id_of(e)] = true
    end
  end
  for _, e in ipairs(active.held) do
    if not seen[id_of(e)] then buffers[#buffers + 1] = e end
  end
  data.buffers = buffers
  data.bookmarks = Bookmarks.all()
  data.used = os.time()
end

local function save()
  capture(N.state.get(active.key))
  N.state.touch(active.key)
  return N.state.flush(active.key)
end

-- A held entry that is opened after all is an ordinary buffer: killing it removes it.
function M.opened(buf)
  local e = active and entry_of(buf)
  if not e then return end
  for i = #active.held, 1, -1 do
    if id_of(active.held[i]) == id_of(e) then table.remove(active.held, i) end
  end
end

-- Run by every state flush (periodic and on quit).
function M.autosave()
  if active and M.auto_save and not active.restoring then capture(N.state.get(active.key)) end
end

---------------------------------------------------------------------------
-- Restore
---------------------------------------------------------------------------

-- "ok"; "gone" when its folder is there without it; "missing" when the folder is gone too
-- (an unplugged drive), so the entry has to be kept.
local function presence(e)
  local st = N.stat(e.path)
  if st and st.is_dir == (e.kind ~= "file") then return "ok" end
  local parent = e.path:match("^(.*)/")
  local pst = N.stat(parent == "" and "/" or parent)
  return pst and pst.is_dir and "gone" or "missing"
end

local function set_point(buf, point)
  local v = cub.view.current()
  if v.buf == buf then
    v:set_point(buf:cluster_start(math.max(0, math.min(tonumber(point) or 0, buf:len()))))
  end
end

-- The buffer of entry `e`, or nil and whether the entry stays in the session.
local function reopen(e)
  local there = presence(e)
  if there ~= "ok" then return nil, there == "missing" end
  if e.kind == "file" or e.kind == "dired" then
    local buf = (e.kind == "file" and N.visit or N.open_dir)(e.path)
    if not buf then return nil, true end
    set_point(buf, e.point)
    return buf
  end
  local kind, root = N.vcs_detect(e.path)
  if root ~= e.path then return nil, false end
  if e.kind == "status" then return N.status_view(kind, root) end
  return N.history_view(kind, root, e.file)
end

-- A saved tree as a window.restore snapshot; leaves without a buffer collapse their split.
local function live_tree(node, bufs)
  if node.dir then
    local a, b = live_tree(node.a, bufs), live_tree(node.b, bufs)
    if a and b then return { dir = node.dir, ratio = node.ratio, a = a, b = b } end
    return a or b
  end
  local buf
  if node.kind then
    buf = bufs[id_of(node)]
  elseif node.special then
    buf = cub.buffer.get(node.special)
  end
  if not buf then return nil end
  return {
    buf = buf, point = node.point or 0, scroll_line = node.scroll_line or 0,
    scroll_x = node.scroll_x or 0, follow = node.follow, selected = node.selected,
  }
end

local function restore_layout(data, bufs)
  local tabs, current = {}, 1
  for i, tab in ipairs(data.tabs or {}) do
    local tree = live_tree(tab.tree, bufs)
    if tree then
      tabs[#tabs + 1] = { name = tab.name, tree = tree }
      if i <= (data.active_tab or 1) then current = #tabs end
    end
  end
  if #tabs == 0 then return false end
  if N.tabs.count() > 1 then N.tabs.close_others() end
  for i, tab in ipairs(tabs) do
    if i > 1 then N.tabs.new() end
    cub.window.restore(tab.tree)
    N.tabs.rename(tab.name or "")
  end
  N.tabs.select(current)
  return true
end

local function restore(data)
  local bufs, order = {}, {}
  -- Buffers already open join the session as they are.
  for _, buf in ipairs(cub.buffer.list()) do
    local e = entry_of(buf)
    if e then bufs[id_of(e)] = buf end
  end
  for _, e in ipairs(data.buffers or {}) do
    local ok, buf, keep = pcall(function()
      local open = bufs[id_of(e)]
      if open then return open end
      return reopen(e)
    end)
    if not ok then
      cub.echo.error("Session " .. active.name .. ": " .. tostring(buf))
      active.held[#active.held + 1] = e
    elseif buf then
      bufs[id_of(e)] = buf
      order[#order + 1] = buf
    elseif keep then
      active.held[#active.held + 1] = e
    end
  end
  if not restore_layout(data, bufs) and order[1] then
    cub.window.set_buffer(cub.window.current(), order[1])
  end
  -- Give the buffer list its saved order back, then the selected window's buffer the front.
  for i = #order, 1, -1 do cub.buffer.set_current(order[i]) end
  cub.buffer.set_current(cub.view.current().buf)
end

---------------------------------------------------------------------------
-- Opening and leaving
---------------------------------------------------------------------------

local function keep_mine(mine) return mine end

local function activate(name, key, release, bookmarks, restoring)
  active = { name = name, key = key, release = release, held = {}, restoring = restoring }
  Bookmarks.use(bookmarks)
  -- The table stays marked changed, so every flush captures what is open by then.
  N.state.set_merge(key, keep_mine, function()
    if M.auto_save and active and active.key == key then N.state.touch(key) end
  end)
  if M.auto_save then N.state.touch(key) end
end

local function deactivate()
  N.state.drop(active.key)
  active.release()
  active = nil
  Bookmarks.use({})
end

-- Runs `fn`, which makes the claimed session `key` the open one. When it does not get there,
-- the lock goes again.
local function with_claim(key, release, fn)
  local ok, err = pcall(fn)
  if not (active and active.key == key) then
    N.state.drop(key)
    release()
  elseif active.restoring then
    -- Interrupted halfway (C-g): what is open is not the session and must not replace it.
    deactivate()
  end
  if not ok then error(err, 0) end
end

-- Saves and closes the open session. False when that was cancelled or failed.
function M.leave()
  if not active then return true end
  local leaving = active
  local unsaved, names = {}, {}
  for _, buf in ipairs(cub.buffer.list()) do
    if Unsaved.is(buf) then
      unsaved[#unsaved + 1] = buf
      names[#names + 1] = buf.name
    end
  end
  if #unsaved > 0 then
    local answer = Unsaved.ask(names, false)
    if not answer then return false end
    if answer == "save" then
      for i, buf in ipairs(unsaved) do
        local why = buf.alive and Unsaved.save(buf)
        if active ~= leaving then return false end
        if why then
          cub.echo.error("Session " .. active.name .. " stays open: " .. names[i] .. ": " .. why)
          return false
        end
      end
      -- Looked at again: a save can wait in the clash view while other files are edited.
      for _, buf in ipairs(cub.buffer.list()) do
        if Unsaved.is(buf) then
          cub.echo.error("Session " .. active.name .. " stays open: " .. buf.name .. " was changed meanwhile")
          return false
        end
      end
    end
  end
  local ok, err = save()
  if not ok then
    cub.echo.error("Session " .. active.name .. " not saved: " .. tostring(err))
    return false
  end
  local mine = {}
  for _, buf in ipairs(cub.buffer.list()) do
    if entry_of(buf) or buf.vcs_commit then mine[#mine + 1] = buf end
  end
  deactivate()
  if N.tabs.count() > 1 then N.tabs.close_others() end
  N.tabs.rename("")
  cub.window.delete_others()
  cub.window.set_buffer(cub.window.current(), cub.buffer.get("*scratch*") or cub.buffer.new("*scratch*"))
  for _, buf in ipairs(mine) do
    if buf.alive then cub.buffer.kill(buf) end
  end
  return true
end

-- Adds the bookmarks `from` that are not in `into`.
local function join(into, from)
  for root, list in pairs(from) do
    local mine = into[root] or {}
    into[root] = mine
    local known = {}
    for _, e in ipairs(mine) do known[e.path] = true end
    for _, e in ipairs(list) do
      if not known[e.path] then mine[#mine + 1] = e end
    end
  end
  return into
end

local function open(name)
  local key, release = claim(name)
  if not key then return end
  with_claim(key, release, function()
    N.state.drop(key)
    local data = N.state.get(key)
    if data.name ~= name then
      cub.echo.error("Session " .. name .. " cannot be read")
      return
    end
    -- What was opened and pinned without a session joins it.
    local loose = active and {} or Bookmarks.all()
    if not M.leave() then return end
    activate(name, key, release, join(data.bookmarks or {}, loose), true)
    restore(data)
    active.restoring = false
    local ok, err = save()
    if not ok then cub.echo.error(tostring(err)) return end
    cub.echo.show("Opened session " .. name)
  end)
end

---------------------------------------------------------------------------
-- Commands
---------------------------------------------------------------------------

function M.current() return active and active.name end

local function usable()
  if N.state.is_enabled() then return true end
  cub.echo.error("Sessions need cub's state directory")
end

-- Prompts for a saved session; nil when cancelled or there is none by that name.
local function pick(label)
  local names = saved()
  if #names == 0 then
    cub.echo.show("No saved sessions")
    return nil
  end
  local source = cub.sources.names(function() return names end, "none")
  source.preselect = "first"
  local name = cub.prompt.read(label, { source = source })
  if not name then return nil end
  for _, known in ipairs(names) do
    if known == name then return name end
  end
  cub.echo.error("No session named " .. name)
end

function M.new_session()
  if not usable() then return end
  local name = cub.prompt.read("New session name")
  if not name then return end
  if name:match("^%s*$") then
    cub.echo.error("Session name is empty")
    return
  end
  local taken = "Session " .. name .. " already exists"
  if active and active.name == name then
    cub.echo.error(taken)
    return
  end
  local key, release = claim(name)
  if not key then return end
  with_claim(key, release, function()
    if exists(key) then
      cub.echo.error(taken)
      return
    end
    -- Without a session before, the bookmarks and buffers at hand become its first content.
    local bookmarks = active and {} or Bookmarks.all()
    if not M.leave() then return end
    N.state.drop(key)
    N.state.get(key).name = name
    activate(name, key, release, bookmarks)
    local ok, err = save()
    if not ok then cub.echo.error(tostring(err)) return end
    cub.echo.show("New session " .. name)
  end)
end

function M.open_session()
  if not usable() then return end
  local name = pick("Open session")
  if not name then return end
  if active and active.name == name then
    cub.echo.show("Session " .. name .. " is already open")
    return
  end
  open(name)
end

function M.open_last()
  local name = saved()[1]
  if name then open(name) end
end

function M.save_session()
  if not active then
    cub.echo.show("No session open (projectile_new_session, C-c p n, makes one)")
    return
  end
  local ok, err = save()
  if ok then
    cub.echo.show("Saved session " .. active.name)
  else
    cub.echo.error(tostring(err))
  end
end

function M.close_session()
  if not active then
    cub.echo.show("No session open")
    return
  end
  local name = active.name
  if M.leave() then cub.echo.show("Closed session " .. name) end
end

function M.delete_session()
  if not usable() then return end
  local name = pick("Delete session")
  if not name then return end
  local current = active ~= nil and active.name == name
  local key, release
  if current then
    key, release = active.key, active.release
  else
    key, release = claim(name)
    if not key then return end
  end
  if not cub.prompt.yes_no("Delete session " .. name .. "?") then
    if not current then release() end
    return
  end
  if current then
    -- Its buffers stay open, without a session.
    active = nil
    Bookmarks.use({})
  end
  local ok, err = N.state.delete(key)
  release()
  if ok then
    cub.echo.show("Deleted session " .. name)
  else
    cub.echo.error("Cannot delete session " .. name .. ": " .. tostring(err))
  end
end

---------------------------------------------------------------------------
-- Import of the per-project sessions and bookmarks of earlier versions
---------------------------------------------------------------------------

local OLD = { "projectile_sessions", "projectile_bookmarks" }

local function old_tree(node, buffers, seen)
  if type(node) ~= "table" then return nil end
  if node.dir then
    local a, b = old_tree(node.a, buffers, seen), old_tree(node.b, buffers, seen)
    if a and b then return { dir = node.dir, ratio = node.ratio, a = a, b = b } end
    return a or b
  end
  local leaf
  if type(node.path) == "string" then
    leaf = { kind = "file", path = node.path }
  elseif type(node.dired_dir) == "string" then
    leaf = { kind = "dired", path = node.dired_dir }
  else
    leaf = { special = node.special }
  end
  if leaf.kind and not seen[id_of(leaf)] then
    seen[id_of(leaf)] = true
    buffers[#buffers + 1] = { kind = leaf.kind, path = leaf.path, point = node.point }
  end
  leaf.point, leaf.scroll_line, leaf.scroll_x = node.point, node.scroll_line, node.scroll_x
  leaf.follow, leaf.selected = node.follow, node.selected
  return leaf
end

-- Locks a free name for the project at `root`: its folder's name, numbered when taken.
local function free_name(root)
  local base = root:match("([^/]+)/*$") or root
  local name, n = base, 1
  while true do
    local key = key_of(name)
    local release = not exists(key) and N.state.lock(key)
    if release then
      if not exists(key) then return name, key, release end
      release()
    end
    n = n + 1
    if n > 1000 then error("no free session name for " .. root) end
    name = base .. "<" .. n .. ">"
  end
end

-- One session per project that had a saved layout or bookmarks. `written` collects
-- { key, release } so that a failure can be undone.
local function import_old(sessions, bookmarks, written)
  local last = sessions.last_project
  local layouts = type(sessions.sessions) == "table" and sessions.sessions or {}
  local roots = {}
  for root in pairs(layouts) do roots[#roots + 1] = root end
  for root in pairs(bookmarks) do
    if not layouts[root] then roots[#roots + 1] = root end
  end
  table.sort(roots)
  local function table_or_empty(v) return type(v) == "table" and v or {} end
  for _, root in ipairs(roots) do
    local name, key, release = free_name(root)
    written[#written + 1] = { key = key, release = release }
    N.state.drop(key)
    local data = N.state.get(key)
    -- A damaged entry is passed over; the old files are kept.
    local old = table_or_empty(layouts[root])
    local buffers, tabs, seen = {}, {}, {}
    for _, tab in ipairs(table_or_empty(old.tabs)) do
      local tree = type(tab) == "table" and old_tree(tab.tree, buffers, seen)
      if tree then tabs[#tabs + 1] = { name = tab.label, tree = tree } end
    end
    data.name, data.buffers, data.tabs, data.active_tab = name, buffers, tabs, tonumber(old.active_tab)
    data.bookmarks = { [root] = table_or_empty(bookmarks[root]) }
    data.used = root == last and os.time() or tonumber(old.saved_at) or 0
    N.state.touch(key)
    local ok, err = N.state.flush(key)
    N.state.drop(key)
    if not ok then error(err, 0) end
  end
  return #roots
end

local function any_old()
  local dir = N.state.dir()
  return N.stat(dir .. "/" .. OLD[1]) ~= nil or N.stat(dir .. "/" .. OLD[2]) ~= nil
end

-- Runs once: the old tables are renamed to *.imported after every session is on disk.
function M.import()
  if not N.state.is_enabled() or not N.state.dir() or not any_old() then return end
  local unlock, lock_err = N.state.lock("projectile_import")
  if not unlock then
    -- "busy": another cub is importing right now.
    if lock_err ~= "busy" then cub.echo.error("Old projectile sessions not imported: " .. lock_err) end
    return
  end
  local written = {}
  local ok, result = pcall(function()
    if not any_old() then return 0 end
    local sessions, err = N.state.read(OLD[1])
    if not sessions then error(err, 0) end
    local bookmarks, berr = N.state.read(OLD[2])
    if not bookmarks then error(berr, 0) end
    local count = import_old(sessions, bookmarks, written)
    local dir = N.state.dir()
    for _, old in ipairs(OLD) do
      local path = dir .. "/" .. old
      if N.stat(path) then assert(os.rename(path, path .. ".imported")) end
    end
    return count
  end)
  for _, w in ipairs(written) do
    if not ok then N.state.delete(w.key) end
    w.release()
  end
  unlock()
  if not ok then
    cub.echo.error("Old projectile sessions not imported: " .. tostring(result))
  elseif result > 0 then
    cub.echo.show(string.format("Imported %d projectile session(s)", result))
  end
end

return M
