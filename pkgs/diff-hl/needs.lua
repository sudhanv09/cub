-- diff-hl.needs: what this package expects from cub and `cub.*` does not have yet.
--
-- The only file here that requires cub's internal modules. Each table is a proposal for the
-- public API, written on top of what is there today; once cub has it, it goes from this file.
--
--   margin.set(buf, marks)        colored marks beside lines, in every view of buf
--     marks: { first, last, face } sorted by first, 0-based lines. They move with the text
--     until they are set again
--   margin.get(buf) -> marks      as they are now
--   margin.clear(buf)
--   background(fn, done) -> job   runs fn(pause) in short steps between events, where fn calls
--                                 pause() often; then done(result) or done(nil, error).
--                                 job:cancel()
--   committed.track(buf, fn) -> t the committed text of buf's file: fn(text) with the first one
--                                 (nil: not in the last commit) and whenever it is read again.
--                                 nil when the file is in no repository. t:reload(), t:busy(),
--                                 t:stop()
--   diff(old, new, pause) -> hunks      { old_line, old_count, new_line, new_count }, 1-based
--   popup(opts)                   lines of text beside point, closed by the next command
local core = require "core"
local diff = require "diff"
local popup = require "popup"
local vcs = require "vcs"

local ffi = core.ffi
local N = { margin = {}, committed = {} }

N.diff = diff.lines_steps
N.popup = popup.open

-- ---- margin

local shown = setmetatable({}, { __mode = "k" })  -- buf -> { marks, gen }
local pushed = setmetatable({}, { __mode = "k" }) -- view -> { state, gen, lo, hi, n }
local array, capacity = nil, 0

local function push(view)
  local buf = view.buf
  local st, last = shown[buf], pushed[view]
  if not st then
    if last and last.n > 0 then
      core.ui.set_marks(view.id, nil, 0)
      last.n = 0
    end
    return
  end
  if last and last.state == st and last.gen == st.gen and last.scroll == view.scroll_line
    and last.lines == buf:line_count() then return end
  local page = view:visible_lines() or 0
  local range = core.ui.visible_range(view.id)
  local first, final = view.scroll_line, view.scroll_line + page
  if range and range.row_count > 0 then first, final = range.first_line, range.last_line end
  local lo, hi = math.max(0, first - page), math.min(buf:line_count() - 1, final + page)
  local n = 0
  for _, m in ipairs(st.marks) do
    if m.first > hi then break end
    for line = math.max(m.first, lo), math.min(m.last, hi) do
      if n == capacity then
        local bigger = ffi.new("CubLineMark[?]", math.max(64, capacity * 2))
        if n > 0 then ffi.copy(bigger, array, n * ffi.sizeof("CubLineMark")) end
        array, capacity = bigger, math.max(64, capacity * 2)
      end
      array[n].line, array[n].face, array[n].reserved = line, m.face, 0
      n = n + 1
    end
  end
  if n > 0 or (last and last.n > 0) then core.ui.set_marks(view.id, n > 0 and array or nil, n) end
  pushed[view] = { state = st, gen = st.gen, scroll = view.scroll_line, lines = buf:line_count(), n = n }
end

function N.margin.set(buf, marks)
  local st = shown[buf] or { gen = 0 }
  st.marks, st.gen = {}, st.gen + 1
  for i, m in ipairs(marks) do
    st.marks[i] = { first = m.first, last = m.last, face = cub.faces.id(m.face), name = m.face }
  end
  shown[buf] = st
end

function N.margin.get(buf)
  local out = {}
  for i, m in ipairs(shown[buf] and shown[buf].marks or {}) do
    out[i] = { first = m.first, last = m.last, face = m.name }
  end
  return out
end

function N.margin.clear(buf) shown[buf] = nil end

-- `count` lines came (or went, when negative) at `line`, from column `col`.
local function shift(st, line, col, count, lines)
  local out = {}
  for _, m in ipairs(st.marks) do
    if m.last >= line then
      if m.first > line or (count > 0 and m.first == line and col == 0) then m.first = m.first + count end
      m.last = m.last + count
      m.first, m.last = math.max(0, m.first), math.min(m.last, lines - 1)
    end
    if m.last >= m.first then out[#out + 1] = m end
  end
  st.marks, st.gen = out, st.gen + 1
end

cub.hook("view_before_sync", push)
cub.hook("before_change", function(buf, start)
  local st = shown[buf]
  if not st then return end
  st.lines = buf:line_count()
  st.line = buf:byte_to_line(start)
  st.col = start - buf:line_to_byte(st.line)
end)
cub.hook("after_change", function(buf)
  local st = shown[buf]
  if not st or not st.lines then return end
  local lines = buf:line_count()
  if lines ~= st.lines then shift(st, st.line, st.col, lines - st.lines, lines) end
  st.lines = nil
end)

-- ---- background

local SLICE_MS = 1
local paused_gc = 0 -- jobs under way; collecting garbage in between makes single steps long

function N.background(fn, done)
  local job = { running = true }
  local deadline = 0
  local co = coroutine.create(function()
    return fn(function()
      if core.sys.now() >= deadline then coroutine.yield() end
    end)
  end)
  paused_gc = paused_gc + 1
  if paused_gc == 1 then collectgarbage("stop") end

  function job:cancel()
    if not self.running then return end
    self.running = false
    cub.timer.cancel(self.timer)
    paused_gc = paused_gc - 1
    if paused_gc == 0 then collectgarbage("restart") end
  end

  local function step()
    deadline = core.sys.now() + SLICE_MS
    local ok, result = coroutine.resume(co)
    if ok and coroutine.status(co) ~= "dead" then
      job.timer = cub.timer.after(1, step)
      return
    end
    job:cancel()
    if ok then done(result) else done(nil, tostring(result)) end
  end
  job.timer = cub.timer.after(0, step)
  return job
end

-- ---- committed

local function repository(path)
  local dir = path:match("^(.*)/")
  local kind, root = vcs.detect(dir ~= "" and dir or "/")
  if not kind then return end
  local prefix = root == "/" and "/" or root .. "/"
  if path:sub(1, #prefix) == prefix and #path > #prefix then return vcs.repo(kind, root), path:sub(#prefix + 1) end
end

local trackers = {}

local Tracker = {}
Tracker.__index = Tracker

function Tracker:reload()
  if self.job then self.job:kill() end
  local job = vcs.job(self.repo)
  self.job = job
  self.repo.backend.base(job, self.path, function(text)
    if self.job ~= job then return end
    self.job = nil
    if self.buf.alive then self.fn(text and text:gsub("\r\n", "\n") or nil) end
  end)
end

function Tracker:busy() return self.job ~= nil end

function Tracker:stop()
  trackers[self] = nil
  if self.job then self.job:kill() end
  self.job = nil
end

function N.committed.track(buf, fn)
  if not buf.path then return end
  local repo, path = repository(core.file.realpath(buf.path) or buf.path)
  if not repo then repo, path = repository(cub.buffer.normalize_path(buf.path)) end
  if not repo then return end
  local t = setmetatable({ buf = buf, repo = repo, path = path, fn = fn }, Tracker)
  trackers[t] = true
  t:reload()
  return t
end

vcs.subscribe(function(repo)
  for t in pairs(trackers) do
    if t.repo == repo and t.buf.alive then t:reload() end
  end
end)

return N
