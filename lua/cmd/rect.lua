-- cmd.rect: rectangle editing.
--
-- A rectangle is the lines from mark to point between the display columns of the two (tabs
-- expanded to ui.tab_width, wide characters two cells). A tab or wide character that crosses
-- an edge becomes spaces when the rectangle is changed; a line that ends left of the
-- rectangle is padded only when text is put there.
--
--   kill_rectangle             C-x r k     deletes it and saves it for yank_rectangle
--   delete_rectangle           C-x r d
--   copy_rectangle_as_kill     C-x r M-w   saves it for yank_rectangle
--   yank_rectangle             C-x r y     inserts the saved rectangle with its upper left at
--                                          point
--   string_rectangle           C-x r t     replaces each line's part by a string
--   open_rectangle             C-x r o     shifts the text right by blank space
--   clear_rectangle            C-x r c     replaces it by spaces
--   rectangle_number_lines     C-x r N     numbers its lines; with a prefix asks for the first
--                                          number and the format
--   rectangle_mark_mode        C-x SPC     the region is a rectangle: it is highlighted as one,
--                                          vertical motion keeps the column over short lines,
--                                          C-w / M-w kill and copy it to the kill ring, C-y
--                                          (or typing) replaces it, DEL deletes it, C-t is
--                                          string_rectangle and C-o open_rectangle. Ends when
--                                          the mark is deactivated.
--
-- API (buffer.current() and view.current())
--   rect.active() -> bool      rectangle mark mode with a region
--   rect.extract() -> lines    the rectangle between mark and point, each padded to its width
--   rect.delete(to_top?)       deletes it, leaves point in its left column (on point's line,
--                              or the first one), deactivates the mark
--   rect.insert(lines) -> { start, finish, before, at, mark }
--                              inserts at point; point ends lower right, `mark` is upper left.
--                              [start, finish) replaced by `before` with point `at` takes it back
local core = require "core"
local buffer = require "buffer"
local commands = require "commands"
local decor = require "decor"
local echo = require "echo"
local edit = require "edit"
local faces = require "faces"
local hooks = require "hooks"
local keymap = require "keymap"
local modes = require "modes"
local prompt = require "prompt"
local undo = require "undo"
local vars = require "vars"
local view = require "view"
local window = require "window"
local basic = require "cmd.basic"

local M = {}

local MODE = "rectangle_mark_mode"

---------------------------------------------------------------------------
-- Columns
---------------------------------------------------------------------------

-- The cluster boundary at or before display column `col` of a line, and its column.
local function locate(buf, start, finish, col, tw)
  local line = buf:byte_to_line(start)
  local pos = buf:at_column(line, col, tw)
  if pos > finish then pos = finish end
  return pos, buf:column(pos, tw)
end

-- [s, e) of the line holds columns left..right, with a tab or wide character crossing an
-- edge included; also returns the columns of s and e and the end of the line.
local function extent(buf, line, left, right, tw)
  local start, finish = buf:line_bounds(line)
  local width = buf:column(finish, tw)
  if width <= left then return finish, finish, width, width, finish end
  local s = buf:at_column(line, left, tw)
  local a = buf:column(s, tw)
  local e = buf:at_column(line, right, tw)
  if e > finish then e = finish end
  local b = buf:column(e, tw)
  if b < right and e < finish then
    e = math.min(buf:next_char(e), finish)
    b = buf:column(e, tw)
  end
  return s, e, a, b, finish
end

-- One line's part of a rectangle. Replacing [s, e) by head .. new .. tail puts new in its
-- columns; a tab or wide character crossing an edge becomes the spaces of its columns
-- outside that part. `inner` is the text in it, `cols` columns wide. A line ending left of
-- it has `short`, the padding it needs.
local function slice(buf, line, left, right, tw)
  local start, finish = buf:line_bounds(line)
  local width = buf:column(finish, tw)
  if width <= left then
    return { s = finish, e = finish, head = "", inner = "", tail = "", cols = 0, short = left - width, eol = true }
  end
  local pos = buf:at_column(line, left, tw)
  local col = buf:column(pos, tw)
  local s = pos
  local head, inner, tail = {}, {}, {}
  while pos < finish and col < right do
    local nxt = math.min(buf:next_char(pos), finish)
    local piece = buf:read(pos, nxt - pos)
    local w
    if piece == "\t" then
      w = tw - col % tw
    else
      w = core.text.width(piece, tw)
    end
    local c0, c1 = col, col + w
    if w == 0 then
      if c0 < left then
        head[#head + 1] = piece
      else
        inner[#inner + 1] = piece
      end
    else
      if c0 < left then head[#head + 1] = string.rep(" ", math.min(c1, left) - c0) end
      local in_l, in_r = math.max(c0, left), math.min(c1, right)
      if in_r > in_l then
        if c0 >= left and c1 <= right then
          inner[#inner + 1] = piece == "\t" and string.rep(" ", w) or piece
        else
          inner[#inner + 1] = string.rep(" ", in_r - in_l)
        end
      end
      if c1 > right then tail[#tail + 1] = string.rep(" ", c1 - right) end
    end
    pos = nxt
    col = c1
  end
  local b = col
  local e = pos
  return {
    s = s, e = e, eol = e == finish,
    head = table.concat(head),
    inner = table.concat(inner),
    tail = table.concat(tail),
    cols = math.max(0, math.min(b, right) - left),
  }
end

local function narrow_bounds(buf)
  local n = package.loaded.narrow
  if n and n.bounds then return n.bounds(buf) end
  return 0, buf:len()
end

local function narrow_line_bounds(buf)
  local n = package.loaded.narrow
  if n and n.line_bounds then return n.line_bounds(buf) end
  return 0, buf:line_count() - 1
end

local function tab_width(buf)
  return vars.get("tab_width", buf) or vars.get("ui.tab_width")
end

-- The rectangle between mark and point; nil (with an error) when no mark was ever set.
local function bounds()
  local buf, v = buffer.current(), view.current()
  if not v.mark_active and not buf._mark_ever_set then
    echo.error("The mark is not set now")
    return nil
  end
  local lo, hi = narrow_bounds(buf)
  local first_line, last_line = narrow_line_bounds(buf)
  local mark = math.max(lo, math.min(v:raw_mark(), hi))
  local point = math.max(lo, math.min(v:point(), hi))
  local a = v:column(mark)
  -- In rectangle mark mode the column of vertical motion counts, past short lines.
  local b = buf.rectangle_mark and v.goal_col or v:column(point)
  local first, last = buf:byte_to_line(mark), buf:byte_to_line(point)
  local point_line = math.max(first_line, math.min(last, last_line))
  if first > last then first, last = last, first end
  first = math.max(first_line, first)
  last = math.min(last_line, last)
  return {
    buf = buf, view = v, first = first, last = last, point_line = point_line,
    left = math.min(a, b), right = math.max(a, b), tw = tab_width(buf),
  }
end

local function goto_column(r, line, col)
  local lo, hi = narrow_bounds(r.buf)
  local start, finish = r.buf:line_bounds(line)
  local pos = locate(r.buf, start, finish, col, r.tw)
  r.view:set_point(math.max(lo, math.min(pos, hi)))
end

-- Replaces each line's part by fn(slice, index, line), nil leaving the line alone.
local function rewrite(r, left, right, fn)
  for line = r.first, r.last do
    local lo, hi = narrow_bounds(r.buf)
    local part = slice(r.buf, line, left, right, r.tw)
    if part.s >= lo and part.e <= hi then
      local new = fn(part, line - r.first + 1)
      if new then edit.replace(r.buf, part.s, part.e, new) end
    end
  end
end

---------------------------------------------------------------------------
-- Operations
---------------------------------------------------------------------------

local function extract(r)
  local lines = {}
  for line = r.first, r.last do
    local part = slice(r.buf, line, r.left, r.right, r.tw)
    lines[#lines + 1] = part.inner .. string.rep(" ", r.right - r.left - part.cols)
  end
  return lines
end

local function remove(r, line)
  if r.right > r.left then
    rewrite(r, r.left, r.right, function(p)
      if not p.short then return p.head .. p.tail end
    end)
  end
  goto_column(r, line or r.point_line, r.left)
  r.view:deactivate_mark()
end

-- Puts text(index) in columns left..right of every line; point ends after the last one.
local function put(r, left, right, text)
  local finish
  rewrite(r, left, right, function(p, i)
    local new = text(i)
    finish = p.s + (p.short or #p.head) + #new
    if p.short then return string.rep(" ", p.short) .. new end
    return p.head .. new .. p.tail
  end)
  r.view:set_point(finish)
  r.view:deactivate_mark()
end

function M.active()
  return buffer.current().rectangle_mark == true and view.current():selection() ~= nil
end

function M.extract()
  local r = bounds()
  return r and extract(r)
end

function M.delete(to_top)
  local r = bounds()
  if not r then return end
  undo.boundary(r.buf) -- never merged into a run of deletions or typing
  remove(r, to_top and r.first)
end

function M.insert(lines)
  local buf, v = buffer.current(), view.current()
  local lo, hi = narrow_bounds(buf)
  local tw = tab_width(buf)
  local at = v:point()
  local col, line = v:column(at), buf:byte_to_line(at)
  local start = buf:line_to_byte(line)
  local _, old_finish = buf:line_bounds(math.min(line + #lines, buf:line_count()) - 1)
  local before = buf:read(start, old_finish - start)
  local mark, point
  for i = 1, #lines do
    local l = line + i - 1
    if l >= buf:line_count() then
      local len = buf:len()
      if len > hi then break end
      edit.insert(buf, len, "\n")
      hi = select(2, narrow_bounds(buf))
    end
    local p = slice(buf, l, col, col, tw)
    if p.s < lo or p.e > hi then break end
    local new = p.short and string.rep(" ", p.short) .. lines[i] or p.head .. lines[i] .. p.tail
    edit.replace(buf, p.s, p.e, new)
    hi = select(2, narrow_bounds(buf))
    local first = p.s + (p.short or #p.head)
    if i == 1 then mark = first end
    point = first + #lines[i]
  end
  local last_l = math.min(line + #lines - 1, buf:line_count() - 1)
  local _, finish = buf:line_bounds(last_l)
  if point then v:set_point(point) end
  return { start = start, finish = finish, before = before, at = at, mark = mark or at }
end

---------------------------------------------------------------------------
-- Commands
---------------------------------------------------------------------------

local killed = nil -- lines of the last rectangle killed or copied

local function define(name, fn, doc)
  commands.define(name, function()
    local r = bounds()
    if r then fn(r) end
  end, doc)
end

define("kill_rectangle", function(r)
  killed = extract(r)
  remove(r)
end, "Delete the rectangle and save it for yank_rectangle")

define("delete_rectangle", function(r) remove(r) end, "Delete the text in the rectangle")

define("copy_rectangle_as_kill", function(r)
  killed = extract(r)
  r.view:deactivate_mark()
end, "Save the rectangle for yank_rectangle")

commands.define("yank_rectangle", function()
  if not killed then
    echo.error("No rectangle has been killed")
    return
  end
  if M.active() then M.delete(true) end
  local inserted = M.insert(killed)
  local buf, v = buffer.current(), view.current()
  basic.push_mark(inserted.mark, buf._mark_ever_set and v:raw_mark() or nil)
end, "Insert the last killed rectangle with its upper left corner at point")

define("open_rectangle", function(r)
  local width = r.right - r.left
  if width > 0 then
    rewrite(r, r.left, r.left, function(p)
      -- A line that ends in or before the rectangle's left column stays as it is.
      if p.short or (p.eol and p.s == p.e) then return nil end
      return p.head .. string.rep(" ", width) .. p.tail
    end)
  end
  goto_column(r, r.first, r.left)
  r.view:deactivate_mark()
end, "Shift the text of the rectangle right by blank space")

define("clear_rectangle", function(r)
  local blank = string.rep(" ", r.right - r.left)
  if blank ~= "" then
    rewrite(r, r.left, r.right, function(p)
      if p.short then return nil end
      if p.eol and p.tail == "" then return p.head end -- no trailing blanks
      return p.head .. blank .. p.tail
    end)
  end
  goto_column(r, r.point_line, r.left)
  r.view:deactivate_mark()
end, "Replace the text of the rectangle by spaces")

local last_string = ""

define("string_rectangle", function()
  local label = "String rectangle"
  if last_string ~= "" then label = label .. " (default " .. last_string .. ")" end
  local text = prompt.read(label)
  if not text then return end
  if text == "" then text = last_string end
  last_string = text
  local r = bounds()
  put(r, r.left, r.right, function() return text end)
end, "Replace each line of the rectangle by a string")

define("rectangle_number_lines", function(r)
  local start, format = 1, nil
  local count = r.last - r.first + 1
  if commands.prefix_arg ~= nil then
    local answer = prompt.read("Number to count from", { initial = "1" })
    if not answer then return end
    start = tonumber(answer)
    if not start or start % 1 ~= 0 then
      echo.error("Not an integer: " .. answer)
      return
    end
    format = prompt.read("Format string", { initial = "%" .. #tostring(count + start) .. "d " })
    if not format then return end
    r = bounds()
  end
  format = format or "%" .. #tostring(count + start) .. "d "
  local ok, err = pcall(string.format, format, start)
  if not ok then
    echo.error("Bad format string: " .. err)
    return
  end
  local v = r.view
  put(r, r.left, r.left, function(i) return string.format(format, start + i - 1) end)
  goto_column(r, r.point_line, r.left)
  v:deactivate_mark()
end, "Insert a line number at the left edge of each line of the rectangle")

commands.define("rectangle_mark_mode", function()
  local buf, v = buffer.current(), view.current()
  if buf.rectangle_mark then
    modes.disable_minor(buf, MODE)
    return
  end
  if v.mark_active then
    v:set_mark(v:raw_mark(), true)
  else
    basic.push_mark(v:point(), buf._mark_ever_set and v:raw_mark() or nil)
    v:set_mark(v:point(), true)
  end
  modes.enable_minor(buf, MODE)
  echo.show("Mark set (rectangle mode)")
end, "Toggle the region being a rectangle")

---------------------------------------------------------------------------
-- Rectangle mark mode
---------------------------------------------------------------------------

local function invalidate(buf)
  for _, w in ipairs(window.list()) do
    if w.view.buf == buf then
      -- The goal column counts inline text outside a rectangle, buffer columns inside.
      w.view.goal_col = nil
      w.view:invalidate()
    end
  end
end

local map = keymap.new()
keymap.bind(map, "C-t", "string_rectangle")
keymap.bind(map, "C-o", "open_rectangle")

modes.define_minor(MODE, {
  lighter = "Rect",
  keymap = map,
  doc = "The region is the rectangle between mark and point.",
  on_enable = function(buf)
    buf.rectangle_mark = true
    invalidate(buf)
  end,
  on_disable = function(buf)
    buf.rectangle_mark = nil
    invalidate(buf)
  end,
})

hooks.add("post_event", function()
  local buf = buffer.current()
  if buf.rectangle_mark and not view.current().mark_active then modes.disable_minor(buf, MODE) end
end)

local NS = "rectangle"
local painted = setmetatable({}, { __mode = "k" }) -- view -> what its highlight shows

faces.define("rectangle", { bg = vars.get("ui.colors.selection") },
  "The region in rectangle mark mode.")

-- Called by view:sync: highlights the visible lines of the rectangle.
function view.paint_rectangle(v)
  local buf = v.buf
  local seen = painted[v]
  if not (buf.rectangle_mark and v.mark_active) then
    decor.clear(v, NS)
    painted[v], v.rectangle_painted = nil, nil
    return
  end
  local tw = tab_width(buf)
  local point, mark = v:point(), v:raw_mark()
  local scroll, visible = v.scroll_line, v:visible_lines()
  if seen and seen.buf == buf and seen.gen == buf.gen and seen.point == point
      and seen.mark == mark and seen.goal == v.goal_col and seen.scroll == scroll
      and seen.visible == visible and seen.tw == tw then
    return
  end
  painted[v] = {
    buf = buf, gen = buf.gen, point = point, mark = mark, goal = v.goal_col, scroll = scroll,
    visible = visible, tw = tw,
  }
  v.rectangle_painted = true
  local a, b = v:column(mark), v.goal_col or v:column(point)
  local left, right = math.min(a, b), math.max(a, b)
  local first, last = buf:byte_to_line(mark), buf:byte_to_line(point)
  if first > last then first, last = last, first end
  local spans = {}
  if right > left then
    for line = math.max(first, scroll), math.min(last, scroll + visible) do
      local s, e = extent(buf, line, left, right, tw)
      if e > s then spans[#spans + 1] = { start = s, finish = e, face = "rectangle", priority = 100 } end
    end
  end
  decor.set(v, NS, spans)
end

return M
