-- Command-model fuzz: random keys and typing are driven through the real keymap and
-- compared after every action with a small pure-Lua reference model (text, point,
-- selection) of the 0.2 editing semantics, including undo/redo and the clipboard.
-- Where the model's undo point rule (undo puts point at the step's earliest entry, see
-- apply_undo) is the 0.2 rule, it differs from 0.1; everything else mirrors 0.1.
local H = dofile("test/lua/helpers.lua")
require("bindings").apply("cua")
-- `c3c test` runs with a tracking allocator that aborts when JIT-compiled code is on the stack.
jit.off()
local core = require "core"

local ACTIONS = 2000
math.randomseed(20240607)

-- Model: text is an array of characters (strings); point/mark are character offsets.
local M = { t = {}, point = 0, mark = 0, active = false, goal = nil, clip = {},
            done = {}, redo = {}, run = nil, cur = {} }
local PAGE = H.view():visible_lines()
H.ok(PAGE >= 1, "visible lines")

local function chars_of(s)
  local out = {}
  for ch in s:gmatch("[%z\1-\127\194-\244][\128-\191]*") do out[#out + 1] = ch end
  return out
end

local function ins(pos, chars)
  for i, ch in ipairs(chars) do table.insert(M.t, pos + i, ch) end
  M.cur[#M.cur + 1] = { kind = "insert", pos = pos, text = chars }
end

local function del(s, e)
  if s == e then return end
  local removed = {}
  for i = s + 1, e do removed[#removed + 1] = M.t[i] end
  for _ = s + 1, e do table.remove(M.t, s + 1) end
  M.cur[#M.cur + 1] = { kind = "delete", pos = s, text = removed }
end

local function sel_range()
  if not M.active or M.mark == M.point then return nil end
  return math.min(M.mark, M.point), math.max(M.mark, M.point)
end

-- point set without extend: deactivates the mark and clears the goal column.
local function put(pos)
  M.point, M.active, M.goal = pos, false, nil
end

-- Motion: with shift the mark is activated at the old point.
local function move(pos, shift, keep_goal)
  if shift then
    if not M.active then M.mark, M.active = M.point, true end
  else
    M.active = false
  end
  M.point = pos
  if not keep_goal then M.goal = nil end
end

local function line_start(p)
  while p > 0 and M.t[p] ~= "\n" do p = p - 1 end
  return p
end

local function line_end(p)
  while p < #M.t and M.t[p + 1] ~= "\n" do p = p + 1 end
  return p
end

-- Display columns of the model's characters: the emoji in TYPED is two cells,
-- everything else one.
local function cell_width(ch)
  return ch == "😀" and 2 or 1
end

local function line_col(s, p)
  local col = 0
  for i = s + 1, p do col = col + cell_width(M.t[i]) end
  return col
end

local function line_pos(s, e, col)
  local at = 0
  for i = s + 1, e do
    local w = cell_width(M.t[i])
    if at + w > col then return i - 1 end
    at = at + w
    if at >= col then return i end
  end
  return e
end

local function vertical(delta, shift)
  local starts, cur = { 0 }, 0
  for i, ch in ipairs(M.t) do
    if ch == "\n" then starts[#starts + 1] = i end
  end
  for i, s in ipairs(starts) do
    if s <= M.point then cur = i end
  end
  local col = line_col(starts[cur], M.point)
  local goal = M.goal or col
  local target = math.max(1, math.min(cur + delta, #starts))
  local s = starts[target]
  move(line_pos(s, line_end(s), goal), shift, true)
  M.goal = goal
end

local function insert_text(chars)
  local s, e = sel_range()
  local pos
  if s then
    del(s, e)
    pos = s
  else
    pos = M.point
  end
  ins(pos, chars)
  put(pos + #chars)
end

local function delete_selection()
  local s, e = sel_range()
  if not s then return false end
  del(s, e)
  put(s)
  return true
end

local function copy_selection()
  local s, e = sel_range()
  if not s then return false end
  M.clip = {}
  for i = s + 1, e do M.clip[#M.clip + 1] = M.t[i] end
  return true
end

local function class_of(chars)
  return table.concat(chars):find("%S") and "word" or "space"
end

local MERGED = { self_insert = true, delete_backward = true, delete_forward = true }

-- Whether delete entry `cur` starts where `prev` ended for consecutive `name` commands.
local function adjacent(prev, cur, name)
  if prev.kind ~= "delete" or cur.kind ~= "delete" then return false end
  if name == "delete_backward" then return cur.pos + #cur.text == prev.pos end
  return cur.pos == prev.pos
end

-- Records the entries of the command that just ran as undo steps.
local function finish(name, typed)
  local entries = M.cur
  M.cur = {}
  if #entries == 0 then
    if not MERGED[name] then M.run = nil end
    return
  end
  M.redo = {}
  if not MERGED[name] then
    M.done[#M.done + 1] = entries
    M.run = nil
    return
  end
  local class, chars
  if name == "self_insert" then
    class, chars = class_of(typed), #typed
  else
    class, chars = "text", 0
    for _, en in ipairs(entries) do
      chars = chars + #en.text
      if table.concat(en.text):find("\n") then class = "newline" end
    end
  end
  local top = M.done[#M.done]
  local run = M.run
  if run and run.step == top and run.name == name and run.class == class and class ~= "newline"
      and (name == "self_insert" and run.chars < 20
        or name ~= "self_insert" and run.chars + chars <= 20 and adjacent(top[#top], entries[1], name)) then
    for _, en in ipairs(entries) do top[#top + 1] = en end
    run.chars = run.chars + chars
  else
    M.done[#M.done + 1] = entries
    M.run = { step = entries, name = name, chars = chars, class = class }
  end
end

local function apply_undo()
  M.run = nil
  M.active = false
  local step = table.remove(M.done)
  if not step then return end
  for i = #step, 1, -1 do
    local en = step[i]
    if en.kind == "insert" then
      for _ = 1, #en.text do table.remove(M.t, en.pos + 1) end
    else
      for j, ch in ipairs(en.text) do table.insert(M.t, en.pos + j, ch) end
    end
  end
  M.redo[#M.redo + 1] = step
  local first = step[1]
  if first.kind == "insert" then return put(first.pos) end
  local pos = first.pos + #first.text
  for i = 2, #step do
    if step[i].kind ~= "delete" or step[i].pos ~= first.pos then break end
    pos = pos + #step[i].text
  end
  put(pos)
end

local function apply_redo()
  M.run = nil
  M.active = false
  local step = table.remove(M.redo)
  if not step then return end
  for _, en in ipairs(step) do
    if en.kind == "insert" then
      for j, ch in ipairs(en.text) do table.insert(M.t, en.pos + j, ch) end
    else
      for _ = 1, #en.text do table.remove(M.t, en.pos + 1) end
    end
  end
  M.done[#M.done + 1] = step
  local last = step[#step]
  put(last.kind == "insert" and last.pos + #last.text or last.pos)
end

-- Actions: each has the real keys and the model effect.
local TYPED = { "a", "b", "x", " ", "é", "€", "😀", "\u{3b1}" }

local function motion(key, fn)
  return function(shift)
    H.keys((shift and "S-" or "") .. key)
    fn(shift)
    finish(key)
  end
end

local function simple(keys, name, fn)
  return function()
    H.keys(keys)
    fn()
    finish(name)
  end
end

local motions = {
  motion("left", function(s) move(math.max(0, M.point - 1), s) end),
  motion("right", function(s) move(math.min(#M.t, M.point + 1), s) end),
  motion("up", function(s) vertical(-1, s) end),
  motion("down", function(s) vertical(1, s) end),
  motion("home", function(s) move(line_start(M.point), s) end),
  motion("end", function(s) move(line_end(M.point), s) end),
  motion("pageup", function(s) vertical(-PAGE, s) end),
  motion("pagedown", function(s) vertical(PAGE, s) end),
}

local others = {
  { 3, simple("enter", "newline_and_indent", function()
      -- Electric indent: the new line copies the indentation; unless only whitespace
      -- precedes point, whitespace around the break is dropped.
      local s, e = sel_range()
      if s then
        del(s, e)
        put(s)
      end
      local pos = M.point
      local start = line_start(pos)
      local function blank(i) return M.t[i] == " " or M.t[i] == "\t" end
      local chars, text = { "\n" }, false
      for i = start + 1, pos do
        if not blank(i) then
          text = true
        elseif not text then
          chars[#chars + 1] = M.t[i]
        end
      end
      if text then
        local from, to = pos, pos
        while blank(from) do from = from - 1 end
        while blank(to + 1) do to = to + 1 end
        del(from, to)
        put(from)
      end
      insert_text(chars)
    end) },
  { 10, simple("backspace", "delete_backward", function()
      if delete_selection() then return end
      local p = M.point
      del(math.max(0, p - 1), p)
      put(math.max(0, p - 1))
    end) },
  { 7, simple("delete", "delete_forward", function()
      if delete_selection() then return end
      local p = M.point
      del(p, math.min(#M.t, p + 1))
      put(p)
    end) },
  { 2, simple("C-a", "select_all", function() put(#M.t); M.mark, M.active = 0, true end) },
  { 3, simple("C-c", "copy", function() copy_selection() end) },
  { 4, simple("C-x", "cut", function()
      if copy_selection() then delete_selection() end
    end) },
  { 4, simple("C-v", "paste", function()
      if #M.clip > 0 then insert_text(M.clip) end
    end) },
  { 2, simple("C-g", "keyboard_quit", function() M.active = false end) },
  { 5, function()
      -- The model knows linear undo only, so a region is cancelled first.
      if sel_range() then
        H.keys("C-g")
        M.active = false
        finish("keyboard_quit")
      end
      H.keys("C-z")
      apply_undo()
      finish("undo")
    end },
  { 3, simple("C-S-z", "redo", apply_redo) },
}

local function pick()
  local r = math.random(100)
  if r <= 28 then
    local ch = TYPED[math.random(#TYPED)]
    return function()
      H.type(ch)
      insert_text({ ch })
      finish("self_insert", { ch })
    end
  elseif r <= 62 then
    local m = motions[math.random(#motions)]
    local shift = math.random(2) == 1
    return function() m(shift) end
  end
  local total = 0
  for _, o in ipairs(others) do total = total + o[1] end
  local x = math.random(total)
  for _, o in ipairs(others) do
    x = x - o[1]
    if x <= 0 then return o[2] end
  end
end

local function byte_offset(chars_before)
  local n = 0
  for i = 1, chars_before do n = n + #M.t[i] end
  return n
end

local function check(step)
  local text = table.concat(M.t)
  local ctx = " (action " .. step .. ")"
  H.ok(H.text() == text, "text" .. ctx .. ": got " .. string.format("%q", H.text()) .. " want " .. string.format("%q", text))
  H.eq(H.point(), byte_offset(M.point), "point" .. ctx)
  local s, e = sel_range()
  local gs, ge = H.selection()
  if s then
    H.eq(gs, byte_offset(s), "selection start" .. ctx)
    H.eq(ge, byte_offset(e), "selection end" .. ctx)
  else
    H.eq(gs, nil, "no selection" .. ctx)
  end
end

local initial = "ab\ncd é\n\n€x😀 y\n"
H.set_text(initial, 0)
core.sys.clip_set("")
M.t = chars_of(initial)

for step = 1, ACTIONS do
  if #M.t > 300 then
    -- keep the document small: start over (the clipboard survives)
    M.t, M.point, M.mark, M.active, M.goal, M.run, M.cur = {}, 0, 0, false, nil, nil, {}
    M.done, M.redo = {}, {}
    H.set_text("", 0)
  end
  pick()()
  check(step)
end
