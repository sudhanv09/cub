local H = dofile("test/lua/helpers.lua")
local core = require "core"
local window = require "window"
local view = require "view"
local buffer = require "buffer"
local commands = require "commands"
local config = require "config"
local tabs = require "tabs"

local m = core.ui.metrics()
local FH = m.fb_h - m.echo_h

local function lines(n, tag)
  local t = {}
  for i = 1, n do t[i] = (tag or "line") .. " " .. i end
  return table.concat(t, "\n")
end

local function bar_text()
  local b = buffer.get(" *tab-bar*")
  return b and (b:text():gsub("\n$", ""))
end

local function height_used()
  local top, bottom = math.huge, 0
  for _, w in ipairs(window.list()) do
    top, bottom = math.min(top, w.rect.y), math.max(bottom, w.rect.y + w.rect.h)
  end
  return top, bottom
end

local alpha = buffer.new("alpha")
window.set_buffer(window.current(), alpha)
H.set_text(lines(200, "alpha"), 0)
H.keys("C-g")

-- One tab: no bar, the windows fill the frame.
H.eq(tabs.count(), 1, "one tab")
H.eq((height_used()), 0, "no bar with one tab")
H.eq(tabs.at(m.char_w, 0), nil, "no bar to hit")

-- A new tab shows the current buffer at the same place in a window of its own.
H.view():set_point(alpha:line_to_byte(100))
H.keys("C-g")
local w1, v1 = window.current(), view.current()
v1.scroll_line = 95 -- point stays well inside the window
H.keys("C-g")
local scroll1 = v1.scroll_line
H.keys("C-x t 2")
H.eq(tabs.count(), 2, "two tabs")
H.eq(tabs.index(), 2, "the new tab is current")
H.ok(window.current() ~= w1 and view.current() ~= v1, "own window and view")
H.eq(H.buf(), alpha, "same buffer")
H.eq(H.point(), alpha:line_to_byte(100), "same point")
local top, bottom = height_used()
H.eq(top, m.line_h, "the bar takes the top line")
H.eq(bottom, FH, "the windows fill the rest")
H.eq(bar_text(), " alpha | alpha ", "labels are buffer names")

-- The bar is not a window.
H.keys("C-x 3")
H.eq(#window.list(), 2, "tab 2 split")
for _, w in ipairs(window.list()) do H.eq(w.view.buf, alpha, "no bar in window.list") end
H.keys("C-x o C-x o")
H.eq(H.buf(), alpha, "other_window stays among the windows")

-- Each tab keeps its own tree, selection, point, mark and scroll.
local beta = buffer.new("beta")
H.keys("C-x o")
window.set_buffer(window.current(), beta)
H.set_text(lines(10, "beta"), 3)
H.keys("C-g")
H.eq(tabs.label(2), "beta", "label follows the selected window")
H.keys("C-x t o")
H.eq(tabs.index(), 1, "next wraps")
H.eq(#window.list(), 1, "tab 1 has one window")
H.eq(window.current(), w1, "tab 1's window")
H.eq(view.current(), v1, "and its view is current")
H.eq(H.buf(), alpha, "and its buffer")
H.eq(H.point(), alpha:line_to_byte(100), "point kept")
H.eq(v1.scroll_line, scroll1, "scroll kept")
v1:set_mark(alpha:line_to_byte(90), true)
H.keys("C-x t S-o")
H.eq(tabs.index(), 2, "previous wraps")
H.eq(#window.list(), 2, "tab 2 kept its split")
H.eq(H.buf(), beta, "and its selected window")
H.eq(H.point(), 3, "and point")

-- Hidden views are not synced, and their positions follow edits.
local synced = {}
local sync = view.View.sync
view.View.sync = function(self) synced[self] = true; return sync(self) end
H.keys("C-x o")
H.type("o") -- the key's own text, which the command consumes
H.view():set_point(0)
H.type("x")
view.View.sync = sync
H.eq(alpha:read(0, 1), "x", "typed into alpha")
H.ok(synced[view.current()], "the visible view syncs")
H.ok(not synced[v1], "a hidden view does not")
H.eq(#window.all(), 3, "window.all sees hidden tabs")
H.eq(#window.list(), 2, "window.list only the current one")
H.keys("C-tab")
H.eq(tabs.index(), 1, "C-tab")
H.eq(H.point(), alpha:line_to_byte(100), "hidden point follows an edit before it")
H.eq(v1:mark(), alpha:line_to_byte(90), "mark kept")
v1:deactivate_mark()
H.keys("C-S-tab")
H.eq(tabs.index(), 2, "C-S-tab")

-- Rename; an empty name follows the buffer again.
H.keys("C-x t r")
H.type("r") -- the key's own text
H.type("work")
H.keys("enter")
H.eq(tabs.label(2), "work", "renamed")
H.eq(bar_text(), " alpha | work ", "bar shows the name")
window.set_buffer(window.current(), beta)
H.keys("C-g")
H.eq(tabs.label(2), "work", "a renamed tab keeps its name")
H.keys("C-x t r enter")
H.eq(tabs.label(2), "beta", "empty name returns to the buffer")
beta:rename("gamma")
H.keys("C-g")
H.eq(bar_text(), " alpha | gamma ", "a renamed buffer redraws the bar")
beta:rename("beta")

-- tabs.at finds labels, not separators or the rows below.
H.keys("C-g")
H.eq(tabs.at(0, 0), 1, "start of the first label")
H.eq(tabs.at(7 * m.char_w - 1, m.line_h - 1), 1, "its end")
H.eq(tabs.at(7 * m.char_w, 0), nil, "separator")
H.eq(tabs.at(8 * m.char_w, 0), 2, "second label")
H.eq(tabs.at(m.fb_w - 1, 0), nil, "blank part of the bar")
H.eq(tabs.at(0, m.line_h), nil, "below the bar")

-- Killing a buffer replaces it in the windows of every tab.
H.keys("C-x t o")
local doomed = buffer.new("doomed")
window.set_buffer(window.current(), doomed)
H.keys("C-x t o")
window.set_buffer(window.current(), doomed)
buffer.kill(doomed)
H.keys("C-g")
for _, w in ipairs(window.all()) do
  H.ok(w.view.buf.alive and w.view.buf ~= doomed, "killed buffer gone from every tab")
end
window.set_buffer(window.current(), beta)
H.keys("C-x t o")
window.set_buffer(window.current(), alpha)
H.keys("C-x t o")

-- An open minibuffer closes before the tab changes.
H.keys("C-x b")
H.ok(H.minibuffer(), "prompt open")
H.keys("C-tab")
H.eq(H.minibuffer(), nil, "prompt cancelled")
H.eq(tabs.index(), 1, "tab changed")
H.eq(view.current(), window.current().view, "a window view is current")
H.eq(H.buf(), window.current().view.buf, "and its buffer")

-- So does the prompt with its list, leaving the old tab's windows as they were.
H.keys("C-x b tab tab")
H.ok(H.completions(), "list shown")
H.eq(#window.list(), 1, "no list window")
H.keys("C-tab")
H.eq(H.completions(), nil, "list closed")
H.eq(tabs.index(), 2, "tab changed")
H.keys("C-S-tab")
H.eq(#window.list(), 1, "no list window left behind")
H.eq(H.buf(), alpha, "tab 1 as before")

-- And which-key.
local delay = require("vars").get("which_key_delay")
require("vars").set("which_key_delay", 0)
H.keys("C-x")
local ev = require("ffi").new("CubEvent")
ev.kind = core.EV.TIMER
ev.time_ms = core.sys.now() + 10
H.dispatch(ev)
H.ok(buffer.get("*which-key*"), "which-key shown")
commands.run("tab_next")
H.eq(buffer.get("*which-key*"), nil, "which-key closed")
H.eq(tabs.index(), 2, "tab changed")
H.keys("C-g")
require("vars").set("which_key_delay", delay)
H.keys("C-x t o")
H.eq(#window.list(), 1, "no which-key window left behind")

-- quit_window works inside the tab it was displayed in.
local help = buffer.new("tab-help", { special = true })
window.display_buffer(help, { select = true })
H.eq(#window.list(), 2, "displayed in a split")
H.keys("C-x t o C-x t o")
H.eq(H.buf(), help, "selection kept")
window.quit_window()
H.eq(#window.list(), 1, "quit_window deletes its window")
H.eq(H.buf(), alpha, "back to alpha")
H.keys("C-g")

-- Buffers and files in a new tab.
H.keys("C-x t b")
H.type("b")
H.type("beta")
H.keys("enter")
H.eq(tabs.count(), 3, "new tab")
H.eq(tabs.index(), 2, "after the current one")
H.eq(H.buf(), beta, "showing the buffer")
H.eq(tabs.label(1), "alpha", "the old tab is unchanged")
H.keys("C-x t f C-g")
H.eq(tabs.count(), 3, "a cancelled prompt makes no tab")
local path = os.tmpname()
local f = assert(io.open(path, "w"))
f:write("in a tab\n")
f:close()
H.keys("C-x t f C-a C-k")
H.type(path)
H.keys("enter")
H.eq(tabs.count(), 4, "file opened in a new tab")
H.eq(H.buf().path, path, "the file")
local opened = H.buf()

-- Closing selects the most recently used tab and releases the windows.
H.keys("C-x t o") -- tab 4 (alpha or so) after the file's tab
local from = tabs.index()
H.keys("C-x t o C-x t S-o")
H.eq(tabs.index(), from, "back")
local recent = tabs.label(from % tabs.count() + 1)
local gone = window.current()
H.keys("C-x t 0")
H.eq(tabs.count(), 3, "closed")
H.eq(gone.deleted, true, "its window is released")
H.eq(tabs.label(tabs.index()), recent, "most recently used tab selected")

-- Close others; the last tab cannot be closed.
H.keys("C-x t 1")
H.eq(tabs.count(), 1, "one left")
H.eq(#window.all(), #window.list(), "hidden windows released")
H.eq((height_used()), 0, "bar gone")
H.keys("C-x t 0")
H.eq(tabs.count(), 1, "sole tab stays")
H.eq(H.echo(), "Attempt to delete the sole tab", "says why without path")
local ok_sel, err_sel = pcall(tabs.select, 99)
H.ok(not ok_sel and err_sel == "No such tab: 99", "select plain error: " .. tostring(err_sel))
local ok_cls, err_cls = pcall(tabs.close, 99)
H.ok(not ok_cls and err_cls == "No such tab: 99", "close plain error: " .. tostring(err_cls))

-- Numeric prefix moves several tabs.
H.keys("C-x t 2 C-x t 2 C-x t 2")
H.eq(tabs.index(), 4, "four tabs")
H.keys("C-u")
H.type("2")
H.keys("C-x t o")
H.eq(tabs.index(), 2, "two forward")

-- Labels are cut to fit, the current tab stays visible.
local function labels_on_screen()
  local seen, last = {}, nil
  for x = 0, m.fb_w - 1, m.char_w do
    local i = tabs.at(x, 0)
    if i and i ~= last then
      seen[#seen + 1] = i
      last = i
    end
  end
  return seen
end
local long = buffer.new("a-rather-long-buffer-name-that-cannot-fit-many-times")
for i = 1, tabs.count() do
  tabs.select(i)
  window.set_buffer(window.current(), long)
end
H.keys("C-g")
while tabs.count() < 6 do H.keys("C-x t 2") end
H.ok(bar_text():find("…", 1, true), "cut with an ellipsis")
H.eq(#labels_on_screen(), 6, "all six fit")
for _ = 1, 80 do tabs.new() end
tabs.select(40)
H.keys("C-g")
local seen = labels_on_screen()
H.ok(#seen > 1 and #seen < tabs.count(), "a run of tabs")
local has_current = false
for _, i in ipairs(seen) do has_current = has_current or i == 40 end
H.ok(has_current, "the current tab is shown")
H.ok(bar_text():match("^< ") and bar_text():match(" >$"), "marks for the tabs left out")
H.keys("C-x t 1")

-- tab_bar_mode hides the bar and keeps the tabs.
H.keys("C-x t 2")
commands.run("tab_bar_mode")
H.keys("C-g")
H.eq((height_used()), 0, "bar hidden")
H.eq(tabs.count(), 2, "tabs kept")
commands.run("tab_bar_mode")
H.keys("C-g")
H.eq((height_used()), m.line_h, "bar back")

-- A tiny frame: splits, tabs and the bar stay inside it.
local px = config.font_px
H.keys("C-x 2 C-x 3")
config.font_px = 96
H.ok(config.apply(), "huge font")
window.layout()
H.keys("C-x t o C-x t o C-x t 2 C-g")
local big = core.ui.metrics()
for _, w in ipairs(window.list()) do
  local r = w.rect
  H.ok(r.h >= 0 and r.y >= 0 and r.y + r.h <= big.fb_h - big.echo_h, "inside the tiny frame")
end
H.keys("C-x t 1")
config.font_px = px
H.ok(config.apply(), "font restored")
window.layout()

-- Selecting or closing a tab ends an open prompt; the command that asked may close tabs then.
for _, act in ipairs({ tabs.select, tabs.close }) do
  tabs.new()
  tabs.new()
  tabs.select(1)
  commands.run(function()
    require("prompt").read("Question", {})
    tabs.close_others()
  end)
  act(3)
  H.eq(tabs.count(), 1, "the other tabs are gone")
  H.eq(tabs.index(), 1, "a tab that exists is shown")
  tabs.new()
  tabs.close()
end

window.delete_others(window.current())
buffer.kill(long)
buffer.kill(help)
buffer.kill(opened)
buffer.kill(alpha)
buffer.kill(beta)
os.remove(path)
