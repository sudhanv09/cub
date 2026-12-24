-- pictures: picture files loaded in the background, for the "image" items of the module inline.
--
-- API
--   pictures.user(again) -> user
--       Someone who shows pictures; again() is called when one asked for has loaded.
--   pictures.get(user, path, max_w, max_h) -> handle | nil
--       The file's picture shrunk to fit max_w x max_h pixels. nil while it loads and when it
--       cannot be shown. A file that changed on disk is read again.
--   pictures.release(user)
--       It shows nothing any more.
--   pictures.done(user, more)
--       The user has asked for all it shows; what it asked for before that is no longer in use,
--       unless `more` is set.
--
-- Pictures in use stay in memory, and the KEEP others asked for last.
local core = require "core"
local timer = require "timer"

local M = {}

local KEEP = 48
local AT_ONCE = 2 -- loading at the same time
local POLL_MS = 10

local users = {}    -- user -> true; a user = { again, now, next }: sets of entries
local refused = {}  -- users with a picture there was no room for
local entries = {}  -- key -> { key, path, max_w, max_h, id, state, used, waiting = set of users }
local queue = {}    -- entries whose state is "queued", oldest first
local loading = {}  -- entries whose state is "loading"
local clock = 0
local polling = false

-- Frees all but the last `keep` of the pictures not in use.
local function forget_old(keep)
  local in_use = {}
  for user in pairs(users) do
    for e in pairs(user.now) do in_use[e] = true end
    for e in pairs(user.next) do in_use[e] = true end
  end
  local list = {}
  for _, e in pairs(entries) do
    if (e.state == "ready" or e.state == "failed") and not in_use[e] then list[#list + 1] = e end
  end
  if #list <= keep then return end
  table.sort(list, function(a, b) return a.used < b.used end)
  for i = 1, #list - keep do
    entries[list[i].key] = nil
    if list[i].id then core.ui.image_free(list[i].id) end
  end
end

local function start()
  while #loading < AT_ONCE and queue[1] do
    local e = table.remove(queue, 1)
    if next(e.waiting) then
      e.id = core.ui.image_load(e.path, e.max_w, e.max_h)
      if not e.id then
        forget_old(0)
        e.id = core.ui.image_load(e.path, e.max_w, e.max_h)
      end
    end
    if e.id then
      e.state = "loading"
      loading[#loading + 1] = e
    else -- no room, or nobody waits for it any more
      entries[e.key] = nil
      for user in pairs(e.waiting) do refused[user] = true end
    end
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
      for user in pairs(waiting) do user.again() end
    end
  end
  forget_old(KEEP)
end

function M.user(again)
  local user = { again = again, now = {}, next = {} }
  users[user] = true
  return user
end

function M.release(user)
  users[user], refused[user] = nil, nil
  for _, e in pairs(entries) do
    if e.waiting then e.waiting[user] = nil end
  end
  forget_old(KEEP)
  local again = refused
  refused = {}
  for other in pairs(again) do other.again() end
end

function M.done(user, more)
  if more then
    for e in pairs(user.now) do user.next[e] = true end
  end
  user.now, user.next = user.next, {}
end

function M.get(user, path, max_w, max_h)
  local link, stat = core.file.lstat(path), core.file.stat(path)
  if not stat or not link or (link.type ~= "file" and link.type ~= "symlink") or stat.is_dir then return nil end
  local key = table.concat({ path, tostring(stat.mtime_ns), stat.size, max_w, max_h }, "\0")
  local e = entries[key]
  clock = clock + 1
  if not e then
    e = { key = key, path = path, max_w = max_w, max_h = max_h, state = "queued", waiting = { [user] = true } }
    entries[key] = e
    queue[#queue + 1] = e
    start()
    if not polling and loading[1] then
      polling = true
      timer.after(POLL_MS, poll)
    end
  end
  e.used = clock
  user.next[e] = true
  if e.state == "ready" then return e.id end
  if e.waiting then e.waiting[user] = true end
  return nil
end

return M
