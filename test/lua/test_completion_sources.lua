-- completion_sources: built-in sources, substitution/expansion and file completion.
jit.off()
local H = dofile("test/lua/helpers.lua")
require("bindings").apply("emacs")
local core = require "core"
local ffi = core.ffi
local vars = require "vars"
local buffer = require "buffer"
local view = require "view"
local prompt = require "prompt"
local minibuffer = require "minibuffer"
local completion = require "completion"
local sources = require "completion_sources"

local function sh(cmd) assert(os.execute(cmd .. " >/dev/null 2>&1"), cmd) end
local function spit(path, text)
  local f = assert(io.open(path, "wb"))
  f:write(text)
  f:close()
end
local function join(a, b)
  if a:sub(-1) == "/" then return a .. b end
  return a .. "/" .. b
end
local function mkdirp(path) sh("mkdir -p '" .. path .. "'") end
local function match_all() return true end
local function has(list, value)
  for i = 1, #list do if list[i] == value then return true end end
  return false
end
local function candidate(result, text)
  for i = 1, #result.items do
    if result.items[i].text == text then return result.items[i] end
  end
  return nil
end
local function direct_candidate(cands, text)
  for i = 1, #cands do
    if cands[i].text == text then return cands[i] end
  end
  return nil
end
local function index_of(cands, text)
  for i = 1, #cands do
    if cands[i].text == text then return i end
  end
  return nil
end

local root = "build/test_completion_sources_tmp"
sh("rm -rf " .. root)
local cwd = os.getenv("PWD")
if not cwd or cwd == "" then
  local p = io.popen("pwd")
  cwd = p:read("*l")
  p:close()
end
local abs_root = join(cwd, root)
local abs_home = abs_root .. "/home"

pcall(ffi.cdef, "int setenv(const char *name, const char *value, int overwrite);")
pcall(ffi.cdef, "int unsetenv(const char *name);")
local old_home = os.getenv("HOME")
assert(ffi.C.setenv("HOME", abs_home, 1) == 0, "setenv HOME")

mkdirp(root .. "/subdir")
mkdirp(root .. "/targetdir")
mkdirp(root .. "/dir.o")
mkdirp(root .. "/dir with space")
mkdirp(root .. "/multi/foo_a")
mkdirp(root .. "/multi/foo_b")
mkdirp(root .. "/walk/lua/cmd")
mkdirp(root .. "/unreadable")
mkdirp(abs_home .. "/sub")

spit(root .. "/file.txt", "file\n")
spit(root .. "/.hidden", "hidden\n")
spit(root .. "/obj.o", "o")
spit(root .. "/lib.a", "a")
spit(root .. "/plug.so", "so")
spit(root .. "/code.elc", "elc")
spit(root .. "/mod.pyc", "pyc")
spit(root .. "/backup~", "bak")
spit(root .. "/with space.txt", "space\n")
spit(root .. "/caf\xc3\xa9.txt", "utf8\n")
spit(root .. "/na\xc3\xafve file.txt", "utf8 space\n")
spit(root .. "/subdir/inside.txt", "inside\n")
spit(root .. "/targetdir/target.txt", "target\n")
spit(root .. "/multi/foo_a/r_one.txt", "one\n")
spit(root .. "/multi/foo_b/r_two.txt", "two\n")
spit(root .. "/walk/lua/cmd/dired.lua", "-- dired\n")
spit(root .. "/unreadable/secret.txt", "secret\n")
spit(abs_home .. "/homefile.txt", "home\n")
spit(abs_home .. "/sub/home_sub.txt", "sub\n")
sh("ln -s targetdir '" .. root .. "/linkdir'")
sh("chmod 000 '" .. root .. "/unreadable'")

-- A small subsequence style stands in for completion.styles.partial until the real one lands.
completion.styles.partial = function(field, text)
  if #field == 0 then return true end
  local i = 1
  for j = 1, #text do
    if text:byte(j) == field:byte(i) then
      i = i + 1
      if i > #field then return true end
    end
  end
  return false
end

---------------------------------------------------------------------------
-- commands, variables, buffers, names
---------------------------------------------------------------------------

do
  local src = sources.commands()
  H.eq(src.category, "command")
  local r = completion.matches(src, "open_fil")
  H.ok(candidate(r, "open_file") ~= nil, "commands() completes command names")
  H.eq(completion.step(src, "open_fil"), "open_file")

  local vsrc = sources.variables()
  H.eq(vsrc.category, "variable")
  local vr = completion.matches(vsrc, "completion_ignore")
  H.ok(candidate(vr, "completion_ignored_extensions") ~= nil, "variables() completes variable names")
  local info = vars.info("completion_ignored_extensions")
  H.ok(info ~= nil and info.doc ~= nil and info.doc ~= "", "completion_ignored_extensions defined with doc")
  H.eq(info.default[1], ".o", "ignored extensions default")
  H.eq(info.default[6], "~", "ignored extensions default backup suffix")

  local b1 = buffer.new("zz_comp_alpha")
  local b2 = buffer.new("zz_comp_beta")
  local hidden = buffer.new(" zz_minibuf")
  local completions = buffer.new("*Completions*", { special = true })
  local bsrc = sources.buffers()
  H.eq(bsrc.category, "buffer")
  H.eq(#bsrc.styles, 3)
  H.eq(bsrc.styles[1], "basic")
  H.eq(bsrc.styles[2], "partial")
  H.eq(bsrc.styles[3], "substring")
  local br = completion.matches(bsrc, "zz_comp_")
  H.ok(candidate(br, "zz_comp_alpha") and candidate(br, "zz_comp_beta"), "buffers() lists live buffers")
  local raw = bsrc.candidates("", "", match_all)
  H.ok(direct_candidate(raw, "zz_comp_alpha") ~= nil, "buffers() includes normal buffers")
  H.eq(direct_candidate(raw, " zz_minibuf"), nil, "buffers() excludes minibuffer buffers")
  H.eq(direct_candidate(raw, "*Completions*"), nil, "buffers() excludes *Completions*")
  H.eq(bsrc.sort, "none", "buffers keep MRU order")
  H.eq(bsrc.preselect, "first", "buffers preselect the first candidate")

  -- most recently used first, current buffer last
  local prev = buffer.current()
  buffer.set_current(b1)
  local raw1 = bsrc.candidates("", "", match_all)
  H.ok(index_of(raw1, "zz_comp_beta") < index_of(raw1, "zz_comp_alpha"),
    "current buffer moves to the end of buffers()")
  buffer.set_current(b2)
  local raw2 = bsrc.candidates("", "", match_all)
  H.ok(index_of(raw2, "zz_comp_alpha") < index_of(raw2, "zz_comp_beta"),
    "MRU order is kept before the current buffer")
  local minibuf = buffer.new(" *zz_prompt_minibuf*", { special = true })
  buffer.set_current(minibuf)
  local raw3 = bsrc.candidates("", "", match_all)
  H.ok(index_of(raw3, "zz_comp_alpha") < index_of(raw3, "zz_comp_beta"),
    "the buffer a hidden minibuffer was opened from stays last")
  buffer.set_current(prev)
  buffer.kill(minibuf); buffer.kill(b1); buffer.kill(b2); buffer.kill(hidden); buffer.kill(completions)

  local nsrc = sources.names(function() return { "one.txt", "two.txt" } end)
  H.eq(nsrc.category, "name")
  local nr = completion.matches(nsrc, "tw")
  H.ok(candidate(nr, "two.txt") ~= nil, "names() lists fn() names")
  local unsorted = function() return { "b", "ccc", "a" } end
  local function order(src)
    local out = {}
    for i, c in ipairs(completion.matches(src, "").items) do out[i] = c.text end
    return table.concat(out, " ")
  end
  H.eq(order(sources.names(unsorted)), "a b ccc", "names() sorts alphabetically")
  H.eq(order(sources.names(unsorted, "none")), "b ccc a", "or keeps the order of fn()")
end

---------------------------------------------------------------------------
-- substitute and expand
---------------------------------------------------------------------------

do
  H.eq(sources.substitute("/a//etc"), "/etc")
  H.eq(sources.substitute("/a/~/x"), "~/x")
  H.eq(sources.substitute("/a/~"), "~")
  H.eq(sources.substitute("a//b"), "/b")
  H.eq(sources.substitute("/~/"), "~/")
  H.eq(sources.substitute("~"), "~")
  H.eq(sources.substitute("~user/x"), "~user/x")

  H.eq(sources.expand("~"), abs_home)
  H.eq(sources.expand("~/x"), abs_home .. "/x")
  H.eq(sources.expand("dir//etc/x"), "/etc/x")
  H.eq(sources.expand("~user/x"), "~user/x")
  H.eq(sources.expand("/~/x"), abs_home .. "/x")
end

local files = sources.files()
local dirs = sources.files({ dirs_only = true })

H.eq(files.sort, "alpha", "files sort alphabetically")
H.eq(files.preselect, nil, "files default preselect")
H.eq(files.styles, nil, "files use the default styles")
H.eq(sources.files({ preselect = "prompt" }).preselect, "prompt", "opts.preselect is passed through")

---------------------------------------------------------------------------
-- files(): substitution, tilde, root, empty input
---------------------------------------------------------------------------

do
  -- "~" and "/~" complete to "~/"
  H.eq(completion.step(files, "~"), "~/", "bare ~ completes to ~/")
  local tr = completion.matches(files, "~")
  H.eq(#tr.items, 1, "bare ~ has one candidate")
  H.eq(tr.items[1].text, "~/")
  H.eq(tr.items[1].prefix, "")
  H.eq(completion.step(files, "/~"), "~/", "/~ completes to ~/")

  -- "~/" lists $HOME and keeps the tilde in the input prefix
  local hr = completion.matches(files, "~/")
  H.ok(candidate(hr, "homefile.txt") ~= nil, "~/ lists HOME entries")
  H.ok(candidate(hr, "sub/") ~= nil, "~/ lists HOME subdirectories with slash")
  H.eq(candidate(hr, "homefile.txt").prefix, "~/", "~/ candidates keep tilde prefix")
  H.eq(completion.step(files, "~/homef"), "~/homefile.txt", "~/ completion keeps tilde")

  -- "/~/" is a shadow reset to HOME
  local sr = completion.matches(files, "/~/")
  H.ok(candidate(sr, "homefile.txt") ~= nil, "/~/ lists HOME entries")
  H.eq(candidate(sr, "homefile.txt").prefix, "~/", "/~/ candidates carry ~/ prefix")
  H.eq(completion.step(files, "/a/~/homef"), "~/homefile.txt", "shadowed home completes to ~/")

  -- shadowed absolute path carries the substituted prefix
  spit(root .. "/shadow_unique.txt", "shadow\n")
  local shadow = "/a//" .. abs_root .. "/shadow"
  local shr = completion.matches(files, shadow)
  local shc = candidate(shr, "shadow_unique.txt")
  H.ok(shc ~= nil, "shadowed absolute path lists entries")
  H.eq(shc.prefix, abs_root .. "/", "shadowed candidates carry the substituted prefix")
  H.eq(completion.step(files, shadow), abs_root .. "/shadow_unique.txt")

  -- "//" and root "/" list the root directory
  local rr = completion.matches(files, "//")
  H.ok(#rr.items > 0, "// lists root")
  H.eq(rr.items[1].prefix, "/", "// candidates carry / prefix")
  H.ok(candidate(rr, "tmp/") ~= nil or candidate(rr, "etc/") ~= nil, "// lists root directories")
  local root_r = completion.matches(files, "/")
  H.ok(candidate(root_r, "tmp/") ~= nil or candidate(root_r, "etc/") ~= nil, "/ lists root")

  -- empty input lists the current directory
  local cr = completion.matches(files, "")
  H.ok(#cr.items > 0, "empty input lists current directory")
  H.ok(candidate(cr, "lua/") ~= nil, "empty input lists cwd entries")
end

---------------------------------------------------------------------------
-- files(): hidden, symlinks, missing and unreadable directories
---------------------------------------------------------------------------

do
  local r = completion.matches(files, root .. "/")
  local hidden = candidate(r, ".hidden")
  H.ok(hidden ~= nil, "hidden files are listed by the directory walk")
  H.ok(candidate(completion.matches(files, root .. "/."), ".hidden") ~= nil, "hidden file matches dot prefix")

  -- symlink to a directory completes with a trailing slash
  local lstat = core.file.lstat(root .. "/linkdir")
  H.ok(lstat ~= nil and lstat.type == "symlink", "fixture linkdir is a symlink")
  local link = candidate(r, "linkdir/")
  H.ok(link ~= nil, "symlinked directory completes with trailing slash")
  H.eq(completion.step(files, root .. "/linkd"), root .. "/linkdir/")

  -- missing directory yields no candidates (and does not error)
  local missing = completion.matches(files, root .. "/zz_missing/")
  H.eq(#missing.items, 0, "missing directory yields no candidates")

  -- unreadable directory yields no candidates
  if core.file.list(root .. "/unreadable") == nil then
    local unreadable = completion.matches(files, root .. "/unreadable/")
    H.eq(#unreadable.items, 0, "unreadable directory yields no candidates")
  end
  sh("chmod 755 '" .. root .. "/unreadable'")
end

---------------------------------------------------------------------------
-- files(): component walk
---------------------------------------------------------------------------

do
  -- existing components are kept as typed, even when match rejects them
  local function custom_match(field, text)
    return (field == "c" and text == "cmd") or (field == "d.l" and text == "dired.lua")
  end
  local cands = files.candidates(root .. "/walk/lua/c/", "d.l", custom_match)
  H.eq(#cands, 1, "component walk yields one candidate")
  H.eq(cands[1].text, "dired.lua")
  H.eq(cands[1].prefix, root .. "/walk/lua/cmd/", "walk candidate prefix is the real directory")

  -- the fake partial style matches abbreviated directory components
  local input = root .. "/walk/l/c/d.l"
  local r = completion.matches(files, input)
  H.eq(r.style, "orderless", "component walk uses the default orderless style")
  local walked = candidate(r, "dired.lua")
  H.ok(walked ~= nil, "component walk finds dired.lua")
  H.eq(walked.prefix, root .. "/walk/lua/cmd/")
  H.eq(completion.step(files, input), root .. "/walk/lua/cmd/dired.lua")

  -- several matching directories each yield their candidates
  local multi = completion.matches(files, root .. "/multi/foo_/r")
  H.eq(#multi.items, 2, "component walk yields candidates from both directories")
  local set = { [root .. "/multi/foo_a/r_one.txt"] = true, [root .. "/multi/foo_b/r_two.txt"] = true }
  for i = 1, #multi.items do
    local c = multi.items[i]
    H.ok(set[c.prefix .. c.text], "multi-directory candidate path: " .. tostring(c.prefix .. c.text))
  end

  -- missing directory components use partial even when the last component is orderless
  local ow = completion.matches(files, root .. "/walk/l/c/red lua")
  H.eq(ow.style, "orderless", "last component matched by orderless")
  local owc = candidate(ow, "dired.lua")
  H.ok(owc ~= nil, "orderless walk finds dired.lua")
  H.eq(owc.prefix, root .. "/walk/lua/cmd/", "orderless walk resolves directories with partial")

  -- and when the last component is basic
  local basic_only = sources.files()
  basic_only.styles = { "basic" }
  local bw = completion.matches(basic_only, root .. "/walk/l/c/dired.lua")
  H.eq(bw.style, "basic", "last component matched by basic")
  local bwc = candidate(bw, "dired.lua")
  H.ok(bwc ~= nil, "basic walk finds dired.lua")
  H.eq(bwc.prefix, root .. "/walk/lua/cmd/", "basic walk resolves directories with partial")
end

---------------------------------------------------------------------------
-- files(): dirs_only, ignored extensions, spaces and UTF-8
---------------------------------------------------------------------------

do
  local r = completion.matches(dirs, root .. "/")
  H.ok(#r.items > 0, "dirs_only lists directories")
  for i = 1, #r.items do
    H.ok(r.items[i].text:sub(-1) == "/", "dirs_only returns directories only: " .. r.items[i].text)
  end
  H.ok(candidate(r, "subdir/") ~= nil, "dirs_only includes subdir/")
  H.ok(candidate(r, "linkdir/") ~= nil, "dirs_only includes symlink dir/")
  H.eq(candidate(r, "file.txt"), nil, "dirs_only excludes files")

  local cands = files.candidates(root .. "/", "", match_all)
  for _, name in ipairs({ "obj.o", "lib.a", "plug.so", "code.elc", "mod.pyc", "backup~" }) do
    local c = direct_candidate(cands, name)
    H.ok(c ~= nil and c.low == true, "ignored extension marked low: " .. name)
  end
  H.ok(direct_candidate(cands, "file.txt").low ~= true, "normal file is not low")
  H.ok(direct_candidate(cands, "dir.o/").low ~= true, "directory is never low")

  -- completion.matches drops low candidates when a normal one matches
  local listed = completion.matches(files, root .. "/")
  H.eq(candidate(listed, "obj.o"), nil, "low candidate dropped when normal matches")
  H.ok(candidate(listed, "file.txt") ~= nil, "normal candidate kept")

  -- the variable controls which suffixes are low
  local old_ignored = vars.get("completion_ignored_extensions")
  vars.set("completion_ignored_extensions", { ".txt" })
  local custom = files.candidates(root .. "/", "", match_all)
  H.eq(direct_candidate(custom, "file.txt").low, true, "variable suffix marks file.txt low")
  H.ok(direct_candidate(custom, "obj.o").low ~= true, "non-listed suffix normal")
  vars.set("completion_ignored_extensions", old_ignored)

  -- names with spaces and UTF-8 bytes
  H.eq(completion.step(files, root .. "/with space.t"), root .. "/with space.txt", "name with space completes")
  H.eq(completion.step(files, root .. "/caf\xc3\xa9"), root .. "/caf\xc3\xa9.txt", "UTF-8 name completes")
  H.eq(completion.step(files, root .. "/na\xc3\xafve"), root .. "/na\xc3\xafve file.txt", "UTF-8 name with space completes")
end

---------------------------------------------------------------------------
-- files(): exact foo/, ranking, and per-source caches
---------------------------------------------------------------------------

do
  mkdirp(root .. "/exact/foo")
  spit(root .. "/exact/foo.txt", "x\n")
  local exact = completion.matches(sources.files(), root .. "/exact/foo")
  H.eq(exact.items[1].text, "foo/", "field foo puts foo/ first")
  local ranked = completion.matches(sources.files(), root .. "/exact/foo",
    { [root .. "/exact/foo.txt"] = 10 })
  H.eq(ranked.items[1].text, "foo/", "foo/ stays first although foo.txt ranks higher")
  H.eq(ranked.items[2].text, "foo.txt", "ranked candidate follows the exact one")

  mkdirp(root .. "/case")
  spit(root .. "/case/README", "readme\n")
  spit(root .. "/case/reader.lua", "-- reader\n")
  spit(root .. "/case/area.txt", "area\n")
  local cr = completion.matches(sources.files(), root .. "/case/rea")
  H.eq(#cr.items, 3, "files default styles list all matches")
  H.eq(cr.items[1].text, "README", "README starts with rea ignoring case")
  H.eq(cr.items[2].text, "reader.lua", "reader.lua starts with rea")
  H.eq(cr.items[3].text, "area.txt", "area.txt comes after the starts-with matches")
end

do
  local orig_list = core.file.list
  local counts = {}
  core.file.list = function(path)
    counts[path] = (counts[path] or 0) + 1
    return orig_list(path)
  end
  local src = sources.files()
  local r1 = completion.matches(src, root .. "/")
  local r2 = completion.matches(src, root .. "/")
  local walked1 = completion.matches(src, root .. "/multi/foo_/r")
  local walked2 = completion.matches(src, root .. "/multi/foo_/r")
  core.file.list = orig_list
  H.ok(#r1.items > 0 and #r2.items == #r1.items, "same files source returns the same listing")
  H.ok(#walked1.items == 2 and #walked2.items == 2, "same files source walks the same directories")
  H.eq(counts[root .. "/"], 1, "root listed once across calls of one source")
  H.eq(counts["./" .. root .. "/multi"], 1, "missing component directory listed once")
  H.eq(counts["./" .. root .. "/multi/foo_a"], 1, "walk target foo_a listed once")
  H.eq(counts["./" .. root .. "/multi/foo_b"], 1, "walk target foo_b listed once")
  for path, n in pairs(counts) do
    H.eq(n, 1, "each directory listed once: " .. path)
  end
end

do
  local orig_stat = core.file.stat
  local file_path = root .. "/file.txt"
  local count = 0
  core.file.stat = function(path)
    if path == file_path then count = count + 1 end
    return orig_stat(path)
  end
  local src = sources.files()
  completion.matches(src, root .. "/nomatch")
  local before = count
  completion.matches(src, root .. "/file")
  local first = count
  completion.matches(src, root .. "/file")
  local second = count
  core.file.stat = orig_stat
  H.eq(before, 0, "entry is not stat'ed when its name does not match")
  H.eq(first, 1, "entry directory check runs when needed")
  H.eq(second, 1, "entry directory check is cached per source")
end

---------------------------------------------------------------------------
-- End to end: C-x C-f with ~/... and with a // path
---------------------------------------------------------------------------

local function clear_prompt()
  local s = minibuffer.active()
  assert(s, "minibuffer active")
  for _ = 1, #s.buf:text() do H.keys("backspace") end
end

do
  spit(abs_home .. "/opened_home.txt", "from home\n")
  H.keys("C-x C-f")
  H.ok(prompt.active(), "C-x C-f opens prompt")
  clear_prompt()
  H.eq(H.minibuffer(), "open: ")
  H.type("~/opened")
  H.keys("tab")
  H.eq(H.minibuffer(), "open: ~/opened_home.txt", "TAB completes under ~/")
  H.keys("enter")
  H.ok(not prompt.active(), "enter closes open prompt")
  local buf = H.buf()
  H.eq(buf.path, abs_home .. "/opened_home.txt", "~/ path expands to HOME")
  H.eq(H.text(), "from home\n", "content loaded from ~/ path")

  -- Fresh current buffer without a path for the // path test.
  local fresh = buffer.new("*comp_end_to_end*")
  view.current():set_buffer(fresh)
  buffer.set_current(fresh)

  spit(abs_root .. "/shadow_target.txt", "shadow\n")
  H.keys("C-x C-f")
  H.ok(prompt.active(), "C-x C-f opens prompt")
  clear_prompt()
  H.type("/x//" .. abs_root .. "/shadow_target.txt")
  H.keys("enter")
  H.ok(not prompt.active(), "enter closes second open prompt")
  buf = H.buf()
  H.eq(buf.path, abs_root .. "/shadow_target.txt", "// path expands to the real path")
  H.eq(H.text(), "shadow\n", "content loaded from // path")
end

-- cleanup
sh("chmod 755 '" .. root .. "/unreadable'")
os.execute("rm -rf '" .. root .. "'")
if old_home then
  ffi.C.setenv("HOME", old_home, 1)
else
  ffi.C.unsetenv("HOME")
end

-- A buffer path containing "//" is prefilled without it: accepting must not restart at "/".
do
  local prev = H.buf().path
  H.buf():set_path("/tmp//cub_dslash/f.txt")
  H.keys("C-x C-w")
  H.eq(H.minibuffer(), "save as: /tmp/cub_dslash/f.txt")
  H.keys("C-g C-x C-f")
  H.eq(H.minibuffer(), "open: /tmp/cub_dslash/")
  H.keys("C-g")
  H.buf():set_path(prev)
end
