-- cmd.merge: the conflicts a merge leaves in a file, between <<<<<<< and >>>>>>> lines.
--
-- merge_mode (minor mode) colours the sides. It turns on by itself when a file with such
-- markers is opened or reread.
--
-- Commands (keys in merge_mode)
--   merge_mode               toggle
--   merge_next_conflict      C-c ^ n   to the next conflict (N: the Nth)
--   merge_previous_conflict  C-c ^ p   to the previous one
--   merge_keep_ours          C-c ^ m   replace the conflict at point by the first side,
--   merge_keep_theirs        C-c ^ o   by the second,
--   merge_keep_both          C-c ^ a   by both, first then second,
--   merge_keep_base          C-c ^ b   or by the common ancestor (||||||| markers)
--
-- jj's own markers (%%%%%%% and +++++++) are found and coloured, not resolved: a side is a
-- diff or one of several. Nested and unfinished conflicts are left alone.
-- Faces: merge_marker, merge_ours, merge_base, merge_theirs.
local buffer = require "buffer"
local commands = require "commands"
local echo = require "echo"
local edit = require "edit"
local faces = require "faces"
local hooks = require "hooks"
local keymap = require "keymap"
local modes = require "modes"
local view = require "view"
local view_spans = require "view_spans"

faces.define("merge_marker", { bg = 0x4a4a55, bold = true }, "Conflict marker lines.")
faces.define("merge_ours", { bg = 0x1f3f2a }, "The first side of a conflict.")
faces.define("merge_base", { bg = 0x3d3520 }, "The common ancestor in a conflict.")
faces.define("merge_theirs", { bg = 0x1f2f4a }, "The second side of a conflict.")

local MODE = "merge_mode"

-- The marker lines of the buffer in order: { kind = character, size, s, e = after the line }.
local function markers(buf)
  local out, len = {}, buf:len()
  for kind in ("<|=>%+-\\"):gmatch(".") do
    local needle, from = kind:rep(7), 0
    while from < len do
      local at = buf:find(needle, from)
      if not at then break end
      local line = buf:byte_to_line(at)
      local s, finish = buf:line_bounds(line)
      from = finish + 1
      if at == s then
        local text = buf:read(s, math.min(finish - s, 200))
        local run = #text:match("^%" .. kind .. "+")
        local after = text:sub(run + 1, run + 1)
        if after == "" or after == " " or after == "\r" then
          out[#out + 1] = { kind = kind, size = run, s = s, e = math.min(from, len) }
        end
      end
    end
  end
  table.sort(out, function(a, b) return a.s < b.s end)
  return out
end

-- The conflicts, in order: { s, e, open, base, sep, close = their marker lines, marks = all
-- of them, jj, bad = why it cannot be resolved }.
local function parse(buf)
  local out = {}
  if not buf:find("<<<<<<<", 0) then return out end
  local c, depth
  for _, m in ipairs(markers(buf)) do
    if not c then
      if m.kind == "<" then c, depth = { s = m.s, open = m, marks = { m } }, 0 end
    elseif #c.marks == 1 and m.s == c.open.e and m.size == c.open.size and m.kind:find("[%%+-]") then
      -- jj's own markers start right below the first line; ======= is then plain text.
      c.jj = true
      c.marks[2] = m
    elseif m.size == c.open.size then
      local kind = m.kind
      c.marks[#c.marks + 1] = m
      if kind == "<" then
        depth, c.bad = depth + 1, "Nested conflict markers"
      elseif kind == ">" and depth > 0 then
        depth = depth - 1
      elseif kind == ">" then
        c.close, c.e = m, m.e
        if not (c.sep or c.jj) then c.bad = c.bad or "Broken conflict: no ======= line" end
        out[#out + 1] = c
        c = nil
      elseif depth > 0 then
        -- inside the inner conflict
      elseif c.jj then
        -- which side a line belongs to does not matter: these are not resolved here
      elseif kind == "=" then
        if c.sep then c.bad = c.bad or "Broken conflict: two ======= lines" end
        c.sep = m
      elseif kind == "|" then
        if c.base or c.sep then c.bad = c.bad or "Broken conflict: ||||||| line out of place" end
        c.base = c.base or m
      end
    end
  end
  if c then
    c.e, c.bad = buf:len(), "Broken conflict: no >>>>>>> line"
    out[#out + 1] = c
  end
  return out
end

local cache = setmetatable({}, { __mode = "k" }) -- buf -> { gen, list }

local function conflicts(buf)
  local st = cache[buf]
  if not st or st.gen ~= buf.gen then
    st = { gen = buf.gen, list = parse(buf) }
    cache[buf] = st
  end
  return st.list
end

local JJ_FACE = { ["%"] = "merge_ours", ["+"] = "merge_theirs", ["-"] = "merge_base" }

local layer = view_spans.layer("merge", function(buf, _, first, last, add)
  local lo, hi = buf:line_to_byte(first), select(2, buf:line_bounds(last))
  local function span(s, e, face)
    s, e = math.max(s, lo), math.min(e, hi)
    if e > s then add(s, e, face) end
  end
  for _, c in ipairs(conflicts(buf)) do
    if c.e > lo and c.s < hi then
      for i, m in ipairs(c.marks) do
        span(m.s, m.e, "merge_marker")
        local next = c.marks[i + 1]
        if next and not c.bad then
          local face
          if c.jj then
            face = JJ_FACE[m.kind] or (m.kind == "\\" and JJ_FACE[c.marks[i - 1].kind])
          else
            face = m.kind == "<" and "merge_ours" or m.kind == "|" and "merge_base"
              or m.kind == "=" and "merge_theirs"
          end
          if face then span(m.e, next.s, face) end
        end
      end
    end
  end
end)

---------------------------------------------------------------------------
-- Commands
---------------------------------------------------------------------------

local function move(n)
  local buf, v = buffer.current(), view.current()
  local list, pos = conflicts(buf), v:point()
  local lo, hi = buf:bounds()
  local dir = n < 0 and -1 or 1
  local left, target = math.abs(n), nil
  for i = dir > 0 and 1 or #list, dir > 0 and #list or 1, dir do
    local c = list[i]
    if left > 0 and c.s >= lo and c.s <= hi and (c.s - pos) * dir > 0 then
      target, left = c.s, left - 1
    end
  end
  if not target or left > 0 then
    return echo.show(dir > 0 and "No next conflict" or "No previous conflict")
  end
  v:set_point(target)
  v:ensure_visible()
end

commands.define("merge_next_conflict", function() move(commands.numeric_prefix(1)) end,
  "Move to the next merge conflict")
commands.define("merge_previous_conflict", function() move(-commands.numeric_prefix(1)) end,
  "Move to the previous merge conflict")

-- Replaces the conflict at point by the text of `sides`, in one undo step.
local function keep(sides)
  local buf, v = buffer.current(), view.current()
  local pos, len = v:point(), buf:len()
  local c
  for _, each in ipairs(conflicts(buf)) do
    if pos >= each.s and (pos < each.e or pos == len and each.e == len) then c = each end
  end
  if not c then return echo.show("No conflict at point") end
  local line = buf:byte_to_line(c.s) + 1
  if c.bad then return echo.error(c.bad .. " (line " .. line .. "): nothing changed") end
  if c.jj then
    return echo.error("jj conflict markers: which text a side is is not clear; "
      .. "edit it by hand or use jj resolve")
  end
  local parts = {}
  for _, side in ipairs(sides) do
    local from, to
    if side == "ours" then from, to = c.open, c.base or c.sep
    elseif side == "theirs" then from, to = c.sep, c.close
    else from, to = c.base, c.sep end
    if not from then return echo.show("This conflict has no ||||||| base part") end
    parts[#parts + 1] = buf:read(from.e, to.s - from.e)
  end
  edit.replace(buf, c.s, c.e, table.concat(parts))
  v:set_point(c.s)
  local left = #conflicts(buf)
  echo.show(left == 0 and "No conflicts left" or left .. " left")
end

for _, k in ipairs {
  { "ours", { "ours" }, "the first side" },
  { "theirs", { "theirs" }, "the second side" },
  { "both", { "ours", "theirs" }, "both sides" },
  { "base", { "base" }, "the common ancestor" },
} do
  commands.define("merge_keep_" .. k[1], function() keep(k[2]) end,
    "Replace the conflict at point by " .. k[3])
end

local map = keymap.new()
keymap.bind(map, "C-c ^ n", "merge_next_conflict")
keymap.bind(map, "C-c ^ p", "merge_previous_conflict")
keymap.bind(map, "C-c ^ m", "merge_keep_ours")
keymap.bind(map, "C-c ^ o", "merge_keep_theirs")
keymap.bind(map, "C-c ^ a", "merge_keep_both")
keymap.bind(map, "C-c ^ b", "merge_keep_base")

modes.define_minor(MODE, {
  lighter = "Merge",
  keymap = map,
  doc = "Merge conflicts: C-c ^ n/p next/previous, m ours, o theirs, a both, b base.",
  on_enable = function(buf) layer:set(buf, true) end,
  on_disable = function(buf) layer:remove(buf) end,
})

commands.define(MODE, function()
  local on = modes.toggle_minor(buffer.current(), MODE)
  echo.show(MODE .. (on and " enabled" or " disabled"))
end, "Toggle colours and keys for merge conflicts")

local function detect(buf)
  if buf.binary then return end
  for _, c in ipairs(conflicts(buf)) do
    if c.close then
      modes.enable_minor(buf, MODE)
      layer:set(buf, true)
      return
    end
  end
end

hooks.add("buffer_opened", detect)
hooks.add("buffer_loaded", function(buf)
  cache[buf] = nil
  detect(buf)
end)
