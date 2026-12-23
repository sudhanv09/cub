-- cmd.indent: indentation (D6).
-- Settings: config.indent_width, config.indent_with_tabs, config.trim_trailing_whitespace,
-- config.ensure_final_newline, all buffer-local (see editorconfig). A tab counts as the
-- buffer's tab_width, else config.ui.tab_width (which C3 renders).
-- Settings are read when a command runs / a buffer is saved, never cached.
--
-- Rules
--   Indentation is line based. A mode's indent_open / indent_close patterns (modes.define_major,
--   default: the brackets) open and close levels; strings and comments of one line are ignored in
--   modes with comment_start, those spanning lines are not recognized.
--   A line is one unit deeper than the previous one when that leaves something open; a line
--   starting with a closer has the indentation of the line that opened it. After closers that
--   close an earlier line, the base is the indentation of the line that opened them.
-- electric_indent_mode (global minor mode, on by default, the command toggles it) applies the
-- rules to typed input: newline_and_indent and typing a closer as a line's first character. It
-- is off where cmd.pairs' M.electric says so.
--
-- Commands
--   newline_and_indent   enter      newline and indent by the rules; replaces an active
--                                   selection, reindents the left line when it starts with a
--                                   closer and splits an empty pair over three lines. Without
--                                   electric indent: copies the whitespace before point
--   indent_region        C-M-\      reindents the selected lines by the rules
--   indent_rigidly       C-x tab    C-u N: shifts the selected lines by N columns; else arrows
--                                   shift them until another key: left/right one column,
--                                   S-left/S-right one indent unit (indent_rigidly_left,
--                                   _right, _left_unit, _right_unit)
--   indent               tab        with a selection: indent every touched line by one unit
--                                   (empty lines are left alone; the selection stays over the
--                                   same text); without: insert one indent unit at point (spaces
--                                   up to the next multiple of indent_width counted in
--                                   characters from the line start, or '\t')
--   dedent               S-tab      remove up to one indent unit (a tab, or up to indent_width
--                                   spaces) from the line / each selected line
-- before_save hooks (installed by this module): trim trailing whitespace and/or ensure a
-- final newline when the settings are on; the edits belong to the saving command's undo step.
-- trim_trailing_whitespace = "changed" trims only the lines changed since the last commit
-- (Git: HEAD, jj: @-), or since the file was opened when it is in no repository.
--
-- API
--   M.electric_close(text)   after `text` was typed: reindents the line when it is a closer
local commands = require "commands"
local core = require "core"
local keymap = require "keymap"
local buffer = require "buffer"
local view = require "view"
local edit = require "edit"
local hooks = require "hooks"
local modes = require "modes"
local config = require "config"
local vars = require "vars"
local echo = require "echo"
local basic = require "cmd.basic"
local pairs_mod = require "cmd.pairs"
local split = require("cmd.comment").split

local M = {}

local MAX_LINE = 4096        -- bytes of a line examined for openers and closers
local MAX_WS = 1024          -- bytes of leading whitespace
local MAX_SCAN = 256 * 1024  -- bytes searched upwards for an opener while typing

local function tab_width()
  return vars.get("tab_width") or config.ui.tab_width
end

local DEFAULT_OPEN, DEFAULT_CLOSE = { "[%(%[{]" }, { "[%)%]}]" }

local function unit_at(buf, pos)
  if config.indent_with_tabs then return "\t" end
  local width = math.max(1, config.indent_width)
  local col = buf:column(pos, tab_width())
  return string.rep(" ", width - col % width)
end

---------------------------------------------------------------------------
-- Rules
---------------------------------------------------------------------------

local function rules_of(buf)
  local spec = modes.get_major(buf.major_mode)
  return {
    open = spec and spec.indent_open or DEFAULT_OPEN,
    close = spec and spec.indent_close or DEFAULT_CLOSE,
    comment = spec and spec.comment_start,
  }
end

local function code_of(rules, text)
  return (split(text, rules.comment))
end

-- Tokens of a line in order, as 2 * position (closer) or 2 * position + 1 (opener); at one
-- position ("else") the closer comes first.
local function tokens(code, rules)
  local toks = {}
  local function add(patterns, kind)
    for i = 1, #patterns do
      local at = 1
      while true do
        local s, e = code:find(patterns[i], at)
        if not s then break end
        toks[#toks + 1] = 2 * s + kind
        at = math.max(s, e) + 1
      end
    end
  end
  add(rules.close, 0)
  add(rules.open, 1)
  table.sort(toks)
  return toks
end

-- Position after the closers the line starts with, or of its first non-blank character when
-- it starts with none.
local function leading_end(code, rules)
  local i = code:find("%S")
  while i do
    local after
    for p = 1, #rules.close do
      local s, e = code:find(rules.close[p], i)
      if s == i then
        after = e + 1
        break
      end
    end
    if not after then return i end
    i = code:find("%S", after)
  end
  return #code + 1
end

local function starts_with_closer(code, rules)
  local first = code:find("%S")
  return first ~= nil and leading_end(code, rules) > first
end

local function ends_with_opener(code, rules)
  for i = 1, #rules.open do
    if code:find(rules.open[i] .. "%s*$") then return true end
  end
  return false
end

local function indent_of(buf, line)
  local s, e = buf:line_bounds(line)
  return buf:read(s, math.min(e - s, MAX_WS)):match("^[ \t]*")
end

local function line_code(buf, line, rules)
  local s, e = buf:line_bounds(line)
  return code_of(rules, buf:read(s, math.min(e - s, MAX_LINE)))
end

-- The indentation of the line that opened what `toks` (tokens of line `line`, possibly only
-- up to point) and the lines above leave open. With found == false, first looks for the
-- innermost unclosed opener; then follows closers up to the lines that opened them.
-- nil when there is no such line within `budget` bytes.
local function walk(buf, rules, line, toks, found, budget)
  local depth = 0
  while true do
    for i = #toks, 1, -1 do
      if toks[i] % 2 == 0 then
        depth = depth + 1
      elseif depth > 0 then
        depth = depth - 1
      else
        found = true
      end
    end
    if found and depth == 0 then return indent_of(buf, line) end
    if line == 0 or budget < 0 then return nil end
    line = line - 1
    local code = line_code(buf, line, rules)
    budget = budget - #code - 1
    toks = tokens(code, rules)
  end
end

local function unit()
  if config.indent_with_tabs then return "\t" end
  return string.rep(" ", math.max(1, config.indent_width))
end

-- Indentation of a line following `code`, the text of line `line` indented by `ws`.
-- Also returns the level it is based on.
local function next_indent(buf, rules, line, ws, code, budget)
  local toks = tokens(code, rules)
  local lead = leading_end(code, rules)
  local depth, stray = 0, false
  for i = 1, #toks do
    if toks[i] % 2 == 1 then
      depth = depth + 1
    elseif depth > 0 then
      depth = depth - 1
    elseif math.floor(toks[i] / 2) >= lead then
      stray = true
    end
  end
  local base = stray and walk(buf, rules, line, toks, true, budget) or ws
  return depth > 0 and base .. unit() or base, base
end

local function electric(buf)
  return modes.is_minor_enabled(buf, "electric_indent_mode") and pairs_mod.electric(buf)
end

-- Replaces the indentation `ws` of the line starting at `start`. Point after the indentation
-- follows its text; point inside it (not at the line start) goes to its new end.
local function set_indent(buf, v, start, ws, new)
  if ws == new then return end
  local lo, hi = buf:bounds()
  if start < lo or start + #ws > hi then return end
  local point = v:point()
  edit.replace(buf, start, start + #ws, new)
  if point > start and point <= start + #ws then
    v:set_point(start + #new, { extend = v.mark_active ~= false })
  end
end

function M.electric_close(text)
  local buf, v = buffer.current(), view.current()
  -- Closers are punctuation; letters typed all day are rejected before anything else.
  if #text ~= 1 or not text:find("^%p") or not electric(buf) then return end
  local rules = rules_of(buf)
  if not starts_with_closer(text, rules) then return end
  local pos = v:point()
  local line = buf:byte_to_line(pos)
  local start = buf:line_to_byte(line)
  if pos - start > MAX_WS then return end
  local ws, run = buf:read(start, pos - start):match("^([ \t]*)(.*)$")
  if run == "" or run ~= string.rep(text, #run) then return end
  local level = walk(buf, rules, line, {}, false, MAX_SCAN)
  if level then set_indent(buf, v, start, ws, level) end
end

local function electric_newline(buf, v)
  basic.delete_selection()
  local rules = rules_of(buf)
  local line = buf:byte_to_line(v:point())
  local start, finish = buf:line_bounds(line)
  local from = math.max(start, v:point() - MAX_LINE)
  local text = buf:read(from, math.min(finish, v:point() + MAX_LINE) - from)
  local col = v:point() - from
  local code = code_of(rules, text)
  local before, after = code:sub(1, col), code:sub(col + 1)
  local ws = buf:read(start, math.min(v:point() - start, MAX_WS)):match("^[ \t]*")
  local head = text:sub(1, col)
  if head:find("%S") then
    if from == start and starts_with_closer(before, rules) then
      local level = walk(buf, rules, line, {}, false, MAX_SCAN)
      if level then
        set_indent(buf, v, start, ws, level)
        ws = level
      end
    end
    -- Whitespace around the break does not survive it.
    local lo, hi = buf:bounds()
    local pos = v:point()
    local trail = #head:match("[ \t]*$")
    local lead = #text:match("^[ \t]*", col + 1)
    local ds = math.max(lo, pos - trail)
    local de = math.min(hi, pos + lead)
    if de > ds then edit.delete(buf, ds, de) end
    v:set_point(ds)
  end
  local closes = starts_with_closer(after, rules)
  local indent, base = next_indent(buf, rules, line, ws, before, MAX_SCAN)
  if closes and ends_with_opener(before, rules) then
    basic.insert_text("\n" .. indent .. "\n" .. base)
    v:set_point(v:point() - #base - 1)
    return
  end
  if closes then
    indent = walk(buf, rules, line, tokens(before, rules), false, MAX_SCAN) or indent
  end
  basic.insert_text("\n" .. indent)
end

-- The indentation of a new line opened below line `line`, or above it: what Enter would give
-- at the end of the last line with text before the new one. Without the electric rules, and
-- with no such line, the indentation of `line`.
function M.open_indent(buf, line, above)
  if not electric(buf) then return indent_of(buf, line) end
  local rules = rules_of(buf)
  local first = buf:line_range()
  local ref = above and line - 1 or line
  local budget = MAX_SCAN
  while ref >= first do
    local code = line_code(buf, ref, rules)
    if code:find("%S") then
      return (next_indent(buf, rules, ref, indent_of(buf, ref), code, MAX_SCAN))
    end
    budget = budget - #code - 1
    if budget < 0 then break end
    ref = ref - 1
  end
  return indent_of(buf, line)
end

---------------------------------------------------------------------------
-- Commands
---------------------------------------------------------------------------

-- First and last line touched by the selection s..e (a selection ending at a line start does
-- not touch that line).
local function touched_lines(buf, s, e)
  local first, last = buf:byte_to_line(s), buf:byte_to_line(e)
  if last > first and e == buf:line_to_byte(last) then last = last - 1 end
  return first, last
end

commands.define("newline_and_indent", function()
  local buf, v = buffer.current(), view.current()
  if hooks.run_filter("newline", false, buf, v) then return end
  if electric(buf) then return electric_newline(buf, v) end
  local from = v:selection() or v:point()
  local start = buf:line_to_byte(buf:byte_to_line(from))
  local ws = buf:read(start, from - start):match("^[ \t]*")
  basic.insert_text("\n" .. ws)
end, "Insert a newline and indent the new line")

commands.define("indent_region", function()
  local buf, v = buffer.current(), view.current()
  local s, e = v:selection()
  if not s then
    echo.show("No active region")
    return
  end
  local rules = rules_of(buf)
  if #rules.open == 0 and #rules.close == 0 then
    echo.show("No indentation rules in " .. buf.major_mode)
    return
  end
  local first, last = touched_lines(buf, s, e)
  local first_line, last_line = buf:line_range()
  first = math.max(first, first_line)
  last = math.min(last, last_line)
  local prev = first - 1
  while prev >= 0 and not line_code(buf, prev, rules):find("%S") do prev = prev - 1 end
  for line = first, last do
    local code = line_code(buf, line, rules)
    local start, finish = buf:line_bounds(line)
    local ws = indent_of(buf, line)
    if #ws < finish - start then
      local level = starts_with_closer(code, rules)
        and walk(buf, rules, line, {}, false, math.huge)
      if not level then
        level = prev < 0 and "" or next_indent(buf, rules, prev, indent_of(buf, prev),
          line_code(buf, prev, rules), math.huge)
      end
      set_indent(buf, v, start, ws, level)
      prev = line
    end
  end
  v:deactivate_mark()
end, "Indent the selected lines according to the mode")

---------------------------------------------------------------------------
-- indent_rigidly
---------------------------------------------------------------------------

-- The transient arrow keys: { map, view, buf, first, last }, or nil.
local session
local SHIFTS = {
  indent_rigidly_left = true, indent_rigidly_right = true,
  indent_rigidly_left_unit = true, indent_rigidly_right_unit = true,
}

local function end_session()
  keymap.pop(session.map)
  session = nil
end

hooks.add("pre_command", function(name)
  if session and not SHIFTS[name] then end_session() end
end)

-- A mouse click changes the buffer, the window or the region without a command.
hooks.add("post_event", function()
  if session and (view.current() ~= session.view or session.view.buf ~= session.buf
      or not session.view.mark_active) then
    end_session()
  end
end)

-- The lines to shift: those of the running session, else of the selection.
local function shift_range()
  local buf, v = buffer.current(), view.current()
  if session and session.view == v and session.buf == buf then
    return session.first, session.last
  end
  local s, e = v:selection()
  if not s then
    echo.show("No active region")
    return nil
  end
  return touched_lines(buf, s, e)
end

local function shift(columns)
  local first, last = shift_range()
  if not first then return end
  local buf, v = buffer.current(), view.current()
  local lo, hi = buf:bounds()
  local first_line, last_line = buf:line_range()
  first = math.max(first, first_line)
  last = math.min(last, last_line)
  local tab = tab_width()
  for line = last, first, -1 do
    local start, finish = buf:line_bounds(line)
    local ws = indent_of(buf, line)
    if start >= lo and start + #ws <= hi then
      local width = 0
      for i = 1, #ws do
        width = ws:byte(i) == 9 and width + tab - width % tab or width + 1
      end
      width = math.max(0, width + columns)
      local new = ""
      if #ws < finish - start then
        new = config.indent_with_tabs
          and string.rep("\t", math.floor(width / tab)) .. string.rep(" ", width % tab)
          or string.rep(" ", width)
      end
      set_indent(buf, v, start, ws, new)
    end
  end
end

local function unit_columns()
  if config.indent_with_tabs then return tab_width() end
  return math.max(1, config.indent_width)
end

commands.define("indent_rigidly_left", function()
  shift(-commands.numeric_prefix())
end, "Shift the region's lines one column left")
commands.define("indent_rigidly_right", function()
  shift(commands.numeric_prefix())
end, "Shift the region's lines one column right")
commands.define("indent_rigidly_left_unit", function()
  shift(-commands.numeric_prefix() * unit_columns())
end, "Shift the region's lines one indent unit left")
commands.define("indent_rigidly_right_unit", function()
  shift(commands.numeric_prefix() * unit_columns())
end, "Shift the region's lines one indent unit right")

commands.define("indent_rigidly", function()
  if commands.prefix_arg ~= nil then
    shift(commands.numeric_prefix())
    return
  end
  local first, last = shift_range()
  if not first then return end
  local map = keymap.new()
  keymap.bind(map, "left", "indent_rigidly_left")
  keymap.bind(map, "right", "indent_rigidly_right")
  keymap.bind(map, "S-left", "indent_rigidly_left_unit")
  keymap.bind(map, "S-right", "indent_rigidly_right_unit")
  keymap.push(map)
  session = { map = map, view = view.current(), buf = buffer.current(), first = first, last = last }
  echo.show("Indent with left/right (S- by indent unit)")
end, "Shift the region's lines by C-u columns, or interactively with the arrows")

commands.define("electric_indent_mode", function()
  local on = modes.toggle_minor(buffer.current(), "electric_indent_mode")
  echo.show("electric_indent_mode" .. (on and " enabled" or " disabled"))
end, "Toggle indentation of typed newlines and closers")
modes.define_minor("electric_indent_mode",
  { global = true, doc = "Toggle indentation of typed newlines and closers." })
modes.enable_minor(nil, "electric_indent_mode")

commands.define("indent", function()
  local buf, v = buffer.current(), view.current()
  local s, e = v:selection()
  if not s then
    basic.insert_text(unit_at(buf, v:point()))
    return
  end
  local point_at_end = v:point() == e
  local lo, hi = buf:bounds()
  local first, last = touched_lines(buf, s, e)
  local ns, ne = s, e
  for line = last, first, -1 do
    local ls, le = buf:line_bounds(line)
    if le > ls and ls >= lo and ls <= hi then
      local unit = unit_at(buf, ls)
      edit.insert(buf, ls, unit)
      if ls <= s then ns = ns + #unit end
      if ls < e then ne = ne + #unit end
    end
  end
  if point_at_end then
    v:set_point(ne)
    v:set_mark(ns)
  else
    v:set_point(ns)
    v:set_mark(ne)
  end
end, "Indent the selected lines or insert an indent unit")

commands.define("dedent", function()
  local buf, v = buffer.current(), view.current()
  local s, e = v:selection()
  local first, last
  if s then
    first, last = touched_lines(buf, s, e)
  else
    first = buf:byte_to_line(v:point())
    last = first
  end
  local lo, hi = buf:bounds()
  local width = math.max(1, config.indent_width)
  for line = last, first, -1 do
    local ls, le = buf:line_bounds(line)
    local lead = buf:read(ls, le - ls):match("^[ \t]*")
    local n
    if lead:sub(1, 1) == "\t" then
      n = 1
    else
      n = math.min(#lead:match("^ *"), width)
    end
    if n > 0 and ls >= lo and ls + n <= hi then edit.delete(buf, ls, ls + n) end
  end
end, "Remove one indent unit from the line or selected lines")

---------------------------------------------------------------------------
-- trim_trailing_whitespace = "changed"
---------------------------------------------------------------------------

-- buf -> its text as opened, for files in no repository. Taken from the disk at the first
-- save that asks, which still holds it.
local opened = setmetatable({}, { __mode = "k" })

hooks.add("buffer_loaded", function(buf) opened[buf] = nil end)

local function disk_text(path)
  local f = io.open(path, "rb")
  if not f then return "" end
  local text = f:read("*a") or ""
  f:close()
  return text
end

-- What the changes of `buf` are counted from: the committed text of its file, "" for one
-- not committed yet; the text as opened without a repository. nil when it cannot be read.
local function base_text(buf)
  if not buf.path then return "" end
  local real = core.file.realpath(buf.path) or buf.path
  local vcs = require "vcs"
  local kind, root = vcs.detect(real:match("^(.*)/") or ".")
  root = kind and (core.file.realpath(root) or root)
  local prefix = kind and (root:gsub("/$", "") .. "/")
  if not kind or real:sub(1, #prefix) ~= prefix then
    local text = opened[buf] or disk_text(buf.path)
    opened[buf] = text
    return text
  end
  -- Only a command can wait for a program.
  if not commands.running() then return nil end
  local rel = real:sub(#prefix + 1)
  local r = require("proc").run {
    cmd = kind == "git" and { "git", "--no-pager", "show", "HEAD:" .. rel }
      or { "jj", "--ignore-working-copy", "--no-pager", "--color=never", "file", "show",
        "-r", "@-", "--", require("vcs.jj").fileset(rel) },
    cwd = root,
  }
  if not r then return nil end
  if r.code == 0 then return r.out end
  for _, new in ipairs { "does not exist", "exists on disk", "invalid object name", "No such path" } do
    if r.err:find(new, 1, true) then return "" end
  end
end

-- The numbers of the lines that differ from the base: a set, empty when there is none.
local function changed_lines(buf)
  local base, set = base_text(buf), {}
  if not base then return set end
  local text = buf:text()
  -- Line endings are not a change; a file with both kinds keeps its "\r" in the buffer.
  base, text = base:gsub("\r\n", "\n"), text:gsub("\r\n", "\n")
  -- A last line that only gained its newline is the same line.
  if base ~= "" and base:sub(-1) ~= "\n" then base = base .. "\n" end
  if text ~= "" and text:sub(-1) ~= "\n" then text = text .. "\n" end
  for _, h in ipairs(require("diff").lines(base, text)) do
    for line = h[3] - 1, h[3] + h[4] - 2 do set[line] = true end
  end
  return set
end

hooks.add("before_save", function(buf)
  local narrow = package.loaded.narrow
  local is_narrow = narrow and narrow.active and narrow.active(buf)
  local trim = vars.get("trim_trailing_whitespace", buf)
  local final_nl = vars.get("ensure_final_newline", buf)
  if not trim and not final_nl then return end
  -- The lines to trim; nil: all of them.
  local only = trim == "changed" and changed_lines(buf) or nil

  if is_narrow then
    -- Pass 1: cleanups inside the narrowed region stay normal undoable steps.
    local lo, hi = narrow.bounds(buf)
    if trim then
      for line = buf:line_count() - 1, 0, -1 do
        local ls, le = buf:line_bounds(line)
        if ls >= lo and le <= hi and (not only or only[line]) then
          local text = buf:read(ls, le - ls)
          local trimmed = text:match("^(.-)[ \t]+$")
          if trimmed then edit.delete(buf, ls + #trimmed, le) end
        end
      end
    end
    lo, hi = narrow.bounds(buf)
    if final_nl then
      local len = buf:len()
      if len > 0 and len <= hi and buf:read(len - 1, 1) ~= "\n" then
        edit.insert(buf, len, "\n")
      end
    end
    -- Pass 2: cleanups outside the narrowed region go in a separate auto-outside step
    -- so C-/ while narrowed can still undo the user's own earlier edits inside the region.
    require("undo").boundary(buf)
    lo, hi = narrow.bounds(buf)
    if trim then
      for line = buf:line_count() - 1, 0, -1 do
        local ls, le = buf:line_bounds(line)
        if (ls < lo or le > hi) and (not only or only[line]) then
          local text = buf:read(ls, le - ls)
          local trimmed = text:match("^(.-)[ \t]+$")
          if trimmed then
            local ds = ls + #trimmed
            if ds < lo or le > hi then
              edit.delete(buf, ds, le, { allow_outside_narrow = true })
              lo, hi = narrow.bounds(buf)
            end
          end
        end
      end
    end
    if final_nl then
      local len = buf:len()
      if len > 0 and buf:read(len - 1, 1) ~= "\n" then
        edit.insert(buf, len, "\n", { allow_outside_narrow = true })
      end
    end
    return
  end

  if trim then
    for line = buf:line_count() - 1, 0, -1 do
      if not only or only[line] then
        local ls, le = buf:line_bounds(line)
        local text = buf:read(ls, le - ls)
        local trimmed = text:match("^(.-)[ \t]+$")
        if trimmed then edit.delete(buf, ls + #trimmed, le, { allow_outside_narrow = true }) end
      end
    end
  end
  if final_nl then
    local len = buf:len()
    if len > 0 and buf:read(len - 1, 1) ~= "\n" then
      edit.insert(buf, len, "\n", { allow_outside_narrow = true })
    end
  end
end)

return M
