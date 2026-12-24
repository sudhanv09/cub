-- actions: act on a completion candidate (Embark style) and on the thing at point.
--
-- API
--   actions.define(category, key, name, fn, opts?)
--     fn(value, cand)         value is the selected candidate's full text (or the thing at
--                             point); cand is the candidate table (nil for a thing at point
--                             that has none); category "*" applies to every category.
--     opts.keep = true        keep the prompt open after the action and refresh its candidate
--                             list (killing several buffers in a row); otherwise the prompt is
--                             cancelled first and the action runs as an ordinary command,
--                             which may itself prompt. Actions run as commands, so undo,
--                             repeat (C-x z) and error display work as for commands.
--   actions.list(category) -> { { key, name, fn, keep }, ... }  the actions of a category,
--                                                                 universal ones first
--   actions.prompt_actions(session?)  open the action list for the selected (else first)
--                                     candidate of the prompt (bound to C-. in prompts)
--   actions.at_point()      { category, value, cand } for the thing at point, or nil
--
-- Keys and built-in actions (C-. opens the list; Escape / C-g closes it and returns to the
-- prompt as it was; outside prompts the key runs the action directly):
--   every category  w copy the text, i insert it at point
--   command         d describe_function, k where_is, b set_key (reads a key sequence)
--   buffer          o switch_to_buffer_other_window, k kill_buffer (keeps the prompt; asks
--                   when modified), s save, r rename_buffer, p copy_buffer_path
--   file            o find_file_other_window, a copy_absolute_path, l copy_relative_path,
--                   r rename_file_and_buffer, d delete_file_and_buffer, j dired
--   variable        d describe_variable, s set_variable
--   line, url       w copy the text
--   region, symbol  w copy the text, i insert it at point
--   symbol          d lsp_definition, r lsp_references, h highlight_symbol_at_point
-- Commands
--   actions_at_point        C-.   open the action list for the thing at point: the selected
--                                 region, the file name or URL at point, the symbol at point,
--                                 the Dired entry of the line, or the buffer list entry
--                                 (lua/cmd/help.lua's *Buffer List*).
local buffer = require "buffer"
local commands = require "commands"
local core = require "core"
local echo = require "echo"
local keymap = require "keymap"
local view = require "view"
local sources = require "completion_sources"

local M = {}

local by_category = {}

local function entries(category)
  local list = {}
  local function add(a)
    for i = 1, #list do
      if list[i].key == a.key then
        list[i] = a
        return
      end
    end
    list[#list + 1] = a
  end
  for _, a in ipairs(by_category["*"] or {}) do add(a) end
  if category and category ~= "*" then
    for _, a in ipairs(by_category[category] or {}) do add(a) end
  end
  return list
end

function M.define(category, key, name, fn, opts)
  if type(category) ~= "string" or category == "" then
    error("actions.define: category must be a string", 2)
  end
  if type(key) ~= "string" or key == "" or key:find("%s") then
    error("actions.define: key must be a single key", 2)
  end
  if type(name) ~= "string" or name == "" then
    error("actions.define: name must be a string", 2)
  end
  if type(fn) ~= "function" then
    error("actions.define: fn must be a function", 2)
  end
  opts = opts or {}
  local list = by_category[category]
  if not list then
    list = {}
    by_category[category] = list
  end
  local action = {
    category = category,
    key = key,
    name = name,
    fn = fn,
    keep = opts.keep and true or false,
  }
  for i = 1, #list do
    if list[i].key == key then
      list[i] = action
      return action
    end
  end
  list[#list + 1] = action
  return action
end

function M.list(category)
  return entries(category)
end

---------------------------------------------------------------------------
-- Running actions
---------------------------------------------------------------------------

local menu = nil -- { map = action map, session = prompt session or nil }
local pending = nil -- invocation passed to actions_run by the next action choice
local last = nil -- the last invocation, for C-x z repeat

local function close_menu()
  local m = menu
  if not m then return end
  menu = nil
  keymap.pop(m.map)
  local which_key = package.loaded.which_key
  if which_key then which_key.hide() end
end

local function execute(action, value, cand, session)
  local invoke = { action = action, value = value, cand = cand }
  if session and action.keep then
    invoke.keep = true
    invoke.session = session
    pending = invoke
    commands.run("actions_run")
  elseif session then
    if require("minibuffer").active() == session then
      pending = invoke
      commands.run_after("actions_run")
      session.state.cancel()
    else
      pending = invoke
      commands.run("actions_run")
    end
  else
    pending = invoke
    commands.run("actions_run")
  end
end

local function open_menu(category, value, cand, session)
  close_menu()
  local list = entries(category)
  if #list == 0 then
    echo.show("No actions for " .. tostring(category or "this"))
    return
  end
  local map = keymap.new()
  map.name = "actions"
  map.exclusive = true
  map.direct = true
  map.default = function() end
  keymap.bind(map, "escape", close_menu)
  keymap.bind(map, "C-g", close_menu)
  local cells = {}
  for i = 1, #list do
    local action = list[i]
    cells[i] = { key = action.key, cmd = action.name }
    keymap.bind(map, action.key, function()
      close_menu()
      execute(action, value, cand, session)
    end)
  end
  keymap.push(map)
  menu = { map = map, session = session }
  local label = "Actions on " .. tostring(category or "text")
  if value ~= nil then label = label .. " " .. tostring(value) end
  require("which_key").show_list(label, cells, { sticky = true })
end

commands.define("actions_run", function()
  local inv = pending
  pending = nil
  if not inv then inv = last end
  if not inv then
    echo.error("No action to run")
    return
  end
  last = { action = inv.action, value = inv.value, cand = inv.cand }
  inv.action.fn(inv.value, inv.cand)
  if inv.keep and inv.session and require("minibuffer").active() == inv.session then
    require("minibuffer").refresh()
  end
end, "Run an action chosen from the action list")

function M.prompt_actions(session)
  if not session then
    session = require("minibuffer").active()
  end
  if not session or not session.source then return end
  local result = session.result
  if not result or #result.items == 0 then
    echo.show("No candidates")
    return
  end
  local cand = (session.index > 0 and result.items[session.index]) or result.items[1]
  local value = require("completion").full(result, cand)
  open_menu(session.source.category or "text", value, cand, session)
end

---------------------------------------------------------------------------
-- Thing at point
---------------------------------------------------------------------------

local function parent_dir(path)
  if path == "/" or path == "" then return "/" end
  local q = path:gsub("/+$", "")
  if q == "" then return "/" end
  local parent = q:match("^(.*)/[^/]+$")
  if not parent or parent == "" then return "/" end
  return parent
end

local function join_path(dir, name)
  if dir == "/" then return "/" .. name end
  return dir .. "/" .. name
end

local function is_space(ch)
  return ch == "" or ch:match("%s") ~= nil
end

local function trim_token(text)
  local lead = text:match("^[%(%[%{%<'\"]+")
  if lead then text = text:sub(#lead + 1) end
  text = text:gsub("[%.,;:!%)%]%}%>'\"`]+$", "")
  return text
end

local function token_at(buf, pos)
  local line = buf:byte_to_line(pos)
  local ls, le = buf:line_bounds(line)
  local text = buf:read(ls, le - ls)
  local len = #text
  local off = pos - ls
  local function at(i)
    if i < 0 or i >= len then return "" end
    return text:sub(i + 1, i + 1)
  end
  local start, stop
  if not is_space(at(off)) then
    start = off
    while start > 0 and not is_space(at(start - 1)) do start = start - 1 end
    stop = off
    while stop < len and not is_space(at(stop)) do stop = stop + 1 end
  elseif off > 0 and not is_space(at(off - 1)) then
    start = off
    while start > 0 and not is_space(at(start - 1)) do start = start - 1 end
    stop = off
  else
    return nil
  end
  local token = trim_token(text:sub(start + 1, stop))
  if token == "" then return nil end
  return token
end

local function is_url(token)
  if token:find("://", 1, true) and token:match("^[%a][%w+.-]*://%S+$") then return true end
  return token:match("^mailto:%S+$") ~= nil
end

-- The directory that relative names in `buf` belong to, or nil when it is not known.
local function buffer_dir(buf)
  if buf.path then return parent_dir(buf.path) end
  if buf.vcs_repo then return buf.vcs_repo.root end
  if buf._grep_state then return buf._grep_state.dir end
  if buf.search_args then return buf.search_args[4] end
  if buf.shell_dir then return buf.shell_dir end
  if buf.special and buf.name ~= "*scratch*" then return nil end
  return buffer.normalize_path(".")
end

-- The absolute path that `token` names in `buf`, or nil when it does not look like a file
-- or its directory is not known.
local function token_path(buf, token)
  local path = token
  if path:sub(1, 2) == "~/" or path:sub(1, 1) == "$" then path = sources.expand(path) end
  if path:sub(1, 1) == "/" then return buffer.normalize_path(path) end
  local dir = buffer_dir(buf)
  if not dir then return nil end
  path = buffer.normalize_path(join_path(dir, path))
  if token:find("/", 1, true) or token:match("%.[%a][%w_%-]*$") or core.file.stat(path) then
    return path
  end
  return nil
end

-- The absolute path of the file that a line of a status or search buffer stands for.
local function line_path(buf, pos)
  local line = buf:byte_to_line(pos)
  if buf.vcs_repo and buf.vcs then
    local shown = buf.vcs.lines[line + 1]
    if shown and shown.kind == "file" then return join_path(buf.vcs_repo.root, shown.entry.path) end
    return nil
  end
  local entries = buf._grep_entries or buf.search_entries
  local entry = entries and entries[line]
  if not entry then return nil end
  -- "path:line:text": behind the path, the name at point counts.
  local text_at = buf:line_text(line):find(":%d+:")
  if text_at and pos - buf:line_to_byte(line) >= text_at then return nil end
  return entry.abs or entry.path
end

local function relative_to_cwd(abs)
  local cwd = buffer.normalize_path(os.getenv("PWD") or ".")
  if abs == cwd then return "." end
  local prefix = cwd == "/" and "/" or (cwd .. "/")
  if abs:sub(1, #prefix) == prefix then return abs:sub(#prefix + 1) end
  return abs
end

function M.at_point()
  local buf, v = buffer.current(), view.current()
  if not buf or not v then return nil end
  local pos = v:point()
  if buf.dired then
    local ok, dired = pcall(require, "dired")
    local entry = ok and dired.entry_at(buf, pos) or nil
    if entry and entry.path then
      return "file", entry.path, { text = entry.path, data = entry.path, entry = entry }
    end
    return nil
  end
  if buf._menu_entries then
    local target = buf._menu_entries[buf:byte_to_line(pos)]
    if not target or not target.alive then return nil end
    return "buffer", target.name, { text = target.name, buf = target }
  end
  local s, e = v:selection()
  if s and e and e > s then
    local text = buf:read(s, e - s)
    if text ~= "" then
      return "region", text, { text = text }
    end
  end
  local shown = line_path(buf, pos)
  if shown then return "file", shown, { text = shown, data = shown } end
  local token = token_at(buf, pos)
  if not token then return nil end
  if is_url(token) then
    return "url", token, { text = token }
  end
  local path = token_path(buf, token)
  if path then return "file", token, { text = token, data = path } end
  return "symbol", token, { text = token }
end

commands.define("actions_at_point", function()
  local category, value, cand = M.at_point()
  if not category then
    echo.show("Nothing to act on")
    return
  end
  open_menu(category, value, cand, nil)
end, "Open the action list for the thing at point")

---------------------------------------------------------------------------
-- Built-in actions
---------------------------------------------------------------------------

local function copy_text(text)
  text = type(text) == "string" and text or tostring(text)
  core.sys.clip_set(text)
  echo.show(string.format("Copied %d bytes", #text))
end

local function insert_text(text)
  require("cmd.basic").insert_text(type(text) == "string" and text or tostring(text))
end

local function buffer_arg(value, cand)
  if cand and cand.buf and cand.buf.alive then return cand.buf end
  local buf = buffer.get(value)
  if not buf or not buf.alive then
    echo.error("No such buffer: " .. tostring(value))
    return nil
  end
  return buf
end

local function run_buffer_command(name)
  return function(value, cand)
    local buf = buffer_arg(value, cand)
    if not buf then return end
    commands.run(name, buf)
  end
end

-- The absolute path of a file target. A candidate's data is a real path, taken as it is;
-- without data the value is prompt input: a typed directory, then a name from the disk.
local function file_path(value, cand)
  local data = cand and cand.data
  if data ~= nil then
    local abs = type(data) == "table" and data.abs or data
    if type(abs) ~= "string" or abs:sub(1, 1) ~= "/" then
      error("Cannot tell which file " .. tostring(value) .. " is", 0)
    end
    return buffer.normalize_path(abs)
  end
  local name = cand and cand.text or ""
  if name ~= "" and value:sub(-#name) == name then
    return buffer.normalize_path(sources.expand(value:sub(1, -#name - 1)) .. name)
  end
  return buffer.normalize_path(sources.expand(value))
end

local function set_key(value)
  local name = type(value) == "string" and value or tostring(value)
  echo.show("Set key for " .. name .. ": ")
  local seq = keymap.read_key_sequence()
  if seq == nil then return end
  keymap.bind(keymap.global, seq, name)
  echo.show("Set " .. seq .. " to " .. name)
end

local function open_dired_for_file(value, cand)
  local abs = file_path(value, cand)
  local st = core.file.stat(abs)
  local dir, select
  if st and st.is_dir then
    dir = abs
  else
    dir = parent_dir(abs)
    select = abs:match("([^/]+)$")
  end
  local open_dir = require("cmd.dired").open_dir
  local dbuf, err = open_dir(dir, select and { select = select } or nil)
  if not dbuf then
    echo.error(err or ("Cannot open directory: " .. dir))
  end
  return dbuf
end

-- Every category.
M.define("*", "w", "copy", function(value) copy_text(value) end)
M.define("*", "i", "insert", function(value) insert_text(value) end)

-- A symbol: they act on point, where the menu was opened.
for _, a in ipairs {
  { "d", "definition", "lsp_definition" },
  { "r", "references", "lsp_references" },
  { "h", "highlight", "highlight_symbol_at_point" },
} do
  M.define("symbol", a[1], a[2], function() commands.run(a[3]) end)
end

-- command
M.define("command", "d", "describe_function", function(value)
  commands.run("describe_function", value)
end)
M.define("command", "k", "where_is", function(value)
  commands.run("where_is", value)
end)
M.define("command", "b", "set_key", set_key)

-- buffer
M.define("buffer", "o", "switch_to_buffer_other_window", function(value, cand)
  local buf = buffer_arg(value, cand)
  if not buf then return end
  require("window").display_buffer(buf, { select = true, other = true })
end)
M.define("buffer", "k", "kill_buffer", run_buffer_command("kill_buffer"), { keep = true })
M.define("buffer", "s", "save", run_buffer_command("save"))
M.define("buffer", "r", "rename_buffer", run_buffer_command("rename_buffer"))
M.define("buffer", "p", "copy_buffer_path", run_buffer_command("copy_buffer_path"))

-- file
M.define("file", "o", "find_file_other_window", function(value, cand)
  local abs = file_path(value, cand)
  require("cmd.files").visit(abs, true)
end)
M.define("file", "a", "copy_absolute_path", function(value, cand)
  local abs = file_path(value, cand)
  core.sys.clip_set(abs)
  echo.show("Copied " .. abs)
end)
M.define("file", "l", "copy_relative_path", function(value, cand)
  local rel = relative_to_cwd(file_path(value, cand))
  core.sys.clip_set(rel)
  echo.show("Copied " .. rel)
end)
M.define("file", "r", "rename_file_and_buffer", function(value, cand)
  commands.run("rename_file_and_buffer", file_path(value, cand))
end)
M.define("file", "d", "delete_file_and_buffer", function(value, cand)
  commands.run("delete_file_and_buffer", file_path(value, cand))
end)
M.define("file", "j", "dired", open_dired_for_file)

-- variable
M.define("variable", "d", "describe_variable", function(value)
  commands.run("describe_variable", value)
end)
M.define("variable", "s", "set_variable", function(value)
  commands.run("set_variable", value)
end)

return M
