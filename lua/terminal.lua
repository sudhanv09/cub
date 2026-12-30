-- terminal: programs in a terminal (src/api_term.c3), each in a buffer of its own.
--
-- A terminal is in one of two states:
--   typing   (INSERT) the window shows the program's screen and every key goes to the program,
--            Escape too; not S-escape, C-S-v and the keys of terminal.cub_keys
--   reading  (NORMAL) cub has the keys and the buffer is what the program wrote, scrollback and
--            all, read-only. It follows the program, but holds still while there is a selection.
-- The buffer's text is only kept up to date while reading.
--
-- Commands
--   terminal            C-c t  shows the terminal of the project, or hides it when it is the current
--                       buffer; starts one when there is none. With C-u the same as new_terminal
--   new_terminal        C-c S-t  always starts another one, in the same folder as `terminal` would
--   project_open_terminal  C-x p t  in cmd/project.lua
--   terminal_read       S-escape while typing
--   terminal_type       back to typing (i and a in NORMAL of meow)
--   terminal_paste      C-S-v while typing; `paste` does the same while reading
--   terminal_visit      RET while reading: opens the file at point, "path:line:column" or a path
--
-- API
--   buf.terminal        the terminal of a buffer: { typing, running, title, root, code }
--   terminal.open{ cmd, root, env } -> buf | nil, message      cmd: argv; default the shell
--   terminal.show(root)         the running terminal of root used last, else a new one
--   Both take the selected window when it has a terminal, so that the code beside it stays.
--   terminal.set_typing(buf, on)
--   terminal.paste(buf, text)
--   terminal.busy(buf?) -> a buffer whose program is still doing something, or nil
--   hook terminal_state(buf)    typing or running changed
--   terminal.mouse_*, terminal.focus                           for mouse.lua
local core = require "core"
local ffi = core.ffi
local buffer = require "buffer"
local commands = require "commands"
local echo = require "echo"
local edit = require "edit"
local faces = require "faces"
local hooks = require "hooks"
local keymap = require "keymap"
local modes = require "modes"
local proc = require "proc"
local project = require "project"
local timer = require "timer"
local undo = require "undo"
local vars = require "vars"
local view = require "view"
local window = require "window"

local M = {}

local C = core.term
local EV = core.EV
local MODE = "terminal-mode"
local HOLD_MS = 1050 -- api_term.c3 ends a frame the program does not finish after a second

vars.define("terminal.shell", {
  default = "",
  type = "string",
  doc = "Program a terminal starts; empty for $SHELL.",
})

vars.define("terminal.scrollback", {
  default = 10000,
  type = { integer = { min = 0, max = 1000000 } },
  doc = "Lines a terminal remembers above its screen, about: old ones are forgotten many at a time.",
})

vars.define("terminal.cub_keys", {
  default = "C-x M-x",
  type = "string",
  doc = "Keys that stay cub's while typing into a terminal, separated by spaces. meow empties this: "
    .. "S-escape leads to all of cub's keys there.",
})

local OWN_KEYS = { ["S-escape"] = "terminal_read", ["C-S-v"] = "terminal_paste" }

local by_id = {} -- terminal id -> terminal

---------------------------------------------------------------------------
-- Views
---------------------------------------------------------------------------

local function views_of(buf)
  local out = {}
  for _, win in ipairs(window.list()) do
    if win.view.buf == buf then out[#out + 1] = win.view end
  end
  return out
end

-- The program's screen is as large as the smallest window that shows it.
local function fit(t)
  local cols, rows
  for _, v in ipairs(views_of(t.buf)) do
    local c, r = C.grid(v.id)
    cols, rows = math.min(cols or c, c), math.min(rows or r, r)
  end
  if not cols or cols < 2 or rows < 1 then return end
  local metrics = core.ui.metrics()
  if cols == t.cols and rows == t.rows and metrics.char_w == t.char_w and metrics.line_h == t.line_h then return end
  t.cols, t.rows, t.char_w, t.line_h = cols, rows, metrics.char_w, metrics.line_h
  C.resize(t.id, cols, rows)
  t.stale = true
end

local function color(t)
  if t.face_gen == faces.gen() then return end
  t.face_gen = faces.gen()
  C.colors(t.id, vars.get("ui.colors.fg"), vars.get("ui.colors.bg"), vars.get("ui.colors.cursor"))
  t.stale = true
end

---------------------------------------------------------------------------
-- The text
---------------------------------------------------------------------------

local function position(buf, line, col)
  local start, finish = buf:line_bounds(math.max(0, math.min(line, buf:line_count() - 1)))
  return buf:cluster_start(math.min(start + col, finish))
end

-- Replaces [from, end) by text, leaving alone the lines at its start that stay the same.
local function replace_tail(buf, from, text)
  local old = buf:read(from, buf:len() - from)
  if old == text then return end
  local same, at = 0, 1
  while true do
    local nl = text:find("\n", at, true)
    if not nl or old:sub(at, nl) ~= text:sub(at, nl) then break end
    same, at = nl, nl + 1
  end
  edit.replace(buf, from + same, buf:len(), text:sub(same + 1), { undo = false, force = true })
end

-- Makes the buffer what the program has written by now.
local function refresh(t)
  local buf = t.buf
  t.stale = false
  local places = {}
  for i, v in ipairs(views_of(buf)) do
    local pos = v:point()
    local line = buf:byte_to_line(pos)
    places[i] = {
      view = v, line = line, col = pos - buf:line_to_byte(line),
      at_cursor = pos == t.cursor, at_end = v.scroll_line == t.top,
    }
  end
  local d = C.text(t.id)
  buffer.with_writable(buf, function()
    if d.dropped > 0 then
      local to = d.dropped < buf:line_count() and buf:line_to_byte(d.dropped) or buf:len()
      edit.replace(buf, 0, to, "", { undo = false, force = true })
    end
    if d.kept == 0 then
      replace_tail(buf, 0, d.text)
    elseif d.kept < buf:line_count() then
      replace_tail(buf, buf:line_to_byte(d.kept), d.text)
    else
      edit.replace(buf, buf:len(), buf:len(), "\n" .. d.text, { undo = false, force = true })
    end
  end)
  undo.reset(buf)
  t.top, t.cursor = d.top, position(buf, d.cursor_row, d.cursor_col)
  for _, p in ipairs(places) do
    local v = p.view
    v:set_point(p.at_cursor and t.cursor or position(buf, p.line - d.dropped, p.col))
    v.scroll_line = p.at_end and t.top or math.max(0, v.scroll_line - d.dropped)
  end
end

local function held(t)
  for _, v in ipairs(views_of(t.buf)) do
    if v.mark_active then return true end
  end
  return false
end

hooks.add("view_before_sync", function(v)
  local t = v.buf.terminal
  if not t then
    if v._terminal then C.show(v.id, 0, 0) end
    v._terminal = nil
    return
  end
  v._terminal = true
  v.wrap = false
  fit(t)
  color(t)
  if not t.typing and t.stale and not held(t) then refresh(t) end
  C.show(v.id, t.id, t.typing and C.CELLS or C.TEXT)
end)

-- Copied text has no newline where the terminal only ran out of room.
local function copy_text(buf, from, to)
  local id = buf.terminal.id
  local out = {}
  local line = buf:byte_to_line(from)
  while from < to do
    local _, finish = buf:line_bounds(line)
    local stop = math.min(finish, to)
    out[#out + 1] = buf:read(from, stop - from)
    if finish < to and not C.row_wrapped(id, line) then out[#out + 1] = "\n" end
    from, line = finish + 1, line + 1
  end
  return table.concat(out)
end

---------------------------------------------------------------------------
-- Typing and reading
---------------------------------------------------------------------------

function M.set_typing(buf, on)
  local t = buf.terminal
  if on and not t.running then
    echo.show("The program has ended")
    on = false
  end
  if t.typing ~= on then
    t.typing = on
    modes.update_mode_line()
    if on then
      C.scroll(t.id, -1)
      for _, v in ipairs(views_of(buf)) do v:deactivate_mark() end
    else
      refresh(t)
      for _, v in ipairs(views_of(buf)) do
        -- Exactly what was on screen; point goes to the cursor when that was.
        local row = buf:byte_to_line(t.cursor)
        local last = t.top + (t.rows or 1) - 1
        v:set_point(row <= last and t.cursor or buf:line_to_byte(last))
        v.scroll_line, v.scroll_row_byte, v.scroll_y_px, v.scroll_x = t.top, 0, 0, 0
        v.follow = true
      end
    end
  end
  hooks.run("terminal_state", buf)
end

function M.paste(buf, text)
  local t = buf.terminal
  if not t.running then return echo.error("The program has ended") end
  C.scroll(t.id, -1)
  C.paste(t.id, text)
end

local function kept_by_cub(key)
  for name in vars.get("terminal.cub_keys"):gmatch("%S+") do
    if keymap.normalize(name) == key then return true end
  end
  return false
end

-- keymap.lua asks before it looks a key up; true when the program got it.
function keymap.capture(ev, key, ch)
  local buf = buffer.current()
  local t = buf and buf.terminal
  if not t or not t.typing then return false end
  if ev.kind == EV.TEXT then
    C.scroll(t.id, -1)
    C.type(t.id, ffi.string(ev.text, ev.text_len))
    return true
  end
  if OWN_KEYS[key] then
    commands.run(OWN_KEYS[key])
    return true
  end
  if kept_by_cub(key) then return false end
  if ch then return true end -- its TEXT event is what is typed
  C.scroll(t.id, -1)
  C.key(t.id, ffi.string(ev.key, ev.key_len), ev.mods)
  return true
end

---------------------------------------------------------------------------
-- The program
---------------------------------------------------------------------------

local function shown(buf) return #views_of(buf) > 0 end

local function notice(t, text)
  if buffer.current() ~= t.buf then echo.show(t.buf.name .. ": " .. text) end
end

local function output(t)
  t.stale = true
  local news = C.news(t.id)
  if C.info(t.id).held then timer.after(HOLD_MS, function() end) end -- its event draws again
  if news == 0 then return end
  if bit.band(news, C.TITLE) ~= 0 then
    t.title = C.string(t.id, C.TITLE)
    modes.update_mode_line()
  end
  if bit.band(news, C.CLIPBOARD) ~= 0 then core.sys.clip_set(C.string(t.id, C.CLIPBOARD)) end
  if bit.band(news, C.NOTIFY) ~= 0 then
    notice(t, (C.string(t.id, C.NOTIFY):gsub("%c+", " ")))
  elseif bit.band(news, C.BELL) ~= 0 then
    notice(t, "rang the bell")
  end
end

local function ended(t, code)
  t.running, t.code, t.process = false, code, nil
  C.print(t.id, "\r\n[ended with exit status " .. code .. "]")
  t.stale = true
  if not t.buf.alive then return end
  if t.typing then
    M.set_typing(t.buf, false)
  else
    hooks.run("terminal_state", t.buf)
  end
  if not shown(t.buf) then echo.show(t.buf.name .. " has ended") end
end

local function shell()
  local set = vars.get("terminal.shell")
  if set ~= "" then return set end
  local env = os.getenv("SHELL")
  return env and env ~= "" and env or "/bin/sh"
end

local function display(buf)
  return window.display_buffer(buf, { select = true, same = buffer.current().terminal ~= nil })
end

function M.open(opts)
  opts = opts or {}
  local cmd = opts.cmd or { shell() }
  local env = { TERM = "xterm-256color", COLORTERM = "truecolor", TERM_PROGRAM = "cub" }
  for name, value in pairs(opts.env or {}) do env[name] = value end
  local origin = window.current()
  local before = origin.view.buf
  local buf = buffer.new("*Terminal*", { special = true, read_only = true })
  local win = display(buf)
  window.layout()
  local cols, rows = C.grid(win.view.id)
  local t = { buf = buf, root = opts.root, typing = true, running = true, top = 0, cursor = 0, stale = true }
  local id, process
  process, id = proc.start_terminal {
    cmd = cmd, cwd = opts.root, env = env,
    cols = math.max(2, cols), rows = math.max(1, rows), scrollback = vars.get("terminal.scrollback"),
    on_output = function() output(t) end,
    on_exit = function(code) if by_id[t.id] then ended(t, code) end end,
  }
  if not process then
    if win == origin then
      window.display_buffer(before, { same = true })
      buffer.kill(buf)
    else
      window.quit_window(win, { kill = true })
      if not origin.deleted then window.select(origin) end
    end
    return nil, id
  end
  t.id, t.process = id, process
  by_id[id] = t
  buf.terminal, buf.copy_text = t, copy_text
  modes.set_major(buf, MODE)
  vars.set_local(buf, "scroll_margin", 0)
  hooks.run("terminal_state", buf)
  return buf
end

hooks.add("buffer_killed", function(buf)
  local t = buf.terminal
  if not t then return end
  by_id[t.id] = nil
  C.free(t.id)
end)

-- A shell that waits for a command is not busy.
function M.busy(buf)
  for _, t in pairs(by_id) do
    if (not buf or t.buf == buf) and t.running and C.busy(t.id) then return t.buf end
  end
end

---------------------------------------------------------------------------
-- Mouse
---------------------------------------------------------------------------

local function typing_at(win)
  local t = type(win) == "table" and win.view and win.view.buf.terminal
  return t and t.typing and t or nil
end

local grab = nil -- { t, view, button } from a press the program took to its release

-- mouse.lua, before anything else in the text of win: true when the program takes the event.
function M.mouse_press(win, ev)
  local t = typing_at(win)
  if not t or bit.band(ev.mods, core.MOD.SHIFT) ~= 0 or not C.info(t.id).mouse then return false end
  window.select(win)
  grab = { t = t, view = win.view, button = ev.button }
  C.mouse(t.id, win.view.id, 0, ev.button, ev.mods, ev.x, ev.y, true)
  return true
end

function M.mouse_move(ev)
  if not grab then return false end
  C.mouse(grab.t.id, grab.view.id, 2, grab.button, ev.mods, ev.x, ev.y, true)
  return true
end

function M.mouse_release(ev)
  if not grab or ev.button ~= grab.button then return false end
  C.mouse(grab.t.id, grab.view.id, 1, grab.button, ev.mods, ev.x, ev.y, false)
  grab = nil
  return true
end

-- The wheel over a terminal that is typed into: for the program, or through the scrollback.
function M.mouse_wheel(win, lines, ev)
  local t = typing_at(win)
  if not t then return false end
  if lines == 0 then return true end
  local info = C.info(t.id)
  local up = lines < 0
  if info.mouse and bit.band(ev.mods, core.MOD.SHIFT) == 0 then
    for _ = 1, math.max(1, math.floor(math.abs(lines) / vars.get("mouse_wheel_scroll_lines") + 0.5)) do
      C.mouse(t.id, win.view.id, 0, up and 4 or 5, ev.mods, ev.x, ev.y, false)
    end
  elseif info.alt then
    if info.alt_scroll then
      for _ = 1, math.abs(lines) do C.key(t.id, up and "up" or "down", 0) end
    end
  else
    local row = math.max(0, info.top + lines)
    C.scroll(t.id, row >= info.total - info.rows and -1 or row)
  end
  return true
end

function M.focus(on)
  local buf = buffer.current()
  local t = buf and buf.terminal
  if t and t.running then C.focus(t.id, on) end
end

---------------------------------------------------------------------------
-- Commands
---------------------------------------------------------------------------

local function here()
  local t = buffer.current().terminal
  if not t then echo.error("Not a terminal") end
  return t
end

local function root_of(buf)
  if buf.terminal then return buf.terminal.root end
  local dir = project.root(buf) or buf.path and buf.path:match("^(.*)/") or "."
  return (buffer.normalize_path(dir):gsub("(.)/$", "%1"))
end

local function start(root)
  local ok, message = M.open { root = root }
  if not ok then echo.error(message) end
end

function M.show(root)
  for _, b in ipairs(buffer.list()) do
    if b.terminal and b.terminal.running and b.terminal.root == root then
      display(b)
      return
    end
  end
  start(root)
end

commands.define("terminal", function()
  local buf = buffer.current()
  if commands.prefix_arg ~= nil then return start(root_of(buf)) end
  if buf.terminal then return window.quit_window() end
  M.show(root_of(buf))
end, "Show or hide the project's terminal; with C-u start another one")

commands.define("new_terminal", function()
  start(root_of(buffer.current()))
end, "Start another terminal, whether or not the project has one")

commands.define("terminal_read", function()
  if here() then M.set_typing(buffer.current(), false) end
end, "Leave typing into the terminal: cub's keys, on what the program wrote")

commands.define("terminal_type", function()
  if here() then M.set_typing(buffer.current(), true) end
end, "Give the keys to the program in the terminal again")

commands.define("terminal_paste", function()
  local text = require("cmd.kill").newest()
  if here() and text then M.paste(buffer.current(), text) end
end, "Paste the newest kill into the program in the terminal")

-- What is around the column in `line` that names a file: path, line, column.
local function place_at(line, col)
  local at = 1
  while true do
    local from, to = line:find("[^%s\"'`()<>|,;%[%]{}]+", at)
    if not from then return nil end
    if col < to then
      local word = line:sub(from, to)
      local path, row, column = word:match("^(.-):(%d+):(%d+)")
      if not path then path, row = word:match("^(.-):(%d+)") end
      return path or (word:gsub("[:.]+$", "")), tonumber(row), tonumber(column)
    end
    at = to + 1
  end
end

commands.define("terminal_visit", function()
  local t = here()
  if not t then return end
  local v = view.current()
  local buf = v.buf
  local start, finish = buf:line_bounds(buf:byte_to_line(v:point()))
  local path, row, col = place_at(buf:read(start, finish - start), v:point() - start)
  if path and path:sub(1, 2) == "~/" then path = (os.getenv("HOME") or "~") .. path:sub(2) end
  if path and path:sub(1, 1) ~= "/" then path = t.root .. "/" .. path end
  if not path or not core.file.stat(path) then return echo.show("No file at point") end
  require("cmd.files").visit(path, true)
  if row then
    local target = view.current()
    target:set_point(target:pos_at_column(math.min(row, target.buf:line_count()) - 1, (col or 1) - 1))
  end
end, "Open the file that the text at point names, at its line")

local map = keymap.new()
keymap.bind(map, "enter", "terminal_visit")

modes.define_major(MODE, {
  label = "Terminal",
  keymap = map,
  doc = "A program in a terminal. While typing every key goes to it but S-escape, which gives the keys back "
    .. "to cub and makes its output text to move and search in; RET opens the file named at point there. "
    .. "terminal_type (i in meow) goes back to typing.",
})

return M
