-- undo: per-buffer edit log, entirely in Lua.
--
-- API
--   undo.record(buf, kind, pos, text)   kind "insert" | "delete"; called by edit only
--   undo.on_step(buf, pos, fn)          makes fn part of the current step: fn(buf, false) when
--                                       the step is undone, fn(buf, true) when redone, in the
--                                       place of the call among the step's edits (pos is where
--                                       point goes when the step holds no edit), and
--                                       fn(buf, nil) when undo in region takes back its edits
--   undo.set_crlf(buf, on, pos)         changes the buffer's line ending, undone and redone
--                                       with the current step (hook before_crlf(buf) runs
--                                       before each such change)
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
-- Nothing is lost by editing after an undo: the next recorded edit appends the undone steps
-- and their reversals to the history (as in Emacs), so further undos pass back through them.
--   undo.undo(buf) -> pos|nil           reverts one step; returns where point should go:
--                                        for a reverted insert the insert position, for a reverted
--                                        delete the position after the re-inserted text (both taken
--                                        from the step's earliest entry, or all of a run of
--                                        forward deletes). nil when nothing to undo
--   undo.redo(buf) -> pos|nil           re-applies the last undone step; returns the end of its last
--                                        entry (insert -> pos + #text, delete -> pos). nil when
--                                        nothing to redo. A newly recorded edit ends redo
--   undo.undo_in_region(buf, s?, e?) -> s, e | nil
--                                       with s, e: starts a chain over [s, e]; without: goes on
--                                        with the live one. Reverts the newest step not yet seen
--                                        by the chain whose changes, carried through the later
--                                        ones left in place, lie inside the region; steps whose
--                                        changes overlap or cannot be ordered against a later one
--                                        are skipped. The reversal is a new step, so it can be
--                                        undone. Returns the region's new bounds; nil when no
--                                        step is left
--   undo.region_chain(buf) -> count|nil   reversals made by the chain, while the text has not
--                                        changed since its last one
--   undo.redo_region(buf) -> s, e       takes back the chain's newest reversal and ends the chain
--   undo.changes(buf, limit) -> next    next() -> pos|nil: where the edits of the history are in
--                                       the text now, newest first, undoing and redoing counted
--                                       as edits; looks at no more than `limit` records
--   undo.mark_saved(buf)  undo.is_dirty(buf) -> bool  undo.reset(buf)
--                                       mark_saved ends the current step and remembers the state of
--                                       the text; is_dirty is true whenever the state differs
--                                       (undoing back to the saved state is clean again).
--                                       reset forgets all history and marks the buffer clean.
--   undo.forget_saved(buf)              no state in the history counts as saved any more
--                                       (the file changed under the buffer)
-- Undo and redo apply their inverse edits through `edit` with { undo = false}, so markers and
-- change hooks keep working.
local core = require "core"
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

-- A step is a list of entries { kind, pos, text }, and `state`, a number naming the text after
-- it: equal numbers mean equal texts. State per buffer:
--   done, redo   stacks of steps
--   bytes        size of `done`: text plus RECORD_BYTES per entry
--   open         true while the top of `done` still accepts new entries
--   base, saved  the state below the oldest step; the state when last saved
--   run          { step, command, chars, class } of the commands being merged, or nil
--   cmd_mark     entries the open step held before the current command's first edit (nil: no edit yet)
--   cmd_merged   bytes the current command appended to the entry before cmd_mark
--   cmd_state    the open step's state before the current command (when cmd_mark > 0)
--   chain        undo in region, or nil: { i, hunks, s, e, gen, count }: i the next step to
--                look at, hunks the changes left in place above it (see compose)
local last_state = 0
local EMPTY_TOUCHED = {}
local EMPTY = {} -- mark of a history without steps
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
  return { done = {}, redo = {}, bytes = 0, open = false, base = 0, saved = 0, run = nil,
    cmd_mark = nil, cmd_merged = 0 }
end

local function new_state()
  last_state = last_state + 1
  return last_state
end

local function current_state(st)
  local top = st.done[#st.done]
  return top and top.state or st.base
end

local function step_bytes(step)
  local n = 0
  for i = 1, #step do n = n + #step[i].text + RECORD_BYTES end
  return n
end

local function push(st, step)
  st.done[#st.done + 1] = step
  st.bytes = st.bytes + step_bytes(step)
end

-- The step that reverts `step`.
local function inverse(step, state)
  local out = { state = state }
  for i = #step, 1, -1 do
    local en = step[i]
    if en.kind == "call" then
      out[#out + 1] = { kind = "call", pos = en.pos, text = "", fn = en.fn, forward = not en.forward }
    else
      out[#out + 1] = { kind = en.kind == "insert" and "delete" or "insert", pos = en.pos, text = en.text }
    end
  end
  return out
end

-- Turns the undone steps into history: the steps as they were, then their reversals.
local function keep_undone(st)
  local redo = st.redo
  local n = #redo
  local below = current_state(st)
  for i = n, 1, -1 do push(st, redo[i]) end
  for i = 1, n do push(st, inverse(redo[i], i < n and redo[i + 1].state or below)) end
  st.redo = {}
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
    st.base = step.state
  until st.bytes <= limit or drop == #done - 1
  local n = #done
  for i = drop + 1, n do done[i - drop] = done[i] end
  for i = n - drop + 1, n do done[i] = nil end
  if st.chain then st.chain.i = math.max(0, st.chain.i - drop) end
  if st.narrow_chain then st.narrow_chain.i = math.max(0, st.narrow_chain.i - drop) end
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

function M.record(buf, kind, pos, text, opts)
  local st = state(buf)
  if not touched_set[buf] then
    touched_set[buf] = true
    touched[#touched + 1] = buf
  end
  if #st.redo > 0 then keep_undone(st) end
  st.chain = nil
  st.narrow_chain = nil
  local is_auto_outside = (opts and opts.allow_outside_narrow) and true or false
  local top = st.done[#st.done]
  local last
  if st.open and top then
    if st.cmd_mark == nil then
      st.cmd_mark = #top
      st.cmd_merged = 0
      st.cmd_state = top.state
    end
    last = top[#top]
    top.state = new_state()
    if not is_auto_outside then top.auto_outside = false end
  else
    top = { state = new_state(), auto_outside = is_auto_outside }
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

local function set_eol(buf, on)
  hooks.run("before_crlf", buf)
  core.buf.set_crlf(buf.id, on)
  require("modes").update_mode_line()
end

function M.on_step(buf, pos, fn)
  M.record(buf, "call", pos, "")
  local done = states[buf].done
  local en = done[#done][#done[#done]]
  en.fn, en.forward = fn, true
end

-- Changes the line ending as part of the current step.
function M.set_crlf(buf, on, pos)
  if core.buf.crlf(buf.id) == on then return end
  set_eol(buf, on)
  M.on_step(buf, pos, function(b, forward)
    if forward ~= nil then set_eol(b, forward == on) end
  end)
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
  step.state = done[#done].state
  st.chain = nil
  st.narrow_chain = nil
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
  return core.text.clusters(text)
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
  local fresh_step = { state = top.state }
  top.state = st.cmd_state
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

-- The index of the first edit at or after `i` going by `by`; `i` when there is none.
local function edit_index(step, i, by)
  local k = i
  while step[k] and step[k].kind == "call" do k = k + by end
  return step[k] and k or i
end

-- Undo in region took back edits of `step`: its calls hear of it.
local function partly_undone(buf, step)
  for i = 1, #step do
    if step[i].kind == "call" then step[i].fn(buf, nil) end
  end
end

local function step_in_narrow(buf, step)
  local narrow = package.loaded.narrow
  if not (narrow and narrow.active and narrow.active(buf)) then return true end
  local lo, hi = narrow.bounds(buf)
  for i = 1, #step do
    local en = step[i]
    local n = #en.text
    if n > 0 then
      if en.kind == "insert" then
        if en.pos < lo or en.pos > hi then return false end
        -- start marker has advance = false, finish marker has advance = true.
        hi = hi + n
      else
        if en.pos < lo or en.pos + n > hi then return false end
        hi = hi - n
      end
    end
  end
  return true
end

local function check_step_in_narrow(buf, step)
  if not step_in_narrow(buf, step) then
    error("Changes to be undone are outside visible portion of buffer", 0)
  end
end

local function apply(buf, step)
  local edit = require "edit"
  for i = 1, #step do
    local en = step[i]
    if en.kind == "call" then
      en.fn(buf, en.forward)
    elseif en.kind == "insert" then
      edit.insert(buf, en.pos, en.text, { undo = false })
    else
      edit.delete(buf, en.pos, en.pos + #en.text, { undo = false })
    end
  end
end

local locate, compose, reversal

local function undo_past_auto_outside(buf, st)
  local narrow = package.loaded.narrow
  local lo, hi = narrow.bounds(buf)
  local chain = st.narrow_chain
  if not chain or chain.gen ~= buf.gen then
    if #st.redo > 0 then keep_undone(st) end
    chain = { i = #st.done, hunks = {}, s = lo, e = hi, count = 0, gen = buf.gen }
    st.narrow_chain = chain
  else
    chain.s, chain.e = lo, hi
  end
  while chain.i > 0 do
    local i = chain.i
    local cand = st.done[i]
    chain.i = i - 1
    local edits, hunks, finish = reversal(chain, cand)
    if edits then
      if #hunks > 0 then
        edits.state = new_state()
      else
        edits.state = i > 1 and st.done[i - 1].state or st.base
      end
      apply(buf, edits)
      push(st, edits)
      partly_undone(buf, cand)
      chain.hunks, chain.e, chain.gen, chain.count = hunks, finish, buf.gen, chain.count + 1
      local first = edits[#edits]
      if first.kind == "delete" then return first.pos end
      local pos = first.pos + #first.text
      for k = #edits - 1, 1, -1 do
        local en = edits[k]
        if en.kind ~= "insert" or en.pos ~= first.pos then break end
        pos = pos + #en.text
      end
      return pos
    elseif cand.auto_outside then
      for k = #cand, 1, -1 do compose(chain.hunks, cand[k]) end
    else
      chain.i = i
      error("Changes to be undone are outside visible portion of buffer", 0)
    end
  end
  error("Changes to be undone are outside visible portion of buffer", 0)
end

function M.undo(buf)
  local st = states[buf]
  if not st or #st.done == 0 then return nil end
  require("edit").check_guard(buf)
  local narrow = package.loaded.narrow
  local is_narrow = narrow and narrow.active and narrow.active(buf)
  if is_narrow and st.narrow_chain and st.narrow_chain.gen == buf.gen then
    st.chain = nil
    end_step(st)
    return undo_past_auto_outside(buf, st)
  end
  st.narrow_chain = nil
  local step = st.done[#st.done]
  local inv = inverse(step)
  if not step_in_narrow(buf, inv) then
    if is_narrow and step.auto_outside then
      st.chain = nil
      end_step(st)
      return undo_past_auto_outside(buf, st)
    end
    error("Changes to be undone are outside visible portion of buffer", 0)
  end
  table.remove(st.done)
  st.bytes = st.bytes - step_bytes(step)
  st.chain = nil
  end_step(st)
  apply(buf, inv)
  st.redo[#st.redo + 1] = step
  local at = edit_index(step, 1, 1)
  local first = step[at]
  if first.kind == "insert" then return first.pos end
  -- A run of forward deletes removed one contiguous text, entry by entry.
  local pos = first.pos + #first.text
  for i = at + 1, #step do
    local en = step[i]
    if en.kind ~= "delete" or en.pos ~= first.pos then break end
    pos = pos + #en.text
  end
  return pos
end

function M.redo(buf)
  local st = states[buf]
  if not st then return nil end
  local narrow = package.loaded.narrow
  local is_narrow = narrow and narrow.active and narrow.active(buf)
  if is_narrow and st.narrow_chain and st.narrow_chain.gen == buf.gen and st.narrow_chain.count > 0 then
    require("edit").check_guard(buf)
    local step = st.done[#st.done]
    local inv = inverse(step)
    check_step_in_narrow(buf, inv)
    table.remove(st.done)
    st.bytes = st.bytes - step_bytes(step)
    st.narrow_chain = nil
    st.chain = nil
    end_step(st)
    apply(buf, inv)
    local last = inv[#inv]
    if last.kind == "insert" then return last.pos + #last.text end
    return last.pos
  end
  st.narrow_chain = nil
  if #st.redo == 0 then return nil end
  require("edit").check_guard(buf)
  local step = st.redo[#st.redo]
  check_step_in_narrow(buf, step)
  table.remove(st.redo)
  st.chain = nil
  apply(buf, step)
  push(st, step)
  end_step(st)
  local last = step[edit_index(step, #step, -1)]
  if last.kind == "insert" then return last.pos + #last.text end
  return last.pos
end

-- Undo in region. S is the text after the step being looked at, B the buffer. `hunks` lists,
-- in order, where they differ: S[s, s + sl) is `bl` bytes in B (offsets in S).

-- Where the change `en` of S is in B, or nil when the hunks overlap it, or when text was added
-- exactly where deleted text would go back.
locate = function(hunks, en)
  local p, n = en.pos, en.kind == "insert" and #en.text or 0
  local shift = 0
  for i = 1, #hunks do
    local h = hunks[i]
    if n > 0 then
      if h.s < p + n and h.s + h.sl > p then return nil end
    elseif (h.s < p and p < h.s + h.sl) or (h.sl == 0 and h.s == p) then
      return nil
    end
    if h.s + h.sl <= p then shift = shift + h.bl - h.sl end
  end
  return p + shift
end

-- Leaves `en` in place: S goes back to before it while B stays.
compose = function(hunks, en)
  if en.kind == "call" then return end
  local a = en.pos
  local x = en.kind == "insert" and #en.text or 0 -- bytes of S after `en` ...
  local y = #en.text - x -- ... that were this many before it
  local first = 1
  while hunks[first] and hunks[first].s + hunks[first].sl < a do first = first + 1 end
  local lo, hi, extra = a, a + x, 0
  local h = hunks[first]
  while h and h.s <= a + x do
    lo, hi = math.min(lo, h.s), math.max(hi, h.s + h.sl)
    extra = extra + h.bl - h.sl
    table.remove(hunks, first)
    h = hunks[first]
  end
  for i = first, #hunks do hunks[i].s = hunks[i].s + y - x end
  local sl, bl = hi - lo - x + y, hi - lo + extra
  if sl > 0 or bl > 0 then table.insert(hunks, first, { s = lo, sl = sl, bl = bl }) end
end

-- The edits reverting `step` inside the chain's region, with the hunks and region that result,
-- or nil when it cannot be done.
reversal = function(chain, step)
  local hunks = {}
  for i, h in ipairs(chain.hunks) do hunks[i] = { s = h.s, sl = h.sl, bl = h.bl } end
  local edits, s, e = { state = 0 }, chain.s, chain.e
  for i = #step, 1, -1 do
    local en = step[i]
    if en.kind ~= "call" then
      local q = locate(hunks, en)
      local n = #en.text
      local inserted = en.kind == "insert"
      if not q or q < s or q + (inserted and n or 0) > e then return nil end
      edits[#edits + 1] = { kind = inserted and "delete" or "insert", pos = q, text = en.text }
      local from, delta = en.pos, n
      if inserted then from, delta = en.pos + n, -n end
      for _, h in ipairs(hunks) do
        if h.s >= from then h.s = h.s + delta end
    end
    e = e + delta
    end
  end
  if #edits == 0 then return nil end
  return edits, hunks, e
end

function M.region_chain(buf)
  local st = states[buf]
  local chain = st and st.chain
  if chain and chain.gen == buf.gen then return chain.count end
end

function M.undo_in_region(buf, s, e)
  local st = states[buf]
  if not st then return nil end
  require("edit").check_guard(buf)
  st.narrow_chain = nil
  end_step(st)
  if s then
    local narrow = package.loaded.narrow
    if narrow and narrow.active and narrow.active(buf) then
      local lo, hi = narrow.bounds(buf)
      if s < lo then s = lo end
      if e > hi then e = hi end
      if s > e then s, e = e, e end
    end
    if #st.redo > 0 then keep_undone(st) end
    st.chain = { i = #st.done, hunks = {}, s = s, e = e, count = 0 }
  end
  local chain = st.chain
  if not chain then return nil end
  local narrow = package.loaded.narrow
  if narrow and narrow.active and narrow.active(buf) then
    local lo, hi = narrow.bounds(buf)
    if chain.s < lo then chain.s = lo end
    if chain.e > hi then chain.e = hi end
    if chain.s > chain.e then chain.s, chain.e = chain.e, chain.e end
  end
  chain.gen = buf.gen
  while chain.i > 0 do
    local i = chain.i
    local step = st.done[i]
    chain.i = i - 1
    local edits, hunks, finish = reversal(chain, step)
    if edits then
      -- With nothing left in place above it, the text is the one from before the step.
      if #hunks > 0 then
        edits.state = new_state()
      else
        edits.state = i > 1 and st.done[i - 1].state or st.base
      end
      apply(buf, edits)
      push(st, edits)
      partly_undone(buf, step)
      chain.hunks, chain.e, chain.gen, chain.count = hunks, finish, buf.gen, chain.count + 1
      return chain.s, finish
    end
    for k = #step, 1, -1 do compose(chain.hunks, step[k]) end
  end
  return nil
end

function M.redo_region(buf)
  local st = states[buf]
  if not st or not st.chain or #st.done == 0 then return nil end
  local step = st.done[#st.done]
  local inv = inverse(step)
  check_step_in_narrow(buf, inv)
  table.remove(st.done)
  st.bytes = st.bytes - step_bytes(step)
  local s, e = st.chain.s, st.chain.e
  st.chain = nil
  end_step(st)
  apply(buf, inv)
  for i = 1, #step do
    local n = #step[i].text
    e = e + (step[i].kind == "delete" and n or -n)
  end
  return s, e
end

-- Where offset `p` of S is in B; inside changed text, the nearest place the change leaves.
local function carried(hunks, p)
  local shift = 0
  for i = 1, #hunks do
    local h = hunks[i]
    if h.s >= p then break end
    if h.s + h.sl > p then return h.s + shift + math.min(p - h.s, h.bl) end
    shift = shift + h.bl - h.sl
  end
  return p + shift
end

function M.changes(buf, limit)
  local st = states[buf]
  local done, redo = st and st.done or {}, st and st.redo or {}
  -- Newest first: what keep_undone would make of the history, the reversals then the steps.
  local n = #redo
  local total = 2 * n + #done
  local hunks, at, step, k, undone = {}, 0, nil, 0, false
  return function()
    while limit > 0 do
      if step == nil or k < 1 or k > #step then
        at = at + 1
        if at > total then return nil end
        undone = at <= n
        if undone then
          step = redo[n - at + 1]
        elseif at <= 2 * n then
          step = redo[at - n]
        else
          step = done[#done - (at - 2 * n) + 1]
        end
        k = undone and 1 or #step
      else
        local en = step[k]
        k = k + (undone and 1 or -1)
        if en.kind ~= "call" then
          limit = limit - 1
          -- A reversal is the entry's opposite.
          if undone then
            en = { kind = en.kind == "insert" and "delete" or "insert", pos = en.pos, text = en.text }
          end
          local pos = carried(hunks, en.kind == "insert" and en.pos + #en.text or en.pos)
          compose(hunks, en)
          return pos
        end
      end
    end
  end
end

function M.mark_saved(buf)
  local st = state(buf)
  end_step(st)
  st.saved = current_state(st)
end

function M.forget_saved(buf)
  local st = state(buf)
  end_step(st)
  st.saved = new_state()
end

function M.is_dirty(buf)
  local st = states[buf]
  if not st then return false end
  return current_state(st) ~= st.saved
end

function M.reset(buf)
  states[buf] = nil
  buf.base_text = nil
end

-- A step is applied and moved between the stacks as a whole: C-g waits for the end.
for _, name in ipairs { "undo", "redo", "undo_in_region", "redo_region" } do
  M[name] = require("quit").whole(M[name])
end

return M
