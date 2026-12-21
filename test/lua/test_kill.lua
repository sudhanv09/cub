-- cmd.kill: copy / cut / paste through the clipboard.
local H = dofile("test/lua/helpers.lua")
require("bindings").apply("cua")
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

-- ---------------------------------------------------------------------------------------
-- Kill ring (D11)
local config = require "config"

-- Copy and cut push to the ring and to the clipboard; M-y walks the ring.
config.kill_ring_size = 2
H.set_text("one two", 0)
H.keys("S-right S-right S-right C-c")
H.keys("C-end S-left S-left S-left C-x")
H.eq(H.text(), "one ", "cut result")
H.keys("C-g C-end C-v")
H.eq(H.text(), "one two", "yank newest")
H.keys("M-y")
H.eq(H.text(), "one one", "yank_pop replaces with the older entry")
H.keys("M-y")
H.eq(H.text(), "one two", "yank_pop cycles back to the newest")

-- yank_pop is one undo step and only valid right after a yank.
H.keys("M-y")
H.eq(H.text(), "one one", "pop")
H.keys("C-z")
H.eq(H.text(), "one two", "undo of yank_pop")
H.keys("C-g M-y")
H.eq(H.echo(), "Previous command was not a yank", "yank_pop error")
H.eq(H.text(), "one two", "failed yank_pop changes nothing")
H.keys("C-v M-y left M-y")
H.eq(H.echo(), "Previous command was not a yank", "yank_pop after motion")
config.kill_ring_size = 60

-- Consecutive C-k append; anything in between starts a new entry.
H.set_text("ab\ncd\nef", 0)
H.keys("C-g C-k")
H.eq(core.sys.clip_get(), "ab", "first kill")
H.keys("C-k")
H.eq(core.sys.clip_get(), "ab\n", "consecutive kill appends")
H.keys("C-k")
H.eq(core.sys.clip_get(), "ab\ncd", "consecutive kill appends again")
H.eq(H.text(), "\nef", "text after kills")
H.keys("C-g C-k")
H.eq(core.sys.clip_get(), "\n", "kill after another command starts a new entry")
H.set_text("", 0)
H.keys("C-v")
H.eq(H.text(), "\n", "yank the newest entry")
H.keys("M-y")
H.eq(H.text(), "ab\ncd", "older entry is the combined kill")

-- Forward word kills append, backward word kills prepend.
H.set_text("foo bar baz", 0)
H.keys("C-g C-delete C-delete")
H.eq(H.text(), " baz", "two word kills")
H.keys("C-v")
H.eq(H.text(), "foo bar baz", "forward kills append")
H.set_text("foo bar baz", 11)
H.keys("C-g C-backspace C-backspace")
H.eq(H.text(), "foo ", "two backward kills")
H.keys("C-v")
H.eq(H.text(), "foo bar baz", "backward kills prepend")

-- Nothing to kill: no entry, clipboard untouched.
H.set_text("x", 1)
core.sys.clip_set("clip")
H.keys("C-g C-k C-delete")
H.eq(core.sys.clip_get(), "clip", "empty kills leave the clipboard")

-- Ring bound: only kill_ring_size entries are kept.
config.kill_ring_size = 3
H.set_text("a b c d e", 0)
for _ = 1, 5 do H.keys("C-g C-delete") end
H.eq(H.text(), "", "five kills")
H.keys("C-g C-v")
H.eq(H.text(), " e", "newest")
H.keys("M-y")
H.eq(H.text(), " d")
H.keys("M-y")
H.eq(H.text(), " c")
H.keys("M-y")
H.eq(H.text(), " e", "ring holds three entries")
config.kill_ring_size = 60

-- The clipboard changed outside cub is yanked and joins the ring.
H.set_text("", 0)
core.sys.clip_set("external")
H.keys("C-g C-v")
H.eq(H.text(), "external", "external clipboard yanked")
H.keys("M-y")
H.ok(H.text() ~= "external", "external text is in the ring: older entry follows")
H.set_text("", 0)
H.keys("C-g C-v")
H.eq(H.text(), "external", "afterwards it is the newest entry")
-- A kill after an external change sets the clipboard again.
H.set_text("zz", 0)
H.keys("C-g C-k")
core.sys.clip_set("again")
H.set_text("", 0)
H.keys("C-g C-v")
H.eq(H.text(), "again", "clipboard replaced after a kill")

-- Yank replaces a selection and is one undo step.
H.set_text("abc def", 0)
H.keys("C-g C-delete")
H.keys("S-right S-right S-right")
H.keys("C-v")
H.eq(H.text(), "abcf", "yank over a selection")
H.keys("C-z")
H.eq(H.text(), " def", "undo yank restores the selection text")
