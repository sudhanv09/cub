-- Keystroke-path benchmark: the full Lua path through cub_dispatch (key lookup, command,
-- edit, undo, markers, hooks, view update) with JIT on, on a 10 MB document.
-- Run from the repo root after `c3c build`:
--   ./build/cub --batch bench/dispatch.lua
-- Needs the wave 3 command modules (self_insert, forward_char, next_line,
-- delete_backward) and their default keys.
local H = dofile("test/lua/helpers.lua")
local core = require "core"
local commands = require "commands"
local keymap = require "keymap"
local ffi = core.ffi

for _, name in ipairs { "self_insert", "forward_char", "next_line", "delete_backward" } do
  if not commands.get(name) then
    error("bench/dispatch.lua: command '" .. name .. "' is not defined (cmd modules missing?)", 0)
  end
end
for _, key in ipairs { "right", "down", "backspace" } do
  if not keymap.lookup(key) then
    error("bench/dispatch.lua: default key '" .. key .. "' is not bound", 0)
  end
end

-- Source-code-like text: lines of 0..100 characters.
local function gen_text(bytes)
  local parts, n, seed = {}, 0, 12345
  local function rnd(m)
    seed = (seed * 1103515245 + 12345) % 2147483648
    return seed % m
  end
  while n < bytes do
    local len = rnd(101)
    parts[#parts + 1] = string.rep(string.char(97 + rnd(26)), len) .. "\n"
    n = n + len + 1
  end
  return table.concat(parts)
end

local function report(label, seconds, ops)
  print(string.format("  %-34s %9.2f ms   %8.0f ns/op  (%d ops)", label, seconds * 1e3, seconds * 1e9 / ops, ops))
end

local function run(label, n, ev)
  local dispatch = H.dispatch
  local t = os.clock()
  for _ = 1, n do dispatch(ev) end
  report(label, os.clock() - t, n)
end

local text_ev = ffi.new("CubEvent")
text_ev.kind = core.EV.TEXT
text_ev.text_len = 1
ffi.copy(text_ev.text, "a", 1)
text_ev.time_ms = core.sys.now()

local right, down, backspace = H.key_event("right"), H.key_event("down"), H.key_event("backspace")

print("\n== keystrokes through cub_dispatch on a 10MB document (Lua, JIT on) ==")
local doc = gen_text(10 << 20)
H.set_text(doc, math.floor(#doc / 2))
run("type 100k chars mid-doc", 100000, text_ev)
run("backspace 50k mid-doc", 50000, backspace)
H.set_text(doc, 0)
run("Right x100k", 100000, right)
H.set_text(doc, 0)
run("Down x100k", 100000, down)
