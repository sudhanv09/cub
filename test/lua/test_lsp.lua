-- lsp: the client against test/lua/fake_lsp.py, which keeps its own copy of every
-- document, and against clangd when it is installed.
local H = dofile("test/lua/helpers.lua")
local ffi = require "ffi"
local core = require "core"
local proc = require "proc"
local buffer = require "buffer"
local edit = require "edit"
local undo = require "undo"
local hooks = require "hooks"
local commands = require "commands"
local json = require "json"
local modes = require "modes"
local lsp = require "lsp"
local client = require "lsp.client"

local cwd = os.getenv("PWD")
local FAKE = cwd .. "/test/lua/fake_lsp.py"
local root = os.tmpname()
os.remove(root)
assert(core.file.mkdir(root))

cub.config.lsp = true
cub.config.lsp_sync_delay_ms = 30
cub.config.lsp_linger_ms = 60
lsp.limits.restart_ms = 20

---------------------------------------------------------------------------
-- Helpers
---------------------------------------------------------------------------

local function dispatch(kind)
  local ev = ffi.new("CubEvent")
  ev.kind = kind
  ev.time_ms = core.sys.now()
  H.dispatch(ev)
end

-- Runs cub's events until pred() holds.
local function pump(pred, what, ms)
  local deadline = core.proc.now() + (ms or 5000)
  while true do
    dispatch(core.EV.TIMER)
    local got = pred()
    if got then return got end
    if core.proc.now() > deadline then
      error("timed out waiting for " .. what .. "\n" .. (buffer.get("*lsp-log*") and buffer.get("*lsp-log*"):text() or ""), 2)
    end
    if core.proc.wait(2) then dispatch(core.EV.PROC) end
  end
end

local function idle(ms)
  local deadline = core.proc.now() + ms
  pump(function() return core.proc.now() > deadline end, "time", ms + 1000)
end

local function write_file(path, content)
  local f = assert(io.open(path, "wb"))
  f:write(content)
  f:close()
end

local function read_file(path)
  local f = io.open(path, "rb")
  if not f then return nil end
  local s = f:read("*a")
  f:close()
  return s
end

local n = 0
-- A fresh project directory.
local function project(name)
  n = n + 1
  local dir = root .. "/" .. (name or ("p" .. n))
  assert(core.file.mkdir(dir))
  write_file(dir .. "/.root", "")
  return dir
end

local function fake(name, args, extra)
  local spec = { name = name, cmd = { "python3", FAKE, "--name", name }, root_markers = { ".root" } }
  for _, a in ipairs(args or {}) do spec.cmd[#spec.cmd + 1] = a end
  for k, v in pairs(extra or {}) do spec[k] = v end
  return spec
end

local function use(...) cub.config.lsp_servers = { ["text-mode"] = { ... } } end

local function open(path)
  commands.run(function() require("cmd.files").visit(path) end)
  return buffer.current()
end

local function ready(buf, count)
  return pump(function()
    local list = lsp.clients(buf)
    if #list < (count or 1) then return nil end
    for _, c in ipairs(list) do
      if c.state ~= "ready" or not c.docs[buf].open then return nil end
    end
    return list[1]
  end, "the server of " .. buf.name)
end

local function ask(c, method, params)
  local done, result, err
  assert(c:request(method, params, function(e, r) done, err, result = true, e, r end))
  pump(function() return done end, method)
  return result, err
end

local function server_doc(c, buf) return ask(c, "fake/text", { uri = c.docs[buf].uri }) end

local function methods(trace)
  local out = {}
  for line in (read_file(trace) or ""):gmatch("[^\n]+") do out[#out + 1] = line end
  return out
end

local function count_of(list, what)
  local k = 0
  for _, line in ipairs(list) do
    if line == what or (what == "start" and line:match("^start ")) then k = k + 1 end
  end
  return k
end

local function position(c, buf, pos)
  return function(cl) return lsp.position_params(cl, buf, pos) end
end

local function alive(pid) return core.file.stat("/proc/" .. pid) ~= nil
  and not (read_file("/proc/" .. pid .. "/stat") or ""):match("%) Z") end

local function close_all()
  for _, b in ipairs(buffer.list()) do
    if b.path then
      require("undo").mark_saved(b)
      buffer.kill(b)
    end
  end
  pump(function() return proc.wait(nil, 0) end, "servers to end")
end

local tests = {}
local function test(name, fn) tests[#tests + 1] = { name, fn } end

---------------------------------------------------------------------------
-- Framing and URIs
---------------------------------------------------------------------------

test("messages arrive whole however the stream is cut", function()
  local function frame(body) return ("Content-Length: %d\r\nContent-Type: x\r\n\r\n%s"):format(#body, body) end
  local bodies = { "{}", ("x"):rep(10000), "[1,2]" }
  local stream = frame(bodies[1]) .. frame(bodies[2]) .. frame(bodies[3])
  for _, size in ipairs { 1, 2, 7, 21, 4095, 4096, #stream } do
    local got = {}
    local read = client.reader(function(b) got[#got + 1] = b return true end, function(w) error(w) end)
    for i = 1, #stream, size do read(stream:sub(i, i + size - 1)) end
    H.eq(#got, 3, "size " .. size)
    for i = 1, 3 do H.eq(got[i], bodies[i], "size " .. size) end
  end
  for _, bad in ipairs { "hello world\n", "Content-Type: x\r\n\r\n{}", ("x"):rep(5000), "Content-Length: nan\r\n\r\n" } do
    local failed
    client.reader(function() error("delivered") end, function(w) failed = w end)(bad)
    H.ok(failed, "not refused: " .. bad:sub(1, 30))
  end
end)

test("paths and URIs round-trip", function()
  local path = "/tmp/a b/é€#?%.txt"
  local uri = lsp.uri(path)
  H.eq(uri, "file:///tmp/a%20b/%C3%A9%E2%82%AC%23%3F%25.txt")
  H.eq(lsp.path(uri), path)
  H.eq(lsp.path("file://localhost/x%2Fy"), "/x/y")
  H.eq(lsp.path("https://x/y"), nil)
  H.eq(lsp.path("file://elsewhere/y"), nil)
end)

---------------------------------------------------------------------------
-- Lifecycle
---------------------------------------------------------------------------

test("handshake in order, requests wait for it", function()
  local dir = project("pro ject é#")
  local trace = dir .. "/trace"
  use(fake("fake", { "--trace", trace, "--init-delay", "200" }, { settings = { a = { b = 7 } } }))
  write_file(dir .. "/a.txt", "one\ntwo\n")
  local buf = open(dir .. "/a.txt")
  local got
  H.ok(lsp.request(buf, "textDocument/hover", position(nil, buf, 5), function(r) got = r end))
  H.eq(lsp.clients(buf)[1].state, "starting")
  pump(function() return got end, "hover")
  H.eq(got.contents, "fake 1:1")
  local seen = methods(trace)
  table.remove(seen, 1)
  H.eq(table.concat(seen, " "),
    "initialize initialized workspace/didChangeConfiguration textDocument/didOpen textDocument/hover")
  local c = lsp.clients(buf)[1]
  H.eq(c.root, dir)
  local log = ask(c, "fake/log", {})
  local init = log[1].params
  H.eq(lsp.path(init.rootUri), dir)
  H.ok(init.processId > 1)
  H.eq(init.capabilities.general.positionEncodings[1], "utf-8")
  H.eq(c.encoding, "utf-16")
  local opened
  for _, m in ipairs(log) do if m.method == "textDocument/didOpen" then opened = m.params end end
  H.eq(opened.languageId, "text")
  H.eq(lsp.path(opened.uri), buf.path)
  H.eq(lsp.buffer_of(opened.uri), buf)
  close_all()
  seen = methods(trace)
  H.eq(table.concat(seen, " ", #seen - 1), "shutdown exit", "ended some time after the last buffer")
  H.ok(count_of(seen, "textDocument/didClose") == 1)
end)

---------------------------------------------------------------------------
-- Synchronization
---------------------------------------------------------------------------

local PIECES = { "a", "b c", "\n", "\n\n", "é", "€", "𝄞", "\r\n", "\xff", "\xc3", "  x = 1\n", "" }

local function fuzz(encoding, sync, seed)
  math.randomseed(seed)
  local dir = project()
  use(fake("fake", { "--encoding", encoding, "--sync", tostring(sync) }))
  write_file(dir .. "/f.txt", "héllo 𝄞 world\nsecond line\nbad \xff byte\n\n€€€\n")
  local buf = open(dir .. "/f.txt")
  local c = ready(buf)
  H.eq(c.encoding, encoding)
  local function compare(where)
    local doc = server_doc(c, buf)
    H.eq(#doc.errors, 0, where .. ": " .. tostring(doc.errors[1]))
    local want = json.valid_utf8(buf:text(), encoding == "utf-8" and "?" or nil)
    H.eq(doc.text, want, where)
  end
  compare("opened")
  local function random_edit()
    local len = buf:len()
    local r = math.random()
    local at = len == 0 and 0 or math.random(0, len)
    -- Mostly between characters, sometimes inside one.
    if math.random() < 0.97 and at < len then at = buf:cluster_start(at) end
    if r < 0.55 or len == 0 then
      local s = {}
      for i = 1, math.random(1, 4) do s[i] = PIECES[math.random(#PIECES)] end
      edit.insert(buf, at, table.concat(s))
    elseif r < 0.85 or len > 3000 then
      local finish = math.min(len, at + math.random(1, len > 3000 and 500 or 12))
      if finish < len then finish = math.max(at, buf:cluster_start(finish)) end
      edit.delete(buf, at, finish)
    else
      undo.boundary(buf)
      undo.undo(buf)
    end
  end
  for i = 1, 3000 do
    random_edit()
    if math.random() < 0.05 then undo.boundary(buf) end
    if math.random() < 0.08 then lsp.flush(buf) end
    if i % 250 == 0 then compare(encoding .. " sync " .. sync .. " edit " .. i) end
  end
  for _ = 1, 1500 do edit.insert(buf, buf:len(), "z") end
  compare("more edits than a watch keeps")
  while undo.undo(buf) do end
  compare("all undone")
  close_all()
end

test("incremental sync, utf-16", function() fuzz("utf-16", 2, 11) end)
test("incremental sync, utf-8", function() fuzz("utf-8", 2, 12) end)
test("full sync, utf-16", function() fuzz("utf-16", 1, 13) end)
test("full sync, utf-8", function() fuzz("utf-8", 1, 14) end)

test("changes go out after a pause, on save and under a new name", function()
  local dir = project()
  local trace = dir .. "/trace"
  use(fake("fake", { "--trace", trace }))
  write_file(dir .. "/s.txt", "x\n")
  local buf = open(dir .. "/s.txt")
  local c = ready(buf)
  H.type("abc")
  H.eq(count_of(methods(trace), "textDocument/didChange"), 0, "not while typing")
  pump(function() return count_of(methods(trace), "textDocument/didChange") > 0 end, "didChange")
  H.eq(server_doc(c, buf).text, "abcx\n")
  H.type("d")
  assert(buf:save())
  local seen = methods(trace)
  pump(function()
    seen = methods(trace)
    return seen[#seen] == "textDocument/didSave"
  end, "didSave")
  H.eq(seen[#seen - 1], "textDocument/didChange")
  local first = c.docs[buf].uri
  assert(buf:save(dir .. "/t.txt"))
  local log = ask(c, "fake/log", {})
  local closed, saved
  for _, m in ipairs(log) do
    if m.method == "textDocument/didClose" then closed = m.params.uri end
    if m.method == "textDocument/didSave" then saved = m.params end
  end
  H.eq(closed, first)
  H.eq(lsp.path(saved.textDocument.uri), dir .. "/t.txt")
  H.eq(saved.text, "abcdx\n")
  H.eq(server_doc(c, buf).text, "abcdx\n")
  close_all()
end)

test("a symlinked file keeps the path it was opened by", function()
  local dir = project()
  write_file(dir .. "/real.txt", "r\n")
  assert(core.file.symlink(dir .. "/real.txt", dir .. "/link.txt"))
  use(fake("fake"))
  local buf = open(dir .. "/link.txt")
  local c = ready(buf)
  H.eq(lsp.path(c.docs[buf].uri), dir .. "/link.txt")
  H.eq(lsp.buffer_of(lsp.uri(dir .. "/real.txt")), buf)
  close_all()
end)

---------------------------------------------------------------------------
-- Several servers, several buffers
---------------------------------------------------------------------------

test("two servers on one buffer", function()
  local dir = project()
  use(fake("one"), fake("two", { "--encoding", "utf-8", "--no-hover" }))
  write_file(dir .. "/m.txt", "é x\n")
  local buf = open(dir .. "/m.txt")
  ready(buf, 2)
  local answers = {}
  lsp.request(buf, "textDocument/definition", position(nil, buf, 3), function(r, c, pending)
    answers[c.name] = { r[1].range.start.character, pending }
    answers.n = (answers.n or 0) + 1
  end)
  pump(function() return answers.n == 2 end, "both definitions")
  H.eq(answers.one[1], 2, "utf-16 units")
  H.eq(answers.two[1], 3, "utf-8 bytes")
  H.eq(math.min(answers.one[2], answers.two[2]), 0)
  H.eq(math.max(answers.one[2], answers.two[2]), 1)
  local hovers, last = {}, nil
  lsp.request(buf, "textDocument/hover", position(nil, buf, 0), function(r, c, pending)
    hovers[#hovers + 1] = c.name
    last = pending
  end)
  pump(function() return last == 0 end, "hover")
  H.eq(table.concat(hovers, " "), "one", "only the server with the capability")
  local nothing, why = lsp.request(buf, "textDocument/rename", position(nil, buf, 0), function() error("called") end)
  H.eq(nothing, nil)
  H.ok(why:match("no language server"))
  -- features restrict what a server is asked
  close_all()
  use(fake("one"), fake("two", nil, { features = { "diagnostics" } }))
  buf = open(dir .. "/m.txt")
  ready(buf, 2)
  local count = 0
  lsp.request(buf, "textDocument/definition", position(nil, buf, 0), function() count = count + 1 end)
  pump(function() return count > 0 end, "the definition")
  idle(50)
  H.eq(count, 1)
  close_all()
end)

test("one server for the buffers of a project", function()
  local a, b = project(), project()
  local trace = root .. "/shared-trace"
  use(fake("fake", { "--trace", trace }))
  write_file(a .. "/1.txt", "1\n")
  write_file(a .. "/2.txt", "2\n")
  write_file(b .. "/3.txt", "3\n")
  local one = open(a .. "/1.txt")
  local c = ready(one)
  local two = open(a .. "/2.txt")
  H.eq(ready(two), c)
  H.eq(count_of(methods(trace), "start"), 1)
  local three = open(b .. "/3.txt")
  H.ok(ready(three) ~= c)
  H.eq(count_of(methods(trace), "start"), 2)
  buffer.kill(one)
  idle(150)
  H.eq(c.state, "ready", "still has a buffer")
  H.eq(server_doc(c, two).open, true)
  buffer.kill(two)
  local pid = c.pid
  pump(function() return not c.process end, "linger")
  H.ok(not alive(pid))
  close_all()
end)

---------------------------------------------------------------------------
-- Crashes and bad servers
---------------------------------------------------------------------------

test("a crashed server is started again and given the buffers", function()
  local dir = project()
  local trace = dir .. "/trace"
  use(fake("fake", { "--trace", trace }))
  write_file(dir .. "/c.txt", "kept\n")
  local buf = open(dir .. "/c.txt")
  local c = ready(buf)
  H.type("é")
  local failed
  c:request("fake/never", {}, function(err) failed = err end)
  local function crash()
    local pid = c.pid
    c:notify("fake/crash")
    return pid
  end
  local pid = crash()
  pump(function() return c.state == "ready" and c.pid ~= pid end, "restart")
  H.eq(failed.code, "exit", "pending requests are answered")
  H.eq(server_doc(c, buf).text, "ékept\n")
  H.ok(buffer.get("*lsp-log*"):text():match("fake: crashing as asked"), "stderr is logged")
  for i = 2, 5 do
    local last = crash()
    pump(function() return c.state == "failed" or c.state == "ready" and c.pid ~= last end, "crash " .. i)
  end
  H.eq(c.state, "failed")
  H.eq(count_of(methods(trace), "start"), 5)
  H.ok(H.echo():match("keeps crashing"), H.echo())
  idle(100)
  H.eq(count_of(methods(trace), "start"), 5, "given up")
  commands.run("lsp_restart")
  ready(buf)
  H.eq(server_doc(c, buf).text, "ékept\n")

  commands.run("lsp_info")
  local out = buffer.get("*lsp-info*"):text()
  H.ok(out:match("state: ready") and out:find("root: " .. dir, 1, true) and out:match("hoverProvider"), out)

  commands.run("lsp_stop")
  pump(function() return not c.process end, "stop")
  H.eq(c.state, "stopped")
  idle(150)
  H.eq(count_of(methods(trace), "start"), 6, "stays stopped")
  commands.run("lsp_restart")
  ready(buf)
  close_all()
end)

test("a server that stops reading its input is stopped and restarted", function()
  local dir = project()
  local mark = dir .. "/stalled"
  use(fake("fake", { "--stall-file", mark }))
  write_file(dir .. "/a.txt", "a\n")
  local buf = open(dir .. "/a.txt")
  local c = ready(buf)
  local pid = c.pid
  pump(function() return read_file(mark) ~= nil end, "the server to stall")
  local pad = string.rep("x", 200000)
  local n = 0
  while n < 100 and not H.echo():match("reading its input") do
    c:notify("fake/pad", { s = pad })
    n = n + 1
  end
  H.ok(n < 100, "the queue was bounded")
  H.ok(H.echo():match("reading its input"), H.echo())
  H.ok(buffer.get("*lsp-log*"):text():match("stopped reading its input"))
  pump(function() return c.state == "ready" and c.pid ~= pid end, "restart", 5000)
  H.eq(server_doc(c, buf).text, "a\n")
  close_all()
end)

test("a malformed message ends the server with a message", function()
  local dir = project()
  local trace = dir .. "/trace"
  use(fake("fake", { "--trace", trace }))
  write_file(dir .. "/g.txt", "g\n")
  local buf = open(dir .. "/g.txt")
  local c = ready(buf)
  c:notify("fake/garbage")
  pump(function() return c.state == "failed" end, "failure")
  H.ok(H.echo():match("malformed message"), H.echo())
  idle(100)
  H.eq(count_of(methods(trace), "start"), 1)
  close_all()
end)

test("a missing program is left out and said once", function()
  local dir = project()
  use({ name = "nowhere", cmd = { "cub-no-such-server" } }, fake("fake"))
  write_file(dir .. "/1.txt", "")
  write_file(dir .. "/2.txt", "")
  local one = open(dir .. "/1.txt")
  ready(one)
  ready(open(dir .. "/2.txt"))
  H.eq(#lsp.clients(one), 1)
  local _, times = buffer.get("*lsp-log*"):text():gsub("%[nowhere%] not used", "")
  H.eq(times, 1)
  close_all()
end)

---------------------------------------------------------------------------
-- Slow, cancelled and stale
---------------------------------------------------------------------------

test("a slow server never holds up typing; stale and cancelled answers are dropped", function()
  local dir = project()
  use(fake("fake", { "--hover-delay", "300" }))
  write_file(dir .. "/h.txt", "hello\n")
  local buf = open(dir .. "/h.txt")
  local c = ready(buf)
  local function hover(opts)
    local got = {}
    got.handle = assert(lsp.request(buf, "textDocument/hover", position(nil, buf, 0), function(r, _, _, err)
      got.result, got.err, got.done = r, err, true
    end, opts))
    return got
  end
  local kept, edited, moved = hover(), hover { stale = "edit" }, hover { stale = "point" }
  local edit_only = hover { stale = "edit" }
  local started = core.proc.now()
  H.keys("right")
  H.ok(core.proc.now() - started < 100)
  pump(function() return kept.done and edited.done and edit_only.done end, "the answers")
  idle(50)
  H.ok(not moved.done, "point moved")

  edited, kept = hover { stale = "edit" }, hover()
  started = core.proc.now()
  H.type("typing while the server thinks")
  H.ok(core.proc.now() - started < 200)
  pump(function() return kept.done end, "the answer")
  H.ok(not edited.done)

  local cancelled = hover()
  cancelled.handle:cancel()
  local slow = hover { timeout = 50 }
  local after = hover()
  pump(function() return after.done end, "the answer")
  H.ok(not cancelled.done)
  H.eq(slow.err.code, "timeout")
  local cancels = 0
  for _, m in ipairs(ask(c, "fake/log", {})) do
    if m.method == "$/cancelRequest" then cancels = cancels + 1 end
  end
  H.eq(cancels, 2)

  local log = buffer.get("*lsp-log*")
  local before = log:len()
  local _, err = ask(c, "fake/error", { code = -32801, message = "modified meanwhile" })
  H.eq(err.code, -32801)
  H.eq(log:len(), before, "ContentModified is silent")
  ask(c, "fake/error", { code = -32000, message = "broke" })
  H.ok(log:text():match("fake/error: broke"))
  close_all()
end)

test("split and joined messages, a large body", function()
  local dir = project()
  use(fake("fake"))
  write_file(dir .. "/p.txt", "")
  local c = ready(open(dir .. "/p.txt"))
  local got = ask(c, "fake/pieces", { count = 50, size = 7, pause = 1 })
  H.eq(got.blob, ("é€𝄞"):rep(50))
  H.ok(buffer.get("*lsp-log*"):text():match("joined"))
  local started = core.proc.now()
  got = ask(c, "fake/pieces", { count = 400000, size = 65536 })
  H.eq(#got.blob, 400000 * 9)
  H.ok(core.proc.now() - started < 3000, "a 4 MB body")
  close_all()
end)

---------------------------------------------------------------------------
-- What the server asks
---------------------------------------------------------------------------

test("requests and notifications of the server", function()
  local dir = project()
  use(fake("fake", nil, { settings = { python = { analysis = { x = true } } } }))
  write_file(dir .. "/r.txt", "old\n")
  local buf = open(dir .. "/r.txt")
  local c = ready(buf)
  local notes = {}
  local hook = hooks.add("lsp_notification", function(_, method, params) notes[#notes + 1] = { method, params } end)
  local uri = c.docs[buf].uri
  local function request(id, method, params) return { id = id, method = method, params = params } end
  ask(c, "fake/send", { messages = {
    request(1, "workspace/configuration", { items = { { section = "python.analysis" }, { section = "no.such" }, {} } }),
    request("two", "client/registerCapability", { registrations = json.array {} }),
    request(3, "workspace/workspaceFolders"),
    request(4, "custom/unknown", {}),
    request(5, "window/workDoneProgress/create", { token = "t" }),
    request(6, "workspace/applyEdit", { edit = { changes = { [uri] = {
      { range = { start = { line = 0, character = 0 }, ["end"] = { line = 0, character = 3 } }, newText = "new" },
    } } } }),
    { method = "$/progress", params = { token = "t", value = { kind = "begin", title = "Indexing", percentage = 40 } } },
    { method = "textDocument/publishDiagnostics", params = { uri = uri, diagnostics = json.array {} } },
    { method = "window/showMessage", params = { type = 3, message = "hello there" } },
  } })
  local answers = {}
  pump(function()
    answers = {}
    for _, r in ipairs(ask(c, "fake/responses", {})) do answers[r.id] = r end
    return answers[6]
  end, "answers")
  H.eq(answers[1].result[1].x, true)
  H.eq(answers[1].result[2], json.null)
  H.eq(answers[1].result[3].python.analysis.x, true)
  H.eq(answers.two.result, json.null)
  H.eq(lsp.path(answers[3].result[1].uri), dir)
  H.eq(answers[4].error.code, -32601)
  H.eq(answers[6].result.applied, true)
  H.eq(buf:text(), "new\n")
  H.eq(server_doc(c, buf).text, "new\n")
  H.eq(notes[1][1], "textDocument/publishDiagnostics")
  H.eq(H.echo(), "fake: hello there")
  local function right()
    dispatch(core.EV.TIMER)
    return select(2, H.mode_line())
  end
  H.ok(right():find("fake: Indexing 40%", 1, true), right())
  ask(c, "fake/send", { messages = { { method = "$/progress", params = { token = "t", value = { kind = "end" } } } } })
  H.ok(not right():find("Indexing", 1, true))

  -- a question of the server waits for M-x lsp_answer
  ask(c, "fake/send", { messages = { request(7, "window/showMessageRequest",
    { type = 3, message = "Reload?", actions = { { title = "Yes" }, { title = "No" } } }) } })
  H.ok(H.echo():match("lsp_answer: Yes, No"), H.echo())
  commands.run("lsp_answer")
  H.type("No")
  H.keys("enter")
  local chosen = pump(function()
    for _, r in ipairs(ask(c, "fake/responses", {})) do
      if r.id == 7 then return r.result end
    end
  end, "the answer")
  H.eq(chosen.title, "No")
  hooks.remove("lsp_notification", hook)
  close_all()
end)

---------------------------------------------------------------------------
-- Edits
---------------------------------------------------------------------------

local function te(l1, c1, l2, c2, new)
  return { range = { start = { line = l1, character = c1 }, ["end"] = { line = l2, character = c2 } }, newText = new }
end

test("text edits: one place, original positions, one undo step", function()
  local buf = buffer.new("*edits*")
  edit.insert(buf, 0, "𝄞 one two\nthree\n")
  undo.mark_saved(buf)
  assert(lsp.apply_text_edits(buf, {
    te(0, 3, 0, 6, "1"),
    te(0, 3, 0, 3, "a"),
    te(0, 3, 0, 3, "b"),
    te(1, 0, 1, 5, "3"),
    te(0, 0, 0, 0, "> "),
    te(9, 0, 9, 0, "end\n"),
  }))
  H.eq(buf:text(), "> 𝄞 ab1 two\n3\nend\n")
  undo.undo(buf)
  H.eq(buf:text(), "𝄞 one two\nthree\n", "one step")
  local ok, why = lsp.apply_text_edits(buf, { te(0, 0, 0, 4, "x"), te(0, 2, 0, 6, "y") })
  H.eq(ok, nil)
  H.ok(why:match("overlap"))
  assert(lsp.apply_text_edits(buf, { te(0, 5, 0, 8, "!") }, "utf-8"))
  H.eq(buf:text(), "𝄞 ! two\nthree\n")
  buffer.kill(buf)
end)

test("server edits keep invalid UTF-8 bytes and refuse changing them", function()
  local buf = buffer.new("*edits*")
  edit.insert(buf, 0, "x  =  1  # caf\xe9 au lait\n")
  undo.mark_saved(buf)
  local done, message = lsp.apply_text_edits(buf, {
    te(0, 0, 1, 0, "x = 1  # caf? au lait\n"),
  }, "utf-8")
  H.eq(done, true, message)
  H.eq(buf:text(), "x = 1  # caf\xe9 au lait\n")
  local ok, why = lsp.apply_text_edits(buf, { te(0, 0, 0, 15, "y") }, "utf-8")
  H.eq(ok, nil)
  H.ok(why:match("invalid UTF%-8"), why)
  H.eq(buf:text(), "x = 1  # caf\xe9 au lait\n", "nothing applied")
  buffer.kill(buf)

  local two = buffer.new("*edits2*")
  edit.insert(two, 0, "x  =  1  # caf\xe9 au lait\n")
  done, message = lsp.apply_text_edits(two, {
    te(0, 0, 1, 0, "x = 1  # caf\xef\xbf\xbd au lait\n"),
  }, "utf-16")
  H.eq(done, true, message)
  H.eq(two:text(), "x = 1  # caf\xe9 au lait\n")
  buffer.kill(two)

  local lines = buffer.new("*edits3*")
  edit.insert(lines, 0, "one   \ncaf\xe9   \n")
  done, message = lsp.apply_text_edits(lines, {
    te(0, 0, 3, 0, "one\ncaf?\n"),
  }, "utf-8")
  H.eq(done, true, message)
  H.eq(lines:text(), "one\ncaf\xe9\n")
  buffer.kill(lines)
end)

test("server edits are refused for a buffer with a lone \\r", function()
  local buf = buffer.new("*cr*")
  edit.insert(buf, 0, "x = 1  # a\rb = 2\nc  =  3\n")
  undo.mark_saved(buf)
  local ok, why = lsp.apply_text_edits(buf, {
    te(0, 0, 5, 0, "x = 1  # a\rb = 2\nc = 3\n"),
  }, "utf-8")
  H.eq(ok, nil)
  H.ok(why:match("lone"), why)
  H.eq(buf:text(), "x = 1  # a\rb = 2\nc  =  3\n", "nothing applied")
  buffer.kill(buf)
end)

test("workspace edits: unopened files, versions, file operations asked first", function()
  local dir = project()
  use(fake("fake"))
  write_file(dir .. "/w.txt", "alpha\n")
  write_file(dir .. "/other.txt", "beta\n")
  write_file(dir .. "/gone.txt", "g\n")
  local buf = open(dir .. "/w.txt")
  local c = ready(buf)
  local function u(name) return lsp.uri(dir .. "/" .. name) end
  local function doc_edit(name, version, ...)
    return { textDocument = { uri = u(name), version = version }, edits = { ... } }
  end
  H.type("x")
  local applied, why = lsp.apply_workspace_edit({ documentChanges = {
    doc_edit("other.txt", json.null, te(0, 0, 0, 0, "new ")),
    doc_edit("w.txt", 1, te(0, 0, 0, 1, "")),
  } }, { client = c })
  H.eq(applied, false)
  H.ok(why:match("changed since"), why)
  H.eq(buf:text(), "xalpha\n")
  H.eq(lsp.buffer_of(u("other.txt")), nil, "unopened buffer closed on abort")
  H.eq(read_file(dir .. "/other.txt"), "beta\n", "nothing applied")

  H.eq(lsp.apply_workspace_edit({ documentChanges = {
    doc_edit("w.txt", c:version(buf), te(0, 0, 0, 1, "")),
    doc_edit("other.txt", json.null, te(0, 0, 0, 4, "gamma")),
    doc_edit("w.txt", c:version(buf), te(0, 0, 0, 0, "1 ")),
  } }, { client = c }), true)
  H.eq(buf:text(), "1 alpha\n")
  local other = lsp.buffer_of(u("other.txt"))
  H.eq(other:text(), "gamma\n")
  H.eq(buffer.current(), buf, "not shown")
  H.ok(other:is_dirty())
  H.eq(read_file(dir .. "/other.txt"), "beta\n", "left unsaved")
  undo.undo(buf)
  H.eq(buf:text(), "xalpha\n", "one step for both edits of a buffer")

  local change = { documentChanges = {
    { kind = "create", uri = u("sub/made.txt") },
    doc_edit("sub/made.txt", json.null, te(0, 0, 0, 0, "made\n")),
    { kind = "rename", oldUri = u("w.txt"), newUri = u("renamed.txt") },
    { kind = "delete", uri = u("gone.txt") },
  } }
  local result
  local function done(ok) result = ok end
  H.eq(lsp.apply_workspace_edit(change, { client = c, done = done }), nil)
  H.ok(H.echo():match("lsp_answer: Yes, No"), H.echo())
  commands.run("lsp_answer")
  H.type("No")
  H.keys("enter")
  H.eq(result, false)
  H.ok(read_file(dir .. "/gone.txt"))
  H.eq(read_file(dir .. "/sub/made.txt"), nil)
  lsp.apply_workspace_edit(change, { client = c, done = done })
  commands.run("lsp_answer")
  H.type("Yes")
  H.keys("enter")
  H.eq(result, true)
  H.eq(read_file(dir .. "/gone.txt"), nil)
  H.eq(read_file(dir .. "/w.txt"), nil)
  H.eq(read_file(dir .. "/renamed.txt"), "alpha\n")
  H.eq(buf.path, dir .. "/renamed.txt")
  H.eq(lsp.buffer_of(u("sub/made.txt")):text(), "made\n")
  H.eq(lsp.path(c.docs[buf].uri), dir .. "/renamed.txt")
  H.eq(server_doc(c, buf).text, "xalpha\n")
  close_all()
end)

test("file operation questions name recursive, overwrite and outside paths", function()
  local dir = project()
  use(fake("fake"))
  write_file(dir .. "/w.txt", "w\n")
  write_file(dir .. "/old.txt", "old\n")
  write_file(dir .. "/over.txt", "over\n")
  assert(core.file.mkdir(dir .. "/tree"))
  write_file(dir .. "/tree/a.txt", "a\n")
  local outside = root .. "/outside.txt"
  write_file(outside, "x\n")
  local buf = open(dir .. "/w.txt")
  local c = ready(buf)
  local result
  local change = { documentChanges = {
    { kind = "delete", uri = lsp.uri(dir .. "/tree"), options = { recursive = true } },
    { kind = "rename", oldUri = lsp.uri(dir .. "/old.txt"), newUri = lsp.uri(dir .. "/over.txt"),
      options = { overwrite = true } },
    { kind = "delete", uri = lsp.uri(outside) },
  } }
  H.eq(lsp.apply_workspace_edit(change, { client = c, done = function(ok) result = ok end }), nil)
  local q = H.echo()
  H.ok(q:match("lsp_answer: Yes, No"), q)
  H.ok(q:match("recursiv"), q)
  H.ok(q:match("overwrite"), q)
  H.ok(q:find(outside, 1, true) and q:match("outside the project"), q)
  H.type("y")
  H.eq(result, nil, "a typed y does not answer")
  commands.run("lsp_answer")
  H.type("No")
  H.keys("enter")
  H.eq(result, false)
  H.ok(read_file(dir .. "/tree/a.txt"))
  H.eq(read_file(dir .. "/old.txt"), "old\n")
  H.eq(read_file(outside), "x\n")
  close_all()
end)

test("a server edit refuses a target changed since the request snapshot", function()
  local dir = project()
  use(fake("fake"))
  write_file(dir .. "/a.txt", "old\n")
  write_file(dir .. "/b.txt", "old b\n")
  local a = open(dir .. "/a.txt")
  local c = ready(a)
  local b = open(dir .. "/b.txt")
  H.eq(ready(b), c)
  local known = lsp.open_docs(c)
  edit.insert(b, 0, "typed ")
  local applied, why = lsp.apply_workspace_edit({ changes = {
    [lsp.uri(dir .. "/a.txt")] = { te(0, 0, 0, 3, "new") },
    [lsp.uri(dir .. "/b.txt")] = { te(0, 0, 0, 3, "new") },
  } }, { client = c, known = known })
  H.eq(applied, false)
  H.ok(why:match("b%.txt"), why)
  H.eq(a:text(), "old\n")
  H.eq(b:text(), "typed old b\n")
  close_all()
end)

test("a command's successive workspace edits update its snapshot", function()
  local dir = project()
  use(fake("fake"))
  write_file(dir .. "/a.txt", "one\n")
  local buf = open(dir .. "/a.txt")
  local c = ready(buf)
  local uri = lsp.uri(dir .. "/a.txt")
  local guard = lsp.command_started(c)
  local function apply(new)
    return lsp.apply_workspace_edit({ changes = { [uri] = { te(0, 0, 0, 0, new) } } },
      { client = c, server_request = true })
  end
  H.eq(apply("1"), true)
  H.eq(apply("2"), true)
  H.eq(buf:text(), "21one\n")
  edit.insert(buf, 0, "u")
  local applied, why = apply("3")
  H.eq(applied, false)
  H.ok(why:match("a%.txt"), why)
  H.eq(buf:text(), "u21one\n")
  lsp.command_ended(c, guard)
  close_all()
end)

test("a file operation question checks the snapshot taken when it arrived", function()
  local dir = project()
  use(fake("fake"))
  write_file(dir .. "/w.txt", "w\n")
  write_file(dir .. "/gone.txt", "g\n")
  local buf = open(dir .. "/w.txt")
  local c = ready(buf)
  local result
  local change = { documentChanges = {
    { textDocument = { uri = lsp.uri(dir .. "/w.txt"), version = json.null }, edits = { te(0, 0, 0, 1, "W") } },
    { kind = "delete", uri = lsp.uri(dir .. "/gone.txt") },
  } }
  H.eq(lsp.apply_workspace_edit(change, { client = c, done = function(ok) result = ok end }), nil)
  edit.insert(buf, 0, "typed ")
  commands.run("lsp_answer")
  H.type("Yes")
  H.keys("enter")
  H.eq(result, false)
  H.ok(H.echo():match("w%.txt"), H.echo())
  H.eq(buf:text(), "typed w\n")
  H.ok(read_file(dir .. "/gone.txt"))
  close_all()
end)

test("an unasked server edit refuses a target with unsent changes", function()
  local dir = project()
  use(fake("fake"))
  write_file(dir .. "/a.txt", "a\n")
  local buf = open(dir .. "/a.txt")
  local c = ready(buf)
  edit.insert(buf, 0, "x")
  local applied, why = lsp.apply_workspace_edit({ changes = {
    [lsp.uri(dir .. "/a.txt")] = { te(0, 0, 0, 0, "Y") },
  } }, { client = c, server_request = true })
  H.eq(applied, false)
  H.ok(why:match("a%.txt") and why:match("not sent"), why)
  H.eq(buf:text(), "xa\n")
  close_all()
end)

test("a question dies with its client and another can be asked", function()
  local dir = project()
  use(fake("fake"))
  write_file(dir .. "/w.txt", "w\n")
  write_file(dir .. "/gone.txt", "g\n")
  local buf = open(dir .. "/w.txt")
  local c = ready(buf)
  local change = { documentChanges = { { kind = "delete", uri = lsp.uri(dir .. "/gone.txt") } } }
  local r1, r2, r3
  H.eq(lsp.apply_workspace_edit(change, { client = c, done = function(ok) r1 = ok end }), nil)
  lsp.apply_workspace_edit(change, { client = c, done = function(ok) r3 = ok end })
  H.eq(r3, false)
  H.ok(H.echo():match("lsp_answer"), H.echo())
  local pid = c.pid
  c:notify("fake/crash")
  pump(function() return c.state == "ready" and c.pid ~= pid end, "restart")
  H.eq(lsp.apply_workspace_edit(change, { client = c, done = function(ok) r2 = ok end }), nil)
  H.ok(H.echo():match("lsp_answer: Yes, No"), H.echo())
  commands.run("lsp_answer")
  H.type("No")
  H.keys("enter")
  H.eq(r2, false)
  close_all()
end)

test("a server edit refuses a target modified or changed on disk without an open document", function()
  local dir = project()
  use(fake("fake"))
  local vars = require "vars"
  write_file(dir .. "/dirty.txt", "one\n")
  write_file(dir .. "/disk.txt", "two\n")
  local dirty = open(dir .. "/dirty.txt")
  local c = ready(dirty)
  local disk = open(dir .. "/disk.txt")
  H.eq(ready(disk), c)
  assert(vars.set_local(dirty, "lsp", false))
  assert(vars.set_local(disk, "lsp", false))
  H.keys("left")
  pump(function() return #lsp.clients(dirty) == 0 and #lsp.clients(disk) == 0 end, "lsp off")
  edit.insert(dirty, 0, "x")
  write_file(dir .. "/disk.txt", "changed size\n")
  local function edit_at(path, new)
    return lsp.apply_workspace_edit({ changes = { [lsp.uri(path)] = { te(0, 0, 0, 0, new) } } }, { client = c })
  end
  local applied, why = edit_at(dir .. "/dirty.txt", "X")
  H.eq(applied, false)
  H.ok(why:match("dirty%.txt"), why)
  H.eq(dirty:text(), "xone\n", "the modified buffer is untouched")
  applied, why = edit_at(dir .. "/disk.txt", "Y")
  H.eq(applied, false)
  H.ok(why:match("disk%.txt"), why)
  H.eq(disk:text(), "two\n", "the stale buffer is untouched")
  close_all()
end)

test("a server edit refuses a modified target the client does not hold", function()
  local dir = project()
  use(fake("fake"))
  write_file(dir .. "/t.txt", "one\n")
  local buf = open(dir .. "/t.txt")
  local c = ready(buf)
  c:detach(buf)
  edit.insert(buf, 0, "x")
  local applied, why = lsp.apply_workspace_edit({ changes = {
    [lsp.uri(dir .. "/t.txt")] = { te(0, 0, 0, 0, "X") },
  } }, { client = c, known = {} })
  H.eq(applied, false)
  H.ok(why:match("t%.txt"), why)
  H.eq(buf:text(), "xone\n")
  H.eq(c.docs[buf], nil, "not attached after the refusal")
  close_all()
end)

test("a list with file operations edits the same buffer twice when it was clean", function()
  local dir = project()
  use(fake("fake"))
  local vars = require "vars"
  write_file(dir .. "/b.txt", "alpha\n")
  write_file(dir .. "/gone.txt", "g\n")
  local buf = open(dir .. "/b.txt")
  local c = ready(buf)
  assert(vars.set_local(buf, "lsp", false))
  H.keys("left")
  pump(function() return #lsp.clients(buf) == 0 end, "lsp off")
  local u = lsp.uri(dir .. "/b.txt")
  local result
  local applied, why = lsp.apply_workspace_edit({ documentChanges = {
    { kind = "delete", uri = lsp.uri(dir .. "/gone.txt") },
    { textDocument = { uri = u, version = json.null }, edits = { te(0, 0, 0, 5, "beta") } },
    { textDocument = { uri = u, version = json.null }, edits = { te(0, 5, 0, 5, "!") } },
  } }, { client = c, done = function(ok) result = ok end })
  H.eq(applied, nil)
  commands.run("lsp_answer")
  H.type("Yes")
  H.keys("enter")
  H.eq(result, true)
  H.eq(buf:text(), "beta!\n")
  H.eq(read_file(dir .. "/gone.txt"), nil)
  close_all()
end)

test("workspace edit refuses an unopened file with a newer autosave", function()
  local dir = project()
  local path = dir .. "/saved.txt"
  local apath = dir .. "/#saved.txt#"
  write_file(path, "hello\n")
  assert(os.execute("touch -d '2020-01-01 00:00:00' '" .. path .. "'") == 0)
  write_file(apath, "newer draft\n")
  local ok, err = lsp.apply_workspace_edit({
    changes = {
      [lsp.uri(path)] = {
        { range = { start = { line = 0, character = 0 }, ["end"] = { line = 0, character = 5 } }, newText = "world" },
      },
    },
  })
  H.eq(ok, false)
  H.ok(tostring(err):find("autosave", 1, true), tostring(err))
  H.eq(buffer.find_by_path(path), nil, "file was not opened")
  H.eq(read_file(path), "hello\n")
  H.eq(read_file(apath), "newer draft\n")
  close_all()
end)

---------------------------------------------------------------------------
-- Off, and leaving
---------------------------------------------------------------------------

test("a project's .dir-locals.lua can turn lsp off but not on", function()
  local dir = project()
  local trace = dir .. "/trace"
  use(fake("fake", { "--trace", trace }))
  write_file(dir .. "/.dir-locals.lua", "{ lsp = true }\n")
  write_file(dir .. "/.editorconfig", "root = true\nlsp = true\nlsp_servers = x\n")
  write_file(dir .. "/a.txt", "a\n")
  cub.config.lsp = false
  local buf = open(dir .. "/a.txt")
  idle(100)
  H.eq(#lsp.clients(buf), 0)
  H.eq(read_file(trace), nil)
  H.eq(require("vars").get("lsp", buf), false)
  H.ok(H.echo():match("lsp"), H.echo())
  cub.config.lsp = true
  write_file(dir .. "/.dir-locals.lua", "{ lsp = false }\n")
  write_file(dir .. "/b.txt", "b\n")
  local b = open(dir .. "/b.txt")
  idle(100)
  H.eq(#lsp.clients(b), 0)
  H.eq(require("vars").get("lsp", b), false)
  close_all()
end)

test("LSP can be turned off, for all or one buffer", function()
  local dir = project()
  local trace = dir .. "/trace"
  use(fake("fake", { "--trace", trace }))
  write_file(dir .. "/o.txt", "o\n")
  cub.config.lsp = false
  local buf = open(dir .. "/o.txt")
  idle(100)
  H.eq(#lsp.clients(buf), 0)
  H.eq(read_file(trace), nil)
  cub.config.lsp = true
  H.keys("right")
  local c = ready(buf)
  assert(require("vars").set_local(buf, "lsp", false))
  H.keys("left")
  idle(50)
  H.eq(#lsp.clients(buf), 0)
  H.eq(c.docs[buf], nil)
  close_all()
  H.ok(count_of(methods(trace), "textDocument/didClose") == 1)
end)

test("leaving sends shutdown and exit, and does not wait for a server that ignores them", function()
  local dir = project()
  local good, bad = dir .. "/good", dir .. "/bad"
  use(fake("good", { "--trace", good }), fake("bad", { "--trace", bad, "--ignore-shutdown" }))
  write_file(dir .. "/q.txt", "q\n")
  local buf = open(dir .. "/q.txt")
  ready(buf, 2)
  local list = lsp.clients(buf)
  local pids = { list[1].pid, list[2].pid }
  local started = core.proc.now()
  core.sys.quit()
  local took = core.proc.now() - started
  H.ok(took < 600, "leaving took " .. took .. " ms")
  local seen = methods(good)
  H.eq(table.concat(seen, " ", #seen - 1), "shutdown exit")
  H.eq(methods(bad)[#methods(bad)], "shutdown")
  H.ok(proc.wait(nil, 5000), "killed")
  H.ok(not alive(pids[1]) and not alive(pids[2]))
  close_all()
end)

---------------------------------------------------------------------------
-- A real server
---------------------------------------------------------------------------

test("clangd: open, edit, definition", function()
  local probe = proc.start { cmd = { "clangd", "--version" } }
  if not probe then
    print("SKIP clangd is not installed")
    return
  end
  proc.wait(probe, 10000)
  local dir = project()
  write_file(dir .. "/compile_flags.txt", "-xc\n")
  write_file(dir .. "/m.c", "int twice(int x) { return 2 * x; }\n\nint main(void) {\n  return 0;\n}\n")
  cub.config.lsp_servers = {
    ["c-mode"] = { { name = "clangd", cmd = { "clangd", "--enable-config=false" } } },
  }
  local buf = open(dir .. "/m.c")
  local c = pump(function()
    local c = lsp.clients(buf)[1]
    return c and c.state == "ready" and c
  end, "clangd", 20000)
  local from = assert(buf:find("return 0", 0))
  edit.replace(buf, from + 7, from + 8, "twice(21)")
  local found
  lsp.request(buf, "textDocument/definition", position(nil, buf, from + 8), function(r, _, _, err)
    assert(not err, err and err.message)
    found = r
  end)
  pump(function() return found end, "a definition", 20000)
  H.eq(lsp.path(found[1].uri or found[1].targetUri), dir .. "/m.c")
  local range = found[1].range or found[1].targetSelectionRange
  H.eq(range.start.line, 0)
  H.eq(range.start.character, 4)
  H.eq(c.encoding, "utf-8")
  close_all()
end)

---------------------------------------------------------------------------

local failed = 0
for _, t in ipairs(tests) do
  local ok, err = xpcall(t[2], debug.traceback)
  if ok then
    print("ok   " .. t[1])
  else
    failed = failed + 1
    print("FAIL " .. t[1] .. "\n" .. tostring(err))
    pcall(function()
      require("prompt")
      close_all()
    end)
  end
end

local function remove(path)
  local st = core.file.lstat(path)
  if not st then return end
  if st.type == "dir" then
    for _, name in ipairs(core.file.list(path)) do
      name = name:gsub("/$", "")
      if name ~= "." and name ~= ".." then remove(path .. "/" .. name) end
    end
    assert(core.file.rmdir(path))
  else
    assert(core.file.remove(path))
  end
end
core.sys.quit()
proc.wait(nil, 5000)
remove(root)
if failed > 0 then error(failed .. " tests failed") end
