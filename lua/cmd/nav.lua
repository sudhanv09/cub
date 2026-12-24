-- cmd.nav: navigation and the mark ring (D9).
--
-- Commands
--   goto_line           M-g        prompt "goto line: "; 1-based, clamped; bad input echoes an error
--   matching_bracket    C-]        jumps between ()[]{} pairs (point on or just after a bracket);
--                                  echo "No matching bracket" when none
--   forward_paragraph   C-down / C-S-down   to the next blank line (or buffer end)
--   backward_paragraph  C-up / C-S-up       to the previous blank line (or buffer start)
--   jump_back           M-,        returns through the mark rings (basic.go_back); echo "Mark
--                                  ring empty" when there is nowhere to return to
--   goto_last_change    C-x C-/ / M-g ;   to where the last edit was; repeated, to the one
--                                      before (prefix N places; negative the other way). Edits
--                                      on one line or a few characters apart are one place.
--                                      The first press sets the mark where it left.
--   goto_last_change_reverse  C-x C-? / M-g :   back toward the newest
--   jump_forward        C-M-,      after M-, left a followed reference: returns where it left
--   recenter            C-l        scrolls so point's line is in the middle of the view
-- A jump is any of buffer_start, buffer_end, search, goto_line, matching_bracket that moved
-- point (detected with pre/post_command hooks); unless the region is active it sets the mark
-- where it left (basic.push_mark). A blank line is empty or whitespace-only.
-- M.bind(map)
local core = require "core"
local keymap = require "keymap"
local commands = require "commands"
local prompt = require "prompt"
local buffer = require "buffer"
local view = require "view"
local hooks = require "hooks"
local echo = require "echo"
local basic = require "cmd.basic"
local undo = require "undo"

local M = {}

local JUMPS = {
  buffer_start = true, buffer_end = true, search = true,
  isearch_forward = true, isearch_backward = true,
  goto_line = true, matching_bracket = true,
}

hooks.add("pre_command", function(name)
  if not JUMPS[name] then return end
  local buf, v = buffer.current(), view.current()
  local data = commands.frame().data
  data.nav_from, data.nav_buf = v:point(), buf
  -- The mark as it was: a jump may overwrite it (isearch does) before it is saved.
  data.nav_mark = (buf._mark_ever_set or v.mark_active) and v:raw_mark() or nil
end)

hooks.add("post_command", function(name)
  if not JUMPS[name] then return end
  local data = commands.frame().data
  local v = view.current()
  if buffer.current() ~= data.nav_buf or v:point() == data.nav_from or v.mark_active then return end
  basic.push_mark(data.nav_from, data.nav_mark)
end)

local function move(pos)
  view.current():set_point(pos, { extend = keymap.shift_held() })
end

-- Where the typed line number leads: the position kept inside the narrowed part, and the
-- start of the line itself. nil when text is not a number.
local function line_target(buf, text)
  local n = text:match("^%s*([+-]?%d+)%s*$")
  if not n then return nil end
  local first_line, last_line = buf:line_range()
  local lo, hi = buf:bounds()
  local line = math.max(1, math.min(tonumber(n), last_line - first_line + 1))
  local raw = buf:line_to_byte(first_line + line - 1)
  return math.max(lo, math.min(raw, hi)), raw
end

commands.define("goto_line", function()
  local buf = view.current().buf
  local p = require("preview").start()
  local text = prompt.read("goto line", {
    on_select = function(input)
      local pos = line_target(buf, input)
      if not pos then
        p.reset()
        return
      end
      local start, finish = buf:line_bounds(buf:byte_to_line(pos))
      p.show(buf, pos, { { start = start, finish = finish, face = "completions_highlight" } })
    end,
    on_done = p.finish,
  })
  if text == nil or text == "" then return end
  local pos, raw = line_target(buf, text)
  if not pos then
    echo.error("Not a line number")
    return
  end
  local lo, hi = buf:bounds()
  view.current():set_point(pos)
  p.settle()
  local nmod = package.loaded.narrow
  if nmod and nmod.active and nmod.active(buf) and (raw < lo or raw > hi) then
    echo.show("Position is outside the narrowed part")
  end
end, "Go to a line number")

local PAIRS = { ["("] = ")", ["["] = "]", ["{"] = "}" }
local CLOSERS = { [")"] = "(", ["]"] = "[", ["}"] = "{" }

local CHUNK = 65536

-- Scans from byte `from` (the bracket) in direction `dir` for the bracket that balances it;
-- returns its byte offset or nil. Reads the buffer in chunks.
local function scan_bracket(buf, from, open, close, dir)
  local len = buf:len()
  local ob, cb = open:byte(), close:byte()
  local depth = 0
  local pos = from
  while pos >= 0 and pos < len do
    local start, n
    if dir == 1 then
      start, n = pos, math.min(CHUNK, len - pos)
    else
      n = math.min(CHUNK, pos + 1)
      start = pos + 1 - n
    end
    local chunk = buf:read(start, n)
    local i, last, step = 1, n, 1
    if dir == -1 then i, last, step = n, 1, -1 end
    while true do
      local c = chunk:byte(i)
      if c == ob then
        depth = depth + dir
      elseif c == cb then
        depth = depth - dir
      end
      if depth == 0 then return start + i - 1 end
      if i == last then break end
      i = i + step
    end
    pos = dir == 1 and start + n or start - 1
  end
end
M.scan_bracket = scan_bracket

commands.define("matching_bracket", function()
  local buf, v = buffer.current(), view.current()
  local pos = v:point()
  local at = buf:read(pos, 1)
  local prev = pos > 0 and buf:read(pos - 1, 1) or ""
  local from, open, close, dir
  if PAIRS[at] then
    from, open, close, dir = pos, at, PAIRS[at], 1
  elseif CLOSERS[at] then
    from, open, close, dir = pos, CLOSERS[at], at, -1
  elseif CLOSERS[prev] then
    from, open, close, dir = pos - 1, CLOSERS[prev], prev, -1
  elseif PAIRS[prev] then
    from, open, close, dir = pos - 1, prev, PAIRS[prev], 1
  else
    echo.show("No matching bracket")
    return
  end
  local found = scan_bracket(buf, from, open, close, dir)
  if found then
    v:set_point(found)
    local nmod = package.loaded.narrow
    if nmod and nmod.active and nmod.active(buf) then
      local lo, hi = buf:bounds()
      if found < lo or found > hi then
        echo.show("Position is outside the narrowed part")
      end
    end
  else
    echo.show("No matching bracket")
  end
end, "Jump to the matching bracket")

local function blank(buf, line)
  local s, e = buf:line_bounds(line)
  return not buf:read(s, e - s):find("%S")
end

commands.define("forward_paragraph", function()
  local buf, v = buffer.current(), view.current()
  local _, last = buf:line_range()
  local _, hi = buf:bounds()
  local line = buf:byte_to_line(v:point())
  while line <= last and blank(buf, line) do line = line + 1 end
  while line <= last and not blank(buf, line) do line = line + 1 end
  move(line > last and hi or math.min(buf:line_to_byte(line), hi))
end, "Move to the next blank line")

commands.define("backward_paragraph", function()
  local buf, v = buffer.current(), view.current()
  local first = buf:line_range()
  local lo = buf:bounds()
  local pos = v:point()
  local line = buf:byte_to_line(pos)
  -- Inside the text of a paragraph its own line is scanned too; at a line start or on a
  -- blank line the scan begins on the line above.
  if pos == buf:line_to_byte(line) or blank(buf, line) then line = line - 1 end
  while line >= first and blank(buf, line) do line = line - 1 end
  while line >= first and not blank(buf, line) do line = line - 1 end
  move(line < first and lo or math.max(buf:line_to_byte(line), lo))
end, "Move to the previous blank line")

commands.define("jump_back", function()
  -- Places left by following a reference (lua/xref.lua) come first.
  if not require("xref").back() and not basic.go_back() then echo.show("Mark ring empty") end
end, "Return to the position before the last jump")

commands.define("jump_forward", function()
  if not require("xref").forward() then echo.show("Nowhere to go forward to") end
end, "Return to where jump_back left a followed reference")

local recenter_state = 0
local recenter_view = nil
local recenter_point = nil

-- The places come from the undo history, so nothing is recorded while typing.
local NEAR = 8 -- bytes: edits this close are one place
local RECORDS = 4000 -- how far back the history is looked through

-- The first `count` distinct places, newest first; fewer when the history has no more.
local function changed_places(buf, count)
  local lo, hi = buf:bounds()
  local places = {}
  local next_change = undo.changes(buf, RECORDS)
  while #places < count do
    local pos = next_change()
    if not pos then break end
    pos = math.min(pos, buf:len())
    if pos >= lo and pos <= hi then
      local line, known = buf:byte_to_line(pos), false
      for _, p in ipairs(places) do
        if math.abs(p.pos - pos) <= NEAR or p.line == line then
          known = true
          break
        end
      end
      if not known then places[#places + 1] = { pos = buf:cluster_start(pos), line = line } end
    end
  end
  return places
end

local CHANGE_COMMANDS = { goto_last_change = true, goto_last_change_reverse = true }

local function goto_change(by)
  local buf, v = buffer.current(), view.current()
  -- Where the previous press went, while the text is the same.
  local walk = CHANGE_COMMANDS[commands.last] and buf._change_walk
  if walk and walk.gen ~= buf.gen then walk = nil end
  local from = walk and walk.at or 0
  local at = math.max(1, from + by)
  local places = changed_places(buf, at)
  if #places == 0 then
    echo.show("No changes in this buffer")
    return
  end
  if from + by < 1 and from <= 1 then
    echo.show("At the newest change")
    return
  end
  if at > #places then
    if from == #places then
      echo.show("At the oldest change")
      return
    end
    at = #places
  end
  local point = v:point()
  buf._change_walk = { at = at, gen = buf.gen }
  move(places[at].pos)
  if not walk and not v.mark_active and v:point() ~= point then basic.push_mark(point) end
  echo.show("Change " .. at)
end

commands.define("goto_last_change", function()
  local n = commands.numeric_prefix(1)
  if n ~= 0 then goto_change(n) end
end, "Move to where the last edit was; repeated, to the edits before it")

commands.define("goto_last_change_reverse", function()
  local n = commands.numeric_prefix(1)
  if n ~= 0 then goto_change(-n) end
end, "Move back toward the newest edit after goto_last_change")

commands.define("recenter", function()
  local v = view.current()
  local pos = v:point()
  if commands.last == "recenter" and recenter_view == v and recenter_point == pos then
    recenter_state = (recenter_state + 1) % 3
  else
    recenter_state = 0
  end
  recenter_view = v
  recenter_point = pos
  local smooth = package.loaded.smooth_scroll
  if smooth and smooth.cancel then smooth.cancel(v) end
  v:push()
  local a = core.ui.recenter_anchor(v.id, pos, recenter_state)
  v:set_anchor(a)
  v.follow = false
end, "Scroll so point's row is centered, at top, or at bottom of the view")

return M
