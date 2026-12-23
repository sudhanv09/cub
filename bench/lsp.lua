-- Typing with a language server attached (test/lua/fake_lsp.py), against typing
-- without one, and what a send costs. Run from the repo root after `c3c build`:
--   ./build/cub --batch bench/lsp.lua
local H = dofile("test/lua/helpers.lua")
local ffi = require "ffi"
local core = require "core"
local commands = require "commands"
local lsp = require "lsp"

cub.config.autosave_keystrokes, cub.config.autosave_idle_ms = 0, 0
local base = os.tmpname()
local path = base .. ".txt"
local lines = {}
for i = 1, 20000 do lines[i] = ("line %d of a file that a server holds a copy of"):format(i) end
local f = assert(io.open(path, "wb"))
f:write(table.concat(lines, "\n"), "\n")
f:close()

local text_ev = ffi.new("CubEvent")
text_ev.kind, text_ev.text_len = core.EV.TEXT, 1
ffi.copy(text_ev.text, "a", 1)

local function dispatch(kind)
  local ev = ffi.new("CubEvent")
  ev.kind, ev.time_ms = kind, core.sys.now()
  H.dispatch(ev)
end

io.stdout:setvbuf("no")

local function measure(label, sync)
  cub.config.lsp = sync ~= nil
  if sync then
    cub.config.lsp_servers = { ["text-mode"] = { { name = "fake" .. sync,
      cmd = { "python3", os.getenv("PWD") .. "/test/lua/fake_lsp.py", "--sync", tostring(sync) } } } }
  end
  commands.run(function() require("cmd.files").visit(path) end)
  local buf = H.buf()
  H.view():set_point(buf:len() / 2 - buf:len() / 2 % 1)
  if sync then
    local started = core.proc.now()
    while not (lsp.clients(buf)[1] and lsp.clients(buf)[1].state == "ready") do
      dispatch(core.EV.TIMER)
      if core.proc.wait(2) then dispatch(core.EV.PROC) end
    end
    print(("  %s: server ready, %d KB opened after %.0f ms"):format(label, buf:len() / 1024, core.proc.now() - started))
  end
  -- A send after every 10 keys, as a short pause would cause.
  local keys, typed, sent, sends = 2000, 0, 0, 0
  for i = 1, keys do
    local t = core.proc.now()
    H.dispatch(text_ev)
    typed = typed + core.proc.now() - t
    if sync and i % 10 == 0 and (sync == 2 or i % 200 == 0) then
      t = core.proc.now()
      lsp.flush(buf)
      sent, sends = sent + core.proc.now() - t, sends + 1
      -- Until the server is idle again, so that it does not take the processor from the keys.
      local answered
      lsp.request(buf, "textDocument/hover", function(c) return lsp.position_params(c, buf, 0) end,
        function() answered = true end)
      while not answered do
        if core.proc.wait(2) then dispatch(core.EV.PROC) end
      end
    end
  end
  print(("  %-28s %6.1f us/key"):format(label, typed * 1000 / keys))
  if sends > 0 then print(("  %-28s %6.1f us/send (%d sends)"):format("", sent * 1000 / sends, sends)) end
  require("undo").mark_saved(buf)
  require("buffer").kill(buf)
  lsp.shutdown()
end

measure("no server")
measure("incremental sync", 2)
measure("full sync", 1)
assert(os.remove(path))
assert(os.remove(base))
