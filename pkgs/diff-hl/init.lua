-- diff-hl: added, changed and removed lines beside the text of files in Git and jj, after
-- github.com/dgutov/diff-hl. A second implementation of cub's own lua/cmd/vcs_marks.lua, made to
-- find out what a package that works in the background needs: see needs.lua.
--
--   cub.use("diff-hl", { keys = false })     -- keys: C-x v n, p, d, r unless false
--
-- Commands: diff_hl_next_change, diff_hl_previous_change, diff_hl_show_change (the old text),
-- diff_hl_revert_change, diff_hl_mode (on and off).
local N = require "diff-hl.needs"

local MAX_BYTES = 8 * 1024 * 1024
local PAUSE_MS = 120 -- after typing, before comparing again

local M = {}
local states = setmetatable({}, { __mode = "k" })
-- buf -> { committed (tracker), base, loaded, changes, gen (of the text compared), timer, job }
-- A change: { first, last (0-based lines), face, h (its hunk) }

local function changes_of(buf, hunks)
  local out, last_line = {}, buf:line_count() - 1
  for i, h in ipairs(hunks) do
    if h[4] > 0 then
      out[i] = { first = h[3] - 1, last = h[3] + h[4] - 2, face = h[2] == 0 and "diff_hl_added" or "diff_hl_changed", h = h }
    else
      local line = math.max(0, math.min(h[3] - 1, last_line))
      out[i] = { first = line, last = line, face = "diff_hl_removed", h = h }
    end
  end
  table.sort(out, function(a, b)
    if a.first ~= b.first then return a.first < b.first end
    return a.last < b.last
  end)
  return out
end

local function show(buf, st, changes)
  st.changes, st.gen = changes, buf.gen
  N.margin.set(buf, changes)
end

local function stop(st)
  cub.timer.cancel(st.timer)
  if st.job then st.job:cancel() end
  st.timer, st.job = nil, nil
end

local function compare(buf, st)
  stop(st)
  local base, text = st.base, buf:text()
  if not base or buf.binary or #text > MAX_BYTES or #base > MAX_BYTES or text:find("\0", 1, true)
    or base:find("\0", 1, true) then
    return show(buf, st, {})
  end
  st.job = N.background(function(pause) return N.diff(base, text, pause) end, function(hunks, err)
    st.job = nil
    if err then return cub.echo.error("diff-hl: " .. err) end
    show(buf, st, changes_of(buf, hunks))
  end)
end

local function edited(buf)
  local st = states[buf]
  if not st then return end
  cub.inline.clear(buf, "diff_hl")
  if st.job then
    st.job:cancel()
    st.job = nil
  end
  st.again = true
  if st.timer then return end -- one timer for a run of letters
  local function due()
    st.timer = nil
    if st.again then
      st.again = false
      st.timer = cub.timer.after(PAUSE_MS, due)
    else
      compare(buf, st)
    end
  end
  st.again = false
  st.timer = cub.timer.after(PAUSE_MS, due)
end

local function detach(buf)
  local st = states[buf]
  if not st then return end
  states[buf] = nil
  stop(st)
  st.committed:stop()
  cub.inline.clear(buf, "diff_hl")
  N.margin.clear(buf)
end

local function attach(buf)
  detach(buf)
  if not M.enabled or not buf.alive then return end
  local st = { changes = {} }
  st.committed = N.committed.track(buf, function(text)
    if st.loaded and st.base == text and st.gen == buf.gen then return end
    st.base, st.loaded = text, true
    if not st.timer then compare(buf, st) end
  end)
  if st.committed then states[buf] = st end
end

function M.enable(on)
  M.enabled = on
  for _, buf in ipairs(cub.buffer.list()) do
    if on then attach(buf) else detach(buf) end
  end
end

-- What is shown, line -> face, and whether a comparison is still to come (for tests).
function M.marks(buf)
  local out = {}
  for _, m in ipairs(N.margin.get(buf)) do
    for line = m.first, m.last do out[line] = m.face end
  end
  return out
end

function M.busy(buf)
  local st = states[buf]
  return st ~= nil and (st.timer ~= nil or st.job ~= nil or st.committed:busy())
end

-- ---- commands

-- The state of the current buffer, when its changes are those of the text as it is now.
local function current()
  local buf = cub.buffer.current()
  local st = states[buf]
  if not st then error("No version control marks in this buffer", 0) end
  if st.gen ~= buf.gen or M.busy(buf) then
    error("The changes are being compared: try again in a moment", 0)
  end
  return buf, st, buf:byte_to_line(cub.view.current():point())
end

local function change_here()
  local buf, st, line = current()
  for _, c in ipairs(st.changes) do
    if line >= c.first and line <= c.last then
      -- The lines of the committed text it replaced.
      local lines, n = {}, 0
      for text in st.base:gmatch("[^\n]*\n?") do
        n = n + 1
        if n >= c.h[1] and n < c.h[1] + c.h[2] then lines[#lines + 1] = text end
      end
      return buf, c, c.h[2] > 0 and table.concat(lines) or ""
    end
  end
  error("No change on this line", 0)
end

local function go(dir)
  return function()
    local buf, st, line = current()
    local target
    for _, c in ipairs(st.changes) do
      if dir > 0 and c.first > line then
        target = c
        break
      elseif dir < 0 and c.last < line then
        target = c
      end
    end
    if not target then error(dir > 0 and "No next change" or "No previous change", 0) end
    cub.view.current():set_point(buf:line_to_byte(target.first))
  end
end

local function show_change()
  local buf, c, old = change_here()
  cub.inline.clear(buf, "diff_hl")
  if old == "" then return cub.echo.show("The lines are new: there is no old text") end
  local source = {}
  for line in (old:gsub("\n$", "") .. "\n"):gmatch("([^\n]*)\n") do
    source[#source + 1] = { text = line, spans = { { s = 0, e = #line, face = "diff_removed" } } }
  end
  N.popup {
    view = cub.view.current(), pos = buf:line_to_byte(c.first), source = source, ns = "diff_hl",
    keep = function(name) return name == "diff_hl_show_change" end,
  }
end

local function revert_change()
  local buf, c, old = change_here()
  local function start_of(line) return line < buf:line_count() and buf:line_to_byte(line) or buf:len() end
  local first = math.min(math.max(0, c.h[3] - 1), buf:line_count() - 1)
  cub.edit.replace(buf, start_of(first), start_of(math.max(0, c.h[3] - 1) + c.h[4]), old)
  cub.echo.show("Change reverted")
end

M.doc = "Changed lines beside the text of files in Git and jj"

function M.setup(_, opts)
  cub.faces.define("diff_hl_added", { fg = 0x98c379 }, "diff-hl: an added line.")
  cub.faces.define("diff_hl_changed", { fg = 0xe6b450 }, "diff-hl: a changed line.")
  cub.faces.define("diff_hl_removed", { fg = 0xe67878 }, "diff-hl: a line whose old text was removed.")

  cub.command("diff_hl_next_change", go(1), "Move to the next change")
  cub.command("diff_hl_previous_change", go(-1), "Move to the previous change")
  cub.command("diff_hl_show_change", show_change, "Show the old text of the change at point")
  cub.command("diff_hl_revert_change", revert_change, "Put the old text of the change at point back")
  cub.command("diff_hl_mode", function() M.enable(not M.enabled) end, "Turn the marks beside changed lines on or off")
  if opts.keys ~= false then
    cub.bind("C-x v n", "diff_hl_next_change")
    cub.bind("C-x v p", "diff_hl_previous_change")
    cub.bind("C-x v d", "diff_hl_show_change")
    cub.bind("C-x v r", "diff_hl_revert_change")
  end

  cub.config.vcs_marks = false -- cub's own version of this; vars.set fails before a window exists
  cub.hook("after_change", edited)
  cub.hook("buffer_opened", attach)
  cub.hook("buffer_loaded", attach)
  cub.hook("buffer_killed", detach)
  M.enable(true)
end

return M
