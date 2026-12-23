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
-- query in the same mode, e edits the line text and q closes the window.
--
-- Editable *Occur*: e protects the `line:` prefixes and newlines with edit.protect and
-- switches to occur-edit-mode (read_only off) where only the text part of each entry line
-- can change; newlines are refused. C-c C-c applies changed lines to the source buffer as
-- one undo step and returns to occur-mode (if any source line changed since the occur
-- snapshot it applies nothing and echoes the line), C-c C-k discards the edits.
--
-- Commands (M-s o binds occur; flush/keep/count are M-x commands)
--   occur           prompt "List lines matching" (C-u: "List lines matching pattern") and
--                   fill/show *Occur*
--   occur_visit     RET   jump to the match of the current entry in its source buffer
--   occur_next / occur_prev   n / p   move between entries
--   occur_rerun     g     search the source buffer again with the same query and mode
--   occur_quit      q     undo the *Occur* window (window.quit_window)
--   occur_edit_text e     make the text parts editable (prefixes/newlines protected)
--   occur_apply_edits C-c C-c   apply edited lines to the source, one undo step
--   occur_abort_edits C-c C-k   discard edits and return to occur-mode
--   occur_edit_newline RET / C-j / C-m   refuse adding a line while editing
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

-- *Grep* (cmd.grep) shares the next-error-like commands of *Occur*.
local function grep_mode_fn(name)
  local buf = buffer.current()
  if buf and buf.major_mode == "grep-mode" then
    local ok, mod = pcall(require, "cmd.grep")
    if ok and mod[name] then return mod[name] end
  end
  return nil
end

-- buf -> editable *Occur* session { orig_text, orig_spans, orig_point, line_count }.
local edit_sessions = setmetatable({}, { __mode = "k" })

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

-- Scans the source buffer line by line and fills occur_buf with entries, markers and spans.
-- Returns the number of matching lines.
local function fill_occur(occur_buf, source, query, pattern_mode)
  if edit_sessions[occur_buf] then
    edit_sessions[occur_buf] = nil
    edit.unprotect_all(occur_buf)
    occur_buf.read_only = true
    if occur_buf.major_mode == "occur-edit-mode" then
      modes.set_major(occur_buf, "occur-mode")
    end
  end
  release_entries(occur_buf)
  local parts, spans, entries = {}, {}, {}
  local pos = 0
  local occur_line = 0
  local nlo, nhi = narrow_bounds(source)
  local first_line, last_line = narrow_line_bounds(source)
  for line = first_line, last_line do
    local ls = source:line_to_byte(line)
    local le = select(2, source:line_bounds(line))
    local clip_s = math.max(ls, nlo)
    local clip_e = math.min(le, nhi)
    local text = clip_e > clip_s and source:read(clip_s, clip_e - clip_s) or ""
    local rel_off = clip_s - ls
    local matches, err = search.line_matches(text, query, pattern_mode)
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
        source_line = line,
        source_text = text,
        matches = {},
      }
      for i, mt in ipairs(matches) do
        local marker = edit.marker(source, clip_s + mt.start)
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
  local narrow = package.loaded.narrow
  if narrow and narrow.widen then narrow.widen(occur_buf) end
  local text = #parts > 0 and (table.concat(parts, "\n") .. "\n") or ""
  buffer.with_writable(occur_buf, function()
    edit.replace(occur_buf, 0, occur_buf:len(), text, { undo = false, force = true })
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

commands.define("occur", function(query_arg, pattern_arg)
  local src = buffer.current()
  if src and src.major_mode == "occur-mode" and src._occur_source and src._occur_source.alive then
    src = src._occur_source
  end
  if not src or not src.alive then return end
  local pattern_mode, query
  if query_arg ~= nil then
    query = query_arg
    pattern_mode = pattern_arg and true or false
  else
    pattern_mode = commands.prefix_arg ~= nil
    local label = pattern_mode and "List lines matching pattern" or "List lines matching"
    query = search.read_query(label, pattern_mode)
  end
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
end, "Show lines matching a query (C-u: Lua pattern) in *Occur*")

commands.define("occur_visit", function()
  local grep = grep_mode_fn("grep_visit")
  if grep then return grep() end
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
  local narrow = package.loaded.narrow
  if narrow and narrow.active and narrow.active(src) then
    local lo, hi = narrow.bounds(src)
    if pos < lo or pos > hi then
      echo.show("Position is outside the narrowed part")
    end
  end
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

commands.define("occur_next", function()
  local grep = grep_mode_fn("grep_next")
  if grep then return grep() end
  move_entry(1)
end, "Move to the next *Occur* entry")
commands.define("occur_prev", function()
  local grep = grep_mode_fn("grep_prev")
  if grep then return grep() end
  move_entry(-1)
end, "Move to the previous *Occur* entry")

commands.define("occur_rerun", function()
  local grep = grep_mode_fn("grep_rerun")
  if grep then return grep() end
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
end, "Rerun *Occur* with the same query and mode")

commands.define("occur_quit", function()
  local grep = grep_mode_fn("grep_quit")
  if grep then return grep() end
  local buf = buffer.current()
  if not buf or buf.major_mode ~= "occur-mode" then
    echo.show("Not in an *Occur* buffer")
    return
  end
  window.quit_window()
end, "Close the *Occur* window")

local function source_line_of_entry(source, entry)
  local marker = entry.matches[1] and entry.matches[1].marker
  if not marker or not source.alive then return nil end
  local len = source:len()
  if marker.pos < 0 or marker.pos > len then return nil end
  local line_count = source:line_count()
  if line_count == 0 then return nil end
  local line = source:byte_to_line(math.min(marker.pos, len))
  if line >= line_count then line = line_count - 1 end
  return line
end

local function close_occur_edit(obuf, restore)
  local session = edit_sessions[obuf]
  if not session then return end
  edit_sessions[obuf] = nil
  edit.unprotect_all(obuf)
  if restore then
    local narrow = package.loaded.narrow
    if narrow and narrow.widen then narrow.widen(obuf) end
    edit.replace(obuf, 0, obuf:len(), session.orig_text, { undo = false, force = true })
    decor.set(obuf, "occur", session.orig_spans)
    local v = view.current()
    if v and v.buf == obuf then
      v:set_point(math.min(session.orig_point, obuf:len()))
      v:ensure_visible()
    end
  end
  undo.reset(obuf)
  obuf.read_only = true
  modes.set_major(obuf, "occur-mode")
end

commands.define("occur_edit_text", function()
  local obuf, v = buffer.current(), view.current()
  if not obuf or obuf.major_mode ~= "occur-mode" or not v or v.buf ~= obuf then return end
  local entries = obuf._occur_entries
  if not entries then return end
  local orig_text = obuf:text()
  local orig_spans = decor.spans(obuf, "occur")
  local line_count = obuf:line_count()
  local intervals = {}
  for line = 0, line_count - 1 do
    local entry = entries[line]
    if entry then
      local ls, le = obuf:line_bounds(line)
      local s = ls + entry.prefix_len
      if le > s then intervals[#intervals + 1] = { s = s, e = le } end
    end
  end
  local pos = 0
  for _, r in ipairs(intervals) do
    if r.s > pos then edit.protect(obuf, pos, r.s) end
    if r.s > pos then pos = r.s end
    if r.e > pos then pos = r.e end
  end
  if pos < obuf:len() then edit.protect(obuf, pos, obuf:len()) end
  edit_sessions[obuf] = {
    orig_text = orig_text,
    orig_spans = orig_spans,
    orig_point = v:point(),
    line_count = line_count,
  }
  obuf.read_only = false
  modes.set_major(obuf, "occur-edit-mode")
  local line = obuf:byte_to_line(math.min(v:point(), obuf:len()))
  local entry = entries[line]
  if entry then
    local ls, le = obuf:line_bounds(line)
    local s = math.min(ls + entry.prefix_len, le)
    if v:point() < s or v:point() > le then v:set_point(s) end
  else
    for l = 0, line_count - 1 do
      local en = entries[l]
      if en then
        local ls, le = obuf:line_bounds(l)
        v:set_point(math.min(ls + en.prefix_len, le))
        break
      end
    end
  end
  echo.show("Editing *Occur*: C-c C-c applies, C-c C-k discards")
end, "Make the text parts of *Occur* lines editable")

commands.define("occur_edit_newline", function()
  echo.show("Newlines are not allowed in *Occur*")
end, "Refuse a newline while editing *Occur* lines")

commands.define("occur_apply_edits", function()
  local obuf, v = buffer.current(), view.current()
  local session = edit_sessions[obuf]
  if not session or obuf.major_mode ~= "occur-edit-mode" then return end
  local source = obuf._occur_source
  if not source or not source.alive then
    echo.error("Source buffer is gone")
    return
  end
  if source.read_only then
    echo.error("Source buffer is read-only")
    return
  end
  if obuf:line_count() ~= session.line_count then
    echo.error("Occur lines cannot be added or removed; apply aborted")
    return
  end
  local entries = obuf._occur_entries
  local changed = {}
  for line = 0, session.line_count - 1 do
    local entry = entries and entries[line]
    if entry then
      local ls, le = obuf:line_bounds(line)
      local prefix = tostring(entry.source_line + 1) .. ":"
      if le - ls < entry.prefix_len or obuf:read(ls, entry.prefix_len) ~= prefix then
        echo.error("Occur line structure changed; apply aborted")
        return
      end
      local new_text = obuf:read(ls + entry.prefix_len, le - ls - entry.prefix_len)
      if new_text:find("\n", 1, true) then
        echo.error("Newlines are not allowed in *Occur* lines; apply aborted")
        return
      end
      local src_line = source_line_of_entry(source, entry)
      if not src_line or source:line_text(src_line) ~= entry.source_text then
        echo.error("Source line " .. tostring(entry.source_line + 1) .. " changed; apply aborted")
        if v and v.buf == obuf then v:set_point(obuf:line_to_byte(line)) end
        return
      end
      if new_text ~= entry.source_text then
        changed[#changed + 1] = { entry = entry, src_line = src_line, text = new_text }
      end
    end
  end
  if #changed == 0 then
    close_occur_edit(obuf, false)
    echo.show("No changes")
    return
  end
  local edits = {}
  for _, c in ipairs(changed) do
    local s, e = source:line_bounds(c.src_line)
    edits[#edits + 1] = { s = s, e = e, text = c.text, entry = c.entry }
  end
  local narrow = package.loaded.narrow
  if narrow and narrow.active and narrow.active(source) then
    local lo, hi = narrow.bounds(source)
    for _, ed in ipairs(edits) do
      if ed.s < lo or ed.e > hi then
        echo.error("Text is outside the narrowed part")
        return
      end
    end
  end
  table.sort(edits, function(a, b) return a.s > b.s end)
  for _, ed in ipairs(edits) do
    edit.replace(source, ed.s, ed.e, ed.text)
    ed.entry.source_text = ed.text
  end
  close_occur_edit(obuf, false)
  echo.show("Applied " .. #changed .. " line" .. (#changed == 1 and "" or "s"))
end, "Apply edited *Occur* lines to the source buffer as one undo step")

commands.define("occur_abort_edits", function()
  local obuf = buffer.current()
  if not obuf or not edit_sessions[obuf] then return end
  close_occur_edit(obuf, true)
  echo.show("Discarded *Occur* edits")
end, "Discard edits in *Occur* and return to occur-mode")

local occur_map = keymap.new()
keymap.bind(occur_map, "enter", "occur_visit")
keymap.bind(occur_map, "n", "occur_next")
keymap.bind(occur_map, "p", "occur_prev")
keymap.bind(occur_map, "g", "occur_rerun")
keymap.bind(occur_map, "q", "occur_quit")
keymap.bind(occur_map, "e", "occur_edit_text")

modes.define_major("occur-mode", {
  label = "Occur",
  keymap = occur_map,
  doc = "Major mode for *Occur* results. RET visits the match in another window, n / p move between entries, g reruns the search, e edits the line text, q closes the window.",
})

local occur_edit_map = keymap.new()
keymap.bind(occur_edit_map, "C-c C-c", "occur_apply_edits")
keymap.bind(occur_edit_map, "C-c C-k", "occur_abort_edits")
keymap.bind(occur_edit_map, "enter", "occur_edit_newline")
keymap.bind(occur_edit_map, "C-m", "occur_edit_newline")
keymap.bind(occur_edit_map, "C-j", "occur_edit_newline")
keymap.bind(occur_edit_map, "S-enter", "occur_edit_newline")

modes.define_major("occur-edit-mode", {
  label = "Occur Edit",
  keymap = occur_edit_map,
  doc = "Major mode for editing *Occur* line text. C-c C-c applies changes to the source buffer, C-c C-k discards them, and newlines are refused.",
})

---------------------------------------------------------------------------
-- flush-lines, keep-lines, count-matches
---------------------------------------------------------------------------

-- Lines overlapping [start_pos, end_pos); fn(line, line_start, full_end, text) returning false
-- stops the scan. text is the part of the line inside the range.
local function each_target_line(buf, start_pos, end_pos, fn)
  if end_pos <= start_pos then return end
  local lo, hi = narrow_bounds(buf)
  start_pos = math.max(start_pos, lo)
  end_pos = math.min(end_pos, hi)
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
  local lo, hi = narrow_bounds(v.buf)
  local s, e = v:selection()
  if s then return math.max(s, lo), math.min(e, hi) end
  return math.max(v:point(), lo), hi
end

local function delete_lines(buf, ranges)
  local lo, hi = narrow_bounds(buf)
  for i = #ranges, 1, -1 do
    local s, e = ranges[i].start, ranges[i].finish
    if s >= lo and e <= hi then
      edit.delete(buf, s, e)
    end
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
    local matches, err = search.line_matches(text, query, pattern_mode)
    if not matches then err_seen = err; return false end
    if #matches > 0 then
      local lo, hi = narrow_bounds(buf)
      if ls >= lo and full_end <= hi then
        ranges[#ranges + 1] = { start = ls, finish = full_end }
      end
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
    local matches, err = search.line_matches(text, query, pattern_mode)
    if not matches then err_seen = err; return false end
    if #matches > 0 then
      kept = kept + 1
    else
      local lo, hi = narrow_bounds(buf)
      if ls >= lo and full_end <= hi then
        ranges[#ranges + 1] = { start = ls, finish = full_end }
      end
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
    local matches, err = search.line_matches(text, query, pattern_mode)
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
