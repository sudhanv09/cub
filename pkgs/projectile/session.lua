-- projectile.session: easysession-style per-project workspace persistence.
--
-- Saves and restores each project's tabs, window split trees, visible file/Dired
-- buffers, cursor positions, and scroll offsets in cub's state store.
local N = require "projectile.needs"

local M = {}

local STATE_KEY = "projectile_sessions"
local merge_registered = false
-- Since the last save:
local forgotten = {}
local cleared_last = false

local function store()
  if not merge_registered then
    merge_registered = true
    N.state.set_merge(STATE_KEY, function(loc, disk)
      if type(loc) ~= "table" then loc = {} end
      if type(disk) ~= "table" then return loc end
      local disk_last = disk.last_project
      if cleared_last or (disk_last and forgotten[disk_last]) then disk_last = nil end
      local out = { last_project = loc.last_project or disk_last, sessions = {} }
      if type(disk.sessions) == "table" then
        for k, v in pairs(disk.sessions) do
          if not forgotten[k] then out.sessions[k] = v end
        end
      end
      if type(loc.sessions) == "table" then
        for k, v in pairs(loc.sessions) do
          if not forgotten[k] then out.sessions[k] = v end
        end
      end
      return out
    end, function() forgotten, cleared_last = {}, false end)
  end
  local tbl = N.state.get(STATE_KEY)
  if type(tbl.sessions) ~= "table" then tbl.sessions = {} end
  return tbl
end

-- Turns a live cub.window.snapshot() tree into a plain data table (no live buf refs).
local function serialize_node(node)
  if not node then return nil end
  if node.dir then
    return {
      dir = node.dir,
      ratio = node.ratio,
      a = serialize_node(node.a),
      b = serialize_node(node.b),
    }
  end
  local buf = node.buf
  local leaf = {
    point = node.point or 0,
    scroll_line = node.scroll_line or 0,
    scroll_x = node.scroll_x or 0,
    follow = node.follow or false,
    selected = node.selected or false,
  }
  if buf and buf.alive then
    if buf.path and buf.path ~= "" then
      leaf.path = buf.path
    elseif buf.dired and buf.dired.dir then
      leaf.dired_dir = buf.dired.dir
    else
      leaf.special = buf.name
    end
  end
  return leaf
end

local function fallback_buffer()
  return cub.buffer.get("*scratch*") or cub.buffer.list()[1] or cub.buffer.new("*scratch*")
end

-- Resolves a serialized leaf back to a live buffer, skipping missing files silently.
local function resolve_buffer(leaf)
  if leaf.path then
    local existing = cub.buffer.find_by_path(leaf.path)
    if existing and existing.alive then return existing end
    local st = N.stat(leaf.path)
    if st and not st.is_dir then
      local ok, buf = pcall(N.visit, leaf.path)
      if ok and buf and buf.alive then return buf end
    end
    return nil
  elseif leaf.dired_dir then
    local st = N.stat(leaf.dired_dir)
    if st and st.is_dir then
      local ok, buf = pcall(N.open_dir, leaf.dired_dir)
      if ok and buf and buf.alive then return buf end
    end
    return nil
  elseif leaf.special then
    local existing = cub.buffer.get(leaf.special)
    if existing and existing.alive then return existing end
    return nil
  end
  return nil
end

local function deserialize_node(node)
  if type(node) ~= "table" then return nil end
  if node.dir then
    local a = deserialize_node(node.a)
    local b = deserialize_node(node.b)
    if a and b then
      return { dir = node.dir, ratio = node.ratio, a = a, b = b }
    end
    return a or b
  end
  local buf = resolve_buffer(node)
  if not buf then return nil end
  local len = buf:len()
  local pt = math.max(0, math.min(tonumber(node.point) or 0, len))
  return {
    buf = buf,
    point = pt,
    scroll_line = math.max(0, tonumber(node.scroll_line) or 0),
    scroll_x = math.max(0, tonumber(node.scroll_x) or 0),
    follow = node.follow or false,
    selected = node.selected or false,
  }
end

-- Captures all tabs and their window split trees for `root`.
function M.capture()
  local count = N.tabs.count()
  local cur = N.tabs.index()
  local saved_tabs = {}
  if count <= 1 then
    saved_tabs[1] = {
      label = N.tabs.label(1),
      tree = serialize_node(cub.window.snapshot()),
    }
  else
    for i = 1, count do
      N.tabs.select(i)
      saved_tabs[i] = {
        label = N.tabs.label(i),
        tree = serialize_node(cub.window.snapshot()),
      }
    end
    N.tabs.select(cur)
  end
  return {
    active_tab = cur,
    tabs = saved_tabs,
    saved_at = os.time(),
  }
end

function M.save(root)
  if not root or root == "" then return false end
  local tbl = store()
  forgotten[root] = nil
  cleared_last = false
  tbl.sessions[root] = M.capture()
  tbl.last_project = root
  N.state.touch(STATE_KEY)
  return true
end

function M.has(root)
  local tbl = store()
  local s = tbl.sessions[root]
  return type(s) == "table" and type(s.tabs) == "table" and #s.tabs > 0
end

function M.forget(root)
  if not root or root == "" then return end
  local tbl = store()
  forgotten[root] = true
  local had = tbl.sessions[root] ~= nil or tbl.last_project == root
  tbl.sessions[root] = nil
  if tbl.last_project == root then tbl.last_project = nil end
  if had or N.state.is_enabled() then N.state.touch(STATE_KEY) end
end

function M.last_project()
  return store().last_project
end

function M.set_last_project(root)
  local tbl = store()
  if root then
    forgotten[root] = nil
    cleared_last = false
  else
    cleared_last = true
  end
  if tbl.last_project ~= root then
    tbl.last_project = root
    N.state.touch(STATE_KEY)
  end
end

-- Restores the saved session for `root`. Returns true if at least one buffer/layout was restored.
function M.restore(root)
  local tbl = store()
  local data = tbl.sessions[root]
  if type(data) ~= "table" or type(data.tabs) ~= "table" or #data.tabs == 0 then
    return false
  end

  local live_tabs = {}
  for i = 1, #data.tabs do
    local t = data.tabs[i]
    local tree = deserialize_node(t.tree)
    if tree then
      live_tabs[#live_tabs + 1] = { label = t.label, tree = tree }
    end
  end
  if #live_tabs == 0 then return false end

  if N.tabs.count() > 1 then N.tabs.close_others() end
  cub.window.restore(live_tabs[1].tree)
  if live_tabs[1].label and live_tabs[1].label ~= "" then
    N.tabs.rename(live_tabs[1].label)
  end
  for i = 2, #live_tabs do
    N.tabs.new()
    cub.window.restore(live_tabs[i].tree)
    if live_tabs[i].label and live_tabs[i].label ~= "" then
      N.tabs.rename(live_tabs[i].label)
    end
  end
  local target = math.max(1, math.min(tonumber(data.active_tab) or 1, #live_tabs))
  N.tabs.select(target)
  forgotten[root] = nil
  cleared_last = false
  tbl.last_project = root
  N.state.touch(STATE_KEY)
  return true
end

return M
