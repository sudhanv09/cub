-- Completion popup benchmark: a word typed through real events (cub_dispatch: key lookup,
-- command, edit, word index, popup, layout and view sync; drawing is not included) in a
-- buffer of 1,000, 10,000 and 50,000 distinct words, with and without the popup.
-- Run from the repo root after `c3c build`:
--   ./build/cub --batch bench/popup.lua
local H = dofile("test/lua/helpers.lua")
local core = require "core"
local ffi = core.ffi
local buffer = require "buffer"
local edit = require "edit"
local hooks = require "hooks"
local timer = require "timer"
local vars = require "vars"
local window = require "window"
local words = require "completion_words"
local popup = require "completion_popup"

ffi.cdef [[
typedef struct { long sec; long nsec; } bench_timespec;
int clock_gettime(int clock, bench_timespec* t);
]]
local ts = ffi.new("bench_timespec")
local function now_ms()
  ffi.C.clock_gettime(1, ts)
  return tonumber(ts.sec) * 1e3 + tonumber(ts.nsec) / 1e6
end

local PARTS = { "con", "fig", "buf", "view", "line", "set", "get", "new", "par", "ser",
  "map", "list", "node", "tree", "file", "path", "win", "key", "text", "edit" }

-- n distinct identifiers; one in twenty starts with "con".
local function source_text(n)
  local out = {}
  for i = 0, n - 1 do
    local a, b, c = i % #PARTS, math.floor(i / #PARTS) % #PARTS, math.floor(i / (#PARTS * #PARTS))
    out[#out + 1] = PARTS[a + 1] .. "_" .. PARTS[b + 1] .. c .. ((i % 8 == 7) and "\n" or " ")
  end
  return table.concat(out)
end

local function typed(samples, fn)
  local t = now_ms()
  fn()
  samples[#samples + 1] = now_ms() - t
end

local WORD = "confset_1" -- every letter narrows; the last ones match by substring only
local ROUNDS = 100

local function run(auto)
  vars.set("completion_popup", auto)
  local samples = {}
  for round = 1, ROUNDS + 10 do
    if round == 11 then samples = {} end -- warmed up
    for ch in WORD:gmatch(".") do typed(samples, function() H.type(ch) end) end
    for _ = 1, 4 do
      local ev = H.key_event("backspace")
      typed(samples, function() H.dispatch(ev) end)
    end
    for _ = #WORD - 4, 1, -1 do H.keys("backspace") end
  end
  table.sort(samples)
  return samples[math.floor(#samples / 2)], samples[#samples], samples[math.floor(#samples * 0.99)]
end

print("\n== typing a word through cub_dispatch, ms per keystroke ==")
print(string.format("%8s %10s %22s %22s", "words", "index ms", "popup: med/p99/worst", "off: med/p99/worst"))
for _, n in ipairs { 1000, 10000, 50000 } do
  local buf = buffer.new("bench" .. n .. ".lua")
  buf.special = false
  edit.insert(buf, 0, source_text(n) .. "\n", { undo = false })
  window.current().view:set_buffer(buf)
  window.select(window.current())
  local t = now_ms()
  hooks.run("buffer_opened", buf)
  local longest = 0
  while words.building() do
    local s = now_ms()
    timer.fire(core.sys.now() + 100000)
    longest = math.max(longest, now_ms() - s)
  end
  local built = now_ms() - t
  H.view():set_point(buf:len())
  -- The number of matches at the third letter, for reference.
  vars.set("completion_popup", true)
  H.type("con")
  local matches = popup.state().count
  for _ = 1, 3 do H.keys("backspace") end
  collectgarbage()
  local med, worst, p99 = run(true)
  local omed, oworst, op99 = run(false)
  print(string.format("%8d %10.0f %8.3f/%6.3f/%6.3f %8.3f/%6.3f/%6.3f", n, built, med, p99, worst,
    omed, op99, oworst))
  print(string.format("         %d matches for \"con\"; longest timer event while indexing %.2f ms",
    matches, longest))
  buffer.kill(buf)
end

-- A language server's answer of 5,000 items: the longest of the events that read it, decode
-- it and join it to the list (test/lua/fake_lsp.py answers).
do
  local commands = require "commands"
  local lsp = require "lsp"
  local json = require "json"
  local ITEMS = 5000
  local dir = os.tmpname()
  os.remove(dir)
  assert(core.file.mkdir(dir))
  assert(core.file.touch(dir .. "/.root"))
  assert(core.file.touch(dir .. "/a.lua"))
  cub.config.lsp = true
  cub.config.lsp_servers = { ["lua-mode"] = { {
    name = "bench", root_markers = { ".root" },
    cmd = { "python3", os.getenv("PWD") .. "/test/lua/fake_lsp.py", "--completion" },
  } } }
  commands.run(function() require("cmd.files").visit(dir .. "/a.lua") end)
  local buf = buffer.current()

  local function event(kind)
    local ev = ffi.new("CubEvent")
    ev.kind, ev.time_ms = kind, core.sys.now()
    local t = now_ms()
    H.dispatch(ev)
    return now_ms() - t
  end
  -- Pumps until done() holds; returns the longest event.
  local function pump(done)
    local longest, deadline = 0, now_ms() + 10000
    while not done() do
      longest = math.max(longest, event(core.EV.TIMER))
      if core.proc.wait(2) then longest = math.max(longest, event(core.EV.PROC)) end
      assert(now_ms() < deadline, "no answer")
    end
    return longest
  end
  local client
  pump(function()
    client = lsp.clients(buf)[1]
    return client and client.state == "ready" and client.docs[buf].open
  end)
  local items = {}
  for i = 1, ITEMS do
    local name = "con" .. PARTS[i % #PARTS + 1] .. "_item" .. i
    items[i] = {
      label = " " .. name .. "(int value)", filterText = name, insertText = name, kind = 3,
      detail = "int", sortText = string.format("%08d", i),
      textEdit = { newText = name, range = { start = { line = 0, character = 0 },
        ["end"] = { line = 0, character = 3 } } },
    }
  end
  vars.set("completion_popup", true)
  local answered = false
  client:request("fake/completion-answer", { items = items }, function() answered = true end)
  pump(function() return answered end)
  local joins, keys, size = {}, {}, #json.encode(items)
  for round = 1, 11 do
    H.set_text("", 0)
    H.keys("f13")
    collectgarbage()
    H.type("co")
    typed(keys, function() H.type("n") end)
    local longest = pump(function()
      local st = popup.state()
      return st and st.count >= ITEMS
    end)
    if round > 1 then joins[#joins + 1] = longest end
    for ch in ("list"):gmatch(".") do typed(keys, function() H.type(ch) end) end
    for _ = 1, 4 do typed(keys, function() H.keys("backspace") end) end
    H.keys("escape")
  end
  table.sort(joins)
  table.sort(keys)
  print(string.format("\n== a server answer of %d items (%d KB) ==", ITEMS, math.floor(size / 1024)))
  print(string.format("decode and join, the longest event: median %.2f ms, worst %.2f ms", joins[5], joins[#joins]))
  print(string.format("keystrokes with it on screen: median %.3f ms, worst %.3f ms",
    keys[math.floor(#keys / 2)], keys[#keys]))
  require("undo").mark_saved(buf)
  buffer.kill(buf)
  os.execute("rm -rf '" .. dir .. "'")
end
