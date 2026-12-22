-- echo: messages during a prompt stay apart from the input and go at the next input.
local H = dofile("test/lua/helpers.lua")
local core = require "core"
local ffi = core.ffi
local echo = require "echo"
local window = require "window"
local minibuffer = require "minibuffer"
local commands = require "commands"
local buffer = require "buffer"

-- The tab bar and divider exports are other modules' work; here there are none.
package.loaded.tabs = { at = function() end }
window.divider_at = function() end
window.ensure_layout = window.ensure_layout or function() window.layout() end

-- Records what reaches the screen's echo text.
local drawn = ""
local real_echo = core.ui.echo
core.ui.echo = function(text, is_error)
  drawn = text or ""
  real_echo(text, is_error)
end

local function event(kind, button, x, y)
  local ev = ffi.new("CubEvent")
  ev.kind = kind
  ev.button = button or 0
  ev.x, ev.y = x or 0, y or 0
  ev.time_ms = core.sys.now()
  return ev
end

local result
local function ask(label)
  result = "unset"
  commands.run(function() result = minibuffer.read(label) end)
  return minibuffer.active()
end

-- outside a prompt a message outlives the next key
echo.show("plain")
H.keys("right")
H.eq(drawn, "plain")

-- during a prompt: not part of the input, point, prompt or history
local s = ask("Say")
H.eq(drawn, "", "opening a prompt clears the echo")
H.type("abc")
H.keys("C-b")
local point = s.view:point()
echo.show("hello")
H.eq(drawn, "hello")
H.eq(s.buf:text(), "abc")
H.eq(s.view:point(), point)
H.eq(s.label, "Say")
H.ok(buffer.get("*Messages*"):text():find("hello\n", 1, true), "logged")

-- neither a hover nor a timer is input
H.dispatch(event(core.EV.MOUSE_MOVE, 0, 3, 3))
H.dispatch(event(core.EV.TIMER))
H.eq(drawn, "hello")

H.keys("C-f")
H.eq(drawn, "", "gone at the next key")
H.eq(s.view:point(), 3, "and the key did its job")

echo.error("bad")
H.eq(drawn, "bad")
H.ok(echo.last_error)
H.type("d")
H.eq(drawn, "", "gone when the input changes")

-- a key that is undefined reports itself and the report goes with the next one
H.keys("f9")
H.ok(drawn:find("undefined", 1, true), drawn)
H.keys("left")
H.eq(drawn, "")

-- a button press is input too
echo.show("click away")
local m = core.ui.metrics()
H.dispatch(event(core.EV.MOUSE_DOWN, 1, m.fb_w - 1, m.fb_h - math.floor(m.echo_h / 2)))
H.dispatch(event(core.EV.MOUSE_UP, 1, m.fb_w - 1, m.fb_h - math.floor(m.echo_h / 2)))
H.eq(drawn, "")

-- nested prompts: each level shows messages and none survive the change of level
echo.show("outer note")
local inner = ask("Inner")
H.ok(inner ~= s and minibuffer.depth() == 2)
H.eq(drawn, "", "a nested prompt starts clean")
H.type("x")
echo.show("inner note")
H.eq(drawn, "inner note")
H.eq(inner.buf:text(), "x")
H.keys("left")
H.eq(drawn, "")
echo.show("inner again")
H.keys("escape")
H.eq(minibuffer.depth(), 1)
H.eq(drawn, "")
echo.show("back outside")
H.eq(drawn, "back outside")
H.eq(window.minibuffer_view(), s.view)
H.keys("enter")
H.eq(result, "abcd", "messages never reached the input")

-- history holds the input only
ask("Say")
H.keys("M-p")
H.eq(minibuffer.active().buf:text(), "abcd")
H.keys("escape")

core.ui.echo = real_echo
