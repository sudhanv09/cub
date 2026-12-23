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

-- 7. Folds: which lines stay visible in each language, and no 50k node limit
local function visible_lines(b)
  local out = {}
  for line = 0, b:line_count() - 1 do
    if not fold.is_hidden(v, line) then out[#out + 1] = tostring(line) end
  end
  return table.concat(out, ",")
end

local function check_fold_cases(label, mode, text, cases)
  modes.set_major(buf, "fundamental-mode")
  set_text(buf, text)
  modes.set_major(buf, mode)
  if not buf.treesit_lang then
    print("SKIP fold " .. label .. ": grammar not found")
    return
  end
  H.ok(core.ts.parse_now(buf.id), "parse for fold " .. label)
  v:set_buffer(buf)
  buffer.set_current(buf)
  for _, c in ipairs(cases) do
    fold.open_all(v)
    v:set_point(buf:line_to_byte(c[1]))
    commands.run("fold_toggle")
    H.eq(visible_lines(buf), c[2], label .. " fold at line " .. c[1])
  end
  fold.open_all(v)
end

check_fold_cases("lua", "lua-mode",
  "local function f(a)\n  if a then\n    return a\n  end\nend\n",
  { { 0, "0,5" }, { 1, "0,1,4,5" } })
check_fold_cases("c3", "c3-mode",
  "fn void f()\n{\n  if (a) {\n    b();\n  }\n}\n/* one\n   two */\n",
  { { 0, "0,6,7,8" }, { 1, "0,1,6,7,8" }, { 2, "0,1,2,5,6,7,8" }, { 6, "0,1,2,3,4,5,6,8" } })
check_fold_cases("c3 declarations", "c3-mode",
  "struct Foo\n{\n    int x;\n}\nenum Bar\n{\n    A,\n    B\n}\nfn void f()\n{\n    int[3] arr = {\n        1,\n        2\n    };\n}\n",
  { { 0, "0,4,5,6,7,8,9,10,11,12,13,14,15,16" },
    { 4, "0,1,2,3,4,9,10,11,12,13,14,15,16" },
    { 9, "0,1,2,3,4,5,6,7,8,9,16" },
    { 11, "0,1,2,3,4,5,6,7,8,9,10,11,15,16" } })
check_fold_cases("c", "c-mode",
  "struct s {\n  int x;\n};\nint f(void)\n{\n  return 1;\n}\n",
  { { 0, "0,3,4,5,6,7" }, { 3, "0,1,2,3,7" } })
check_fold_cases("json", "json-mode",
  "{\n  \"a\": [\n    1,\n    2\n  ],\n  \"b\": {\n    \"c\": true\n  }\n}\n",
  { { 0, "0,9" }, { 1, "0,1,5,6,7,8,9" }, { 5, "0,1,2,3,4,5,8,9" } })
check_fold_cases("toml", "toml-mode",
  "[a]\nx = 1\ny = 2\n\n[b]\nz = 1\n",
  { { 0, "0,4,5,6" }, { 4, "0,1,2,3,4,6" } })
check_fold_cases("yaml", "yaml-mode",
  "a:\n  b: 1\n  c: 2\nd:\n  - e: 1\n    f: 2\n  - 3\ng: 4\n",
  { { 0, "0,3,4,5,6,7,8" }, { 3, "0,1,2,3,7,8" }, { 4, "0,1,2,3,4,6,7,8" } })
check_fold_cases("markdown", "markdown-mode",
  "# One\n\ntext a\n\n# Two\n\ntext b\n\n# Three\n",
  { { 0, "0,4,5,6,7,8,9" }, { 4, "0,1,2,3,4,8,9" } })
check_fold_cases("markdown fence", "markdown-mode",
  "```lua\nlocal x = 1\n```\n",
  { { 0, "0,3" } })
check_fold_cases("python", "python-mode",
  "def f():\n    if a:\n        b\n    c\n\nx = 1\n",
  { { 0, "0,4,5,6" }, { 1, "0,1,3,4,5,6" } })
check_fold_cases("rust", "rust-mode",
  "fn f() {\n    if a {\n        b();\n    }\n}\nstruct S {\n    x: i32,\n}\n",
  { { 0, "0,5,6,7,8" }, { 1, "0,1,4,5,6,7,8" }, { 5, "0,1,2,3,4,5,8" } })
check_fold_cases("go", "go-mode",
  "package main\n\nfunc f() {\n    if a {\n        b()\n    }\n}\ntype S struct {\n    X int\n}\n",
  { { 2, "0,1,2,7,8,9,10" }, { 7, "0,1,2,3,4,5,6,7,10" } })

local big_parts = {}
for i = 1, 6000 do
  big_parts[i] = "local function f" .. i .. "(a)\n  return { a + 1, a * 2 }\nend"
end
modes.set_major(buf, "fundamental-mode")
set_text(buf, table.concat(big_parts, "\n"))
modes.set_major(buf, "lua-mode")
if buf.treesit_lang then
  H.ok(core.ts.parse_now(buf.id), "parse big fold file")
  local ranges = core.ts.fold_ranges(buf.id)
  H.eq(#ranges, 6000, "all 6000 functions fold without a node limit")
  local last = 0
  for _, r in ipairs(ranges) do if r[1] > last then last = r[1] end end
  H.eq(last, 17997, "last fold starts at the last function")
end

-- 8. The screen driver completes pending parses before drawing and in dumps/shots
modes.set_major(buf, "lua-mode")
set_text(buf, "local x = 1\n")
-- deliberately no core.ts.parse_now: S.step must run the pending parse
S.step(16)
H.ok(core.ts.status_info(buf.id):find("tree: ready", 1, true), "S.step completes pending parse")
local step_dump = S.dump({ faces = true })
H.ok(step_dump:find(":" .. tostring(kw_id), 1, true), "S.step picture has syntax faces")
set_text(buf, "local y = 2\n")
local dump_pending = S.dump({ faces = true })
H.ok(core.ts.status_info(buf.id):find("tree: ready", 1, true), "S.dump completes pending parse")
H.ok(dump_pending:find(":" .. tostring(kw_id), 1, true), "S.dump picture has final faces")
local shot_path = os.tmpname()
os.remove(shot_path)
set_text(buf, "local z = 3\n")
S.shot(shot_path, { x = 0, y = 0, w = 64, h = 32 })
H.ok(core.ts.status_info(buf.id):find("tree: ready", 1, true), "S.shot completes pending parse")
os.remove(shot_path)

-- 9. Node motion matches 0.4.8 where the bracket scan was right, and the tree
-- adds statements/functions and ignores brackets inside strings and comments.
local function after_second_quote(src)
  local q = src:find('"', 1, true)
  return src:find('"', q + 1, true)
end
local function move_case(mode, marked, cmd, want, msg, want_error)
  local p = marked:find("|", 1, true) - 1
  local src = marked:gsub("|", "", 1)
  modes.set_major(buf, "fundamental-mode")
  set_text(buf, src)
  modes.set_major(buf, mode)
  if not buf.treesit_lang then
    print("SKIP motion " .. msg .. ": grammar not found")
    return
  end
  H.ok(core.ts.parse_now(buf.id), "parse for motion: " .. msg)
  v:set_buffer(buf)
  buffer.set_current(buf)
  v:set_point(p)
  echo.clear()
  commands.run(cmd)
  local expected = type(want) == "function" and want(src, p) or want
  H.eq(v:point(), expected, msg)
  if want_error then H.ok(echo.last:find(want_error, 1, true), msg .. " echoes error") end
end

move_case("lua-mode", "foo|bar(a, b)\nlocal x = 1\n", "forward_sexp", 6, "forward ends the current word")
move_case("lua-mode", "local foo|bar = 1\n", "forward_sexp", 12, "forward ends identifier after keyword")
move_case("lua-mode", "f(a, b|)\nlocal x = g(1)\n", "forward_sexp", 6,
  "forward at list end stays", "Unbalanced parentheses")
move_case("lua-mode", "f(a, |b)\nlocal x = g(1)\n", "forward_sexp", 6, "forward over next word")
move_case("lua-mode", "|f(a, b)\nlocal x = g(1)\n", "forward_sexp", 1, "forward before call starts with name")
move_case("lua-mode", "f|(a, b)\nlocal x = g(1)\n", "forward_sexp", 7, "forward over bracketed list")
move_case("lua-mode", "f(a, b)|\nlocal x = g(1)\n", "backward_sexp", 1, "backward over bracketed list")
move_case("lua-mode", "local s = \"one |two three\"\nlocal y = 2\n", "forward_sexp", after_second_quote,
  "forward from inside string goes past string")
move_case("lua-mode", "-- one |two three\nlocal y = 2\n", "forward_sexp",
  function(src) return src:find("two", 1, true) + 2 end, "forward inside comment stops at word end")
move_case("lua-mode", "f(|a, b)\n", "backward_sexp", 2, "backward after opener stays", "Unbalanced parentheses")
move_case("lua-mode", "|local x = f(a, b)\n", "forward_sexp",
  function(src) return src:find("\n", 1, true) - 1 end, "forward over whole statement")
move_case("lua-mode", "|local function f(a, b)\n  return 1\nend\n", "forward_sexp",
  function(src) return src:find("end", 1, true) + 2 end, "forward over whole function")
move_case("lua-mode", "local function f(a, b)\n  return 1\nend|\n", "backward_sexp", 0,
  "backward over whole function")
move_case("lua-mode", "f(a, g(b, |c))\n", "backward_up_list",
  function(src) return src:find("g(", 1, true) end, "up to nested list start")
move_case("lua-mode", "local x = f(a, |b)\n", "backward_up_list",
  function(src) return src:find("f(", 1, true) end, "up to call arguments start")
move_case("lua-mode", "if a then\n  |b()\nend\n", "backward_up_list", 0, "up to block statement start")
move_case("lua-mode", "|f(a, b)\n", "down_list", 2, "down into call arguments")
move_case("lua-mode", "|x = f(a, b)\n", "down_list", 6, "down into call arguments after assignment")
move_case("lua-mode", "|if a then\n  b()\nend\n", "down_list", 12, "down into block")
move_case("lua-mode", "|f(\n  a)\n", "down_list", 2, "down goes just inside opener")
move_case("json-mode", "[|1, 2]\n", "backward_up_list", 0, "up to array start")
move_case("json-mode", "{\"a\": [|1, 2]}\n", "backward_up_list",
  function(src) return src:find("[", 1, true) - 1 end, "up to nested array start")
move_case("c-mode", "int |main(void) { return 0; }\n", "forward_sexp", 8, "C forward ends identifier")
move_case("markdown-mode", "one |two three\nfour\n", "forward_sexp",
  function(src) return src:find("two", 1, true) + 2 end, "markdown forward ends word")
move_case("lua-mode", "local x = 1 -- (\nlocal y = f(a, |b)\n", "backward_up_list",
  function(src) return src:find("f(", 1, true) end, "up ignores bracket in comment")
move_case("lua-mode", "|local x = 1 -- (\nlocal y = f(a, b)\n", "down_list",
  function(src) return src:find("f(", 1, true) + 1 end, "down ignores bracket in comment")
move_case("lua-mode", "local x = \"(\" + |y\n", "backward_up_list",
  function(_, p) return p end, "up ignores bracket in string", "Unbalanced parentheses")

-- 10. contract_region restores only when buffer, text generation and the
-- expanded region are still the ones expand_region left.
modes.set_major(buf, "fundamental-mode")
set_text(buf, "local function foo(a)\n  return a\nend\n")
modes.set_major(buf, "lua-mode")
H.ok(core.ts.parse_now(buf.id), "parse for expand/contract")
v:set_buffer(buf)
buffer.set_current(buf)

local function expand_at(pos)
  v:set_point(pos)
  v.mark_active = false
  commands.run("expand_region")
  local pt, mk = v:point(), v:mark()
  return math.min(pt, mk), math.max(pt, mk)
end

local es, ee = expand_at(28)
commands.run("expand_region")
v:deactivate_mark()
v:set_point(es + 1)
commands.run("contract_region")
H.eq(v:point(), es + 1, "contract_region drops stack after the region changed")
H.eq(v.mark_active, false, "contract_region keeps mark inactive after mismatch")
commands.run("contract_region")
H.eq(v:point(), es + 1, "contract_region stays put after the stack was dropped")

local other = buffer.new("other-contract")
set_text(other, "abc\n")
v:set_buffer(other)
buffer.set_current(other)
v:set_point(1)
v.mark_active = false
v:set_buffer(buf)
buffer.set_current(buf)
es, ee = expand_at(28)
commands.run("expand_region")
v:set_buffer(other)
v:set_point(1)
commands.run("contract_region")
H.eq(v:point(), 1, "contract_region ignores another buffer")
H.eq(v.mark_active, false, "contract_region stays inactive in another buffer")
v:set_buffer(buf)
buffer.set_current(buf)

es, ee = expand_at(28)
edit.insert(buf, buf:len(), "\n")
commands.run("contract_region")
H.eq(v:point(), ee, "contract_region drops stack after an edit")
H.eq(v:mark(), es, "contract_region leaves mark after an edit")
H.ok(v.mark_active, "contract_region keeps mark active after edit mismatch")
