-- cmd.org_todo: Org TODO states, statistics cookies, priorities, tags and planning dates.
--
-- Commands (Org-mode keys)
--   org_todo       C-c C-t  none -> TODO -> DONE -> none; DONE on a heading with a repeating
--                           date moves the date and leaves the heading open
--   org_priority   C-c ,    set [#A]-[#C] or remove with SPC
--   org_set_tags   C-c C-q  edit tags with completion and align them
--   org_schedule   C-c C-s  set or edit SCHEDULED
--   org_deadline   C-c C-d  set or edit DEADLINE
--
-- Variables
--   org_tags_column  column tags are aligned to (negative: right edge); default -77
--   org_log_done     write CLOSED: [time] when a heading is marked done; default true
--
-- API
--   org_todo.cycle(buf, line) -> message | nil   what org_todo does, on the heading at line of
--                                                any Org buffer; nil after showing why not
local core = require "core"
local buffer = require "buffer"
local view = require "view"
local edit = require "edit"
local commands = require "commands"
local keymap = require "keymap"
local modes = require "modes"
local echo = require "echo"
local popup = require "popup"
local prompt = require "prompt"
local vars = require "vars"
local doc = require "doc"
local narrow = require "narrow"
local org_agenda = require "org_agenda"
local org_date = require "org_date"

local M = {}

vars.define("org_tags_column", {
  default = -77,
  type = "integer",
  buffer_local = true,
  doc = "Column Org tags are aligned to; negative aligns their right edge at its absolute value.",
})

vars.define("org_log_done", {
  default = true,
  type = "boolean",
  buffer_local = true,
  doc = "Whether marking an Org heading done records the time as CLOSED; opening it again removes it.",
})

local function tree_of(buf)
  local tree = doc.for_buffer(buf):tree()
  if tree.finish_pending then tree:finish_pending() end
  return tree
end

local function org_buffer(buf)
  if buf.major_mode ~= "org-mode" then
    echo.show("Org documents only")
    return false
  end
  if buf.read_only then
    echo.error("Buffer is read-only")
    return false
  end
  return true
end

local function point_line_col(v, buf)
  local pos = v:point()
  local line = buf:byte_to_line(pos)
  local ls = buf:line_to_byte(line)
  return line, pos - ls
end

local function set_point_line_col(v, buf, line, col)
  local lc = buf:line_count()
  if line < 0 then line = 0 end
  if line >= lc then line = lc - 1 end
  local ls = buf:line_to_byte(line)
  local le = select(2, buf:line_bounds(line))
  v:set_point(math.min(ls + col, le))
end

local function apply_edits(buf, edits)
  if #edits == 0 then return true end
  table.sort(edits, function(a, b)
    if a[1] ~= b[1] then return a[1] > b[1] end
    return a[2] > b[2]
  end)
  local lo, hi = narrow.bounds(buf)
  for _, e in ipairs(edits) do
    if e[1] < lo or e[2] > hi then
      echo.error("Outside narrowed region")
      return false
    end
  end
  for _, e in ipairs(edits) do edit.replace_changed(buf, e[1], e[2], e[3]) end
  return true
end

-- The heading section containing point (or the enclosing one when point is in its body).
local function current_heading(buf, tree, line)
  line = line or buf:byte_to_line(view.current():point())
  local h = tree:heading_at(line)
  if not h or not h._section then
    echo.error("Not on a heading")
    return nil
  end
  local sec = h._section
  local sl = tree:line_start_of(sec)
  local ls, le = buf:line_bounds(sl)
  local lo, hi = narrow.bounds(buf)
  if ls < lo or le > hi then
    echo.error("Outside narrowed region")
    return nil
  end
  return h, sec, sl, ls, le
end

-- Splits a heading line into the text before its tags and the tag group itself. The spaces
-- between them go, except after bare stars: without one it is no heading. The document model
-- follows Org's parser, which reads "at foo:bar:" as tagged; Org's commands need a space
-- before the tags, and leave such text alone.
local function split_tags(line_text, h)
  local ranges = h.tag_ranges
  if #ranges == 0 then return line_text, nil end
  local gs = ranges[1].start - 1
  if not line_text:find("^[ \t]", gs) then return line_text, nil end
  local body = line_text:sub(1, gs)
  if not body:find("^%*+[ \t]*$") then body = body:gsub("[ \t]+$", "") end
  return body, line_text:sub(gs + 1, ranges[#ranges].finish + 1)
end

local function align_tags(body, tagstr, col)
  body = body:gsub("[ \t]+$", "")
  local cw = core.text.width(body)
  local tw = core.text.width(tagstr)
  local start_col = col < 0 and (-col - tw) or col
  local min_col = cw + 1
  if start_col < min_col then start_col = min_col end
  local spaces = start_col - cw
  if spaces < 1 then spaces = 1 end
  return body .. string.rep(" ", spaces) .. tagstr
end

local function apply_line(buf, v, old_line, old_col, ls, le, old_text, new_text)
  if new_text == old_text then return true end
  local edits = { { ls, le, new_text } }
  if not apply_edits(buf, edits) then return false end
  set_point_line_col(v, buf, old_line, old_col)
  return true
end

---------------------------------------------------------------------------
-- Planning lines
---------------------------------------------------------------------------

local PLANNING_KEYS = { "SCHEDULED", "DEADLINE", "CLOSED" }

-- Parses a planning line (optional indent then KEY: <timestamp> entries).  Returns nil when
-- the line has anything else in it, so a malformed line is left as body text.
local function parse_planning_line(text)
  local indent, rest = text:match("^([ \t]*)(.*)$")
  local entries = {}
  local n = #rest
  local pos = 1
  while pos <= n do
    local ws = rest:match("^[ \t]*", pos)
    pos = pos + #ws
    if pos > n then break end
    local name, after
    for _, k in ipairs(PLANNING_KEYS) do
      if rest:sub(pos, pos + #k - 1) == k and rest:sub(pos + #k, pos + #k) == ":" then
        name = k
        after = pos + #k + 1
        break
      end
    end
    if not name then return nil end
    local p = after
    while p <= n and rest:sub(p, p):match("[ \t]") do p = p + 1 end
    local open = rest:sub(p, p)
    local close = open == "<" and ">" or (open == "[" and "]" or nil)
    if not close then return nil end
    local e = rest:find(close, p + 1, true)
    if not e then return nil end
    entries[#entries + 1] = {
      name = name, raw = rest:sub(pos, e), body = rest:sub(p + 1, e - 1),
    }
    pos = e + 1
  end
  if #entries == 0 then return nil end
  return { indent = indent, entries = entries }
end

local function planning_at(buf, tree, sec, sl)
  local line = sl + 1
  if line >= buf:line_count() then return nil end
  local ls, le = buf:line_bounds(line)
  local text = buf:read(ls, le - ls)
  local info = parse_planning_line(text)
  if not info then return nil end
  info.line, info.ls, info.le, info.text = line, ls, le, text
  return info
end

local function body_suffix(body)
  local s = body:find("[%.%+%-]+%d+[hdwmy]")
  if not s then return nil end
  local suffix = body:sub(s)
  suffix = suffix:gsub("[ \t]+$", "")
  return suffix ~= "" and suffix or nil
end

local function parse_ts_body(body)
  local y, mo, d, rest = body:match("^(%d%d%d%d)%-(%d%d?)%-(%d%d?)(.*)$")
  if not y then return nil end
  y, mo, d = tonumber(y), tonumber(mo), tonumber(d)
  if not org_date.valid_date(y, mo, d) then return nil end
  local h, mi, after = rest:match("^%s+%a+%.?%s+(%d%d?):(%d%d)(.*)$")
  if not h then h, mi, after = rest:match("^%s+(%d%d?):(%d%d)(.*)$") end
  local time = h and string.format("%02d:%02d", tonumber(h), tonumber(mi)) or nil
  local eh, em = (after or ""):match("^%-(%d%d?):(%d%d)")
  if eh then time = string.format("%s-%02d:%02d", time, tonumber(eh), tonumber(em)) end
  return { year = y, month = mo, day = d }, time
end

local function planning_entry(name, date, time, suffix)
  local body = string.format("%04d-%02d-%02d %s", date.year, date.month, date.day,
    org_date.day_name(date.year, date.month, date.day))
  if time then body = body .. " " .. time end
  if suffix and suffix ~= "" then body = body .. " " .. suffix end
  return name .. ": <" .. body .. ">"
end

-- The prompt of C-c C-s and C-c C-d, with a month beside `pos` that follows what is typed and
-- S-arrows (days, weeks) and M-S-left, M-S-right (months) move in. Returns the date.
local function read_planning_date(pos, label, default_date, initial)
  local now = os.date("*t")
  local result, reason
  local function update(text, state)
    local r, err = org_date.parse(text, now, default_date)
    result, reason = r, err
    if r then
      popup.update(org_date.month(r, now))
      state.error = false
      state.label = label .. " [" .. org_date.format_iso(r) .. (r.time and (" " .. r.time) or "") .. "]"
    else
      state.error = true
      state.label = "Invalid date (" .. err .. ")"
    end
  end
  local function move(step, n)
    return function(state)
      local d = org_date.parse(state.text, now, default_date)
      if not d then return end
      local to = step(d, n)
      if not org_date.valid_date(to.year, to.month, to.day) then return end
      state.text = org_date.format_iso(to) .. (d.time and " " .. d.time or "")
    end
  end
  popup.open { pos = pos, source = org_date.month(default_date or now, now), fixed = true, max_cols = 20 }
  local called, text = pcall(prompt.read, label, {
    initial = initial,
    history = "Org " .. label:lower(),
    on_change = function(t, state) update(t, state) end,
    keys = {
      ["S-left"] = move(org_date.add_days, -1), ["S-right"] = move(org_date.add_days, 1),
      ["S-up"] = move(org_date.add_days, -7), ["S-down"] = move(org_date.add_days, 7),
      ["M-S-left"] = move(org_date.add_months, -1), ["M-S-right"] = move(org_date.add_months, 1),
      enter = function(state)
        update(state.text, state)
        if not result then
          echo.error(reason or "Invalid date")
          return
        end
        state.accept()
      end,
    },
  })
  popup.close()
  if not called then error(text, 0) end
  if text == nil then return nil end
  local r, err = org_date.parse(text, now, default_date)
  if not r then echo.error(err or "Invalid date") return nil end
  return r
end

local function set_planning(what)
  local buf, v = buffer.current(), view.current()
  if not org_buffer(buf) then return end
  local tree = tree_of(buf)
  local h, sec, sl, ls, le = current_heading(buf, tree)
  if not h then return end
  local pinfo = planning_at(buf, tree, sec, sl)
  local lo, hi = narrow.bounds(buf)
  if pinfo then
    if pinfo.ls < lo or pinfo.le > hi then
      echo.error("Outside narrowed region")
      return
    end
  end
  local target, default_date, initial
  if pinfo then
    for _, e in ipairs(pinfo.entries) do
      if e.name == what then target = e break end
    end
  end
  if target then
    local od, ot = parse_ts_body(target.body)
    if od then
      default_date = od
      initial = org_date.format_iso(od)
      if ot then initial = initial .. " " .. ot end
    end
  end
  local label = what == "SCHEDULED" and "Scheduled" or "Deadline"
  local date = read_planning_date(ls, label, default_date, initial or "")
  if not date then return end
  local suffix = target and body_suffix(target.body) or nil
  local entry = planning_entry(what, date, date.time, suffix)
  local old_line, old_col = point_line_col(v, buf)
  local edits = {}
  if pinfo then
    local others = {}
    for _, e in ipairs(pinfo.entries) do
      if e.name ~= what then others[#others + 1] = e.raw end
    end
    local new_text = pinfo.indent .. entry
    if #others > 0 then new_text = new_text .. " " .. table.concat(others, " ") end
    if new_text ~= pinfo.text then edits[1] = { pinfo.ls, pinfo.le, new_text } end
  else
    if le < lo or le > hi then
      echo.error("Outside narrowed region")
      return
    end
    edits[1] = { le, le, "\n" .. entry }
  end
  if #edits == 0 then return end
  if not apply_edits(buf, edits) then return end
  if not pinfo and old_line > sl then
    set_point_line_col(v, buf, old_line + 1, old_col)
  else
    set_point_line_col(v, buf, old_line, old_col)
  end
  echo.show(label .. " " .. org_date.format_stamp(date):gsub("^<", "on <"))
end

commands.define("org_schedule", function() set_planning("SCHEDULED") end,
  "Set or edit the SCHEDULED date of the current heading")
commands.define("org_deadline", function() set_planning("DEADLINE") end,
  "Set or edit the DEADLINE date of the current heading")

-- The timestamp point is on: its start, finish and text.
local function stamp_at(buf, pos)
  if buf.major_mode == "org-mode" then
    local tree = tree_of(buf)
    local sec = tree:section_at(pos)
    if sec then
      local rel = pos - tree:start_of(sec)
      for _, b in ipairs(tree:blocks_sync(sec) or {}) do
        if b.start <= rel and rel < b.finish then
          local k = b.kind
          if k == "code_block" or k == "example" or k == "export"
              or k == "comment" or k == "comment_block" or k == "fixed_width" then
            return nil
          end
        end
      end
    end
  end
  local ls, le = buf:line_bounds(buf:byte_to_line(pos))
  local text = buf:read(ls, le - ls)
  for s, stamp, e in text:gmatch("()([<%[]%d%d%d%d%-%d%d%-%d%d[^<>%[%]\n]*[>%]])()") do
    if pos - ls >= s - 1 and pos - ls < e - 1 then return ls + s - 1, ls + e - 1, stamp end
  end
end

-- S-arrows: change the date at point, elsewhere move and select as in other modes.
local function shift_command(name, n, by_part, otherwise, description)
  commands.define(name, function()
    local buf, v = buffer.current(), view.current()
    local pos = v:point()
    local s, e, stamp = stamp_at(buf, pos)
    if not s then return commands.run(otherwise) end
    if buf.read_only then echo.error("Buffer is read-only"); return end
    local lo, hi = narrow.bounds(buf)
    if s < lo or e > hi then echo.error("Outside narrowed region"); return end
    local new = org_date.shift_stamp(stamp, by_part and pos - s or nil, n)
    if new == stamp then return end
    edit.replace(buf, s, e, new)
    v:set_point(math.min(pos, s + #new - 1))
    v:deactivate_mark()
  end, description)
end
shift_command("org_shift_left", -1, false, "backward_char", "The date at point a day earlier; else select backward")
shift_command("org_shift_right", 1, false, "forward_char", "The date at point a day later; else select forward")
shift_command("org_shift_up", 1, true, "previous_line", "The part of the date at point one up; else select upward")
shift_command("org_shift_down", -1, true, "next_line", "The part of the date at point one down; else select downward")

---------------------------------------------------------------------------
-- TODO states and statistic cookies
---------------------------------------------------------------------------

local function next_cookie(text, from)
  local a = text:find("%[%d+/%d+%]", from)
  local b = text:find("%[%d+%%%]", from)
  if a and b then return a < b and a or b end
  return a or b
end

local function replace_cookies(text, done, total)
  local out, pos = {}, 1
  while true do
    local s = next_cookie(text, pos)
    if not s then out[#out + 1] = text:sub(pos) break end
    local e = text:find("]", s, true)
    if not e then out[#out + 1] = text:sub(pos) break end
    local sub = text:sub(s, e)
    local repl = sub
    local a = sub:match("^%[(%d+)/(%d+)%]$")
    if a then
      repl = string.format("[%d/%d]", done, total)
    else
      local p = sub:match("^%[(%d+)%%%]$")
      if p then repl = string.format("[%d%%]", math.floor(done * 100 / math.max(1, total))) end
    end
    out[#out + 1] = text:sub(pos, s - 1) .. repl
    pos = e + 1
  end
  return table.concat(out)
end

-- The heading line (without tags) with its todo word replaced by `target`, or without one.
local function rewrite_todo(core_line, state, target)
  local stars, rest = core_line:match("^(%*+)(.*)$")
  if not stars then return nil end
  if rest == "" or not rest:match("^[ \t]") then return nil end
  local body = rest:match("^[ \t]+(.*)$") or ""
  local word, after = body:match("^(%S+)(.*)$")
  if state and word == state then body = after:match("^[ \t]*(.*)$") end
  return stars .. " " .. (target and target .. " " or "") .. body
end

-- The states with a key each: their own from "WORD(k)", else a free letter of the word.
local function state_keys(states)
  local taken, keys = {}, {}
  for _, word in ipairs(states.words) do
    local key = states.key[word]
    if key and not taken[key] then taken[key], keys[word] = word, key end
  end
  for _, word in ipairs(states.words) do
    if not keys[word] then
      for c in (word:lower() .. "abcdefghijklmnopqrstuvwxyz0123456789"):gmatch("%w") do
        if not taken[c] then
          taken[c], keys[word] = word, c
          break
        end
      end
    end
  end
  return keys
end

-- Asks for a state with one key: the word, false for none, nil when cancelled.
local function pick_state(states)
  local choice
  local keys = {
    enter = function(st) st.cancel() end,
    space = function(st) choice = false; st.accept() end,
  }
  local label = {}
  local by_word = state_keys(states)
  for _, word in ipairs(states.words) do
    local key = by_word[word]
    if key then
      label[#label + 1] = key .. " " .. word
      local function pick(st) choice = word; st.accept() end
      local lower = key:lower()
      if key ~= lower then
        keys["S-" .. lower] = pick
      else
        keys[key] = pick
      end
    end
  end
  prompt.read("State: " .. table.concat(label, ", ") .. ", SPC none", { exclusive = true, keys = keys })
  return choice
end

-- Active timestamps with a repeater in the heading's own section; offsets are relative to it.
-- None when the first one is a "+0d", which as in Org turns repeating off.
local function repeating_stamps(tree, sec)
  local found = {}
  for _, span in ipairs(org_agenda.stamp_spans(tree, sec)) do
    for a, stamp in sec.text:sub(span.start + 1, span.finish):gmatch("()(<%d%d%d%d%-%d%d%-%d%d [^>\n]*>)") do
      local n = stamp:match("%+(%d+)[hdwmy]")
      local at = span.start + a - 1
      if n then found[#found + 1] = { start = at, finish = at + #stamp, text = stamp, n = tonumber(n) } end
    end
  end
  if #found == 0 or found[1].n == 0 then return {} end
  local moving = {}
  for _, s in ipairs(found) do
    if s.n > 0 then moving[#moving + 1] = s end
  end
  return moving
end

-- `text`, which starts at offset `from` of the section, with the stamps inside it moved.
local function with_moved(text, from, stamps)
  local out, pos = {}, 0
  for _, s in ipairs(stamps) do
    if s.start >= from and s.finish <= from + #text then
      out[#out + 1] = text:sub(pos + 1, s.start - from) .. s.moved
      pos = s.finish - from
    end
  end
  out[#out + 1] = text:sub(pos + 1)
  return table.concat(out)
end

-- Bounds and text of the line below the heading when it starts with a planning keyword,
-- whatever follows it.
local function planning_line(buf, sl)
  if sl + 1 >= buf:line_count() then return nil end
  local ls, le = buf:line_bounds(sl + 1)
  local text = buf:read(ls, le - ls)
  for _, k in ipairs(PLANNING_KEYS) do
    if text:find("^[ \t]*" .. k .. ":") then return { ls = ls, le = le, text = text } end
  end
end

-- `text` without the first match of pattern; a line left empty keeps its indentation.
local function without(text, pattern)
  local out, n = text:gsub(pattern, "", 1)
  return n > 0 and out:gsub("(%S)[ \t]+$", "%1") or text
end

-- The value of a property in the section's own drawer; nil when missing or empty.
local function own_property(tree, sec, name)
  if not sec.text:find(":", 1, true) then return nil end
  for _, b in ipairs(tree:blocks_sync(sec)) do
    if b.kind == "property" and b.key:upper() == name then
      local value = b.value:match("^(.-)[ \t\r]*$")
      if value ~= "" then return value end
    end
  end
end

-- The edit { start, finish, text } that brings the statistics cookies of a heading line up to
-- date, nil when they are. `changed` is a child about to get `state` (nil: none).
local function cookie_edit(buf, tree, parent, changed, state)
  local pls, ple = buf:line_bounds(tree:line_start_of(parent._section))
  local ptext = buf:read(pls, ple - pls)
  if not next_cookie(ptext, 1) then return nil end
  local done = org_agenda.todo_states(tree).done
  local total, finished = 0, 0
  for _, c in ipairs(tree:children(parent)) do
    local st = c.todo
    if c == changed then st = state end
    if st then
      total = total + 1
      if done[st] then finished = finished + 1 end
    end
  end
  local new_ptext = replace_cookies(ptext, finished, total)
  if new_ptext == ptext then return nil end
  local pbody, ptags = split_tags(ptext, parent)
  if ptags then
    new_ptext = align_tags(replace_cookies(pbody, finished, total), ptags, vars.get("org_tags_column", buf))
  end
  local lo, hi = narrow.bounds(buf)
  if pls >= lo and ple <= hi then return { pls, ple, new_ptext } end
end

local CLOSED = "%f[%w]CLOSED: *%[[^%]]+%][ \t]*"
local SCHEDULED = "%f[%w]SCHEDULED: +<[^>]+>[ \t]*"

-- The heading changed last: only the same command on it again is a repetition.
local last_cycled = setmetatable({}, { __mode = "v" }) -- { buf, line }

-- Moves the heading at `line` (point's without one) to its next state, or to the one chosen
-- when the document gives its states keys or `ask` is set. Returns what to say, nil when
-- nothing changed.
function M.cycle(buf, line, ask)
  local v = view.current()
  if not org_buffer(buf) then return end
  local tree = tree_of(buf)
  local states = org_agenda.todo_states(tree)
  local new_state
  if ask or states.keyed then
    if not current_heading(buf, tree, line) then return end
    new_state = pick_state(states)
    if new_state == nil then return end
    tree = tree_of(buf)
  end
  local h, sec, sl, ls, le = current_heading(buf, tree, line)
  if not h then return end
  local old_state, done = h.todo, states.done
  if new_state == nil then
    new_state = org_agenda.next_state(states, old_state,
      commands.last == commands.this and last_cycled.buf == buf and last_cycled.line == sl)
  end
  new_state = new_state or nil
  local line_text = buf:read(ls, le - ls)
  local body, tagstr = split_tags(line_text, h)
  local new_body = rewrite_todo(body, old_state, new_state)
  if not new_body then echo.error("Not on a heading") return end
  local now = os.date("*t")
  local was_open = old_state and not done[old_state]
  local finishes = new_state and done[new_state] and not (old_state and done[old_state])
  local stamps = finishes and repeating_stamps(tree, sec) or {}
  local repeats = #stamps > 0
  for _, s in ipairs(stamps) do
    local err
    s.moved, err = org_date.repeat_stamp(s.text, now)
    if not s.moved then echo.error(err) return end
  end
  if repeats then
    -- As in Org, back to the state its property names, else to the first one of its line, or
    -- to the same one when they are types rather than steps.
    local to = own_property(tree, sec, "REPEAT_TO_STATE")
    local seq = old_state and states.seq_of[old_state]
    new_state = to and states.seq_of[to] and to or seq and (seq.typ and old_state or seq.words[1]) or nil
    new_body = rewrite_todo(with_moved(body, 0, stamps), old_state, new_state)
  end
  local new_line = new_body
  if tagstr then
    new_line = align_tags(new_body, tagstr, vars.get("org_tags_column", buf))
  end
  local edits = {}
  if new_line ~= line_text then edits[#edits + 1] = { ls, le, new_line } end
  local log = vars.get("org_log_done", buf)
  local closed = finishes and not repeats and log and string.format("CLOSED: [%s %s %02d:%02d]",
    org_date.format_iso(now), org_date.day_name(now.year, now.month, now.day), now.hour, now.min)
  local plan = planning_line(buf, sl)
  local line_delta = 0
  if plan then
    local text = plan.text
    if repeats then
      text = with_moved(text, plan.ls - ls, stamps)
      -- As in Org, a scheduled date that does not repeat is over with this repetition.
      local scheduled = text:match(SCHEDULED)
      if scheduled and not scheduled:find("%+%d+[hdwmy]") then text = without(text, SCHEDULED) end
    end
    -- It goes when the heading is opened again, and stays from one done state to another.
    local reopened = not new_state or not done[new_state] and not was_open
    if repeats or log and (closed or reopened) then text = without(text, CLOSED) end
    if closed then
      local indent, rest = text:match("^([ \t]*)(.*)$")
      text = indent .. closed .. (rest ~= "" and " " .. rest or "")
    end
    if text:find("^[ \t]*$") then
      edits[#edits + 1] = { le, plan.le, "" }
      line_delta = -1
    elseif text ~= plan.text then
      edits[#edits + 1] = { plan.ls, plan.le, text }
    end
  elseif closed then
    edits[#edits + 1] = { le, le, "\n" .. closed }
    line_delta = 1
  end
  local own_end = plan and plan.le or le
  for _, s in ipairs(stamps) do
    if ls + s.start >= own_end then
      edits[#edits + 1] = { ls + s.start, ls + s.finish, s.moved }
    end
  end
  -- Update the direct parent heading's statistics cookie in the same undo step.
  local parent = tree:parent(h)
  if parent then edits[#edits + 1] = cookie_edit(buf, tree, parent, h, new_state) end
  if #edits == 0 then return end
  local shown = v.buf == buf
  local old_line, old_col
  if shown then old_line, old_col = point_line_col(v, buf) end
  if not apply_edits(buf, edits) then return end
  last_cycled.buf, last_cycled.line = buf, sl
  if shown then
    set_point_line_col(v, buf, old_line > sl and old_line + line_delta or old_line, old_col)
  end
  if repeats then return "Done; repeats on " .. stamps[1].moved end
  return new_state and "TODO state changed to " .. new_state or "TODO state removed"
end

commands.define("org_todo", function()
  local message = M.cycle(buffer.current(), nil, commands.prefix_arg ~= nil)
  if message then echo.show(message) end
end, "Change the heading's todo state (C-u: choose it); a repeating date moves on instead")

---------------------------------------------------------------------------
-- Priority
---------------------------------------------------------------------------

commands.define("org_priority", function()
  local buf, v = buffer.current(), view.current()
  if not org_buffer(buf) then return end
  local tree = tree_of(buf)
  local h, sec, sl, ls, le = current_heading(buf, tree)
  if not h then return end
  local line_text = buf:read(ls, le - ls)
  local choice
  local label = "Priority A-C, SPC to remove"
  local function pick(ch) return function(state) choice = ch; state.accept() end end
  prompt.read(label, {
    exclusive = true,
    keys = {
      a = pick("A"), ["S-a"] = pick("A"), b = pick("B"), ["S-b"] = pick("B"),
      c = pick("C"), ["S-c"] = pick("C"), space = pick("remove"),
      enter = function(state) state.cancel() end,
    },
  })
  if not choice then return end
  local body, tagstr = split_tags(line_text, h)
  local stars = body:match("^(%*+)")
  if not stars then echo.error("Not on a heading") return end
  local rest_start = #stars + 1
  local ws = body:match("^[ \t]*", rest_start)
  local content = rest_start + #ws
  local word = body:match("^%S+", content)
  local kw_end
  if word and word == h.todo then
    local ch = body:sub(content + #word, content + #word)
    if ch == "" or ch:match("[ \t]") then kw_end = content + #word - 1 end
  end
  local slot = content
  if kw_end then
    local ws2 = body:match("^[ \t]*", kw_end + 1)
    slot = kw_end + 1 + #ws2
  end
  local pstart, pend, pr = body:find("^%[#([A-Z0-9])%]", slot)
  local new_body
  if pr then
    if choice == "remove" then
      local after = pend
      if body:sub(after + 1, after + 1) == " " then after = after + 1 end
      new_body = body:sub(1, pstart - 1) .. body:sub(after + 1)
    else
      new_body = body:sub(1, pstart - 1) .. "[#" .. choice .. "]" .. body:sub(pend + 1)
    end
  else
    if choice == "remove" then
      echo.error("No priority cookie found in line")
      return
    end
    if kw_end then
      new_body = body:sub(1, kw_end) .. " [#" .. choice .. "]" .. body:sub(kw_end + 1)
    else
      new_body = body:sub(1, content - 1) .. "[#" .. choice .. "] " .. body:sub(content)
    end
  end
  local new_line = new_body
  if tagstr then
    new_line = align_tags(new_body, tagstr, vars.get("org_tags_column", buf))
  end
  local old_line, old_col = point_line_col(v, buf)
  if apply_line(buf, v, old_line, old_col, ls, le, line_text, new_line) then
    if choice == "remove" then echo.show("Priority removed")
    else echo.show("Priority of current item set to " .. choice) end
  end
end, "Set or remove the priority of the current heading")

---------------------------------------------------------------------------
-- Tags
---------------------------------------------------------------------------

local function collect_tags(buf, tree)
  local seen, list = {}, {}
  local function add(tag)
    if tag and tag ~= "" and not seen[tag] then
      seen[tag] = true
      list[#list + 1] = tag
    end
  end
  for _, sec in ipairs(tree.sections) do
    local h = sec.heading
    for _, t in ipairs(h and h.tags or {}) do add(t) end
  end
  local text = buf:text()
  local pos = 1
  while true do
    local p = text:find("#+", pos, true)
    if not p then break end
    local ls = 0
    for i = p - 1, 1, -1 do if text:byte(i) == 10 then ls = i break end end
    local le = text:find("\n", p, true) or (#text + 1)
    local val = text:sub(ls + 1, le - 1):match("^[ \t]*#%+[Tt][Aa][Gg][Ss]:[ \t]*(.*)$")
    if val then
      for tok in val:gmatch("%S+") do
        local name = tok:gsub("%([^%)]*%)", "")
        if name ~= "" and name ~= "|" then add(name) end
      end
    end
    pos = le + 1
  end
  return list
end

local function tag_boundary(input)
  local last = 0
  for i = 1, #input do
    local c = input:sub(i, i)
    if c == ":" or c == " " or c == "\t" then last = i end
  end
  return last
end

local function parse_tag_input(text)
  local tags = {}
  for tok in text:gmatch("[^: \t]+") do tags[#tags + 1] = tok end
  return tags
end

commands.define("org_set_tags", function()
  local buf, v = buffer.current(), view.current()
  if not org_buffer(buf) then return end
  local tree = tree_of(buf)
  local h, sec, sl, ls, le = current_heading(buf, tree)
  if not h then return end
  local line_text = buf:read(ls, le - ls)
  local _, tagstr = split_tags(line_text, h)
  local current = tagstr and h.tags or {}
  local candidates = collect_tags(buf, tree)
  local source = {
    category = "name",
    sort = "alpha",
    boundary = tag_boundary,
    candidates = function()
      local out = {}
      for i, t in ipairs(candidates) do out[i] = { text = t } end
      return out
    end,
  }
  local initial = #current > 0 and (":" .. table.concat(current, ":") .. ":") or ""
  local text = prompt.read("Tags", {
    initial = initial,
    history = "Org tags",
    source = source,
  })
  if text == nil then return end
  local tags = parse_tag_input(text)
  local old_str = #current > 0 and (":" .. table.concat(current, ":") .. ":") or nil
  local new_line
  if #tags == 0 then
    if not old_str then return end
    local body = split_tags(line_text, h)
    new_line = body:gsub("^(%*+)[ \t]*$", "%1 ")
  else
    local body = split_tags(line_text, h)
    local tagstr = ":" .. table.concat(tags, ":") .. ":"
    new_line = align_tags(body, tagstr, vars.get("org_tags_column", buf))
  end
  local old_line, old_col = point_line_col(v, buf)
  apply_line(buf, v, old_line, old_col, ls, le, line_text, new_line)
end, "Edit the tags of the current heading")

---------------------------------------------------------------------------
-- Keymap
---------------------------------------------------------------------------

local org_spec = modes.get_major("org-mode")
if org_spec and org_spec.keymap then
  local map = org_spec.keymap
  keymap.bind(map, "C-c C-t", "org_todo")
  keymap.bind(map, "C-c ,", "org_priority")
  keymap.bind(map, "C-c C-q", "org_set_tags")
  keymap.bind(map, "C-c C-s", "org_schedule")
  keymap.bind(map, "C-c C-d", "org_deadline")
  keymap.bind(map, "S-left", "org_shift_left")
  keymap.bind(map, "S-right", "org_shift_right")
  keymap.bind(map, "S-up", "org_shift_up")
  keymap.bind(map, "S-down", "org_shift_down")
end

---------------------------------------------------------------------------
-- For cmd.org_refile
---------------------------------------------------------------------------

M.tree_of = tree_of

-- The heading point is under: heading, section, line, tree; nil after saying why not.
function M.heading_at_point(buf)
  if not org_buffer(buf) then return nil end
  local tree = tree_of(buf)
  local h, sec, line = current_heading(buf, tree)
  if h then return h, sec, line, tree end
end

-- Recounts the statistics cookies of the heading at `line`.
function M.update_cookie(buf, line)
  local tree = tree_of(buf)
  local h = tree:heading_at(line)
  local e = h and cookie_edit(buf, tree, h)
  if e then edit.replace(buf, e[1], e[2], e[3]) end
end

-- A heading line with its tags aligned to column col.
function M.realign(line, col)
  local sec = doc.parse(line, "org").sections[1]
  if not sec or not sec.heading then return line end
  local body, tags = split_tags(line, sec.heading)
  return tags and align_tags(body, tags, col) or line
end

-- The property of the section, else of the nearest heading above that has it, else of the
-- drawer at the top of the file, else of a "#+NAME: value" line: as in Org the last
-- CATEGORY, the first of others.
function M.inherited_property(tree, sec, name)
  local h = sec.heading
  while h do
    local value = own_property(tree, h._section, name)
    if value then return value end
    h = tree:parent(h)
  end
  local top = tree.sections[1]
  local value = not top.heading and own_property(tree, top, name)
  if value then return value end
  local values = org_agenda.keywords(tree, name)
  return values[name == "CATEGORY" and #values or 1]
end

-- The tags a heading has from its file and the headings above, outermost first.
function M.inherited_tags(tree, sec)
  local from = {}
  local up = tree:parent(sec)
  while up do
    table.insert(from, 1, up.tags)
    up = tree:parent(up)
  end
  table.insert(from, 1, org_agenda.file_tags(tree))
  local out, seen = {}, {}
  for _, tags in ipairs(from) do
    for _, tag in ipairs(tags) do
      if not seen[tag] then out[#out + 1], seen[tag] = tag, true end
    end
  end
  return out
end

return M
