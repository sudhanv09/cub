-- minibuffer: sessions in a real buffer edited by ordinary commands; nesting; abort.
jit.off()
local H = dofile("test/lua/helpers.lua")
local core = require "core"
local commands = require "commands"
local minibuffer = require "minibuffer"
local keymap = require "keymap"
local buffer = require "buffer"
local view = require "view"
local faces = require "faces"
local window = require "window"

local prompts = {}
local real_set_prompt = core.ui.set_prompt
core.ui.set_prompt = function(id, text, face)
  prompts[#prompts + 1] = { id = id, text = text, face = face }
  real_set_prompt(id, text, face)
end
local function last_prompt() return prompts[#prompts] end

local main_buf, main_view = buffer.current(), view.current()
H.set_text("main text", 0)

local result
local function ask(label, opts)
  result = "unset"
  commands.run(function() result = minibuffer.read(label, opts) end)
end
local function mb_text() return minibuffer.active().buf:text() end
local function mb_point() return minibuffer.active().view:point() end

H.ok(not pcall(minibuffer.read, "x"), "read outside a command raises")
H.eq(minibuffer.active(), nil)
H.eq(minibuffer.depth(), 0)

-- session setup: buffer, view, prompt, window minibuffer
ask("Name")
local s = minibuffer.active()
H.ok(s ~= nil)
H.eq(minibuffer.depth(), 1)
H.ok(view.current() == s.view, "minibuffer view is current")
H.ok(buffer.current() == s.buf, "minibuffer buffer is current")
H.eq(s.buf.name, " *Minibuf-1*")
H.ok(window.minibuffer_view() == s.view, "shown as the window minibuffer")
H.eq(last_prompt().id, s.view.id)
H.eq(last_prompt().text, "Name: ")
H.eq(last_prompt().face, faces.id("minibuffer_prompt"))

-- typing, motion, deletion through real key events
H.type("hello world")
H.eq(mb_text(), "hello world")
H.keys("left left left")
H.eq(mb_point(), 8)
H.keys("backspace")
H.eq(mb_text(), "hello wrld")
H.keys("home delete")
H.eq(mb_text(), "ello wrld")
H.keys("end")
H.eq(mb_point(), #"ello wrld")
H.eq(main_buf:text(), "main text", "the main buffer is untouched")

-- kill / yank and undo inside the prompt (Emacs defaults)
H.keys("home C-k")
H.eq(mb_text(), "")
H.keys("C-y C-y")
H.eq(mb_text(), "ello wrldello wrld")
H.keys("C-/")
H.eq(mb_text(), "ello wrld")
H.keys("C-/")
H.eq(mb_text(), "")
H.eq(main_buf:text(), "main text", "undo only affects the minibuffer")
H.ok(not main_buf:is_dirty())
H.type("ok")
H.keys("enter")
H.eq(result, "ok")
H.eq(minibuffer.active(), nil)
H.eq(minibuffer.depth(), 0)
H.ok(view.current() == main_view, "view restored")
H.ok(buffer.current() == main_buf, "buffer restored")
H.ok(buffer.list()[1] == main_buf, "previous buffer is first in MRU")
H.eq(window.minibuffer_view(), nil)
H.eq(s.buf.alive, false)
for _, b in ipairs(buffer.list()) do H.ok(b ~= s.buf, "minibuffer buffer not listed") end
H.eq(#keymap.stack, 0)
H.eq(commands.busy(), false)

-- cancel returns nil; empty accept is ""
ask("C"); H.type("zz"); H.keys("escape"); H.eq(result, nil)
ask("C"); H.type("zz"); H.keys("C-g"); H.eq(result, nil)
ask("E"); H.keys("enter"); H.eq(result, "")
ask("I", { initial = "abc" }); H.eq(mb_point(), 3); H.keys("enter"); H.eq(result, "abc")

-- history: per label, de-duplicated, up/down and M-p/M-n
ask("H"); H.type("one"); H.keys("enter")
ask("H"); H.type("two"); H.keys("enter")
ask("H"); H.type("one"); H.keys("enter")
ask("Other"); H.keys("up"); H.eq(mb_text(), "", "history is per label"); H.keys("escape")
ask("H"); H.type("dra")
H.keys("up"); H.eq(mb_text(), "one"); H.eq(mb_point(), 3)
H.keys("M-p"); H.eq(mb_text(), "two")
H.keys("up"); H.eq(mb_text(), "two", "only two distinct entries")
H.keys("M-n"); H.eq(mb_text(), "one")
H.keys("down"); H.eq(mb_text(), "dra")
H.keys("C-/"); H.eq(mb_text(), "one", "history replacement is its own undo step")
H.keys("escape")

-- Tab completion and on_change sequencing with the error face
local changes = {}
ask("Cmd", {
  complete = function(t) if t == "sa" then return "save" end return t end,
  on_change = function(t, st)
    changes[#changes + 1] = t .. (st.error and "!" or "")
    st.error = t == "x"
  end,
})
H.type("sa")
H.keys("tab"); H.eq(mb_text(), "save"); H.eq(mb_point(), 4)
H.keys("tab")
H.keys("backspace")
H.eq(table.concat(changes, ","), "s,sa,save,sav")
H.eq(last_prompt().face, faces.id("minibuffer_prompt"))
H.keys("C-k home C-k")
H.type("x")
H.eq(minibuffer.active().state.error, true)
H.eq(last_prompt().face, faces.id("error"), "error face drawn")
H.eq(last_prompt().text, "Cmd: ")
H.type("y")
H.eq(changes[#changes], "xy", "error reset before each call")
H.eq(minibuffer.active().state.error, false)
H.eq(last_prompt().face, faces.id("minibuffer_prompt"))
H.keys("enter"); H.eq(result, "xy")

-- opts.keys with state.text / accept / cancel; state.label and error redraw the prompt
changes = {}
ask("K", {
  on_change = function(t) changes[#changes + 1] = t end,
  keys = {
    ["C-u"] = function(st) st.text = st.text .. "!" end,
    f2 = function(st) st.label = "Relabeled"; st.error = true end,
    f3 = function(st) st.accept() end,
    f4 = function(st) st.cancel() end,
    ["#"] = function(st) st.text = "hash" end,
  },
})
H.type("hi"); H.keys("C-u")
H.eq(mb_text(), "hi!"); H.eq(mb_point(), 3)
H.eq(table.concat(changes, ","), "h,hi,hi!")
local n = #prompts
H.keys("f2")
H.ok(#prompts > n, "prompt pushed after a keys handler")
H.eq(last_prompt().text, "Relabeled: ")
H.eq(last_prompt().face, faces.id("error"))
H.type("#")
H.eq(mb_text(), "hash", "printable keys bindings fire on TEXT")
H.keys("f3"); H.eq(result, "hash")
ask("K", { keys = { f4 = function(st) st.cancel() end } }); H.type("q"); H.keys("f4"); H.eq(result, nil)
ask("K"); H.keys("up"); H.eq(mb_text(), "hash", "history keyed by the read label"); H.keys("escape")

-- exclusive mode ignores text and unbound keys
ask("Y", { exclusive = true, keys = { y = function(st) st.text = "yes"; st.accept() end } })
H.type("abc"); H.keys("enter backspace C-k")
H.eq(mb_text(), "")
H.eq(minibuffer.depth(), 1)
H.type("y"); H.eq(result, "yes")

-- nesting: a command run inside the minibuffer opens another prompt
local inner_result
keymap.bind(keymap.global, "f6", function() inner_result = minibuffer.read("Inner") end)
ask("Outer")
local outer = minibuffer.active()
H.type("out")
H.keys("f6")
H.eq(minibuffer.depth(), 2)
local inner = minibuffer.active()
H.ok(inner ~= outer)
H.eq(inner.buf.name, " *Minibuf-2*")
H.ok(view.current() == inner.view and buffer.current() == inner.buf)
H.ok(window.minibuffer_view() == inner.view)
H.type("in")
H.eq(outer.buf:text(), "out")
H.keys("enter")
H.eq(inner_result, "in")
H.eq(minibuffer.depth(), 1)
H.ok(minibuffer.active() == outer)
H.ok(view.current() == outer.view and buffer.current() == outer.buf, "outer restored")
H.ok(window.minibuffer_view() == outer.view)
H.type("er")
H.keys("enter")
H.eq(result, "outer")
H.ok(view.current() == main_view and buffer.current() == main_buf)

-- abort() cancels the innermost session only
ask("Outer")
H.keys("f6")
H.eq(minibuffer.depth(), 2)
inner_result = "unset"
minibuffer.abort()
H.eq(inner_result, nil)
H.eq(minibuffer.depth(), 1)
H.eq(result, "unset")
minibuffer.abort()
H.eq(result, nil)
H.eq(minibuffer.depth(), 0)
minibuffer.abort()
keymap.unbind(keymap.global, "f6")

-- (a) killing prev_buf while minibuffer is open restores live replacement buffer/view
local doomed = buffer.new("doomed-buf")
window.set_buffer(window.current(), doomed)
ask("KillBuf")
buffer.kill(doomed)
H.keys("enter")
H.ok(view.current() == window.current().view, "view matches selected window after prev_buf killed")
H.ok(buffer.current() == window.current().view.buf, "buffer matches selected window after prev_buf killed")
H.ok(buffer.current().alive and buffer.current() ~= doomed, "restored buffer is alive and not doomed")
window.set_buffer(window.current(), main_buf)

-- (b) deleting/switching window while minibuffer is open restores window.current().view
local w0 = window.current()
local w2 = window.split("below")
window.select(w2)
ask("DelWin")
window.select(w0)
window.delete(w2)
H.keys("escape")
H.ok(view.current() == w0.view, "deleted prev_view replaced by live window.current().view")
H.ok(buffer.current() == w0.view.buf, "buffer synced with window.current().view")
H.ok(pcall(function() return view.current():point() end), "restored view handle is live")

local w3 = window.split("below")
window.select(w0)
ask("SwitchWin")
window.select(w3)
H.keys("escape")
H.ok(view.current() == w0.view, "live prev_view restored on exit")
H.ok(window.current() == w0, "window selection matches restored prev_view")
H.ok(buffer.current() == w0.view.buf, "buffer matches restored prev_view")
window.delete_others(w0)

-- (c) error inside opts.keys printable key binding is caught cleanly via echo.error
local echo = require "echo"
ask("ErrKey", {
  keys = {
    ["#"] = function() error("kaboom") end,
  },
})
H.type("#")
H.ok(echo.last and echo.last:find("kaboom", 1, true), "printable key error reported via echo.error")
H.eq(minibuffer.depth(), 1, "minibuffer stays open after caught key error")
H.keys("escape")

H.ok(view.current() == main_view and buffer.current() == main_buf)
for _, b in ipairs(buffer.list()) do H.ok(not b.name:find("Minibuf"), "no minibuffer lingers") end
H.eq(#keymap.stack, 0)
H.eq(commands.busy(), false)
H.eq(main_buf:text(), "main text")
core.ui.set_prompt = real_set_prompt
