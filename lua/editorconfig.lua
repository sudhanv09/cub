-- editorconfig: per-project settings, applied to a file buffer as buffer-local values when
-- it is opened or saved under a new name.
--
-- .dir-locals.lua (the nearest one above the file; variable dir_locals turns it off) is a
-- table of variable names and values:
--   { indent_width = 4, indent_with_tabs = true }
-- It is read as data by the parser here and never compiled or run. Only variables known to
-- `vars` that can be buffer-local are accepted; everything else is reported once.
--
-- .editorconfig (every one above the file up to `root = true`; variable editorconfig turns
-- it off) is applied afterwards, so it wins: indent_style, indent_size, tab_width,
-- trim_trailing_whitespace, insert_final_newline (ensure_final_newline), end_of_line (lf,
-- crlf). tab_width controls display width per view as well as indentation commands (nil:
-- ui.tab_width). Binary files get neither file, and are never altered on save.
--
-- API
--   editorconfig.apply(buf, path?, fresh?)  drops what the previous apply set on buf, then
--                                           applies the settings for `path` (nil: only
--                                           drops). fresh: the line ending was just read
--                                           from disk, so the one applied before is stale
--   editorconfig.properties(path) -> { name = value }   merged .editorconfig, as text
--   editorconfig.matches(glob, relpath) -> bool         relpath is relative to the
--                                                       .editorconfig's directory
--   editorconfig.parse_data(text) -> table | nil, err, line
local core = require "core"
local hooks = require "hooks"
local vars = require "vars"
local echo = require "echo"

local M = {}

local MAX_FILE = 256 * 1024 -- bytes read from a settings file
local MAX_ALTERNATIVES = 256 -- brace expansions of one glob
local MAX_DEPTH = 32 -- nesting of a data table

vars.define("editorconfig", {
  default = true,
  type = "boolean",
  doc = "Apply .editorconfig files to the buffers of the files they cover.",
})

vars.define("dir_locals", {
  default = true,
  type = "boolean",
  doc = "Apply .dir-locals.lua files (data only, never run) to the files below them.",
})

local function invalidate_buf_views(buf)
  if not buf then return end
  local seen = {}
  local win_mod = package.loaded.window
  local list_fn = win_mod and (win_mod.all or win_mod.list)
  if win_mod and win_mod.current and win_mod.current() and list_fn then
    for _, w in ipairs(list_fn()) do
      local v = w.view
      if v and v.buf == buf and not seen[v] then
        seen[v] = true
        v:invalidate()
      end
    end
  end
  local view_mod = package.loaded.view
  local cur = view_mod and view_mod.current and view_mod.current()
  if cur and cur.buf == buf and not seen[cur] then
    cur:invalidate()
  end
end

vars.define("tab_width", {
  default = nil,
  type = { nullable = { integer = { min = 1 } } },
  buffer_local = true,
  on_change = function(_val, buf)
    if buf then invalidate_buf_views(buf) end
  end,
  doc = "Columns per tab stop for display and indentation in this buffer (nil: ui.tab_width).",
})

---------------------------------------------------------------------------
-- Data tables (.dir-locals.lua)
---------------------------------------------------------------------------

local ESCAPES = {
  a = "\a", b = "\b", f = "\f", n = "\n", r = "\r", t = "\t", v = "\v",
  ["\\"] = "\\", ['"'] = '"', ["'"] = "'",
}

function M.parse_data(text)
  local pos = 1

  local function fail(message)
    error({ message = message }, 0)
  end

  local function long_bracket(at)
    local eq = text:match("^%[(=*)%[", at)
    if not eq then return nil end
    local from = at + #eq + 2
    local s, e = text:find("]" .. eq .. "]", from, true)
    if not s then fail("unfinished long bracket") end
    return text:sub(from, s - 1), e + 1
  end

  local function skip()
    while true do
      pos = text:find("[^ \t\r\n\f\v]", pos) or #text + 1
      if text:sub(pos, pos + 1) ~= "--" then return end
      local _, after = long_bracket(pos + 2)
      pos = after or (text:find("\n", pos + 2, true) or #text) + 1
    end
  end

  local function take(char)
    skip()
    if text:sub(pos, pos) ~= char then fail("expected '" .. char .. "'") end
    pos = pos + 1
  end

  local function quoted(quote)
    local parts = {}
    pos = pos + 1
    while true do
      local at = text:find("[\\\n\"']", pos)
      if not at then fail("unfinished string") end
      parts[#parts + 1] = text:sub(pos, at - 1)
      local c = text:sub(at, at)
      pos = at + 1
      if c == quote then return table.concat(parts) end
      if c == "\n" then fail("unfinished string") end
      if c == "\\" then
        local digits = text:match("^%d%d?%d?", pos)
        local e = text:sub(pos, pos)
        if digits and tonumber(digits) < 256 then
          parts[#parts + 1] = string.char(tonumber(digits))
          pos = pos + #digits
        elseif ESCAPES[e] then
          parts[#parts + 1] = ESCAPES[e]
          pos = pos + 1
        else
          fail("invalid escape")
        end
      else
        parts[#parts + 1] = c
      end
    end
  end

  local value

  local function constructor(depth)
    if depth > MAX_DEPTH then fail("too deeply nested") end
    local out, count = {}, 0
    pos = pos + 1
    while true do
      skip()
      if text:sub(pos, pos) == "}" then
        pos = pos + 1
        return out
      end
      local key
      if text:sub(pos, pos) == "[" and not text:match("^%[=*%[", pos) then
        pos = pos + 1
        key = value(depth)
        if type(key) ~= "string" and type(key) ~= "number" then fail("invalid key") end
        take("]")
        take("=")
      else
        local name = text:match("^[%a_][%w_]*", pos)
        if name and name ~= "true" and name ~= "false" then
          pos = pos + #name
          take("=")
          key = name
        end
      end
      local v = value(depth)
      if key then
        out[key] = v
      else
        count = count + 1
        out[count] = v
      end
      skip()
      local sep = text:sub(pos, pos)
      if sep == "," or sep == ";" then
        pos = pos + 1
      elseif sep ~= "}" then
        fail("only data is allowed")
      end
    end
  end

  function value(depth)
    skip()
    local c = text:sub(pos, pos)
    if c == "{" then return constructor(depth + 1) end
    if c == '"' or c == "'" then return quoted(c) end
    local long, after = long_bracket(pos)
    if long then
      pos = after
      return (long:gsub("^\n", ""))
    end
    local token = text:match("^%-?[%w_%.]+", pos)
    if token and token:find("[eEpP]$") then
      token = token .. (text:match("^[+-]%d+", pos + #token) or "")
    end
    if token == "true" or token == "false" then
      pos = pos + #token
      return token == "true"
    end
    local number = token and token:find("^%-?%.?%d") and tonumber(token)
    if not number then fail("only data is allowed") end
    pos = pos + #token
    return number
  end

  local ok, result = pcall(function()
    skip()
    local _, e = text:find("^return%f[^%w_]", pos)
    if e then pos = e + 1 end
    skip()
    if text:sub(pos, pos) ~= "{" then fail("expected a table") end
    local out = constructor(1)
    skip()
    if pos <= #text then fail("only one table is allowed") end
    return out
  end)
  if ok then return result end
  if type(result) ~= "table" then error(result, 0) end
  local _, newlines = text:sub(1, pos - 1):gsub("\n", "")
  return nil, result.message, newlines + 1
end

---------------------------------------------------------------------------
-- Globs
---------------------------------------------------------------------------

local function literal(s)
  return (s:gsub("%p", "%%%0"))
end

-- Alternatives are { pattern, { lo, hi, ... } }: one Lua pattern with the bounds of its
-- numeric range captures.
local function cross(heads, tails)
  local out = {}
  for _, head in ipairs(heads) do
    for _, tail in ipairs(tails) do
      if #out == MAX_ALTERNATIVES then return out end
      local bounds = {}
      for _, n in ipairs(head[2]) do bounds[#bounds + 1] = n end
      for _, n in ipairs(tail[2]) do bounds[#bounds + 1] = n end
      out[#out + 1] = { head[1] .. tail[1], bounds }
    end
  end
  return out
end

-- The closing brace matching the one at `open` and the commas directly inside.
local function brace(glob, open)
  local depth, commas = 0, {}
  local i = open
  while i <= #glob do
    local c = glob:sub(i, i)
    if c == "\\" then
      i = i + 1
    elseif c == "{" then
      depth = depth + 1
    elseif c == "}" then
      depth = depth - 1
      if depth == 0 then return i, commas end
    elseif c == "," and depth == 1 then
      commas[#commas + 1] = i
    end
    i = i + 1
  end
  return nil
end

local function class(body)
  local negate = body:sub(1, 1) == "!"
  if negate then body = body:sub(2) end
  local out = body:gsub("()(%p)", function(at, c)
    if c == "-" and at > 1 and at < #body then return c end
    return "%" .. c
  end)
  return (negate and "[^" or "[") .. out .. "]"
end

local function compile(glob)
  local alternatives = { { "", {} } }
  local pending = {}
  local function add(piece) pending[#pending + 1] = piece end
  local function branch(choices)
    local run = table.concat(pending)
    pending = {}
    alternatives = cross(cross(alternatives, { { run, {} } }), choices)
  end

  local i = 1
  while i <= #glob do
    local c = glob:sub(i, i)
    local step = 1
    if c == "\\" and i < #glob then
      add(literal(glob:sub(i + 1, i + 1)))
      step = 2
    elseif glob:sub(i, i + 3) == "/**/" then
      branch({ { "/", {} }, { "/.*/", {} } })
      step = 4
    elseif glob:sub(i, i + 1) == "**" then
      add(".*")
      step = 2
    elseif c == "*" then
      add("[^/]*")
    elseif c == "?" then
      add("[^/][\128-\191]*")
    elseif c == "[" then
      local close = glob:find("]", i + 2, true)
      local body = close and glob:sub(i + 1, close - 1)
      if body and body ~= "!" and not body:find("/", 1, true) then
        add(class(body))
        step = close - i + 1
      else
        add("%[")
      end
    elseif c == "{" then
      local close, commas = brace(glob, i)
      local body = close and glob:sub(i + 1, close - 1)
      local lo, hi
      if body then lo, hi = body:match("^([+-]?%d+)%.%.([+-]?%d+)$") end
      if lo then
        branch({ { "([+-]?%d+)", { tonumber(lo), tonumber(hi) } } })
        step = close - i + 1
      elseif close and #commas > 0 then
        local choices, from = {}, i + 1
        commas[#commas + 1] = close
        for _, comma in ipairs(commas) do
          for _, alt in ipairs(compile(glob:sub(from, comma - 1))) do
            choices[#choices + 1] = alt
          end
          from = comma + 1
        end
        branch(choices)
        step = close - i + 1
      else
        add("%{")
      end
    else
      add(literal(c))
    end
    i = i + step
  end
  branch({ { "", {} } })
  return alternatives
end

local function match_whole(alternatives, s)
  for _, alt in ipairs(alternatives) do
    local pattern, bounds = "^" .. alt[1] .. "$", alt[2]
    if #bounds == 0 then
      if s:find(pattern) then return true end
    else
      local found = { s:match(pattern) }
      local inside = #found > 0
      for i = 1, #found do
        local n = tonumber(found[i])
        inside = inside and n >= bounds[2 * i - 1] and n <= bounds[2 * i]
      end
      if inside then return true end
    end
  end
  return false
end

function M.matches(glob, relpath)
  if not glob:find("/", 1, true) then
    return match_whole(compile(glob), relpath:match("[^/]*$"))
  end
  if glob:sub(1, 1) ~= "/" then glob = "/" .. glob end
  return match_whole(compile(glob), "/" .. relpath)
end

---------------------------------------------------------------------------
-- Files
---------------------------------------------------------------------------

local function read(path)
  local f = io.open(path, "rb")
  if not f then return nil end
  local text = f:read(MAX_FILE)
  f:close()
  return text
end

local function parent(dir)
  return dir:match("^(.*/)[^/]+/$")
end

-- { root, { glob, props }... } of one .editorconfig.
local function parse_ini(text)
  local out = { root = false }
  local section
  for raw in (text:gsub("^\239\187\191", "") .. "\n"):gmatch("([^\n]*)\n") do
    local line = raw:match("^%s*(.-)%s*$")
    if line ~= "" and not line:find("^[#;]") then
      local glob = line:match("^%[(.*)%]$")
      if glob then
        section = { glob = glob, props = {} }
        out[#out + 1] = section
      else
        local key, val = line:match("^([^=]-)%s*=%s*(.-)$")
        if key then
          key, val = key:lower(), val:lower()
          if section then
            section.props[key] = val
          elseif key == "root" then
            out.root = val == "true"
          end
        end
      end
    end
  end
  return out
end

-- `path` is absolute.
function M.properties(path)
  local files = {}
  local dir = path:match("^.*/")
  while dir do
    local text = read(dir .. ".editorconfig")
    if text then
      local parsed = parse_ini(text)
      parsed.dir = dir
      table.insert(files, 1, parsed)
      if parsed.root then break end
    end
    dir = parent(dir)
  end
  local props = {}
  for _, file in ipairs(files) do
    local relpath = path:sub(#file.dir + 1)
    for _, section in ipairs(file) do
      if M.matches(section.glob, relpath) then
        for key, val in pairs(section.props) do props[key] = val end
      end
    end
  end
  return props
end

---------------------------------------------------------------------------
-- Applying
---------------------------------------------------------------------------

-- Problems are reported once, and only after the user's init file has run (a buffer_opened
-- hook follows it): before that, its variables do not exist yet.
local reported = {}
local started = false

local function report(message)
  if not started or reported[message] then return end
  reported[message] = true
  echo.error(message)
end

-- buf.project is what the last apply changed: { names, previous = { name = value }, crlf }.
local function set(buf, record, name, value)
  local previous = buf.locals[name]
  local ok, err = vars.set_local(buf, name, value)
  if not ok then return nil, err end
  if not record.seen[name] then
    record.seen[name] = true
    record.names[#record.names + 1] = name
    record.previous[name] = previous
  end
  return true
end

local function drop(buf, fresh)
  local record = buf.project
  if not record then return end
  buf.project = nil
  for _, name in ipairs(record.names) do buf.locals[name] = record.previous[name] end
  if record.crlf ~= nil and not fresh then core.buf.set_crlf(buf.id, record.crlf) end
end

local function apply_dir_locals(buf, record, path)
  local dir = path:match("^.*/")
  local file, text
  while dir do
    file = dir .. ".dir-locals.lua"
    text = read(file)
    if text then break end
    dir = parent(dir)
  end
  if not text then return end
  local data, err, line = M.parse_data(text)
  if not data then return report(file .. ":" .. line .. ": " .. err) end
  local names = {}
  for name in pairs(data) do names[#names + 1] = tostring(name) end
  table.sort(names)
  for _, name in ipairs(names) do
    local info = vars.info(name)
    if name == "lsp" and data[name] ~= false then
      -- A project must not start language servers the user turned off.
      report(file .. ": lsp can only be turned off here")
    elseif not info or not info.buffer_local then
      report(file .. ": " .. name .. " is not a buffer-local variable")
    else
      local ok, why = set(buf, record, name, data[name])
      if not ok then report(file .. ": " .. name .. ": " .. why) end
    end
  end
end

local BOOLEANS = { ["true"] = true, ["false"] = false }
local CRLF = { lf = false, crlf = true }

local function apply_editorconfig(buf, record, path)
  local props = M.properties(path)
  local function put(name, value)
    if value ~= nil then set(buf, record, name, value) end
  end
  local style = props.indent_style
  if style == "tab" then
    put("indent_with_tabs", true)
  elseif style == "space" then
    put("indent_with_tabs", false)
  end
  local size = props.indent_size or (style == "tab" and "tab") or nil
  local tab = tonumber(props.tab_width) or tonumber(size)
  put("tab_width", tab)
  if size == "tab" then
    put("indent_width", tab)
  else
    put("indent_width", tonumber(size))
  end
  put("trim_trailing_whitespace", BOOLEANS[props.trim_trailing_whitespace])
  put("ensure_final_newline", BOOLEANS[props.insert_final_newline])
  local crlf = CRLF[props.end_of_line]
  local current = core.buf.crlf(buf.id)
  -- A file with mixed line endings holds literal "\r\n"; writing it as CRLF would double
  -- the carriage returns.
  if crlf ~= nil and crlf ~= current and not (crlf and buf:find("\r\n", 0)) then
    record.crlf = current
    core.buf.set_crlf(buf.id, crlf)
  end
end

function M.apply(buf, path, fresh)
  local crlf = core.buf.crlf(buf.id)
  local old_tw = buf.locals.tab_width
  drop(buf, fresh)
  if path then
    local record = { names = {}, seen = {}, previous = {} }
    buf.project = record
    if buf.binary then
      set(buf, record, "trim_trailing_whitespace", false)
      set(buf, record, "ensure_final_newline", false)
    else
      path = require("buffer").normalize_path(path)
      if vars.get("dir_locals") then apply_dir_locals(buf, record, path) end
      if vars.get("editorconfig") then apply_editorconfig(buf, record, path) end
    end
  end
  if buf.locals.tab_width ~= old_tw then invalidate_buf_views(buf) end
  if core.buf.crlf(buf.id) ~= crlf then require("modes").update_mode_line() end
end

hooks.add("buffer_opened", function(buf)
  started = true
  if buf.path then M.apply(buf, buf.path) end
end)

return M
