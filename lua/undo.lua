-- undo: per-buffer edit log, entirely in Lua.
--
-- API
--   undo.record(buf, kind, pos, text)   kind "insert" | "delete"; called by edit only
--   undo.boundary(buf)                  ends the current undo step
--   undo.command_done(buf, name)        called by the command loop after every command:
--                                        consecutive "self_insert" commands are merged into one
--                                        step (at most 20 characters, split when switching between
--                                        whitespace and non-whitespace); anything else ends the step
--   undo.undo(buf) -> pos|nil           reverts one step; returns where point should go:
--                                        for a reverted insert the insert position, for a reverted
--                                        delete the position after the re-inserted text (both taken
--                                        from the step's earliest entry). nil when nothing to undo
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

local M = {}

local MAX_RUN = 20 -- characters merged into one step of typed text
local MAX_RECORD = 256 -- bytes merged into one insert record (keeps concatenation cheap)

-- A step is a list of entries { kind, pos, text }. State per buffer:
--   done, redo   stacks of steps
--   open         true while the top of `done` still accepts new entries
--   saved        the step on top of `done` when last saved (EMPTY when `done` was empty)
--   run          { step, chars, class } of the typed text being merged, or nil
--   cmd_mark     entries the open step held before the current command's first edit (nil: no edit yet)
--   cmd_merged   bytes the current command appended to the entry before cmd_mark
local EMPTY = {}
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
  return { done = {}, redo = {}, open = false, saved = EMPTY, run = nil, cmd_mark = nil,
    cmd_merged = 0 }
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
    if #top == st.cmd_mark then st.cmd_merged = st.cmd_merged + #text end
    return
  end
  top[#top + 1] = { kind = kind, pos = pos, text = text }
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
local function command_run(top, mark, merged)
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

function M.command_done(buf, name)
  local st = states[buf]
  if not st then return end
  local top = st.done[#st.done]
  local run = st.run
  local continues = run and run.step == top
  if name ~= "self_insert" then
    -- Edits of another command never join a run of typed text.
    if st.cmd_mark and st.cmd_mark > 0 and continues then split_command(st, top) end
    end_step(st)
    return
  end
  if st.cmd_mark == nil then return end -- the command changed nothing
  local class, chars = command_run(top, st.cmd_mark, st.cmd_merged)
  if st.cmd_mark > 0 and not (continues and run.chars < MAX_RUN and run.class == class) then
    top, continues = split_command(st, top), false
  end
  if continues then
    run.chars = run.chars + chars
  else
    st.run = { step = top, chars = chars, class = class }
  end
  st.cmd_mark = nil
  st.cmd_merged = 0
end

function M.undo(buf)
  local st = states[buf]
  if not st or #st.done == 0 then return nil end
  local edit = require "edit"
  local step = table.remove(st.done)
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
  return first.pos + #first.text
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
