-- editorconfig: .editorconfig globs and properties, .dir-locals.lua read as data, and both
-- applied to buffers on open and save-as.
jit.off()
local H = dofile("test/lua/helpers.lua")
local core = require "core"
local echo = require "echo"
local config = require "config"
local vars = require "vars"
local ec = require "editorconfig"

local dir = os.getenv("PWD") .. "/build/test_editorconfig_tmp"
local function sh(cmd) assert(os.execute(cmd .. " >/dev/null 2>&1") == 0, cmd) end
os.execute("rm -rf " .. dir)
sh("mkdir -p " .. dir .. "/sub/deeper " .. dir .. "/dl/sub")
config.autosave_idle_ms = 0
config.autosave_keystrokes = 0

local function spit(path, text)
  local f = assert(io.open(path, "wb"))
  f:write(text)
  f:close()
end
local function slurp(path)
  local f = assert(io.open(path, "rb"))
  local s = f:read("*a")
  f:close()
  return s
end
local function open(path)
  H.keys("C-x C-f")
  H.type("/" .. path)
  H.keys("enter")
  return H.buf()
end
local function local_of(buf, name) return vars.get(name, buf) end

---------------------------------------------------------------------------
-- globs
---------------------------------------------------------------------------

local function glob(pattern, path, want)
  H.eq(ec.matches(pattern, path), want, pattern .. " ~ " .. path)
end
glob("*", "a.c", true)
glob("*", "deep/a.c", true)
glob("*.c", "deep/a.c", true)
glob("*.c", "a.cc", false)
glob("a?c", "abc", true)
glob("a?c", "aéc", true)
glob("a?c", "abbc", false)
glob("lib/*.c", "lib/a.c", true)
glob("lib/*.c", "lib/x/a.c", false)
glob("lib/*.c", "other/lib/a.c", false)
glob("/top.c", "top.c", true)
glob("/top.c", "d/top.c", false)
glob("lib/**.c", "lib/x/y/a.c", true)
glob("lib/**/a.c", "lib/a.c", true)
glob("lib/**/a.c", "lib/x/y/a.c", true)
glob("**/a.c", "a.c", true)
glob("[ab].c", "a.c", true)
glob("[ab].c", "c.c", false)
glob("[!ab].c", "c.c", true)
glob("[a-c].h", "b.h", true)
glob("[a-c].h", "-.h", false)
glob("*.{js,ts}", "x.ts", true)
glob("*.{js,ts}", "x.rs", false)
glob("{a,b{c,d}}.x", "bd.x", true)
glob("{Makefile,*.mk}", "rules.mk", true)
glob("v{1..3}", "v2", true)
glob("v{1..3}", "v4", false)
glob("v{-2..2}", "v-1", true)
glob("{single}", "{single}", true)
glob("a.{b", "a.{b", true)
glob("a+(b).c", "a+(b).c", true)
glob("\\*.c", "*.c", true)
glob("\\*.c", "a.c", false)

---------------------------------------------------------------------------
-- applying .editorconfig
---------------------------------------------------------------------------

spit(dir .. "/.editorconfig", [[
; comment
root = true

[*]
indent_style = space
indent_size = 8
trim_trailing_whitespace = true
insert_final_newline = true

[*.go]
indent_style = tab
tab_width = 4

[*.win]
end_of_line = crlf

[*.unix]
END_OF_LINE = LF
]])
spit(dir .. "/sub/.editorconfig", "[*]\nindent_size = 3\n[*.keep]\nindent_size = unset\ntrim_trailing_whitespace = false\n")

spit(dir .. "/a.txt", "a  \nb")
local a = open(dir .. "/a.txt")
H.eq(local_of(a, "indent_width"), 8)
H.eq(local_of(a, "indent_with_tabs"), false)
H.eq(local_of(a, "tab_width"), 8, "tab_width defaults to indent_size")
H.keys("tab")
H.eq(H.text(), "        a  \nb", "the indent command uses it")
H.keys("C-x C-s")
H.eq(slurp(dir .. "/a.txt"), "        a\nb\n", "trimmed, final newline added")

-- the nearer file wins, root stops the search
local deeper = open(dir .. "/sub/deeper/x.txt")
H.eq(local_of(deeper, "indent_width"), 3)
H.eq(local_of(deeper, "trim_trailing_whitespace"), true)
local keep = open(dir .. "/sub/y.keep")
H.eq(local_of(keep, "trim_trailing_whitespace"), false)
H.eq(local_of(keep, "indent_width"), vars.get("indent_width", deeper.none), "unset leaves the default")

local go = open(dir .. "/main.go")
H.eq(local_of(go, "indent_with_tabs"), true)
H.eq(local_of(go, "tab_width"), 4)
H.eq(local_of(go, "indent_width"), 8, "the earlier section's indent_size stays")
H.keys("tab")
H.eq(H.text(), "\t")

spit(dir .. "/w.win", "one\ntwo\n")
local w = open(dir .. "/w.win")
H.ok(core.buf.crlf(w.id))
H.ok(not w:is_dirty())
H.type("!")
H.keys("C-x C-s")
H.eq(slurp(dir .. "/w.win"), "!one\r\ntwo\r\n")
spit(dir .. "/u.unix", "one\r\ntwo\r\n")
open(dir .. "/u.unix")
H.type("!")
H.keys("C-x C-s")
H.eq(slurp(dir .. "/u.unix"), "!one\ntwo\n")
-- mixed line endings are not turned into doubled carriage returns
spit(dir .. "/m.win", "one\r\ntwo\n")
open(dir .. "/m.win")
H.type("!")
H.keys("C-x C-s")
H.eq(slurp(dir .. "/m.win"), "!one\r\ntwo\n")

-- saving under a new name applies that name's settings, to that very save
spit(dir .. "/plain.txt", "p  \n")
local moved = open(dir .. "/plain.txt")
H.keys("C-x C-w")
for _ = 1, #dir + 20 do H.keys("backspace") end
H.type(dir .. "/moved.win")
H.keys("enter")
H.eq(echo.last, "Saved " .. dir .. "/moved.win")
H.eq(slurp(dir .. "/moved.win"), "p\r\n")
H.eq(local_of(moved, "indent_width"), 8)

-- a failed save-as leaves the old name's settings
H.keys("C-x C-w")
for _ = 1, #dir + 20 do H.keys("backspace") end
H.type(dir .. "/nowhere/x.go")
H.keys("enter")
H.ok(echo.last:find("^Save failed: "), echo.last)
H.eq(local_of(moved, "indent_with_tabs"), false)
H.ok(core.buf.crlf(moved.id))

-- another buffer's save uses its own settings
H.keys("C-e")
H.type("  ")
H.keys("C-x C-f")
H.keys("C-g")
open(dir .. "/sub/y.keep")
H.keys("C-x s")
H.type("!")
H.eq(slurp(dir .. "/moved.win"), "p\r\n", "trimmed by its own settings, not the current buffer's")

-- the variable turns it off
vars.set("editorconfig", false)
spit(dir .. "/off.go", "o  \n")
local off = open(dir .. "/off.go")
H.eq(local_of(off, "indent_with_tabs"), false)
H.eq(off.locals.indent_width, nil)
vars.set("editorconfig", true)

---------------------------------------------------------------------------
-- .dir-locals.lua is data
---------------------------------------------------------------------------

local data = ec.parse_data([==[
-- settings
return {
  indent_width = 4, ["ui.tab_width"] = 8; flag = true,
  --[[ a block
  comment ]]
  text = "a\tb\"\65", other = 'x', long = [[
line]], nested = { -1, 2.5, 0x10, 1e3, false, {} },
}
]==])
H.eq(data.indent_width, 4)
H.eq(data["ui.tab_width"], 8)
H.eq(data.flag, true)
H.eq(data.text, "a\tb\"A")
H.eq(data.other, "x")
H.eq(data.long, "line")
H.eq(table.concat({ unpack(data.nested, 1, 4) }, " "), "-1 2.5 16 1000")
H.eq(data.nested[5], false)
H.eq(next(data.nested[6]), nil)

local marker = dir .. "/ran"
local code = {
  "os.execute('touch " .. marker .. "')",
  "return os.execute('touch " .. marker .. "')",
  "{ indent_width = os.execute('touch " .. marker .. "') }",
  "{ indent_width = 1 + 1 }",
  "{ indent_width = 4 } os.execute('touch " .. marker .. "')",
  "{ x = function() end }",
  "{ x = y }",
  "{ x = nil }",
  "{ [os.time()] = 1 }",
  "{ x = 'a' .. 'b' }",
  "{ x = 1,, }",
  "x = 1",
  "{ x = 'unterminated }",
  string.rep("{", 200) .. string.rep("}", 200),
}
for _, text in ipairs(code) do
  local value, err = ec.parse_data(text)
  H.eq(value, nil, text)
  H.ok(type(err) == "string", text)
end
local _, _, line = ec.parse_data("{\n  a = 1,\n  b = f(),\n}")
H.eq(line, 3)

local errors = {}
local real_error = echo.error
echo.error = function(text) errors[#errors + 1] = text; real_error(text) end

local dl = dir .. "/dl"
spit(dl .. "/.editorconfig", "root = true\n[*.ec]\nindent_size = 6\n")
spit(dl .. "/.dir-locals.lua", [[{
  indent_width = 5,
  indent_with_tabs = true,
  autosave_idle_ms = 1,
  no_such_variable = true,
  word_char = "not a function",
}]])
local one = open(dl .. "/one.txt")
H.eq(local_of(one, "indent_width"), 5)
H.eq(local_of(one, "indent_with_tabs"), true)
H.eq(config.autosave_idle_ms, 0, "a global variable cannot be set from a directory")
H.eq(type(local_of(one, "word_char")), "function")
local file = dl .. "/.dir-locals.lua: "
H.eq(table.concat(errors, "\n"), table.concat({
  file .. "autosave_idle_ms is not a buffer-local variable",
  file .. "no_such_variable is not a buffer-local variable",
  file .. "word_char: expected function",
}, "\n"))
errors = {}
-- searched upwards, applied before .editorconfig, problems reported only once
local two = open(dl .. "/sub/two.ec")
H.eq(local_of(two, "indent_width"), 6, ".editorconfig wins")
H.eq(local_of(two, "indent_with_tabs"), true)
H.eq(#errors, 0)

spit(dl .. "/sub/.dir-locals.lua", "{ indent_width = os.execute('touch " .. marker .. "') }")
local three = open(dl .. "/sub/three.txt")
H.eq(three.locals.indent_width, nil, "a file with code is rejected as a whole")
H.eq(errors[1], dl .. "/sub/.dir-locals.lua:1: only data is allowed")
H.eq(io.open(marker), nil, "nothing was run")

vars.set("dir_locals", false)
local four = open(dl .. "/four.txt")
H.eq(four.locals.indent_width, nil)
vars.set("dir_locals", true)
echo.error = real_error

os.execute("rm -rf " .. dir)
