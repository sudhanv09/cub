-- cmd.wdired: edit file names of a Dired buffer as text (C-x C-q), apply on C-c C-c.
--
-- Frozen interface (0.4 contract):
--   Commands
--     wdired_change_to_wdired_mode   (bound by dired-mode to C-x C-q) makes the name ranges
--                                    editable, protects everything else (edit.protect), switches
--                                    the buffer to "wdired-mode"
--     wdired_finish_edit             C-c C-c / C-x C-s / C-x C-q: builds the plan, refuses on
--                                    conflicts (echo + point on the first bad line), confirms when
--                                    dired_confirm_renames, runs it, returns to dired-mode, refreshes
--     wdired_abort_changes           C-c C-k / C-c ESC: restores the listing, back to dired-mode
--   wdired.plan(buf) -> plan, conflicts
--     plan: array of { op = "rename" | "retarget", from, to, line }   (retarget: symlink target)
--     conflicts: array of { line, message }
--   Hook "dired_before_apply"(plan) may return false (cancel) or a replacement plan;
--   "dired_after_apply"(results) results: array of { op, from, to, ok, err }
--   Vars: dired_confirm_renames (default true)
--   Faces: wdired_edited
local core = require "core"
local buffer = require "buffer"
local commands = require "commands"
local decor = require "decor"
local echo = require "echo"
local edit = require "edit"
local faces = require "faces"
local fileops = require "fileops"
local hooks = require "hooks"
local keymap = require "keymap"
local modes = require "modes"
local prompt = require "prompt"
local vars = require "vars"
local window = require "window"

local M = {}

vars.define("dired_confirm_renames", {
  default = true,
  type = "boolean",
  doc = "Ask for confirmation before wdired applies renames.",
})

-- Defined on first use so loading this module does not register faces before Dired is used.
local wdired_edited_defined = false
local function ensure_face()
  if not wdired_edited_defined then
    faces.define("wdired_edited", { fg = 0xe67878, inherit = "default" },
      "Changed file names while editing a Dired buffer with wdired.")
    wdired_edited_defined = true
  end
end

-- buf -> edit session state. Weak keys so killed buffers do not leak.
local states = setmetatable({}, { __mode = "k" })

---------------------------------------------------------------------------
-- Session state
---------------------------------------------------------------------------

local function release_state(buf, st)
  states[buf] = nil
  if st then
    for _, item in ipairs(st.items) do
      edit.release(item.name_start)
      edit.release(item.name_end)
      if item.target_start then
        edit.release(item.target_start)
        edit.release(item.target_end)
      end
    end
  end
  edit.unprotect_all(buf)
  decor.clear(buf, "wdired")
end

hooks.add("buffer_killed", function(buf)
  local st = states[buf]
  if st then release_state(buf, st) end
end)

-- Recomputes the wdired_edited spans from the current text and markers.
local function recompute_faces(buf)
  local st = states[buf]
  if not st then return end
  local spans = {}
  local len = buf:len()
  for _, item in ipairs(st.items) do
    local ns, ne = item.name_start.pos, item.name_end.pos
    if ns >= 0 and ne > ns and ne <= len and buf:read(ns, ne - ns) ~= item.orig_name_text then
      spans[#spans + 1] = { start = ns, finish = ne, face = "wdired_edited" }
    end
    if item.target_start then
      local ts, te = item.target_start.pos, item.target_end.pos
      if ts >= 0 and te > ts and te <= len
          and buf:read(ts, te - ts) ~= item.orig_target_text then
        spans[#spans + 1] = { start = ts, finish = te, face = "wdired_edited" }
      end
    end
  end
  decor.set(buf, "wdired", spans)
end

hooks.add("after_change", function(buf)
  if states[buf] then recompute_faces(buf) end
end)

local function build_session(buf)
  local dired = require "dired"
  local state = buf.dired
  local expected_lines = buf:line_count()
  local orig_lines = { buf:line_text(0), buf:line_text(1) }
  local items = {}
  local intervals = {}
  for i, entry in ipairs(state.entries) do
    local line = i + 1
    local s, f = dired.name_range(buf, line)
    local line_start, line_end = buf:line_bounds(line)
    local name_text, name_editable = dired.escape_name(entry.name)
    local prefix = buf:read(line_start, s - line_start)
    local item = {
      entry = entry,
      line = line,
      prefix = prefix,
      orig_name_text = name_text,
      name_editable = name_editable,
      name_start = edit.marker(buf, s, false),
      name_end = edit.marker(buf, f, true),
    }
    local suffix_start = f
    if entry.type == "symlink" and entry.target ~= nil then
      local ts = f + 4
      local target_text, target_editable = dired.escape_name(entry.target)
      local te = ts + #target_text
      item.orig_target_text = target_text
      item.target_editable = target_editable
      item.target_start = edit.marker(buf, ts, false)
      item.target_end = edit.marker(buf, te, true)
      suffix_start = te
      if target_editable then intervals[#intervals + 1] = { s = ts, e = te } end
    end
    item.suffix = buf:read(suffix_start, line_end - suffix_start)
    if name_editable then intervals[#intervals + 1] = { s = s, e = f } end
    items[i] = item
  end
  table.sort(intervals, function(a, b) return a.s < b.s end)
  local pos = 0
  for _, r in ipairs(intervals) do
    if r.s > pos then edit.protect(buf, pos, r.s) end
    if r.s > pos then pos = r.s end
    if r.e > pos then pos = r.e end
  end
  if pos < buf:len() then edit.protect(buf, pos, buf:len()) end
  return {
    dir = state.dir,
    items = items,
    expected_lines = expected_lines,
    orig_lines = orig_lines,
  }
end

---------------------------------------------------------------------------
-- Planning
---------------------------------------------------------------------------

-- Reads the current name (and symlink target) of an item, verifying that the protected
-- parts of the listing still have their original structure.
local function extract_item(buf, item, len)
  local ns, ne = item.name_start.pos, item.name_end.pos
  if ns < 0 or ne < ns or ne > len then return nil end
  local name = buf:read(ns, ne - ns)
  if name:find("\n", 1, true) then return nil end
  if item.line >= buf:line_count() then return nil end
  local line_start, line_end = buf:line_bounds(item.line)
  if ns < line_start or ne > line_end then return nil end
  if ns < line_end and buf:byte_to_line(ns) ~= item.line then return nil end
  if ne > ns and buf:byte_to_line(ne - 1) ~= item.line then return nil end
  if buf:read(line_start, ns - line_start) ~= item.prefix then return nil end
  local target
  if item.target_start then
    local ts, te = item.target_start.pos, item.target_end.pos
    if ts < ne or te < ts or te > len or te > line_end then return nil end
    if buf:byte_to_line(ts) ~= item.line then return nil end
    if te > ts and buf:byte_to_line(te - 1) ~= item.line then return nil end
    if buf:read(ne, ts - ne) ~= " -> " then return nil end
    target = buf:read(ts, te - ts)
    if target:find("\n", 1, true) then return nil end
    if buf:read(te, line_end - te) ~= item.suffix then return nil end
  else
    if buf:read(ne, line_end - ne) ~= item.suffix then return nil end
  end
  return { name = name, target = target }
end

local function parent_of(path)
  local parent = path:match("^(.*)/[^/]+$")
  if parent == nil or parent == "" then return "/" end
  return parent
end

local function parent_is_dir(path)
  local st = core.file.stat(parent_of(path))
  return st ~= nil and st.is_dir == true
end

function M.plan(buf)
  local dired = require "dired"
  local st = buf and states[buf]
  local state = buf and buf.dired
  if not st or not state then return {}, {} end
  local plan, conflicts = {}, {}
  local len = buf:len()
  if buf:line_count() < 2 or buf:line_text(0) ~= st.orig_lines[1]
      or buf:line_text(1) ~= st.orig_lines[2] then
    conflicts[#conflicts + 1] = { line = 0, message = "Buffer structure changed" }
  end
  local extracted = {}
  for _, item in ipairs(st.items) do
    local cur = extract_item(buf, item, len)
    if not cur then
      conflicts[#conflicts + 1] = { line = item.line, message = "Buffer structure changed" }
    else
      extracted[item] = cur
    end
  end
  if buf:line_count() ~= st.expected_lines and #conflicts == 0 then
    conflicts[#conflicts + 1] = { line = 0, message = "Buffer structure changed" }
  end

  local renames = {}
  local retargets = {}
  for _, item in ipairs(st.items) do
    local cur = extracted[item]
    if cur then
      if cur.name ~= item.orig_name_text then
        local name = cur.name
        if name == "" then
          conflicts[#conflicts + 1] = { line = item.line, message = "Empty file name" }
        elseif name:find("%z") then
          conflicts[#conflicts + 1] = { line = item.line, message = "File name contains NUL" }
        else
          local to = dired.normalize(dired.join(st.dir, name))
          local cand = { line = item.line, from = item.entry.path, to = to, conflict = false }
          if not parent_is_dir(to) then
            conflicts[#conflicts + 1] = {
              line = item.line,
              message = "Parent directory does not exist: " .. parent_of(to),
            }
            cand.conflict = true
          end
          renames[#renames + 1] = cand
        end
      end
      if item.target_start and cur.target ~= item.orig_target_text then
        if cur.target:find("%z") then
          conflicts[#conflicts + 1] = { line = item.line, message = "Symlink target contains NUL" }
        else
          retargets[#retargets + 1] = {
            line = item.line, from = item.entry.path, to = cur.target,
          }
        end
      end
    end
  end

  local sources = {}
  for _, r in ipairs(renames) do sources[r.from] = true end
  local seen_target = {}
  for _, r in ipairs(renames) do
    if seen_target[r.to] then
      conflicts[#conflicts + 1] = { line = r.line, message = "Duplicate target: " .. r.to }
      r.conflict = true
    else
      seen_target[r.to] = true
      if not r.conflict and fileops.exists(r.to) and not sources[r.to] then
        conflicts[#conflicts + 1] = { line = r.line, message = "File already exists: " .. r.to }
        r.conflict = true
      end
    end
  end

  for _, item in ipairs(st.items) do
    local cur = extracted[item]
    if cur then
      if cur.name ~= item.orig_name_text then
        for _, r in ipairs(renames) do
          if r.line == item.line then
            if not r.conflict then
              plan[#plan + 1] = { op = "rename", from = r.from, to = r.to, line = r.line }
            end
            break
          end
        end
      end
      if item.target_start and cur.target ~= item.orig_target_text then
        for _, r in ipairs(retargets) do
          if r.line == item.line then
            plan[#plan + 1] = { op = "retarget", from = r.from, to = r.to, line = r.line }
            break
          end
        end
      end
    end
  end
  return plan, conflicts
end

---------------------------------------------------------------------------
-- Applying
---------------------------------------------------------------------------

-- hooks.run discards return values; the dired_before_apply contract needs them. Walk the
-- registered list directly (same error reporting as hooks.run) so false/table results work.
local function hook_list(name)
  for i = 1, 16 do
    local n, v = debug.getupvalue(hooks.run, i)
    if n == nil then break end
    if n == "lists" then return v[name] end
  end
  return nil
end

local function run_before_apply(plan)
  local list = hook_list("dired_before_apply")
  if not list or #list == 0 then return plan end
  local copy = { unpack(list) }
  local current = plan
  for i = 1, #copy do
    local ok, res = pcall(copy[i], current)
    if not ok then
      echo.error("hook dired_before_apply: " .. tostring(res))
    elseif res == false then
      return false
    elseif type(res) == "table" then
      current = res
    end
  end
  return current
end

local function unique_temp(path, used, reserved)
  local dired = require "dired"
  local parent = parent_of(path)
  local n = 1
  while true do
    local candidate = dired.join(parent, ".wdired-tmp-" .. tostring(n))
    if not used[candidate] and not reserved[candidate] and not fileops.exists(candidate) then
      used[candidate] = true
      return candidate
    end
    n = n + 1
  end
end

local function execute_plan(plan)
  local results_by_idx = {}
  local retargets, renames = {}, {}
  for i, op in ipairs(plan) do
    if op.op == "retarget" then
      retargets[#retargets + 1] = { op = op, idx = i }
    elseif op.op == "rename" then
      renames[#renames + 1] = { op = op, idx = i }
    else
      results_by_idx[i] = {
        op = op.op, from = op.from, to = op.to, ok = false, err = "unknown operation",
      }
    end
  end

  -- Retarget first, while links still have their listed names.
  for _, r in ipairs(retargets) do
    local op = r.op
    local ok, err = fileops.delete(op.from)
    if ok then ok, err = fileops.symlink(op.to, op.from) end
    results_by_idx[r.idx] = {
      op = "retarget", from = op.from, to = op.to,
      ok = ok and true or false, err = ok and nil or tostring(err),
    }
  end

  local sources = {}
  local reserved = {}
  for _, r in ipairs(renames) do
    sources[r.op.from] = true
    reserved[r.op.from] = true
    reserved[r.op.to] = true
  end
  local vacate = {}
  for _, r in ipairs(renames) do
    if r.op.to ~= r.op.from and sources[r.op.to] then vacate[r.op.to] = true end
  end
  local used_temp = {}
  local current, failed = {}, {}
  for _, r in ipairs(renames) do
    if vacate[r.op.from] then
      local tmp = unique_temp(r.op.from, used_temp, reserved)
      local ok, err = fileops.move(r.op.from, tmp)
      if ok then
        current[r] = tmp
      else
        failed[r] = tostring(err)
      end
    else
      current[r] = r.op.from
    end
  end
  for _, r in ipairs(renames) do
    local op = r.op
    local ok, err = false, failed[r]
    if not err then ok, err = fileops.move(current[r], op.to) end
    results_by_idx[r.idx] = {
      op = "rename", from = op.from, to = op.to,
      ok = ok and true or false, err = ok and nil or tostring(err),
    }
  end

  local results = {}
  for i = 1, #plan do results[i] = results_by_idx[i] end
  return results
end

local function restore_dired_mode(buf)
  if modes.get_major("dired-mode") then
    modes.set_major(buf, "dired-mode")
  else
    modes.set_major(buf, "fundamental-mode")
  end
end

local function leave_wdired(buf, st)
  release_state(buf, st)
  buf.read_only = true
  restore_dired_mode(buf)
  require("dired").refresh(buf)
  require("undo").reset(buf)
end

local function format_plan(plan)
  local lines = {}
  for i, op in ipairs(plan) do
    if op.op == "retarget" then
      lines[i] = string.format("%s -> %s (symlink target)", op.from, tostring(op.to))
    else
      lines[i] = string.format("%s -> %s", op.from, tostring(op.to))
    end
  end
  return table.concat(lines, "\n")
end

local function show_plan(plan)
  local plan_buf = buffer.new("*Dired Plan*", { special = true, read_only = true })
  buffer.with_writable(plan_buf, function()
    edit.replace(plan_buf, 0, plan_buf:len(), format_plan(plan), { undo = false })
  end)
  local win = window.display_buffer(plan_buf, { split = "below" })
  return win, plan_buf
end

local function find_views(buf)
  local out = {}
  local ok, view_mod = pcall(require, "view")
  if ok then
    local v = view_mod.current()
    if v and v.buf == buf then out[#out + 1] = v end
  end
  local ok_w, wins = pcall(window.list)
  if ok_w and wins then
    for _, w in ipairs(wins) do
      local v = w.view
      if v and v.buf == buf then
        local seen = false
        for _, x in ipairs(out) do if x == v then seen = true break end end
        if not seen then out[#out + 1] = v end
      end
    end
  end
  return out
end

local function conflict_point(buf, line)
  local max_line = math.max(0, buf:line_count() - 1)
  if line < 0 then line = 0 elseif line > max_line then line = max_line end
  local pos = buf:line_to_byte(line)
  buf.saved_point = pos
  for _, v in ipairs(find_views(buf)) do v:set_point(pos) end
end

---------------------------------------------------------------------------
-- Commands and mode
---------------------------------------------------------------------------

commands.define("wdired_change_to_wdired_mode", function()
  local buf = buffer.current()
  if not (buf and buf.dired) then
    echo.error("Not a Dired buffer")
    return
  end
  if states[buf] then return end
  ensure_face()
  buf.read_only = false
  local st = build_session(buf)
  states[buf] = st
  modes.set_major(buf, "wdired-mode")
  recompute_faces(buf)
end, "Make the file names of a Dired buffer editable")

commands.define("wdired_finish_edit", function()
  local buf = buffer.current()
  local st = states[buf]
  if not st then return end
  local plan, conflicts = M.plan(buf)
  if #conflicts > 0 then
    local c = conflicts[1]
    echo.error(c.message)
    conflict_point(buf, c.line or 0)
    return
  end
  if #plan == 0 then
    leave_wdired(buf, st)
    echo.show("(No changes to be performed)")
    return
  end
  local result = run_before_apply(plan)
  if result == false then
    echo.show("Cancelled")
    return
  end
  plan = result
  if #plan == 0 then
    leave_wdired(buf, st)
    echo.show("(No changes to be performed)")
    return
  end
  if vars.get("dired_confirm_renames", buf) then
    local win = show_plan(plan)
    local answer = prompt.yes_no(string.format("Rename %d file(s)?", #plan))
    window.quit_window(win, { kill = true })
    if not answer then
      echo.show("Cancelled")
      return
    end
  end
  local results = execute_plan(plan)
  hooks.run("dired_after_apply", results)
  leave_wdired(buf, st)
  local failures, ok_count = {}, 0
  for _, r in ipairs(results) do
    if r.ok then
      ok_count = ok_count + 1
    else
      failures[#failures + 1] = string.format("%s -> %s: %s",
        tostring(r.from), tostring(r.to), tostring(r.err))
    end
  end
  if #failures > 0 then
    echo.error(table.concat(failures, "; "))
  else
    echo.show(string.format("Renamed %d file(s)", ok_count))
  end
end, "Apply wdired changes: rename files and retarget symlinks")

commands.define("wdired_abort_changes", function()
  local buf = buffer.current()
  local st = states[buf]
  if not st then return end
  leave_wdired(buf, st)
  echo.show("Changes aborted")
end, "Abort wdired changes and restore the Dired listing")

commands.define("wdired_newline", function()
  echo.show("Newlines are not allowed in file names")
end, "Refuse a newline while editing Dired file names")

local map = keymap.new()
keymap.bind(map, "C-c C-c", "wdired_finish_edit")
keymap.bind(map, "C-x C-s", "wdired_finish_edit")
keymap.bind(map, "C-x C-q", "wdired_finish_edit")
keymap.bind(map, "C-c C-k", "wdired_abort_changes")
keymap.bind(map, "C-c escape", "wdired_abort_changes")
keymap.bind(map, "enter", "wdired_newline")

modes.define_major("wdired-mode", {
  label = "Editable Dired",
  keymap = map,
  doc = "Major mode for editing Dired file names as text.",
})

return M
