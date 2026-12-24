-- meow.commands: what the keys of NORMAL do. define() registers them as meow_* commands.
local S = require "meow.state"
local T = require "meow.text"

local commands, keymap, edit = cub.commands, cub.keymap, cub.edit
local current, select, cancel, backward = S.current, S.select, S.cancel, S.backward

local M = { query = nil } -- the last search: see meow.text

-- ---- motions

local function move(command, expand)
  return function()
    local v, _, st = current()
    if expand then
      if st.kind ~= "char" then select("char", true, v:mark() or v:point(), v:point()) end
    elseif st.kind ~= "char" then
      cancel(v, st)
    end
    commands.run(command)
  end
end

local function test_of(kind, buf) return kind == "word" and T.is_word(buf) or T.is_symbol(buf) end

local function word(kind, dir)
  return function()
    local n = commands.numeric_prefix() * dir
    local v, buf, st = current()
    local test = test_of(kind, buf)
    local expand = st.kind == kind and st.expand
    local mark, from = v:point(), v:point()
    local s, e = v:selection()
    if expand and s then
      if n > 0 then mark, from = s, e else mark, from = e, s end
    end
    local pos = T.move(buf, from, n, test)
    if pos == from then return end
    if not expand then
      -- Only the last word is selected, without what was skipped to reach it.
      local ws, we = T.bounds(buf, pos, test)
      mark = n > 0 and math.max(mark, ws) or math.min(mark, we)
    end
    select(kind, expand or false, mark, pos, function(p, count) return T.move(buf, p, count, test) end)
  end
end

local function mark_word(kind)
  return function()
    local v, buf = current()
    local test = test_of(kind, buf)
    local s, e = T.bounds(buf, v:point(), test)
    if not s then return cub.echo.show("No " .. kind .. " here") end
    M.query = { text = buf:read(s, e - s), plain = true, whole = test }
    if commands.numeric_prefix() < 0 then s, e = e, s end
    select(kind, true, s, e, function(p, count) return T.move(buf, p, count, test) end)
  end
end

local function line_nav(buf)
  return function(pos, n)
    local line = math.max(0, math.min(buf:byte_to_line(pos) + n, buf:line_count() - 1))
    return n > 0 and T.line_end(buf, line) or T.line_start(buf, line)
  end
end

local function line(expand)
  return function()
    local n = commands.numeric_prefix()
    local v, buf, st = current()
    local nav = line_nav(buf)
    if v:mark() and (st.kind == "line" or expand) then
      if backward(v) then n = -n end
      return select("line", true, v:mark(), nav(v:point(), n), nav)
    end
    local l = buf:byte_to_line(v:point())
    local last = math.max(0, math.min(l + n - (n > 0 and 1 or -1), buf:line_count() - 1))
    if n > 0 then
      select("line", true, T.line_start(buf, l), T.line_end(buf, last), nav)
    else
      select("line", true, T.line_end(buf, l), T.line_start(buf, last), nav)
    end
  end
end

local NAMED = { space = " ", enter = "\n", tab = "\t" }

local function read_char(label)
  cub.echo.show(label)
  local key = keymap.read_key()
  cub.echo.show("")
  if not key or key == "escape" then return end
  local upper = key:match("^S%-(%l)$")
  local ch = NAMED[key] or (upper and upper:upper()) or key
  if ch:match("^[%z\1-\127\194-\244][\128-\191]*$") then return ch end
end

-- f selects up to and including the character, t stops short of it.
local function find(kind, expand)
  return function()
    local n = commands.numeric_prefix()
    local ch = read_char(kind == "find" and "Find: " or "Till: ")
    if not ch then return end
    local v, buf = current()
    local query = { text = ch, plain = true }
    local function nav(pos, count)
      if kind == "till" then -- step over the one it stopped at
        local _, nxt = (count > 0 and T.char_after or T.char_before)(buf, pos)
        if not nxt then return end
        pos = nxt
      end
      local s, e = T.find(buf, pos, query, count)
      if not s then return end
      if (kind == "till") == (count > 0) then return s end
      return e
    end
    local pos = nav(v:point(), n)
    if not pos then return cub.echo.show("Not found: " .. ch) end
    local mark = v:point()
    local s, e = v:selection()
    if expand and s then mark = pos > mark and s or e end
    select(kind, false, mark, pos, nav).ch = ch
  end
end

local function digit(d)
  return function()
    local v, _, st = current()
    if v:selection() and commands.prefix_arg == nil then
      if not st.nav then return end -- nothing to extend by; not a count, as in meow
      local n = d == 0 and 10 or d
      if backward(v) then n = -n end
      local pos, step = v:point(), n > 0 and 1 or -1
      for _ = 1, math.abs(n) do pos = st.nav(pos, step) or pos end
      select(st.kind, true, v:mark(), pos, st.nav)
      return
    end
    local arg = commands.prefix_arg
    if arg == "-" then arg = -d
    elseif type(arg) == "number" then arg = arg * 10 + (arg < 0 and -d or d)
    else arg = d end
    commands.set_prefix_arg(arg)
    commands.keep_prefix()
  end
end

local function negative()
  commands.set_prefix_arg("-")
  commands.keep_prefix()
end

-- ---- search and things

local function search(n)
  local v, buf = current()
  local query = M.query
  if not query then return cub.echo.show("Nothing to search for: use w, W or v first") end
  local s, e = v:selection()
  local fs, fe = T.find(buf, n > 0 and (e or v:point()) or (s or v:point()), query, n)
  if not fs then -- around the end
    fs, fe = T.find(buf, n > 0 and 0 or buf:len(), query, n > 0 and 1 or -1)
  end
  if not fs then
    cub.echo.show("Not found: " .. query.text)
    return false
  end
  if n < 0 then fs, fe = fe, fs end
  select("visit", false, fs, fe)
  return true
end

local function search_next()
  local v, buf, st = current()
  local s, e = v:selection()
  if s and st.kind ~= "line" then
    local text = buf:read(s, e - s)
    local ms, me = nil, nil
    if M.query then ms, me = T.find(buf, s, M.query, 1) end
    if ms ~= s or me ~= e then M.query = { text = text, plain = true } end
  end
  local n = commands.numeric_prefix()
  search(backward(v) and -n or n)
end

-- Reads a word of the buffer, or any text; text found nowhere is tried as a Lua pattern.
local function visit()
  local n = commands.numeric_prefix()
  local _, buf = current()
  local words, seen = {}, {}
  local text = buf:text()
  for name in text:gmatch("[%w_\128-\255][%w_\128-\255-]*") do
    if not seen[name] then
      seen[name] = true
      words[#words + 1] = name
    end
  end
  local input = cub.prompt.read(n < 0 and "Visit backward" or "Visit", {
    source = cub.sources.names(function() return words end),
  })
  if not input or input == "" then return end
  local plain = text:find(input, 1, true) ~= nil
  if not plain and not pcall(string.find, "", input) then
    return cub.echo.show("Not found: " .. input)
  end
  M.query = { text = input, plain = plain, whole = seen[input] and T.is_symbol(buf) or nil }
  search(n)
end

local function thing(part)
  return function()
    local key = read_char(T.THINGS)
    if not key then return end
    local v = current()
    local pos = v:point()
    local s, e, is, ie = T.thing(v, pos, key)
    if not s then return cub.echo.show("No such thing here") end
    if part == "inner" then select("transient", false, is, ie)
    elseif part == "bounds" then select("transient", false, e, s) -- point at the start, as in meow
    elseif part == "start" then select("transient", false, pos, is)
    else select("transient", false, pos, ie) end
  end
end

local function block_nav(buf)
  return function(pos, n)
    local s, e, where = T.next_block(buf, pos, n < 0)
    if where == "next" then return n < 0 and s or e end
  end
end

local function block()
  local v, buf = current()
  local back = backward(v) ~= (commands.numeric_prefix() < 0)
  local s, e, where = T.next_block(buf, v:point(), back)
  if v:selection() and where == "next" then s, e = T.around(buf, v:point()) end
  if not s then return cub.echo.show("No brackets here") end
  if back then s, e = e, s end
  select("block", true, s, e, block_nav(buf))
end

local function to_block()
  local v, buf, st = current()
  local back = (st.kind == "block" and backward(v)) or commands.numeric_prefix() < 0
  local s, e, where = T.next_block(buf, v:point(), back)
  if where ~= "next" then return cub.echo.show("No brackets ahead") end
  local mark = v:point()
  local ss, se = v:selection()
  if ss then mark = back and se or ss end
  select("block", true, mark, back and s or e, block_nav(buf))
end

local function is_space(ch) return ch:match("^%s$") ~= nil end

local function spaces(buf, pos, step)
  while true do
    local ch, nxt = step(buf, pos)
    if not ch or not is_space(ch) then return pos end
    pos = nxt
  end
end

-- m selects up to the line above, "- m" down to the line below, m again (or C-u m) both.
local function join()
  local v, buf, st = current()
  local pos = v:point()
  local l = buf:byte_to_line(pos)
  if st.kind == "join" or type(commands.prefix_arg) == "table" then
    select("join", true, spaces(buf, pos, T.char_before), spaces(buf, pos, T.char_after))
  elseif commands.numeric_prefix() < 0 then
    local s = T.line_end(buf, l)
    select("join", true, s, spaces(buf, s, T.char_after))
  else
    select("join", true, spaces(buf, T.line_start(buf, l), T.char_before), T.indentation(buf, l))
  end
end

-- ---- acting on the selection. These are also run by meow.beacon at every cursor.

function M.insert()
  local v, buf, st = current()
  local s = v:selection()
  cancel(v, st)
  if s then v:set_point(s) end
  S.switch(buf, S.INSERT)
end

function M.append()
  local v, buf, st = current()
  local _, e = v:selection()
  cancel(v, st)
  if e then v:set_point(e) end
  S.switch(buf, S.INSERT)
end

local function open_below()
  local v, buf, st = current()
  cancel(v, st)
  v:set_point(T.line_end(buf, buf:byte_to_line(v:point())))
  commands.run("newline_and_indent")
  S.switch(buf, S.INSERT)
end

local function open_above()
  local v, buf, st = current()
  cancel(v, st)
  local l = buf:byte_to_line(v:point())
  local start = T.line_start(buf, l)
  local indent = buf:read(start, T.indentation(buf, l) - start)
  edit.insert(buf, start, indent .. "\n")
  v:set_point(start + #indent)
  S.switch(buf, S.INSERT)
end

local function change(save)
  return function()
    local v, buf, st = current()
    local s, e = v:selection()
    if not s then
      s = v:point()
      local _, nxt = T.char_after(buf, s)
      e = nxt or s
    end
    if save then cub.kill.kill(buf:read(s, e - s)) end
    cancel(v, st)
    edit.delete(buf, s, e)
    v:set_point(s)
    S.switch(buf, S.INSERT)
  end
end

M.change, M.change_save = change(false), change(true)

-- Whole lines are killed, deleted and copied with their newline.
local function with_newline(v, buf, st)
  if st.kind ~= "line" or backward(v) then return end
  local _, e = v:selection()
  if e and e < buf:len() then v:set_point(e + 1) end
end

local function join_lines(v, buf, st)
  local s, e = v:selection()
  cancel(v, st)
  local after = T.char_after(buf, e)
  local tight = s == T.line_start(buf, buf:byte_to_line(s)) or after == ")" or after == "\n" or not after
  edit.replace(buf, s, e, tight and "" or " ")
  v:set_point(s)
end

function M.kill()
  local v, buf, st = current()
  if not v:selection() then return commands.run("kill_line") end
  if st.kind == "join" then return join_lines(v, buf, st) end
  with_newline(v, buf, st)
  commands.run("kill_region")
  cancel(v, st)
end

-- As kill, but leaves the kill ring alone.
function M.delete_selection()
  local v, buf, st = current()
  if st.kind == "join" then return join_lines(v, buf, st) end
  with_newline(v, buf, st)
  local s, e = v:selection()
  cancel(v, st)
  if s then
    edit.delete(buf, s, e)
    v:set_point(s)
  end
end

-- Characters only: s and c act on the selection.
local function delete(command)
  return function()
    local v, _, st = current()
    cancel(v, st)
    commands.run(command)
  end
end

local function save()
  local v, buf, st = current()
  if not v:selection() then return cub.echo.show("No selection") end
  with_newline(v, buf, st)
  commands.run("copy_region")
  cancel(v, st)
end

-- Run as commands of their own, so that M-y works after p and undo in region after U.
local function yank()
  local v, _, st = current()
  cancel(v, st)
  commands.run_after("paste")
end

function M.replace()
  local v, buf, st = current()
  local s, e = v:selection()
  if not s then return cub.echo.show("No selection") end
  local text = cub.kill.newest()
  if not text then return cub.echo.show("Kill ring is empty") end
  cancel(v, st)
  v:set_point(edit.replace(buf, s, e, (text:gsub("\n+$", ""))))
end

local function undo()
  local v, _, st = current()
  cancel(v, st)
  commands.run_after("undo")
end

local function reverse()
  local v = current()
  local mark, point = v:mark(), v:point()
  if not mark then return end
  v:set_point(mark)
  v:set_mark(point, true)
  S.show_hints()
end

local function quit()
  if #cub.window.list() > 1 then commands.run("quit_window") else commands.run("previous_buffer") end
end

-- ---- grab: a second selection that stays while point moves on

local grab = nil -- { buf, s, e }: markers; e is nil when only a place is left

local function drop_grab()
  if not grab then return end
  cub.decor.clear(grab.buf, "meow_grab")
  edit.release(grab.s)
  if grab.e then edit.release(grab.e) end
  grab = nil
end

local function set_grab(buf, s, e)
  drop_grab()
  grab = { buf = buf, s = edit.marker(buf, s), e = e and edit.marker(buf, e, true) or nil }
end

-- The grabbed range of buf, or nil.
function M.grabbed(buf)
  if grab and grab.buf == buf and buf.alive and grab.e and grab.s.pos < grab.e.pos then
    return grab.s.pos, grab.e.pos
  end
end

-- Edits drop the drawing where they touch it, so it is set again after every command.
function M.draw_grab()
  if not grab or not grab.buf.alive then return end
  local s, e = M.grabbed(grab.buf)
  cub.decor.set(grab.buf, "meow_grab", s and { { start = s, finish = e, face = "meow_grab" } } or {}, { priority = -1 })
end

local function grab_selection()
  local v, buf, st = current()
  local s, e = v:selection()
  if s then set_grab(buf, s, e) else drop_grab() end
  cancel(v, st)
end

-- Puts text in place of the grab; only its place is kept.
local function replace_grab(text)
  local buf, s = grab.buf, grab.s.pos
  local e = grab.e and grab.e.pos or s
  edit.replace(buf, s, e, text)
end

local function swap_grab()
  if not grab or not grab.buf.alive then return cub.echo.show("Nothing is grabbed") end
  local v, buf, st = current()
  local s, e = v:selection()
  s, e = s or v:point(), e or v:point()
  local gs, ge = grab.s.pos, grab.e and grab.e.pos or grab.s.pos
  if grab.buf == buf and s < ge and gs < e then return cub.echo.show("The selection overlaps the grab") end
  local text = buf:read(s, e - s)
  local grabbed = grab.buf:read(gs, ge - gs)
  cancel(v, st)
  local here = edit.marker(buf, s)
  replace_grab(text)
  local at = here.pos
  -- The grab's end sat where the selection starts: what was put there is before the selection.
  if grab.buf == buf and ge == s then at = gs + #text end
  edit.release(here)
  local after = edit.replace(buf, at, at + #text, grabbed)
  v:set_point(after)
  set_grab(buf, after)
end

local function sync_grab()
  if not grab or not grab.buf.alive then return cub.echo.show("Nothing is grabbed") end
  local v, buf, st = current()
  local s, e = v:selection()
  if not s then return cub.echo.show("No selection") end
  if M.grabbed(buf) and s < grab.e.pos and grab.s.pos < e then
    return cub.echo.show("The selection overlaps the grab")
  end
  replace_grab(buf:read(s, e - s))
  cancel(v, st)
  set_grab(buf, v:point())
end

local function pop_grab()
  if not grab or not grab.buf.alive then return cub.echo.show("Nothing is grabbed") end
  local buf, s, e = grab.buf, grab.s.pos, grab.e and grab.e.pos
  if buf ~= cub.buffer.current() then cub.window.set_buffer(cub.window.current(), buf) end
  local v = cub.view.current()
  if e and s < e then select("transient", false, s, e) else v:set_point(s) end
  set_grab(buf, v:point())
end

local function pop()
  local v, _, st = current()
  local old = table.remove(st.history)
  if not old then
    if v:selection() then return cancel(v, st) end
    return pop_grab()
  end
  v:set_point(old.point)
  if old.mark then v:set_mark(old.mark, true) else v:deactivate_mark() end
  st.kind, st.expand, st.nav = old.kind, old.expand, old.nav
  S.show_hints()
end

local LIST = {
  { "meow_left", move("backward_char"), "Move left" },
  { "meow_right", move("forward_char"), "Move right" },
  { "meow_next", move("next_line"), "Move down" },
  { "meow_prev", move("previous_line"), "Move up" },
  { "meow_left_expand", move("backward_char", true), "Select to the left" },
  { "meow_right_expand", move("forward_char", true), "Select to the right" },
  { "meow_next_expand", move("next_line", true), "Select downwards" },
  { "meow_prev_expand", move("previous_line", true), "Select upwards" },
  { "meow_next_word", word("word", 1), "Select the next word" },
  { "meow_back_word", word("word", -1), "Select the previous word" },
  { "meow_next_symbol", word("symbol", 1), "Select the next symbol" },
  { "meow_back_symbol", word("symbol", -1), "Select the previous symbol" },
  { "meow_mark_word", mark_word("word"), "Select this word" },
  { "meow_mark_symbol", mark_word("symbol"), "Select this symbol" },
  { "meow_line", line(false), "Select this line, then one more each time" },
  { "meow_line_expand", line(true), "Extend the selection by a line" },
  { "meow_goto_line", function()
    commands.run("goto_line")
    local v, _, st = current()
    cancel(v, st)
    line(false)()
  end, "Go to a line and select it" },
  { "meow_find", find("find"), "Select up to and including a character" },
  { "meow_find_expand", find("find", true), "Extend the selection to a character" },
  { "meow_till", find("till"), "Select up to a character" },
  { "meow_till_expand", find("till", true), "Extend the selection up to a character" },
  { "meow_search", search_next, "Select the next match" },
  { "meow_visit", visit, "Read a text and select its next match" },
  { "meow_inner_of_thing", thing("inner"), "Select inside a thing" },
  { "meow_bounds_of_thing", thing("bounds"), "Select a whole thing" },
  { "meow_beginning_of_thing", thing("start"), "Select to the start of a thing" },
  { "meow_end_of_thing", thing("end"), "Select to the end of a thing" },
  { "meow_block", block, "Select the next brackets, then the ones around" },
  { "meow_to_block", to_block, "Select to the end of the next brackets" },
  { "meow_join", join, "Select the space between two lines; killing it joins them" },
  { "meow_insert", M.insert, "Insert before the selection" },
  { "meow_append", M.append, "Insert after the selection" },
  { "meow_open_above", open_above, "Insert on a new line above" },
  { "meow_open_below", open_below, "Insert on a new line below" },
  { "meow_change", M.change, "Delete the selection or character and insert" },
  { "meow_change_save", M.change_save, "Kill the selection and insert" },
  { "meow_kill", M.kill, "Kill the selection, or to the end of the line" },
  { "meow_delete", delete("delete_forward"), "Delete the next character" },
  { "meow_backward_delete", delete("delete_backward"), "Delete the previous character" },
  { "meow_save", save, "Copy the selection" },
  { "meow_yank", yank, "Yank" },
  { "meow_replace", M.replace, "Replace the selection with the last kill" },
  { "meow_undo", undo, "Undo" },
  { "meow_undo_in_selection", function() commands.run_after("undo") end, "Undo the last change inside the selection" },
  { "meow_reverse", reverse, "Go to the other end of the selection" },
  { "meow_cancel_selection", function()
    local v, _, st = current()
    cancel(v, st)
  end, "Drop the selection" },
  { "meow_pop_selection", pop, "Go back to the previous selection, or to the grab" },
  { "meow_grab", grab_selection, "Grab the selection; without one, drop the grab" },
  { "meow_swap_grab", swap_grab, "Exchange the selection and the grab" },
  { "meow_sync_grab", sync_grab, "Copy the selection over the grab" },
  { "meow_pop_grab", pop_grab, "Go back to the grab and select it" },
  { "meow_quit", quit, "Close the window, or go to the previous buffer when it is the only one" },
  { "meow_negative_argument", negative, "The next command goes the other way" },
}

function M.define()
  for _, c in ipairs(LIST) do cub.command(c[1], c[2], c[3]) end
  for d = 0, 9 do
    cub.command("meow_expand_" .. d, digit(d), "Extend the selection " .. (d == 0 and 10 or d) .. " times, or a count")
  end
end

return M
