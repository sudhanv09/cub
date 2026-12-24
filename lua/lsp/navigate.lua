-- lsp.navigate: going to where things are defined and used, and the symbols of a
-- file or a workspace.
--
-- One place jumps at once, several are listed with preview; M-, comes back
-- (lua/xref.lua). An answer arriving after point moved or the text changed is dropped.
--
-- Commands
--   lsp_definition            M-.
--   lsp_references            M-?
--   lsp_declaration           C-c l S-d
--   lsp_implementation        C-c l i
--   lsp_type_definition       C-c l t
--   lsp_symbols               C-c l s, M-g i   the symbols of this file
--   lsp_workspace_symbols     C-c l S-s          those of the workspace, asked for as
--                                              the name is typed
local buffer = require "buffer"
local commands = require "commands"
local completion = require "completion"
local core = require "core"
local echo = require "echo"
local json = require "json"
local lsp = require "lsp"
local minibuffer = require "minibuffer"
local orderless = require "orderless"
local text = require "lsp.text"
local timer = require "timer"
local view = require "view"
local xref = require "xref"

local SLICE_MS = 2
local work, work_timer = {}, nil

local function work_run()
  work_timer = nil
  local deadline = core.sys.now() + SLICE_MS
  while #work > 0 and core.sys.now() < deadline do
    local job = work[1]
    if job.step(job, deadline) then table.remove(work, 1) end
  end
  if #work > 0 then work_timer = timer.after(0, work_run) end
end

local function work_add(job)
  work[#work + 1] = job
  if not work_timer then work_timer = timer.after(0, work_run) end
end

local KINDS = {
  "file", "module", "namespace", "package", "class", "method", "property", "field",
  "constructor", "enum", "interface", "function", "variable", "constant", "string",
  "number", "boolean", "array", "object", "key", "null", "enum member", "struct",
  "event", "operator", "type parameter",
}
local QUERY_DELAY_MS = 120

local function trim(s) return (s:match("^%s*(.-)%s*$"):gsub("%s+", " ")) end

local function position(range)
  return {
    line = range.start.line, character = range.start.character,
    end_line = range["end"].line, end_character = range["end"].character,
  }
end

-- A Location or LocationLink of server c as a place, or nil when it is no file.
local function place_of(c, location)
  local path = lsp.path(location.uri or location.targetUri or "")
  if not path then return nil end
  local p = position(location.range or location.targetSelectionRange)
  p.path, p.encoding = path, c.encoding
  return p
end

local function lone_cr(path, cache)
  local buf = buffer.find_by_path(path)
  if buf then return text.lone_cr(buf) end
  if cache[path] == nil then cache[path] = text.lone_cr_file(path) end
  return cache[path]
end

local function no_lone(buf)
  if text.lone_cr(buf) then
    echo.show("The buffer has a lone \\r, which servers count as a line end")
    return false
  end
  return true
end

-- The byte of its line a place starts at: servers count in different units.
local function column(p, cache)
  if p.encoding == "utf-8" then return p.character end
  local line = xref.line(p.path, p.line, cache)
  local i, units = 1, p.character
  while units > 0 and i <= #line do
    local byte = line:byte(i)
    local n = byte < 0xC0 and 1 or byte < 0xE0 and 2 or byte < 0xF0 and 3 or 4
    units = units - (n == 4 and 2 or 1)
    i = i + n
  end
  return i - 1
end

local function places_of(answers)
  local out, seen, cache, lone, skipped = {}, {}, {}, {}, false
  for _, a in ipairs(answers) do
    local result = a.result
    if result.uri or result.targetUri then result = { result } end
    for _, location in ipairs(result) do
      local p = place_of(a.c, location)
      if p and lone_cr(p.path, lone) then
        skipped = true
      elseif p then
        -- One server does not name a place twice; two may, each in its units.
        local key = ("%s:%d:%d"):format(p.path, p.line, #answers > 1 and column(p, cache) or p.character)
        if not seen[key] then
          seen[key] = true
          out[#out + 1] = p
        end
      end
    end
  end
  return out, skipped
end

-- Rows and notes of a list of places.
local function label(places, from)
  local cache = {}
  for _, p in ipairs(places) do
    p.text = trim(xref.line(p.path, p.line, cache))
    if p.text == "" then p.text = "(empty line)" end
    p.note = xref.relative(p.path, from) .. ":" .. (p.line + 1)
  end
end

-- Runs fn as a command, unless the user is busy with another.
local function later(fn)
  if not commands.busy() and minibuffer.depth() == 0 then commands.run(fn) end
end

local function failed(err, nothing)
  echo.show(err and ("Language server: " .. tostring(err.message)) or nothing)
end

local function goto_places(method, what, extra)
  local buf, pos = buffer.current(), view.current():point()
  if not no_lone(buf) then return end
  local handle = lsp.gather(buf, method, function(c)
    local params = lsp.position_params(c, buf, pos)
    if extra then
      for k, v in pairs(extra) do params[k] = v end
    end
    return params
  end, function(answers, err)
    local places, skipped = places_of(answers)
    if #places == 0 then
      if err then return failed(err) end
      if skipped then return echo.show("No " .. what .. ": servers count a lone \\r as a line end") end
      return failed(nil, "No " .. what .. " found")
    end
    later(function()
      if #places == 1 then
        xref.jump(places[1])
      else
        label(places, buf)
        xref.pick(what, places)
      end
    end)
  end, { stale = "point" })
  if not handle then lsp.unavailable(buf) end
end

commands.define("lsp_definition", function()
  goto_places("textDocument/definition", "definition")
end, "go to the definition of what is at point (M-, comes back)")
commands.define("lsp_declaration", function()
  goto_places("textDocument/declaration", "declaration")
end, "go to the declaration of what is at point")
commands.define("lsp_implementation", function()
  goto_places("textDocument/implementation", "implementation")
end, "go to the implementations of what is at point")
commands.define("lsp_type_definition", function()
  goto_places("textDocument/typeDefinition", "type definition")
end, "go to the definition of the type at point")
commands.define("lsp_references", function()
  goto_places("textDocument/references", "references", { context = { includeDeclaration = true } })
end, "list the uses of what is at point")

---------------------------------------------------------------------------
-- Symbols
---------------------------------------------------------------------------

-- DocumentSymbol trees and SymbolInformation lists alike, as places of `path`,
-- built in timer slices.
local function document_symbols_job(buf, answers, err)
  local job = { ai = 1, places = {}, path = buf.path }
  job.step = function(job, deadline)
    local steps = 0
    while true do
      if not job.stack then
        if #job.places > 0 or job.ai > #answers then
          if #job.places == 0 then
            failed(err, "No symbols in this file")
          else
            local places = job.places
            timer.after(0, function() later(function()
              xref.pick("symbol", places, { source = { styles = { "symbol" } } })
            end) end)
          end
          return true
        end
        local a = answers[job.ai]
        job.ai = job.ai + 1
        job.c = a.c
        if type(a.result) == "table" then
          job.stack = { { list = a.result, i = 1, depth = 0 } }
        end
      else
        local top = job.stack[#job.stack]
        if not top then
          job.stack = nil
        elseif top.i > #top.list then
          job.stack[#job.stack] = nil
        else
          local s = top.list[top.i]
          top.i = top.i + 1
          local range = s.selectionRange or s.location and s.location.range
          if range then
            local p = position(range)
            p.path, p.encoding = job.path, job.c.encoding
            p.text = ("  "):rep(top.depth) .. trim(tostring(s.name))
            p.note = KINDS[s.kind] or ""
            if type(s.detail) == "string" and s.detail ~= "" then p.note = p.note .. "  " .. trim(s.detail) end
            job.places[#job.places + 1] = p
          end
          if type(s.children) == "table" then
            job.stack[#job.stack + 1] = { list = s.children, i = 1, depth = top.depth + 1 }
          end
        end
      end
      steps = steps + 1
      if steps % 64 == 0 and core.sys.now() >= deadline then return false end
    end
  end
  return job
end

commands.define("lsp_symbols", function()
  local buf = buffer.current()
  if not no_lone(buf) then return end
  local handle = lsp.gather(buf, "textDocument/documentSymbol", function(c)
    return { textDocument = { uri = c.docs[buf].uri } }
  end, function(answers, err)
    -- One server's view of the file: two would list everything twice.
    work_add(document_symbols_job(buf, answers, err))
  end, { stale = "point" })
  if not handle then lsp.unavailable(buf) end
end, "pick a symbol of this file from a list, with preview")

-- The servers filter; every answer of theirs is a match.
completion.styles.server = function() return true end

local symbol_field, symbol_matcher
completion.styles.symbol = function(field, text)
  if field == "" then return true end
  if field ~= symbol_field then
    symbol_field, symbol_matcher = field, orderless.compile(field)
  end
  return symbol_matcher:match(text)
end

commands.define("lsp_workspace_symbols", function()
  local buf = buffer.current()
  if #lsp.clients(buf) == 0 then return lsp.unavailable(buf) end
  local items, asked, request, delay = {}, nil, nil, nil
  local source = {}

  local lone_cache = {}
  local answer_token = 0
  local function answer(answers)
    answer_token = answer_token + 1
    local token = answer_token
    local out, ai, si = {}, 1, 1
    local job = {}
    job.step = function(_, deadline)
      if token ~= answer_token then return true end
      while ai <= #answers do
        local a = answers[ai]
        local list = type(a.result) == "table" and a.result or {}
        while si <= #list do
          local s = list[si]
          si = si + 1
          local location = s.location
          local path = location and lsp.path(location.uri)
          if path and not lone_cr(path, lone_cache) then
            local p = location.range and position(location.range) or { line = 0, character = 0 }
            p.path, p.encoding, p.id = path, a.c.encoding, #out + 1
            p.text = trim(tostring(s.name))
            local container = type(s.containerName) == "string" and s.containerName ~= "" and s.containerName
            p.note = ("%s  %s%s:%d"):format(KINDS[s.kind] or "", container and (container .. "  ") or "",
              xref.relative(path, buf), p.line + 1)
            out[#out + 1] = p
          end
          if si % 64 == 0 and core.sys.now() >= deadline then return false end
        end
        ai, si = ai + 1, 1
      end
      items = out
      minibuffer.refresh(source)
      return true
    end
    work_add(job)
  end

  local function ask(query)
    if request then request:cancel() end
    request = lsp.gather(buf, "workspace/symbol", function() return { query = query } end, answer)
  end

  source.styles = { "server" }
  source.candidates = function(_, field)
    if field ~= asked then
      asked = field
      timer.cancel(delay)
      delay = timer.after(QUERY_DELAY_MS, function() ask(field) end)
    end
    return items
  end
  if not lsp.gather(buf, "workspace/symbol", function() end, function() end) then
    return lsp.unavailable(buf)
  end
  xref.pick("workspace symbol", nil, { source = source })
  timer.cancel(delay)
  if request then request:cancel() end
end, "pick a symbol of the workspace from a list that asks the server as you type")
