-- cmd.register: registers and bookmarks.
--
-- A register is named by one character, read as one key.
--   point_to_register      C-x r SPC   buffer and position, following edits; with C-u the
--                                      window layout. A killed buffer leaves its file name.
--   jump_to_register       C-x r j     goes to the position, or restores the window layout
--   copy_to_register       C-x r s     copies the region (the rectangle in rectangle mark
--                                      mode); with C-u deletes it too
--   insert_register        C-x r i     inserts the text, rectangle or number
--   window_configuration_to_register  C-x r w
--   number_to_register     C-x r n     the prefix, else the number at point (point moves past)
--   increment_register     C-x r +     adds the prefix (default 1) to a number; appends the
--                                      region to text or to an empty register
--   list_registers                     *Registers*
-- A window layout restores the windows whose buffers still exist.
--
-- Bookmarks name a place in a file by position and the text around it, which is searched for
-- when the file changed.
--   bookmark_set           C-x r m
--   bookmark_jump          C-x r b
--   list_bookmarks         C-x r l     *Bookmark List*: RET jump, d flag for deletion, u
--                                      unflag, x delete the flagged, r rename, g refresh, q quit
--   bookmark_delete
-- Variable bookmark_file (nil = $XDG_STATE_HOME/cub/bookmarks or ~/.local/state/cub/bookmarks;
-- headless runs keep bookmarks in memory). The file is rewritten atomically on every change,
-- is never executed, and is left alone when it cannot be read.
local core = require "core"
local buffer = require "buffer"
local commands = require "commands"
local echo = require "echo"
local edit = require "edit"
local hooks = require "hooks"
local keymap = require "keymap"
local minibuffer = require "minibuffer"
local modes = require "modes"
local prompt = require "prompt"
local sources = require "completion_sources"
local vars = require "vars"
local view = require "view"
local window = require "window"
local basic = require "cmd.basic"
local rect = require "cmd.rect"

local M = {}

local registers = {} -- name -> { kind = "point"|"file"|"dead"|"text"|"rect"|"number"|"window" }

local function in_prompt()
  local s = minibuffer.active()
  if s and view.current() == s.view then
    echo.error("Not available in the minibuffer")
    return true
  end
  return false
end

local function push_mark(pos)
  local buf, v = buffer.current(), view.current()
  basic.push_mark(pos, (buf._mark_ever_set or v.mark_active) and v:raw_mark() or nil)
end

-- Shows the file or directory at `path` in the selected window; returns its buffer.
local function visit(path)
  local buf = buffer.find_by_path(path)
  if buf then
    window.set_buffer(window.current(), buf)
    return buf
  end
  local st, err = core.file.stat(path)
  if st and st.is_dir then
    buf, err = require("dired").open(path)
  elseif st then
    buf = buffer.new()
    local ok
    ok, err = buf:load(path)
    if not ok then
      buffer.kill(buf)
      buf = nil
    end
  end
  if not buf then
    echo.error("Cannot visit " .. path .. ": " .. tostring(err))
    return nil
  end
  window.set_buffer(window.current(), buf)
  if not st.is_dir then
    hooks.run("buffer_opened", buf)
    commands.run("recover_autosave")
  end
  return buf
end

---------------------------------------------------------------------------
-- Registers
---------------------------------------------------------------------------

-- Reads the register name; nil when cancelled or not a character.
local function read_register(label)
  echo.show(label .. ": ")
  local key = keymap.read_key()
  if not key then return nil end
  echo.clear()
  if key == "space" then return " " end
  local upper = key:match("^S%-(%l)$")
  if upper then return upper:upper() end
  if #key == 1 or key:match("^[\194-\244][\128-\191]+$") then return key end
  echo.error(key .. " is not a register name")
  return nil
end

local function capture_windows()
  local selected = window.current()
  local root = selected
  while root.parent do root = root.parent end
  local function snap(node)
    if node.view then
      local v = node.view
      return {
        buf = v.buf, point = edit.marker(v.buf, v:point()),
        scroll_line = v.scroll_line, scroll_x = v.scroll_x, selected = node == selected,
      }
    end
    return { dir = node.dir, ratio = node.ratio, a = snap(node.a), b = snap(node.b) }
  end
  return { kind = "window", tree = snap(root) }
end

-- The layout without the windows of killed buffers, or nil.
local function prune(node)
  if not node.dir then return node.buf.alive and node or nil end
  local a, b = prune(node.a), prune(node.b)
  if a and b then return { dir = node.dir, ratio = node.ratio, a = a, b = b } end
  return a or b
end

local function restore_windows(config)
  local tree = prune(config.tree)
  if not tree then
    echo.error("No buffer of that window layout is left")
    return
  end
  window.delete_others(window.current())
  local selected
  local function build(node, win)
    if node.dir then
      local ok, new = pcall(window.split, node.dir, win)
      if not ok then return build(node.a, win) end -- the frame shrank meanwhile
      win.parent.ratio = node.ratio
      window.layout()
      build(node.a, win)
      build(node.b, new)
    else
      window.set_buffer(win, node.buf)
      local v = win.view
      v:deactivate_mark()
      v:set_point(node.point.pos)
      v.scroll_line = math.min(node.scroll_line, node.buf:line_count() - 1)
      v.scroll_x = node.scroll_x
      if node.selected then selected = win end
    end
  end
  build(tree, window.current())
  window.select(selected or window.list()[1])
end

hooks.add("buffer_killed", function(buf)
  for name, r in pairs(registers) do
    if r.kind == "point" and r.buf == buf then
      registers[name] = buf.path and { kind = "file", path = buf.path, pos = r.marker.pos }
        or { kind = "dead" }
    end
  end
end)

commands.define("point_to_register", function()
  local name = read_register("Point to register")
  if not name then return end
  if commands.prefix_arg ~= nil then
    registers[name] = capture_windows()
    return
  end
  local buf = buffer.current()
  registers[name] = { kind = "point", buf = buf, marker = edit.marker(buf, view.current():point()) }
end, "Store point in a register; with C-u the window layout")

commands.define("window_configuration_to_register", function()
  local name = read_register("Window configuration to register")
  if name then registers[name] = capture_windows() end
end, "Store the window layout in a register")

local function lookup(label)
  local name = read_register(label)
  if not name then return nil end
  if not registers[name] then
    echo.error("Register " .. name .. " is empty")
    return nil
  end
  return registers[name]
end

local function notify_if_outside_narrow(buf, pos)
  local n = package.loaded.narrow
  if n and n.active and n.active(buf) then
    local lo, hi = n.bounds(buf)
    if pos < lo or pos > hi then
      echo.show("Position is outside the narrowed part")
      return true
    end
  end
  return false
end

commands.define("jump_to_register", function()
  if in_prompt() then return end
  local r = lookup("Jump to register")
  if not r then return end
  if r.kind == "point" then
    push_mark(view.current():point())
    window.set_buffer(window.current(), r.buf)
    local pos = r.marker.pos
    view.current():set_point(pos)
    notify_if_outside_narrow(r.buf, pos)
  elseif r.kind == "file" then
    if not prompt.yes_no("Visit file " .. r.path .. " again?") then return end
    push_mark(view.current():point())
    local target = visit(r.path)
    if target then
      view.current():set_point(r.pos)
      notify_if_outside_narrow(target, r.pos)
    end
  elseif r.kind == "window" then
    restore_windows(r)
  elseif r.kind == "dead" then
    echo.error("The register's buffer was killed")
  else
    echo.error("Register doesn't contain a position or window layout")
  end
end, "Jump to the position or window layout in a register")

-- The region as start, finish; nil (with an error) when no mark was ever set.
local function region()
  local buf, v = buffer.current(), view.current()
  if not v.mark_active and not buf._mark_ever_set then
    echo.error("The mark is not set now")
    return nil
  end
  local a, b = v:raw_mark(), v:point()
  if a > b then a, b = b, a end
  return a, b
end

local function delete_range(a, b)
  edit.delete(buffer.current(), a, b)
  view.current():set_point(a)
end

commands.define("copy_to_register", function()
  local name = read_register("Copy to register")
  if not name then return end
  local delete = commands.prefix_arg ~= nil
  if rect.active() then
    registers[name] = { kind = "rect", lines = rect.extract() }
    if delete then rect.delete() end
  else
    local a, b = region()
    if not a then return end
    registers[name] = { kind = "text", text = buffer.current():read(a, b - a) }
    if delete then delete_range(a, b) end
  end
  view.current():deactivate_mark()
end, "Copy the region into a register; with C-u delete it too")

commands.define("insert_register", function()
  local r = lookup("Insert register")
  if not r then return end
  local text
  if r.kind == "text" then
    text = r.text
  elseif r.kind == "number" then
    text = tostring(r.value)
  elseif r.kind == "point" then
    text = tostring(r.marker.pos + 1)
  elseif r.kind == "rect" then
    if rect.active() then rect.delete(true) end
    rect.insert(r.lines)
    return
  else
    echo.error("Register does not contain text")
    return
  end
  if rect.active() then rect.delete() end
  local v = view.current()
  local start = v:selection() or v:point()
  basic.insert_text(text)
  push_mark(start)
end, "Insert the text or number in a register")

commands.define("number_to_register", function()
  local name = read_register("Number to register")
  if not name then return end
  local value
  if commands.prefix_arg ~= nil then
    value = commands.numeric_prefix()
  else
    local buf, v = buffer.current(), view.current()
    local pos = v:point()
    local digits = buf:read(pos, math.min(32, buf:len() - pos)):match("^%-?%d+")
    value = tonumber(digits) or 0
    if digits then v:set_point(pos + #digits) end
  end
  registers[name] = { kind = "number", value = value }
end, "Store the prefix argument, else the number at point, in a register")

commands.define("increment_register", function()
  local name = read_register("Increment register")
  if not name then return end
  local r = registers[name]
  if r and r.kind == "number" then
    r.value = r.value + commands.numeric_prefix(1)
  elseif not r or r.kind == "text" then
    local a, b = region()
    if not a then return end
    local text = buffer.current():read(a, b - a)
    registers[name] = { kind = "text", text = (r and r.text or "") .. text }
    if commands.prefix_arg ~= nil then delete_range(a, b) end
    view.current():deactivate_mark()
  else
    echo.error("Register does not contain a number or text")
  end
end, "Add the prefix to a number register, or append the region to a text register")

local function preview(text)
  local line = text:match("^[^\n]*")
  local cut = math.min(#line, 60)
  while cut > 0 and cut < #line and line:byte(cut + 1) >= 128 and line:byte(cut + 1) < 192 do
    cut = cut - 1
  end
  return line:sub(1, cut) .. ((cut < #text) and "..." or "")
end

local function describe(r)
  if r.kind == "text" then return "text: " .. preview(r.text) end
  if r.kind == "rect" then return "rectangle: " .. preview(table.concat(r.lines, "\n")) end
  if r.kind == "number" then return "number " .. r.value end
  if r.kind == "window" then return "window layout" end
  if r.kind == "file" then return "position " .. (r.pos + 1) .. " in file " .. r.path end
  if r.kind == "dead" then return "position in a killed buffer" end
  return "position " .. (r.marker.pos + 1) .. " in " .. r.buf.name
end

local function sorted_keys(t)
  local keys = {}
  for k in pairs(t) do keys[#keys + 1] = k end
  table.sort(keys)
  return keys
end

-- Shows `text` in the special buffer `name` in major mode `mode` and selects it.
local function show_list(name, mode, text)
  local buf = buffer.get_or_create(name, { special = true, read_only = true })
  if buf.major_mode ~= mode then modes.set_major(buf, mode) end
  edit.replace(buf, 0, buf:len(), text, { undo = false, force = true })
  window.display_buffer(buf, { select = true })
  view.current():set_point(0)
  return buf
end

local function quit_list()
  window.quit_window(window.current(), { kill = true })
end

local registers_map = keymap.new()
keymap.bind(registers_map, "q", "quit_list_window")
modes.define_major("registers-mode", { label = "Registers", keymap = registers_map })
commands.define("quit_list_window", quit_list, "Close a list window and kill its buffer")

commands.define("list_registers", function()
  if in_prompt() then return end
  local lines = {}
  for _, name in ipairs(sorted_keys(registers)) do
    lines[#lines + 1] = (name == " " and "SPC" or name) .. "  " .. describe(registers[name])
  end
  if not lines[1] then
    echo.show("All registers are empty")
    return
  end
  show_list("*Registers*", "registers-mode", table.concat(lines, "\n"))
end, "List the registers in use")

---------------------------------------------------------------------------
-- Bookmarks
---------------------------------------------------------------------------

vars.define("bookmark_file", {
  default = nil,
  type = { nullable = "string" },
  doc = "File bookmarks are kept in; nil is $XDG_STATE_HOME/cub/bookmarks, or "
    .. "~/.local/state/cub/bookmarks (headless runs then keep them in memory).",
})

local ESCAPES = { ["\\"] = "\\\\", ["\t"] = "\\t", ["\n"] = "\\n", ["\r"] = "\\r" }
local UNESCAPES = { ["\\"] = "\\", t = "\t", n = "\n", r = "\r" }

local function escape(s) return (s:gsub("[\\\t\n\r]", ESCAPES)) end
local function unescape(s) return (s:gsub("\\(.)", UNESCAPES)) end

-- The bookmarks in the file at `path` ({} when there is none), or nil and a message.
local function read_bookmarks(path)
  local st, stat_err = core.file.stat(path)
  if not st then
    if stat_err == "not_found" then return {} end
    return nil, stat_err
  end
  local f, open_err = io.open(path, "rb")
  if not f then return nil, open_err end
  local text, read_err = f:read("*a")
  f:close()
  if not text then return nil, read_err end
  local marks = {}
  for line in text:gmatch("[^\n]+") do
    local name, file, pos, front, rear =
      line:match("^([^\t]*)\t([^\t]*)\t(%d+)\t([^\t]*)\t([^\t]*)$")
    if not name then return nil, "not a bookmark file" end
    marks[unescape(name)] = {
      path = unescape(file), pos = tonumber(pos), front = unescape(front), rear = unescape(rear),
    }
  end
  return marks
end

-- Replaces the file at `path` atomically; true, or nil and a message.
local function write_bookmarks(path, marks)
  local lines = {}
  for _, name in ipairs(sorted_keys(marks)) do
    local m = marks[name]
    lines[#lines + 1] = table.concat({
      escape(name), escape(m.path), m.pos, escape(m.front), escape(m.rear),
    }, "\t") .. "\n"
  end
  local dir = ""
  for part in path:match("^(.*)/"):gmatch("[^/]+") do
    dir = dir .. "/" .. part
    if not core.file.stat(dir) then core.file.mkdir(dir, 448) end -- 0700; a failure shows below
  end
  local tmp = core.buf.new()
  local text = table.concat(lines)
  if text ~= "" then core.buf.insert(tmp, 0, text) end
  local ok, err = core.file.write(tmp, path, 384) -- 0600
  core.buf.free(tmp)
  return ok, err
end

local function bookmark_path()
  local path = vars.get("bookmark_file")
  if path then return buffer.normalize_path(path) end
  if core.sys.headless() then return nil end
  local state = os.getenv("XDG_STATE_HOME")
  if not state or state:sub(1, 1) ~= "/" then
    local home = os.getenv("HOME")
    if not home then return nil end
    state = home .. "/.local/state"
  end
  return state .. "/cub/bookmarks"
end

local marks = nil      -- name -> { path, pos, front, rear }
local marks_path = nil -- the file `marks` came from
local unsaved = false  -- the last write failed: memory is newer than the file

-- The bookmarks; `fresh` rereads the file so another session's changes are kept.
local function load_marks(fresh)
  local path = bookmark_path()
  if marks and path == marks_path and not (fresh and path and not unsaved) then return marks end
  if path then
    local read, err = read_bookmarks(path)
    if not read then
      echo.error("Cannot read bookmarks " .. path .. ": " .. tostring(err))
      return nil
    end
    marks = read
  else
    marks = {}
  end
  marks_path, unsaved = path, false
  return marks
end

local function save_marks()
  if not marks_path then return true end
  local ok, err = write_bookmarks(marks_path, marks)
  unsaved = not ok
  if not ok then echo.error("Cannot save bookmarks to " .. marks_path .. ": " .. tostring(err)) end
  return ok
end

local CONTEXT = 16 -- characters kept on each side of a bookmark

local function context(buf, pos)
  local len = buf:len()
  local finish, start = pos, pos
  for _ = 1, CONTEXT do
    if finish < len then finish = buf:next_char(finish) end
    if start > 0 then start = buf:prev_char(start) end
  end
  return buf:read(pos, finish - pos), buf:read(start, pos - start)
end

-- Where the bookmarked text is now: the occurrence closest to the old position of both
-- sides together, else of either. The second result is false when neither is found.
local function relocate(buf, m)
  local len = buf:len()
  local at = math.min(m.pos, len)
  local front, rear = m.front, m.rear
  local function search(needle, offset)
    if needle == "" then return nil end
    local want = math.max(0, math.min(at - offset, len))
    local after = buf:find(needle, want)
    local before = buf:find(needle, want, { backward = true })
    if after and (not before or after - want <= want - before) then return after + offset end
    return before and before + offset
  end
  local pos = search(rear .. front, #rear) or search(front, 0) or search(rear, #rear)
  if pos then return pos, true end
  return at, front == "" and rear == ""
end

local function jump(name)
  local m = marks[name]
  if not m then
    echo.error("No bookmark named " .. name)
    return
  end
  push_mark(view.current():point())
  local buf = visit(m.path)
  if not buf then return end
  local pos, found = relocate(buf, m)
  view.current():set_point(pos)
  if not notify_if_outside_narrow(buf, pos) and not found then
    echo.show("Bookmark " .. name .. ": text not found, using the saved position")
  end
end

local function names_source()
  return sources.names(function() return sorted_keys(marks) end)
end

local function read_bookmark(label)
  if not load_marks() then return nil end
  if not next(marks) then
    echo.error("No bookmarks")
    return nil
  end
  local name = prompt.read(label, { source = names_source() })
  if not name or name == "" then return nil end
  return name
end

commands.define("bookmark_set", function()
  if in_prompt() then return end
  local buf = buffer.current()
  local path = buf.path or (buf.dired and buf.dired.dir)
  if not path then
    echo.error("Buffer is not visiting a file")
    return
  end
  local pos = view.current():point()
  local front, rear = context(buf, pos)
  local default = buf.name
  local name = prompt.read("Set bookmark (default " .. default .. ")")
  if not name then return end
  if name == "" then name = default end
  if not load_marks(true) then return end
  marks[name] = { path = path, pos = pos, front = front, rear = rear }
  if save_marks() then echo.show("Bookmark " .. name .. " set") end
end, "Set a bookmark at point")

commands.define("bookmark_jump", function()
  if in_prompt() then return end
  local name = read_bookmark("Jump to bookmark")
  if name then jump(name) end
end, "Jump to a bookmark")

local function delete_marks(names)
  if not load_marks(true) then return false end
  for _, name in ipairs(names) do marks[name] = nil end
  return save_marks()
end

commands.define("bookmark_delete", function()
  local name = read_bookmark("Delete bookmark")
  if not name then return end
  if not marks[name] then
    echo.error("No bookmark named " .. name)
  elseif delete_marks({ name }) then
    echo.show("Bookmark " .. name .. " deleted")
  end
end, "Delete a bookmark")

---------------------------------------------------------------------------
-- *Bookmark List*
---------------------------------------------------------------------------

local MENU = "*Bookmark List*"

local function width_of(s)
  local _, n = s:gsub("[^\128-\191]", "")
  return n
end

-- Fills the list; point goes to the line of `keep`, else stays on its line number.
local function render(buf, keep)
  local names = sorted_keys(marks)
  local width = 8
  for _, name in ipairs(names) do width = math.max(width, width_of(name)) end
  local function row(flag, name, path)
    return flag .. " " .. name .. string.rep(" ", width - width_of(name) + 2) .. path
  end
  local lines = { row(" ", "Bookmark", "File") }
  local line = math.max(1, buf:byte_to_line(view.current():point()))
  for i, name in ipairs(names) do
    lines[#lines + 1] = row(buf.flagged[name] and "D" or " ", name, marks[name].path)
    if name == keep then line = i end
  end
  edit.replace(buf, 0, buf:len(), table.concat(lines, "\n"), { undo = false, force = true })
  buf.rows = names -- line i of the buffer shows rows[i]
  view.current():set_point(buf:line_to_byte(math.min(line, buf:line_count() - 1)))
end

local function row_name()
  local buf = buffer.current()
  local name = buf.rows and buf.rows[buf:byte_to_line(view.current():point())]
  if not name then echo.error("No bookmark on this line") end
  return name
end

local function flag(on)
  local name = row_name()
  if not name then return end
  local buf = buffer.current()
  buf.flagged[name] = on or nil
  local line = buf:byte_to_line(view.current():point())
  render(buf, buf.rows[line + 1] or name)
end

local menu_map = keymap.new()
for keys, cmd in pairs {
  enter = "bookmark_menu_jump", d = "bookmark_menu_delete", u = "bookmark_menu_unmark",
  x = "bookmark_menu_execute", r = "bookmark_menu_rename", g = "bookmark_menu_refresh",
  q = "quit_list_window", n = "next_line", p = "previous_line",
} do
  keymap.bind(menu_map, keys, cmd)
end
modes.define_major("bookmark-menu-mode", {
  label = "Bookmarks",
  keymap = menu_map,
  doc = "RET jumps, d flags, u unflags, x deletes the flagged, r renames, g refreshes, q quits.",
})

commands.define("list_bookmarks", function()
  if in_prompt() or not load_marks(true) then return end
  local buf = show_list(MENU, "bookmark-menu-mode", "")
  buf.flagged = {}
  render(buf)
end, "List the bookmarks")

commands.define("bookmark_menu_jump", function()
  local name = row_name()
  if not name then return end
  quit_list()
  jump(name)
end, "Jump to the bookmark on this line")

commands.define("bookmark_menu_delete", function() flag(true) end,
  "Flag the bookmark on this line for deletion")

commands.define("bookmark_menu_unmark", function() flag(false) end,
  "Remove the deletion flag from the bookmark on this line")

commands.define("bookmark_menu_execute", function()
  local buf = buffer.current()
  local names = sorted_keys(buf.flagged)
  if not names[1] then
    echo.show("No bookmarks flagged for deletion")
    return
  end
  if not delete_marks(names) then return end
  buf.flagged = {}
  render(buf)
  echo.show("Deleted " .. #names .. (#names == 1 and " bookmark" or " bookmarks"))
end, "Delete the flagged bookmarks")

commands.define("bookmark_menu_rename", function()
  local name = row_name()
  if not name then return end
  local buf = buffer.current()
  local new = prompt.read("Rename " .. name .. " to", { initial = name })
  if not new or new == "" or new == name then return end
  if not load_marks(true) then return end
  if marks[new] then
    echo.error("Bookmark " .. new .. " already exists")
    return
  end
  marks[new], marks[name] = marks[name], nil
  buf.flagged[new], buf.flagged[name] = buf.flagged[name], nil
  save_marks()
  render(buf, new)
end, "Rename the bookmark on this line")

commands.define("bookmark_menu_refresh", function()
  local buf = buffer.current()
  if buf.major_mode ~= "bookmark-menu-mode" then
    echo.error("Not in a bookmark list buffer")
    return
  end
  if load_marks(true) then render(buf) end
end, "Reread the bookmarks")

return M
