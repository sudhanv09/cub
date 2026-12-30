-- mouse: pointer events for windows, the minibuffer row, tabs, dividers and scrollbars,
-- the primary selection, and the pointer shape.
--
-- API
--   mouse.handle(ev)                handles MOUSE_DOWN, MOUSE_UP, MOUSE_MOVE, SCROLL and FOCUS
--   mouse.hover(ev)                 MOUSE_MOVE with button == 0: updates the pointer shape and
--                                   ends a drag whose release never arrived. It changes nothing
--                                   that is drawn, so it needs no sync or redraw.
--   mouse.pointer() -> shape        the core.POINTER value last set
--   mouse.window_at(x, y) -> target, part
--       target is a window (a leaf of window.list()), "minibuffer" (the bottom row while a
--       minibuffer is shown), or nil; part is "text" or "mode_line". The mode line is the
--       bottom core.ui.metrics().mode_h pixels of a window rect. Layout is refreshed first.
--
-- Commands
--   mouse_yank_primary   inserts the primary selection at point (mark set at its start); with
--                        nothing selected anywhere, says so and leaves point alone
--
-- Variables
--   double_click_time          ms within which a press at the same place counts again (500)
--   mouse_wheel_scroll_lines   lines, or columns, per wheel step (3)
--
-- Left button
--   What is under the pointer, in this order: a tab (selected); the minibuffer row; a
--   scrollbar; a split divider (dragged; on a mode line the window is selected too); a
--   window's text or mode line. A press in text selects that window (window.select, so an
--   active minibuffer stays current), deactivates the mark and places point. A second press
--   at the same place selects the word (else the run of blanks, else the character), a third
--   the line with its newline, a fourth starts over; a drag then extends by that unit.
--   Shift+press extends the region from point. A drag sets the mark once the pointer leaves
--   the anchor and moves point in the same view, clamped to its text when outside it.
--   A click (release without having moved) on a link in *Help* or *Compile* follows it, and on a row of
--   the completion list accepts that candidate as Enter does (which does not select the
--   window); the list takes every event over its rectangle, never the window under it. The
--   completion popup (completion_popup) does the same: a click takes the row, the wheel scrolls.
--   On a scrollbar, the thumb is dragged by the point it was grabbed at; a press beside it
--   scrolls a page toward the pointer. None of this changes the selected window.
--   A lost release (the next press, a hover move or focus out) ends the drag without
--   activating anything.
-- Middle button follows links and picks candidates, else yanks the primary selection at the
-- pointer. The right button is ignored.
--
-- The primary selection is set to the region when a mouse selection ends and after every
-- command that leaves a different region active.
--
-- SCROLL scrolls the window under the pointer (the selected one when there is none) by
-- mouse_wheel_scroll_lines per step, rounded away from zero: dy lines (positive is up), dx
-- columns (positive is left); Shift turns a vertical step into a horizontal one. Over the
-- completion list it scrolls the candidate rows instead and the selection stays visible.
-- Keymap state is left untouched.
--
-- Pointer shape: a hand over tabs, *Help* links and completion rows, resize arrows over
-- dividers, a text beam over text and the minibuffer, else an arrow. It keeps its shape
-- during a drag.
local core = require "core"
local window = require "window"
local view = require "view"
local edit = require "edit"
local config = require "config"
local commands = require "commands"
local echo = require "echo"
local vars = require "vars"
local hooks = require "hooks"
local completion_list = require "completion_list"
local completion_popup = require "completion_popup"
local minibuffer = require "minibuffer"
local smooth_scroll = require "smooth_scroll"
local terminal = require "terminal"

local M = {}

local EV = core.EV
local POINTER = core.POINTER
local MOD_SHIFT = core.MOD.SHIFT
local SHOW_MODE_LINE = core.ui.VIEW.SHOW_MODE_LINE
local band = bit.band

-- How far (pixels) the pointer may wander and still be at the same place.
local CLICK_SLOP = 3
-- The scrollbar is grabbed this many pixels left of where it is drawn too, unless a divider
-- is there.
local SCROLLBAR_SLOP = 4

vars.define("double_click_time", {
  default = 500,
  type = { number = { min = 0 } },
  doc = "Milliseconds within which another press at the same place makes a double or triple click.",
})

vars.define("mouse_wheel_scroll_lines", {
  default = 3,
  type = { integer = { min = 1 } },
  doc = "Lines the wheel scrolls per step; with Shift (or a sideways wheel), columns.",
})

-- The drag begun by the last left press: { kind, x, y, moved, ... }.
--   "text"      view, buf, win (nil in the minibuffer), unit (1 char, 2 word, 3 line),
--               from, to (the anchor unit), link (activated by a release in place)
--   "click"     link only: a press that does nothing until released
--   "scrollbar" view, win, grab (pointer offset inside the thumb)
--   "divider"   split, dir, grab (pointer offset from the boundary)
local drag = nil
local click = { time = -math.huge, x = 0, y = 0, view = 0, buf = nil, count = 0 }
local published = { view = 0, a = 0, b = 0, gen = 0 }
local pointer = POINTER.ARROW

function M.pointer() return pointer end

function M.window_at(x, y)
  window.ensure_layout()
  local m = core.ui.metrics()
  if window.minibuffer_view() then
    local my = m.fb_h - m.echo_h
    if x >= 0 and x < m.fb_w and y >= my and y < my + m.echo_h then
      return "minibuffer", "text"
    end
  end
  for _, win in ipairs(window.list()) do
    local r = win.rect
    if x >= r.x and x < r.x + r.w and y >= r.y and y < r.y + r.h then
      if band(r.flags, SHOW_MODE_LINE) ~= 0 and y >= r.y + r.h - m.mode_h then
        return win, "mode_line"
      end
      return win, "text"
    end
  end
  return nil, nil
end

-- What is under (x, y): "tab", index | "minibuffer" | "scrollbar", win |
-- "divider", split, dir, win?, part? | "text", win | "mode_line", win | nil.
local function hit(x, y)
  local index = require("tabs").at(x, y)
  if index then return "tab", index end
  local target, part = M.window_at(x, y)
  if target == "minibuffer" then return "minibuffer" end
  if completion_popup.contains(x, y) then
    return "popup", completion_popup.row_at(x, y)
  end
  if completion_list.contains(x, y) then
    local cand, result = completion_list.row_at(x, y)
    return "completions", cand, result
  end
  local near_bar = false
  if target then
    local bar_x, _, top, height = core.ui.scrollbar(target.view.id)
    if bar_x and y >= top and y < top + height and x >= bar_x - core.ui.scale_px(SCROLLBAR_SLOP) then
      if x >= bar_x then return "scrollbar", target end
      near_bar = true
    end
  end
  local split, dir = window.divider_at(x, y)
  if split then return "divider", split, dir, target, part end
  if near_bar then return "scrollbar", target end
  if target then return part, target end
end

-- The character under (x, y), where core.ui.pos_at gives the nearest gap between two.
local function char_pos(v, x, y)
  return core.ui.pos_at(v.id, x - math.floor(core.ui.metrics().char_w / 2), y)
end

-- What a click at (x, y) in win does instead of only placing point: "follow", pos or
-- "choose", candidate, result, or nil.
local function link_at(win, x, y)
  local v = win.view
  local buf = v.buf
  local links = buf._help_links or buf._links
  if minibuffer.active() or not links then return nil end
  local pos = char_pos(v, x, y)
  for _, link in ipairs(links) do
    if pos >= link.start and pos < link.finish then return "follow", pos end
  end
end

local function activate(link)
  click.time = -math.huge
  if link[1] == "popup" then
    commands.run("completion_popup_accept", link[2])
  elseif link[1] == "choose" then
    minibuffer.choose(link[2], link[3])
  else
    local win = link.win
    if win.deleted then return end
    window.select(win)
    win.view:set_point(link[2])
    commands.run(win.view.buf._follow or "help_follow")
  end
end

local function shape_at(x, y)
  local kind, a, b = hit(x, y)
  if kind == "tab" then return POINTER.HAND end
  if kind == "minibuffer" then return POINTER.TEXT end
  if kind == "completions" or kind == "popup" then return a and POINTER.HAND or POINTER.ARROW end
  if kind == "divider" then return b == "right" and POINTER.RESIZE_H or POINTER.RESIZE_V end
  if kind == "text" then
    if not minibuffer.active() and link_at(a, x, y) then return POINTER.HAND end
    return POINTER.TEXT
  end
  return POINTER.ARROW
end

local function update_pointer(x, y)
  local shape = shape_at(x, y)
  if shape == pointer then return end
  pointer = shape
  core.sys.set_pointer(shape)
end

---------------------------------------------------------------------------
-- Primary selection
---------------------------------------------------------------------------

-- Makes v's region the primary selection. Unless `always`, a region already published is
-- left alone, so another client that took the selection since keeps it.
local function publish(v, always)
  local a, b = v:selection()
  if not a then return end
  local buf = v.buf
  if not always and published.view == v.id and published.a == a and published.b == b
      and published.gen == buf.gen then
    return
  end
  published.view, published.a, published.b, published.gen = v.id, a, b, buf.gen
  core.sys.primary_set(buf.copy_text and buf.copy_text(buf, a, b) or buf:read(a, b - a))
end

hooks.add("post_command", function()
  local v = view.current()
  if v and v.mark_active then publish(v) end
end)

-- v, pos: where a middle click landed; the current view and point when run by name.
commands.define("mouse_yank_primary", function(v, pos)
  v = v or view.current()
  local text = core.sys.primary_get()
  if text == "" then return echo.error("No selection is available") end
  local start = pos or v:point()
  local narrow = package.loaded.narrow
  if narrow and narrow.active and narrow.active(v.buf) then
    local lo, hi = narrow.bounds(v.buf)
    if start < lo or start > hi then
      return echo.error("Text is outside the narrowed part")
    end
  end
  v:set_point(edit.insert(v.buf, start, text))
  v:set_mark(start)
  v:deactivate_mark()
end, "Insert the primary selection at point")

---------------------------------------------------------------------------
-- Buttons
---------------------------------------------------------------------------

local function blank(ch) return ch == " " or ch == "\t" end

-- The word (run of blanks, or character) at pos for unit 2, its line for unit 3.
local function unit_bounds(unit, buf, pos)
  local len = buf:len()
  if unit == 3 then
    local line = buf:byte_to_line(pos)
    return buf:line_to_byte(line), line + 1 < buf:line_count() and buf:line_to_byte(line + 1) or len
  end
  if pos >= len then return len, len end
  local start, finish = pos, buf:next_char(pos)
  local ch = buf:read(start, finish - start)
  local word_char = config.word_char
  local same = word_char(ch) and word_char or blank(ch) and blank
  if same then
    while start > 0 do
      local p = buf:prev_char(start)
      if not same(buf:read(p, start - p)) then break end
      start = p
    end
    while finish < len do
      local n = buf:next_char(finish)
      if not same(buf:read(finish, n - finish)) then break end
      finish = n
    end
  end
  return start, finish
end

-- 1, 2 or 3: the unit a left press selects.
local function count_click(v, ev)
  local again = ev.time_ms - click.time <= vars.get("double_click_time")
    and math.abs(ev.x - click.x) <= core.ui.scale_px(CLICK_SLOP) and math.abs(ev.y - click.y) <= core.ui.scale_px(CLICK_SLOP)
    and click.view == v.id and click.buf == v.buf
  click.count = again and click.count % 3 + 1 or 1
  click.time, click.x, click.y, click.view, click.buf = ev.time_ms, ev.x, ev.y, v.id, v.buf
  return click.count
end

local function select_units(v, mark, point, unit)
  v:set_mark(mark, true)
  v:set_point(point)
  -- A line's end is the start of the next one, maybe just below the window: following it
  -- there would move the text from under the pointer.
  if unit == 3 then v.follow = false end
end

-- A press on a terminal that is typed into only selects its window. Once the pointer moves, or at
-- a double click, there is something to select: cub takes over, on the text that was on screen.
local waiting = nil -- { win, ev } of such a press

local function read_terminal(win)
  terminal.set_typing(win.view.buf, false)
  win.view:sync()
end

-- Places point (and the region) for a left press in v and begins the drag.
local function press_text(v, win, ev)
  local pos = core.ui.pos_at(v.id, ev.x, ev.y)
  drag = { kind = "text", view = v, buf = v.buf, win = win, unit = 1, from = pos, to = pos,
    x = ev.x, y = ev.y }
  if band(ev.mods, MOD_SHIFT) ~= 0 then
    click.time = -math.huge
    local anchor = v.mark_active and v:raw_mark() or v:point()
    drag.from, drag.to = anchor, anchor
    v:set_point(pos, { extend = true })
    return
  end
  drag.unit = count_click(v, ev)
  if drag.unit == 1 then
    v:deactivate_mark()
    v:set_point(pos)
    return
  end
  drag.from, drag.to = unit_bounds(drag.unit, v.buf, drag.unit == 2 and char_pos(v, ev.x, ev.y) or pos)
  select_units(v, drag.from, drag.to, drag.unit)
end

local function press_scrollbar(win, ev)
  local v = win.view
  local _, _, _, _, thumb_y, thumb_h = core.ui.scrollbar(v.id)
  if ev.y < thumb_y or ev.y >= thumb_y + thumb_h then
    local page = math.max(1, v:visible_lines() - 2)
    v:scroll(ev.y < thumb_y and -page or page)
    return
  end
  drag = { kind = "scrollbar", view = v, win = win, grab = ev.y - thumb_y, x = ev.x, y = ev.y }
end

local function press_divider(split, dir, ev)
  local a = split.a.rect
  local grab
  if dir == "right" then grab = ev.x - (a.x + a.w) else grab = ev.y - (a.y + a.h) end
  drag = { kind = "divider", split = split, dir = dir, grab = grab, x = ev.x, y = ev.y }
end

local function press_left(ev)
  local kind, a, b, target, part = hit(ev.x, ev.y)
  if kind == "tab" then
    require("tabs").select(a)
  elseif kind == "minibuffer" then
    press_text(window.minibuffer_view(), nil, ev)
  elseif kind == "popup" then
    if a then
      drag = { kind = "click", link = { "popup", a }, x = ev.x, y = ev.y }
    end
  elseif kind == "completions" then
    if a then
      drag = { kind = "click", link = { "choose", a, b }, x = ev.x, y = ev.y }
    end
  elseif kind == "scrollbar" then
    press_scrollbar(a, ev)
  elseif kind == "divider" then
    if part == "mode_line" then window.select(target) end
    press_divider(a, b, ev)
  elseif kind == "mode_line" then
    window.select(a)
  elseif kind == "text" then
    local link
    if band(ev.mods, MOD_SHIFT) == 0 then
      local action, first, second = link_at(a, ev.x, ev.y)
      if action then link = { action, first, second, win = a } end
    end
    if link and link[1] == "choose" then
      drag = { kind = "click", link = link, x = ev.x, y = ev.y }
      return
    end
    window.select(a)
    local t = a.view.buf.terminal
    if t and t.typing then
      local again = click.view == a.view.id and ev.time_ms - click.time <= vars.get("double_click_time")
      if not again then
        click.count, click.time, click.x, click.y, click.view, click.buf = 1, ev.time_ms, ev.x, ev.y, a.view.id, a.view.buf
        waiting = { win = a, x = ev.x, y = ev.y, mods = ev.mods, time_ms = ev.time_ms }
        return
      end
      read_terminal(a)
    end
    press_text(a.view, a, ev)
    drag.link = link
  end
end

local function press_middle(ev)
  local kind, a, b = hit(ev.x, ev.y)
  local v
  if kind == "minibuffer" then
    v = window.minibuffer_view()
  elseif kind == "completions" then
    if a then activate({ "choose", a, b }) end
    return
  elseif kind == "popup" then
    return
  elseif kind == "text" then
    local action, first, second = link_at(a, ev.x, ev.y)
    if action then return activate({ action, first, second, win = a }) end
    window.select(a)
    v = a.view
  else
    return
  end
  if v.buf.terminal then
    local text = core.sys.primary_get()
    if text ~= "" then terminal.paste(v.buf, text) end
    return
  end
  commands.run("mouse_yank_primary", v, core.ui.pos_at(v.id, ev.x, ev.y))
end

local function drag_alive()
  if not drag then return false end
  if drag.kind == "text" then
    local shown
    if drag.win then
      shown = not drag.win.deleted
    else
      shown = window.minibuffer_view() == drag.view
    end
    if not shown or drag.view.buf ~= drag.buf then
      drag = nil
      return false
    end
  elseif drag.kind == "scrollbar" and drag.win.deleted then
    drag = nil
    return false
  end
  return true
end

local function move_text(ev)
  local v = drag.view
  local pos = core.ui.pos_at(v.id, ev.x, ev.y)
  if drag.unit == 1 then
    if pos ~= drag.from then v:set_mark(drag.from, true) end
    v:set_point(pos)
    return
  end
  local start, finish = unit_bounds(drag.unit, v.buf,
    drag.unit == 2 and char_pos(v, ev.x, ev.y) or pos)
  -- The anchor unit stays selected whichever side of it the pointer is on.
  if start < drag.from then
    select_units(v, drag.to, start, drag.unit)
  else
    select_units(v, drag.from, math.max(finish, drag.to), drag.unit)
  end
end

local function move_scrollbar(ev)
  local v = drag.view
  local _, _, top, height, thumb_y, thumb_h = core.ui.scrollbar(v.id)
  if not top then return end
  local want = ev.y - drag.grab
  local range = height - thumb_h
  if want == thumb_y or range <= 0 then return end
  want = math.max(0, math.min(range, want - top))

  local narrow = package.loaded.narrow
  local first_line, last_line
  if narrow and narrow.active and narrow.active(v.buf) then
    first_line, last_line = narrow.line_bounds(v.buf)
  else
    first_line, last_line = 0, math.max(0, v.buf:line_count() - 1)
  end
  local line_count = last_line - first_line + 1

  local fold = package.loaded.fold
  local ranges = (fold and fold.ranges) and fold.ranges(v) or nil
  local hidden = 0
  if ranges then
    for i = 1, #ranges do
      local f = ranges[i]
      if f[1] >= first_line and f[1] < last_line then
        local he = math.min(f[2], last_line)
        if he > f[1] then hidden = hidden + (he - f[1]) end
      end
    end
  end

  local vis_total = math.max(1, line_count - hidden)
  local max_scroll = vis_total - v:visible_lines()
  if max_scroll <= 0 then return end
  -- The first unfolded line whose thumb is at `want` or just past it.
  local rel = math.min(max_scroll, math.floor((want * max_scroll + range - 1) / range))
  local target_line = first_line + rel
  if ranges then
    for i = 1, #ranges do
      local f = ranges[i]
      if f[1] >= first_line and f[1] < last_line then
        local hs = f[1] + 1
        local he = math.min(f[2], last_line)
        if hs <= target_line and he >= hs then
          target_line = target_line + (he - hs + 1)
        elseif hs > target_line then
          break
        end
      end
    end
  end
  target_line = math.max(first_line, math.min(target_line, last_line))
  v:set_anchor({ line = target_line, row_byte = 0, y_px = 0 })
  v.follow = false
  v:push()
  hooks.run("view_scrolled", v, 0, 0)
end

local function move_divider(ev)
  local r = drag.split.rect
  local at, size
  if drag.dir == "right" then
    at, size = ev.x - drag.grab - r.x, r.w
  else
    at, size = ev.y - drag.grab - r.y, r.h
  end
  -- The middle of the pixel, so that floor(size * ratio) is `at` again.
  window.set_ratio(drag.split, math.max(0, math.min(1, (at + 0.5) / size)))
end

local function move(ev)
  if waiting then
    local w = waiting
    if math.abs(ev.x - w.x) <= core.ui.scale_px(CLICK_SLOP) and math.abs(ev.y - w.y) <= core.ui.scale_px(CLICK_SLOP) then return end
    waiting = nil
    if w.win.deleted or not w.win.view.buf.terminal then return end
    read_terminal(w.win)
    click.time = -math.huge
    press_text(w.win.view, w.win, w)
  end
  if not drag_alive() then return end
  if math.abs(ev.x - drag.x) > core.ui.scale_px(CLICK_SLOP) or math.abs(ev.y - drag.y) > core.ui.scale_px(CLICK_SLOP) then
    drag.moved = true
  end
  if drag.kind == "text" then
    move_text(ev)
  elseif drag.kind == "scrollbar" then
    move_scrollbar(ev)
  elseif drag.kind == "divider" then
    move_divider(ev)
  end
end

-- Ends the drag; `released` is false when the release never arrived.
local function finish(released)
  if not drag_alive() then return end
  local done = drag
  drag = nil
  if released and done.link and not done.moved then
    activate(done.link)
  elseif done.kind == "text" then
    publish(done.view, true)
  end
end

local function release(ev)
  waiting = nil
  if not drag then return end
  -- The release may be elsewhere than the last motion seen; a click that stayed put must
  -- not select anything, even if the view scrolled under it.
  if drag.moved or ev.x ~= drag.x or ev.y ~= drag.y then move(ev) end
  finish(true)
end

---------------------------------------------------------------------------
-- Events
---------------------------------------------------------------------------

-- Lines (or columns) to scroll for a wheel delta.
local function scroll_steps(delta, per_step)
  local steps = -delta * per_step
  if steps > 0 then return math.ceil(steps) end
  return math.floor(steps)
end

local function scroll(ev)
  local popup = package.loaded.popup
  if popup and popup.contains(ev.x, ev.y) then
    local steps = scroll_steps(ev.dy, vars.get("mouse_wheel_scroll_lines"))
    if steps ~= 0 then popup.scroll(steps) end
    return
  end
  if completion_popup.contains(ev.x, ev.y) then
    local steps = scroll_steps(ev.dy, vars.get("mouse_wheel_scroll_lines"))
    if steps ~= 0 then completion_popup.scroll(steps) end
    return
  end
  if completion_list.contains(ev.x, ev.y) then
    local steps = scroll_steps(ev.dy, vars.get("mouse_wheel_scroll_lines"))
    if steps ~= 0 then completion_list.scroll(steps) end
    return
  end
  local target = M.window_at(ev.x, ev.y)
  local v
  if target and target ~= "minibuffer" then
    v = target.view
  else
    local win = window.current()
    v = win and win.view or view.current()
  end
  if not v then return end
  local per_step = vars.get("mouse_wheel_scroll_lines")
  local lines, cols = scroll_steps(ev.dy, per_step), scroll_steps(ev.dx, per_step)
  if terminal.mouse_wheel(target, lines, ev) then return end
  if band(ev.mods, MOD_SHIFT) ~= 0 and cols == 0 then
    lines, cols = 0, lines
  elseif ev.dy ~= 0 then
    smooth_scroll.wheel(v, ev.dy, per_step)
    lines = 0
  end
  if lines ~= 0 then v:scroll(lines) end
  if cols ~= 0 then v:scroll_columns(cols) end
end

function M.cancel()
  finish(false)
end

function M.hover(ev)
  finish(false)
  update_pointer(ev.x, ev.y)
end

-- Whether the program in the terminal under the pointer takes the event.
local function for_terminal(ev)
  local kind = ev.kind
  if kind == EV.MOUSE_DOWN then
    if minibuffer.active() then return false end
    local what, win = hit(ev.x, ev.y)
    return what == "text" and terminal.mouse_press(win, ev)
  elseif kind == EV.MOUSE_MOVE then
    return terminal.mouse_move(ev)
  elseif kind == EV.MOUSE_UP then
    return terminal.mouse_release(ev)
  end
  return false
end

function M.handle(ev)
  local kind = ev.kind
  if for_terminal(ev) then return end
  if kind == EV.MOUSE_DOWN then
    if ev.button == 1 then
      finish(false)
      press_left(ev)
    elseif ev.button == 2 then
      press_middle(ev)
    end
  elseif kind == EV.MOUSE_UP then
    if ev.button == 1 then
      release(ev)
      update_pointer(ev.x, ev.y)
    end
  elseif kind == EV.MOUSE_MOVE then
    if ev.button == 1 then
      move(ev)
    elseif ev.button == 0 then
      M.hover(ev)
    end
  elseif kind == EV.SCROLL then
    scroll(ev)
  elseif kind == EV.FOCUS then
    if ev.button == 0 then finish(false) end
    terminal.focus(ev.button == 1)
  end
end

return M
