-- cmd.pairs: auto pairs and matching delimiter highlight.
--
-- A mode's delimiter table maps each opener to its closer (`pairs` in modes.define_major,
-- default: the electric_pairs variable); a quote is its own closer.
--
-- Global minor modes (both on by default; the commands of the same names toggle them)
--   electric_pair_mode   typed text only: an opener inserts its closer with point between
--                        (with a region: wraps it, point after the closer); a closer already
--                        after point is stepped over; backspace between an empty pair deletes
--                        both. No closer is added before a word character, for a quote after a
--                        word character or a backslash, or when the line already has a stray
--                        closer (an odd number of quotes).
--   show_paren_mode      highlights the bracket at (or just before) point and its partner with
--                        the face show_paren_match, or show_paren_mismatch when the partner is
--                        of another kind or missing. Only in the current view; refreshed by
--                        the post_event hook. show_paren_max_distance caps the scan. When the
--                        opener of the bracket before point is above the visible lines, its
--                        line is echoed ("Matches: ..."), once per position and not while a
--                        minibuffer is open.
--
-- API
--   M.electric(buf) -> bool       typed-input assistance applies (writable, and not special
--                                  other than *scratch*: no minibuffer, Dired or *Help*)
--   M.insert(text, n) -> bool     handles a typed TEXT of prefix n as a pair; false when the
--                                  text should be inserted literally
--   M.delete_pair() -> bool       deletes the empty pair around point
local commands = require "commands"
local buffer = require "buffer"
local view = require "view"
local edit = require "edit"
local undo = require "undo"
local vars = require "vars"
local modes = require "modes"
local config = require "config"
local decor = require "decor"
local faces = require "faces"
local hooks = require "hooks"
local echo = require "echo"
local scan_bracket = require("cmd.nav").scan_bracket

local M = {}

-- Bytes of the line read on each side of point when checking its balance.
local MAX_LINE = 4096

vars.define("electric_pairs", {
  default = { ["("] = ")", ["["] = "]", ["{"] = "}", ['"'] = '"', ["'"] = "'", ["`"] = "`" },
  type = "table",
  doc = "Opener to closer map used by modes without their own `pairs`.",
})
vars.define("show_paren_max_distance", {
  default = 32768,
  type = "integer",
  doc = "Bytes show_paren_mode scans for the partner of a bracket.",
})

if not faces.id("show_paren_match") then
  faces.define("show_paren_match", { bg = 0x45607a }, "Matching brackets (show_paren_mode).")
end
if not faces.id("show_paren_mismatch") then
  faces.define("show_paren_mismatch", { bg = 0x8c3636 },
    "Unmatched or mismatched brackets (show_paren_mode).")
end

local function pairs_of(buf)
  local spec = modes.get_major(buf.major_mode)
  return spec and spec.pairs or vars.get("electric_pairs", buf)
end

-- Per pair table: closer -> opener, and the gsub map turning every bracket into ( or ).
local derived = setmetatable({}, { __mode = "k" })

local function derive(map)
  local d = derived[map]
  if d then return d end
  d = { openers = {}, folded = {} }
  local class = {}
  for open, close in pairs(map) do
    d.openers[close] = open
    if open ~= close then
      d.folded[open], d.folded[close] = "(", ")"
      class[#class + 1] = "%" .. open .. "%" .. close
    end
  end
  d.class = #class > 0 and "[" .. table.concat(class) .. "]" or nil
  derived[map] = d
  return d
end

function M.electric(buf)
  return not buf.read_only and (not buf.special or buf.name == "*scratch*")
end

local function active(buf)
  return modes.is_minor_enabled(buf, "electric_pair_mode") and M.electric(buf)
end

local function narrow_bounds(buf)
  local n = package.loaded.narrow
  if n and n.bounds then return n.bounds(buf) end
  return 0, buf:len()
end

local function word_at(buf, pos)
  local _, hi = narrow_bounds(buf)
  return pos < hi and config.word_char(buf:read(pos, buf:next_char(pos) - pos))
end

local function word_before(buf, pos)
  local lo = narrow_bounds(buf)
  if pos <= lo then return false end
  local p = buf:prev_char(pos)
  if p < lo then return false end
  return config.word_char(buf:read(p, pos - p))
end

-- True when an odd number of backslashes precedes pos.
local function escaped(buf, pos)
  local from = math.max(0, pos - 64)
  return #buf:read(from, pos - from):match("\\*$") % 2 == 1
end

local function count_quotes(text, quote)
  local n, i, q = 0, 1, quote:byte()
  while i <= #text do
    local b = text:byte(i)
    if b == 92 then
      i = i + 2
    else
      if b == q then n = n + 1 end
      i = i + 1
    end
  end
  return n
end

-- True when the line around pos already holds a closer that a new opener would pair with.
local function unbalanced(buf, pos, open, close)
  local lo, hi = narrow_bounds(buf)
  local ls, le = buf:line_bounds(buf:byte_to_line(pos))
  local from, to = math.max(ls, lo, pos - MAX_LINE), math.min(le, hi, pos + MAX_LINE)
  local text = to > from and buf:read(from, to - from) or ""
  if open == close then return count_quotes(text, open) % 2 == 1 end
  local ob, cb, col = open:byte(), close:byte(), pos - from
  local depth = 0
  for i = 1, #text do
    local b = text:byte(i)
    if b == ob then
      depth = depth + 1
    elseif b == cb then
      if depth > 0 then
        depth = depth - 1
      elseif i > col then
        return true
      end
    end
  end
  return false
end

function M.insert(text, n)
  local buf = buffer.current()
  if #text ~= 1 or not active(buf) then return false end
  local map = pairs_of(buf)
  local close, open = map[text], derive(map).openers[text]
  if not close and not open then return false end
  local v = view.current()
  local s, e = v:selection()
  if s then
    if not close then return false end
    -- Selections made with the mouse do not end the run of typed text.
    undo.boundary(buf)
    edit.insert(buf, e, close:rep(n))
    edit.insert(buf, s, text:rep(n))
    v:set_point(e + 2 * n)
    v:deactivate_mark()
    return true
  end
  local pos = v:point()
  local quote = close == text
  if quote and escaped(buf, pos) then return false end
  if open then
    local _, hi = narrow_bounds(buf)
    local ahead = buf:read(pos, math.min(n, math.max(0, hi - pos)))
    local k = 0
    while k < n and ahead:byte(k + 1) == text:byte() do k = k + 1 end
    if k > 0 then
      if k < n then edit.insert(buf, pos + k, text:rep(n - k)) end
      v:set_point(pos + n)
      v:deactivate_mark()
      return true
    end
  end
  if not close or word_at(buf, pos) or (quote and word_before(buf, pos))
      or unbalanced(buf, pos, text, close) then
    return false
  end
  edit.insert(buf, pos, text:rep(n) .. close:rep(n))
  v:set_point(pos + n)
  v:deactivate_mark()
  return true
end

function M.delete_pair()
  local buf = buffer.current()
  if not active(buf) then return false end
  local v = view.current()
  local pos = v:point()
  local lo, hi = narrow_bounds(buf)
  if pos <= lo or pos >= hi then return false end
  local open = buf:read(pos - 1, 1)
  local close = pairs_of(buf)[open]
  if not close or buf:read(pos, 1) ~= close then return false end
  if close == open and escaped(buf, pos - 1) then return false end
  edit.delete(buf, pos - 1, pos + 1)
  v:set_point(pos - 1)
  return true
end

---------------------------------------------------------------------------
-- show_paren_mode
---------------------------------------------------------------------------

local NS = "show_paren"

-- A window of a buffer with every bracket folded to ( or ), so that scan_bracket balances
-- all kinds together and never leaves the window.
local scan = {}
function scan.len() return scan.size end
function scan.read(_, start, n)
  return (scan.buf:read(scan.lo + start, n):gsub(scan.class, scan.folded))
end

-- The view carrying highlights, and the state they (or their absence) were computed from.
local shown
local seen_view, seen_buf, seen_gen, seen_point, seen_modes

local function clear()
  if shown then
    decor.clear(shown, NS)
    shown = nil
  end
end

-- Where "Matches:" was last echoed.
local echoed_buf, echoed_point

local PREVIEW = 200 -- bytes of the opener's line that are echoed

local function echo_opener(v, buf, point, opener)
  if echoed_buf == buf and echoed_point == point then return end
  local minibuffer = package.loaded.minibuffer
  if minibuffer and minibuffer.active() then return end
  -- The view has not scrolled to point yet: work out where its top line will be.
  local top = v.scroll_line
  if v.follow then
    local line = buf:byte_to_line(point)
    top = math.min(math.max(top, line - v:visible_lines() + 1), line)
  end
  local line = buf:byte_to_line(opener)
  if line >= top then return end
  local s, e = buf:line_bounds(line)
  if e - s > PREVIEW then e = buf:prev_char(s + PREVIEW + 1) end
  echoed_buf, echoed_point = buf, point
  echo.show("Matches: " .. buf:read(s, e - s):match("^%s*(.-)%s*$"))
end

local function highlight(v, buf, point)
  local map = pairs_of(buf)
  local d = derive(map)
  if not d.class then return end
  local len = buf:len()
  local from, char, dir
  local at = point < len and buf:read(point, 1) or ""
  if d.folded[at] == "(" then
    from, char, dir = point, at, 1
  elseif point > 0 then
    char = buf:read(point - 1, 1)
    if d.folded[char] ~= ")" then return end
    from, dir = point - 1, -1
  else
    return
  end
  local max = vars.get("show_paren_max_distance")
  local lo, hi = from, math.min(len, from + max + 1)
  if dir == -1 then lo, hi = math.max(0, from - max), from + 1 end
  scan.buf, scan.lo, scan.size, scan.class, scan.folded = buf, lo, hi - lo, d.class, d.folded
  local found = scan_bracket(scan, from - lo, "(", ")", dir)
  scan.buf = nil
  local spans
  if found then
    local other = lo + found
    local partner = buf:read(other, 1)
    local matches
    if dir == 1 then matches = map[char] == partner else matches = map[partner] == char end
    if dir == -1 and matches then echo_opener(v, buf, point, other) end
    local face = matches and "show_paren_match" or "show_paren_mismatch"
    spans = {
      { start = from, finish = from + 1, face = face },
      { start = other, finish = other + 1, face = face },
    }
  elseif (dir == 1 and hi == len) or (dir == -1 and lo == 0) then
    spans = { { start = from, finish = from + 1, face = "show_paren_mismatch" } }
  else
    return -- the partner may be beyond the scanned distance
  end
  decor.set(v, NS, spans, { priority = 10 })
  shown = v
end

hooks.add("post_event", function()
  if not modes.is_minor_enabled(nil, "show_paren_mode") then return end
  local v = view.current()
  local buf, point = v.buf, v:point()
  if v == seen_view and buf == seen_buf and buf.gen == seen_gen and point == seen_point
      and modes.gen == seen_modes then
    return
  end
  seen_view, seen_buf, seen_gen, seen_point, seen_modes = v, buf, buf.gen, point, modes.gen
  if buf ~= echoed_buf or point ~= echoed_point then echoed_buf = nil end
  clear()
  highlight(v, buf, point)
end)

local function define_mode(name, doc, spec)
  spec.global, spec.doc = true, doc
  modes.define_minor(name, spec)
  modes.enable_minor(nil, name)
  commands.define(name, function()
    local on = modes.toggle_minor(buffer.current(), name)
    echo.show(name .. (on and " enabled" or " disabled"))
  end, doc)
end

define_mode("electric_pair_mode", "Toggle automatic insertion of closing delimiters.", {})
define_mode("show_paren_mode", "Toggle highlighting of the matching bracket.", {
  on_disable = function()
    clear()
    seen_view = nil
  end,
})

return M
