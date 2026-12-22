-- Test helpers for headless Lua tests: `local H = dofile("test/lua/helpers.lua")`.
-- Each test file runs in a fresh Lua state with main/init already loaded.
local core = require "core"
local ffi = core.ffi

local H = {}

function H.eq(got, want, msg)
  if got ~= want then
    error(string.format("%s: got %s, want %s", msg or "mismatch", tostring(got), tostring(want)), 2)
  end
end

function H.ok(cond, msg)
  if not cond then error(msg or "assertion failed", 2) end
end

-- Dispatches one event through the real entry point.
function H.dispatch(ev)
  cub_dispatch(ev)
end

local MODS = { C = core.MOD.CTRL, M = core.MOD.ALT, S = core.MOD.SHIFT, s = core.MOD.SUPER }

-- One key in notation "C-S-x" / "enter" / "M-y".
function H.key_event(spec)
  local ev = ffi.new("CubEvent")
  ev.kind = core.EV.KEY
  local mods = 0
  local name = spec
  while true do
    local m, rest = name:match("^([CMSs])%-(.+)$")
    if not m then break end
    mods = bit.bor(mods, MODS[m])
    name = rest
  end
  assert(#name <= 16, "key name too long")
  ev.mods = mods
  ev.key_len = #name
  ffi.copy(ev.key, name, #name)
  ev.time_ms = core.sys.now()
  return ev
end

-- Presses a space-separated key sequence: H.keys("C-x C-s").
function H.keys(seq)
  for spec in seq:gmatch("%S+") do H.dispatch(H.key_event(spec)) end
end

-- Types text as TEXT events, one character per event.
function H.type(text)
  for ch in text:gmatch("[%z\1-\127\194-\244][\128-\191]*") do
    local ev = ffi.new("CubEvent")
    ev.kind = core.EV.TEXT
    ev.text_len = #ch
    ffi.copy(ev.text, ch, #ch)
    ev.time_ms = core.sys.now()
    H.dispatch(ev)
  end
end

function H.buf() return require("buffer").current() end
function H.view() return require("view").current() end
function H.text() return H.buf():text() end
function H.point() return H.view():point() end

-- Replaces the whole buffer text without undo, resets undo, sets point.
function H.set_text(s, point)
  local buf = H.buf()
  require("edit").replace(buf, 0, buf:len(), s, { undo = false })
  require("undo").reset(buf)
  H.view():set_point(point or 0)
end

-- The innermost minibuffer as "label: text" (nil when none is open), and its error state.
function H.minibuffer()
  local s = require("minibuffer").active()
  return s and (s.label .. ": " .. s.buf:text())
end
function H.minibuffer_error()
  local s = require("minibuffer").active()
  return s and s.state.error
end

-- Text of the *Completions* buffer, or nil when no list is shown.
function H.completions()
  local b = require("buffer").get("*Completions*")
  return b and b:text()
end

function H.selection() return H.view():selection() end
function H.echo() return require("echo").last end
local function expand_mode(template, line, col, lines)
  return (template:gsub("%%(.)", function(c)
    if c == "l" then return tostring(line) end
    if c == "c" then return tostring(col) end
    if c == "L" then return tostring(lines) end
    if c == "%" then return "%" end
    return "%" .. c
  end))
end

-- The mode line as drawn: expands %l, %c, %L and %% like C3.
function H.mode_line()
  local v = H.view()
  local buf = v.buf
  local pos = v:point()
  local line_index = buf:byte_to_line(pos)
  local line_start = buf:line_to_byte(line_index)
  local col = buf:char_index(pos) - buf:char_index(line_start) + 1
  local lines = buf:line_count()
  local line = line_index + 1
  return expand_mode(v.mode_left, line, col, lines), expand_mode(v.mode_right, line, col, lines)
end

return H
