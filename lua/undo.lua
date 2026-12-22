-- undo: per-buffer edit log, entirely in Lua.
--
-- API
--   undo.record(buf, kind, pos, text)   kind "insert" | "delete"; called by edit only
--   undo.boundary(buf)                  ends the current undo step
--   undo.mark(buf) -> mark              ends the current step and names the newest one
--   undo.amalgamate(buf, mark)          merges the steps made since mark into one (keyboard
--                                       macros: one step per repetition)
--   undo.command_done(buf, name)        called by the command loop after every command:
--                                        consecutive "self_insert" commands are merged into one
--                                        step (at most 20 characters, split when switching between
--                                        whitespace and non-whitespace), and so are consecutive
--                                        "delete_backward" or "delete_forward" commands (at most
--                                        20 characters; a deleted newline is a step of its own,
--                                        and a delete that does not continue where the previous
--                                        one ended, i.e. point moved, starts a new step).
--                                        Anything else ends the step. Then the oldest steps are
--                                        dropped while the history
--                                        holds more than undo_limit bytes (never the newest)
--   undo.undo(buf) -> pos|nil           reverts one step; returns where point should go:
--                                        for a reverted insert the insert position, for a reverted
--                                        delete the position after the re-inserted text (both taken
--                                        from the step's earliest entry, or all of a run of
--                                        forward deletes). nil when nothing to undo
--   undo.redo(buf) -> pos|nil           re-applies the last undone step; returns the end of its last
--                                        entry (insert -> pos + #text, delete -> pos). nil when
--                                        nothing to redo. Any newly recorded edit clears redo
--   undo.mark_saved(buf)  undo.is_dirty(buf) -> bool  undo.reset(buf)
--                                       mark_saved ends the current step and remembers the history
--                                       position; is_dirty is true whenever the position differs
--                                       (undoing back to the saved state is clean again; a new edit
--                                       after undoing below the saved point makes it unreachable).
--                                       reset forgets all history and marks the buffer clean.
-- Undo and redo apply their inverse edits through `edit` with { undo = false}, so markers and
-- change hooks keep working.
local hooks = require "hooks"
local vars = require "vars"

local M = {}

local MAX_RUN = 20 -- characters merged into one step of typed or deleted text
local MAX_RECORD = 256 -- bytes merged into one insert record (keeps concatenation cheap)
local RECORD_BYTES = 32 -- counted against undo_limit for each record besides its text

vars.define("undo_limit", {
  default = 8 * 1024 * 1024,
  type = { integer = { min = 0 } },
  doc = "Bytes of undo history kept per buffer; the oldest steps are dropped beyond it, never "
    .. "the newest.",
})

-- A step is a list of entries { kind, pos, text }. State per buffer:
--   done, redo   stacks of steps
--   bytes        size of `done`: text plus RECORD_BYTES per entry
--   open         true while the top of `done` still accepts new entries
--   saved        the step on top of `done` when last saved; EMPTY for the state below the
--                oldest step, LOST when the saved state was dropped from the history
--   run          { step, command, chars, class } of the commands being merged, or nil
--   cmd_mark     entries the open step held before the current command's first edit (nil: no edit yet)
--   cmd_merged   bytes the current command appended to the entry before cmd_mark
local EMPTY = {}
local LOST = {}
local EMPTY_TOUCHED = {}
local states = setmetatable({}, { __mode = "k" })
local touched = {}
local touched_next = {}
local touched_set = {}

local function drop_touched(buf)
  for i = #touched, 1, -1 do
    if touched[i] == buf then table.remove(touched, i) end
  end
  for i = #touched_next, 1, -1 do
    if touched_next[i] == buf then table.remove(touched_next, i) end
  end
end

hooks.add("buffer_killed", function(buf)
  states[buf] = nil
  touched_set[buf] = nil
  drop_touched(buf)
end)

local function fresh()
  return { done = {}, redo = {}, bytes = 0, open = false, saved = EMPTY, run = nil, cmd_mark = nil,
    cmd_merged = 0 }
end

local function step_bytes(step)
  local n = 0
  for i = 1, #step do n = n + #step[i].text + RECORD_BYTES end
  return n
end

-- Drops the oldest steps beyond undo_limit. The state below the remaining steps is the one
-- after the last dropped step.
local function trim(st)
  local limit = vars.get("undo_limit")
  local done = st.done
  if st.bytes <= limit or #done < 2 then return end
  local drop = 0
  repeat
    drop = drop + 1
    local step = done[drop]
    st.bytes = st.bytes - step_bytes(step)
    if st.saved == step then
      st.saved = EMPTY
    elseif st.saved == EMPTY then
      st.saved = LOST
    end
  until st.bytes <= limit or drop == #done - 1
  local n = #done
  for i = drop + 1, n do done[i - drop] = done[i] end
  for i = n - drop + 1, n do done[i] = nil end
end

local function state(buf)
  local st = states[buf]
  if not st then
    st = fresh()
    states[buf] = st
  end
  return st
end

local function end_step(st)
  st.open = false
  st.run = nil
  st.cmd_mark = nil
  st.cmd_merged = 0
end

function M.record(buf, kind, pos, text)
  local st = state(buf)
  if not touched_set[buf] then
    touched_set[buf] = true
    touched[#touched + 1] = buf
  end
  if #st.redo > 0 then st.redo = {} end
  local top = st.done[#st.done]
  local last
  if st.open and top then
    if st.cmd_mark == nil then
      st.cmd_mark = #top
      st.cmd_merged = 0
    end
    last = top[#top]
  else
    top = {}
    st.done[#st.done + 1] = top
    st.open = true
    st.cmd_mark = 0
    st.cmd_merged = 0
  end
  -- Consecutive inserts in one step share a record, so typing allocates no table
  -- per character; the cap keeps the string concatenation cheap.
  if kind == "insert" and last and last.kind == "insert"
      and pos == last.pos + #last.text and #last.text + #text <= MAX_RECORD then
    last.text = last.text .. text
    st.bytes = st.bytes + #text
    if #top == st.cmd_mark then st.cmd_merged = st.cmd_merged + #text end
    return
  end
  top[#top + 1] = { kind = kind, pos = pos, text = text }
  st.bytes = st.bytes + #text + RECORD_BYTES
end

-- Callers consume the returned list before the next take, so rotate two reusable lists.
function M.take_touched()
  if #touched == 0 then return EMPTY_TOUCHED end
  local list = touched
  local spare = touched_next
  -- Clear the list from the previous take before it collects the next batch.
  for i = #spare, 1, -1 do spare[i] = nil end
  touched_next = list
  touched = spare
  for b in pairs(touched_set) do touched_set[b] = nil end
  return list
end

function M.boundary(buf)
  local st = states[buf]
  if st then end_step(st) end
end

function M.mark(buf)
  local st = states[buf]
  if not st then return EMPTY end
  end_step(st)
  return st.done[#st.done] or EMPTY
end

function M.amalgamate(buf, mark)
  local st = states[buf]
  if not st then return end
  end_step(st)
  local done = st.done
  local base = 0
  if mark ~= EMPTY then
    base = #done
    while base > 0 and done[base] ~= mark do base = base - 1 end
    if base == 0 then return end -- undone or dropped from the history meanwhile
  end
  local step = done[base + 1]
  if not step or not done[base + 2] then return end
  -- A state saved between two of the merged steps can no longer be reached.
  local saved = st.saved
  if saved == done[#done] then
    st.saved = step
  else
    for i = base + 1, #done - 1 do
      if done[i] == saved then st.saved = LOST end
    end
  end
  for i = base + 2, #done do
    local part = done[i]
    done[i] = nil
    for j = 1, #part do step[#step + 1] = part[j] end
  end
end

local function class_of(text)
  if #text == 1 then
    local b = text:byte()
    return (b == 32 or (b >= 9 and b <= 13)) and "space" or "word"
  end
  return text:find("%S") and "word" or "space"
end

local function char_count(text)
  if #text == 1 then return 1 end
  local _, n = text:gsub("[^\128-\191]", "")
  return n
end

-- Class and character count of the text the current command inserted (entries after `mark`,
-- plus the bytes it appended to the entry before `mark`).
-- A command mixing classes counts as "word" if any inserted text has a non-space.
local function typed_run(top, mark, merged)
  local class, chars = "space", 0
  if merged > 0 then
    local text = top[mark].text:sub(-merged)
    if class_of(text) == "word" then class = "word" end
    chars = chars + char_count(text)
  end
  for i = mark + 1, #top do
    local en = top[i]
    if en.kind == "insert" then
      if class_of(en.text) == "word" then class = "word" end
      chars = chars + char_count(en.text)
    end
  end
  return class, chars
end

-- Class ("newline" or "text") and character count of what a delete command removed.
local function deleted_run(top, mark)
  local class, chars = "text", 0
  for i = mark + 1, #top do
    local text = top[i].text
    if text:find("\n", 1, true) then class = "newline" end
    chars = chars + char_count(text)
  end
  return class, chars
end

-- Whether the current delete command's first edit starts where the previous one's last
-- edit ended (point has not moved between them).
local function adjacent(top, mark, name)
  local prev, cur = top[mark], top[mark + 1]
  if prev.kind ~= "delete" or cur.kind ~= "delete" then return false end
  if name == "delete_backward" then return cur.pos + #cur.text == prev.pos end
  return cur.pos == prev.pos
end

-- Moves the entries the current command added to the open step into a step of their own.
local function split_command(st, top)
  local fresh_step = {}
  local mark = st.cmd_mark
  local merged = st.cmd_merged
  if merged > 0 then
    local en = top[mark]
    local base = #en.text - merged
    local suffix = en.text:sub(base + 1)
    en.text = en.text:sub(1, base)
    fresh_step[1] = { kind = "insert", pos = en.pos + base, text = suffix }
  end
  for i = mark + 1, #top do
    fresh_step[#fresh_step + 1] = top[i]
    top[i] = nil
  end
  st.done[#st.done + 1] = fresh_step
  st.cmd_merged = 0
  return fresh_step
end

local MERGED = { self_insert = true, delete_backward = true, delete_forward = true }

-- Keeps the current command's edits in the open step when they continue its run, else
-- moves them to a new step.
local function merge_command(st, name)
  local top = st.done[#st.done]
  local run = st.run
  local continues = run and run.step == top
  if not MERGED[name] then
    -- Edits of another command never join a run.
    if st.cmd_mark and st.cmd_mark > 0 and continues then split_command(st, top) end
    end_step(st)
    return
  end
  if st.cmd_mark == nil then return end -- the command changed nothing
  local typed = name == "self_insert"
  local class, chars
  if typed then
    class, chars = typed_run(top, st.cmd_mark, st.cmd_merged)
  else
    class, chars = deleted_run(top, st.cmd_mark)
  end
  if st.cmd_mark > 0 then
    local joins = continues and run.command == name and run.class == class
    if typed then
      joins = joins and run.chars < MAX_RUN
    else
      joins = joins and class ~= "newline" and run.chars + chars <= MAX_RUN
        and adjacent(top, st.cmd_mark, name)
    end
    if not joins then
      top, continues = split_command(st, top), false
    end
  end
  if continues then
    run.chars = run.chars + chars
  else
    st.run = { step = top, command = name, chars = chars, class = class }
  end
  st.cmd_mark = nil
  st.cmd_merged = 0
end

function M.command_done(buf, name)
  local st = states[buf]
  if not st then return end
  merge_command(st, name)
  trim(st)
end

function M.undo(buf)
  local st = states[buf]
  if not st or #st.done == 0 then return nil end
  local edit = require "edit"
  local step = table.remove(st.done)
  st.bytes = st.bytes - step_bytes(step)
  end_step(st)
  for i = #step, 1, -1 do
    local en = step[i]
    if en.kind == "insert" then
      edit.delete(buf, en.pos, en.pos + #en.text, { undo = false })
    else
      edit.insert(buf, en.pos, en.text, { undo = false })
    end
  end
  st.redo[#st.redo + 1] = step
  local first = step[1]
  if first.kind == "insert" then return first.pos end
  -- A run of forward deletes removed one contiguous text, entry by entry.
  local pos = first.pos + #first.text
  for i = 2, #step do
    local en = step[i]
    if en.kind ~= "delete" or en.pos ~= first.pos then break end
    pos = pos + #en.text
  end
  return pos
end

function M.redo(buf)
  local st = states[buf]
  if not st or #st.redo == 0 then return nil end
  local edit = require "edit"
  local step = table.remove(st.redo)
  for i = 1, #step do
    local en = step[i]
    if en.kind == "insert" then
      edit.insert(buf, en.pos, en.text, { undo = false })
    else
      edit.delete(buf, en.pos, en.pos + #en.text, { undo = false })
    end
  end
  st.done[#st.done + 1] = step
  st.bytes = st.bytes + step_bytes(step)
  end_step(st)
  local last = step[#step]
  if last.kind == "insert" then return last.pos + #last.text end
  return last.pos
end

function M.mark_saved(buf)
  local st = state(buf)
  end_step(st)
  st.saved = st.done[#st.done] or EMPTY
end

function M.is_dirty(buf)
  local st = states[buf]
  if not st then return false end
  return (st.done[#st.done] or EMPTY) ~= st.saved
end

function M.reset(buf)
  states[buf] = nil
end

return M
