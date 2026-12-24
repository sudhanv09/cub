-- The apheleia package, with small shell scripts as formatters.
local H = dofile("test/lua/helpers.lua")
local proc, timer, core = require "proc", require "timer", require "core"

local dir = "build/test_apheleia_tmp"
os.execute("rm -rf " .. dir .. " && mkdir -p " .. dir)

package.preload["pkgs.apheleia.needs"] = loadfile("pkgs/apheleia/needs.lua")
local M = assert(loadfile("pkgs/apheleia/init.lua"))()
package.preload["pkgs.apheleia"] = function() return M end

-- "tidy": one space between words, none at the ends, blank lines go. "!" is an error.
local TIDY = [[
t=$(cat; echo x); t=${t%x}
case "$t" in *!*) echo "1:1: unexpected !" >&2; exit 3;; esac
printf %s "$t" | sed -E 's/[ \t]+/ /g; s/^ //; s/ $//; /^$/d']]
H.ok(cub.use("apheleia", {
  idle_ms = 500,
  formatters = {
    tidy = { "sh", "-c", TIDY, "{file}" },
    name = { "sh", "-c", "cat >/dev/null; printf %s \"$0\"", "{file}" },
    none = { "no-such-formatter-here" },
    empty = { "true" },
    off = false,
  },
}), "apheleia loads")

local function read(path)
  local f = assert(io.open(path, "rb"))
  local text = f:read("*a")
  f:close()
  return text
end
local function open(name, text)
  local f = assert(io.open(dir .. "/" .. name, "wb"))
  f:write(text)
  f:close()
  local buf = assert(require("cmd.files").visit(dir .. "/" .. name))
  return buf
end
local function finish() H.ok(proc.wait(nil, 5000), "the formatter ended") end
local function idle()
  timer.fire(core.sys.now() + 500)
  finish()
end
local v = H.view()

-- On save: saved at once, then formatted and saved again.
local buf = open("a.tidy", "one   two\n")
v:set_point(4)
H.type("X")
cub.commands.run("save")
H.eq(read(dir .. "/a.tidy"), "one X  two\n", "saved before the formatter is done")
finish()
H.eq(H.text(), "one X two\n", "formatted")
H.eq(read(dir .. "/a.tidy"), "one X two\n", "and saved")
H.eq(buf:is_dirty(), false, "nothing left to save")
H.eq(H.point(), 5, "point is still after X")
cub.commands.run("undo")
H.eq(H.text(), "one X  two\n", "formatting is one undo step")
idle()
H.eq(H.text(), "one X  two\n", "and an undo is not formatted away again")

-- Typing while it runs: the newer text wins.
H.set_text("a   b\n", 0)
cub.commands.run("save")
H.type("z")
finish()
H.eq(H.text(), "za   b\n", "the result came too late")
H.eq(read(dir .. "/a.tidy"), "a   b\n", "the file is what was saved")

-- On idle: nothing on the line being typed in, everything once point is elsewhere.
timer.fire(core.sys.now() + 100000)
finish()
H.set_text("a   b\nc   d\n", 5)
H.type(" ")
idle()
H.eq(H.text(), "a   b \nc   d\n", "the space just typed stays")
v:set_point(H.buf():len())
H.type("e")
idle()
H.eq(H.text(), "a b\nc d\ne", "all lines but point's")
H.eq(H.buf():is_dirty(), true, "idle does not save")
H.eq(H.point(), 9, "point has moved along")
cub.commands.run("undo")
H.eq(H.text(), "a   b \nc   d\ne", "one step")

-- Point keeps its character through moved and joined lines, in every window.
H.set_text("aa    bb\n\n\n   cc   dd\n", 19)
cub.commands.run("split_window_below")
local other = cub.window.list()[2].view
other:set_point(6)
H.eq(H.buf():read(19, 1), "d", "point is on dd")
cub.commands.run("format_buffer")
finish()
H.eq(H.text(), "aa bb\ncc dd\n", "blank lines are gone")
H.eq(H.buf():read(H.point(), 2), "dd", "point is on dd still")
H.eq(H.buf():read(other:point(), 2), "bb", "the other window's too")
cub.commands.run("delete_other_windows")

H.set_text("a (\n\n   b\n", 8)
cub.commands.run("format_buffer")
finish()
H.eq(H.text(), "a (\nb\n", "b moved to another line")
H.eq(H.point(), 4, "point in front of b stays there")

-- Mistakes in the text, and in the setup.
H.set_text("a   b !\n", 0)
cub.commands.run("save")
finish()
H.eq(H.text(), "a   b !\n", "an error changes nothing")
H.ok(cub.echo.last:find("unexpected !", 1, true), "and is shown")
cub.echo.show("")
H.type("x")
idle()
H.eq(cub.echo.last, "", "but not on idle, where text is often unfinished")

open("b.empty", "text\n")
cub.commands.run("save")
finish()
H.eq(H.text(), "text\n", "an empty answer is not believed")
open("c.none", "text\n")
cub.commands.run("save")
timer.fire()
H.ok(cub.echo.last:find("no-such-formatter-here", 1, true), "a formatter that is missing")
open("d.off", "a   b\n")
cub.commands.run("format_buffer")
H.eq(cub.echo.last, "No formatter for this buffer", "false turns one off")
open("e e.name", "text\n")
cub.commands.run("format_buffer")
finish()
H.ok(H.text():find("e e.name", 1, true), "{file} is one argument, spaces and all")

-- Off, and a buffer killed while its formatter runs.
cub.commands.run("apheleia_mode")
buf = open("f.tidy", "a   b\n")
cub.commands.run("save")
H.eq(M.busy(buf), false, "nothing runs while it is off")
cub.commands.run("apheleia_mode")
cub.commands.run("save")
H.eq(M.busy(buf), true, "and again")
cub.commands.run("kill_buffer")
finish()

os.execute("rm -rf " .. dir)
