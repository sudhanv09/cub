-- Large diagnostic and symbol lists are processed in timer slices: no event over 8 ms
-- except decoding one message.
local H = dofile("test/lua/helpers.lua")
local ffi = require "ffi"
local core = require "core"
local proc = require "proc"
local buffer = require "buffer"
local commands = require "commands"
local hooks = require "hooks"
local json = require "json"
local lsp = require "lsp"
local diagnostics = require "lsp.diagnostics"

local cwd = os.getenv("PWD")
local FAKE = cwd .. "/test/lua/fake_lsp.py"
local root = os.tmpname()
os.remove(root)
assert(core.file.mkdir(root))
cub.config.lsp = true
cub.config.lsp_sync_delay_ms = 20
cub.config.lsp_linger_ms = 20
cub.config.lsp_diagnostic_delay_ms = 30
cub.config.autosave_idle_ms = 0
cub.config.lsp_servers = { ["text-mode"] = { {
  name = "perf", cmd = { "python3", FAKE, "--name", "perf", "--ui" }, root_markers = { ".git" },
} } }

local function dispatch(kind)
  local ev = ffi.new("CubEvent")
  ev.kind = kind
  ev.time_ms = core.sys.now()
  H.dispatch(ev)
end

local function pump(pred, what, ms, on_event)
  local deadline = core.proc.now() + (ms or 10000)
  while true do
    local t = core.sys.now()
    dispatch(core.EV.TIMER)
    if on_event then on_event("timer", core.sys.now() - t) end
    if pred() then return end
    if core.proc.now() > deadline then error("timed out waiting for " .. what, 2) end
    if core.proc.wait(2) then
      t = core.sys.now()
      dispatch(core.EV.PROC)
      if on_event then on_event("proc", core.sys.now() - t) end
    end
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

local function project(name, content)
  local dir = root .. "/" .. name
  assert(core.file.mkdir(dir))
  assert(core.file.mkdir(dir .. "/.git"))
  write_file(dir .. "/a.txt", content)
  return dir
end

local function open(path)
  commands.run(function() require("cmd.files").visit(path) end)
  return buffer.current()
end

local function ready(buf)
  pump(function()
    local c = lsp.clients(buf)[1]
    return c and c.state == "ready" and c.docs[buf].open and c
  end, "the server")
  return lsp.clients(buf)[1]
end

local function close_all()
  while require("minibuffer").depth() > 0 do H.keys("C-g") end
  require("window").delete_others()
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

test("twenty thousand diagnostics arrive in timer slices", function()
  local lines = {}
  for i = 1, 20000 do lines[i] = "line " .. i end
  local dir = project("diag", table.concat(lines, "\n") .. "\n")
  local buf = open(dir .. "/a.txt")
  local c = ready(buf)
  idle(50)
  local items = {}
  for i = 1, 20000 do
    items[i] = { range = { start = { line = i - 1, character = 0 }, ["end"] = { line = i - 1, character = 1 } },
      severity = 2, message = "warning " .. i, code = "W" .. i }
  end
  local t = core.sys.now()
  hooks.run("lsp_notification", c, "textDocument/publishDiagnostics",
    { uri = c.docs[buf].uri, diagnostics = items })
  local took = core.sys.now() - t
  H.ok(took <= 8, ("handling the notification took %.1f ms"):format(took))
  local max_timer = 0
  pump(function() return #diagnostics.of(buf) == 20000 end, "the diagnostics", 10000, function(kind, ms)
    if kind == "timer" and ms > max_timer then max_timer = ms end
  end)
  H.ok(max_timer <= 8, ("a timer event took %.1f ms"):format(max_timer))
  close_all()
end)

test("twenty thousand symbols are built in timer slices", function()
  local lines = {}
  for i = 1, 20000 do lines[i] = "def fn" .. i end
  local dir = project("sym", table.concat(lines, "\n") .. "\n")
  local buf = open(dir .. "/a.txt")
  ready(buf)
  local real_decode = json.decode
  local decoding = 0
  json.decode = function(body)
    local t = core.sys.now()
    local a, b = real_decode(body)
    decoding = decoding + (core.sys.now() - t)
    return a, b
  end
  local max_timer, max_work = 0, 0
  local function on_event(kind, ms)
    if kind == "timer" then
      if ms > max_timer then max_timer = ms end
    else
      local work = ms - decoding
      if work > max_work then max_work = work end
    end
    decoding = 0
  end
  local xref = require "xref"
  local real_pick, picked = xref.pick, nil
  xref.pick = function(_, places) picked = places end
  commands.run("lsp_symbols")
  pump(function() return picked and #picked == 20000 end, "the symbols", 10000, on_event)
  xref.pick = real_pick
  json.decode = real_decode
  H.ok(max_work <= 8, ("processing a message took %.1f ms beyond decoding"):format(max_work))
  H.ok(max_timer <= 8, ("a timer event took %.1f ms"):format(max_timer))
  close_all()
end)

local failed = 0
for _, t in ipairs(tests) do
  local ok, err = xpcall(t[2], debug.traceback)
  if ok then
    print("ok   " .. t[1])
  else
    failed = failed + 1
    print("FAIL " .. t[1] .. "\n" .. tostring(err))
    pcall(close_all)
  end
end
core.sys.quit()
proc.wait(nil, 5000)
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
remove(root)
if failed > 0 then error(failed .. " tests failed") end
