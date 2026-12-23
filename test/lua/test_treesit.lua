local H = dofile("test/lua/helpers.lua")
local core = require "core"
local buffer = require "buffer"
local view = require "view"
local modes = require "modes"
local treesit = require "treesit"
local screen = require "screen"
local faces = require "faces"

-- Point extra load path at CUB_GRAMMAR_DIR when set by the test harness.
local gdir = os.getenv("CUB_GRAMMAR_DIR")
if gdir and gdir ~= "" then
  cub.vars.set("treesit_extra_load_path", gdir)
end

local S = screen.open({ width = 640, height = 320, font_px = 14 })
local buf = buffer.current()
local v = view.current()

local edit = require "edit"
local function set_text(b, s)
  if b:len() > 0 then edit.delete(b, 0, b:len()) end
  if #s > 0 then edit.insert(b, 0, s) end
end

-- 1. Lua highlighting through syntax_* faces
local lua_src = 'local function greet(name)\n  -- comment\n  return "hello"\nend\n'
set_text(buf, lua_src)
modes.set_major(buf, "lua-mode")
if not buf.treesit_lang then
  print("SKIP test_treesit: lua grammar not found")
  return
end
H.ok(core.ts.parse_now(buf.id), "lua parse_now")
v:sync()
local dump = S.dump({ faces = true })
local kw_id = faces.id("syntax_keyword")
H.ok(dump:find("faces=%["), "expected syntax faces in Lua dump:\n" .. dump)
H.ok(dump:find(":" .. tostring(kw_id), 1, true), "expected syntax_keyword face in Lua dump")

-- 2. C3 highlighting (skip visibly if grammar missing)
local c3_src = 'fn int add(int x)\n{\n  return x + 1;\n}\n'
set_text(buf, c3_src)
modes.set_major(buf, "c3-mode")
if buf.treesit_lang then
  H.ok(core.ts.parse_now(buf.id), "c3 parse_now")
  v:sync()
  local c3_dump = S.dump({ faces = true })
  H.ok(c3_dump:find("faces=%["), "expected syntax faces in C3 dump:\n" .. c3_dump)
else
  print("SKIP test_treesit: c3 grammar not found")
end

-- 3. Missing grammar: quiet one-shot message, no error
treesit.reset_warnings()
local echo = require "echo"
local ok_m = treesit.attach(buf, "nonexistent_lang_050")
H.eq(ok_m, nil, "missing grammar returns nil")
H.ok(echo.last:find("not found", 1, true), "expected missing grammar message")
H.eq(buf.treesit_lang, nil, "detached after missing grammar")

-- 4. Switching to fundamental-mode detaches
modes.set_major(buf, "lua-mode")
H.eq(buf.treesit_lang, "lua", "re-attached lua")
modes.set_major(buf, "fundamental-mode")
H.eq(buf.treesit_lang, nil, "detached on fundamental-mode")
v:sync()
local plain_dump = S.dump({ faces = true })
H.ok(not plain_dump:find("faces=%["), "no syntax faces after detach")
