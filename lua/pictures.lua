-- pictures: picture files loaded in the background, for the "image" items of the module inline.
--
-- API
--   pictures.get(path, max_w, max_h, again) -> handle | nil
--       The file's picture shrunk to fit max_w x max_h pixels. nil while it loads and when it
--       cannot be shown; again() is called once when it has loaded. A file that changed on
--       disk is read again.
--
-- The KEEP pictures asked for last stay in memory.
local core = require "core"
local timer = require "timer"

local M = {}

local KEEP = 48
local AT_ONCE = 2 -- loading at the same time
local POLL_MS = 10

local entries = {}  -- key -> { key, path, max_w, max_h, id, state, used, waiting }
local queue = {}    -- entries whose state is "queued", oldest first
local loading = {}  -- entries whose state is "loading"
local clock = 0
local polling = false

local function forget_old()
  local list = {}
  for _, e in pairs(entries) do
    if e.state == "ready" or e.state == "failed" then list[#list + 1] = e end
  end
  if #list <= KEEP then return end
  table.sort(list, function(a, b) return a.used < b.used end)
  for i = 1, #list - KEEP do
    entries[list[i].key] = nil
    if list[i].id then core.ui.image_free(list[i].id) end
  end
end

local function start()
  while #loading < AT_ONCE and queue[1] do
    local e = table.remove(queue, 1)
    e.id = core.ui.image_load(e.path, e.max_w, e.max_h)
    e.state = e.id and "loading" or "failed"
    if e.id then loading[#loading + 1] = e end
  end
end

local function poll()
  polling = false
  local done = {}
  for i = #loading, 1, -1 do
    local e = loading[i]
    local w = core.ui.image_size(e.id)
    if w ~= nil then
      table.remove(loading, i)
      e.state = w and "ready" or "failed"
      if not w then
        core.ui.image_free(e.id)
        e.id = nil
      end
      done[#done + 1] = e
    end
  end
  start()
  if loading[1] then
    polling = true
    timer.after(POLL_MS, poll)
  end
  for _, e in ipairs(done) do
    local waiting = e.waiting
    e.waiting = nil
    if e.state == "ready" then
      for again in pairs(waiting) do again() end
    end
  end
  forget_old()
end

function M.get(path, max_w, max_h, again)
  local link, stat = core.file.lstat(path), core.file.stat(path)
  if not stat or not link or (link.type ~= "file" and link.type ~= "symlink") or stat.is_dir then return nil end
  local key = table.concat({ path, tostring(stat.mtime_ns), stat.size, max_w, max_h }, "\0")
  local e = entries[key]
  clock = clock + 1
  if not e then
    e = { key = key, path = path, max_w = max_w, max_h = max_h, state = "queued", waiting = {} }
    entries[key] = e
    queue[#queue + 1] = e
    start()
    if not polling and loading[1] then
      polling = true
      timer.after(POLL_MS, poll)
    end
  end
  e.used = clock
  if e.state == "ready" then return e.id end
  if e.waiting then e.waiting[again] = true end
  return nil
end

return M
