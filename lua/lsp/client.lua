-- lsp.client: one language server process: framing, requests, lifecycle and the
-- documents it holds. lua/lsp.lua decides which clients exist and restarts them;
-- features talk to it through `lsp.request`.
--
-- API
--   client.new(opts) -> c
--     opts.name, opts.root, opts.cmd, opts.settings, opts.init_options, opts.features
--     opts.on_request(c, method, params, reply)   a request of the server; reply(result, err)
--                                                 once, at once or later
--     opts.on_notify(c, method, params)           a notification of the server
--     opts.on_exit(c, expected, code, signal)     the process ended; expected: stop() was called
--     opts.on_change(c)                           state or progress text changed
--     fields: name, root, key, state ("stopped" | "starting" | "ready" | "stopping"; lsp.lua
--             adds "waiting" before a restart and "failed"), capabilities, server_info,
--             encoding ("utf-8" | "utf-16"), docs (buf -> doc), pid, failed (message)
--   c:start() -> true | nil, message     nil: no program of opts.cmd can be run
--   c:stop()                             shutdown and exit; killed when that takes too long
--   c:kill()
--   c:request(method, params, cb, opts?) -> id | nil, message
--       cb(err, result), err = { code, message } (code "timeout" or "exit" for those);
--       a null result is nil. While starting, the request waits for `initialized`.
--       opts.timeout in ms (default cub.config.lsp_timeout_ms)
--   c:cancel(id)                         $/cancelRequest; cb is not called
--   c:notify(method, params)             queued while starting, dropped when not running
--   c:when_ready(fn, failed)             fn() now or after `initialized`; failed(err) instead
--                                        when the server ends first
--   c:supports(method) -> bool           the capability and the server's features
--   c:has_feature(feature) -> bool
--   c:attach(buf, language)  c:detach(buf)
--   c:flush()                            sends the changes not yet sent
--   c:saved(buf)                         didSave
--   c:version(buf) -> the version last sent, or nil
--   c:progress_text() -> string | nil
--
--   client.log(text)                     into *lsp-log* (bounded)
--   client.uri(path) -> "file://..."     client.path(uri) -> path | nil
--
-- Documents: didOpen carries the whole text; later changes come from lsp.text.watch,
-- incremental or full as the server asks. Malformed UTF-8 is sent as one U+FFFD per
-- byte to utf-16 servers and as "?" to utf-8 ones, so that positions stay those of cub.
--
-- Hooks: lsp_attach(buf, c) after didOpen, lsp_sync(buf, c) after it and after every
-- didChange, lsp_detach(buf, c, uri) when the server no longer holds the buffer
-- (closed, killed, or the server ended), lsp_exit(c) when its process has ended.
local ffi = require "ffi"
local bit = require "bit"
local proc = require "proc"
local timer = require "timer"
local vars = require "vars"
local hooks = require "hooks"
local echo = require "echo"
local buffer = require "buffer"
local edit = require "edit"
local json = require "json"
local text = require "lsp.text"

pcall(ffi.cdef, "int getpid(void);")

local M = {}

local MAX_HEADER = 4096
local MAX_BODY = 256 * 1024 * 1024
local MAX_QUEUE = 8 * 1024 * 1024
local MAX_LOG_LINES, MAX_LOG_BYTES, MAX_LOG_ENTRY = 2000, 512 * 1024, 4000
local INITIALIZE_MS = 60000
local STOP_MS = 2000
-- RequestCancelled, ContentModified, ServerCancelled
local SILENT = { [-32800] = true, [-32801] = true, [-32802] = true }

vars.define("lsp_timeout_ms", {
  default = 10000,
  type = { integer = { min = 1 } },
  doc = "Milliseconds a request to a language server may take.",
})

---------------------------------------------------------------------------
-- Log
---------------------------------------------------------------------------

function M.log(message)
  if #message > MAX_LOG_ENTRY then message = message:sub(1, MAX_LOG_ENTRY) .. " ..." end
  local log = buffer.get_or_create("*lsp-log*", { special = true, read_only = true })
  buffer.with_writable(log, function()
    local opts = { undo = false, force = true }
    edit.insert(log, log:len(), message .. "\n", opts)
    local excess = log:line_count() - (MAX_LOG_LINES + 1)
    if log:len() > MAX_LOG_BYTES then
      excess = math.max(excess, log:byte_to_line(log:len() - MAX_LOG_BYTES) + 1)
    end
    if excess > 0 then edit.delete(log, 0, log:line_to_byte(excess), opts) end
  end)
end

---------------------------------------------------------------------------
-- URIs
---------------------------------------------------------------------------

function M.uri(path)
  return "file://" .. path:gsub("[^A-Za-z0-9%-%._~/]", function(c) return ("%%%02X"):format(c:byte()) end)
end

function M.path(uri)
  local authority, path = uri:match("^[Ff][Ii][Ll][Ee]://([^/?#]*)(/[^?#]*)")
  if not path or (authority ~= "" and authority ~= "localhost") then return nil end
  return (path:gsub("%%(%x%x)", function(h) return string.char(tonumber(h, 16)) end))
end

---------------------------------------------------------------------------
-- Framing
---------------------------------------------------------------------------

-- A function taking the pieces of a stream: deliver(body) once per message (false
-- stops), fail(what) on bytes that are no message. A body is joined once, however
-- many pieces it comes in.
function M.reader(deliver, fail)
  local header, parts, need, have = "", nil, nil, 0
  return function(data)
    local pos, n = 1, #data
    while pos <= n do
      if need then
        local take = math.min(need - have, n - pos + 1)
        parts[#parts + 1] = take == n and data or data:sub(pos, pos + take - 1)
        have, pos = have + take, pos + take
        if have == need then
          local body = #parts == 1 and parts[1] or table.concat(parts)
          need, parts = nil, nil
          if not deliver(body) then return end
        end
      else
        local before = #header
        local piece = data:sub(pos, pos + MAX_HEADER - before - 1)
        header = header .. piece
        local s, e = header:find("\r\n\r\n", math.max(1, before - 2), true)
        if s then
          pos = pos + e - before
          local fields = "\r\n" .. header:sub(1, s + 1):lower()
          local length = tonumber(fields:match("\r\ncontent%-length:[ \t]*(%d+)[ \t]*\r\n"))
          if not length or length == 0 or length > MAX_BODY then
            return fail("a header without a usable Content-Length: " .. header:sub(1, 200))
          end
          header, need, have, parts = "", length, 0, {}
        else
          local first = header:match("^([^\n]*)\n")
          if #header >= MAX_HEADER or (first and not first:match("^[%a%-]+:")) then
            return fail("output that is not a message: " .. header:sub(1, 200))
          end
          pos = pos + #piece
        end
      end
    end
  end
end

---------------------------------------------------------------------------
-- Capabilities
---------------------------------------------------------------------------

local function symbol_kinds()
  local kinds = {}
  for i = 1, 26 do kinds[i] = i end
  return kinds
end

-- What cub tells every server it can do.
M.capabilities = {
  general = { positionEncodings = { "utf-8", "utf-16" } },
  window = { workDoneProgress = true, showMessage = {} },
  workspace = {
    applyEdit = true,
    configuration = true,
    workspaceFolders = true,
    didChangeConfiguration = {},
    -- Servers learn of changes on disk from didSave and the open buffers only.
    didChangeWatchedFiles = { dynamicRegistration = false },
    diagnostics = { refreshSupport = true },
    workspaceEdit = {
      documentChanges = true,
      resourceOperations = { "create", "rename", "delete" },
      failureHandling = "abort",
    },
    symbol = { symbolKind = { valueSet = symbol_kinds() } },
    executeCommand = {},
  },
  textDocument = {
    synchronization = { didSave = true },
    completion = {
      contextSupport = true,
      completionItemKind = { valueSet = symbol_kinds() },
      completionItem = {
        insertReplaceSupport = true,
        preselectSupport = true,
        deprecatedSupport = true,
        tagSupport = { valueSet = { 1 } },
        commitCharactersSupport = true,
        snippetSupport = false,
        documentationFormat = { "markdown", "plaintext" },
        labelDetailsSupport = true,
        resolveSupport = { properties = { "documentation", "detail", "additionalTextEdits" } },
      },
    },
    hover = { contentFormat = { "markdown", "plaintext" } },
    signatureHelp = { signatureInformation = { documentationFormat = { "markdown", "plaintext" } } },
    declaration = { linkSupport = true },
    definition = { linkSupport = true },
    typeDefinition = { linkSupport = true },
    implementation = { linkSupport = true },
    references = {},
    documentHighlight = {},
    documentSymbol = { hierarchicalDocumentSymbolSupport = true, symbolKind = { valueSet = symbol_kinds() } },
    publishDiagnostics = { relatedInformation = true, versionSupport = true },
    diagnostic = { relatedDocumentSupport = false },
    rename = { prepareSupport = true },
    formatting = {},
    rangeFormatting = {},
    codeAction = {
      codeActionLiteralSupport = {
        codeActionKind = { valueSet = { "quickfix", "refactor", "source", "source.organizeImports" } },
      },
    },
  },
}

-- method -> server capability, feature
local METHODS = {
  ["textDocument/completion"] = { "completionProvider", "completion" },
  ["completionItem/resolve"] = { "completionProvider", "completion", "resolveProvider" },
  ["textDocument/hover"] = { "hoverProvider", "hover" },
  ["textDocument/signatureHelp"] = { "signatureHelpProvider", "signature_help" },
  ["textDocument/declaration"] = { "declarationProvider", "definition" },
  ["textDocument/definition"] = { "definitionProvider", "definition" },
  ["textDocument/typeDefinition"] = { "typeDefinitionProvider", "definition" },
  ["textDocument/implementation"] = { "implementationProvider", "definition" },
  ["textDocument/references"] = { "referencesProvider", "references" },
  ["textDocument/documentHighlight"] = { "documentHighlightProvider", "highlight" },
  ["textDocument/documentSymbol"] = { "documentSymbolProvider", "symbols" },
  ["workspace/symbol"] = { "workspaceSymbolProvider", "symbols" },
  ["textDocument/diagnostic"] = { "diagnosticProvider", "diagnostics" },
  ["textDocument/formatting"] = { "documentFormattingProvider", "format" },
  ["textDocument/rangeFormatting"] = { "documentRangeFormattingProvider", "format" },
  ["textDocument/rename"] = { "renameProvider", "rename" },
  ["textDocument/prepareRename"] = { "renameProvider", "rename", "prepareProvider" },
  ["textDocument/codeAction"] = { "codeActionProvider", "code_action" },
  ["codeAction/resolve"] = { "codeActionProvider", "code_action", "resolveProvider" },
  ["workspace/executeCommand"] = { "executeCommandProvider", "code_action" },
}

---------------------------------------------------------------------------
-- Client
---------------------------------------------------------------------------

local Client = {}
Client.__index = Client

function M.new(opts)
  local c = setmetatable({
    name = opts.name, root = opts.root, key = opts.name .. "\0" .. opts.root,
    cmd = opts.cmd, settings = opts.settings, init_options = opts.init_options,
    features = opts.features,
    on_request = opts.on_request, on_notify = opts.on_notify,
    on_exit = opts.on_exit, on_change = opts.on_change,
    state = "stopped", docs = {}, crashes = {},
  }, Client)
  c:reset()
  return c
end

-- What belongs to one process.
function Client:reset()
  self.capabilities, self.server_info, self.encoding = nil, nil, nil
  self.sync_change, self.sync_save, self.include_text = 0, false, false
  self.next_id = 0
  self.pending = {}   -- id -> { method, cb, timer }
  self.queue = {}     -- messages waiting for `initialized`
  self.waiting = {}   -- { fn, failed } waiting for it
  self.progress = {}  -- token -> { title, message, percentage }
  self.progress_order = {}
  self.stderr = ""
  self.overloaded = false
end

local function call(c, what, fn, ...)
  local ok, err = pcall(fn, ...)
  if not ok then
    M.log(("[%s] %s: %s"):format(c.name, what, tostring(err)))
    echo.error(c.name .. ": " .. tostring(err))
  end
end

local function changed(c)
  if c.on_change then call(c, "on_change", c.on_change, c) end
end

function Client:send(msg)
  if self.overloaded then return end
  local body = json.encode(msg)
  local p = self.process
  if not p then return end
  local header = ("Content-Length: %d\r\n\r\n"):format(#body)
  if p:pending() + #header + #body > MAX_QUEUE then
    self.overloaded = true
    local message = ("stopped reading its input (%d bytes queued)"):format(p:pending())
    M.log("[" .. self.name .. "] " .. message .. "; stopping it")
    echo.error(self.name .. ": " .. message .. "; stopping it")
    self:kill()
    return
  end
  p:write(header)
  p:write(body)
end

-- Ends this server for good: a protocol error.
function Client:fail(message)
  if not self.process then return end
  self.failed = message
  M.log(("[%s] %s"):format(self.name, message))
  echo.error(("%s: %s (see *lsp-log*)"):format(self.name, message:match("^[^\n\r]*")))
  self.state = "stopping"
  self:kill()
end

function Client:kill()
  if self.process then self.process:kill() end
end

local function on_stderr(c, data)
  data = c.stderr .. data
  local whole = data:match("^.*()\n")
  if not whole then
    if #data < MAX_LOG_ENTRY then
      c.stderr = data
      return
    end
    whole = #data + 1
  end
  c.stderr = data:sub(whole + 1)
  M.log("[" .. c.name .. "] " .. data:sub(1, whole - 1):gsub("\n", "\n[" .. c.name .. "] "))
end

local function finish(c, id, err, result)
  local entry = c.pending[id]
  if not entry then return end
  c.pending[id] = nil
  timer.cancel(entry.timer)
  if err and not SILENT[err.code] then
    M.log(("[%s] %s: %s"):format(c.name, entry.method, tostring(err.message)))
  end
  if entry.cb then call(c, entry.method, entry.cb, err, result) end
end

function Client:handle(msg)
  local id, method = msg.id, msg.method
  local params = msg.params
  if params == json.null then params = nil end
  if type(method) == "string" then
    if id == nil then
      if method == "$/progress" then
        self:on_progress(params)
      elseif self.on_notify then
        call(self, method, self.on_notify, self, method, params or {})
      end
      return
    end
    local process, replied = self.process, false
    local function reply(result, err)
      if replied or self.process ~= process then return end
      replied = true
      if err then
        self:send { jsonrpc = "2.0", id = id, error = err }
      else
        if result == nil then result = json.null end
        self:send { jsonrpc = "2.0", id = id, result = result }
      end
    end
    local ok, err = pcall(self.on_request, self, method, params or {}, reply)
    if not ok then
      M.log(("[%s] %s: %s"):format(self.name, method, tostring(err)))
      reply(nil, { code = -32603, message = tostring(err) })
    end
  elseif id ~= nil then
    local result = msg.result
    if result == json.null then result = nil end
    finish(self, id, msg.error ~= json.null and msg.error or nil, result)
  else
    self:fail("malformed message: neither a method nor an id")
  end
end

function Client:start()
  self:reset()
  self.failed, self.stop_requested, self.restart_wanted = nil, false, false
  local process, first_error
  local read = M.reader(function(body)
    local msg, err = json.decode(body)
    if type(msg) ~= "table" then
      self:fail("malformed message: " .. (err or "not an object"))
    else
      self:handle(msg)
    end
    return self.process == process and not self.failed
  end, function(what) self:fail("malformed message: " .. what) end)

  local candidates = type(self.cmd[1]) == "table" and self.cmd or { self.cmd }
  for _, argv in ipairs(candidates) do
    local err
    process, err = proc.start {
      cmd = argv, cwd = self.root, stdin = true,
      on_stdout = function(data)
        if self.process == process and not self.failed then read(data) end
      end,
      on_stderr = function(data) on_stderr(self, data) end,
      on_exit = function(code, signal)
        if self.process == process then self:exited(code, signal) end
      end,
    }
    if process then break end
    first_error = first_error or err
  end
  if not process then return nil, first_error end

  self.process, self.pid = process, process.pid
  self.state = "starting"
  M.log(("[%s] started (pid %d) in %s"):format(self.name, process.pid, self.root))
  local root_uri = M.uri(self.root)
  self.next_id = 1
  self.pending[1] = {
    method = "initialize",
    cb = function(err, result) self:initialized(err, result) end,
    timer = timer.after(INITIALIZE_MS, function()
      M.log(("[%s] no answer to initialize"):format(self.name))
      self:kill()
    end),
  }
  self:send {
    jsonrpc = "2.0", id = 1, method = "initialize",
    params = {
      processId = ffi.C.getpid(),
      clientInfo = { name = "cub" },
      rootPath = self.root,
      rootUri = root_uri,
      workspaceFolders = { { uri = root_uri, name = self.root:match("[^/]*$") } },
      initializationOptions = self.init_options,
      capabilities = M.capabilities,
    },
  }
  changed(self)
  return true
end

function Client:initialized(err, result)
  if self.state ~= "starting" then return end
  if err or type(result) ~= "table" then
    return self:fail("initialize failed: " .. tostring(err and err.message or "no result"))
  end
  local caps = type(result.capabilities) == "table" and result.capabilities or {}
  local encoding = caps.positionEncoding or "utf-16"
  if encoding ~= "utf-8" and encoding ~= "utf-16" then
    return self:fail("the server insists on position encoding " .. tostring(encoding))
  end
  self.capabilities, self.encoding = caps, encoding
  self.server_info = type(result.serverInfo) == "table" and result.serverInfo or nil
  local sync = caps.textDocumentSync
  if type(sync) == "number" then
    self.sync_change, self.sync_save = sync, sync ~= 0
  elseif type(sync) == "table" then
    self.sync_change = sync.change or 0
    self.sync_save = sync.save and true or false
    self.include_text = type(sync.save) == "table" and sync.save.includeText == true
  end
  self.state = "ready"
  self:send { jsonrpc = "2.0", method = "initialized", params = {} }
  if self.settings then
    self:send { jsonrpc = "2.0", method = "workspace/didChangeConfiguration", params = { settings = self.settings } }
  end
  for _, doc in pairs(self.docs) do self:open(doc) end
  local queue, waiting = self.queue, self.waiting
  self.queue, self.waiting = {}, {}
  for _, msg in ipairs(queue) do
    -- A request cancelled or timed out meanwhile is not sent at all.
    if msg.id == nil or self.pending[msg.id] then self:send(msg) end
  end
  for _, w in ipairs(waiting) do call(self, "when_ready", w[1]) end
  changed(self)
end

function Client:exited(code, signal)
  local expected = self.stop_requested
  if self.stderr ~= "" then on_stderr(self, "\n") end
  M.log(("[%s] exited (%s %d)"):format(self.name, signal ~= 0 and "signal" or "status",
    signal ~= 0 and signal or code))
  self.process, self.pid = nil, nil
  self.state = "stopped"
  timer.cancel(self.stop_timer)
  self:close_docs()
  local pending, waiting = self.pending, self.waiting
  self.pending, self.waiting, self.queue = {}, {}, {}
  self.progress, self.progress_order = {}, {}
  local err = { code = "exit", message = self.name .. " ended" }
  for _, entry in pairs(pending) do
    timer.cancel(entry.timer)
    if entry.cb and entry.method ~= "initialize" and entry.method ~= "shutdown" then
      call(self, entry.method, entry.cb, err, nil)
    end
  end
  for _, w in ipairs(waiting) do
    if w[2] then call(self, "when_ready", w[2], err) end
  end
  hooks.run("lsp_exit", self)
  if self.on_exit then call(self, "on_exit", self.on_exit, self, expected, code, signal) end
  changed(self)
end

function Client:stop()
  if not self.process or self.stop_requested then return end
  self.stop_requested = true
  if self.state ~= "ready" then return self:kill() end
  self:flush()
  self:close_docs()
  self.state = "stopping"
  local process = self.process
  self.stop_timer = timer.after(STOP_MS, function() process:kill() end)
  self.next_id = self.next_id + 1
  self.pending[self.next_id] = {
    method = "shutdown",
    cb = function()
      self:send { jsonrpc = "2.0", method = "exit" }
      process:close_stdin()
    end,
  }
  self:send { jsonrpc = "2.0", id = self.next_id, method = "shutdown" }
  changed(self)
end

function Client:request(method, params, cb, opts)
  local state = self.state
  if state ~= "ready" and state ~= "starting" then return nil, self.name .. " is not running" end
  if state == "ready" then self:flush() end
  self.next_id = self.next_id + 1
  local id = self.next_id
  local ms = opts and opts.timeout or vars.get("lsp_timeout_ms")
  self.pending[id] = {
    method = method, cb = cb,
    timer = timer.after(ms, function()
      if self.state == "ready" then self:notify("$/cancelRequest", { id = id }) end
      finish(self, id, { code = "timeout", message = "no answer in " .. ms .. " ms" })
    end),
  }
  local msg = { jsonrpc = "2.0", id = id, method = method, params = params }
  if state == "starting" then
    self.queue[#self.queue + 1] = msg
  else
    self:send(msg)
  end
  return id
end

function Client:cancel(id)
  local entry = self.pending[id]
  if not entry then return end
  self.pending[id] = nil
  timer.cancel(entry.timer)
  if self.state == "ready" then self:notify("$/cancelRequest", { id = id }) end
end

function Client:notify(method, params)
  local msg = { jsonrpc = "2.0", method = method, params = params }
  if self.state == "ready" then
    self:send(msg)
  elseif self.state == "starting" then
    self.queue[#self.queue + 1] = msg
  end
end

function Client:when_ready(fn, failed)
  if self.state == "ready" then return fn() end
  self.waiting[#self.waiting + 1] = { fn, failed }
end

function Client:has_feature(feature)
  local features = self.features
  if not features then return true end
  for i = 1, #features do
    if features[i] == feature then return true end
  end
  return false
end

function Client:supports(method)
  local need = METHODS[method]
  if not need then return self.capabilities ~= nil end
  if not self:has_feature(need[2]) then return false end
  local cap = self.capabilities and self.capabilities[need[1]]
  if not cap or cap == json.null then return false end
  if need[3] then return type(cap) == "table" and cap[need[3]] == true end
  return true
end

---------------------------------------------------------------------------
-- Documents
---------------------------------------------------------------------------

function Client:clean(s)
  if self.encoding == "utf-8" then return json.valid_utf8(s, "?") end
  return s
end

function Client:open(doc)
  local buf = doc.buf
  if not buf.alive then return end
  doc.watch = text.watch(buf, self.encoding)
  doc.version, doc.gen, doc.open = 1, buf.gen, true
  self:send {
    jsonrpc = "2.0", method = "textDocument/didOpen",
    params = { textDocument = { uri = doc.uri, languageId = doc.language, version = 1, text = self:clean(buf:text()) } },
  }
  hooks.run("lsp_attach", buf, self)
  hooks.run("lsp_sync", buf, self)
end

local function close_doc(c, doc)
  if not doc.open then return end
  doc.open = false
  doc.watch:close()
  doc.watch = nil
  hooks.run("lsp_detach", doc.buf, c, doc.uri)
end

function Client:close_docs()
  for _, doc in pairs(self.docs) do close_doc(self, doc) end
end

function Client:attach(buf, language)
  if self.docs[buf] then return end
  local doc = { buf = buf, uri = M.uri(buf.path), language = language, open = false }
  self.docs[buf] = doc
  if self.state == "ready" then self:open(doc) end
end

function Client:detach(buf)
  local doc = self.docs[buf]
  if not doc then return end
  self.docs[buf] = nil
  if not doc.open then return end
  self:notify("textDocument/didClose", { textDocument = { uri = doc.uri } })
  close_doc(self, doc)
end

function Client:sync(doc)
  local buf = doc.buf
  if not doc.open or not buf.alive then return end
  local changes = doc.watch:take()
  doc.gen = buf.gen
  if (changes and #changes == 0) or self.sync_change == 0 then return end
  if self.sync_change == 1 or not changes or text.lone_cr(buf) then
    changes = { { text = self:clean(buf:text()) } }
  elseif self.encoding == "utf-8" then
    for i = 1, #changes do changes[i].text = self:clean(changes[i].text) end
  end
  doc.version = doc.version + 1
  self:send {
    jsonrpc = "2.0", method = "textDocument/didChange",
    params = { textDocument = { uri = doc.uri, version = doc.version }, contentChanges = changes },
  }
  hooks.run("lsp_sync", buf, self)
end

function Client:flush()
  if self.state ~= "ready" then return end
  for _, doc in pairs(self.docs) do self:sync(doc) end
end

function Client:saved(buf)
  local doc = self.docs[buf]
  if not (doc and doc.open and self.state == "ready") then return end
  self:sync(doc)
  if not self.sync_save then return end
  self:notify("textDocument/didSave", {
    textDocument = { uri = doc.uri },
    text = self.include_text and self:clean(buf:text()) or nil,
  })
end

function Client:version(buf)
  local doc = self.docs[buf]
  return doc and doc.open and doc.version or nil
end

---------------------------------------------------------------------------
-- Progress
---------------------------------------------------------------------------

function Client:on_progress(params)
  local token, value = params and params.token, params and params.value
  if token == nil or type(value) ~= "table" then return end
  if value.kind == "begin" then
    if not self.progress[token] then self.progress_order[#self.progress_order + 1] = token end
    self.progress[token] = { title = value.title or "", message = value.message, percentage = value.percentage }
  elseif value.kind == "report" then
    local p = self.progress[token]
    if not p then return end
    p.message = value.message or p.message
    p.percentage = value.percentage or p.percentage
  elseif value.kind == "end" then
    if not self.progress[token] then return end
    self.progress[token] = nil
    for i, t in ipairs(self.progress_order) do
      if t == token then
        table.remove(self.progress_order, i)
        break
      end
    end
  else
    return -- partial results of a request
  end
  changed(self)
end

-- At most `max` bytes of s, not ending inside a character.
local function clip(s, max)
  if #s <= max then return s end
  while max > 0 and bit.band(s:byte(max + 1), 0xC0) == 0x80 do max = max - 1 end
  return s:sub(1, max) .. "…"
end

function Client:progress_text()
  local p = self.progress[self.progress_order[#self.progress_order]]
  if not p then return nil end
  local out = self.name .. ": " .. clip(p.title, 30)
  if type(p.percentage) == "number" then out = out .. (" %d%%"):format(p.percentage) end
  return out
end

return M
