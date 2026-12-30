-- terminal: a program in a buffer, typing into it, reading what it wrote.
local H = dofile("test/lua/helpers.lua")
local S = require("screen").open { width = 900, height = 600, font_px = 16 }
local buffer = require "buffer"
local commands = require "commands"
local core = require "core"
local echo = require "echo"
local kill = require "cmd.kill"
local proc = require "proc"
local terminal = require "terminal"
local vars = require "vars"
local view = require "view"
local window = require "window"

local shots = os.tmpname()
os.remove(shots)
assert(core.file.mkdir(shots, 448))

local function pump(ms)
  proc.wait({ running = true }, ms)
  S.step(16)
end

-- What the program has written, whatever state the terminal is in.
local function text(buf)
  local was = buf.terminal.typing
  if was then terminal.set_typing(buf, false) end
  S.step(0)
  local out = buf:text()
  if was then terminal.set_typing(buf, true) end
  return out
end

local function wait_for(buf, what)
  for _ = 1, 200 do
    if text(buf):find(what, 1, true) then return end
    pump(20)
  end
  error("no " .. what .. " in:\n" .. text(buf), 2)
end

local function open(script)
  local buf = assert(terminal.open { cmd = { "/bin/sh", "-c", script }, root = shots })
  S.step(16)
  return buf
end

local function close(buf)
  buffer.kill(buf)
  while #window.list() > 1 do window.delete(window.list()[2]) end
  S.step(16)
end

-- ---- keys: what the program gets

do
  local buf = open("stty raw -echo; printf 'ready:'; exec cat -vt")
  wait_for(buf, "ready:")
  local function sends(what, keys)
    local before = #text(buf)
    if keys then S.keys(keys) else S.type(what) end
    for _ = 1, 100 do
      if #text(buf) >= before + #what then break end
      pump(10)
    end
    H.eq(text(buf):sub(before + 1), what, "what " .. (keys or "typing") .. " sends")
  end
  vars.set("terminal.cub_keys", "") -- as meow does
  sends("hello World 42!")
  sends("^[", "escape")
  sends("^C", "C-c")
  sends("^X", "C-x")
  sends("^R", "C-r")
  sends("^@", "C-space")
  sends("^[b", "M-b")
  sends("^[x", "M-x")
  sends("^M", "enter")
  sends("^[[27;2;13~", "S-enter")
  sends("^[[A", "up")
  sends("^[[1;5C", "C-right")
  sends("^?", "backspace")
  sends("^I", "tab")
  sends("^[[Z", "S-tab")
  sends("^[OP", "f1")

  local before = #text(buf)
  S.type("\195\169")
  wait_for(buf, "M-CM-)") -- an e with an accent, as cat -v shows it
  H.eq(#text(buf), before + 6)

  -- The Kitty protocol, which agents and editors ask for.
  close(buf)
  buf = open("stty raw -echo; printf '\\033[>1uready:'; exec cat -vt")
  wait_for(buf, "ready:")
  sends("^[[13;2u", "S-enter")
  sends("^[[27u", "escape")
  sends("a")
  close(buf)

  -- Without meow C-x and M-x stay cub's.
  vars.set("terminal.cub_keys", "C-x M-x")
  buf = open("stty raw -echo; printf 'ready:'; exec cat -vt")
  wait_for(buf, "ready:")
  S.keys("C-x o")
  H.ok(buffer.current() ~= buf, "C-x o leaves the window")
  S.keys("C-x o")
  H.eq(buffer.current(), buf)
  S.type("o") -- the text of the o in C-x o, as a keyboard sends it
  sends("o") -- not the repeat key of C-x o
  close(buf)
end

-- ---- pasting

do
  local buf = open("stty raw -echo; printf 'ready:'; exec cat -vt")
  wait_for(buf, "ready:")
  kill.kill("one\ntwo")
  S.keys("C-S-v")
  wait_for(buf, "one^Mtwo")
  close(buf)
  buf = open("stty raw -echo; printf '\\033[?2004hready:'; exec cat -vt")
  wait_for(buf, "ready:")
  S.keys("C-S-v")
  wait_for(buf, "^[[200~one")
  wait_for(buf, "two^[[201~")
  S.keys("S-escape")
  commands.run("paste") -- p in meow
  for _ = 1, 50 do
    pump(10)
    if select(2, text(buf):gsub("200~", "")) == 2 then break end
  end
  H.eq(select(2, text(buf):gsub("200~", "")), 2, "pasting while reading goes to the program, too")
  close(buf)
end

-- ---- looks: reading shows exactly what typing showed

do
  local buf = open([[printf '\033[1;31mred bold\033[0m \033[44mblue\033[0m \033[4mline\033[0m \033[7minverse\033[0m \033[2mfaint\033[0m \344\275\240\345\245\275 \033[38;2;1;200;3mtrue\033[0m e\314\201 \033[9mgone\033[0m \342\225\255\342\224\200\342\225\256\342\224\202\342\226\210 end\n']]
    .. "; printf 'plain\\n\\033[42m   \\033[0m|\\n'; read x")
  wait_for(buf, "plain")
  local v = view.current()
  local rect = window.current().rect
  local box = { x = rect.x, y = rect.y, w = rect.w, h = rect.h - core.ui.metrics().mode_h }
  local function shot(name)
    window.select(window.list()[1]) -- the cursors differ, so without one
    S.step(16)
    S.shot(shots .. "/" .. name, box)
    window.select(window.list()[2])
  end
  shot("typing.png")
  S.keys("S-escape")
  H.eq(buf.terminal.typing, false)
  shot("reading.png")
  H.eq(S.diff(shots .. "/typing.png", shots .. "/reading.png").diff_pixels, 0, "no pixel moves")
  H.eq(buf:text():match("^[^\n]*"), "red bold blue line inverse faint \228\189\160\229\165\189 true e\204\129 gone \226\149\173\226\148\128\226\149\174\226\148\130\226\150\136 end")
  H.eq(v.buf, buf)
  close(buf)
end

-- ---- reading: following, holding still, scrollback

do
  vars.set("terminal.scrollback", 100)
  local buf = open("i=0; while read x; do n=0; while [ $n -lt $x ]; do i=$((i+1)); n=$((n+1)); echo line $i; done; done")
  local function write(n, last)
    core.proc.write(buf.terminal.process.handle, n .. "\n")
    wait_for(buf, "line " .. last .. "\n")
  end
  write(50, 50)
  local v = view.current()
  local rows = buf.terminal.rows
  S.keys("S-escape")
  H.eq(v:point(), buf.terminal.cursor)
  H.eq(v.scroll_line, buf:line_count() - rows)

  -- At the cursor it follows; elsewhere point stays on its line.
  write(5, 55)
  H.eq(v:point(), buf.terminal.cursor, "point stays at the cursor")
  H.eq(v.scroll_line, buf:line_count() - rows, "and the window at the end")
  local at = buf:text():find("line 30\n", 1, true) - 1
  v:set_point(at)
  S.step(16)
  local top = v.scroll_line
  write(5, 60)
  H.eq(buf:read(v:point(), 7), "line 30", "point stays on its line")
  H.eq(v.scroll_line, top, "and the window, too")

  -- A selection holds the text still; without it the text catches up.
  v:set_mark(v:point() + 4, true)
  local held = buf:text()
  core.proc.write(buf.terminal.process.handle, "5\n")
  pump(200)
  H.eq(buf:text(), held, "held while there is a selection")
  v:deactivate_mark()
  wait_for(buf, "line 65\n")

  -- Lines beyond the limit leave from the top, many at a time, and what is on point's line stays.
  local last = 65
  while buf:text():find("line 1\n", 1, true) do
    H.ok(last < 3000, "nothing leaves")
    local mine = "line " .. last .. "\n"
    v:set_point(buf:text():find(mine, 1, true) - 1)
    last = last + 60
    write(60, last)
    if buf:text():find(mine, 1, true) then
      H.eq(buf:read(v:point(), #mine), mine)
    else
      H.eq(v:point(), 0, "its line is gone: the oldest one there is")
    end
  end
  -- What is left is the same as read from the start.
  local kept = buf:text()
  local fresh = core.term.text(buf.terminal.id, true).text
  H.eq(kept, fresh)

  -- Read-only for cub's commands.
  H.eq(pcall(require("edit").insert, buf, 0, "x"), false)
  close(buf)
  vars.set("terminal.scrollback", 10000)
end

-- ---- copying leaves out the newlines that only wrap a line

do
  local long = ("abcdefghij"):rep(30)
  local buf = open("printf '%s\\nnext\\n' " .. long .. "; read x")
  wait_for(buf, "next")
  S.keys("S-escape")
  local v = view.current()
  H.ok(buf:line_bounds(0) == 0 and select(2, buf:line_bounds(0)) < 300, "it is wrapped")
  v:set_point(0)
  v:set_mark(buf:text():find("next", 1, true) + 3, true)
  commands.run("copy_region")
  H.eq(kill.newest(), long .. "\nnext")

  -- A narrower window wraps it anew.
  local lines = buf:line_count()
  v:deactivate_mark()
  window.split("right")
  window.layout()
  pump(100)
  H.ok(buf:line_count() > lines, "wrapped again")
  H.eq((buf:text():gsub("\n", ""):match("^%a+")), long .. "next")
  close(buf)
end

-- ---- full-screen programs, the mouse, unfinished frames

do
  local buf = open("stty raw -echo; echo before; printf '\\033[?1049h\\033[?1000h\\033[?1006hready:'; cat -v")
  wait_for(buf, "ready:")
  H.ok(not text(buf):find("before", 1, true), "only the alternate screen")
  local rect = window.current().rect
  local x, y = rect.x + 40, rect.y + 60
  S.click(x, y)
  wait_for(buf, "^[[<0;")
  H.eq(buf.terminal.typing, true, "the click was the program's")
  S.wheel(x, y, 1)
  wait_for(buf, "^[[<64;")
  close(buf)

  -- Without the program asking, a click changes nothing and a drag selects.
  buf = open("echo first; echo second; read x")
  wait_for(buf, "second")
  rect = window.current().rect
  S.click(rect.x + 40, rect.y + 60)
  H.eq(buf.terminal.typing, true)
  local m = core.ui.metrics()
  local left, line = rect.x + vars.get("ui.pad_x"), rect.y + vars.get("ui.pad_y") + math.floor(m.line_h / 2)
  S.drag(left, line, left + 5 * m.char_w, line)
  H.eq(buf.terminal.typing, false, "a drag reads")
  local a, b = view.current():selection()
  H.eq(buf:read(a, b - a), "first")
  close(buf)

  -- The wheel goes through the scrollback, and typing comes back from it.
  buf = open("seq 100; read x")
  wait_for(buf, "100")
  rect = window.current().rect
  S.wheel(rect.x + 40, rect.y + 60, 2)
  local info = core.term.info(buf.terminal.id)
  H.ok(info.top < info.total - info.rows, "scrolled back")
  H.eq(buf.terminal.typing, true)
  S.type("x")
  info = core.term.info(buf.terminal.id)
  H.eq(info.top, info.total - info.rows)
  close(buf)

  -- A frame that is never finished shows after a second.
  buf = open("printf 'old\\033[?2026h'; printf 'new'; read x")
  pump(300)
  H.eq(core.term.info(buf.terminal.id).held, true)
  pump(900)
  core.ui.redraw()
  S.step(16)
  H.eq(core.term.info(buf.terminal.id).held, false)
  close(buf)
end

-- ---- news

do
  local buf = open("printf '\\033]2;my title\\007'; read x; printf '\\007'; read x; printf '\\033]777;notify;Agent;needs you\\007'; read x; printf '\\033]52;c;aGVsbG8=\\007'; read x")
  for _ = 1, 100 do
    if buf.terminal.title then break end
    pump(10)
  end
  H.eq(buf.terminal.title, "my title")
  window.select(window.list()[1])
  local handle = buf.terminal.process.handle
  local function says(what)
    core.proc.write(handle, "\n")
    for _ = 1, 100 do
      if echo.last:find(what, 1, true) then return end
      pump(10)
    end
    error("echo says " .. echo.last)
  end
  says("rang the bell")
  says("Agent: needs you")
  core.proc.write(handle, "\n")
  for _ = 1, 100 do
    if core.sys.clip_get() == "hello" then break end
    pump(10)
  end
  H.eq(core.sys.clip_get(), "hello")
  close(buf)
end

-- ---- the end

do
  local buf = open("echo bye; exit 3")
  for _ = 1, 200 do
    if not buf.terminal.running then break end
    pump(10)
  end
  S.step(16)
  H.eq(buf.terminal.running, false)
  H.eq(buf.terminal.code, 3)
  H.eq(buf.terminal.typing, false)
  H.ok(buf:text():find("bye", 1, true) and buf:text():find("[ended with exit status 3]", 1, true), buf:text())
  commands.run("terminal_type")
  H.eq(buf.terminal.typing, false, "nobody is there to type to")
  close(buf)

  -- An interactive shell ignores TERM, but goes when its buffer is killed.
  buf = assert(terminal.open { cmd = { "/bin/bash", "--norc", "-i" }, root = shots })
  wait_for(buf, "$")
  H.eq(terminal.busy(), nil, "a waiting shell is not busy")
  S.type("sleep 100\n")
  S.keys("enter")
  for _ = 1, 100 do
    if terminal.busy() then break end
    pump(10)
  end
  H.eq(terminal.busy(), buf)
  local process = buf.terminal.process
  close(buf)
  H.ok(proc.wait(process, 1500), "the shell has ended")

  local none, message = terminal.open { cmd = { "/no/such/program" }, root = shots }
  H.eq(none, nil)
  H.ok(message:find("/no/such/program", 1, true), message)
  H.eq(#window.list(), 1, "no window is left behind")
end

-- ---- opening what the text names, and the questions before a running program ends

do
  local f = assert(io.open(shots .. "/some.txt", "w"))
  f:write("one\ntwo\nthree\n")
  f:close()
  local buf = open("echo 'error at some.txt:2:3: bad'; echo nothing.txt:1; read x; sleep 100")
  wait_for(buf, "nothing.txt")
  S.keys("S-escape")
  local v = view.current()
  v:set_point((buf:text():find("nothing", 1, true)))
  S.keys("enter")
  H.eq(buffer.current(), buf, "there is no such file")
  v:set_point((buf:text():find("me.txt", 1, true)))
  S.keys("enter")
  H.eq(buffer.current().path, shots .. "/some.txt")
  H.eq(view.current():point(), 6, "line 2, column 3")
  H.ok(#window.list() == 2, "the terminal is still there")
  buffer.kill(buffer.current())
  close(buf)

  buf = assert(terminal.open { cmd = { "/bin/bash", "--norc", "-i" }, root = shots })
  wait_for(buf, "$")
  S.type("sleep 100")
  S.keys("enter")
  for _ = 1, 100 do
    if terminal.busy() then break end
    pump(10)
  end
  for _, command in ipairs { "quit", "kill_buffer" } do
    commands.run(command)
    H.ok(require("prompt").active(), command .. " asks")
    S.keys("C-g")
    H.ok(buf.alive and buf.terminal.running, command .. " was not meant")
  end
  close(buf)
end

-- ---- C-c t

do
  vars.set("terminal.shell", "/bin/sh")
  local start = buffer.current()
  S.keys("C-c t")
  local buf = buffer.current()
  H.ok(buf.terminal, "a terminal opens")
  vars.set("terminal.cub_keys", "C-c")
  S.keys("C-c t")
  H.eq(buffer.current(), start, "and is put away")
  H.ok(buf.alive and buf.terminal.running, "but goes on")
  S.keys("C-c t")
  H.eq(buffer.current(), buf, "the same one comes back")
  vars.set("terminal.cub_keys", "C-x M-x")
  close(buf)
end

-- ---- new_terminal and project_open_terminal

do
  local one, two = shots .. "/one", shots .. "/two"
  for _, dir in ipairs { one, two } do
    assert(core.file.mkdir(dir, 448))
    assert(core.file.mkdir(dir .. "/.git", 448))
    local f = assert(io.open(dir .. "/code.txt", "w"))
    f:write("code\n")
    f:close()
  end
  one, two = core.file.realpath(one), core.file.realpath(two)
  local function visit(path)
    local buf = require("cmd.files").visit(path)
    window.set_buffer(window.current(), buf)
    return buf
  end
  local code = visit(one .. "/code.txt")
  local top = window.current()

  S.keys("C-c S-t")
  local first = buffer.current()
  H.eq(first.terminal.root, one, "new_terminal starts in the project")
  H.eq(#window.list(), 2)

  -- From a terminal: another one in its place, the code stays where it is.
  commands.run("new_terminal")
  local second = buffer.current()
  H.ok(second.terminal and second ~= first, "always another one")
  H.eq(second.terminal.root, one)
  H.ok(first.alive and first.terminal.running, "the first goes on")
  H.eq(#window.list(), 2)
  H.eq(top.view.buf, code, "the code is not covered")

  S.keys("C-x p t")
  H.eq(buffer.current(), second, "in the project's terminal there is nothing to do")
  commands.run("terminal")
  H.eq(#window.list(), 1, "hiding the second closes the window that the first opened")
  H.eq(buffer.current(), code)
  S.keys("C-x p t")
  H.eq(buffer.current(), second, "the one used last comes back")
  S.keys("C-x p t")
  H.eq(buffer.current(), second, "and is not hidden by the same key")

  -- One that cannot start leaves the terminal it was asked from.
  vars.set("terminal.shell", "/no/such/shell")
  commands.run("new_terminal")
  H.eq(buffer.current(), second, "a failed start changes nothing")
  H.eq(#window.list(), 2)
  vars.set("terminal.shell", "/bin/sh")
  commands.run("terminal")
  H.eq(buffer.current(), code, "nor how it is hidden")

  visit(two .. "/code.txt")
  S.keys("C-x p t")
  local other = buffer.current()
  H.eq(other.terminal.root, two, "another project gets its own")
  H.ok(other ~= first and other ~= second)

  -- Outside of projects it asks which one.
  commands.run("terminal")
  view.current():set_buffer(buffer.get("*scratch*"))
  buffer.set_current(buffer.get("*scratch*"))
  S.keys("C-x p t")
  H.ok(require("prompt").active(), "asks for the project")
  S.keys("C-g")
  H.eq(buffer.current().name, "*scratch*")

  close(first)
  close(second)
  close(other)
end

-- ---- meow, last as it stays

do
  cub.use("meow")
  S.step(16)
  local function state(buf)
    for _, name in ipairs { "normal", "insert", "motion" } do
      if cub.modes.is_minor_enabled(buf, "meow_" .. name .. "_mode") then return name end
    end
  end
  local buf = open("echo word1 word2; stty raw -echo; exec cat -vt")
  wait_for(buf, "word2")
  H.eq(state(buf), "insert")
  S.keys("escape")
  wait_for(buf, "^[")
  H.eq(state(buf), "insert", "Escape is the program's")
  S.keys("C-x")
  wait_for(buf, "^X")
  S.keys("S-escape")
  H.eq(state(buf), "normal")
  H.eq(buf.terminal.typing, false)
  view.current():set_point(0)
  S.keys("w")
  S.keys("y")
  H.eq(kill.newest(), "word1")
  S.keys("p")
  wait_for(buf, "^Xword1")
  S.keys("i")
  H.eq(state(buf), "insert")
  H.eq(buf.terminal.typing, true)
  close(buf)

  buf = open("exit 0")
  for _ = 1, 100 do
    if not buf.terminal.running then break end
    pump(10)
  end
  H.eq(state(buf), "normal", "the program has ended")
  S.keys("i")
  H.eq(state(buf), "normal")
  close(buf)
end

os.execute("rm -r '" .. shots .. "'")
