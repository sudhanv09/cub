-- meow: modal editing after github.com/meow-edit/meow, with its QWERTY keys.
--
-- Select first, then act: "w s" kills a word, "x x c" changes two lines. NORMAL runs commands,
-- INSERT (i a I A c) types, Escape goes back. Each buffer has its own state; read-only buffers
-- (Dired, help ...) have none and keep their own keys.
--
-- A selection has a kind (char, word, symbol, line, find, till, visit, thing, join). While it is
-- "expandable", the motion of its kind and the digits extend it; otherwise they start a new one.
--
-- Options: cub.use("meow", { cursor = { normal = "block", insert = "bar" } })
--
-- Not here yet: the keypad (SPC), grab and BEACON, the match count shown on expanding.
--
-- This package uses nothing but the global `cub`.
local T = require "meow.text"

local commands, keymap, modes, edit = cub.commands, cub.keymap, cub.modes, cub.edit
local NORMAL, INSERT = "meow_normal_mode", "meow_insert_mode"

local cursor = { normal = "block", insert = "bar" }
local state = setmetatable({}, { __mode = "k" })   -- view -> { buf, kind, expand, nav, history }
local last_search                                  -- { text, whole = is_word test or nil }

-- ---- states

local function in_state(buf, name) return modes.is_minor_enabled(buf, name) end

local function update_cursor(buf)
  local normal = in_state(buf, NORMAL) and not cub.prompt.active()
  local style = normal and cursor.normal or cursor.insert
  if cub.config.ui.cursor_style ~= style then cub.config.ui.cursor_style = style end
end

local function switch(buf, to)
  modes.disable_minor(buf, to == NORMAL and INSERT or NORMAL)
  modes.enable_minor(buf, to)
  update_cursor(buf)
end

local function ensure_state(buf)
  if not buf then return end
  -- In a prompt the current buffer is the prompt's own, where keys must type.
  if not buf.read_only and not cub.prompt.active() and not in_state(buf, NORMAL) and not in_state(buf, INSERT) then
    modes.enable_minor(buf, NORMAL)
  end
  update_cursor(buf)
end

-- ---- selections

local function current()
  local v = cub.view.current()
  local st = state[v]
  if not st or st.buf ~= v.buf then
    st = { buf = v.buf, history = {} }
    state[v] = st
  end
  if not v:mark() then st.kind, st.expand, st.nav = nil, nil, nil end
  return v, v.buf, st
end

local function cancel(v, st)
  v:deactivate_mark()
  st.kind, st.expand, st.nav = nil, nil, nil
  st.history = {}
end

-- Selects from mark to pos. nav(pos, n) finds the place n further on, for the digits.
local function select(kind, expand, mark, pos, nav)
  local v, _, st = current()
  st.history[#st.history + 1] = { kind = st.kind, expand = st.expand, nav = st.nav, mark = v:mark(), point = v:point() }
  v:set_point(pos)
  v:set_mark(mark, true)
  st.kind, st.expand, st.nav = kind, expand, nav
end

local function backward(v)
  local mark = v:mark()
  return mark ~= nil and v:point() < mark
end

-- The end of the selection to extend from, for going the way of n.
local function ends(v, n)
  local s, e = v:selection()
  if not s then return v:point(), v:point() end
  if n < 0 then return e, s end
  return s, e
end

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

local function word(kind, dir)
  return function()
    local n = commands.numeric_prefix() * dir
    local v, buf, st = current()
    local test = kind == "word" and T.is_word(buf) or T.is_symbol(buf)
    local expand = st.kind == kind and st.expand
    local mark, from = v:point(), v:point()
    if expand then mark, from = ends(v, n) end
    local pos = T.move(buf, from, n, test)
    if pos == from then return end
    if not expand then
      -- Only the last word is selected, without what was skipped to reach it.
      local s, e = T.bounds(buf, pos, test)
      mark = n > 0 and math.max(mark, s) or math.min(mark, e)
    end
    select(kind, expand or false, mark, pos, function(p, count) return T.move(buf, p, count, test) end)
  end
end

local function mark_word(kind)
  return function()
    local v, buf = current()
    local test = kind == "word" and T.is_word(buf) or T.is_symbol(buf)
    local s, e = T.bounds(buf, v:point(), test)
    if not s then return cub.echo.show("No " .. kind .. " here") end
    last_search = { text = buf:read(s, e - s), whole = test }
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

local function line()
  local n = commands.numeric_prefix()
  local v, buf, st = current()
  local nav = line_nav(buf)
  if st.kind == "line" then
    if backward(v) then n = -n end
    select("line", true, v:mark(), nav(v:point(), n), nav)
    return
  end
  local l = buf:byte_to_line(v:point())
  local last = math.max(0, math.min(l + n - (n > 0 and 1 or -1), buf:line_count() - 1))
  if n > 0 then
    select("line", true, T.line_start(buf, l), T.line_end(buf, last), nav)
  else
    select("line", true, T.line_end(buf, l), T.line_start(buf, last), nav)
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
local function find(kind)
  return function()
    local n = commands.numeric_prefix()
    local ch = read_char(kind == "find" and "Find: " or "Till: ")
    if not ch then return end
    local v, buf = current()
    local function nav(pos, count)
      if kind == "till" then -- step over the one it stopped at
        local _, nxt = (count > 0 and T.char_after or T.char_before)(buf, pos)
        if not nxt then return pos end
        pos = nxt
      end
      local s, e = T.find(buf, pos, ch, count)
      if not s then return end
      if kind == "till" then return count > 0 and s or e end
      return count > 0 and e or s
    end
    local pos = nav(v:point(), n)
    if not pos then return cub.echo.show("Not found: " .. ch) end
    select(kind, false, v:point(), pos, nav)
  end
end

local function digit(d)
  return function()
    local v, _, st = current()
    if v:selection() and st.nav and commands.prefix_arg == nil then
      local n = d == 0 and 10 or d
      if backward(v) then n = -n end
      local pos = st.nav(v:point(), n)
      if pos then select(st.kind, true, v:mark(), pos, st.nav) end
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
  local want = last_search
  if not want then return cub.echo.show("Nothing to search for: use w, W or v first") end
  local accept = want.whole and function(s, e)
    local before, after = T.char_before(buf, s), T.char_after(buf, e)
    return not (before and want.whole(before)) and not (after and want.whole(after))
  end
  local s, e = v:selection()
  local from = n > 0 and (e or v:point()) or (s or v:point())
  local fs, fe = T.find(buf, from, want.text, n, accept)
  if not fs then -- around the end
    fs, fe = T.find(buf, n > 0 and 0 or buf:len(), want.text, n > 0 and 1 or -1, accept)
  end
  if not fs then return cub.echo.show("Not found: " .. want.text) end
  if n < 0 then fs, fe = fe, fs end
  select("visit", false, fs, fe)
end

local function search_next()
  local v, buf, st = current()
  local s, e = v:selection()
  if s and (not last_search or buf:read(s, e - s) ~= last_search.text) and st.kind ~= "line" then
    last_search = { text = buf:read(s, e - s) }
  end
  local n = commands.numeric_prefix()
  search(backward(v) and -n or n)
end

local function visit()
  local n = commands.numeric_prefix()
  local text = cub.prompt.read("Visit")
  if not text or text == "" then return end
  last_search = { text = text }
  search(n)
end

local THINGS = "r round, s square, c curly, e symbol, p paragraph, l line, b buffer"

local function thing(part)
  return function()
    local key = read_char(THINGS)
    if not key then return end
    local v, buf = current()
    local pos = v:point()
    local s, e, is, ie = T.thing(buf, pos, key)
    if not s then return cub.echo.show("No such thing here") end
    if part == "inner" then select("thing", false, is, ie)
    elseif part == "bounds" then select("thing", false, s, e)
    elseif part == "start" then select("thing", false, pos, is)
    else select("thing", false, pos, ie) end
  end
end

local function block()
  local v, buf = current()
  local s, e = v:selection()
  local best_s, best_e
  for _, key in ipairs { "r", "s", "c" } do
    local bs, be = T.thing(buf, s or v:point(), key)
    if bs and (not e or (bs < s and be >= e)) and (not best_s or bs > best_s) then best_s, best_e = bs, be end
  end
  if best_s then select("block", true, best_s, best_e) end
end

local function join()
  local v, buf = current()
  local l = buf:byte_to_line(v:point())
  if l == 0 then return end
  local start = T.line_start(buf, l)
  local indent = #buf:read(start, T.line_end(buf, l) - start):match("^[ \t]*")
  local above = l - 1
  while above > 0 and T.line_start(buf, above) == T.line_end(buf, above) do above = above - 1 end
  select("join", false, T.line_end(buf, above), start + indent)
end

-- ---- acting on the selection

-- Whole lines are killed and copied with their newline.
local function with_newline(v, buf, st)
  if st.kind ~= "line" then return end
  if backward(v) then v:set_point(v:point()) end
  local s, e = v:selection()
  if s and not backward(v) and e < buf:len() then v:set_point(e + 1) end
end

local function insert()
  local v, buf, st = current()
  local s = v:selection()
  cancel(v, st)
  if s then v:set_point(s) end
  switch(buf, INSERT)
end

local function append()
  local v, buf, st = current()
  local _, e = v:selection()
  cancel(v, st)
  if e then v:set_point(e) end
  switch(buf, INSERT)
end

local function open_below()
  local v, buf, st = current()
  cancel(v, st)
  v:set_point(T.line_end(buf, buf:byte_to_line(v:point())))
  commands.run("newline_and_indent")
  switch(buf, INSERT)
end

local function open_above()
  local v, buf, st = current()
  cancel(v, st)
  local start = T.line_start(buf, buf:byte_to_line(v:point()))
  local indent = buf:read(start, T.line_end(buf, buf:byte_to_line(start)) - start):match("^[ \t]*")
  edit.insert(buf, start, indent .. "\n")
  v:set_point(start + #indent)
  switch(buf, INSERT)
end

local function change()
  local v, buf, st = current()
  local s, e = v:selection()
  if not s then
    s = v:point()
    local ch, nxt = T.char_after(buf, s)
    e = ch and ch ~= "\n" and nxt or s
  end
  cancel(v, st)
  edit.delete(buf, s, e)
  v:set_point(s)
  switch(buf, INSERT)
end

local function kill()
  local v, buf, st = current()
  if not v:selection() then return commands.run("kill_line") end
  if st.kind == "join" then
    local s, e = v:selection()
    cancel(v, st)
    local after = T.char_after(buf, e)
    local glue = (s == T.line_start(buf, buf:byte_to_line(s)) or after == ")" or after == "\n" or not after) and "" or " "
    edit.replace(buf, s, e, glue)
    v:set_point(s)
    return
  end
  with_newline(v, buf, st)
  commands.run("kill_region")
  cancel(v, st)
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

local function replace()
  local v = current()
  if not v:selection() then return cub.echo.show("No selection") end
  commands.run_after("paste") -- which replaces the selection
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
end

local function pop()
  local v, _, st = current()
  local old = table.remove(st.history)
  if not old then return cancel(v, st) end
  v:set_point(old.point)
  if old.mark then v:set_mark(old.mark, true) else v:deactivate_mark() end
  st.kind, st.expand, st.nav = old.kind, old.expand, old.nav
end

local COMMANDS = {
  { "h", "meow_left", move("backward_char"), "Move left" },
  { "j", "meow_next", move("next_line"), "Move down" },
  { "k", "meow_prev", move("previous_line"), "Move up" },
  { "l", "meow_right", move("forward_char"), "Move right" },
  { "S-h", "meow_left_expand", move("backward_char", true), "Select to the left" },
  { "S-j", "meow_next_expand", move("next_line", true), "Select downwards" },
  { "S-k", "meow_prev_expand", move("previous_line", true), "Select upwards" },
  { "S-l", "meow_right_expand", move("forward_char", true), "Select to the right" },
  { "e", "meow_next_word", word("word", 1), "Select the next word" },
  { "b", "meow_back_word", word("word", -1), "Select the previous word" },
  { "S-e", "meow_next_symbol", word("symbol", 1), "Select the next symbol" },
  { "S-b", "meow_back_symbol", word("symbol", -1), "Select the previous symbol" },
  { "w", "meow_mark_word", mark_word("word"), "Select this word" },
  { "S-w", "meow_mark_symbol", mark_word("symbol"), "Select this symbol" },
  { "x", "meow_line", line, "Select this line, then one more each time" },
  { "f", "meow_find", find("find"), "Select up to and including a character" },
  { "t", "meow_till", find("till"), "Select up to a character" },
  { "n", "meow_search", search_next, "Select the next match" },
  { "v", "meow_visit", visit, "Read a text and select its next match" },
  { ",", "meow_inner_of_thing", thing("inner"), "Select inside a thing" },
  { ".", "meow_bounds_of_thing", thing("bounds"), "Select a whole thing" },
  { "[", "meow_beginning_of_thing", thing("start"), "Select to the start of a thing" },
  { "]", "meow_end_of_thing", thing("end"), "Select to the end of a thing" },
  { "o", "meow_block", block, "Select the brackets around, then the next ones out" },
  { "m", "meow_join", join, "Select the space up to the previous line; s joins them" },
  { "i", "meow_insert", insert, "Insert before the selection" },
  { "a", "meow_append", append, "Insert after the selection" },
  { "S-i", "meow_open_above", open_above, "Insert on a new line above" },
  { "S-a", "meow_open_below", open_below, "Insert on a new line below" },
  { "c", "meow_change", change, "Delete the selection or character and insert" },
  { "s", "meow_kill", kill, "Kill the selection, or to the end of the line" },
  { "y", "meow_save", save, "Copy the selection" },
  { "p", "meow_yank", yank, "Yank" },
  { "r", "meow_replace", replace, "Replace the selection with the last kill" },
  { "u", "meow_undo", undo, "Undo" },
  { ";", "meow_reverse", reverse, "Go to the other end of the selection" },
  { "g", "meow_cancel_selection", function()
    local v, _, st = current()
    cancel(v, st)
  end, "Drop the selection" },
  { "z", "meow_pop_selection", pop, "Go back to the previous selection" },
  { "-", "meow_negative_argument", negative, "The next command goes the other way" },
}

local BUILT_IN = {
  d = "delete_forward", ["S-d"] = "delete_backward", ["S-u"] = "undo", ["S-q"] = "goto_line",
  ["S-x"] = "goto_line", ["'"] = "repeat",
}

local function nothing() keymap.ding() end

local function normal_map()
  local map = keymap.new()
  -- A letter without a command must not type itself.
  for c = 33, 126 do
    local ch = string.char(c)
    keymap.bind(map, ch:match("%u") and "S-" .. ch:lower() or ch, nothing)
  end
  keymap.bind(map, "space", nothing)
  keymap.bind(map, "escape", "meow_cancel_selection")
  for _, c in ipairs(COMMANDS) do
    cub.command(c[2], c[3], c[4])
    keymap.bind(map, c[1], c[2])
  end
  for d = 0, 9 do
    cub.command("meow_expand_" .. d, digit(d), "Extend the selection " .. (d == 0 and 10 or d) .. " times, or a count")
    keymap.bind(map, tostring(d), "meow_expand_" .. d)
  end
  for key, command in pairs(BUILT_IN) do keymap.bind(map, key, command) end
  return map
end

return {
  doc = "Modal editing: select, then act",
  setup = function(_, opts)
    for name, style in pairs(opts.cursor or {}) do cursor[name] = style end

    cub.command("meow_insert_exit", function()
      switch(cub.buffer.current(), NORMAL)
    end, "Back to NORMAL")
    local insert_map = keymap.new()
    keymap.bind(insert_map, "escape", "meow_insert_exit")

    modes.define_minor(NORMAL, { lighter = "Normal", keymap = normal_map(), doc = "Meow: keys are commands" })
    modes.define_minor(INSERT, { lighter = "Insert", keymap = insert_map, doc = "Meow: keys type" })

    -- Buffers made without a file run no buffer_opened hook, so the state is also given here.
    cub.hook("post_command", function() ensure_state(cub.buffer.current()) end)
    cub.hook("buffer_opened", ensure_state)
    ensure_state(cub.buffer.current())
  end,
}
