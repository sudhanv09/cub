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

-- 4. Markdown with inline and fenced Lua code injections
local md_src = "# Heading\n\nSome **bold** and *italic* and `code`.\n\n```lua\nlocal x = 42\n```\n"
set_text(buf, md_src)
modes.set_major(buf, "markdown-mode")
if buf.treesit_lang then
  H.ok(core.ts.parse_now(buf.id), "markdown parse_now")
  v:sync()
  local md_dump = S.dump({ faces = true })
  local h_id = faces.id("heading")
  local code_id = faces.id("code")
  H.ok(md_dump:find(":" .. tostring(h_id), 1, true), "expected heading face in markdown dump:\n" .. md_dump)
  H.ok(md_dump:find(":" .. tostring(code_id), 1, true), "expected code face in markdown dump:\n" .. md_dump)
  -- Fenced Lua block gets Lua syntax_keyword face
  H.ok(md_dump:find(":" .. tostring(kw_id), 1, true), "expected injected Lua syntax_keyword in markdown dump:\n" .. md_dump)
  -- Heading row is scaled taller than normal 14px row
  local h_row = md_dump:match("row 0 line=1[^\n]*h=(%d+)")
  H.ok(h_row and tonumber(h_row) > 14, "expected scaled heading row height > 14, got " .. tostring(h_row))
else
  print("SKIP test_treesit: markdown grammar not found")
end

-- 5. Node movement (C-M-f/b/u/d), expand/contract region, treesit_inspect, fold provider
local commands = require "commands"
local fold = require "fold"
local fn_src = "local function foo(a, b)\n  local x = a + b\n  return x\nend\n"
set_text(buf, fn_src)
modes.set_major(buf, "lua-mode")
H.ok(core.ts.parse_now(buf.id), "lua fn parse")

-- expand_region / contract_region
v:set_point(fn_src:find("a + b", 1, true) - 1)
v.mark_active = false
commands.run("expand_region")
H.ok(v.mark_active, "expand_region activates mark")
local s1, e1 = math.min(v:point(), v:mark()), math.max(v:point(), v:mark())
H.ok(e1 > s1, "expand_region selects non-empty node")
commands.run("expand_region")
local s2, e2 = math.min(v:point(), v:mark()), math.max(v:point(), v:mark())
H.ok(s2 <= s1 and e2 >= e1 and (e2 - s2) > (e1 - s1), "second expand_region grows selection")
commands.run("contract_region")
local s3, e3 = math.min(v:point(), v:mark()), math.max(v:point(), v:mark())
H.eq(s3, s1, "contract_region restores start")
H.eq(e3, e1, "contract_region restores end")
commands.run("contract_region")
H.ok(not v.mark_active, "contract_region restores inactive mark")

-- node movement
v:set_point(0)
commands.run("forward_sexp")
H.ok(v:point() > 0, "forward_sexp moved forward")
local after_fwd = v:point()
commands.run("backward_sexp")
H.ok(v:point() < after_fwd, "backward_sexp moved backward")

v:set_point(fn_src:find("return", 1, true) - 1)
commands.run("backward_up_list")
H.ok(v:point() < fn_src:find("return", 1, true) - 1, "backward_up_list moved to enclosing node")
local up_pos = v:point()
commands.run("down_list")
H.ok(v:point() > up_pos, "down_list moved into child node")

-- fold provider
local has_ts_fold = false
for _, pname in ipairs(fold.providers()) do
  if pname == "treesit" then has_ts_fold = true end
end
H.ok(has_ts_fold, "treesit fold provider registered")
local franges = core.ts.fold_ranges(buf.id)
H.ok(#franges > 0, "treesit fold_ranges found multi-line function")
H.eq(franges[1][1], 0, "fold starts at line 0")
H.eq(franges[1][2], 3, "fold ends at line 3")

-- treesit_inspect
commands.run("treesit_inspect")
local ibuf = buffer.current()
H.eq(ibuf.name, "*Treesit*", "treesit_inspect opened *Treesit*")
local itext = ibuf:read(0, ibuf:len())
H.ok(itext:find("language: lua", 1, true), "inspect shows language")
H.ok(itext:find("node:", 1, true), "inspect shows node at point")
v:set_buffer(buf)
buffer.set_current(buf)

-- 6. Switching to fundamental-mode detaches
modes.set_major(buf, "lua-mode")
H.eq(buf.treesit_lang, "lua", "re-attached lua")
modes.set_major(buf, "fundamental-mode")
H.eq(buf.treesit_lang, nil, "detached on fundamental-mode")
v:sync()
local plain_dump = S.dump({ faces = true })
H.ok(not plain_dump:find("faces=%["), "no syntax faces after detach")
