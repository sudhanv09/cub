-- inline: named groups of text a view shows but the buffer does not have (type hints,
-- messages), pushed to core per view.
--
-- A target is a buffer (the group follows edits of that buffer and shows in every view of
-- it) or a view (a table with .buf and .id; shown only in that view, not moved by edits:
-- its owner refreshes it), as with the namespaces of decor.
--
-- API
--   inline.set(target, ns, items)          replaces group ns (a string)
--     items: array of { pos, text, face = name | id, kind = "at" | "end" }
--            "at" (the default) draws text before the character at byte pos and counts for
--            the line's width; the cursor at pos is after it, moving by character skips
--            over it and a click on it puts point at pos. "end" draws text after the last
--            character of pos's line, behind a gap, cut at the window edge. face defaults
--            to "shadow". Line breaks and control characters show as a space.
--            { pos, finish, kind = "hide" } hides the bytes [pos, finish) of one line; an
--            "at" item inside shows in their place. Only for views: its owner sets the
--            group again after every edit.
--            { pos, image, kind = "image" } shows a picture (a handle of the module
--            pictures) below pos's line. Only for views, too.
--            { pos, finish, cells, kind = "hang" } indents the rows of the wrapped line
--            [pos, finish] after its first one by that many cells. Only for views, too.
--   inline.set_sorted(view, ns, items)     the same for a view, without copying or checking:
--     items sorted by pos, as inline.set would store them: face an id, "at" and "end" with
--     .width, texts and hidden ranges not empty. For groups that are set on every keystroke
--   inline.clear(target, ns)               removes the group
--   inline.namespaces(target) -> names     in creation order
--   inline.items(target, ns) -> array      copies { pos, text, face, kind, finish } sorted by pos
--   inline.forget(target)                  drops every group of a buffer or view; runs on the
--                                          buffer_killed and buffer_loaded hooks, view:destroy
--                                          calls it
--   inline.push(view) -> changed           pushes the items on the lines around the visible
--                                          ones to core; true when the view's items changed
--   inline.generation(view) -> bgen, vgen  change with every change of the buffer's, the
--                                          view's groups
--   inline.line_items(view, ls, le)        the "at" items of the line [ls, le] as
--                                          { pos, width (display cells) } and its "hide" items
--                                          as { pos, finish }, or nil
--
-- Positions follow edits with the character they are before: an insert at pos moves the
-- item with that character, deleting the character removes the item (undoing the deletion
-- does not bring it back).
--
-- Items of equal pos show in the order of their groups (the buffer's, then the view's),
-- within a group in the order set. Column and byte positions elsewhere ignore items.
local core = require "core"
local ffi = core.ffi
local hooks = require "hooks"
local faces = require "faces"

local M = {}

-- target -> { gen, names = { ns... }, by_name = { ns -> items sorted by pos } }
-- item: { pos, text, face, kind, width (display cells), seq }
local states = setmetatable({}, { __mode = "k" })
-- view -> { buf_id, lo, hi, bgen, vgen, n } of the last push
local pushed = setmetatable({}, { __mode = "k" })

local last_gen = 0
local function bump()
  last_gen = last_gen + 1
  return last_gen
end

local KINDS = {
  at = core.ui.INLINE_AT, ["end"] = core.ui.INLINE_END,
  hide = core.ui.INLINE_HIDE, image = core.ui.INLINE_IMAGE, hang = core.ui.INLINE_HANG,
}

-- The text as core shows it, for its width.
local function shown(text)
  return (text:gsub("\r\n", " "):gsub("%c", " "):gsub("\194[\128-\159]", " "):gsub("\226\128[\168\169]", " "))
end

local function face_id(face)
  if type(face) == "string" then
    local id = faces.id(face)
    if id == nil then error("inline: unknown face " .. face, 3) end
    return id
  end
  if type(face) ~= "number" or face % 1 ~= 0 or face < 1 or face >= core.ui.MAX_FACES then
    error("inline: face id out of range: " .. tostring(face), 3)
  end
  return face
end

local function by_pos(a, b)
  if a.pos ~= b.pos then return a.pos < b.pos end
  return a.seq < b.seq
end

-- Index of the first item of the sorted list at or after pos.
local function first_from(items, pos)
  local lo, hi = 1, #items + 1
  while lo < hi do
    local mid = math.floor((lo + hi) / 2)
    if items[mid].pos < pos then lo = mid + 1 else hi = mid end
  end
  return lo
end

function M.set(target, ns, items)
  if type(ns) ~= "string" then error("inline: namespace must be a string", 2) end
  if type(items) ~= "table" then error("inline: items must be an array", 2) end
  local len = (target.buf or target):len()
  local list = {}
  for i = 1, #items do
    local src = items[i]
    local pos, text, kind = src.pos, src.text, src.kind or "at"
    if type(pos) ~= "number" or pos % 1 ~= 0 or pos < 0 or pos > len then
      error("inline: item position out of range: " .. tostring(pos), 2)
    end
    if KINDS[kind] == nil then error("inline: unknown kind " .. tostring(kind), 2) end
    if kind == "image" then
      if not target.buf then error("inline: only a view can show a picture", 2) end
      if type(src.image) ~= "number" then error("inline: image must be a handle", 2) end
      list[#list + 1] = { pos = pos, image = src.image, kind = kind, seq = i }
    elseif kind == "hang" then
      local finish, cells = src.finish, src.cells
      if not target.buf then error("inline: only a view can indent rows", 2) end
      if type(finish) ~= "number" or finish % 1 ~= 0 or finish < pos or finish > len then
        error("inline: line out of range: " .. tostring(finish), 2)
      end
      if type(cells) ~= "number" or cells % 1 ~= 0 or cells < 0 then error("inline: cells must be a count", 2) end
      list[#list + 1] = { pos = pos, finish = finish, cells = cells, kind = kind, seq = i }
    elseif kind == "hide" then
      local finish = src.finish
      if not target.buf then error("inline: only a view can hide text", 2) end
      if type(finish) ~= "number" or finish % 1 ~= 0 or finish < pos or finish > len then
        error("inline: hidden text out of range: " .. tostring(finish), 2)
      end
      if finish > pos then list[#list + 1] = { pos = pos, finish = finish, kind = kind, seq = i } end
    else
      if type(text) ~= "string" then error("inline: item text must be a string", 2) end
      local face = face_id(src.face or "shadow")
      if text ~= "" then
        list[#list + 1] = { pos = pos, text = text, face = face, kind = kind, width = core.text.width(shown(text)), seq = i }
      end
    end
  end
  table.sort(list, by_pos)
  M.set_sorted(target, ns, list)
end

function M.set_sorted(target, ns, list)
  local st = states[target]
  if st == nil then
    st = { names = {}, by_name = {} }
    states[target] = st
  end
  if st.by_name[ns] == nil then st.names[#st.names + 1] = ns end
  st.by_name[ns] = list
  st.gen = bump()
end

function M.clear(target, ns)
  local st = states[target]
  if st == nil or st.by_name[ns] == nil then return end
  st.by_name[ns] = nil
  for i = 1, #st.names do
    if st.names[i] == ns then table.remove(st.names, i); break end
  end
  if #st.names == 0 then states[target] = nil else st.gen = bump() end
end

function M.namespaces(target)
  local st = states[target]
  local out = {}
  if st then for i = 1, #st.names do out[i] = st.names[i] end end
  return out
end

function M.items(target, ns)
  local st = states[target]
  local list = st and st.by_name[ns]
  local out = {}
  if list == nil then return out end
  for i = 1, #list do
    local s = list[i]
    out[i] = { pos = s.pos, text = s.text, face = s.face, kind = s.kind, finish = s.finish, image = s.image, cells = s.cells }
  end
  return out
end

function M.forget(target)
  states[target] = nil
end

hooks.add("buffer_killed", M.forget)
hooks.add("buffer_loaded", M.forget)
-- Core drops a view's items when it is given another buffer: push them again.
hooks.add("view_buffer_changed", function(view)
  local last = pushed[view]
  if last then last.buf_id = nil end
end)

function M.generation(view)
  local bst, vst = states[view.buf], states[view]
  return bst and bst.gen or 0, vst and vst.gen or 0
end

---------------------------------------------------------------------------
-- Edits
---------------------------------------------------------------------------

hooks.add("after_change", function(buf, start, new_finish, old_len)
  local st = states[buf]
  if st == nil then return end
  local delta = new_finish - start - old_len
  local stop = start + old_len -- [start, stop) was removed
  local changed = false
  for _, list in pairs(st.by_name) do
    local from = first_from(list, start)
    local j = from - 1
    for i = from, #list do
      changed = true
      local s = list[i]
      list[i] = nil
      if s.pos >= stop then
        s.pos = s.pos + delta
        j = j + 1
        list[j] = s
      end
    end
  end
  if changed then st.gen = bump() end
end)

---------------------------------------------------------------------------
-- Pushing
---------------------------------------------------------------------------

-- The items of the view's buffer and view groups with lo <= pos <= hi, in showing order.
local function collect(view, lo, hi)
  local out, rank = {}, nil
  local groups = 0
  local function add(st)
    if st == nil then return end
    for _, name in ipairs(st.names) do
      local list = st.by_name[name]
      local from = first_from(list, lo)
      if list[from] and list[from].pos <= hi then
        groups = groups + 1
        if groups == 2 then
          rank = {}
          for i = 1, #out do rank[out[i]] = i end
        end
        for i = from, #list do
          local s = list[i]
          if s.pos > hi then break end
          out[#out + 1] = s
          if rank then rank[s] = #out end
        end
      end
    end
  end
  add(states[view.buf])
  add(states[view])
  -- One group is in order already.
  if rank then
    table.sort(out, function(a, b)
      if a.pos ~= b.pos then return a.pos < b.pos end
      return rank[a] < rank[b]
    end)
  end
  return out
end

function M.push(view)
  local buf = view.buf
  local bst, vst = states[buf], states[view]
  local last = pushed[view]
  if bst == nil and vst == nil then
    if last == nil then return false end
    pushed[view] = nil
    if last.n == 0 then return false end
    core.ui.set_inline(view.id, nil, 0)
    return true
  end

  -- The visible lines and a page on each side.
  local vr = core.ui.visible_range(view.id)
  local page = view:visible_lines()
  local lo = buf:line_bounds(math.max(0, vr.first_line - page))
  local _, hi = buf:line_bounds(math.min(buf:line_count() - 1, vr.last_line + page))
  local bgen, vgen = M.generation(view)
  if last and last.buf_id == buf.id and last.lo == lo and last.hi == hi and last.bgen == bgen and last.vgen == vgen then
    return false
  end

  -- A view group's positions do not follow edits: those past the end wait for its owner.
  local len = buf:len()
  local items = collect(view, lo, math.min(hi, len))
  local n = #items
  local arr = n > 0 and ffi.new("CubInline[?]", n) or nil
  for i = 1, n do
    local s, c = items[i], arr[i - 1]
    if s.kind == "hide" then
      c.pos, c.len, c.kind = s.pos, math.min(s.finish, len) - s.pos, KINDS.hide
    elseif s.kind == "image" then
      c.pos, c.face, c.kind = s.pos, s.image, KINDS.image
    elseif s.kind == "hang" then
      c.pos, c.len, c.face, c.kind = s.pos, math.min(s.finish, len) - s.pos, s.cells, KINDS.hang
    else
      c.pos, c.text, c.len, c.face, c.kind = s.pos, s.text, #s.text, s.face, KINDS[s.kind]
    end
  end
  local had = last and last.n or 0
  if n > 0 or had > 0 then core.ui.set_inline(view.id, arr, n) end
  pushed[view] = { buf_id = buf.id, lo = lo, hi = hi, bgen = bgen, vgen = vgen, n = n }
  return n > 0 or had > 0
end

---------------------------------------------------------------------------
-- Columns
---------------------------------------------------------------------------

function M.has_any(view)
  return states[view.buf] ~= nil or states[view] ~= nil
end

-- The "at" and "hide" items of the line [ls, le] in showing order, or nil when it has none.
function M.line_items(view, ls, le)
  if states[view.buf] == nil and states[view] == nil then return nil end
  local out = {}
  for _, s in ipairs(collect(view, ls, le)) do
    if s.kind == "at" or s.kind == "hide" then out[#out + 1] = s end
  end
  return out[1] and out or nil
end

return M
