-- autorevert: keeps file buffers in step with the disk.
--
-- auto_revert_mode (global, on by default): on focus-in, and every auto_revert_interval_ms
-- while focused, reloads unmodified file buffers whose modification time or size changed,
-- and re-reads Dired listings whose directory changed. No timer runs while unfocused (or
-- when no buffer visits anything), and nothing is checked while a prompt is open. Modified
-- buffers are never touched; a deleted file is reported once. A reload is one undoable
-- edit of the differing middle; point, mark and scroll keep their line and column.
--
-- Before the first change of a clean buffer whose file changed on disk, asks once: y edit
-- anyway, r revert, n / C-g cancel. The question is asked from inside the edit
-- (edit.set_guard): commands are coroutines, so it can wait there, and the disk is looked
-- at only when a clean buffer is about to become modified. Edits outside a command pass.
--
-- API
--   autorevert.reload(buf) -> true | nil, err     replaces the text with the file's
--   autorevert.check_all()                        one round over all buffers
--   autorevert.common_affixes(a, b) -> head, tail bytes the two strings share at each end,
--                                                 not overlapping, on UTF-8 boundaries
-- Command: auto_revert_mode (toggle)
-- Hooks run: after_revert(buf)
local core = require "core"
local hooks = require "hooks"
local vars = require "vars"
local commands = require "commands"
local prompt = require "prompt"
local buffer = require "buffer"
local view = require "view"
local edit = require "edit"
local undo = require "undo"
local timer = require "timer"
local echo = require "echo"
local modes = require "modes"

local M = {}

local CHUNK = 4096

local function continuation(byte)
  return byte ~= nil and byte >= 128 and byte < 192
end

function M.common_affixes(a, b)
  local n = math.min(#a, #b)
  local head = 0
  while head + CHUNK <= n and a:sub(head + 1, head + CHUNK) == b:sub(head + 1, head + CHUNK) do
    head = head + CHUNK
  end
  while head < n and a:byte(head + 1) == b:byte(head + 1) do head = head + 1 end
  while head > 0 and (continuation(a:byte(head + 1)) or continuation(b:byte(head + 1))) do
    head = head - 1
  end
  local tail, room = 0, n - head
  while tail + CHUNK <= room
      and a:sub(#a - tail - CHUNK + 1, #a - tail) == b:sub(#b - tail - CHUNK + 1, #b - tail) do
    tail = tail + CHUNK
  end
  while tail < room and a:byte(#a - tail) == b:byte(#b - tail) do tail = tail + 1 end
  while tail > 0 and continuation(a:byte(#a - tail + 1)) do tail = tail - 1 end
  return head, tail
end

---------------------------------------------------------------------------
-- Positions by line and column
---------------------------------------------------------------------------

local function line_col(buf, pos)
  pos = math.min(pos, buf:len())
  local line = buf:byte_to_line(pos)
  return { line, buf:char_index(pos) - buf:char_index(buf:line_to_byte(line)) }
end

local function position(buf, at)
  local s, e = buf:line_bounds(math.min(at[1], buf:line_count() - 1))
  return buf:char_to_byte(math.min(buf:char_index(s) + at[2], buf:char_index(e)))
end

local function save_positions(buf)
  local saved = {
    point = line_col(buf, buf.saved_point or 0),
    mark = line_col(buf, buf.saved_mark or 0),
    views = {},
  }
  local views = { view.current() }
  local window = require "window"
  if window.current() then
    for _, win in ipairs(window.all()) do
      if win.view ~= views[1] then views[#views + 1] = win.view end
    end
  end
  for _, v in ipairs(views) do
    if v.buf == buf then
      saved.views[#saved.views + 1] = {
        view = v,
        point = line_col(buf, v:point()),
        mark = line_col(buf, v:raw_mark()),
        active = v.mark_active,
        follow = v.follow,
        scroll = v.scroll_line,
      }
    end
  end
  return saved
end

local function restore_positions(buf, saved)
  buf.saved_point, buf.saved_mark = position(buf, saved.point), position(buf, saved.mark)
  for _, s in ipairs(saved.views) do
    local v = s.view
    v:set_point(position(buf, s.point))
    v:set_mark(position(buf, s.mark))
    v.mark_active, v.follow = s.active, s.follow
    v.scroll_line = math.min(s.scroll, buf:line_count() - 1)
  end
end

---------------------------------------------------------------------------
-- Reload
---------------------------------------------------------------------------

function M.reload(buf)
  local st = core.file.stat(buf.path)
  local tmp = core.buf.new()
  local ok, err = core.file.load(tmp, buf.path)
  local text = ok and core.buf.read(tmp, 0, core.buf.len(tmp))
  local crlf = ok and core.buf.crlf(tmp)
  core.buf.free(tmp)
  if not ok then return nil, err end
  local old = buf:text()
  if old ~= text then
    local head, tail = M.common_affixes(old, text)
    local saved = save_positions(buf)
    local narrow = package.loaded.narrow
    if narrow and narrow.active and narrow.active(buf) then
      local lo, hi = narrow.bounds(buf)
      local s, e = head, #old - tail
      if (s < lo and e > lo) or (s < hi and e > hi) or (lo == hi and s <= lo and e > hi) then
        narrow.widen(buf)
      end
    end
    undo.boundary(buf)
    buf.reverting = true
    edit.replace(buf, head, #old - tail, text:sub(head + 1, #text - tail), { force = true })
    buf.reverting = nil
    undo.boundary(buf)
    restore_positions(buf, saved)
  end
  core.buf.set_crlf(buf.id, crlf)
  undo.mark_saved(buf)
  buf:stamp(st)
  buf:apply_file_properties()
  modes.update_mode_line()
  hooks.run("after_revert", buf)
  return true
end

local function check(buf)
  if buf.dired then
    -- A wdired buffer is being edited; only a plain listing is re-read.
    if buf.major_mode ~= "dired-mode" then return end
    local st = core.file.stat(buf.dired.dir)
    if st and st.mtime_ns ~= buf.dired_mtime then
      buf.dired_mtime = st.mtime_ns
      require("dired").refresh(buf)
    end
    return
  end
  if not buf.path or buf.special then return end
  local state, st = buf:disk_state()
  if state == "deleted" then
    if not buf.disk_reported then
      buf.disk_reported = true
      echo.show("File " .. buf.path .. " was deleted on disk")
    end
    return
  end
  buf.disk_reported = nil
  if state == "same" or st.is_dir or buf:is_dirty() then return end
  local ok, err = M.reload(buf)
  if ok then
    buf.reload_failed = nil
    echo.show("Reverted " .. buf.path)
  elseif buf.reload_failed ~= st.mtime_ns then
    buf.reload_failed = st.mtime_ns
    echo.error("Cannot revert " .. buf.path .. ": " .. tostring(err))
  end
end

function M.check_all()
  -- A suspended command or running macro may hold positions in any buffer.
  local macro = package.loaded["cmd.macro"]
  if not vars.get("auto_revert_mode") or commands.busy() or (macro and macro.running()) then
    return
  end
  for _, buf in ipairs(buffer.list()) do
    if buf.alive then check(buf) end
  end
end

---------------------------------------------------------------------------
-- Triggers
---------------------------------------------------------------------------

local focused = not core.sys.headless()
local pending

local function disarm()
  if pending then
    timer.cancel(pending)
    pending = nil
  end
end

local function arm()
  if pending or not focused or not vars.get("auto_revert_mode") then return end
  for _, buf in ipairs(buffer.list()) do
    if buf.dired or (buf.path and not buf.special) then
      pending = timer.after(vars.get("auto_revert_interval_ms"), function()
        pending = nil
        M.check_all()
        arm()
      end)
      return
    end
  end
end

vars.define("auto_revert_mode", {
  default = true,
  type = "boolean",
  on_change = function(on)
    if on then arm() else disarm() end
  end,
  doc = "Reload unmodified buffers whose files changed on disk.",
})

vars.define("auto_revert_interval_ms", {
  default = 5000,
  type = { integer = { min = 100 } },
  doc = "Milliseconds between checks for changed files while the window has focus.",
})

hooks.add("pre_event", function(ev)
  if ev.kind ~= core.EV.FOCUS then return end
  focused = ev.button == 1
  if focused then
    M.check_all()
    arm()
  else
    disarm()
  end
end)

hooks.add("buffer_opened", arm)
hooks.add("after_save", arm)
hooks.add("dired_after_readin", function(buf)
  local st = core.file.stat(buf.dired.dir)
  buf.dired_mtime = st and st.mtime_ns
  arm()
end)

commands.define("auto_revert_mode", function()
  local on = not vars.get("auto_revert_mode")
  vars.set("auto_revert_mode", on)
  echo.show("auto_revert_mode " .. (on and "enabled" or "disabled"))
end, "toggle reloading unmodified buffers when their files change")

---------------------------------------------------------------------------
-- Editing a file that changed on disk
---------------------------------------------------------------------------

local function ask(buf)
  local answer
  local function reply(value)
    return function(state)
      answer = value
      state.accept()
    end
  end
  local function no(state) state.cancel() end
  prompt.read(buf.name .. " changed on disk; really edit the buffer? (y, n, r)", {
    exclusive = true,
    keys = {
      y = reply("y"), ["S-y"] = reply("y"), r = reply("r"), ["S-r"] = reply("r"),
      n = no, ["S-n"] = no,
    },
  })
  return answer
end

edit.set_guard(function(buf)
  if not buf.path or buf.reverting or buf.saving or undo.is_dirty(buf)
      or not commands.running() then
    return
  end
  local state, st = buf:disk_state()
  if state ~= "changed" or st.mtime_ns == buf.edit_anyway then return end
  local answer = ask(buf)
  if answer == "y" then
    buf.edit_anyway = st.mtime_ns
    return
  end
  if answer == "r" then
    local ok, err = M.reload(buf)
    error(ok and "Buffer reverted from disk" or "Revert failed: " .. tostring(err), 0)
  end
  error("Edit cancelled: file changed on disk", 0)
end)

return M
