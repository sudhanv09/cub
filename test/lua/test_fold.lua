-- Tests for lua/fold.lua: provider interface, built-in marker/delimiter/indent
-- providers, per-view independence, buffer switching, C-n/C-p skip, TAB indent,
-- C-s search reveal, edit tracking, and cleanup.
local H = dofile("test/lua/helpers.lua")
jit.off()

local fold = require "fold"
local vars = require "vars"
local buffer = require "buffer"
local view = require "view"
local keymap = require "keymap"
local edit = require "edit"
local core = require "core"

local function ranges_str(v)
  local list = fold.ranges(v or H.view())
  local parts = {}
  for i = 1, #list do
    parts[i] = list[i][1] .. "-" .. list[i][2]
  end
  return table.concat(parts, ",")
end

local function cur_line()
  return H.buf():byte_to_line(H.point())
end

-- Keybindings check (TAB must stay bound to indent).
H.eq(keymap.lookup("tab"), "indent", "TAB stays bound to indent")
H.eq(keymap.lookup("C-c f f"), "fold_toggle", "C-c f f bound to fold_toggle")
H.eq(keymap.lookup("C-c tab"), "fold_toggle", "C-c tab bound to fold_toggle")
H.eq(keymap.lookup("C-c f c"), "fold_close", "C-c f c bound to fold_close")
H.eq(keymap.lookup("C-c f o"), "fold_open", "C-c f o bound to fold_open")
H.eq(keymap.lookup("C-c f S-m"), "fold_close_all", "C-c f S-m bound to fold_close_all")
H.eq(keymap.lookup("C-c f S-r"), "fold_open_all", "C-c f S-r bound to fold_open_all")

-- Provider list includes built-in providers sorted by name.
local plist = fold.providers()
H.eq(table.concat(plist, ","), "delimiter,doc,indent,marker,treesit", "built-in providers registered")

-- 1. Indent provider: basic close/open/toggle, nested blocks, trailing blank line trim.
do
  local src = table.concat({
    "def foo():",     -- 0
    "  if True:",     -- 1
    "    a = 1",      -- 2
    "    b = 2",      -- 3
    "",               -- 4
    "  return a",     -- 5
    "",               -- 6
    "def bar():",     -- 7
    "  return 2",     -- 8
  }, "\n")
  H.set_text(src, 0)
  vars.set_local(H.buf(), "fold_provider", "indent")

  -- Close fold at line 0 (should trim trailing blank line 6, ending at line 5).
  H.keys("C-c f c")
  H.eq(ranges_str(), "0-5", "indent fold trims trailing blank line")
  H.eq(H.echo(), "Closed fold")

  -- Verify C3 sees the fold (visual_move down from line 0 lands on line 6).
  H.view():sync()
  local dst = core.ui.visual_move(H.view().id, 0, 1, -1)
  H.eq(H.buf():byte_to_line(dst), 6, "C3 visual_move skips closed fold 0-5")

  -- Open fold with C-c f o.
  H.keys("C-c f o")
  H.eq(ranges_str(), "", "C-c f o opens fold")
  H.eq(H.echo(), "Opened fold")

  -- Toggle with C-c f f and C-c tab.
  H.keys("C-c f f")
  H.eq(ranges_str(), "0-5", "C-c f f closes fold")
  H.keys("C-c tab")
  H.eq(ranges_str(), "", "C-c tab opens fold")

  -- Close inner fold at line 1 (if True: ... b = 2, trimming blank line 4).
  H.view():set_point(H.buf():line_to_byte(1))
  H.keys("C-c f c")
  H.eq(ranges_str(), "1-3", "nested indent fold closes innermost block")

  -- Close all top-level folds with C-c f S-m.
  H.keys("C-c f S-m")
  H.eq(ranges_str(), "0-5,7-8", "C-c f S-m closes all top-level indent folds")
  H.eq(H.echo(), "Closed 2 folds")

  -- Open all folds with C-c f S-r.
  H.keys("C-c f S-r")
  H.eq(ranges_str(), "", "C-c f S-r opens all folds")
  H.eq(H.echo(), "Opened all folds")

  -- TAB still indents!
  H.view():set_point(H.buf():line_to_byte(0))
  local before = H.buf():line_text(0)
  H.keys("tab")
  H.ok(H.buf():line_text(0) ~= before, "TAB still indents instead of folding")
  vars.set_local(H.buf(), "fold_provider", nil)
end

-- 2. Delimiter provider: multi-line { ... } skipping quotes containing braces.
do
  local src = table.concat({
    "fn main() {",            -- 0
    '  let s = "{";',         -- 1 (string with '{' must not disturb balance)
    "  let t = '\\'}';",      -- 2 (escaped quote + '}' must not close block)
    "  if ok {",              -- 3
    "    work();",            -- 4
    "  }",                    -- 5
    "}",                      -- 6
    "fn other() { return; }", -- 7 (single-line braces ignored)
    "fn tail() {",            -- 8
    "  x();",                 -- 9
    "}",                      -- 10
  }, "\n")
  H.set_text(src, 0)
  -- Default nil provider picks delimiter (20) over indent (10) when no markers exist.
  H.keys("C-c f S-m")
  H.eq(ranges_str(), "0-6,8-10", "delimiter provider skips quoted braces and single-line blocks")

  H.keys("C-c f S-r")
  -- Closing at inner line 4 picks inner block 3-5 and snaps point to header line 3.
  H.view():set_point(H.buf():line_to_byte(4))
  H.keys("C-c f c")
  H.eq(ranges_str(), "3-5", "delimiter closes innermost block covering point")
  H.eq(cur_line(), 3, "fold_close snaps point from inside fold to header line")
  H.keys("C-c f S-r")
end

-- 3. Marker provider: {{{ and }}} nested, priority over delimiter & indent.
do
  local src = table.concat({
    "-- {{{ outer",           -- 0
    "local t = {",            -- 1 (delimiter block ignored because marker has higher priority)
    "  -- {{{ inner",         -- 2
    "  a = 1,",               -- 3
    "  -- }}}",               -- 4
    "}",                      -- 5
    "-- same {{{ line }}}",   -- 6 (same-line pair ignored)
    "-- }}}",                 -- 7
    "-- {{{ second",          -- 8
    "local y = 2",            -- 9
    "-- }}}",                 -- 10
  }, "\n")
  H.set_text(src, 0)
  H.keys("C-c f S-m")
  H.eq(ranges_str(), "0-7,8-10", "marker provider takes priority over delimiter and indent")

  H.keys("C-c f S-r")
  H.view():set_point(H.buf():line_to_byte(2))
  H.keys("C-c f c")
  H.eq(ranges_str(), "2-4", "nested marker fold closes inner range")
  H.keys("C-c f S-r")
end

-- 4. Custom registered provider (both table spec and function form).
do
  fold.register_provider("custom_test", {
    priority = 100,
    range_at = function(buf, line)
      if line >= 1 and line <= 3 and buf:line_count() > 3 then
        return 1, 3
      end
      return nil
    end,
    all_ranges = function(buf)
      if buf:line_count() > 5 then return { { 1, 3 }, { 4, 5 } } end
      return {}
    end,
  })
  fold.register_provider("custom_fn", function(buf)
    if buf:line_count() > 2 then return { { 0, 2 } } end
    return {}
  end)
  H.set_text("a\nb\nc\nd\ne\nf", 0)
  vars.set_local(H.buf(), "fold_provider", "custom_test")
  H.keys("C-c f S-m")
  H.eq(ranges_str(), "1-3,4-5", "custom table provider used when selected")
  H.keys("C-c f S-r")

  vars.set_local(H.buf(), "fold_provider", "custom_fn")
  H.keys("C-c f S-m")
  H.eq(ranges_str(), "0-2", "custom function provider used when selected")
  H.keys("C-c f S-r")

  -- Lower priority/unselected: restore nil and set custom_test priority? Leave explicit check via local var.
  vars.set_local(H.buf(), "fold_provider", nil)
  -- Wait: custom_test has priority 100, so unregister by replacing with a nil-returning stub won't remove;
  -- instead select explicit built-in providers below (or check marker with local override).
  -- Actually verify custom_test wins at priority 100 over marker/delimiter/indent!
  H.set_text("-- {{{\na\nb\nc\nd\n-- }}}", 0)
  H.keys("C-c f c")
  H.eq(ranges_str(), "0-5", "marker still matches line 0 when custom_test returns nil")
  H.keys("C-c f S-r")
  H.view():set_point(H.buf():line_to_byte(1))
  H.keys("C-c f c")
  H.eq(ranges_str(), "1-3", "custom_test (priority 100) wins over marker on line 1")
  H.keys("C-c f S-r")
end

-- 5. C-n / C-p skip cleanly over closed folds (including consecutive folds and EOF fold).
do
  local src = table.concat({
    "header 0", -- 0
    "  body 1", -- 1
    "  body 2", -- 2
    "header 3", -- 3
    "  body 4", -- 4
    "  body 5", -- 5
    "after 6",  -- 6
    "tail 7",   -- 7
    "  body 8", -- 8
  }, "\n")
  H.set_text(src, 0)
  vars.set_local(H.buf(), "fold_provider", "indent")
  H.keys("C-c f S-m")
  H.eq(ranges_str(), "0-2,3-5,7-8", "all three indent folds closed")

  H.view():set_point(0)
  H.keys("C-n")
  H.eq(cur_line(), 3, "C-n skips closed fold 0-2 to line 3")
  H.keys("C-n")
  H.eq(cur_line(), 6, "C-n skips closed fold 3-5 to line 6")
  H.keys("C-n")
  H.eq(cur_line(), 7, "C-n moves to header line 7")
  H.keys("C-n")
  H.eq(cur_line(), 7, "C-n stays on EOF fold header line 7")

  H.keys("C-p")
  H.eq(cur_line(), 6, "C-p moves back to line 6")
  H.keys("C-p")
  H.eq(cur_line(), 3, "C-p skips closed fold 3-5 back to header line 3")
  H.keys("C-p")
  H.eq(cur_line(), 0, "C-p skips closed fold 0-2 back to header line 0")

  -- Folds must still be closed after C-n / C-p!
  H.eq(ranges_str(), "0-2,3-5,7-8", "C-n/C-p do not open closed folds")
  vars.set_local(H.buf(), "fold_provider", nil)
end

-- 6. C-s incremental search landing inside a closed fold opens it automatically.
do
  local src = table.concat({
    "func alpha() {",     -- 0
    "  local needle = 1", -- 1
    "  return needle",    -- 2
    "}",                  -- 3
    "func beta() {",      -- 4
    "  return 2",         -- 5
    "}",                  -- 6
  }, "\n")
  H.set_text(src, 0)
  vars.set_local(H.buf(), "fold_provider", "delimiter")
  H.keys("C-c f S-m")
  H.eq(ranges_str(), "0-3,4-6", "both delimiter folds closed before search")

  H.view():set_point(0)
  H.keys("C-s")
  H.type("needle")
  H.keys("enter")
  H.eq(cur_line(), 1, "C-s landed on line 1 inside fold")
  H.eq(ranges_str(), "4-6", "C-s opened fold 0-3 while keeping fold 4-6 closed")
  vars.set_local(H.buf(), "fold_provider", nil)
end

-- 7. Per-view independence (split window) & remembering folds across buffer switch.
do
  local src = table.concat({
    "fn one() {",  -- 0
    "  a();",      -- 1
    "}",           -- 2
    "fn two() {",  -- 3
    "  b();",      -- 4
    "}",           -- 5
  }, "\n")
  local buf_a = H.buf()
  H.set_text(src, 0)
  vars.set_local(buf_a, "fold_provider", "delimiter")
  local v1 = H.view()

  -- Split right -> switch to window 2 viewing the same buffer.
  H.keys("C-x 3 C-x o")
  local v2 = H.view()
  H.ok(v1 ~= v2, "split created a second view")

  -- Fold in v2; v1 must remain unfolded!
  H.keys("C-c f S-m")
  H.eq(ranges_str(v2), "0-2,3-5", "v2 has folds closed")
  H.eq(ranges_str(v1), "", "v1 stays independent and unfolded")

  -- Switch v2 to another buffer and back: folds for buf_a must be remembered!
  local buf_b = buffer.new("fold-other")
  edit.insert(buf_b, 0, "hello\nworld")
  v2:set_buffer(buf_b)
  H.eq(ranges_str(v2), "", "buf_b has no folds in v2")
  v2:set_buffer(buf_a)
  H.eq(ranges_str(v2), "0-2,3-5", "v2 remembers folds when switching back to buf_a")

  -- Delete window 2 (destroys v2) cleanly.
  H.keys("C-x 0")
  H.eq(ranges_str(v1), "", "v1 still unfolded after v2 destroyed")

  -- Clean up buf_b.
  buffer.kill(buf_b)
  vars.set_local(buf_a, "fold_provider", nil)
end

-- 8. Edit tracking: shift above fold, open on header/interior/closing edit, keep on edit after.
do
  local src = table.concat({
    "top",         -- 0
    "second",      -- 1
    "fn blk() {",  -- 2
    "  x = 1;",    -- 3
    "  y = 2;",    -- 4
    "}",           -- 5
    "after",       -- 6
  }, "\n")
  local buf = H.buf()
  H.set_text(src, 0)
  vars.set_local(buf, "fold_provider", "delimiter")
  H.view():set_point(buf:line_to_byte(2))
  H.keys("C-c f c")
  H.eq(ranges_str(), "2-5", "initial fold 2-5")

  -- Insert newline strictly above fold (line 0).
  edit.insert(buf, 0, "inserted\n")
  H.eq(ranges_str(), "3-6", "insert above shifts fold down by 1")

  -- Insert full line right at start of fold header (line 3).
  edit.insert(buf, buf:line_to_byte(3), "before_hdr\n")
  H.eq(ranges_str(), "4-7", "full-line insert at header BOL shifts fold down by 1")

  -- Delete full line above fold (line 0).
  edit.delete(buf, 0, buf:line_to_byte(1))
  H.eq(ranges_str(), "3-6", "full-line delete above shifts fold up by 1")

  -- Delete full line immediately before header (line 2).
  edit.delete(buf, buf:line_to_byte(2), buf:line_to_byte(3))
  H.eq(ranges_str(), "2-5", "full-line delete right before header shifts fold up by 1")

  -- Edit strictly after fold (line 6): fold untouched.
  edit.insert(buf, buf:line_to_byte(6), "!")
  H.eq(ranges_str(), "2-5", "edit after fold leaves it intact")

  -- Edit inside fold (line 3): opens/drops fold.
  edit.insert(buf, buf:line_to_byte(3), " ")
  H.eq(ranges_str(), "", "edit inside fold opens it")

  -- Edit on header line (line 2): opens/drops fold.
  H.view():set_point(buf:line_to_byte(2))
  H.keys("C-c f c")
  H.eq(ranges_str(), "2-5", "re-closed fold 2-5")
  edit.insert(buf, buf:line_to_byte(2), " ")
  H.eq(ranges_str(), "", "edit on header line opens fold")

  -- Edit on closing boundary line (line 5): opens/drops fold.
  H.view():set_point(buf:line_to_byte(2))
  H.keys("C-c f c")
  H.eq(ranges_str(), "2-5", "re-closed fold 2-5 again")
  edit.insert(buf, buf:line_to_byte(5), " ")
  H.eq(ranges_str(), "", "edit on closing boundary line opens fold")

  vars.set_local(buf, "fold_provider", nil)
end

-- 9. buffer_killed cleanup works cleanly without errors.
do
  local tmp = buffer.new("fold-kill-me")
  edit.insert(tmp, 0, "fn k() {\n  return 1;\n}")
  local v = H.view()
  local orig = v.buf
  v:set_buffer(tmp)
  fold.close(v, 0, 2)
  H.eq(ranges_str(v), "0-2", "fold set on temp buffer")
  buffer.kill(tmp)
  -- Ensure switching back to original buffer doesn't error or retain folds.
  if v.buf ~= orig then v:set_buffer(orig) end
  H.eq(ranges_str(v), "", "no stale folds on original buffer after kill")
end

-- 10. M7 & M8 & buffer-local tab_width (save/restore custom_test priority).
do
  -- Neutralize the priority-100 test providers from section 4 for built-in combination checks.
  fold.register_provider("custom_test", { priority = 100, all_ranges = function() return {} end })
  fold.register_provider("custom_fn", { priority = 0, all_ranges = function() return {} end })

  -- M8a: `} else {` stays visible when closing all folds.
  local src_else = table.concat({
    "fn main() {",   -- 0
    "}",             -- 1
    "if x {",        -- 2
    "  a",           -- 3
    "} else {",      -- 4
    "  b",           -- 5
    "}",             -- 6
    "rest",          -- 7
  }, "\n")
  H.set_text(src_else, 0)
  H.keys("C-c f S-m")
  H.eq(ranges_str(), "0-1,2-3,4-6", "M8a: if/else keeps '} else {' line visible")
  H.eq(fold.is_hidden(H.view(), 4), false, "M8a: line 4 '} else {' is not hidden")

  -- M8b: providers combine per range (Lua table + function; marker + C function).
  local src_lua = table.concat({
    "local t = {",   -- 0
    "  1,",          -- 1
    "}",             -- 2
    "function f()",  -- 3
    "  body()",      -- 4
    "  more()",      -- 5
    "end",           -- 6
  }, "\n")
  H.set_text(src_lua, 0)
  H.keys("C-c f S-m")
  H.eq(ranges_str(), "0-2,3-5", "M8b: Lua multi-line table does not suppress function fold")
  H.eq(fold.is_hidden(H.view(), 4), true, "M8b: Lua function body folded")
  H.keys("C-c f S-r")
  H.view():set_point(H.buf():line_to_byte(4))
  H.keys("C-c f c")
  H.eq(ranges_str(), "3-5", "M8b: fold_close inside Lua function works via indent fallback")

  local src_mixed = table.concat({
    "local t = {{{1,2}}}", -- 0 (single-line marker ignored)
    "{{{",                 -- 1
    "x",                   -- 2
    "}}}",                 -- 3
    "function f() {",      -- 4
    "  a;",                -- 5
    "}",                   -- 6
  }, "\n")
  H.set_text(src_mixed, 0)
  H.keys("C-c f S-m")
  H.eq(ranges_str(), "1-3,4-6", "M8b: marker pair does not suppress delimiter fold outside it")

  -- M8c & item 3: comments follow major mode comment_start (operators of other languages stay code).
  local modes = require "modes"
  modes.define_major("fold-py-test-mode", { comment_start = "#" })
  local orig_mode = H.buf().major_mode

  -- c3-mode (// and /* */): ignores // and /* */, does NOT treat -- or # as comments.
  modes.set_major(H.buf(), "c3-mode")
  local src_c = table.concat({
    "int f() {",           -- 0
    "  // closes }",       -- 1
    "  /* block } */",     -- 2
    "  /* multi",          -- 3
    "     } */",           -- 4
    "  x;",                -- 5
    "}",                   -- 6
    "int g() {",           -- 7
    "  z; // don't {",     -- 8
    "}",                   -- 9
  }, "\n")
  H.set_text(src_c, 0)
  H.keys("C-c f S-m")
  H.eq(ranges_str(), "0-6,7-9", "c3-mode skips // and /* */ comments")

  fold.open_all(H.view())
  H.set_text("void f(int n) {\n  while (n--) {\n    a();\n    b();\n  }\n}\n", 0)
  H.keys("C-c f S-m")
  H.eq(ranges_str(), "0-5", "c3-mode: while (n--) { is not treated as a Lua comment")
  fold.open_all(H.view())
  H.view():set_point(H.buf():line_to_byte(2))
  H.keys("C-c f c")
  H.eq(ranges_str(), "1-4", "c3-mode: inner while (n--) { } block folds cleanly")

  fold.open_all(H.view())
  H.set_text("int f() {\n  for (;i;--i) { x(); }\n  if (x) { y = --z; }\n  return 0;\n}\nint g() {\n  b();\n}\n", 0)
  H.keys("C-c f S-m")
  H.eq(ranges_str(), "0-4,5-7", "c3-mode: --i and --z do not swallow braces")

  -- lua-mode (-- and --[[ ]]): ignores Lua comments, does NOT treat # or // as comments.
  fold.open_all(H.view())
  modes.set_major(H.buf(), "lua-mode")
  local src_lua_c = table.concat({
    "local x = {",         -- 0
    "  -- don't }",        -- 1
    "  --[[ lua } ]]",     -- 2
    "  a = #list, b = {",  -- 3
    "    1,",              -- 4
    "  },",                -- 5
    "  c = 2,",            -- 6
    "}",                   -- 7
    "z = 1",               -- 8
  }, "\n")
  H.set_text(src_lua_c, 0)
  H.keys("C-c f S-m")
  H.eq(ranges_str(), "0-7", "lua-mode skips --/--[[ ]] and keeps #list as code")

  -- #-comment mode: ignores #, does NOT treat // or -- as comments.
  fold.open_all(H.view())
  modes.set_major(H.buf(), "fold-py-test-mode")
  local src_py = table.concat({
    "d = {",               -- 0
    "  # comment }",       -- 1
    "  a: n // 2, b: {",   -- 2
    "    1,",              -- 3
    "  },",                -- 4
    "}",                   -- 5
    "z = 1",               -- 6
  }, "\n")
  H.set_text(src_py, 0)
  H.keys("C-c f S-m")
  H.eq(ranges_str(), "0-5", "#-comment mode skips # and keeps // floor division as code")

  -- fundamental-mode (no comment_start): none of --, //, # swallow braces.
  fold.open_all(H.view())
  modes.set_major(H.buf(), orig_mode or "fundamental-mode")
  H.set_text("void f(int n) {\n  while (n--) {\n    a();\n    b();\n  }\n}\n", 0)
  H.keys("C-c f S-m")
  H.eq(ranges_str(), "0-5", "fundamental-mode does not treat -- as comment")
  fold.open_all(H.view())

  -- M7: revert drops folds across views.
  local path = os.tmpname()
  local function write_file(s)
    local f = io.open(path, "w")
    f:write(s)
    f:close()
  end
  write_file("fn a() {\n  x;\n  y;\n}\nfn b() {\n  z;\n}\n")
  local commands = require "commands"
  commands.run("open_file")
  H.keys("C-a C-k"); H.type(path); H.keys("enter")
  local rbuf, rv = H.buf(), H.view()
  H.keys("C-c f S-m")
  rv:sync()
  H.eq(ranges_str(rv), "0-3,4-6", "folds closed before revert")
  write_file("// new1\n// new2\nfn a() {\n  x;\n  y;\n}\nfn b() {\n  z;\n}\n")
  commands.run("revert")
  rv:sync()
  H.eq(ranges_str(rv), "", "M7: revert drops all folds on buffer")
  buffer.kill(rbuf)
  os.remove(path)

  -- Buffer-local tab_width in view:column / view:pos_at_column, C3 point_x, and indent folding.
  local buf = H.buf()
  local v = H.view()
  local cw = core.ui.metrics().char_w
  H.set_text("\ta\n    b\n", 1)
  vars.set_local(buf, "tab_width", 8)
  v:push()
  H.eq(v:column(1), 8, "view:column uses buffer-local tab_width=8")
  H.eq(v:pos_at_column(0, 8), 1, "view:pos_at_column uses buffer-local tab_width=8")
  H.eq(core.ui.point_x(v.id), 8 * cw, "C3 point_x uses buffer-local tab_width=8")
  vars.set_local(buf, "tab_width", 4)
  v:push()
  H.eq(v:column(1), 4, "view:column uses buffer-local tab_width=4")
  H.eq(v:pos_at_column(0, 4), 1, "view:pos_at_column uses buffer-local tab_width=4")
  H.eq(core.ui.point_x(v.id), 4 * cw, "C3 point_x uses buffer-local tab_width=4")
  v:set_point(0)

  -- With tab_width=8, "    b" (col 4) < "\ta" (col 8), so no indent fold from line 0 to 1.
  -- With tab_width=2, "\ta" (col 2) < "    b" (col 4), so line 0 folds 0-1.
  vars.set_local(buf, "fold_provider", "indent")
  vars.set_local(buf, "tab_width", 8)
  H.keys("C-c f S-m")
  H.eq(ranges_str(v), "", "indent fold respects buffer-local tab_width=8")
  vars.set_local(buf, "tab_width", 2)
  H.keys("C-c f S-m")
  H.eq(ranges_str(v), "0-1", "indent fold respects buffer-local tab_width=2")
  vars.set_local(buf, "tab_width", nil)
  vars.set_local(buf, "fold_provider", nil)
  fold.open_all(v)

  -- LOW 8: C-c f f / C-c f S-m ignore folds whose header is outside the narrowed part.
  local narrow = require "narrow"
  H.set_text("f() {\n  a1;\n  a2;\n  a3;\n  a4;\n}\n", 0)
  narrow.narrow(buf, buf:line_to_byte(1), buf:line_to_byte(4) + 5)
  v:set_point(buf:line_to_byte(2))
  H.keys("C-c f f")
  v:sync()
  H.eq(ranges_str(v), "", "C-c f f refuses fold whose header is outside narrow")
  H.eq(cur_line(), 2, "point stays on line 2 when fold header is outside narrow")
  H.keys("C-c f S-m")
  H.eq(ranges_str(v), "", "C-c f S-m refuses folds whose headers are outside narrow")
  narrow.widen(buf)

  -- An inner fold whose header IS inside the narrowed part still folds cleanly.
  H.set_text("outer() {\n  inner() {\n    x();\n    y();\n  }\n}\n", 0)
  narrow.narrow(buf, buf:line_to_byte(1), buf:line_to_byte(4) + 3)
  v:set_point(buf:line_to_byte(2))
  H.keys("C-c f f")
  v:sync()
  H.eq(ranges_str(v), "1-4", "inner fold with header inside narrow still folds")
  H.eq(cur_line(), 1, "point snaps to visible inner header line 1")
  fold.open_all(v)
  narrow.widen(buf)
end
