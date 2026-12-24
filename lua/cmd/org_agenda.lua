-- cmd.org_agenda: the *Agenda* buffer: a week or day of dates, or all open todos.
--
-- Commands
--   org_agenda           C-c a a   today and the six days after it
--   org_todo_list        C-c a t   every open todo, by priority
--   in the list: RET visits the heading in another window, t changes its todo state, f / b go
--   on or back, . today, d / w day or week, g reads again, n / p lines, q closes
--
-- Variables
--   org_agenda_files     Org files, and directories whose .org files count; empty (the default)
--                        means notes_directory
--
-- Files open in a buffer are read from it, unsaved changes included; others from disk, again only
-- when they changed. t saves the file unless its buffer already had unsaved changes.
local core = require "core"
local buffer = require "buffer"
local commands = require "commands"
local decor = require "decor"
local doc = require "doc"
local echo = require "echo"
local edit = require "edit"
local fold = require "fold"
local hooks = require "hooks"
local keymap = require "keymap"
local modes = require "modes"
local notes = require "notes"
local org_agenda = require "org_agenda"
local org_date = require "org_date"
local vars = require "vars"
local view = require "view"
local window = require "window"

local M = {}

local NAME, MODE, NS = "*Agenda*", "org-agenda-mode", "org-agenda"
local FILE_COLS, LABEL_COLS = 16, 15

vars.define("org_agenda_files", {
  default = {},
  type = "table",
  validate = function(v)
    for _, path in ipairs(v) do
      if type(path) ~= "string" or path == "" then return nil, "expected a list of paths" end
    end
    return true
  end,
  doc = "Org files, and directories whose .org files, make up the agenda; empty: notes_directory.",
})

---------------------------------------------------------------------------
-- Reading
---------------------------------------------------------------------------

local function agenda_paths()
  local out, seen, missing = {}, {}, {}
  local function add(path)
    if not seen[path] then
      seen[path] = true
      out[#out + 1] = path
    end
  end
  local wanted = vars.get("org_agenda_files")
  if #wanted == 0 then wanted = { vars.get("notes_directory") } end
  for _, raw in ipairs(wanted) do
    local path = buffer.normalize_path(raw)
    local st = core.file.stat(path)
    if not st then
      missing[#missing + 1] = path
    elseif st.is_dir then
      local names = core.file.list(path) or {}
      table.sort(names)
      for _, name in ipairs(names) do
        if name:find("^[^.#].*%.org$") then add((path == "/" and "" or path) .. "/" .. name) end
      end
    else
      add(path)
    end
  end
  return out, missing
end

local cache = {} -- path -> { mtime, size, entries }

local function read_entries(path)
  local open = buffer.find_by_path(path)
  if open and open.major_mode == "org-mode" then
    local tree = doc.for_buffer(open):tree()
    if tree.finish_pending then tree:finish_pending() end
    return org_agenda.entries(tree)
  end
  local st = core.file.stat(path)
  local known = cache[path]
  if known and st and known.mtime == st.mtime_ns and known.size == st.size then return known.entries end
  local f, err = io.open(path, "rb")
  if not f then return nil, err end
  local text = (f:read("*a") or ""):gsub("\r\n", "\n")
  f:close()
  local entries = {}
  -- Most notes have neither a date nor a todo; parsing them can be saved.
  if text:find("^%*+ ") or text:find("\n%*+ ") then
    if text:find("TODO", 1, true) or text:find("<%d%d%d%d%-%d%d%-%d%d") then
      entries = org_agenda.entries(doc.parse(text, "org"))
    end
  end
  if st then cache[path] = { mtime = st.mtime_ns, size = st.size, entries = entries } end
  return entries
end

local function title_of(path)
  local name = path:match("[^/]*$")
  local note = notes.parse_name(name)
  return note and note.title ~= "" and note.title or name:gsub("%.org$", "")
end

local function all_entries()
  local paths, problems = agenda_paths()
  local out = {}
  for _, path in ipairs(paths) do
    local entries, err = read_entries(path)
    if not entries then
      problems[#problems + 1] = path .. ": " .. tostring(err)
    else
      local file = title_of(path)
      for _, e in ipairs(entries) do
        e.path, e.file = path, file
        out[#out + 1] = e
      end
    end
  end
  return out, problems, #paths
end

---------------------------------------------------------------------------
-- Drawing
---------------------------------------------------------------------------

local function today_number()
  return org_date.day_number(os.date("*t"))
end

local function pad(s, cols)
  if core.text.width(s) > cols then s = s:sub(1, core.text.fit(s, cols - 1)) .. "…" end
  return s .. string.rep(" ", cols - core.text.width(s))
end

local function clock(minutes)
  return string.format("%02d:%02d", math.floor(minutes / 60), minutes % 60)
end

-- What stands beside a heading, and its face.
local function label_of(r)
  if not r.kind then return "" end
  if r.days == 0 or r.kind == "plain" then
    local when = r.time and clock(r.time) .. (r.end_time and "-" .. clock(r.end_time) or "")
    if r.part then return when and when .. " " .. r.part .. "/" .. r.parts or "Day " .. r.part .. "/" .. r.parts end
    if r.kind == "plain" then return when or "" end
    local name = r.kind == "deadline" and "Deadline" or "Scheduled"
    if not when then return name, r.kind == "deadline" and "warning" or nil end
    return when .. (r.end_time and "" or r.kind == "deadline" and " due" or ""), r.kind == "deadline" and "warning" or nil
  end
  local n = math.abs(r.days) .. "d"
  if r.kind == "deadline" then
    if r.days < 0 then return "Due " .. n .. " ago", "error" end
    return "Due in " .. n, r.days <= 3 and "warning" or nil
  end
  if r.days < 0 then return "Since " .. n, "warning" end
  return "Starts in " .. n, "shadow"
end

local MONTHS = { "January", "February", "March", "April", "May", "June", "July", "August",
  "September", "October", "November", "December" }
local DAYS = { "Monday", "Tuesday", "Wednesday", "Thursday", "Friday", "Saturday", "Sunday" }

local function day_title(day)
  local d = org_date.from_day_number(day)
  return string.format("%s %d %s %d", DAYS[org_date.weekday(d.year, d.month, d.day)], d.day, MONTHS[d.month], d.year)
end

local function draw(buf)
  local state = buf.agenda
  local entries, problems, files = all_entries()
  local today = today_number()
  local parts, spans, rows, days = {}, {}, {}, {}
  local at, line = 0, 0
  local function put(text, face)
    if face and #text > 0 then spans[#spans + 1] = { start = at, finish = at + #text, face = face } end
    parts[#parts + 1] = text
    at = at + #text
  end
  local function newline()
    put("\n")
    line = line + 1
  end
  local function put_row(r)
    local e = r.entry
    rows[line] = r
    put("  ")
    put(pad(e.file, FILE_COLS), "shadow")
    put("  ")
    local label, face = label_of(r)
    put(pad(label, LABEL_COLS), face)
    put(" ")
    if e.todo then
      put(e.todo, "org_todo_keyword")
      put(" ")
    end
    if e.priority then put("[#" .. e.priority .. "] ", "org_cookie") end
    put(e.title)
    if #e.tags > 0 then put("  :" .. table.concat(e.tags, ":") .. ":", "org_tag") end
    newline()
  end

  if state.span then
    local first = state.first or today
    for day = first, first + state.span - 1 do
      if line > 0 then newline() end
      days[line] = day
      put(day_title(day), day == today and "org_heading_1" or "org_heading_2")
      if day == today then put("  today", "shadow") end
      newline()
      for _, r in ipairs(org_agenda.day_rows(entries, day, today)) do put_row(r) end
    end
  else
    put("Open todos", "org_heading_1")
    newline()
    local list = org_agenda.todo_rows(entries, today)
    if #list == 0 then put("  Nothing to do", "shadow") newline() end
    for _, r in ipairs(list) do put_row(r) end
  end
  if files == 0 or #problems > 0 then
    newline()
    for _, p in ipairs(problems) do put("Cannot read " .. p, "error") newline() end
    if files == 0 then put("No Org files: set org_agenda_files or notes_directory", "shadow") newline() end
  end

  edit.replace(buf, 0, buf:len(), table.concat(parts):gsub("\n$", ""), { undo = false, force = true })
  decor.set(buf, NS, spans)
  buf.rows, buf.days = rows, days
end

local function agenda_buffer()
  local buf = buffer.current()
  if buf and buf.major_mode == MODE then return buf end
  echo.error("Not in the agenda")
end

-- Draws again and stays on the same heading, else on the same line.
local function redraw(buf)
  local v = view.current()
  local line = buf:byte_to_line(v:point())
  local old = buf.rows[line]
  draw(buf)
  if old and not (buf.rows[line] and buf.rows[line].entry.heading == old.entry.heading) then
    for l, r in pairs(buf.rows) do
      if r.entry.path == old.entry.path and r.entry.heading == old.entry.heading and r.kind == old.kind then
        line = l
        break
      end
    end
  end
  v:set_point(buf:line_to_byte(math.min(line, buf:line_count() - 1)))
  v:ensure_visible()
end

local function show(state)
  local buf = buffer.get_or_create(NAME, { special = true, read_only = true })
  if buf.major_mode ~= MODE then modes.set_major(buf, MODE) end
  buf.agenda = state
  draw(buf)
  window.display_buffer(buf, { select = true })
  view.current():set_point(0)
end

---------------------------------------------------------------------------
-- Commands
---------------------------------------------------------------------------

commands.define("org_agenda", function() show { span = 7 } end,
  "Show the dates of the agenda files for the coming week")

commands.define("org_todo_list", function() show {} end,
  "List every open todo of the agenda files")

-- Defines a command that changes what the agenda shows.
local function on_dates(name, change, description)
  commands.define(name, function()
    local buf = agenda_buffer()
    if not buf then return end
    if not buf.agenda.span then
      echo.show("The todo list has no dates; C-c a a shows the week")
      return
    end
    change(buf.agenda)
    draw(buf)
    view.current():set_point(0)
  end, description)
end

on_dates("org_agenda_later", function(s) s.first = (s.first or today_number()) + s.span end,
  "Show the following days in the agenda")
on_dates("org_agenda_earlier", function(s) s.first = (s.first or today_number()) - s.span end,
  "Show the days before in the agenda")
on_dates("org_agenda_today", function(s) s.first = nil end, "Go back to today in the agenda")
on_dates("org_agenda_day", function(s) s.span = 1 end, "Show one day in the agenda")
on_dates("org_agenda_week", function(s) s.span = 7 end, "Show seven days in the agenda")

commands.define("org_agenda_refresh", function()
  local buf = agenda_buffer()
  if buf then redraw(buf) end
end, "Read the agenda files again")

local function current_row(buf)
  local r = buf.rows[buf:byte_to_line(view.current():point())]
  if not r then echo.error("No heading on this line") end
  return r
end

-- The entry's line in buf, or nil with a message when the heading is not there any more.
local function find_heading(buf, entry)
  local function matches(line)
    local ls, le = buf:line_bounds(line)
    return buf:read(ls, le - ls) == entry.heading
  end
  if entry.line < buf:line_count() and matches(entry.line) then return entry.line end
  echo.error("The heading has changed; press g to read the files again")
end

commands.define("org_agenda_open", function()
  local buf = agenda_buffer()
  local r = buf and current_row(buf)
  if not r then return end
  local target = require("cmd.files").visit(r.entry.path, true)
  if not target then return end
  local line = find_heading(target, r.entry)
  if not line then return end
  local v = view.current()
  v:set_point(target:line_to_byte(line))
  fold.reveal(v, v:point())
  v:ensure_visible()
end, "Visit the heading on this line in another window")

-- The buffer of a file, opened without showing it.
local function background_buffer(path)
  local buf = buffer.find_by_path(path)
  if buf then return buf end
  if require("cmd.files").newer_autosave(path) then
    echo.error("There is an autosave of " .. path .. "; press RET to open it and decide")
    return nil
  end
  buf = buffer.new()
  local ok, err = buf:load(path)
  if not ok then
    buffer.kill(buf)
    echo.error("Cannot open " .. path .. ": " .. tostring(err))
    return nil
  end
  hooks.run("buffer_opened", buf)
  if buf.major_mode ~= "org-mode" then modes.set_major(buf, "org-mode") end
  return buf
end

commands.define("org_agenda_todo", function()
  local buf = agenda_buffer()
  local r = buf and current_row(buf)
  if not r then return end
  local target = background_buffer(r.entry.path)
  if not target then return end
  if target:disk_state() ~= "same" then
    echo.error("The file changed on disk; press RET to open it first")
    return
  end
  local line = find_heading(target, r.entry)
  if not line then return end
  local dirty = target:is_dirty()
  local message = require("cmd.org_todo").cycle(target, line)
  if not message then return end
  if dirty then
    message = message .. "; not saved, the file had unsaved changes"
  else
    local ok, err = target:save()
    if not ok then message = message .. "; not saved: " .. tostring(err) end
  end
  redraw(buf)
  echo.show(message)
end, "Change the todo state of the heading on this line")

local map = keymap.new()
for keys, cmd in pairs {
  enter = "org_agenda_open", t = "org_agenda_todo", g = "org_agenda_refresh",
  f = "org_agenda_later", b = "org_agenda_earlier", ["."] = "org_agenda_today",
  d = "org_agenda_day", w = "org_agenda_week", n = "next_line", p = "previous_line",
  q = "quit_list_window",
} do
  keymap.bind(map, keys, cmd)
end
modes.define_major(MODE, {
  label = "Agenda",
  keymap = map,
  doc = "RET visits, t changes the state, f and b go on and back, . today, d day, w week, g reads again, q quits.",
})

return M
