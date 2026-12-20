-- cmd.kill: copy / cut / paste through the clipboard.
local H = dofile("test/lua/helpers.lua")
jit.off()
local core = require "core"

local function sel()
  local s, e = H.selection()
  return s and (s .. "-" .. e) or "none"
end

-- Without a selection copy and cut do nothing.
H.set_text("hello", 2)
core.sys.clip_set("keep")
H.keys("C-c")
H.eq(core.sys.clip_get(), "keep", "copy without selection")
H.eq(H.echo(), "", "no echo")
H.keys("C-x")
H.eq(H.text(), "hello", "cut without selection")
H.eq(core.sys.clip_get(), "keep", "clipboard untouched by cut")

-- Round trip across a selection longer than 1024 bytes (multibyte, multi-line).
local chunk = "line é€😀 0123456789\n"
local big = chunk:rep(100)
H.ok(#big > 1024, "big text")
H.set_text(big .. "tail", 0)
H.keys("C-a")
H.keys("C-c")
H.eq(H.echo(), "Copied " .. #big + 4 .. " bytes", "copy echo")
H.ok(core.sys.clip_get() == big .. "tail", "clipboard content")
H.eq(sel(), "0-" .. #big + 4, "copy keeps the selection")
H.keys("C-end")
H.keys("C-v")
H.ok(H.text() == big .. "tail" .. big .. "tail", "pasted after the selection was replaced")

-- Paste replaces a selection... (C-end above was not bound with Shift: selection cleared)
H.set_text("hello world", 0)
core.sys.clip_set("XY")
H.keys("S-right S-right S-right S-right S-right C-v")
H.eq(H.text(), "XY world", "paste replaces selection")
H.eq(H.point(), 2, "point after paste")
H.eq(sel(), "none", "no selection after paste")

-- Multi-line paste.
H.set_text("ab", 1)
core.sys.clip_set("1\n2\n3")
H.keys("C-v")
H.eq(H.text(), "a1\n2\n3b", "multi-line paste")
H.eq(H.point(), 6, "point after multi-line paste")
H.keys("C-z")
H.eq(H.text(), "ab", "paste is one undo step")

-- Cut, then undo restores text and selection-free point.
H.set_text("hello world", 6)
H.keys("S-right S-right S-right S-right S-right C-x")
H.eq(H.text(), "hello ", "cut")
H.eq(H.echo(), "Cut 5 bytes", "cut echo")
H.eq(core.sys.clip_get(), "world", "cut clipboard")
H.eq(H.point(), 6, "point after cut")
H.eq(sel(), "none", "no selection after cut")
H.keys("C-z")
H.eq(H.text(), "hello world", "undo cut")
H.keys("C-v")
H.eq(H.text(), "hello worldworld", "paste after cut")

-- Backward selection: cut and copy byte counts count bytes.
H.set_text("aé€b", 6)
H.keys("S-left S-left C-c")
H.eq(H.echo(), "Copied 5 bytes", "bytes, not characters")
H.eq(core.sys.clip_get(), "é€", "backward selection copy")
