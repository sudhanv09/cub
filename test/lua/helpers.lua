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

-- The visible rows of the completion list joined by newlines (candidate text only, without
-- notes), or nil when no list is shown.
function H.completions()
  local st = require("completion_list").state()
  if not st then return nil end
  return table.concat(st.rows, "\n")
end

-- The selected candidate's text, or nil when the typed text is selected or no list is shown.
function H.selected()
  local cand = require("completion_list").current()
  return cand and cand.text or nil
end

function H.selection() return H.view():selection() end
function H.echo() return require("echo").last end
-- The %p of a view, like C3.
local function mode_position(v)
  local buf = v.buf
  local total = buf:line_count()
  local top = math.max(0, math.min(v.scroll_line, total - 1))
  local bottom = top + v:visible_lines() >= total
  if top == 0 then return bottom and "All" or "Top" end
  if bottom then return "Bot" end
  local len = buf:len()
  return math.min(99, math.ceil(buf:line_to_byte(top) * 100 / len)) .. "%"
end

-- The mode line as drawn: expands %l, %c, %L, %p and %% like C3.
function H.mode_line()
  local v = H.view()
  local buf = v.buf
  local pos = v:point()
  local codes = {
    l = tostring(buf:byte_to_line(pos) + 1),
    c = tostring(v:column(pos) + 1),
    L = tostring(buf:line_count()),
    p = mode_position(v),
    ["%"] = "%",
  }
  local function expand(template)
    return (template:gsub("%%(.)", function(c) return codes[c] or "%" .. c end))
  end
  return expand(v.mode_left), expand(v.mode_right)
end

return H
