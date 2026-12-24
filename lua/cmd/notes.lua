-- cmd.notes: Denote-style notes: new, journal, find, search, rename, insert and follow links.
--
-- Commands
--   notes_new         C-c n n   ask title and tags, then open a new unsaved note buffer (C-u
--                               asks for the format first); the directory is created only
--                               after confirmation when missing; nothing is written until save
--   notes_journal     C-c n j   open today's note tagged journal or create it; another call
--                               the same day adds a time heading
--   notes_find        C-c n f   pick a note by title, tags and date from the names, newest
--                               first, with preview
--   notes_search      C-c n s   search note contents with rg (the existing search_files UI)
--   notes_insert_link C-c n l   pick a note and insert a denote: link at point
--   notes_rename      C-c n r   change the title in the file name and in the front matter, and
--                               save; on any failure neither changes
--   C-c C-o in Org and Markdown follows denote: links (cmd.doc_edit calls follow_link).
--
-- Variables
--   notes_directory      directory of the notes (default "~/notes")
--   notes_format         "org" or "markdown" (default "org")
--   notes_journal_title  title of a new journal note (default "Journal")
local buffer = require "buffer"
local commands = require "commands"
local core = require "core"
local echo = require "echo"
local edit = require "edit"
local fileops = require "fileops"
local hooks = require "hooks"
local modes = require "modes"
local notes = require "notes"
local preview = require "preview"
local prompt = require "prompt"
local undo = require "undo"
local vars = require "vars"
local view = require "view"
local window = require "window"

local M = {}

vars.define("notes_directory", {
  default = "~/notes",
  type = "string",
  doc = "Directory holding Denote-style notes.",
})

vars.define("notes_format", {
  default = "org",
  type = "string",
  validate = function(v)
    if v == "org" or v == "markdown" then return true end
    return nil, "expected \"org\" or \"markdown\""
  end,
  doc = "Note format: \"org\" or \"markdown\".",
})

vars.define("notes_journal_title", {
  default = "Journal",
  type = "string",
  doc = "Title given to a new journal note.",
})

---------------------------------------------------------------------------
-- Directory and note listing
---------------------------------------------------------------------------

local function notes_dir()
  local raw = vars.get("notes_directory")
  if type(raw) ~= "string" or raw == "" then
    echo.error("notes_directory is not set")
    return nil
  end
  return buffer.normalize_path(raw)
end

local function dir_exists(dir)
  local st = core.file.stat(dir)
  return st ~= nil and st.is_dir == true
end

local function ensure_dir(dir)
  local st = core.file.stat(dir)
  if st then
    if st.is_dir then return true end
    echo.error("Notes directory is not a directory: " .. dir)
    return false
  end
  if not prompt.yes_no("Notes directory " .. dir .. " does not exist; create it?") then
    echo.show("Cancelled")
    return false
  end
  local ok, err = fileops.mkdir_p(dir)
  if not ok then
    echo.error("Cannot create notes directory: " .. tostring(err))
    return false
  end
  return true
end

local function join(dir, name)
  return dir == "/" and ("/" .. name) or (dir .. "/" .. name)
end

local function basename(path)
  return path and (path:match("([^/]+)$") or path)
end

local function under_dir(path, dir)
  path = buffer.normalize_path(path)
  if dir == "/" then return path:sub(1, 1) == "/" end
  return path == dir or path:sub(1, #dir + 1) == dir .. "/"
end

local function note_entries(dir)
  local names = core.file.list(dir)
  if not names then return {} end
  local out = {}
  for i = 1, #names do
    local entry = names[i]
    if entry:sub(-1) ~= "/" then
      local e = notes.parse_name(entry)
      if e then
        e.name = entry
        e.path = join(dir, entry)
        out[#out + 1] = e
      end
    end
  end
  table.sort(out, function(a, b)
    if a.id ~= b.id then return a.id > b.id end
    return a.name < b.name
  end)
  return out
end

local function all_ids(dir)
  local set = {}
  if dir_exists(dir) then
    local names = core.file.list(dir) or {}
    for i = 1, #names do
      local entry = names[i]
      if entry:sub(-1) ~= "/" then
        local e = notes.parse_name(entry)
        if e then set[e.id] = true end
      end
    end
  end
  for _, b in ipairs(buffer.list()) do
    if b.alive and b.path and under_dir(b.path, dir) then
      local e = notes.parse_name(basename(b.path) or "")
      if e then set[e.id] = true end
    end
  end
  return set
end

local function existing_tags(dir)
  local seen, out = {}, {}
  if not dir_exists(dir) then return out end
  local names = core.file.list(dir) or {}
  for i = 1, #names do
    local entry = names[i]
    if entry:sub(-1) ~= "/" then
      local e = notes.parse_name(entry)
      if e then
        for _, tag in ipairs(e.tags) do
          if not seen[tag] then
            seen[tag] = true
            out[#out + 1] = tag
          end
        end
      end
    end
  end
  table.sort(out)
  return out
end

---------------------------------------------------------------------------
-- Prompts
---------------------------------------------------------------------------

local function prompt_format()
  local current = vars.get("notes_format") or "org"
  if commands.prefix_arg == nil then return current end
  local answer = prompt.read("Note format (org/markdown)", {
    initial = current,
    complete = function(text)
      local low = text:lower()
      if low ~= "" and ("org"):sub(1, #low) == low then return "org" end
      if low ~= "" and ("markdown"):sub(1, #low) == low then return "markdown" end
      return text
    end,
  })
  if answer == nil then return nil end
  local low = answer:lower()
  if low == "md" then low = "markdown" end
  if low ~= "org" and low ~= "markdown" then
    echo.error("Unknown notes format: " .. answer)
    return nil
  end
  return low
end

local function tag_source(tags)
  local cands = {}
  for i = 1, #tags do cands[i] = { text = tags[i] } end
  return {
    category = "name",
    sort = "alpha",
    styles = { "orderless" },
    boundary = function(input)
      local last = 0
      for i = 1, #input do
        local c = input:sub(i, i)
        if c == "," or c == " " or c == "\t" then last = i end
      end
      return last
    end,
    candidates = function() return cands end,
  }
end

local function prompt_tags(dir)
  local answer = prompt.read("Tags", { source = tag_source(existing_tags(dir)) })
  if answer == nil then return nil end
  return notes.normalize_tags(answer)
end

---------------------------------------------------------------------------
-- New note buffer
---------------------------------------------------------------------------

local function open_new_note(dir, name, content)
  local buf = buffer.new(name)
  buf:visit_new(join(dir, name))
  edit.insert(buf, 0, content, { undo = false })
  undo.reset(buf)
  hooks.run("buffer_opened", buf)
  if not buf.major_mode then modes.auto_mode(buf) end
  local win = window.current()
  if win then
    window.set_buffer(win, buf)
  else
    buffer.set_current(buf)
    local v = view.current()
    if v then v:set_buffer(buf) end
  end
  local v = view.current()
  if v and v.buf == buf then
    v:set_point(buf:len())
    v:ensure_visible()
  end
  return buf
end

commands.define("notes_new", function()
  local dir = notes_dir()
  if not dir then return end
  local format = prompt_format()
  if not format then return end
  local title = prompt.read("Note title")
  if title == nil then return end
  local tags = prompt_tags(dir)
  if tags == nil then return end
  if not ensure_dir(dir) then return end
  local t = os.time()
  local id = notes.unique_id(notes.id_for_time(t), all_ids(dir))
  local name = notes.build_name({ id = id, title = title, tags = tags, format = format })
  local content = notes.front_matter({
    title = title, tags = tags, identifier = id, timestamp = t,
  }, format)
  open_new_note(dir, name, content)
end, "Create a new note (C-u: ask for the format)")

---------------------------------------------------------------------------
-- Journal
---------------------------------------------------------------------------

local function has_tag(tags, wanted)
  for _, tag in ipairs(tags) do
    if tag:lower() == wanted then return true end
  end
  return false
end

local function find_open_journal(dir, today)
  local best
  for _, b in ipairs(buffer.list()) do
    if b.alive and b.path and under_dir(b.path, dir) then
      local e = notes.parse_name(basename(b.path) or "")
      if e and e.day_key == today and has_tag(e.tags, "journal") then
        if not best or e.id > best.id then best = { id = e.id, buf = b } end
      end
    end
  end
  return best and best.buf or nil
end

local function append_time_heading(buf, format, t)
  local heading = (format == "markdown" and "# " or "* ") .. os.date("%H:%M", t)
  local text = buf:text()
  local prefix = ""
  if #text > 0 then
    if text:sub(-1) ~= "\n" then prefix = "\n\n"
    elseif text:sub(-2) ~= "\n\n" then prefix = "\n" end
  end
  local ins = prefix .. heading .. "\n"
  edit.insert(buf, #text, ins)
  local v = view.current()
  if v and v.buf == buf then
    v:set_point(buf:len())
    v:ensure_visible()
  end
end

commands.define("notes_journal", function()
  local dir = notes_dir()
  if not dir then return end
  local t = os.time()
  local today = notes.id_for_time(t):sub(1, 8)

  local buf = find_open_journal(dir, today)
  if not buf and dir_exists(dir) then
    for _, e in ipairs(note_entries(dir)) do
      if e.day_key == today and has_tag(e.tags, "journal") then
        buf = require("cmd.files").visit(e.path)
        break
      end
    end
  end

  if not buf then
    if not ensure_dir(dir) then return end
    local format = vars.get("notes_format") or "org"
    local title = vars.get("notes_journal_title") or "Journal"
    local tags = { "journal" }
    local id = notes.unique_id(notes.id_for_time(t), all_ids(dir))
    local name = notes.build_name({ id = id, title = title, tags = tags, format = format })
    local content = notes.front_matter({
      title = title, tags = tags, identifier = id, timestamp = t,
    }, format)
    open_new_note(dir, name, content)
    return
  end

  local win = window.current()
  if win and view.current() and view.current().buf ~= buf then
    window.set_buffer(win, buf)
  end
  local format = notes.format_for_path(buf.path or "")
  append_time_heading(buf, format, t)
end, "Open today's journal note, or create it")

---------------------------------------------------------------------------
-- Finding and links
---------------------------------------------------------------------------

local function note_source(entries)
  local cands = {}
  for i = 1, #entries do
    local e = entries[i]
    local parts = { e.date .. " " .. e.time }
    if e.title ~= "" then parts[#parts + 1] = e.title end
    if #e.tags > 0 then parts[#parts + 1] = table.concat(e.tags, " ") end
    local text = table.concat(parts, "  ")
    cands[i] = {
      id = e.id,
      text = text,
      data = { abs = e.path, entry = e },
    }
  end
  return {
    category = "name",
    sort = "none",
    preselect = "first",
    styles = { "orderless" },
    candidates = function() return cands end,
  }
end

local function prompt_note(label, entries, with_preview)
  local src = note_source(entries)
  local p = with_preview and preview.start() or nil
  local state
  local function show(cand)
    if not p then return end
    if not cand then p.reset(); return end
    local abs = cand.data.abs
    local open = buffer.find_by_path(abs)
    if open then
      p.show(open, 0)
    else
      local ok = p.show_file(abs, 0, nil, cand.data.entry.name)
      if not ok then p.reset() end
    end
  end
  local answer = prompt.read(label, {
    source = src,
    on_select = function(_, st, cand)
      state = st
      show(cand)
    end,
    on_done = function()
      if p then p.finish() end
    end,
  })
  if answer == nil then return nil, nil, p end
  local cand = state and state.choice
  if not cand and answer ~= "" then
    for _, c in ipairs(src.candidates()) do
      if c.text == answer or c.id == answer then cand = c; break end
    end
  end
  return cand, answer, p
end

commands.define("notes_find", function()
  local dir = notes_dir()
  if not dir then return end
  if not dir_exists(dir) then
    echo.error("Notes directory does not exist: " .. dir)
    return
  end
  local entries = note_entries(dir)
  if #entries == 0 then
    echo.show("No notes in " .. dir)
    return
  end
  local cand, _, p = prompt_note("Find note", entries, true)
  if not cand then
    echo.show("No note selected")
    return
  end
  local abs = cand.data.abs
  local open = buffer.find_by_path(abs)
  if open then
    p.go(open, 0)
  else
    local target = require("cmd.files").visit(abs, false)
    if target then
      local v = view.current()
      if v and v.buf == target then
        v:set_point(0)
        v:ensure_visible()
      end
    end
  end
end, "Find a note by title, tags and date, with preview")

local function note_title(entry)
  local f = io.open(entry.path, "rb")
  if f then
    local head = f:read(8192)
    f:close()
    if head then
      local fm = notes.parse_front_matter(head, entry.format)
      if fm and fm.title and fm.title ~= "" then return fm.title end
    end
  end
  return entry.title ~= "" and entry.title or entry.id
end

commands.define("notes_insert_link", function()
  local dir = notes_dir()
  if not dir then return end
  if not dir_exists(dir) then
    echo.error("Notes directory does not exist: " .. dir)
    return
  end
  local entries = note_entries(dir)
  if #entries == 0 then
    echo.show("No notes in " .. dir)
    return
  end
  local cand = prompt_note("Insert note link", entries, false)
  if not cand then return end
  local buf = buffer.current()
  local v = view.current()
  if not buf or not v then return end
  local entry = cand.data.entry
  local title = note_title(entry)
  local text = notes.format_link(entry.id, title, notes.format_for_buffer(buf))
  local pos = v:point()
  edit.insert(buf, pos, text)
  v:set_point(pos + #text)
end, "Insert a link to a note at point")

commands.define("notes_rename", function()
  local buf = buffer.current()
  local old_name = buf and basename(buf.path)
  local entry = old_name and notes.parse_name(old_name)
  if not entry then
    echo.error("Not a note")
    return
  end
  if buf.read_only then
    echo.error("Buffer is read-only")
    return
  end
  local fm = notes.parse_front_matter(buf:text(), entry.format)
  local title = prompt.read("Rename note", { initial = fm and fm.title or entry.title })
  title = title and title:match("^%s*(.-)%s*$")
  if title == nil or title == "" then
    echo.show("Rename cancelled")
    return
  end

  local from = buf.path
  local on_disk = core.file.lstat(from) ~= nil
  if on_disk and buf:is_dirty()
      and not prompt.yes_no("Renaming saves the note with its unsaved changes; continue?") then
    echo.show("Rename cancelled")
    return
  end
  -- No more questions from here on: what is checked now still holds when the file is written.
  if buf:disk_state() ~= "same" then
    echo.error("Rename refused: the note changed on disk; save or revert it first")
    return
  end
  if on_disk and not core.file.writable(from) then
    echo.error("Rename refused: " .. from .. " is write-protected")
    return
  end
  local name = notes.retitle_name(old_name, title)
  local to = from:sub(1, #from - #old_name) .. name
  if name ~= old_name and (core.file.lstat(to) or buffer.find_by_path(to)) then
    echo.error("Rename refused: " .. name .. " exists")
    return
  end
  local text = buf:text()
  local s, e, line = notes.retitle(text, title, entry.format)
  if not s and e then
    echo.error("Rename refused: " .. e)
    return
  end

  -- The file name, the title in the buffer, then one save. When a later step fails, the name
  -- goes back first: a wrong title in the buffer can still be undone.
  local files = require "cmd.files"
  local keep_autosave = files.autosave_declined(buf)
  local moved = name ~= old_name
  if moved and on_disk then
    local ok, err = fileops.move(from, to)
    if not ok then
      echo.error("Rename failed: " .. tostring(err))
      return
    end
  elseif moved then
    buf:set_path(to)
  end
  local old_line = s and text:sub(s + 1, e)
  local first, last -- the new title line, wherever hooks run by the save move it
  local called, ok, err = pcall(function()
    if s and line ~= old_line then
      undo.boundary(buf)
      edit.replace(buf, s, e, line, { allow_outside_narrow = true })
      undo.boundary(buf)
      first, last = edit.marker(buf, s, true), edit.marker(buf, s + #line)
    end
    if on_disk and buf:is_dirty() then return buf:save() end
    return true
  end)
  if not called then ok, err = false, ok end
  if not ok then
    if moved and on_disk then
      local back, berr = fileops.move(to, from)
      if not back then
        err = tostring(err) .. "; the file is still named " .. name .. ": " .. tostring(berr)
      end
    elseif moved then
      buf:set_path(from)
    end
    echo.error("Rename failed: " .. tostring(err))
    if first and last.pos > first.pos then
      buffer.with_writable(buf, function()
        edit.replace(buf, first.pos, last.pos, old_line, { allow_outside_narrow = true })
      end)
    end
    return
  end
  if moved and on_disk and not keep_autosave then files.remove_autosave(from) end
  echo.show("Renamed to " .. name .. (s and "" or "; the note has no title line"))
end, "Rename the current note: file name and title together")

commands.define("notes_search", function()
  local dir = notes_dir()
  if not dir then return end
  if not dir_exists(dir) then
    echo.error("Notes directory does not exist: " .. dir)
    return
  end
  require("cmd.grep").search(dir)
end, "Search note contents with rg")

-- Used by doc_open_link (C-c C-o) when the target starts with "denote:".
function M.follow_link(buf, v, rest)
  local id, search = rest:match("^([^:]+)::(.*)$")
  if not id then id = rest end
  local dir = notes_dir()
  if not dir then return end
  if not dir_exists(dir) then
    echo.error("Notes directory does not exist: " .. dir)
    return
  end
  local path
  local names = core.file.list(dir) or {}
  for i = 1, #names do
    local entry = names[i]
    if entry:sub(-1) ~= "/" then
      local e = notes.parse_name(entry)
      if e and e.id == id then path = join(dir, entry); break end
    end
  end
  if not path then
    echo.error("Note not found: " .. id)
    return
  end
  require("cmd.doc_edit").follow_file_link(buf, path, search)
end

return M
