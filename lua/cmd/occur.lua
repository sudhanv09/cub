-- cmd.occur: *Occur* and line filtering commands.
--
-- Queries are literal text by default, with the same smart-case rule as isearch (a query
-- with no uppercase ASCII letter matches case-insensitively); with a prefix argument (C-u)
-- the query is a Lua pattern matched per line. Literal queries treat pattern characters such
-- as "-", "." and "(" as plain text.
--
-- *Occur* lists `line: text` for every matching line of the source buffer, with the matches
-- highlighted (face match, decor namespace "occur" on the *Occur* buffer). Each match is
-- tracked with an edit marker in the source buffer, so entries keep jumping correctly after
-- edits above them. occur-mode (read-only): RET visits the match in the source buffer in
-- another window, n / p move to the next / previous entry (wrapping), g reruns the same
-- query in the same mode and q closes the window.
--
-- Commands (M-s o binds occur; flush/keep/count are M-x commands)
--   occur           prompt "List lines matching" (C-u: "List lines matching pattern") and
--                   fill/show *Occur*
--   occur_visit     RET   jump to the match of the current entry in its source buffer
--   occur_next / occur_prev   n / p   move between entries
--   occur_rerun     g     search the source buffer again with the same query and mode
--   occur_quit      q     undo the *Occur* window (window.quit_window)
--   flush_lines     delete lines matching the query (C-u: pattern) from point to the end of
--                   the buffer, or inside the active region; one undo step
--   keep_lines      delete lines not matching the query in the same range; one undo step;
--                   when no line matches, asks for confirmation before deleting everything
--   count_matches   echo the number of non-overlapping matches in the same range
local commands = require "commands"
local keymap = require "keymap"
local modes = require "modes"
local buffer = require "buffer"
local view = require "view"
local edit = require "edit"
local undo = require "undo"
local decor = require "decor"
local echo = require "echo"
local prompt = require "prompt"
local window = require "window"
local search = require "cmd.search"

local M = {}

local OCCUR_BUF_NAME = "*Occur*"

local function is_cont(text, off)
  if off < 0 or off >= #text then return false end
  local b = text:byte(off + 1)
  return b >= 0x80 and b <= 0xBF
end

local function char_len_at(text, off)
  local b = text:byte(off + 1)
  if not b then return 1 end
  if b >= 0xF0 then return 4 elseif b >= 0xE0 then return 3 elseif b >= 0xC0 then return 2 end
  return 1
end

local function snap_boundary(text, off)
  local n = #text
  while off < n and is_cont(text, off) do off = off + 1 end
  return off
end

local function ascii_lower(s)
  return (s:gsub("[A-Z]", string.lower))
end

-- Non-overlapping matches of query in one line, as { start, finish } byte offsets
-- (0-based, finish exclusive). Literal queries use smart case; pattern_mode uses Lua
-- patterns with UTF-8 safe boundaries. Returns list, err.
local function line_matches(text, query, pattern_mode)
  local list = {}
  if query == "" then return list end
  if not pattern_mode then
    local case_fold = not query:find("%u")
    local hay = case_fold and ascii_lower(text) or text
    local needle = case_fold and ascii_lower(query) or query
    local n = #text
    local cur = 0
    while cur <= n do
      local s, e = string.find(hay, needle, cur + 1, true)
      if not s then break end
      local start0 = s - 1
      list[#list + 1] = { start = start0, finish = e }
      if e <= cur then break end
      cur = e
    end
    return list
  end
  local cur = 0
  local n = #text
  while cur <= n do
    if is_cont(text, cur) then
      cur = snap_boundary(text, cur)
    else
      local ok, s, e = pcall(string.find, text, query, cur + 1)
      if not ok then return nil, s end
      if not s then break end
      local start0, finish0 = s - 1, e
      if is_cont(text, start0) then
        local nxt = snap_boundary(text, start0)
        if nxt <= start0 then nxt = start0 + 1 end
        cur = nxt
      else
        if finish0 > start0 and finish0 < n and is_cont(text, finish0) then
          finish0 = snap_boundary(text, finish0)
        end
        list[#list + 1] = { start = start0, finish = finish0 }
        if finish0 > start0 then
          cur = finish0
        elseif start0 >= n then
          break
        else
          cur = start0 + char_len_at(text, start0)
        end
      end
    end
  end
  return list
end

local function release_entries(buf)
  local entries = buf._occur_entries
  if not entries then return end
  for _, entry in pairs(entries) do
    for _, mt in ipairs(entry.matches) do
      if mt.marker then edit.release(mt.marker) end
    end
  end
  buf._occur_entries = nil
end

-- Scans the source buffer line by line and fills occur_buf with entries, markers and spans.
-- Returns the number of matching lines.
local function fill_occur(occur_buf, source, query, pattern_mode)
  release_entries(occur_buf)
  local parts, spans, entries = {}, {}, {}
  local pos = 0
  local occur_line = 0
  local line_count = source:line_count()
  for line = 0, line_count - 1 do
    local ls = source:line_to_byte(line)
    local le = select(2, source:line_bounds(line))
    local text = source:read(ls, le - ls)
    local matches, err = line_matches(text, query, pattern_mode)
    if not matches then
      echo.error("Invalid pattern: " .. tostring(err))
      break
    end
    if #matches > 0 then
      local line_no = line + 1
      local prefix = tostring(line_no) .. ":"
      local out_line = prefix .. text
      local entry = {
        prefix_len = #prefix,
        matches = {},
      }
      for i, mt in ipairs(matches) do
        local marker = edit.marker(source, ls + mt.start)
        entry.matches[i] = {
          rel = mt.start,
          len = mt.finish - mt.start,
          marker = marker,
        }
        if mt.finish > mt.start then
          spans[#spans + 1] = {
            start = pos + #prefix + mt.start,
            finish = pos + #prefix + mt.finish,
            face = "match",
          }
        end
      end
      entries[occur_line] = entry
      occur_line = occur_line + 1
      parts[#parts + 1] = out_line
      pos = pos + #out_line + 1
    end
  end
  local text = #parts > 0 and (table.concat(parts, "\n") .. "\n") or ""
  buffer.with_writable(occur_buf, function()
    edit.replace(occur_buf, 0, occur_buf:len(), text, { undo = false })
  end)
  undo.reset(occur_buf)
  decor.set(occur_buf, "occur", spans)
  occur_buf._occur_entries = entries
  return #parts
end

local function show_occur_buffer(buf)
  local target_win = window.display_buffer(buf, { select = true })
  if target_win and target_win.view then
    target_win.view:set_point(0)
  end
  return target_win
end

local function get_occur_buffer(source, query, pattern_mode)
  local occur_buf = buffer.get_or_create(OCCUR_BUF_NAME, { special = true, read_only = true })
  occur_buf.special = true
  occur_buf.read_only = true
  if occur_buf.major_mode ~= "occur-mode" then
    modes.set_major(occur_buf, "occur-mode")
  end
  occur_buf._occur_source = source
  occur_buf._occur_pattern = query
  occur_buf._occur_pattern_mode = pattern_mode and true or false
  return occur_buf
end

commands.define("occur", function()
  local src = buffer.current()
  if src and src.major_mode == "occur-mode" and src._occur_source and src._occur_source.alive then
    src = src._occur_source
  end
  if not src or not src.alive then return end
  local pattern_mode = commands.prefix_arg ~= nil
  local label = pattern_mode and "List lines matching pattern" or "List lines matching"
  local query = search.read_query(label, pattern_mode)
  if query == nil or query == "" then return end
  if not src.alive then return end
  local had_occur = buffer.get(OCCUR_BUF_NAME) ~= nil
  local occur_buf = get_occur_buffer(src, query, pattern_mode)
  local probe = fill_occur(occur_buf, src, query, pattern_mode)
  if probe == 0 then
    if not had_occur then buffer.kill(occur_buf) end
    echo.show("No matches")
    return
  end
  local was_shown = false
  for _, w in ipairs(window.list()) do
    if w.view.buf == occur_buf then was_shown = true; break end
  end
  if not was_shown then
    show_occur_buffer(occur_buf)
  elseif buffer.current() ~= occur_buf then
    for _, w in ipairs(window.list()) do
      if w.view.buf == occur_buf then window.select(w); break end
    end
  end
  echo.show(probe .. (probe == 1 and " match" or " matches"))
end, "Show lines matching a Lua pattern in *Occur*")

commands.define("occur_visit", function()
  local obuf, v = buffer.current(), view.current()
  if not obuf or obuf.major_mode ~= "occur-mode" or not v or v.buf ~= obuf then return end
  local src = obuf._occur_source
  if not src or not src.alive then
    echo.show("Source buffer is gone")
    return
  end
  local line = obuf:byte_to_line(v:point())
  local entry = obuf._occur_entries and obuf._occur_entries[line]
  if not entry or #entry.matches == 0 then
    echo.show("No occurrence on this line")
    return
  end
  local offset = v:point() - obuf:line_to_byte(line) - entry.prefix_len
  if offset < 0 then offset = 0 end
  local chosen
  for _, mt in ipairs(entry.matches) do
    if offset >= mt.rel and offset < mt.rel + math.max(mt.len, 1) then
      chosen = mt
      break
    end
  end
  if not chosen then
    for _, mt in ipairs(entry.matches) do
      if mt.rel >= offset then chosen = mt; break end
    end
  end
  chosen = chosen or entry.matches[#entry.matches]
  local pos = math.min(chosen.marker.pos, src:len())
  local target_win
  for _, w in ipairs(window.list()) do
    if w.view.buf == src then target_win = w; break end
  end
  if not target_win then
    target_win = window.display_buffer(src, { select = false })
  end
  target_win.view:set_point(pos)
  target_win.view:ensure_visible()
  window.select(target_win)
end, "Jump to the match of the current *Occur* entry in its source buffer")

local function move_entry(dir)
  local obuf, v = buffer.current(), view.current()
  if not obuf or obuf.major_mode ~= "occur-mode" or not v or v.buf ~= obuf then return end
  local entries = obuf._occur_entries
  if not entries then return end
  local line = obuf:byte_to_line(v:point())
  local n = obuf:line_count()
  local target
  local i = line
  for _ = 1, n do
    i = i + dir
    if i < 0 then i = n - 1 elseif i >= n then i = 0 end
    if entries[i] then target = i; break end
  end
  if target then
    v:set_point(obuf:line_to_byte(target))
    v:ensure_visible()
  end
end

commands.define("occur_next", function() move_entry(1) end, "Move to the next *Occur* entry")
commands.define("occur_prev", function() move_entry(-1) end, "Move to the previous *Occur* entry")

commands.define("occur_rerun", function()
  local obuf, v = buffer.current(), view.current()
  if not obuf or obuf.major_mode ~= "occur-mode" or not v or v.buf ~= obuf then return end
  local src = obuf._occur_source
  if not src or not src.alive then
    echo.show("Source buffer is gone")
    return
  end
  local query = obuf._occur_pattern
  if not query then return end
  local pattern_mode = obuf._occur_pattern_mode == true
  local keep = obuf:byte_to_line(v:point())
  local count = fill_occur(obuf, src, query, pattern_mode)
  local max_line = math.max(0, obuf:line_count() - 1)
  v:set_point(obuf:line_to_byte(math.min(keep, max_line)))
  if count == 0 then
    echo.show("No matches")
  else
    echo.show(count .. (count == 1 and " match" or " matches"))
  end
end, "Rerun *Occur* with the same pattern")

commands.define("occur_quit", function()
  local buf = buffer.current()
  if not buf or buf.major_mode ~= "occur-mode" then
    echo.show("Not in an *Occur* buffer")
    return
  end
  window.quit_window()
end, "Close the *Occur* window")

local occur_map = keymap.new()
keymap.bind(occur_map, "enter", "occur_visit")
keymap.bind(occur_map, "n", "occur_next")
keymap.bind(occur_map, "p", "occur_prev")
keymap.bind(occur_map, "g", "occur_rerun")
keymap.bind(occur_map, "q", "occur_quit")

modes.define_major("occur-mode", {
  label = "Occur",
  keymap = occur_map,
  doc = "Major mode for *Occur* results. RET visits the match in another window, n / p move between entries, g reruns the search, q closes the window.",
})

---------------------------------------------------------------------------
-- flush-lines, keep-lines, count-matches
---------------------------------------------------------------------------

-- Lines overlapping [start_pos, end_pos); fn(line, line_start, full_end, text) returning false
-- stops the scan. text is the part of the line inside the range.
local function each_target_line(buf, start_pos, end_pos, fn)
  if end_pos <= start_pos then return end
  local len = buf:len()
  local first = buf:byte_to_line(math.min(start_pos, len))
  local last = buf:byte_to_line(math.min(end_pos - 1, len))
  for line = first, last do
    local ls, le = buf:line_bounds(line)
    local clip_start = math.max(ls, start_pos)
    local clip_end = math.min(le, end_pos)
    local text
    if clip_start >= clip_end then
      text = ""
    elseif clip_start == ls and clip_end == le then
      text = buf:read(ls, le - ls)
    else
      text = buf:read(clip_start, clip_end - clip_start)
    end
    local full_end = line + 1 < buf:line_count() and buf:line_to_byte(line + 1) or buf:len()
    if fn(line, ls, full_end, text) == false then break end
  end
end

local function target_range(v)
  local s, e = v:selection()
  if s then return s, e end
  return v:point(), v.buf:len()
end

local function delete_lines(buf, ranges)
  for i = #ranges, 1, -1 do
    edit.delete(buf, ranges[i].start, ranges[i].finish)
  end
end

commands.define("flush_lines", function()
  local v = view.current()
  local buf = v.buf
  local start_pos, end_pos = target_range(v)
  local pattern_mode = commands.prefix_arg ~= nil
  local label = pattern_mode and "Flush lines pattern" or "Flush lines"
  local query = search.read_query(label, pattern_mode)
  if query == nil or query == "" then return end
  local ranges = {}
  local err_seen
  each_target_line(buf, start_pos, end_pos, function(_line, ls, full_end, text)
    local matches, err = line_matches(text, query, pattern_mode)
    if not matches then err_seen = err; return false end
    if #matches > 0 then
      ranges[#ranges + 1] = { start = ls, finish = full_end }
    end
  end)
  if err_seen then
    echo.error("Invalid pattern: " .. tostring(err_seen))
    return
  end
  delete_lines(buf, ranges)
  local n = #ranges
  echo.show("Deleted " .. n .. " matching " .. (n == 1 and "line" or "lines"))
end, "Delete lines matching a query (C-u: Lua pattern) from point or the region to the end of the buffer")

commands.define("keep_lines", function()
  local v = view.current()
  local buf = v.buf
  local start_pos, end_pos = target_range(v)
  local pattern_mode = commands.prefix_arg ~= nil
  local label = pattern_mode and "Keep lines pattern" or "Keep lines"
  local query = search.read_query(label, pattern_mode)
  if query == nil or query == "" then return end
  local ranges = {}
  local kept = 0
  local err_seen
  each_target_line(buf, start_pos, end_pos, function(_line, ls, full_end, text)
    local matches, err = line_matches(text, query, pattern_mode)
    if not matches then err_seen = err; return false end
    if #matches > 0 then
      kept = kept + 1
    else
      ranges[#ranges + 1] = { start = ls, finish = full_end }
    end
  end)
  if err_seen then
    echo.error("Invalid pattern: " .. tostring(err_seen))
    return
  end
  if kept == 0 and #ranges > 0 then
    if not prompt.yes_no("No matching lines; delete all lines?") then return end
  end
  delete_lines(buf, ranges)
  echo.show("Kept " .. kept .. " matching " .. (kept == 1 and "line" or "lines"))
end, "Keep only lines matching a query (C-u: Lua pattern) from point or the region to the end of the buffer")

commands.define("count_matches", function()
  local v = view.current()
  local buf = v.buf
  local start_pos, end_pos = target_range(v)
  local pattern_mode = commands.prefix_arg ~= nil
  local label = pattern_mode and "Count matches pattern" or "Count matches"
  local query = search.read_query(label, pattern_mode)
  if query == nil or query == "" then return end
  local total = 0
  local err_seen
  each_target_line(buf, start_pos, end_pos, function(_line, _ls, _full_end, text)
    local matches, err = line_matches(text, query, pattern_mode)
    if not matches then err_seen = err; return false end
    total = total + #matches
  end)
  if err_seen then
    echo.error("Invalid pattern: " .. tostring(err_seen))
    return
  end
  echo.show(total .. (total == 1 and " match" or " matches"))
end, "Count matches of a query (C-u: Lua pattern) from point or the region to the end of the buffer")

return M
