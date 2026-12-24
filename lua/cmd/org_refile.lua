-- cmd.org_refile: moving a heading with everything below it.
--
-- Commands (Org)
--   org_refile           C-c C-w                choose a heading of this file or of the agenda
--                                               files, or a file; it becomes its last child
--   org_archive_subtree  C-c C-x C-s, C-c $     move it to FILE_archive, with where it came
--                                               from as properties, as Org does
--
-- The other file is saved first and only then is the heading taken out here, so that a copy
-- is on disk at every moment. This file is saved when it had no other changes and the other
-- one was saved.
local background = require "background"
local buffer = require "buffer"
local commands = require "commands"
local core = require "core"
local echo = require "echo"
local edit = require "edit"
local keymap = require "keymap"
local modes = require "modes"
local narrow = require "narrow"
local org_date = require "org_date"
local org_todo = require "cmd.org_todo"
local prompt = require "prompt"
local undo = require "undo"
local vars = require "vars"
local view = require "view"

local M = {}

-- The subtree at point: { buf, tree, sec, start, finish, line, last_line, text, from, to, up }. from,
-- to and up (its parent heading) are markers: saving the other file can change this one, when
-- both are the same.
local function subtree_at_point()
  local buf = buffer.current()
  local h, sec, line, tree = org_todo.heading_at_point(buf)
  if not h then return nil end
  if buf.read_only then
    echo.error("Buffer is read-only")
    return nil
  end
  local _, last_line = tree:subtree(sec)
  local start = buf:line_to_byte(line)
  local finish = last_line + 1 < buf:line_count() and buf:line_to_byte(last_line + 1) or buf:len()
  local lo, hi = narrow.bounds(buf)
  if start < lo or finish > hi then
    echo.error("Outside narrowed region")
    return nil
  end
  local parent = tree:parent(sec)
  return {
    buf = buf, tree = tree, sec = sec, start = start, finish = finish, line = line, last_line = last_line,
    text = sec.text, from = edit.marker(buf, start, true), to = edit.marker(buf, finish),
    up = parent and edit.marker(buf, buf:line_to_byte(tree:line_start_of(parent._section)), true),
  }
end

-- Its text with the heading at `level`, tags aligned again, ending in a line break.
local function text_at_level(sub, level)
  local delta = level - sub.sec.heading.level
  local parts = {}
  local i = sub.tree:ord(sub.sec)
  local sec = sub.sec
  while sec and (sec == sub.sec or sec.heading.level > sub.sec.heading.level) do
    local line, rest = sec.text:match("^([^\n]*)(.*)$")
    if delta ~= 0 then
      line = string.rep("*", sec.heading.level + delta) .. line:match("^%*+(.*)$")
      line = org_todo.realign(line, vars.get("org_tags_column", sub.buf))
    end
    parts[#parts + 1] = line .. rest
    i = i + 1
    sec = sub.tree.sections[i]
  end
  local text = table.concat(parts)
  return text:sub(-1) == "\n" and text or text .. "\n"
end

-- Takes the subtree out and saves when that is safe; `count` updates the parent's statistics
-- cookie. Returns what to add to the message.
local function take_out(sub, state, count)
  local buf, v = sub.buf, view.current()
  if not background.still_holds(buf, sub.from, sub.to, sub.text) then
    return "; it is still here too: saving changed the text around it"
  end
  local keep = background.keep_unsaved(buf)
  undo.boundary(buf)
  edit.delete(buf, sub.from.pos, sub.to.pos)
  if count and sub.up then org_todo.update_cookie(buf, buf:byte_to_line(sub.up.pos)) end
  undo.boundary(buf)
  if v.buf == buf then v:set_point(math.min(sub.from.pos, buf:len())) end
  if state == "unsaved" then return "; save both files" end
  if keep then return "; this file is not saved: " .. keep end
  if not buf.path or buf:disk_state() ~= "same" then return "; this file is not saved" end
  local ok, err = buf:save()
  return ok and "" or "; this file is not saved: " .. tostring(err)
end

local function unchanged(sub)
  return sub.buf.alive and sub.buf.gen == sub.gen
end

---------------------------------------------------------------------------
-- Refile
---------------------------------------------------------------------------

-- Lines read from a file keep the "\r" that a buffer may not have.
local function without_cr(line) return (line:gsub("\r$", "")) end

-- Adds the headings of a text to places: { text, data = { path, line, heading, level, name } }.
local function add_headings(places, text, file, name, skip_from, skip_to)
  places[#places + 1] = { text = name, data = { path = file, level = 0, name = name } }
  if text:sub(1, 1) ~= "*" and not text:find("\n*", 1, true) then return end
  local line, above = 0, {}
  for content in (text .. "\n"):gmatch("([^\n]*)\n") do
    local stars, title = content:match("^(%*+)[ \t]+(.-)[ \t\r]*$")
    if stars and not (skip_from and line >= skip_from and line <= skip_to) then
      title = title:gsub("[ \t]+:[^%s]+:$", "")
      for level = #above, #stars, -1 do above[level] = nil end
      for level = #above + 1, #stars - 1 do above[level] = "" end
      above[#stars] = title
      local path = {}
      for _, t in ipairs(above) do
        if t ~= "" then path[#path + 1] = t end
      end
      local label = name .. " / " .. table.concat(path, " / ")
      places[#places + 1] = {
        text = label,
        data = { path = file, line = line, heading = without_cr(content), level = #stars, name = label },
      }
    end
    line = line + 1
  end
end

local function read_file(path)
  local f = io.open(path, "rb")
  if not f then return nil end
  local text = f:read("*a")
  f:close()
  return text
end

local function refile_places(sub)
  local places, seen = {}, {}
  local here = sub.buf
  add_headings(places, here:text(), nil, here.name, sub.line, sub.last_line)
  if here.path then seen[core.file.realpath(here.path) or here.path] = true end
  for _, file in ipairs(require("cmd.org_agenda").paths()) do
    if not seen[file.real] then
      seen[file.real] = true
      local open = buffer.find_by_path(file.path)
      local text = open and open:text() or read_file(file.path)
      if text then add_headings(places, text, file.path, file.path:match("([^/]+)$")) end
    end
  end
  return places
end

-- Where the last child of the chosen heading goes in buf, or nil and why not.
local function place_in(buf, to)
  if to.level == 0 then return buf:len() end
  if to.line >= buf:line_count() or without_cr(buf:line_text(to.line)) ~= to.heading then
    return nil, "that heading has changed; choose again"
  end
  local tree = org_todo.tree_of(buf)
  local h = tree:heading_at(to.line)
  if not h or tree:line_start_of(h._section) ~= to.line then return nil, "that heading has changed; choose again" end
  local _, last = tree:subtree(h._section)
  return last + 1 < buf:line_count() and buf:line_to_byte(last + 1) or buf:len()
end

local function broken_before(buf, pos, text)
  return pos > 0 and buf:read(pos - 1, 1) ~= "\n" and "\n" .. text or text
end

commands.define("org_refile", function()
  local sub = subtree_at_point()
  if not sub then return end
  sub.gen = sub.buf.gen
  local places = refile_places(sub)
  local state
  local answer = prompt.read("Move heading to", {
    source = {
      category = "name", sort = "none", preselect = "first", styles = { "orderless" },
      candidates = function() return places end,
    },
    on_select = function(_, st) state = st end,
  })
  local choice = answer and state and state.choice
  if not choice then
    echo.show("Not moved")
    return
  end
  if not unchanged(sub) then
    echo.error("Not moved: the text has changed")
    return
  end
  local to = choice.data
  local text = text_at_level(sub, to.level + 1)

  if not to.path then
    local buf, v = sub.buf, view.current()
    local pos, why = place_in(buf, to)
    if not pos then
      echo.error("Not moved: " .. why)
      return
    end
    -- One undo step. The later place first, so that the other stays where it is.
    undo.boundary(buf)
    if pos >= sub.finish then
      edit.insert(buf, pos, broken_before(buf, pos, text), { allow_outside_narrow = true })
      edit.delete(buf, sub.start, sub.finish)
    else
      edit.delete(buf, sub.start, sub.finish)
      edit.insert(buf, pos, broken_before(buf, pos, text), { allow_outside_narrow = true })
    end
    undo.boundary(buf)
    v:set_point(math.min(pos <= sub.start and sub.start + #text or sub.start, buf:len()))
    echo.show("Moved to " .. to.name)
    return
  end

  local done, why = background.insert(to.path, function(buf)
    if buf.major_mode ~= "org-mode" then modes.set_major(buf, "org-mode") end
    local pos, reason = place_in(buf, to)
    if not pos then return nil, reason end
    return pos, broken_before(buf, pos, text)
  end)
  if not done then
    echo.error("Not moved: " .. why)
    return
  end
  echo.show("Moved to " .. to.name .. take_out(sub, done))
end, "Move the current heading and everything below it under another heading")

---------------------------------------------------------------------------
-- Archive
---------------------------------------------------------------------------

-- Where this heading is archived: the file, or nil and why not.
local function archive_file(sub)
  local path = sub.buf.path
  local location = org_todo.inherited_property(sub.tree, sub.sec, "ARCHIVE") or "%s_archive::"
  local file, heading = location:match("^(.-)::(.*)$")
  if not file or heading ~= "" or file == "" then
    return nil, "cub can only archive to a file, not to " .. location
  end
  local dir, name = path:match("^(.*/)([^/]*)$")
  file = file:gsub("%%s", function() return name end)
  if file:sub(1, 1) == "~" then file = (os.getenv("HOME") or "~") .. file:sub(2) end
  return file:sub(1, 1) == "/" and file or dir .. file
end

local function shown_path(path)
  local home = os.getenv("HOME")
  if home and path:sub(1, #home + 1) == home .. "/" then return "~" .. path:sub(#home + 1) end
  return path
end

local PLANNING = { SCHEDULED = true, DEADLINE = true, CLOSED = true }

-- The subtree's text with `props` ({ name, value } in order) set in its property drawer.
local function with_properties(text, props)
  local at = text:find("\n", 1, true) + 1
  if PLANNING[(text:match("^[ \t]*(%a+):", at) or ""):upper()] then at = text:find("\n", at, true) + 1 end
  local lines, line_of = {}, {}
  local rest = at
  local pos = text:match("^[ \t]*:[Pp][Rr][Oo][Pp][Ee][Rr][Tt][Ii][Ee][Ss]:[ \t]*\n()", at)
  while pos do
    local line, after = text:match("^([^\n]*\n)()", pos)
    local key = line and line:match("^[ \t]*:([^%s:]+):")
    if not key or key:upper() == "END" and not line:find("^[ \t]*:%a+:[ \t]*\n") then -- not a property drawer
      lines, line_of = {}, {}
      break
    end
    pos = after
    if key:upper() == "END" then
      rest = after
      break
    end
    lines[#lines + 1] = line
    line_of[key:upper()] = line_of[key:upper()] or #lines
  end
  for _, p in ipairs(props) do
    lines[line_of[p[1]] or #lines + 1] = ":" .. p[1] .. ": " .. p[2] .. "\n"
  end
  return text:sub(1, at - 1) .. ":PROPERTIES:\n" .. table.concat(lines) .. ":END:\n" .. text:sub(rest)
end

-- A title as Org puts it in an outline path: no statistics cookies, links by what they show.
local function outline_title(title)
  title = title:gsub("%[%d+%%%]", ""):gsub("%[%d+/%d+%]", "")
  title = title:gsub("%[%[[^%[%]]+%]%[([^%[%]]+)%]%]", "%1"):gsub("%[%[([^%[%]]+)%]%]", "%1")
  return title:match("^%s*(.-)%s*$")
end

commands.define("org_archive_subtree", function()
  local sub = subtree_at_point()
  if not sub then return end
  local path = sub.buf.path
  if not path then
    echo.error("Save this file first")
    return
  end
  local file, why = archive_file(sub)
  if not file then
    echo.error("Not archived: " .. why)
    return
  end
  local now = os.date("*t")
  local h = sub.sec.heading
  local props = {
    { "ARCHIVE_TIME", string.format("%s %s %02d:%02d", org_date.format_iso(now),
      org_date.day_name(now.year, now.month, now.day), now.hour, now.min) },
    { "ARCHIVE_FILE", shown_path(path) },
  }
  local outline, up = {}, sub.tree:parent(sub.sec)
  while up do
    table.insert(outline, 1, outline_title(up.title))
    up = sub.tree:parent(up)
  end
  if outline[1] then props[#props + 1] = { "ARCHIVE_OLPATH", table.concat(outline, "/") } end
  props[#props + 1] = { "ARCHIVE_CATEGORY",
    org_todo.inherited_property(sub.tree, sub.sec, "CATEGORY") or (path:match("([^/]+)$"):gsub("%.org$", "")) }
  if h.todo then props[#props + 1] = { "ARCHIVE_TODO", h.todo } end
  local own, tags = {}, {}
  for _, tag in ipairs(h.tags) do own[tag] = true end
  for _, tag in ipairs(org_todo.inherited_tags(sub.tree, sub.sec)) do
    if not own[tag] then tags[#tags + 1] = tag end
  end
  if tags[1] then props[#props + 1] = { "ARCHIVE_ITAGS", table.concat(tags, " ") } end
  local text = with_properties(text_at_level(sub, 1), props)

  local done
  done, why = background.insert(file, function(buf)
    local pos = buf:len()
    local tail = buf:read(math.max(0, pos - 2), math.min(2, pos))
    local gap = (tail == "\n\n" or tail == "") and "" or tail:sub(-1) == "\n" and "\n" or "\n\n"
    return pos, gap .. text
  end, "#    -*- mode: org -*-\n\n\nArchived entries from file " .. shown_path(path) .. "\n\n\n")
  if not done then
    echo.error("Not archived: " .. why)
    return
  end
  echo.show("Archived in " .. file:match("([^/]+)$") .. take_out(sub, done, h.todo ~= nil))
end, "Move the current heading and everything below it to the archive file")

local spec = modes.get_major("org-mode")
keymap.bind(spec.keymap, "C-c C-w", "org_refile")
keymap.bind(spec.keymap, "C-c C-x C-s", "org_archive_subtree")
keymap.bind(spec.keymap, "C-c $", "org_archive_subtree")

return M
