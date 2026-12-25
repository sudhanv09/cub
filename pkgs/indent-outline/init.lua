-- indent-outline: a vertical line for every level of indentation around the text, and the
-- one of the block point is in stands out.
--
--   cub.use("indent-outline", {
--     exclude = { "org-mode" },   -- major modes without lines, instead of the default ones
--   })
--   M-x indent_outline_mode (on and off, in the current buffer)
--
-- A line is drawn at the column of each line that the text below is indented under, so odd
-- and mixed indentation needs no setting. cub cannot draw a rule at a column, so the package
-- shows "│" in place of the space (or tab) there. Under point and in the selection the text
-- itself shows: the cursor and the selection would not be drawn right on replaced text.
local N = require "indent-outline.needs"

local M = {}
M.doc = "Lines that outline each level of indentation"

local NS = "indent_outline"
local LOOK_BACK = 2000 -- lines searched above the screen for what it is indented under
local STEP = 16        -- the lines worked on change in steps, not at every line scrolled
local HEAD = 256       -- bytes of a line read to find its indentation

local excluded = {}
local states = setmetatable({}, { __mode = "k" }) -- view -> what is shown

-- The indentation of a line: its column, whether that is all there is, start and end byte
-- of the line, and the blanks themselves.
local function indentation(buf, line, tab)
  local s, e = buf:line_bounds(line)
  local head = buf:read(s, math.min(e - s, HEAD))
  local ws = head:match("^[ \t]*")
  local col = 0
  for i = 1, #ws do
    col = ws:byte(i) == 9 and col + tab - col % tab or col + 1
  end
  local rest = head:sub(#ws + 1)
  return col, e - s <= HEAD and (rest == "" or rest == "\r"), s, e, ws
end

-- line -> { s, e, ws, col, blank, guides } for the lines from..to; guides are columns.
local function outline(buf, from, to, tab)
  -- What `from` is indented under, outermost first.
  local stack, below = {}, math.huge
  for line = from - 1, math.max(0, from - LOOK_BACK), -1 do
    local col, blank = indentation(buf, line, tab)
    if not blank and col < below then
      table.insert(stack, 1, col)
      below = col
      if col == 0 then break end
    end
  end

  local lines, waiting = {}, {}
  local last = buf:line_count() - 1
  for line = from, last do
    local col, blank, s, e, ws = indentation(buf, line, tab)
    if line > to and #waiting == 0 then break end
    local here = { s = s, e = e, ws = ws, col = col, blank = blank }
    if blank then
      if line <= to then
        lines[line] = here
        waiting[#waiting + 1] = here
      end
    else
      while #stack > 0 and stack[#stack] >= col do stack[#stack] = nil end
      local guides = { unpack(stack) }
      -- A blank line belongs where the text after it does.
      for i = 1, #waiting do waiting[i].guides = guides end
      waiting = {}
      if line > to then break end
      here.guides = guides
      lines[line] = here
      stack[#stack + 1] = col
    end
  end
  for i = 1, #waiting do waiting[i].guides = {} end
  return lines
end

-- The guide of the block point is in: its column and first and last line. On a line that
-- others are indented under, that is the block below it.
local function current_block(lines, line)
  local here = lines[line]
  if not here then return end
  local col, seed = here.guides[#here.guides], line
  if not here.blank then
    local nxt = line + 1
    while lines[nxt] and lines[nxt].blank do nxt = nxt + 1 end
    if lines[nxt] and lines[nxt].col > here.col then col, seed = here.col, line + 1 end
  end
  if not col then return end
  local function has(l)
    local at = lines[l]
    if not at then return false end
    for i = 1, #at.guides do
      if at.guides[i] == col then return true end
    end
    return false
  end
  local first, final = seed, seed
  while has(first - 1) do first = first - 1 end
  while has(final + 1) do final = final + 1 end
  return col, first, final
end

-- Adds the items of one line to `items`. `keep(pos)` is true where the text itself shows.
local function draw(items, at, tab, current, keep)
  local guides, n = at.guides, #at.guides
  if n == 0 then return end
  local function face(col)
    return col == current and "indent_outline_current" or "indent_outline"
  end
  local col, g = 0, 1
  for i = 1, #at.ws do
    if g > n then return end
    local width = at.ws:byte(i) == 9 and tab - col % tab or 1
    local pos = at.s + i - 1
    if guides[g] < col + width then
      local shown = not keep(pos)
      if shown then items[#items + 1] = { pos = pos, finish = pos + 1, kind = "hide" } end
      local done = col
      while g <= n and guides[g] < col + width do
        if shown then
          local text = string.rep(" ", guides[g] - done) .. "│"
          items[#items + 1] = { pos = pos, text = text, face = face(guides[g]) }
          done = guides[g] + 1
        end
        g = g + 1
      end
      if shown and done < col + width then
        items[#items + 1] = { pos = pos, text = string.rep(" ", col + width - done), face = face(-1) }
      end
    end
    col = col + width
  end
  -- A blank line shorter than the block around it: the rest goes before its end.
  if at.blank and not keep(at.e) then
    while g <= n do
      local text = string.rep(" ", guides[g] - col) .. "│"
      items[#items + 1] = { pos = at.e, text = text, face = face(guides[g]) }
      col, g = guides[g] + 1, g + 1
    end
  end
end

local function wanted(buf)
  if excluded[buf.major_mode] or not cub.vars.get("indent_outline", buf) then return false end
  -- Lists and messages that cub makes itself.
  local name = buf.name
  return name == "*scratch*" or not name:find("^ ?%*")
end

local function refresh(view)
  local buf, st = view.buf, states[view]
  if not wanted(buf) then
    if st then cub.inline.clear(view, NS) end
    states[view] = { buf = buf } -- so that turning the lines on finds the view
    return
  end

  local page = view:visible_lines()
  local top = view.scroll_line
  local bottom = math.max(top + page, N.last_line(view) or 0)
  local from = math.max(0, math.floor((top - page) / STEP) * STEP)
  local to = math.min(buf:line_count() - 1, math.ceil((bottom + page) / STEP) * STEP)
  local tab = cub.vars.get("tab_width", buf) or cub.vars.get("ui.tab_width")
  local gen = buf.gen

  local fresh = not (st and st.buf == buf and st.gen == gen and st.from == from
    and st.to == to and st.tab == tab)
  if fresh then
    st = { buf = buf, gen = gen, from = from, to = to, tab = tab, lines = outline(buf, from, to, tab) }
    states[view] = st
  end

  local point = view:point()
  local s, e = view:selection()
  if not fresh and st.point == point and st.sel_s == s and st.sel_e == e then return end
  local line = buf:byte_to_line(point)
  local col, first, final = current_block(st.lines, line)
  -- The items change with the block, with the selection, and when point meets a guide.
  local here = st.lines[line]
  local under = here and point <= here.s + #here.ws and point or nil
  local same = not fresh and st.col == col and st.first == first and st.final == final
    and st.under == under and st.sel_s == s and st.sel_e == e
  st.point, st.sel_s, st.sel_e = point, s, e
  st.col, st.first, st.final, st.under = col, first, final, under
  if same then return end

  local function keep(pos)
    return pos == point or (s ~= nil and pos >= s and pos < e)
  end
  local items = {}
  for l = from, to do
    local at = st.lines[l]
    if at then
      draw(items, at, tab, first and l >= first and l <= final and col or nil, keep)
    end
  end
  cub.inline.set(view, NS, items)
end

function M.setup(_, opts)
  excluded = {}
  for _, mode in ipairs(opts.exclude
      or { "dired-mode", "wdired-mode", "org-mode", "markdown-mode" }) do
    excluded[mode] = true
  end
  cub.faces.define("indent_outline", { fg = 0x55555f }, "indent-outline: the lines.")
  cub.faces.define("indent_outline_current", { fg = 0xa0a0ac },
    "indent-outline: the line of the block point is in.")
  cub.vars.define("indent_outline", {
    default = true, type = "boolean", buffer_local = true,
    doc = "Show a line at each level of indentation.",
  })
  cub.command("indent_outline_mode", function()
    local buf = cub.buffer.current()
    cub.vars.set_local(buf, "indent_outline", not cub.vars.get("indent_outline", buf))
    -- Nothing a view watches changed: ask each one of this buffer to draw again.
    for view, st in pairs(states) do
      if st.buf == buf then view:invalidate() end
    end
  end, "Show or hide the lines of indent-outline in this buffer")
  cub.hook("view_before_decor", refresh)
end

return M
