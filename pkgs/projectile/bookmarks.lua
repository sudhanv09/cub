-- projectile.bookmarks: Harpoon-style per-project pinned files and locations.
--
-- Each project keeps an ordered list of bookmarks in cub's state store.
-- Slots 1..9 can be jumped to with a single key (C-c p 1 .. C-c p 9), or picked
-- from a completion list with live preview (C-c p j).
local N = require "projectile.needs"

local M = {}

local STATE_KEY = "projectile_bookmarks"
local CTX_LEN = 16
local merge_registered = false
local forgotten = {} -- removed since the last save

local function store()
  if not merge_registered then
    merge_registered = true
    N.state.set_merge(STATE_KEY, function(loc, disk)
      if type(loc) ~= "table" then loc = {} end
      if type(disk) ~= "table" then return loc end
      local out = {}
      for k, v in pairs(disk) do
        if not forgotten[k] then out[k] = v end
      end
      for k, v in pairs(loc) do
        if not forgotten[k] then out[k] = v end
      end
      return out
    end, function() forgotten = {} end)
  end
  return N.state.get(STATE_KEY)
end

local function rel_path(root, path)
  local prefix = root:sub(-1) == "/" and root or (root .. "/")
  if path:sub(1, #prefix) == prefix then return path:sub(#prefix + 1) end
  return path
end

local function context_at(buf, pos)
  local len = buf:len()
  pos = math.max(0, math.min(pos, len))
  local bstart = math.max(0, pos - CTX_LEN)
  local aend = math.min(len, pos + CTX_LEN)
  return buf:read(bstart, pos - bstart), buf:read(pos, aend - pos)
end

-- Finds the best byte offset for a bookmark in `buf`, using saved context if lines shifted.
local function relocate(buf, entry)
  local len = buf:len()
  local pos = math.max(0, math.min(tonumber(entry.pos) or 0, len))
  local before = entry.before or ""
  local after = entry.after or ""
  if before == "" and after == "" then return pos end
  local needle = before .. after
  -- Check exact spot first.
  local bstart = pos - #before
  if bstart >= 0 and bstart + #needle <= len and buf:read(bstart, #needle) == needle then
    return pos
  end
  -- Search nearby window (+/- 8 KB) for relocated context.
  local wstart = math.max(0, pos - 8192)
  local wend = math.min(len, pos + 8192)
  local chunk = buf:read(wstart, wend - wstart)
  local idx = chunk:find(needle, 1, true)
  if idx then
    return wstart + (idx - 1) + #before
  end
  -- Fallback to line number if available.
  if entry.line and buf:line_count() > 0 then
    local line = math.max(0, math.min(entry.line, buf:line_count() - 1))
    return buf:line_to_byte(line)
  end
  return pos
end

function M.list(root)
  if not root then return {} end
  local tbl = store()
  local list = tbl[root]
  return type(list) == "table" and list or {}
end

function M.forget(root)
  if not root or root == "" then return end
  local tbl = store()
  forgotten[root] = true
  local had = tbl[root] ~= nil
  tbl[root] = nil
  if had or N.state.is_enabled() then N.state.touch(STATE_KEY) end
end

-- Pins the current buffer + point into `root`'s bookmark list (updates slot if file is already pinned).
-- Returns slot index and whether it was updated (true) or newly added (false).
function M.add(root, buf, point)
  if not root or not buf or not buf.path or buf.path == "" then return nil, "Buffer has no file" end
  local tbl = store()
  forgotten[root] = nil
  local list = type(tbl[root]) == "table" and tbl[root] or {}
  local pos = point or 0
  local before, after = context_at(buf, pos)
  local entry = {
    path = buf.path,
    rel = rel_path(root, buf.path),
    pos = pos,
    line = buf:byte_to_line(pos),
    before = before,
    after = after,
  }
  for i = 1, #list do
    if list[i].path == buf.path then
      list[i] = entry
      tbl[root] = list
      N.state.touch(STATE_KEY)
      return i, true
    end
  end
  list[#list + 1] = entry
  tbl[root] = list
  N.state.touch(STATE_KEY)
  return #list, false
end

function M.remove(root, index)
  local tbl = store()
  local list = tbl[root]
  if type(list) ~= "table" or not list[index] then return nil end
  local removed = table.remove(list, index)
  if #list == 0 then
    tbl[root] = nil
    forgotten[root] = true
  end
  N.state.touch(STATE_KEY)
  return removed
end

function M.format_entry(root, i, entry)
  local rel = entry.rel or rel_path(root, entry.path)
  local line = (tonumber(entry.line) or 0) + 1
  return string.format("[%d] %s:%d", i, rel, line)
end

function M.jump(root, index)
  local list = M.list(root)
  local entry = list[index]
  if not entry then
    cub.echo.show("No project bookmark in slot " .. tostring(index))
    return false
  end
  local st = N.stat(entry.path)
  if not st or st.is_dir then
    cub.echo.error("Bookmarked file not found: " .. (entry.rel or entry.path))
    return false
  end
  local buf = N.visit(entry.path)
  if not buf then return false end
  local v = cub.view.current()
  if v and v.buf == buf then
    v:set_point(relocate(buf, entry))
  end
  return true
end

function M.pick(root, action_label)
  local list = M.list(root)
  if #list == 0 then
    cub.echo.show("No bookmarks in this project (use C-c p m to pin)")
    return nil
  end
  local by_label = {}
  local cands = {}
  for i = 1, #list do
    local label = M.format_entry(root, i, list[i])
    by_label[label] = i
    cands[i] = { text = label }
  end
  local p = N.preview.start()
  local chosen = cub.prompt.read(action_label or "Project bookmark", {
    source = {
      category = "projectile_bookmark",
      sort = "none",
      preselect = "first",
      candidates = function() return cands end,
    },
    on_select = function(label)
      local idx = by_label[label]
      local e = idx and list[idx]
      if e then p.show_file(e.path, function(b) return relocate(b, e) end) else p.reset() end
    end,
    on_done = p.finish,
  })
  if not chosen or chosen == "" then return nil end
  return by_label[chosen]
end

return M
