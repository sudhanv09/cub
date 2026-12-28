-- Grammar discovery: relative directories are ignored with one message, ~ is
-- expanded, and a grammar installed while cub runs is found on the next attach.
local H = dofile("test/lua/helpers.lua")
local core = require "core"
local buffer = require "buffer"
local treesit = require "treesit"
local vars = require "vars"
local echo = require "echo"

local ffi = core.ffi
pcall(ffi.cdef, "int setenv(const char *name, const char *value, int overwrite);")
pcall(ffi.cdef, "int unsetenv(const char *name);")

local function exists(path)
  local f = io.open(path, "rb")
  if not f then return false end
  f:close()
  return true
end

local orig_home = os.getenv("HOME")
local orig_xdg = os.getenv("XDG_DATA_HOME")
local orig_extra = os.getenv("CUB_GRAMMAR_DIR")
local src_dir = (orig_extra and orig_extra ~= "") and orig_extra
  or ((orig_home or "") .. "/.local/share/cub/grammars")
local src_c3 = src_dir .. "/libtree-sitter-c3.so"
if not exists(src_c3) then
  print("SKIP test_treesit_grammar: c3 grammar not found in " .. src_dir)
  return
end

local function setenv(k, v)
  if v == nil then
    ffi.C.unsetenv(k)
  else
    H.eq(ffi.C.setenv(k, v, 1), 0, "setenv " .. k)
  end
end

local tmp = os.tmpname()
os.remove(tmp)
local rel = ".cub_ts_rel_" .. tostring(math.random(1000000000))
assert(os.execute("mkdir -p '" .. tmp .. "/home/special' '" .. tmp .. "/xdg' '"
  .. tmp .. "/home2' '" .. tmp .. "/xdg2/cub/grammars' '" .. rel .. "'") == 0)
local function cleanup()
  setenv("HOME", orig_home)
  setenv("XDG_DATA_HOME", orig_xdg)
  vars.set("treesit_extra_load_path", orig_extra or "")
  os.execute("rm -rf '" .. tmp .. "' '" .. rel .. "'")
end

local buf = buffer.current()

-- Relative search directories are ignored with one message.
assert(os.execute("cp '" .. src_c3 .. "' '" .. rel .. "/libtree-sitter-c3.so'") == 0)
setenv("HOME", tmp .. "/home")
setenv("XDG_DATA_HOME", tmp .. "/xdg")
vars.set("treesit_extra_load_path", rel)
treesit.reset_warnings()
local shown = {}
local show = echo.show
echo.show = function(msg, ...)
  shown[#shown + 1] = tostring(msg)
  return show(msg, ...)
end
local ok = treesit.attach(buf, "c3")
echo.show = show
H.eq(ok, nil, "grammar in a relative directory is not loaded")
local warn_count = 0
for _, m in ipairs(shown) do
  if m:find("relative", 1, true) then warn_count = warn_count + 1 end
end
H.eq(warn_count, 1, "relative grammar directory warns once")
H.ok(echo.last:find("relative", 1, true), "relative grammar directory warning is shown")

-- ~ in treesit_extra_load_path is expanded.
assert(os.execute("cp '" .. src_c3 .. "' '" .. tmp .. "/home/special/libtree-sitter-c3.so'") == 0)
vars.set("treesit_extra_load_path", "~/special")
treesit.reset_warnings()
local ok_tilde = treesit.attach(buf, "c3")
H.ok(ok_tilde, "tilde in treesit_extra_load_path is expanded")
H.eq(buf.treesit_lang, "c3", "attached through expanded ~ path")
H.eq(core.ts.grammar_status("c3"), "ok", "c3 grammar is loaded")

-- A grammar installed after a failed attach is found on the next attach.
setenv("HOME", tmp .. "/home2")
setenv("XDG_DATA_HOME", tmp .. "/xdg2")
vars.set("treesit_extra_load_path", "")
treesit.reset_warnings()
H.eq(treesit.attach(buf, "later"), nil, "grammar is missing before install")
assert(os.execute("printf 'const void *tree_sitter_c3(void); const void *tree_sitter_later(void) { return tree_sitter_c3(); }' "
  .. "| cc -shared -fPIC -x c - -o '" .. tmp .. "/xdg2/cub/grammars/libtree-sitter-later.so' -Wl,-rpath,'" .. tmp
  .. "/home/special' -L'" .. tmp .. "/home/special' -ltree-sitter-c3") == 0)
treesit.reset_warnings()
H.ok(treesit.attach(buf, "later"), "grammar installed while cub runs is found on attach")
H.eq(buf.treesit_lang, "later", "attached to newly installed grammar")
H.eq(core.ts.grammar_status("later"), "ok", "newly installed grammar status is ok")

cleanup()
