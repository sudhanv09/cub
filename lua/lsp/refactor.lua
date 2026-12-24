-- lsp.refactor: rename, code actions and formatting. Every change goes through
-- lsp.apply_text_edits / apply_workspace_edit: one undo step per buffer, files that
-- were not open are left unsaved and reported.
--
-- An answer for a text that has changed since is dropped.
--
-- Commands
--   lsp_rename         C-c l r   what is at point (prepareRename where offered)
--   lsp_code_action    C-c l a   for the region or the line of point, from a list
--   lsp_format         C-c l f   the region or the whole buffer
local buffer = require "buffer"
local commands = require "commands"
local diagnostics = require "lsp.diagnostics"
local echo = require "echo"
local lsp = require "lsp"
local minibuffer = require "minibuffer"
local prompt = require "prompt"
local text = require "lsp.text"
local vars = require "vars"
local view = require "view"
local words = require "completion_words"

-- The client to ask when only one may answer: the first that can.
local function client_for(buf, method)
  local starting
  for _, c in ipairs(lsp.clients(buf)) do
    if c.state == "ready" and c:supports(method) then return c end
    starting = starting or (c.state == "starting" and c) or nil
  end
  return starting
end

-- Asks c alone: done(result, err).
local function ask(buf, c, method, make_params, done, opts)
  opts = opts or {}
  opts.only = c
  return lsp.gather(buf, method, make_params, function(answers, err)
    done(answers[1] and answers[1].result, err)
  end, opts)
end

local function failed(err, nothing)
  echo.show(err and ("Language server: " .. tostring(err.message)) or nothing)
end

local function later(fn)
  if not commands.busy() and minibuffer.depth() == 0 then commands.run(fn) end
end

local function range_of(c, buf, s, e)
  local line, character = text.position(buf, s, c.encoding)
  local end_line, end_character = text.position(buf, e, c.encoding)
  return { start = { line = line, character = character }, ["end"] = { line = end_line, character = end_character } }
end

---------------------------------------------------------------------------
-- Rename
---------------------------------------------------------------------------

local function files_of(edit)
  local uris = {}
  for uri in pairs(edit.changes or {}) do uris[uri] = true end
  for _, change in ipairs(edit.documentChanges or {}) do
    if change.textDocument then uris[change.textDocument.uri] = true end
  end
  local n = 0
  for _ in pairs(uris) do n = n + 1 end
  return n
end

local function rename(buf, c, pos, old)
  local name = prompt.read("rename to", { initial = old })
  if not name or name == "" or name == old or not buf.alive then return end
  local known = lsp.open_docs(c)
  ask(buf, c, "textDocument/rename", function(client)
    local params = lsp.position_params(client, buf, pos)
    params.newName = name
    return params
  end, function(result, err)
    if not result then return failed(err, "Nothing to rename") end
    local count = echo.count
    lsp.apply_workspace_edit(result, { client = c, known = known, done = function(applied)
      -- Otherwise the failure, or the files left unsaved, have been reported.
      if applied and echo.count == count then
        local n = files_of(result)
        echo.show(("Renamed in %d file%s"):format(n, n == 1 and "" or "s"))
      end
    end })
  end, { stale = "edit" })
end

commands.define("lsp_rename", function()
  local buf, pos = buffer.current(), view.current():point()
  local c = client_for(buf, "textDocument/rename")
  if not c then return lsp.unavailable(buf) end
  local start = words.word_start(buf, pos)
  local word = buf:read(start, words.word_end(buf, pos) - start)
  c:when_ready(function()
    if not c:supports("textDocument/prepareRename") then
      return later(function() rename(buf, c, pos, word) end)
    end
    ask(buf, c, "textDocument/prepareRename", function(client)
      return lsp.position_params(client, buf, pos)
    end, function(result, err)
      if not result then return failed(err, "Nothing here can be renamed") end
      local old = result.placeholder
      local range = result.range or result.start and result
      if not old and range then
        local s = text.offset(buf, range.start.line, range.start.character, c.encoding)
        local e = text.offset(buf, range["end"].line, range["end"].character, c.encoding)
        old = buf:read(s, e - s)
      end
      later(function() rename(buf, c, pos, old or word) end)
    end, { stale = "point" })
  end)
end, "rename what is at point everywhere")

---------------------------------------------------------------------------
-- Code actions
---------------------------------------------------------------------------

local function execute(c, buf, command)
  local guard = lsp.command_started(c)
  c:request("workspace/executeCommand", { command = command.command, arguments = command.arguments },
    function(err)
      lsp.command_ended(c, guard)
      if err then failed(err) end
    end)
end

local function run_action(buf, c, action, known)
  if type(action.command) == "string" then return execute(c, buf, action) end
  local function perform(a, docs)
    local function command()
      if a.command then execute(c, buf, a.command) end
    end
    if not a.edit then return command() end
    lsp.apply_workspace_edit(a.edit, { client = c, known = docs, done = function(applied)
      if applied then command() end
    end })
  end
  if action.edit or action.command or not c:supports("codeAction/resolve") then return perform(action, known) end
  local gen = buf.gen
  local resolve_known = lsp.open_docs(c)
  c:request("codeAction/resolve", action, function(err, resolved)
    if not resolved then return failed(err, "The server has nothing to do for this action") end
    if not buf.alive or buf.gen ~= gen then
      echo.show("The buffer changed: the action was dropped")
      return
    end
    perform(resolved, resolve_known)
  end)
end

local function choose(buf, gen, actions, known)
  local items = {}
  for i, a in ipairs(actions) do
    items[i] = { text = (a.action.title:gsub("%s+", " ")), id = i, note = a.c.name, entry = a }
  end
  local state
  local answer = prompt.read("code action", {
    source = {
      category = "action",
      sort = "source",
      styles = { "orderless" },
      preselect = "first",
      candidates = function() return items end,
      annotate = function(cand) return { { text = cand.note, face = "completion_annotation" } } end,
    },
    on_done = function(st) state = st end,
  })
  local choice = answer and state and state.choice
  if not choice then return end
  if not buf.alive or buf.gen ~= gen then
    echo.show("The buffer changed: ask for the actions again")
    return
  end
  run_action(buf, choice.entry.c, choice.entry.action, known[choice.entry.c])
end

commands.define("lsp_code_action", function()
  local buf, v = buffer.current(), view.current()
  local s, e = v:selection()
  -- Without a region: what is wrong on this line is what can be fixed here.
  local from, to = s, e
  if not s then
    local pos = v:point()
    s, e = pos, pos
    from, to = buf:line_bounds(buf:byte_to_line(pos))
  end
  local gen = buf.gen
  local known = {}
  for _, c in ipairs(lsp.clients(buf)) do known[c] = lsp.open_docs(c) end
  local handle = lsp.gather(buf, "textDocument/codeAction", function(c)
    return {
      textDocument = { uri = c.docs[buf].uri },
      range = range_of(c, buf, s, e),
      context = { diagnostics = diagnostics.at(buf, from, to, c), triggerKind = 1 },
    }
  end, function(answers, err)
    local actions = {}
    for _, a in ipairs(answers) do
      for _, action in ipairs(a.result) do
        if not action.disabled then actions[#actions + 1] = { c = a.c, action = action } end
      end
    end
    if #actions == 0 then return failed(err, "No code actions here") end
    later(function() choose(buf, gen, actions, known) end)
  end, { stale = "point" })
  if not handle then lsp.unavailable(buf) end
end, "apply a code action of the language server, chosen from a list")

---------------------------------------------------------------------------
-- Formatting
---------------------------------------------------------------------------

commands.define("lsp_format", function()
  local buf, v = buffer.current(), view.current()
  local s, e = v:selection()
  local method = s and "textDocument/rangeFormatting" or "textDocument/formatting"
  local c = client_for(buf, method)
  if not c then return lsp.unavailable(buf) end
  if buf.read_only then
    echo.show("Buffer is read-only")
    return
  end
  local tabs = vars.get("indent_with_tabs", buf)
  local ok = ask(buf, c, method, function(client)
    return {
      textDocument = { uri = client.docs[buf].uri },
      range = s and range_of(client, buf, s, e) or nil,
      options = {
        tabSize = tabs and (vars.get("tab_width", buf) or vars.get("ui.tab_width", buf)) or vars.get("indent_width", buf),
        insertSpaces = not tabs,
      },
    }
  end, function(edits, err)
    if not edits or #edits == 0 then return failed(err, "Already formatted") end
    local gen = buf.gen
    local done, message = lsp.apply_text_edits(buf, edits, c.encoding)
    if not done then
      echo.error("Not formatted: " .. message)
    else
      echo.show(buf.gen == gen and "Already formatted" or "Formatted")
    end
  end, { stale = "edit" })
  if not ok then lsp.unavailable(buf) end
end, "format the region or the buffer with the language server")
