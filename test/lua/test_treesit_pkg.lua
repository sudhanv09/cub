-- The treesit package: installs a grammar from a local Git repository, "toy", which is JSON
-- under another name, as a language cub does not know.
local H = dofile("test/lua/helpers.lua")
local core = require "core"
local buffer, echo, faces, modes, proc = require "buffer", require "echo", require "faces", require "modes", require "proc"
local screen = require "screen"
local ffi = core.ffi
pcall(ffi.cdef, "int setenv(const char *name, const char *value, int overwrite);")
pcall(ffi.cdef, "int unsetenv(const char *name);")

local tmp = os.tmpname()
os.remove(tmp)
local function sh(script) H.eq(os.execute("cd '" .. tmp .. "' && { " .. script .. "\n} >/dev/null 2>&1"), 0, script) end
local function read(path)
  local f = io.open(tmp .. "/" .. path, "rb")
  if not f then return end
  local text = f:read("*a")
  f:close()
  return text
end
local function write(path, text)
  local f = assert(io.open(tmp .. "/" .. path, "wb"))
  f:write(text)
  f:close()
end

os.execute("mkdir '" .. tmp .. "'")
local cub_dir = buffer.normalize_path(".")
-- Before cub's own git and cc runs: nothing of the user's settings, and all output in tmp.
local saved = {}
for name, value in pairs {
  XDG_DATA_HOME = tmp .. "/data", GIT_CONFIG_GLOBAL = "/dev/null", GIT_CONFIG_NOSYSTEM = "1",
  GIT_AUTHOR_NAME = "t", GIT_AUTHOR_EMAIL = "t@t", GIT_COMMITTER_NAME = "t", GIT_COMMITTER_EMAIL = "t@t",
} do
  saved[name] = os.getenv(name) or false
  ffi.C.setenv(name, value, 1)
end
local function cleanup()
  for name, value in pairs(saved) do
    if value then ffi.C.setenv(name, value, 1) else ffi.C.unsetenv(name) end
  end
  os.execute("rm -rf '" .. tmp .. "'")
end

sh("mkdir -p toy/grammar/src toy/queries && cp -r '" .. cub_dir .. "/vendor/grammars/json/src/tree_sitter' toy/grammar/src/")
sh("sed 's/tree_sitter_json/tree_sitter_toy/' '" .. cub_dir .. "/vendor/grammars/json/src/parser.c' > toy/grammar/src/parser.c")
write("toy/queries/highlights.scm", [[
(number) @number
((string) @keyword (#match? @keyword "^[A-Z]"))
(no_such_node) @type
]])
sh("cd toy && git init -q && git add . && git commit -qm one && git tag v1")

package.preload["pkgs.treesit.needs"] = loadfile("pkgs/treesit/needs.lua")
local pkg = assert(loadfile("pkgs/treesit/init.lua"))()
local shown = {}
for _, name in ipairs { "show", "error" } do
  local original = echo[name]
  echo[name] = function(text, ...)
    shown[#shown + 1] = tostring(text)
    return original(text, ...)
  end
end
-- What it says while setting up and until every program has ended.
local function use(grammars)
  shown = {}
  pkg.setup({ name = "treesit" }, { grammars = grammars })
  H.ok(proc.wait(nil, 60000), "the builds ended")
  return table.concat(shown, "\n")
end
local function says(text, part) H.ok(text:find(part, 1, true), "expected " .. part .. " in: " .. text) end

local ok, err = pcall(function()
  local S = screen.open({ width = 640, height = 320, font_px = 14 })
  local buf, v = H.buf(), H.view()
  H.set_text('[12, "ab"]\n', 0)
  buf.path = tmp .. "/a.toy" -- open before the package is loaded, like a file on the command line
  modes.set_major(buf, "fundamental-mode")

  -- As the editor of a `git commit`: that repository is not touched.
  sh("mkdir work && cd work && git init -q && echo mine > file && git add file && git commit -qm mine && echo edited > file")
  ffi.C.setenv("GIT_DIR", tmp .. "/work/.git", 1)
  ffi.C.setenv("GIT_WORK_TREE", tmp .. "/work", 1)
  ffi.C.setenv("GIT_INDEX_FILE", tmp .. "/work/.git/index", 1)
  local toy = { url = tmp .. "/toy", rev = "v1", dir = "grammar", mode = { auto_mode = { "%.toy$" }, comment_start = "#" } }
  local said = use { toy = toy }
  for _, name in ipairs { "GIT_DIR", "GIT_WORK_TREE", "GIT_INDEX_FILE" } do ffi.C.unsetenv(name) end
  says(said, "installing toy")
  says(said, "installed toy")
  H.eq(read("work/file"), "edited\n", "the user's file")
  sh("cd work && test ! -e .git/FETCH_HEAD && test \"$(git log --format=%s)\" = mine")

  -- The open buffer gets its mode and colours, from the query of the repository.
  H.eq(buf.major_mode, "toy-mode", "mode of the open file")
  H.eq(modes.get_major("toy-mode").comment_start, "#", "fields of the mode")
  H.eq(buf.treesit_lang, "toy", "attached when the build was done")
  H.ok(core.ts.parse_now(buf.id), "parsed")
  v:sync()
  local dump = S.dump({ faces = true })
  H.ok(dump:find(":" .. faces.id("syntax_number"), 1, true), "number is coloured:\n" .. dump)
  H.ok(not dump:find(":" .. faces.id("syntax_keyword"), 1, true), "#match? cannot be tested, so no colour:\n" .. dump)

  -- Fenced code too.
  local md = buffer.new("fence.md")
  v:set_buffer(md)
  buffer.set_current(md)
  require("edit").insert(md, 0, "```toy\n12\n```\n")
  modes.set_major(md, "markdown-mode")
  H.ok(core.ts.parse_now(md.id), "Markdown parsed")
  v:sync()
  S.dump({ faces = true }) -- the draw finds the fence, then it is parsed
  while core.ts.has_pending() do core.ts.step(4000) end
  dump = S.dump({ faces = true })
  H.ok(dump:find(":" .. faces.id("syntax_number"), 1, true), "fenced code is coloured:\n" .. dump)

  -- Once per revision.
  H.eq(use { toy = toy }, "", "installed already")
  toy.rev = "v2"
  write("mine.scm", "(string) @string\n")
  toy.query = tmp .. "/mine.scm"
  sh("cd toy && git commit -q --allow-empty -m two && git tag v2")
  says(use { toy = toy }, "updated toy; restart cub")
  H.eq(read("data/cub/grammars/toy.rev"), "v2\n", "revision")
  H.eq(read("data/cub/grammars/toy.scm"), "(string) @string\n", "own query")

  -- A commit that is no longer the tip, by its hash.
  sh("cd toy && git rev-parse v1 > ../v1")
  toy.rev = read("v1"):match("%x+")
  says(use { toy = toy }, "updated toy")

  -- What is built in needs nothing; nor does it when nothing is asked for.
  H.eq(use { "lua", "markdown", "markdown_inline", "json", "toml", "yaml" }, "", "built in")
  H.eq(use(nil), "", "no list")

  -- Problems are told, and nothing half-done stays.
  says(use { "klingon" }, "does not know where to get klingon")
  says(use { klingon = {} }, "klingon needs a url")
  says(use { ["../x"] = { url = "x" } }, "not a grammar name")
  says(use { klingon = { url = tmp .. "/nowhere" } }, "klingon not installed: fatal:")
  says(use { klingon = { url = tmp .. "/toy" } }, "klingon not installed: no ./src/parser.c")
  ffi.C.setenv("CC", "no-such-compiler", 1)
  local no_cc = use { klingon = { url = tmp .. "/toy", dir = "grammar" } }
  ffi.C.unsetenv("CC")
  says(no_cc, "klingon not installed: ")
  says(no_cc, "no-such-compiler")
  sh("test -z \"$(ls data/cub/grammars | grep klingon)\"")
  -- The library has tree_sitter_toy only.
  says(use { klingon = { url = tmp .. "/toy", dir = "grammar" } }, "klingon was built, but cub cannot load it")
  H.eq(core.ts.grammar_status("klingon"), "symbol", "a library of another language")
end)
cleanup()
if not ok then error(err, 0) end
print("ok")
