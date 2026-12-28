-- lsp: language servers. Decides which servers (lsp/servers.lua) serve which
-- buffer, keeps one process (lsp/client.lua) per (name, root), and is what the
-- features built on them use.
--
-- A file buffer gets its servers soon after a window shows it, in the background. A
-- server is ended cub.config.lsp_linger_ms after its last buffer is gone, restarted
-- with growing pauses when it crashes (given up after lsp.limits.crashes within
-- lsp.limits.window_ms), and sent shutdown/exit when cub leaves. Changes reach it
-- before every request and after cub.config.lsp_sync_delay_ms without an edit.
--
-- API
--   lsp.clients(buf) -> c[]         the buffer's clients, in the order of its mode's list
--   lsp.request(buf, method, make_params, cb, opts?) -> handle | nil, message
--       asks every server of the buffer that can answer `method`; one still starting
--       is waited for. make_params(c) -> params, or nil not to ask that server (its
--       answer is then nil); it is called when the request can be sent (positions
--       depend on c.encoding).
--       cb(result, c, pending, err) once per server: result nil for null or none,
--       pending the servers yet to answer (0 at the last), err = { code, message }.
--       nil, message when no server can answer; cb is then never called.
--       opts.stale = "edit": an answer arriving after the buffer changed is dropped
--       (cb not called); "point": also after point of the current view moved.
--       opts.timeout in ms (default cub.config.lsp_timeout_ms). Errors go to *lsp-log*.
--       opts.only = c: that server alone.
--       handle:cancel()             tells the servers; cb is not called again
--   lsp.gather(buf, method, make_params, done, opts?) -> handle | nil, message
--       as request, but done(answers, err) once, when all have answered: answers =
--       { { c = client, result = ... } } of those with a result, in the servers' order;
--       err: the first error.
--   lsp.unavailable(buf)            says why a request could not be made
--   lsp.position_params(c, buf, pos) -> { textDocument = { uri }, position = ... }
--   lsp.uri(path) -> uri            lsp.path(uri) -> path | nil
--   lsp.buffer_of(uri) -> buf | nil
--   lsp.flush(buf)                  sends the buffer's unsent changes now
--   lsp.apply_text_edits(buf, edits, encoding?) -> true | nil, message
--       TextEdits, all positions against the text as it is now (encoding default
--       "utf-16"); one undo step. Nothing is changed when they overlap or buf cannot
--       be changed.
--   lsp.apply_workspace_edit(edit, opts?) -> applied, message | nil
--       opts.client (its encoding and document versions) or opts.encoding,
--       opts.done(applied, message). Files not open are opened without being shown and
--       left unsaved; one undo step per buffer. Creating, renaming and deleting
--       files is asked about first: then nil is returned and done is called later.
--   lsp.restart(buf)  lsp.stop(buf)  lsp.shutdown()
--   lsp.log(text)                   into *lsp-log*
--   lsp.limits                      { crashes, window_ms, restart_ms, exit_ms }
--
-- Hooks: lsp_attach(buf, c), lsp_detach(buf, c) (lsp/client.lua), and
-- lsp_notification(c, method, params) for what the server says on its own, such as
-- textDocument/publishDiagnostics (params as decoded: null is json.null).
--
-- Server requests answered: workspace/configuration (from the server's settings),
-- client/registerCapability and unregisterCapability (accepted; cub watches no files:
-- servers see didSave and the open buffers), workspace/workspaceFolders,
-- workspace/applyEdit, window/showMessageRequest (M-x lsp_answer),
-- window/workDoneProgress/create. Others get MethodNotFound.
local core = require "core"
local vars = require "vars"
local hooks = require "hooks"
local echo = require "echo"
local json = require "json"
local buffer = require "buffer"
local edit = require "edit"
local undo = require "undo"
local timer = require "timer"
local view = require "view"
local modes = require "modes"
local commands = require "commands"
local prompt = require "prompt"
local proc = require "proc"
local text = require "lsp.text"
local diff = require "diff"
local client = require "lsp.client"
local servers = require "lsp.servers"

local M = {}

M.log, M.uri, M.path = client.log, client.uri, client.path
M.limits = { crashes = 5, window_ms = 5 * 60 * 1000, restart_ms = 1000, exit_ms = 250 }

vars.define("lsp", {
  default = not core.sys.headless(),
  type = "boolean",
  buffer_local = true,
  doc = "Whether language servers are used (per buffer too). Off by default without a window.",
})
vars.define("lsp_sync_delay_ms", {
  default = 150,
  type = { integer = { min = 0 } },
  doc = "Milliseconds without an edit after which changes are sent to the language servers.",
})
vars.define("lsp_linger_ms", {
  default = 30000,
  type = { integer = { min = 0 } },
  doc = "Milliseconds a language server is kept after its last buffer was closed.",
})
vars.define("lsp_max_file_bytes", {
  default = 4 * 1024 * 1024,
  type = { integer = { min = 0 } },
  doc = "Larger buffers are not shown to language servers.",
})

local clients = {} -- key (name, root) -> client
local missing = {} -- server name -> why it cannot be started
-- buf -> { path, mode, gen, clients } as it was when its servers were chosen; only buffers
-- with LSP on are here
local tracked = {}
local asking       -- the server's question waiting for lsp_answer
local exiting = false
local command_guards = {} -- client -> { { gens = { [buf] = gen } } } for executeCommand

---------------------------------------------------------------------------
-- Server requests and notifications
---------------------------------------------------------------------------

local function lookup(settings, section)
  local value = settings
  if type(section) == "string" then
    for part in section:gmatch("[^.]+") do
      if type(value) ~= "table" then return json.null end
      value = value[part]
    end
  end
  if value == nil then return json.null end
  return value
end

local MESSAGE_TYPES = { "error", "warning", "info", "log" }

local function show_message(c, params)
  local message = ("%s: %s"):format(c.name, tostring(params.message))
  M.log(("[%s] %s: %s"):format(c.name, MESSAGE_TYPES[params.type] or "message", tostring(params.message)))
  local line = message:match("^[^\n]*")
  if params.type == 1 then echo.error(line) else echo.show(line) end
end

local REQUESTS = {
  ["workspace/configuration"] = function(c, params, reply)
    local out = {}
    for i, item in ipairs(params.items or {}) do out[i] = lookup(c.settings, item.section) end
    reply(json.array(out))
  end,
  ["client/registerCapability"] = function(_, _, reply) reply(nil) end,
  ["client/unregisterCapability"] = function(_, _, reply) reply(nil) end,
  ["window/workDoneProgress/create"] = function(_, _, reply) reply(nil) end,
  ["workspace/diagnostic/refresh"] = function(c, _, reply)
    reply(nil)
    hooks.run("lsp_diagnostic_refresh", c)
  end,
  ["workspace/workspaceFolders"] = function(c, _, reply)
    reply { { uri = M.uri(c.root), name = c.root:match("[^/]*$") } }
  end,
  ["workspace/applyEdit"] = function(c, params, reply)
    M.apply_workspace_edit(params.edit or {}, {
      client = c, server_request = true,
      done = function(applied, reason) reply { applied = applied, failureReason = reason } end,
    })
  end,
  ["window/showMessageRequest"] = function(c, params, reply)
    local titles = {}
    for i, action in ipairs(params.actions or {}) do titles[i] = action.title end
    if #titles == 0 then
      show_message(c, params)
      return reply(nil)
    end
    if asking then asking.reply(nil) end
    local function choose(title)
      for i, t in ipairs(titles) do
        if t == title then return reply(params.actions[i]) end
      end
    end
    asking = { client = c, name = c.name, titles = titles, reply = choose }
    show_message(c, { type = params.type,
      message = ("%s [M-x lsp_answer: %s]"):format(tostring(params.message), table.concat(titles, ", ")) })
  end,
}

local function on_request(c, method, params, reply)
  local handler = REQUESTS[method]
  if handler then return handler(c, params, reply) end
  reply(nil, { code = -32601, message = "method not found: " .. method })
end

local function on_notify(c, method, params)
  if method == "window/showMessage" then
    show_message(c, params)
  elseif method == "window/logMessage" then
    M.log(("[%s] %s: %s"):format(c.name, MESSAGE_TYPES[params.type] or "message", tostring(params.message)))
  elseif method ~= "textDocument/publishDiagnostics" or c:has_feature("diagnostics") then
    hooks.run("lsp_notification", c, method, params)
  end
end

---------------------------------------------------------------------------
-- Processes
---------------------------------------------------------------------------

local function forget(c)
  if clients[c.key] == c and next(c.docs) == nil and not c.user_stopped then
    clients[c.key] = nil
    return true
  end
end

local function clear_asking(c)
  if asking and asking.client == c then asking = nil end
end

local function give_up(c, message)
  clear_asking(c)
  c.failed, c.state = message, "failed"
  M.log(("[%s] %s"):format(c.name, message))
  echo.error(c.name .. ": " .. message)
end

local function start(c)
  local ok, err = c:start()
  if not ok then give_up(c, "cannot be started: " .. err) end
end

local function on_exit(c, expected)
  clear_asking(c)
  if exiting or clients[c.key] ~= c then return end
  if c.failed then
    c.state = "failed"
    forget(c)
    return
  end
  if expected then
    if c.restart_wanted or (next(c.docs) and not c.user_stopped) then start(c) end
    return
  end
  if forget(c) then return end
  local now = core.sys.now()
  local recent = { now }
  for _, t in ipairs(c.crashes) do
    if now - t < M.limits.window_ms then recent[#recent + 1] = t end
  end
  c.crashes = recent
  if #recent >= M.limits.crashes then
    give_up(c, "keeps crashing, gave up (M-x lsp_restart)")
    return
  end
  local delay = M.limits.restart_ms * 2 ^ (#recent - 1)
  M.log(("[%s] crashed, restarting in %d ms"):format(c.name, delay))
  c.state = "waiting"
  c.retry = timer.after(delay, function() start(c) end)
end

-- Ends the process (and a pending restart) of c.
local function halt(c)
  clear_asking(c)
  timer.cancel(c.retry)
  c.restart_wanted = false
  if c.process then
    c:stop()
  elseif c.state == "waiting" then
    c.state = "stopped"
  end
end

local function restart(c)
  clear_asking(c)
  timer.cancel(c.retry)
  c.user_stopped, c.failed, c.crashes = false, nil, {}
  if c.process then
    c.restart_wanted = true
    c:stop()
  else
    start(c)
  end
end

local function linger(c)
  if next(c.docs) or c.user_stopped then return end
  timer.cancel(c.linger)
  c.linger = timer.after(vars.get("lsp_linger_ms"), function()
    if next(c.docs) or c.user_stopped or clients[c.key] ~= c then return end
    clients[c.key] = nil
    halt(c)
  end)
end

---------------------------------------------------------------------------
-- Buffers
---------------------------------------------------------------------------

local function parent(dir)
  if dir == "/" then return nil end
  local up = dir:match("^(.*)/[^/]*$")
  return up == "" and "/" or up
end

local function find_root(markers, path)
  local dir = parent(path) or "/"
  for _, marker in ipairs(markers or {}) do
    local d = dir
    while d do
      if core.file.stat((d == "/" and "" or d) .. "/" .. marker) then return d end
      d = parent(d)
    end
  end
  -- The directory of a new file may not exist yet; the server has to run somewhere.
  while dir ~= "/" and not core.file.stat(dir) do dir = parent(dir) end
  return dir
end

local function client_for(spec, path)
  local root = find_root(spec.root_markers, path)
  local key = spec.name .. "\0" .. root
  local c = clients[key]
  if c then return c end
  if missing[spec.name] then return nil end
  c = client.new {
    name = spec.name, root = root, cmd = spec.cmd, settings = spec.settings,
    init_options = spec.init_options, features = spec.features,
    on_request = on_request, on_notify = on_notify, on_exit = on_exit,
    on_change = function() modes.update_mode_line() end,
  }
  local ok, err = c:start()
  if not ok then
    missing[spec.name] = err
    M.log(("[%s] not used: %s"):format(spec.name, err))
    return nil
  end
  clients[key] = c
  return c
end

local function drop(buf)
  local r = tracked[buf]
  if not r then return end
  tracked[buf] = nil
  for _, c in ipairs(r.clients) do
    c:detach(buf)
    linger(c)
  end
end

local function enabled(buf)
  return buf.path ~= nil and vars.get("lsp", buf) == true
end

local function outdated(buf, r)
  return buf.path ~= r.path or buf.major_mode ~= r.mode or not enabled(buf)
end

-- Gives buf the servers its path, mode and settings call for.
local function evaluate(buf)
  if exiting or not buf.alive then return end
  local r = tracked[buf]
  if r and not outdated(buf, r) then return end
  drop(buf)
  if not enabled(buf) or not buf.major_mode then return end
  r = { path = buf.path, mode = buf.major_mode, gen = buf.gen, clients = {} }
  tracked[buf] = r
  if buf:len() > vars.get("lsp_max_file_bytes") then return end
  for _, spec in ipairs(servers.for_mode(r.mode)) do
    local c = client_for(spec, r.path)
    if c then
      r.clients[#r.clients + 1] = c
      timer.cancel(c.linger)
      c:attach(buf, spec.language_id or r.mode:gsub("%-mode$", ""))
    end
  end
  modes.update_mode_line()
end

local scan_timer

local function scan()
  scan_timer = nil
  local window = require "window"
  for _, win in ipairs(window.all()) do
    if win.view then evaluate(win.view.buf) end
  end
  -- post_event asks for the current buffer too, on screen or not.
  evaluate(buffer.current())
end

-- Later, so that whatever else reacts to the file being opened (major mode hooks,
-- directory variables) has had its say, and the window shows it.
local function schedule(buf)
  if not scan_timer and buf and enabled(buf) then scan_timer = timer.after(0, scan) end
end

hooks.add("buffer_opened", schedule)
hooks.add("view_buffer_changed", function(_, buf) schedule(buf) end)
hooks.add("major_mode_changed", schedule)
hooks.add("buffer_killed", drop)

local flush_timer, last_edit

local function flush_all()
  local wait = last_edit + vars.get("lsp_sync_delay_ms") - core.sys.now()
  if wait > 0 then
    flush_timer = timer.after(wait, flush_all)
    return
  end
  flush_timer = nil
  for _, c in pairs(clients) do c:flush() end
end

hooks.add("post_event", function()
  for buf, r in pairs(tracked) do
    if buf.gen ~= r.gen then
      r.gen = buf.gen
      if r.clients[1] then
        last_edit = core.sys.now()
        local delay = vars.get("lsp_sync_delay_ms")
        -- One already waiting is moved only when the delay has been shortened since.
        if flush_timer and flush_timer.due > last_edit + delay then
          timer.cancel(flush_timer)
          flush_timer = nil
        end
        flush_timer = flush_timer or timer.after(delay, flush_all)
      end
    end
    if outdated(buf, r) and not scan_timer then
      scan_timer = timer.after(0, function()
        scan_timer = nil
        for b, record in pairs(tracked) do
          if outdated(b, record) then evaluate(b) end
        end
        scan()
      end)
    end
  end
  -- The variable may have been turned on since the buffer was shown.
  local buf = buffer.current()
  if not tracked[buf] and buf.major_mode then schedule(buf) end
end)

hooks.add("after_save", function(buf)
  evaluate(buf) -- saved under another name: closed there, opened here
  local r = tracked[buf]
  if r then
    for _, c in ipairs(r.clients) do c:saved(buf) end
  end
end)

modes.define_segment("lsp_progress", "right", 80, function(v)
  local r = tracked[v.buf]
  if not r then return nil end
  for _, c in ipairs(r.clients) do
    local progress = c:progress_text()
    if progress then return (progress:gsub("%%", "%%%%")) end
  end
end)

---------------------------------------------------------------------------
-- Requests
---------------------------------------------------------------------------

function M.clients(buf)
  local r = tracked[buf]
  local out = {}
  for i, c in ipairs(r and r.clients or {}) do out[i] = c end
  return out
end

function M.flush(buf)
  for _, c in ipairs(M.clients(buf)) do
    local doc = c.docs[buf]
    if doc and c.state == "ready" then c:sync(doc) end
  end
end

function M.buffer_of(uri)
  local path = M.path(uri)
  return path and buffer.find_by_path(path)
end

function M.position_params(c, buf, pos)
  local line, character = text.position(buf, pos, c.encoding)
  return { textDocument = { uri = c.docs[buf].uri }, position = { line = line, character = character } }
end

local Handle = {}
Handle.__index = Handle

function Handle:cancel()
  self.cancelled = true
  for c, id in pairs(self.ids) do c:cancel(id) end
end

function M.request(buf, method, make_params, cb, opts)
  opts = opts or {}
  evaluate(buf)
  local list = {}
  for _, c in ipairs(M.clients(buf)) do
    if (not opts.only or c == opts.only)
      and ((c.state == "ready" and c:supports(method)) or c.state == "starting") then
      list[#list + 1] = c
    end
  end
  if #list == 0 then return nil, "no language server here can answer " .. method end

  local handle = setmetatable({ ids = {}, pending = #list }, Handle)
  local gen, v = buf.gen, view.current()
  local point = v and v.buf == buf and v:point()
  local function stale()
    if not buf.alive then return true end
    if not opts.stale then return false end
    if buf.gen ~= gen then return true end
    if opts.stale ~= "point" then return false end
    local now = view.current()
    return point and (now.buf ~= buf or now:point() ~= point)
  end
  local function answer(c, err, result)
    handle.ids[c] = nil
    if handle.cancelled then return end
    handle.pending = handle.pending - 1
    if stale() then return end
    cb(result, c, handle.pending, err)
  end
  for _, c in ipairs(list) do
    c:when_ready(function()
      if handle.cancelled then return end
      local params = c.docs[buf] and c:supports(method) and make_params(c)
      if not params then return answer(c) end
      local id, message = c:request(method, params, function(err, result) answer(c, err, result) end,
        { timeout = opts.timeout })
      if not id then return answer(c, { code = "exit", message = message }) end
      handle.ids[c] = id
    end, function(err) answer(c, err) end)
  end
  return handle
end

function M.gather(buf, method, make_params, done, opts)
  local answers, failed = {}, nil
  local order = {}
  for i, c in ipairs(M.clients(buf)) do order[c] = i end
  return M.request(buf, method, make_params, function(result, c, pending, err)
    if result ~= nil then answers[#answers + 1] = { c = c, result = result } end
    failed = failed or err
    if pending > 0 then return end
    table.sort(answers, function(a, b) return (order[a.c] or 0) < (order[b.c] or 0) end)
    done(answers, failed)
  end, opts)
end

function M.unavailable(buf)
  if #M.clients(buf) == 0 then
    echo.show("No language server for this buffer")
  else
    echo.show("The language server cannot do that here")
  end
end

---------------------------------------------------------------------------
-- Edits from a server
---------------------------------------------------------------------------

-- The edits in byte offsets, ascending; inserts at a place before what replaces there,
-- otherwise in the order given.
local function plan(buf, edits, encoding)
  local out = {}
  for i, e in ipairs(edits) do
    local from, to = e.range.start, e.range["end"]
    local s = text.offset(buf, from.line, from.character, encoding)
    local f = text.offset(buf, to.line, to.character, encoding)
    if s > f then s, f = f, s end
    local new = e.newText
    if core.buf.crlf(buf.id) then new = new:gsub("\r\n", "\n") end
    out[i] = { s = s, f = f, text = new, i = i }
  end
  table.sort(out, function(a, b)
    if a.s ~= b.s then return a.s < b.s end
    local ai, bi = a.s == a.f, b.s == b.f
    if ai ~= bi then return ai end
    return a.i < b.i
  end)
  for i = 2, #out do
    if out[i].s < out[i - 1].f then return nil, "the edits overlap" end
  end
  return out
end

local EDIT_OPTS = { allow_outside_narrow = true }

local function continuation(s, i)
  local b = s:byte(i)
  return b and b >= 0x80 and b < 0xC0
end

-- Length of a valid UTF-8 sequence at s[i], or 0 where a byte is malformed.
local function utf8_seq_len(s, i)
  local function cont(b) return b and b >= 0x80 and b <= 0xBF end
  local b1, b2 = s:byte(i), s:byte(i + 1)
  if b1 < 0x80 then return 1 end
  if b1 >= 0xC2 and b1 <= 0xDF then return cont(b2) and 2 or 0 end
  if b1 >= 0xE0 and b1 <= 0xEF then
    if not cont(b2) or (b1 == 0xE0 and b2 < 0xA0) or (b1 == 0xED and b2 >= 0xA0) then return 0 end
    return cont(s:byte(i + 2)) and 3 or 0
  end
  if b1 >= 0xF0 and b1 <= 0xF4 then
    if not cont(b2) or (b1 == 0xF0 and b2 < 0x90) or (b1 == 0xF4 and b2 >= 0x90) then return 0 end
    return cont(s:byte(i + 2)) and cont(s:byte(i + 3)) and 4 or 0
  end
  return 0
end

-- What a server of this encoding saw for `s`, and where its bytes were in `s` (nil
-- when one byte maps to one); a utf-16 server sees U+FFFD for each malformed byte.
local function seen_text(s, encoding)
  if encoding == "utf-8" then return json.valid_utf8(s, "?"), nil end
  local seen = json.valid_utf8(s)
  if seen == s then return seen, nil end
  local bounds = { [0] = 0 }
  local ci, oi = 0, 1
  while oi <= #s do
    local n = utf8_seq_len(s, oi)
    if n == 0 then
      bounds[ci + 3] = oi
      ci, oi = ci + 3, oi + 1
    else
      for k = 1, n do bounds[ci + k] = oi - 1 + k end
      ci, oi = ci + n, oi + n
    end
  end
  return seen, bounds
end

local function original_at(bounds, k)
  if not bounds then return k end
  return bounds[k]
end

-- Replaces what differs between the text the server saw and `new`, in `old` at `base`,
-- leaving alone what is the same and refusing a changed range that holds bad bytes.
local function within_ops(old, new, encoding, base)
  local seen, bounds = seen_text(old, encoding)
  local most = math.min(#seen, #new)
  local head = 0
  while head < most and seen:byte(head + 1) == new:byte(head + 1) do head = head + 1 end
  while head > 0 and (continuation(seen, head + 1) or continuation(new, head + 1)) do head = head - 1 end
  local rest = most - head
  local tail = 0
  while tail < rest and seen:byte(#seen - tail) == new:byte(#new - tail) do tail = tail + 1 end
  while tail > 0 and (continuation(seen, #seen - tail + 1) or continuation(new, #new - tail + 1)) do
    tail = tail - 1
  end
  local a, b = original_at(bounds, head), original_at(bounds, #seen - tail)
  if not a or not b then return nil, "the edit changes invalid UTF-8" end
  local changed = old:sub(a + 1, b)
  if json.valid_utf8(changed) ~= changed then return nil, "the edit changes invalid UTF-8" end
  local text = new:sub(head + 1, #new - tail)
  if (a == b and text == "") or changed == text then return {} end
  return { { s = base + a, f = base + b, text = text } }
end

-- starts[i]: the byte offset of line i of s; one past the last line, #s.
local function line_starts(s)
  local starts, at = { 0 }, s:find("\n", 1, true)
  while at do
    starts[#starts + 1] = at
    at = s:find("\n", at + 1, true)
  end
  if starts[#starts] < #s then starts[#starts + 1] = #s end
  return starts
end

-- One edit, as the replacements to make from the end, changing no more than differs
-- from what the server saw, so that point and marks stay where they are: a formatter
-- may send the whole text for a few spaces.
local function replace_ops(buf, e, encoding)
  local s, f, new = e.s, e.f, e.text
  local old = buf:read(s, f - s)
  local seen, bounds = seen_text(old, encoding)
  if not seen:find("\n", 1, true) then
    local ops, message = within_ops(old, new, encoding, s)
    if not ops then return nil, message end
    return ops
  end
  local a, b = line_starts(seen), line_starts(new)
  local hunks = diff.lines(seen, new)
  local out = {}
  local function part(i, n, j, m)
    local from, to = a[i], a[i + n]
    local orig_from, orig_to = original_at(bounds, from), original_at(bounds, to)
    if not orig_from or not orig_to then return nil, "the edit changes invalid UTF-8" end
    local ops, message = within_ops(old:sub(orig_from + 1, orig_to), new:sub(b[j] + 1, b[j + m]),
      encoding, s + orig_from)
    if not ops then return nil, message end
    for _, op in ipairs(ops) do out[#out + 1] = op end
    return true
  end
  for i = #hunks, 1, -1 do
    local h = hunks[i]
    if h[2] == h[4] then
      -- As many lines as before: each for itself.
      for k = h[2] - 1, 0, -1 do
        local ok, message = part(h[1] + k, 1, h[3] + k, 1)
        if not ok then return nil, message end
      end
    else
      local ok, message = part(h[1], h[2], h[3], h[4])
      if not ok then return nil, message end
    end
  end
  return out
end

local function validate_text_edits(buf, edits, encoding)
  if not buf.alive then return nil, "the buffer is gone" end
  if buf.read_only then return nil, buf.name .. " is read-only" end
  if text.lone_cr(buf) then
    return nil, "the buffer has a lone \\r; servers count it as a line end"
  end
  encoding = encoding or "utf-16"
  local list, message = plan(buf, edits, encoding)
  if not list then return nil, message end
  local all = {}
  for i = #list, 1, -1 do
    local ops, why = replace_ops(buf, list[i], encoding)
    if not ops then return nil, why end
    for _, op in ipairs(ops) do all[#all + 1] = op end
  end
  return all
end

function M.apply_text_edits(buf, edits, encoding)
  local all, message = validate_text_edits(buf, edits, encoding)
  if not all then return nil, message end
  local mark = undo.mark(buf)
  local ok, err = pcall(function()
    -- From the end, so that the positions of the earlier ones stay right.
    for _, op in ipairs(all) do edit.replace(buf, op.s, op.f, op.text, EDIT_OPTS) end
  end)
  undo.amalgamate(buf, mark)
  if not ok then return nil, tostring(err) end
  return true
end

local function operations(workspace_edit)
  local ops = {}
  if workspace_edit.documentChanges then
    for _, change in ipairs(workspace_edit.documentChanges) do
      if change.kind then
        ops[#ops + 1] = change
      else
        ops[#ops + 1] = { uri = change.textDocument.uri, version = change.textDocument.version, edits = change.edits }
      end
    end
  else
    for uri, edits in pairs(workspace_edit.changes or {}) do ops[#ops + 1] = { uri = uri, edits = edits } end
    table.sort(ops, function(a, b) return a.uri < b.uri end)
  end
  return ops
end

local function local_path(uri)
  return M.path(uri) or error("not a file: " .. tostring(uri), 0)
end

local function exists(path) return core.file.lstat(path) ~= nil end

local function check(ok, message, path)
  if not ok then error(path .. ": " .. tostring(message), 0) end
end

local function make_parents(path)
  local dir = parent(path)
  if dir and not exists(dir) then
    make_parents(dir)
    check(core.file.mkdir(dir), "cannot create the directory", dir)
  end
end

local function delete(path, recursive)
  if core.file.lstat(path).type ~= "dir" then
    check(core.file.remove(path), "cannot delete", path)
    return
  end
  if recursive then
    for _, name in ipairs(core.file.list(path)) do
      name = name:gsub("/$", "")
      if name ~= "." and name ~= ".." then delete(path .. "/" .. name, true) end
    end
  end
  check(core.file.rmdir(path), "cannot delete the directory", path)
end

-- A target that exists: true to replace it, false to leave the operation out.
local function replace_target(path, options)
  if not exists(path) then return true end
  if options.overwrite then
    delete(path, false)
    return true
  end
  if options.ignoreIfExists then return false end
  error(path .. " exists", 0)
end

local function do_file_op(op)
  local options = op.options or {}
  if op.kind == "create" then
    local path = local_path(op.uri)
    if not replace_target(path, options) then return end
    make_parents(path)
    check(core.file.touch(path), "cannot create", path)
  elseif op.kind == "rename" then
    local from, to = local_path(op.oldUri), local_path(op.newUri)
    if not replace_target(to, options) then return end
    make_parents(to)
    check(core.file.rename(from, to), "cannot rename", from)
    for _, buf in ipairs(buffer.list()) do
      local path = buf.path
      if path and (path == from or path:sub(1, #from + 1) == from .. "/") then
        buf:set_path(to .. path:sub(#from + 1))
        evaluate(buf)
      end
    end
  elseif op.kind == "delete" then
    local path = local_path(op.uri)
    if not exists(path) then
      if options.ignoreIfNotExists then return end
      error(path .. " does not exist", 0)
    end
    delete(path, options.recursive)
  else
    error("unknown file operation " .. tostring(op.kind), 0)
  end
end

local function describe(op, root)
  local options = op.options or {}
  local function named(path)
    if root and path ~= root and path:sub(1, #root + 1) ~= root .. "/" then
      return path .. " (outside the project)"
    end
    return path
  end
  if op.kind == "rename" then
    local from, to = local_path(op.oldUri), local_path(op.newUri)
    local why = options.overwrite and exists(to) and " (overwrite)" or ""
    return ("rename %s to %s%s"):format(named(from), named(to), why)
  elseif op.kind == "delete" then
    local path = named(local_path(op.uri))
    if options.recursive then return "recursively delete " .. path end
    return "delete " .. path
  elseif op.kind == "create" then
    local path = local_path(op.uri)
    if options.overwrite and exists(path) then return "overwrite " .. named(path) end
    return "create " .. named(path)
  end
  return ("%s %s"):format(op.kind, named(local_path(op.uri)))
end

-- The buffer a text edit goes to, opening the file without showing it.
local function edit_target(path, opened)
  local buf = buffer.find_by_path(path)
  if not buf then
    buf = buffer.new(path:match("[^/]*$"))
    local ok, err = buf:load(path)
    if not ok then
      buffer.kill(buf)
      error(path .. ": " .. tostring(err), 0)
    end
    hooks.run("buffer_opened", buf)
    opened[#opened + 1] = buf
  end
  if buf.read_only then error(buf.name .. " is read-only", 0) end
  return buf
end

-- A client that sends an edit has to hold the target, or it computes from another text.
local function adopt(c, buf)
  if not c or c.docs[buf] then return end
  if not enabled(buf) or buf:len() > vars.get("lsp_max_file_bytes") then return end
  local language = buf.major_mode and buf.major_mode:gsub("%-mode$", "") or "plaintext"
  c:attach(buf, language)
end

-- Refuses a target the client did not hold when the request was sent if applying the
-- edit could lose text the server did not see; only then gives it to the servers.
local function prepare(c, buf, known)
  if known then
    local gen = known[buf]
    if gen then
      if buf.gen ~= gen then
        error(buf.name .. " changed since the server computed the edit", 0)
      end
    elseif buf:is_dirty() then
      error(buf.name .. " is modified and the server does not hold it", 0)
    elseif buf:disk_state() ~= "same" then
      error(buf.name .. " changed on disk and the server does not hold it", 0)
    end
  else
    local doc = c and c.docs[buf]
    if not (doc and doc.open) then
      if buf:is_dirty() then
        error(buf.name .. " is modified and the server does not hold it", 0)
      end
      if buf:disk_state() ~= "same" then
        error(buf.name .. " changed on disk and the server does not hold it", 0)
      end
    end
  end
  evaluate(buf)
  adopt(c, buf)
end

local function check_version(c, buf, version)
  if not c or type(version) ~= "number" then return end
  local doc = c.docs[buf]
  if not doc or not doc.open then return end
  c:sync(doc)
  if doc.version ~= version then
    error(("%s changed since the server computed the edit"):format(buf.name), 0)
  end
end

local function run_operations(ops, c, encoding, has_file_ops, known)
  local opened, marks = {}, {}
  local checked, before = {}, {}
  local function check(buf)
    if checked[buf] then return end
    prepare(c, buf, known)
    checked[buf] = true
  end
  local ok, err = pcall(function()
    -- Pre-validate all operations we can before mutating any buffer or file.
    local vexists_map = {}
    local function vexists(path)
      if vexists_map[path] ~= nil then return vexists_map[path] end
      return exists(path)
    end
    local pre_edited = {}
    for _, op in ipairs(ops) do
      if op.kind then
        local options = op.options or {}
        if op.kind == "create" then
          local path = local_path(op.uri)
          if vexists(path) and not options.overwrite and not options.ignoreIfExists then
            error(path .. " exists", 0)
          end
          vexists_map[path] = true
        elseif op.kind == "rename" then
          local from, to = local_path(op.oldUri), local_path(op.newUri)
          if not vexists(from) then error(from .. ": cannot rename", 0) end
          if vexists(to) and not options.overwrite and not options.ignoreIfExists then
            error(to .. " exists", 0)
          end
          vexists_map[from] = false
          vexists_map[to] = true
        elseif op.kind == "delete" then
          local path = local_path(op.uri)
          if not vexists(path) and not options.ignoreIfNotExists then
            error(path .. " does not exist", 0)
          end
          vexists_map[path] = false
        else
          error("unknown file operation " .. tostring(op.kind), 0)
        end
      else
        local path = local_path(op.uri)
        -- If a prior file op touched this path (or an earlier text edit mutated it),
        -- validate it when we reach it; otherwise fully pre-validate now.
        if vexists_map[path] == nil and not pre_edited[path] then
          local buf = edit_target(path, opened)
          check(buf)
          check_version(c, buf, op.version)
          local all, message = validate_text_edits(buf, op.edits, encoding)
          if not all then error(buf.name .. ": " .. message, 0) end
          pre_edited[path] = true
        end
      end
    end
    local versions_checked = {}
    for _, op in ipairs(ops) do
      if op.kind then
        do_file_op(op)
      else
        local buf = edit_target(local_path(op.uri), opened)
        check(buf)
        -- Our own edits move the version on: only the first of a buffer compares.
        if not versions_checked[buf] then
          check_version(c, buf, op.version)
          versions_checked[buf] = true
        end
        before[buf] = before[buf] or buf.gen
        marks[buf] = marks[buf] or undo.mark(buf)
        local done, message = M.apply_text_edits(buf, op.edits, encoding)
        if not done then error(message, 0) end
      end
    end
  end)
  for buf, mark in pairs(marks) do
    if buf.alive then undo.amalgamate(buf, mark) end
  end
  if not ok then
    -- Abort: revert any buffer edits applied before the failure and close newly opened buffers.
    local opened_set = {}
    for _, buf in ipairs(opened) do opened_set[buf] = true end
    for buf, old in pairs(before) do
      if buf.alive and buf.gen ~= old and not opened_set[buf] then
        pcall(undo.undo, buf)
      end
    end
    for _, buf in ipairs(opened) do
      if buf.alive then buffer.kill(buf) end
    end
    M.log("workspace edit: " .. tostring(err))
    echo.error("Edit not applied: " .. tostring(err))
    return false, tostring(err)
  end
  if c then
    for buf, old in pairs(before) do
      if buf.alive and buf.gen ~= old then
        for _, guard in ipairs(command_guards[c] or {}) do
          -- nil: opened by this edit, so it was as on disk until now.
          if guard[buf] == old or guard[buf] == nil then guard[buf] = buf.gen end
        end
      end
    end
  end
  local unsaved = 0
  for _, buf in ipairs(opened) do
    if buf.alive and buf:is_dirty() then unsaved = unsaved + 1 end
  end
  if unsaved > 0 then
    echo.show(("Edited %d file%s not open before; save with C-x s"):format(unsaved, unsaved == 1 and "" or "s"))
  end
  return true
end

function M.apply_workspace_edit(workspace_edit, opts)
  opts = opts or {}
  local c = opts.client
  local encoding = opts.encoding or (c and c.encoding) or "utf-16"
  local function finished(applied, message)
    if opts.done then opts.done(applied, message) end
    return applied, message
  end
  local ops = operations(workspace_edit)
  local known = opts.known
  local asked = known ~= nil
  if opts.server_request and c then
    local guards = command_guards[c]
    if guards and #guards > 0 then
      known = guards[#guards]
      asked = true
    elseif not known then
      known = M.open_docs(c)
    end
  end
  if opts.server_request and c and not asked then
    for _, op in ipairs(ops) do
      if not op.kind and type(op.version) ~= "number" then
        local okp, path = pcall(local_path, op.uri)
        if okp then
          local buf = buffer.find_by_path(path)
          local doc = buf and c.docs[buf]
          if doc and doc.open and buf.alive and doc.gen ~= buf.gen then
            local reason = buf.name .. " has changes not sent to the server"
            echo.show("Edit not applied: " .. reason)
            return finished(false, reason)
          end
        end
      end
    end
  end
  local root = c and c.root
  local file_ops = {}
  local ok, err = pcall(function()
    for _, op in ipairs(ops) do
      if op.kind then file_ops[#file_ops + 1] = describe(op, root) end
    end
  end)
  if not ok then return finished(false, err) end
  if #file_ops == 0 then return finished(run_operations(ops, c, encoding, false, known)) end
  if asking then
    local reason = "another question is pending"
    echo.show("Another question is pending; answer it with M-x lsp_answer")
    return finished(false, reason)
  end
  known = known or (c and M.open_docs(c))
  local titles = { "Yes", "No" }
  local name = c and c.name or "language server"
  local text = ("%s wants to %s. Apply?"):format(name, table.concat(file_ops, ", "))
  asking = {
    client = c, name = name, titles = titles,
    reply = function(title)
      if title == "Yes" then
        return finished(run_operations(ops, c, encoding, true, known))
      end
      return finished(false, "refused")
    end,
  }
  M.log("[" .. name .. "] " .. text)
  echo.show(("%s [M-x lsp_answer: %s]"):format(text, table.concat(titles, ", ")))
  return nil
end

---------------------------------------------------------------------------
function M.open_docs(c)
  local set = {}
  for buf, doc in pairs(c.docs) do
    if doc.open and buf.alive then set[buf] = buf.gen end
  end
  return set
end

function M.command_started(c)
  local guard = M.open_docs(c)
  local list = command_guards[c]
  if not list then
    list = {}
    command_guards[c] = list
  end
  list[#list + 1] = guard
  return guard
end

function M.command_ended(c, guard)
  local list = command_guards[c]
  if not list then return end
  for i = #list, 1, -1 do
    if list[i] == guard then table.remove(list, i) end
  end
  if #list == 0 then command_guards[c] = nil end
end

-- Commands and leaving
---------------------------------------------------------------------------

function M.restart(buf)
  missing = {}
  for _, c in ipairs(M.clients(buf)) do restart(c) end
  -- Choose anew, for this and every buffer: programs may have appeared.
  local list = { buf }
  for b in pairs(tracked) do
    if b ~= buf then list[#list + 1] = b end
  end
  for _, b in ipairs(list) do
    local r = tracked[b]
    if r then r.path = false end
    evaluate(b)
  end
end

function M.stop(buf)
  local list = M.clients(buf)
  for _, c in ipairs(list) do
    c.user_stopped = true
    halt(c)
  end
  return #list
end

local function capability_names(c)
  local names = {}
  for name, value in pairs(c.capabilities or {}) do
    if value ~= false and value ~= json.null then names[#names + 1] = name end
  end
  table.sort(names)
  return table.concat(names, " ")
end

local function info(buf)
  evaluate(buf)
  local out = { ("LSP for %s (%s)%s"):format(buf.name, buf.major_mode or "no mode", enabled(buf) and "" or ": off") }
  local list = M.clients(buf)
  for _, c in ipairs(list) do
    out[#out + 1] = ""
    out[#out + 1] = c.name .. (c.server_info and c.server_info.version and (" " .. tostring(c.server_info.version)) or "")
    out[#out + 1] = "  state: " .. c.state .. (c.pid and (" (pid " .. c.pid .. ")") or "")
      .. (c.failed and (": " .. c.failed) or "")
    out[#out + 1] = "  root: " .. c.root
    if c.capabilities then
      out[#out + 1] = ("  encoding: %s, sync: %s"):format(c.encoding,
        c.sync_change == 2 and "incremental" or c.sync_change == 1 and "full" or "none")
      out[#out + 1] = "  capabilities: " .. capability_names(c)
    end
  end
  if buf.major_mode then
    for _, spec in ipairs(servers.for_mode(buf.major_mode)) do
      if missing[spec.name] then out[#out + 1] = "\n" .. spec.name .. " is not used: " .. missing[spec.name] end
    end
  end
  if #list == 0 then out[#out + 1] = "No server." end
  return table.concat(out, "\n") .. "\n"
end

commands.define("lsp_info", function()
  local content = info(buffer.current())
  local out = buffer.get_or_create("*lsp-info*", { special = true, read_only = true })
  buffer.with_writable(out, function()
    edit.replace(out, 0, out:len(), content, { undo = false, force = true })
  end)
  require("window").display_buffer(out)
end, "show the language servers of this buffer: state, root, capabilities")

commands.define("lsp_restart", function()
  M.restart(buffer.current())
  echo.show("Language servers restarted")
end, "restart the language servers of this buffer")

commands.define("lsp_stop", function()
  local n = M.stop(buffer.current())
  echo.show(n == 0 and "No language server here" or "Language servers stopped (M-x lsp_restart)")
end, "stop the language servers of this buffer")

commands.define("lsp_answer", function()
  local question = asking
  if not question then
    echo.show("No language server is asking anything")
    return
  end
  local answer = prompt.read(("%s (%s)"):format(question.name or question.client and question.client.name or "question",
    table.concat(question.titles, ", ")), {
    complete = function(typed)
      for _, title in ipairs(question.titles) do
        if title:sub(1, #typed) == typed then return title end
      end
    end,
  })
  if not answer or asking ~= question then return end
  for _, title in ipairs(question.titles) do
    if title == answer then
      asking = nil
      question.reply(title)
      return
    end
  end
  echo.error("Not one of the answers: " .. answer)
end, "answer the question of a language server")

-- shutdown, then exit; what has not left after limits.exit_ms is killed.
function M.shutdown()
  exiting = true
  for _, c in pairs(clients) do
    timer.cancel(c.retry)
    c:stop()
  end
  local deadline = core.proc.now() + M.limits.exit_ms
  local function running()
    for _, c in pairs(clients) do
      if c.process then return true end
    end
  end
  while running() and core.proc.now() < deadline do
    if core.proc.wait(math.max(0, deadline - core.proc.now())) then proc.pump() end
  end
  for _, c in pairs(clients) do c:kill() end
  clients, tracked = {}, {}
  exiting = false
end

hooks.add("exit", M.shutdown)

return M
