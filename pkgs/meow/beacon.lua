-- meow.beacon: one edit at many places.
--
-- With point inside the grab a buffer is in BEACON: every selection gets matching ones in the
-- rest of the grab, which are only drawn. i, a and c then record what is typed, and Escape
-- replays it at each of them. s and r act on all at once. F3 records any keys, F4 ends that and
-- replays them; F4 alone replays the last keyboard macro. All of it is one undo step.
--
-- What the others are depends on the selection:
--   none, e b E B, f t, m    cursors: the same column on every line, the ends of all words, every
--                            such character, every line's indentation
--   w W v n                  every match
--   x                        groups of as many lines
--   H J K L                  the same columns on every line
local S = require "meow.state"
local T = require "meow.text"
local C = require "meow.commands"

local edit, macro, undo = cub.edit, cub.macro, cub.undo

local M = {}
local fakes = {}      -- { s, e (nil for a cursor), back, kind }
local shown_in = nil  -- the view they are drawn in
local job = nil       -- the edit going on: { buf, view, mark, fakes (markers), enter, main }

-- ---- finding the others

local function lines_of(buf, s, e)
  local first, last = buf:byte_to_line(s), buf:byte_to_line(e)
  if last > first and T.line_start(buf, last) == e then last = last - 1 end
  return first, last
end

local FIND = {}

function FIND.char(v, buf, _, s, e, add)
  local point = v:point()
  local here, col = buf:byte_to_line(point), v:column(point)
  for line = buf:byte_to_line(s), buf:byte_to_line(e) do
    local pos = v:pos_at_column(line, col)
    if line ~= here and pos >= s and pos <= e and v:column(pos) == col then add(pos) end
  end
end

function FIND.columns(v, buf, _, s, e, add)
  local from, to = v:selection()
  if not from then return FIND.char(v, buf, nil, s, e, add) end
  local here = buf:byte_to_line(from)
  if buf:byte_to_line(to) ~= here then return end
  local c1, c2 = v:column(from), v:column(to)
  for line = buf:byte_to_line(s), buf:byte_to_line(e) do
    local a, b = v:pos_at_column(line, c1), v:pos_at_column(line, c2)
    if line ~= here and a >= s and b <= e and v:column(a) == c1 and v:column(b) == c2 then add(a, b) end
  end
end

local function words(test_for)
  return function(v, buf, _, s, e, add)
    local test, point, back = test_for(buf), v:point(), S.backward(v)
    local pos = back and e or s
    while true do
      local nxt = T.move(buf, pos, back and -1 or 1, test)
      if nxt == pos or nxt > e or nxt < s then return end
      pos = nxt
      if pos ~= point then add(pos) end
    end
  end
end

FIND.word, FIND.symbol = words(T.is_word), words(T.is_symbol)

function FIND.match(v, buf, _, s, e, add)
  local from, to = v:selection()
  if not from then return end
  -- A selection extended past the word is matched as it is now.
  local query = C.query
  local ms, me = nil, nil
  if query then ms, me = T.find(buf, from, query, 1) end
  if ms ~= from or me ~= to then query = { text = buf:read(from, to - from), plain = true } end
  for _, m in ipairs(T.matches(buf, query, s, e)) do
    if m[2] <= from or m[1] >= to then add(m[1], m[2]) end
  end
end

function FIND.line(v, buf, _, s, e, add)
  local from, to = v:selection()
  if not from then return end
  local l0, l1 = buf:byte_to_line(from), buf:byte_to_line(to)
  local count = l1 - l0 + 1
  local first, last = lines_of(buf, s, e)
  local function group(line) add(math.max(s, T.line_start(buf, line)), math.min(e, T.line_end(buf, line + count - 1))) end
  for line = first, l0 - count, count do group(line) end
  for line = l1 + 1, last - count + 1, count do group(line) end
end

function FIND.join(v, buf, _, s, e, add)
  local first, last = lines_of(buf, s, e)
  for line = first, last do
    local pos = T.indentation(buf, line)
    if pos ~= v:point() and pos >= s and pos <= e then add(pos) end
  end
end

local function characters(till)
  return function(v, buf, st, s, e, add)
    local point, back = v:point(), S.backward(v)
    for _, m in ipairs(T.matches(buf, { text = st.ch, plain = true }, s, e)) do
      local pos = till == back and m[2] or m[1]
      if pos ~= point then add(pos) end
    end
  end
end

FIND.till, FIND.find = characters(true), characters(false)

-- The kinds whose others are cursors; the selection itself then goes too.
local CURSORS = { word = true, symbol = true, find = true, till = true, join = true }

local function finder(st)
  local kind = st.kind
  if kind == "char" then return FIND.columns end
  if kind == "visit" or ((kind == "word" or kind == "symbol") and st.expand) then return FIND.match end
  if kind == "line" then return FIND.line end
  if CURSORS[kind] then return FIND[kind], true end
  return FIND.char, true
end

-- ---- drawing

local function clear()
  if shown_in then
    cub.decor.clear(shown_in, "meow_beacon")
    cub.inline.clear(shown_in, "meow_beacon")
  end
  fakes, shown_in = {}, nil
end

local function draw(v)
  local spans, ends = {}, {}
  local buf = v.buf
  for _, f in ipairs(fakes) do
    if f.e then
      spans[#spans + 1] = { start = f.s, finish = f.e, face = "meow_beacon_selection" }
    end
    local pos = f.e and not f.back and f.e or f.s
    local ch, nxt = T.char_after(buf, pos)
    if ch and ch ~= "\n" then
      spans[#spans + 1] = { start = pos, finish = nxt, face = "meow_beacon_cursor", priority = 1 }
    else -- nothing to paint at the end of a line
      ends[#ends + 1] = { pos = pos, text = " ", face = "meow_beacon_cursor" }
    end
  end
  cub.decor.set(v, "meow_beacon", spans)
  cub.inline.set(v, "meow_beacon", ends)
  shown_in = v
end

-- Enters or leaves BEACON and finds the others again; runs after every command.
function M.update()
  if job or macro.recording() or macro.running() or cub.prompt.active() then return end
  local v, buf, st = S.current()
  local gs, ge = C.grabbed(buf)
  local mark = v:mark() or v:point()
  local inside = gs and S.is(buf, S.NORMAL)
    and v:point() >= gs and v:point() <= ge and mark >= gs and mark <= ge
  if shown_in then clear() end
  if not inside then
    if S.is(buf, S.BEACON) then cub.modes.disable_minor(buf, S.BEACON) end
    return
  end
  cub.modes.enable_minor(buf, S.BEACON)
  S.clear_hints()
  local find, cursors = finder(st)
  local back = S.backward(v)
  find(v, buf, st, gs, ge, function(s, e) fakes[#fakes + 1] = { s = s, e = e, back = back, kind = st.kind } end)
  if cursors then S.cancel(v, st) end
  draw(v)
end

-- ---- editing

local function begin(enter)
  local v, buf = S.current()
  job = { buf = buf, view = v, mark = undo.mark(buf), fakes = {}, enter = enter }
  -- From the last to the first: an edit must not move the place that touches it.
  table.sort(fakes, function(a, b) return a.s > b.s end)
  for i, f in ipairs(fakes) do
    job.fakes[i] = { s = edit.marker(buf, f.s, true), e = f.e and edit.marker(buf, f.e), back = f.back, kind = f.kind }
  end
  clear()
  cub.modes.disable_minor(buf, S.BEACON)
end

-- Goes to the i-th place, in NORMAL.
local function visit(i)
  local f = job.fakes[i]
  local v, _, st = S.current()
  S.switch(job.buf, S.NORMAL)
  S.cancel(v, st)
  if f.e and f.s.pos < f.e.pos then
    local s, e = f.s.pos, f.e.pos
    if f.back then s, e = e, s end
    S.select(f.kind, true, s, e)
  else
    v:set_point(f.s.pos)
  end
end

local function finish()
  local j = job
  job = nil
  for _, f in ipairs(j.fakes) do
    edit.release(f.s)
    if f.e then edit.release(f.e) end
  end
  if j.buf.alive then
    undo.amalgamate(j.buf, j.mark)
    S.switch(j.buf, S.NORMAL)
    if j.main and cub.view.current() == j.view and j.view.buf == j.buf then
      local _, _, st = S.current()
      S.cancel(j.view, st)
      j.view:set_point(j.main.pos)
    end
  end
  if j.main then edit.release(j.main) end
  C.draw_grab()
  M.update()
end

-- Replays events (nil: nothing was typed) at every place.
local function replay(events)
  job.main = edit.marker(job.buf, cub.view.current():point())
  if not events then
    for i = 1, #job.fakes do
      visit(i)
      if job.enter then job.enter() end
    end
    return finish()
  end
  if #job.fakes == 0 then return finish() end
  macro.play(events, {
    count = #job.fakes,
    before = function(i)
      if not job.buf.alive or cub.buffer.current() ~= job.buf then return false end
      visit(i)
      if job.enter then job.enter() end
    end,
    done = finish,
  })
end

local function typing(enter)
  return function()
    begin(enter)
    enter()
    if not macro.start() then finish() end
  end
end

-- Escape in INSERT.
function M.leave_insert()
  local buf = cub.buffer.current()
  if not job or job.buf ~= buf or not job.enter then return S.switch(buf, S.NORMAL) end
  if not macro.recording() then -- cancelled by C-g or an error
    cub.echo.show("Recording was cancelled; the other places are unchanged")
    return finish()
  end
  local events = macro.stop()
  S.switch(buf, S.NORMAL)
  replay(events)
end

-- A command that needs no recording, here and at every other selection.
local function at_all(first, rest)
  return function()
    local v = S.current()
    if not v:selection() then return cub.echo.show("No selection") end
    begin(nil)
    first()
    job.main = edit.marker(job.buf, v:point())
    for i, f in ipairs(job.fakes) do
      if f.e then
        visit(i)
        rest()
      end
    end
    finish()
  end
end

local function record()
  begin(nil)
  if not macro.start() then finish() end
end

local function apply_last()
  local events = macro.last()
  if not events then return cub.echo.show("No kbd macro has been defined") end
  local v = S.current()
  local s, e = v:selection()
  fakes[#fakes + 1] = { s = s or v:point(), e = e, back = S.backward(v), kind = select(3, S.current()).kind }
  begin(nil)
  replay(events)
end

-- F4 in NORMAL: ends a recording that F3 started in BEACON.
function M.end_or_call()
  if job and not job.enter and macro.recording() then return replay(macro.stop()) end
  cub.commands.run("end_or_call_macro")
end

-- A recording that ended some other way (C-g, an error) leaves nothing to replay.
function M.check_job()
  if job and not job.enter and not macro.recording() and not macro.running() and not job.main then finish() end
end

local function nothing() cub.keymap.ding() end

function M.define()
  local list = {
    { "meow_beacon_insert", typing(C.insert), "Insert before every selection" },
    { "meow_beacon_append", typing(C.append), "Insert after every selection" },
    { "meow_beacon_change", typing(C.change), "Change every selection" },
    { "meow_beacon_change_save", typing(C.change_save), "Kill and change every selection" },
    { "meow_beacon_kill", at_all(C.kill, C.delete_selection), "Delete every selection; the main one goes to the kill ring" },
    { "meow_beacon_replace", at_all(C.replace, C.replace), "Replace every selection with the last kill" },
    { "meow_beacon_record", record, "Record keys to replay at every selection; F4 ends it" },
    { "meow_beacon_apply_macro", apply_last, "Replay the last keyboard macro at every selection" },
    { "meow_beacon_nothing", nothing, "Not available in BEACON" },
    { "meow_end_or_call_macro", M.end_or_call, "End a recording, or run the last keyboard macro" },
  }
  for _, c in ipairs(list) do cub.command(c[1], c[2], c[3]) end
end

-- What takes the place of a NORMAL command in BEACON.
M.REMAP = {
  meow_insert = "meow_beacon_insert",
  meow_append = "meow_beacon_append",
  meow_change = "meow_beacon_change",
  meow_change_save = "meow_beacon_change_save",
  meow_kill = "meow_beacon_kill",
  meow_replace = "meow_beacon_replace",
  meow_delete = "meow_beacon_nothing",
  meow_backward_delete = "meow_beacon_nothing",
  meow_save = "meow_beacon_nothing",
  meow_open_above = "meow_beacon_nothing",
  meow_open_below = "meow_beacon_nothing",
  meow_swap_grab = "meow_beacon_nothing",
  meow_sync_grab = "meow_beacon_nothing",
}

return M
