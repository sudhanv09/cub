-- marginalia: note formatting and the built-in annotators.
local H = dofile("test/lua/helpers.lua")
local core = require "core"
local buffer = require "buffer"
local commands = require "commands"
local echo = require "echo"
local edit = require "edit"
local keymap = require "keymap"
local marginalia = require "marginalia"
local prompt = require "prompt"
local vars = require "vars"

local function segments_text(segs)
  if not segs then return nil end
  local parts = {}
  for i = 1, #segs do parts[i] = segs[i].text end
  return table.concat(parts)
end

local function env_for(cols, full, buf)
  return { full = full or "", cols = cols, buf = buf or buffer.current() }
end

local function annotate(source, cand, cols, full, buf)
  return marginalia.annotate(source, cand, env_for(cols or 80, full, buf))
end

local function note(category, text, cols, full, buf)
  return segments_text(annotate({ category = category }, { text = text }, cols, full, buf))
end

local function pad(text, width, right)
  local spaces = string.rep(" ", math.max(0, width - core.text.width(text)))
  return right and (spaces .. text) or (text .. spaces)
end

local function trimmed(text)
  return (text:gsub(" +$", ""))
end

local function column_of(text, marker)
  local idx = text:find(marker, 1, true)
  H.ok(idx, "missing " .. marker .. " in " .. tostring(text))
  return core.text.width(text:sub(1, idx - 1))
end

---------------------------------------------------------------------------
-- Formatting
---------------------------------------------------------------------------

marginalia.register("t_fields", function(cand)
  if cand.text == "a" then
    return { { text = "1", width = 5, right = true }, { text = "doc a" } }
  end
  return { { text = "12345", width = 5 }, { text = "doc b" } }
end)

local fa, fb = note("t_fields", "a", 80), note("t_fields", "b", 80)
H.eq(fa, "    1  doc a")
H.eq(fb, "12345  doc b")
H.eq(core.text.width(fa:match("^(.-)doc")), core.text.width(fb:match("^(.-)doc")),
  "columns with a width line up")

marginalia.register("t_cut", function()
  return { { text = "abcdef", width = 4 } }
end)
H.eq(note("t_cut", "x", 80), "abc…", "a field is cut to its width")
H.eq(note("t_fields", "a", 3), "  …", "the whole note is cut to cols")

marginalia.register("t_trailing", function()
  return { { text = "x", width = 4 }, { text = "y", width = 3, right = true } }
end)
H.eq(note("t_trailing", "x", 80), "x       y", "right padding stays, trailing blanks are dropped")

marginalia.register("t_blank", function()
  return { { text = "x", width = 3 } }
end)
H.eq(note("t_blank", "x", 80), "x", "trailing blanks are dropped")

marginalia.register("t_empty", function() return { { text = "" } } end)
H.eq(note("t_empty", "x", 80), nil, "a blank note is no note")

marginalia.register("t_ctl", function()
  return { { text = "a\nb\tc\1d" } }
end)
local ctl = note("t_ctl", "x", 80)
H.eq(ctl, "a\\nb\\tc\\x01d", "newlines, tabs and controls are shown escaped")
H.ok(not ctl:find("[%z\1-\31\127]"), "no raw control character")

marginalia.register("t_utf", function()
  return { { text = "日本a" } }
end)
H.eq(note("t_utf", "x", 0), nil, "cols 0 leaves no note")
H.eq(note("t_utf", "x", 1), "…")
H.eq(note("t_utf", "x", 2), "…")
H.eq(note("t_utf", "x", 3), "日…", "a wide character is not split")
H.eq(note("t_utf", "x", 4), "日…")
H.eq(note("t_utf", "x", 5), "日本a")
H.eq(note("t_utf", "x", 1000), "日本a", "a very large cols cuts nothing")
for _, cols in ipairs { 0, 1, 2, 3, 4, 5 } do
  local text = note("t_utf", "x", cols)
  if text then H.ok(core.text.width(text) <= cols, "note width <= " .. cols) end
end

---------------------------------------------------------------------------
-- source.annotate and annotator errors
---------------------------------------------------------------------------

local custom = {
  category = "name",
  annotate = function(cand, env)
    return { { text = "custom:" .. env.full .. ":" .. env.cols }, { text = cand.text } }
  end,
}
H.eq(segments_text(annotate(custom, { text = "c" }, 80, "full")), "custom:full:80  c")
H.eq(note("name", "c", 80), nil, "category name has no annotator")

local replace = {
  category = "t_fields",
  annotate = function() return { { text = "override" } } end,
}
H.eq(segments_text(annotate(replace, { text = "a" }, 80, "full")), "override",
  "source.annotate replaces the category's annotator")

local errs = {}
local real_show = echo.show
echo.show = function(text, is_error)
  if is_error then errs[#errs + 1] = text end
  return real_show(text, is_error)
end
marginalia.register("t_err", function() error("boom") end)
H.eq(note("t_err", "a", 80), nil)
H.eq(note("t_err", "b", 80), nil)
H.eq(#errs, 1, "an annotator error is reported once per category")
H.ok(errs[1]:find("t_err", 1, true) and errs[1]:find("boom", 1, true), errs[1])

marginalia.register("t_err2", function() error("bang") end)
H.eq(note("t_err2", "a", 80), nil)
H.eq(#errs, 2, "another category reports its own error")
local bad_source = { category = "t_err3", annotate = function() error("custom boom") end }
H.eq(segments_text(annotate(bad_source, { text = "a" }, 80, "full")), nil)
H.eq(#errs, 3)
local no_category = { annotate = function() error("no category") end }
H.eq(segments_text(annotate(no_category, { text = "a" }, 80, "full")), nil)
H.eq(segments_text(annotate(no_category, { text = "b" }, 80, "full")), nil)
H.eq(#errs, 4, "errors are keyed by the annotator function")
echo.show = real_show

H.eq(vars.info("completion_annotations").default, true)
H.eq(vars.info("completion_annotations").type, "boolean")
H.eq(vars.info("completion_annotations").doc, "Show notes beside completion candidates.")
H.eq(note("t_fields", "a", 80), fa)
H.ok(vars.set("completion_annotations", false))
H.eq(note("t_fields", "a", 80), nil, "completion_annotations = false turns notes off")
H.ok(vars.set("completion_annotations", true))
H.eq(note("t_fields", "a", 80), fa)

---------------------------------------------------------------------------
-- Command annotator
---------------------------------------------------------------------------

commands.define("zz_marg_plain", function() end,
  "First sentence. Second sentence.\nA new line.")
commands.define("zz_marg_bare", function() end)
commands.define("zz_marg_line", function() end, "Just a line\nsecond line")
commands.define("zz_marg_nodoc", function() end)

keymap.bind(keymap.global, "M-0", "zz_marg_plain")
keymap.bind(keymap.global, "M-1", "zz_marg_plain")
keymap.bind(keymap.global, "C-c z", "zz_marg_plain")

local segs = annotate({ category = "command" }, { text = "zz_marg_plain" }, 80)
H.eq(segments_text(segs), pad("M-0, M-1", 16) .. "  First sentence. Second sentence.")
H.eq(segs[1].face, "completion_key", "key bindings use completion_key")
local no_keys = note("command", "zz_marg_line", 80)
H.eq(no_keys, pad("", 16) .. "  Just a line",
  "a doc without a sentence uses its first line; columns stay aligned without keys")
H.eq(column_of(note("command", "zz_marg_plain", 80), "First sentence."), 18,
  "the command doc column lines up with and without keys")
H.eq(column_of(no_keys, "Just a line"), 18)
H.eq(note("command", "zz_marg_bare", 80), nil,
  "a command without doc or binding has no note")

keymap.bind(keymap.global, "f1", "zz_marg_plain")
H.eq(note("command", "zz_marg_plain", 80), pad("f1, M-0", 16) .. "  First sentence. Second sentence.",
  "a shorter binding appears")
keymap.unbind(keymap.global, "f1")

local overlay = keymap.new()
keymap.bind(overlay, "f2", "zz_marg_plain")
keymap.push(overlay)
H.eq(note("command", "zz_marg_plain", 80),
  pad("M-0, M-1", 16) .. "  First sentence. Second sentence.",
  "bindings from an overlay are ignored")
keymap.pop(overlay)
H.eq(note("command", "zz_marg_plain", 80),
  pad("M-0, M-1", 16) .. "  First sentence. Second sentence.")

local orig_buf = buffer.current()
local prompt_result = "unset"
commands.run(function()
  prompt_result = prompt.read("P", { keys = { ["C-n"] = function() end } })
end)
H.ok(prompt.active(), "a real prompt is open")
local prompt_note = note("command", "next_line", 200, "next_line", orig_buf)
H.ok(prompt_note and prompt_note:find("C-n", 1, true),
  "next_line shows C-n from outside the prompt: " .. tostring(prompt_note))
H.keys("escape")
H.eq(prompt_result, nil)
H.eq(prompt.active(), false)

keymap.bind(keymap.global, "M-5", "zz_marg_nodoc")
H.eq(note("command", "zz_marg_nodoc", 80), "M-5", "a command without doc still shows keys")
keymap.unbind(keymap.global, "M-5")
keymap.unbind(keymap.global, "M-0")
keymap.unbind(keymap.global, "M-1")
keymap.unbind(keymap.global, "C-c z")

---------------------------------------------------------------------------
-- Variable annotator
---------------------------------------------------------------------------

vars.define("zz_marg_var", { default = "hello", doc = "A test variable." })
H.eq(note("variable", "zz_marg_var", 80), pad('"hello"', 26) .. "  A test variable.")
H.ok(vars.set("zz_marg_var", { a = 1, b = 2 }))
H.eq(note("variable", "zz_marg_var", 80), pad("{...}", 26) .. "  A test variable.",
  "tables are abbreviated")
local long = string.rep("x", 100)
H.ok(vars.set("zz_marg_var", long))
local long_note = note("variable", "zz_marg_var", 80)
H.ok(long_note:find("…", 1, true) and not long_note:find(long, 1, true),
  "a long string is shortened")
H.ok(core.text.width(long_note) <= 80)
H.ok(vars.set("zz_marg_var", nil))
H.eq(note("variable", "zz_marg_var", 80), pad("nil", 26) .. "  A test variable.")
H.ok(vars.set("zz_marg_var", false))
H.eq(note("variable", "zz_marg_var", 80), pad("false", 26) .. "  A test variable.")
H.ok(vars.set("zz_marg_var", "hello"))
H.eq(column_of(note("variable", "zz_marg_var", 80), "A test variable."), 28,
  "the variable doc column lines up")
H.eq(column_of(long_note, "A test variable."), 28)

vars.define("zz_marg_multidoc", { default = 1, doc = "One line\nTwo line." })
local multi = note("variable", "zz_marg_multidoc", 80)
H.eq(multi, pad("1", 26) .. "  One line", "the doc uses its first line")
H.ok(not multi:find("\n"))

vars.define("zz_marg_bufvar", { default = "global", buffer_local = true, doc = "Local value." })
local b1, b2 = buffer.new("zz_marg_b1"), buffer.new("zz_marg_b2")
H.ok(vars.set_local(b1, "zz_marg_bufvar", "local"))
H.eq(note("variable", "zz_marg_bufvar", 80, nil, b1), pad('"local"', 26) .. "  Local value.",
  "the buffer-local value in env.buf is shown")
H.eq(note("variable", "zz_marg_bufvar", 80, nil, b2), pad('"global"', 26) .. "  Local value.")
H.eq(column_of(note("variable", "zz_marg_bufvar", 80, nil, b2), "Local value."), 28)
H.eq(note("variable", "zz_marg_nope", 80), nil)

---------------------------------------------------------------------------
-- Buffer annotator
---------------------------------------------------------------------------

local dir = "build/t_marginalia_" .. tostring(os.time()) .. "_" .. tostring(math.random(100000, 999999))
H.ok(core.file.mkdir(dir))
local function write(path, text)
  local f = assert(io.open(path, "wb"))
  f:write(text)
  f:close()
end

write(dir .. "/sample.lua", "abc")
local abs_sample = buffer.normalize_path(dir .. "/sample.lua")
local pb = buffer.new("sample.lua", { path = abs_sample })
require("modes").set_major(pb, "lua-mode")
edit.insert(pb, 0, "hello")
-- Another suite in the same process may have moved HOME away from this path.
local home = os.getenv("HOME"):gsub("/+$", "")
local under_home = abs_sample:sub(1, #home + 1) == home .. "/"
local shown_path = under_home and "~" .. abs_sample:sub(#home + 1) or abs_sample
local function buffer_note(flags, size, mode, path)
  local text = pad(flags, 2) .. "  " .. pad(size, 7, true) .. "  " .. pad(mode, 18)
  if path then text = text .. "  " .. path end
  return trimmed(text)
end
H.eq(note("buffer", pb.name, 200), buffer_note("*", "5", "lua-mode", shown_path))

local nob = buffer.new("zz_marg_nopath")
edit.insert(nob, 0, "12345")
H.eq(note("buffer", nob.name, 80), buffer_note("*", "5", "fundamental-mode"),
  "a buffer without a path has no path field")

local rob = buffer.new("zz_marg_ro", { read_only = true })
H.eq(note("buffer", rob.name, 80), buffer_note("%", "0", "fundamental-mode"))
H.eq(note("buffer", "zz_marg_not_a_buffer", 80), nil)

write(dir .. "/sample2.lua", "abcd")
write(dir .. "/sample3.lua", "")
local pb2 = buffer.new("sample2.lua", { path = buffer.normalize_path(dir .. "/sample2.lua") })
local pb3 = buffer.new("sample3.lua", {
  path = buffer.normalize_path(dir .. "/sample3.lua"), read_only = true,
})
for _, buf in ipairs { pb, pb2, pb3 } do
  local path = "~" .. buf.path:sub(#home + 1)
  H.eq(column_of(note("buffer", buf.name, 300), path), 33,
    "the buffer path column lines up")
end

---------------------------------------------------------------------------
-- File annotator
---------------------------------------------------------------------------

local sub = dir .. "/sub"
H.ok(core.file.mkdir(sub))
local file_path = dir .. "/a.txt"
write(file_path, "hello")
H.ok(core.file.symlink("missing-target", dir .. "/broken"))

local st = core.file.stat(file_path)
local date = os.date(vars.get("dired_time_format"), math.floor(tonumber(st.mtime_ns) / 1e9))
local file_note = note("file", "a.txt", 80, file_path)
H.eq(file_note, pad("5", 7, true) .. "  " .. date)
H.eq(column_of(file_note, date), 9, "the file date column lines up")
local dst = core.file.stat(sub)
local dir_date = os.date(vars.get("dired_time_format"), math.floor(tonumber(dst.mtime_ns) / 1e9))
local dir_note = note("file", "sub", 80, sub)
H.eq(dir_note, pad("", 7, true) .. "  " .. dir_date, "a directory has a blank size and a date")
H.eq(column_of(dir_note, dir_date), 9, "the directory date column lines up")
H.eq(note("file", "broken", 80, dir .. "/broken"), nil, "a dangling symlink has no note")
H.eq(note("file", "missing", 80, dir .. "/missing"), nil, "a missing file has no note")

local abs_file = buffer.normalize_path(file_path)
local tilde = "~" .. abs_file:sub(#home + 1)
H.eq(note("file", "a.txt", 80, tilde), pad("5", 7, true) .. "  " .. date,
  "file paths are expanded from ~")

---------------------------------------------------------------------------
-- Time to annotate ten candidates of each built-in category
---------------------------------------------------------------------------

local function timed(fn, n)
  local start = core.sys.now()
  for i = 1, n do fn(i) end
  return core.sys.now() - start
end

local cnames = commands.list()
local t_commands = timed(function(i)
  local name = cnames[((i - 1) % #cnames) + 1]
  annotate({ category = "command" }, { text = name }, 80, name)
end, 10)

local vnames = vars.list()
local t_variables = timed(function(i)
  local name = vnames[((i - 1) % #vnames) + 1]
  annotate({ category = "variable" }, { text = name }, 80, name)
end, 10)

local extras = {}
while #buffer.list() < 12 do
  extras[#extras + 1] = buffer.new("zz_marg_extra" .. (#extras + 1))
end
local bnames = {}
for _, b in ipairs(buffer.list()) do
  if b.alive and b.name:sub(1, 1) ~= " " and #bnames < 10 then bnames[#bnames + 1] = b.name end
end
H.eq(#bnames, 10, "ten buffers for the timing run")
local t_buffers = timed(function(i)
  annotate({ category = "buffer" }, { text = bnames[i] }, 80, bnames[i])
end, 10)

local fpaths = {}
for i = 1, 10 do
  local path = dir .. "/f" .. i .. ".txt"
  write(path, string.rep("x", i))
  fpaths[i] = path
end
local t_files = timed(function(i)
  local path = fpaths[i]
  annotate({ category = "file" }, { text = path }, 80, path)
end, 10)

print(string.format("annotate 10 commands: %.3f ms", t_commands))
print(string.format("annotate 10 variables: %.3f ms", t_variables))
print(string.format("annotate 10 buffers: %.3f ms", t_buffers))
print(string.format("annotate 10 files: %.3f ms", t_files))

buffer.kill(b1)
buffer.kill(b2)
buffer.kill(pb)
buffer.kill(nob)
buffer.kill(rob)
buffer.kill(pb2)
buffer.kill(pb3)
for _, b in ipairs(extras) do buffer.kill(b) end
assert(os.execute("rm -rf '" .. dir .. "'") == 0)
