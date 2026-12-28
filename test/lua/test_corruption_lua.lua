-- Regression tests for Lua-side corruption, parser, and state-safety bugs.
local H = dofile("test/lua/helpers.lua")

local buffer = require "buffer"
local commands = require "commands"
local core = require "core"
local decor = require "decor"
local doc = require "doc"
local echo = require "echo"
local edit = require "edit"
local fold = require "fold"
local hooks = require "hooks"
local json = require "json"
local keymap = require "keymap"
local lsp = require "lsp"
local minibuffer = require "minibuffer"
local modes = require "modes"
local narrow = require "narrow"
local proc = require "proc"
local timer = require "timer"
local undo = require "undo"
local vars = require "vars"
local view = require "view"
local window = require "window"

require "cmd.doc_edit"
require "cmd.doc_table"
require "cmd.org_todo"
require "cmd.org_refile"
require "cmd.org_agenda"
require "cmd.notes"
require "cmd.vcs_marks"
require "cmd.dired_tools"

local function fresh_buf(name, mode, text, pt)
  local b = buffer.new(name)
  window.set_buffer(window.current(), b)
  if mode then modes.set_major(b, mode) end
  if text then H.set_text(text, pt or 0) end
  return b
end

---------------------------------------------------------------------------
-- 1.1 Org tables & blocks preceded by affiliated keywords
---------------------------------------------------------------------------
do
  local b = fresh_buf("aff-table.org", "org-mode",
    "#+NAME: tbl1\n| a | b |\n| 1 | 2 |\n", 15)
  commands.run("doc_cycle")
  local got = b:text()
  H.ok(got:sub(1, 13) == "#+NAME: tbl1\n", "1.1: #+NAME preserved: " .. got)
  H.ok(got:find("| 1 | 2 |", 1, true), "1.1: last row preserved: " .. got)

  -- Row insertion must not be blocked by a false #+TBLFM detection.
  local before_lines = b:line_count()
  H.view():set_point(b:line_to_byte(1) + 2)
  commands.run("doc_table_insert_row")
  H.eq(b:line_count(), before_lines + 1, "1.1: doc_table_insert_row succeeds")
  buffer.kill(b)
end

do
  local b = fresh_buf("aff-src.org", "org-mode",
    "#+CAPTION: Demo\n#+begin_src lua\nlocal x = 1\n#+end_src\n", 0)
  local v = H.view()
  v:set_point(b:line_to_byte(1)) -- on #+begin_src lua
  commands.run("doc_cycle")
  H.ok(fold.is_hidden(v, 2), "1.1: #+begin_src with #+CAPTION folds body line")
  H.ok(not fold.is_hidden(v, 0), "1.1: #+CAPTION stays visible")
  buffer.kill(b)
end

---------------------------------------------------------------------------
-- 1.2 org_priority must not corrupt [#...] inside heading title
---------------------------------------------------------------------------
do
  local b = fresh_buf("prio.org", "org-mode", "* Fix bug [#123]\n", 0)
  -- Trigger org_priority and press 'a' to set priority A.
  H.keys("C-c , a")
  H.eq(b:text(), "* [#A] Fix bug [#123]\n", "1.2: set priority preserves title [#123]")

  -- Remove priority A, then attempt remove again: [#123] must remain untouched.
  H.keys("C-c , space")
  H.eq(b:text(), "* Fix bug [#123]\n", "1.2: remove priority removes only cookie")
  H.keys("C-c , space")
  H.eq(b:text(), "* Fix bug [#123]\n", "1.2: second remove leaves title [#123] untouched")
  buffer.kill(b)
end

---------------------------------------------------------------------------
-- 1.3 vcs_revert_change inserting deleted lines at EOF
---------------------------------------------------------------------------
do
  local tmp = string.format("/tmp/cub_corrupt_13_%d", os.time())
  os.execute("rm -rf " .. tmp .. " && mkdir -p " .. tmp)
  os.execute("git -C " .. tmp .. " init -q && git -C " .. tmp .. " config user.email t@t && git -C " .. tmp .. " config user.name t")
  local path = tmp .. "/f.txt"
  local f = assert(io.open(path, "wb"))
  f:write("line1\nline2\nline3")
  f:close()
  os.execute("git -C " .. tmp .. " add f.txt && git -C " .. tmp .. " commit -qm init")

  local saved_vm = vars.get("vcs_marks")
  vars.set("vcs_marks", true)
  local b = require("cmd.files").visit(path)
  local vcs_marks = require "cmd.vcs_marks"
  local function settle_marks()
    for _ = 1, 200 do
      proc.wait(nil, 5000)
      if not vcs_marks.busy(b) then return end
      timer.fire(core.sys.now() + 100000)
    end
  end
  settle_marks()
  -- Delete "\nline3" at EOF, leaving "line1\nline2" (no trailing newline).
  edit.delete(b, #"line1\nline2", b:len())
  H.eq(b:text(), "line1\nline2", "1.3: setup deleted EOF line")
  settle_marks()
  -- Move point to last surviving line and revert.
  H.view():set_point(b:line_to_byte(1))
  commands.run("vcs_revert_change")
  H.eq(b:text(), "line1\nline2\nline3", "1.3: EOF deletion reverted after last line")
  buffer.kill(b)
  vars.set("vcs_marks", saved_vm)
  os.execute("rm -rf " .. tmp)
end

---------------------------------------------------------------------------
-- 1.4 LSP workspaceEdit failureHandling = "abort"
---------------------------------------------------------------------------
do
  local tmp = string.format("/tmp/cub_corrupt_14_%d", os.time())
  os.execute("rm -rf " .. tmp .. " && mkdir -p " .. tmp)
  local p1, p2, p3 = tmp .. "/a.txt", tmp .. "/b.txt", tmp .. "/c.txt"
  local function write_f(p, s) local f = assert(io.open(p, "wb")); f:write(s); f:close() end
  write_f(p1, "hello\n")
  write_f(p2, "bad\rcr\n")
  write_f(p3, "ok\xffbad\n")

  local b1 = buffer.new("a.txt"); assert(b1:load(p1))
  local b2 = buffer.new("b.txt"); assert(b2:load(p2))
  local b3 = buffer.new("c.txt"); assert(b3:load(p3))

  -- Case 1: buffer #2 has lone \r -> buffer #1 must remain untouched.
  local ok1 = lsp.apply_workspace_edit({
    changes = {
      [lsp.uri(p1)] = { { range = { start = { line = 0, character = 0 }, ["end"] = { line = 0, character = 5 } }, newText = "WORLD" } },
      [lsp.uri(p2)] = { { range = { start = { line = 0, character = 0 }, ["end"] = { line = 0, character = 3 } }, newText = "GOOD" } },
    },
  })
  H.eq(ok1, false, "1.4: lone CR workspaceEdit fails")
  H.eq(b1:text(), "hello\n", "1.4: buffer #1 untouched after lone CR failure")

  -- Case 2: buffer #3 edit touches invalid UTF-8 -> buffer #1 must remain untouched.
  local ok2 = lsp.apply_workspace_edit({
    changes = {
      [lsp.uri(p1)] = { { range = { start = { line = 0, character = 0 }, ["end"] = { line = 0, character = 5 } }, newText = "WORLD" } },
      [lsp.uri(p3)] = { { range = { start = { line = 0, character = 0 }, ["end"] = { line = 0, character = 6 } }, newText = "FIXED" } },
    },
  })
  H.eq(ok2, false, "1.4: invalid UTF-8 workspaceEdit fails")
  H.eq(b1:text(), "hello\n", "1.4: buffer #1 untouched after invalid UTF-8 failure")

  -- Case 3: has_file_ops with failing delete -> buffer #1 must remain untouched.
  local ok3
  lsp.apply_workspace_edit({
    documentChanges = {
      {
        textDocument = { uri = lsp.uri(p1) },
        edits = { { range = { start = { line = 0, character = 0 }, ["end"] = { line = 0, character = 5 } }, newText = "WORLD" } },
      },
      { kind = "delete", uri = lsp.uri(tmp .. "/does_not_exist.txt") },
    },
  }, { done = function(applied) ok3 = applied end })
  commands.run("lsp_answer")
  H.type("Yes")
  H.keys("enter")
  H.eq(ok3, false, "1.4: failing file op workspaceEdit fails")
  H.eq(b1:text(), "hello\n", "1.4: buffer #1 untouched after file op failure")

  buffer.kill(b1); buffer.kill(b2); buffer.kill(b3)
  os.execute("rm -rf " .. tmp)
end

---------------------------------------------------------------------------
-- 1.5 LSP completion accept: textEdit.range["end"] and CRLF cursor shift
---------------------------------------------------------------------------
do
  local popup = require "completion_popup"
  local lsp_accept
  local orig_register = popup.register
  popup.register = function(name, spec)
    if name == "lsp" then lsp_accept = spec.accept end
    return orig_register(name, spec)
  end
  package.loaded["lsp.completion"] = nil
  require "lsp.completion"
  popup.register = orig_register
  H.ok(lsp_accept ~= nil, "1.5: captured lsp completion accept")

  local b = fresh_buf("comp.lua", nil, "foo_bar\n", 3) -- point between foo and _bar
  local v = H.view()
  local fake_client = { encoding = "utf-16", supports = function() return false end }
  local cand = {
    match = "foo_baz",
    client = fake_client,
    resolved = true,
    item = {
      label = "foo_baz",
      textEdit = {
        range = { start = { line = 0, character = 0 }, ["end"] = { line = 0, character = 7 } },
        newText = "foo_baz",
      },
    },
  }
  lsp_accept({ buf = b, view = v, start = 0, point = 3 }, cand)
  H.eq(b:text(), "foo_baz\n", "1.5: textEdit.range.end replaces trailing text")
  buffer.kill(b)

  local b2 = fresh_buf("comp_crlf.lua", nil, "local x\nfoo\n", 11)
  core.buf.set_crlf(b2.id, true)
  local v2 = H.view()
  local cand2 = {
    match = "foobar",
    client = fake_client,
    resolved = true,
    item = {
      label = "foobar",
      textEdit = {
        range = { start = { line = 1, character = 0 }, ["end"] = { line = 1, character = 3 } },
        newText = "foobar",
      },
      additionalTextEdits = {
        {
          range = { start = { line = 0, character = 0 }, ["end"] = { line = 0, character = 0 } },
          newText = "import a\r\nimport b\r\n",
        },
      },
    },
  }
  lsp_accept({ buf = b2, view = v2, start = 8, point = 11 }, cand2)
  H.eq(v2:point(), #"import a\nimport b\nlocal x\nfoobar", "1.5: CRLF additionalTextEdits shift")
  buffer.kill(b2)
end

---------------------------------------------------------------------------
-- 1.6 Nested Org checkbox toggling updates grandparent & heading cookie
---------------------------------------------------------------------------
do
  local b = fresh_buf("nest_cb.org", "org-mode",
    "* Tasks [0/1]\n- [ ] Grandparent [0/1]\n  - [ ] Parent [0/1]\n    - [ ] Child\n", 0)
  H.view():set_point(b:line_to_byte(3) + 6) -- on Child checkbox
  commands.run("doc_toggle_checkbox")
  H.eq(b:text(),
    "* Tasks [1/1]\n- [X] Grandparent [1/1]\n  - [X] Parent [1/1]\n    - [X] Child\n",
    "1.6: nested toggle propagates to parent, grandparent, and heading cookie")
  buffer.kill(b)
end

---------------------------------------------------------------------------
-- 1.7 Unescaped jj filesets & tar leading-dash
---------------------------------------------------------------------------
do
  local jj = require "vcs.jj"
  local seen_argvs = {}
  local fake_job = {
    run = function(_, argv, _, cb)
      seen_argvs[#seen_argvs + 1] = argv
      cb({ code = 1, out = "", err = "No such path" })
    end,
  }
  jj.base(fake_job, "a:b ~c/file.txt", function() end)
  H.ok(#seen_argvs >= 2, "1.7: jj.base ran show and list")
  local want_fs = jj.fileset("a:b ~c/file.txt")
  H.eq(seen_argvs[1][#seen_argvs[1]], want_fs, "1.7: jj.base file show uses fileset")
  H.eq(seen_argvs[2][#seen_argvs[2]], want_fs, "1.7: jj.base file list uses fileset")

  seen_argvs = {}
  jj.blame(fake_job, "a:b ~c/file.txt", "hello\n", "@-", {
    group = function() end,
    done = function() end,
  })
  H.eq(seen_argvs[1][#seen_argvs[1]], want_fs, "1.7: jj.blame file show uses fileset")
end

---------------------------------------------------------------------------
-- 1.8 Mid-character UTF-8 truncation in dired_tools search
---------------------------------------------------------------------------
do
  local tmp = string.format("/tmp/cub_corrupt_18_%d", os.time())
  os.execute("rm -rf " .. tmp .. " && mkdir -p " .. tmp)
  local path = tmp .. "/utf8.txt"
  -- 255 ASCII 'a's + 3-byte UTF-8 '€' (bytes 256..258) + "NEEDLE"
  -- Put NEEDLE at start so it matches and line exceeds LINE_SHOWN (256).
  local line = "NEEDLE" .. string.rep("a", 249) .. "€tail\n"
  local f = assert(io.open(path, "wb")); f:write(line); f:close()

  local dired = require "dired"
  local db = buffer.new("*dired-18*")
  db.dired = { dir = tmp, entries = { { name = "utf8.txt", path = path, type = "file" } }, marks = {} }
  modes.set_major(db, "dired-mode")
  window.set_buffer(window.current(), db)
  -- Run dired_do_search via key sequence or direct prompt.
  -- Check via json.valid_utf8 on the resulting *Dired Search* buffer.
  commands.run_keys = commands.run_keys
  -- Feed query "NEEDLE" to dired_do_search.
  local co = coroutine.create(function() commands.run("dired_do_search") end)
  -- Easier: use H.keys after binding or directly run command via keymap.
  local map = keymap.new()
  keymap.bind(map, "f9", "dired_do_search")
  keymap.push(map)
  H.keys("f9")
  if minibuffer.active() then
    H.type("NEEDLE")
    H.keys("enter")
  end
  keymap.pop(map)
  local sb = buffer.get("*Dired Search*")
  if sb then
    for _ = 1, 50 do
      timer.fire(core.sys.now() + 1000)
      if sb:len() > 0 then break end
    end
    local txt = sb:text()
    H.ok(#txt > 0, "1.8: dired search produced output")
    H.eq(json.valid_utf8(txt), txt, "1.8: dired search output is valid UTF-8")
    buffer.kill(sb)
  end
  buffer.kill(db)
  os.execute("rm -rf " .. tmp)
end

---------------------------------------------------------------------------
-- 1.10 Missing read_only / narrow guards in org_shift_* and notes
---------------------------------------------------------------------------
do
  local b = fresh_buf("ro_shift.org", "org-mode",
    "* H\n<2026-01-10 Sat>\n#+begin_src text\n<2026-01-10 Sat>\n#+end_src\n# <2026-01-10 Sat>\n", 0)
  local v = H.view()
  -- Read-only guard
  b.read_only = true
  v:set_point(b:line_to_byte(1) + 2)
  commands.run("org_shift_right")
  H.ok(b:line_text(1) == "<2026-01-10 Sat>", "1.10: org_shift_right respects read_only")
  b.read_only = false

  -- Timestamp inside code block is ignored (falls back to forward_char)
  local src_pt = b:line_to_byte(3) + 2
  v:set_point(src_pt)
  commands.run("org_shift_right")
  H.eq(b:line_text(3), "<2026-01-10 Sat>", "1.10: org_shift_right ignores code_block timestamp")

  -- Timestamp inside comment is ignored
  local cmt_pt = b:line_to_byte(5) + 4
  v:set_point(cmt_pt)
  commands.run("org_shift_right")
  H.eq(b:line_text(5), "# <2026-01-10 Sat>", "1.10: org_shift_right ignores comment timestamp")

  -- Narrowing guard
  local ls, le = b:line_bounds(1)
  narrow.narrow(b, ls + 2, le - 2) -- partial timestamp inside narrow
  v:set_point(ls + 3)
  commands.run("org_shift_right")
  narrow.widen(b)
  H.eq(b:line_text(1), "<2026-01-10 Sat>", "1.10: org_shift_right respects narrow bounds")
  buffer.kill(b)
end

do
  local b = fresh_buf("ro_notes.org", "org-mode", "hello\n", 0)
  b.read_only = true
  commands.run("notes_insert_link")
  H.eq(H.minibuffer(), nil, "1.10: notes_insert_link aborts on read_only before prompt")
  H.eq(b:text(), "hello\n", "1.10: notes_insert_link did not edit read_only buffer")
  buffer.kill(b)
end

---------------------------------------------------------------------------
-- 2.1 Multi-line Markdown list node finish and end_line
---------------------------------------------------------------------------
do
  local text = "- one\n- two\n- three\n"
  local tree = doc.parse(text, "markdown")
  local blocks = tree:blocks_sync(tree.sections[1])
  local list
  for _, b in ipairs(blocks) do
    if b.kind == "list" then list = b; break end
  end
  H.ok(list ~= nil, "2.1: markdown list parsed")
  H.eq(list.end_line, 3, "2.1: markdown list end_line covers all 3 items")
  H.eq(list.finish, #text, "2.1: markdown list finish covers all 3 items")
end

---------------------------------------------------------------------------
-- 2.3 Org inline parser does not scan past node end ce
---------------------------------------------------------------------------
do
  local text = "First \\(unclosed\n\nSecond \\) para\n"
  local tree = doc.parse(text, "org")
  local blocks = tree:blocks_sync(tree.sections[1])
  local p1 = blocks[1]
  H.eq(p1.kind, "paragraph", "2.3: first block is paragraph")
  local root = doc.inline(tree, p1)
  for _, ch in ipairs(root.children or {}) do
    H.ok(ch.finish <= p1.content_end, "2.3: inline node does not exceed ce (" .. ch.kind .. ")")
    H.ok(ch.kind ~= "math", "2.3: unclosed \\( does not swallow next paragraph")
  end

  local text2 = "First {{{unclosed\n\nSecond }}} para\n"
  local t2 = doc.parse(text2, "org")
  local p2 = t2:blocks_sync(t2.sections[1])[1]
  for _, ch in ipairs(doc.inline(t2, p2).children or {}) do
    H.ok(ch.finish <= p2.content_end, "2.3: macro does not exceed ce")
    H.ok(ch.kind ~= "macro", "2.3: unclosed {{{ does not swallow next paragraph")
  end

  local text3 = "First @@unclosed\n\nSecond @@ para\n"
  local t3 = doc.parse(text3, "org")
  local p3 = t3:blocks_sync(t3.sections[1])[1]
  for _, ch in ipairs(doc.inline(t3, p3).children or {}) do
    H.ok(ch.finish <= p3.content_end, "2.3: export_snippet does not exceed ce")
    H.ok(ch.kind ~= "export_snippet", "2.3: unclosed @@ does not swallow next paragraph")
  end

  local text4 = "* Heading $x$\n"
  local t4 = doc.parse(text4, "org")
  local h4 = t4.sections[1].heading
  local r4 = doc.inline(t4, h4)
  for _, ch in ipairs(r4.children or {}) do
    H.ok(ch.finish <= h4.content_end, "2.3: inline $ does not exceed ce")
  end
end

---------------------------------------------------------------------------
-- 2.4 Org heading syntax agrees across sites (^%*+ )
---------------------------------------------------------------------------
do
  local text = "* Real\n#+begin_src text\n*\tnot a heading\n#+end_src\n"
  local tree = doc.parse(text, "org")
  H.eq(#tree.sections, 1, "2.4: *\\t does not split sections")
  local blocks = tree:blocks_sync(tree.sections[1])
  H.eq(#blocks, 1, "2.4: *\\t does not terminate #+begin_src")
  H.eq(blocks[1].kind, "code_block", "2.4: code_block intact across *\\t line")
end

---------------------------------------------------------------------------
-- 2.5 Nested edit in decor.lua span shifting
---------------------------------------------------------------------------
do
  local b = fresh_buf("decor_nest.txt", nil, "aaa\nbbb\nccc\n", 0)
  local nested_done = false
  decor.set(b, "outer", {
    { start = 8, finish = 11, face = "match" }, -- "ccc" on line 2
  }, {
    on_invalidate = function(buf)
      if not nested_done then
        nested_done = true
        -- Trigger a nested edit inside on_invalidate (at start of buffer)
        edit.insert(buf, 0, "X")
      end
    end,
  })
  -- Outer edit: insert "YY\n" at byte 0; inner edit inside on_invalidate inserts "X" at byte 0.
  -- Total shift before "ccc": +3 (outer) + 1 (inner) = +4 -> "ccc" at [12, 15).
  edit.insert(b, 0, "YY\n")
  H.eq(b:text(), "XYY\naaa\nbbb\nccc\n", "2.5: nested edit text")
  local spans = decor.spans(b, "outer")
  H.eq(#spans, 1, "2.5: span survived nested edit")
  H.eq(spans[1].start, 12, "2.5: span start shifted by both edits")
  H.eq(spans[1].finish, 15, "2.5: span finish shifted by both edits")
  buffer.kill(b)
end

---------------------------------------------------------------------------
-- 3.2 Unprotected errors in minibuffer.read / finish & keymap.reset
---------------------------------------------------------------------------
do
  -- Error inside minibuffer.read (source.candidates throws)
  commands.define("_test_mb_read_err", function()
    minibuffer.read("Boom", {
      source = {
        candidates = function() error("boom-read", 0) end,
      },
    })
  end)
  pcall(commands.run, "_test_mb_read_err")
  H.eq(minibuffer.active(), nil, "3.2: minibuffer cleaned up after read error")
  H.eq(commands.busy(), false, "3.2: commands.busy() false after read error")

  -- Error inside minibuffer.finish (on_done throws)
  commands.define("_test_mb_done_err", function()
    minibuffer.read("DoneBoom", {
      on_done = function() error("boom-done", 0) end,
    })
  end)
  local map = keymap.new()
  keymap.bind(map, "f8", "_test_mb_done_err")
  keymap.push(map)
  H.keys("f8")
  H.ok(minibuffer.active() ~= nil, "3.2: minibuffer opened")
  pcall(H.keys, "enter")
  keymap.pop(map)
  H.eq(minibuffer.active(), nil, "3.2: minibuffer cleaned up after on_done error")
  H.eq(commands.busy(), false, "3.2: commands.busy() false after on_done error")

  -- keymap.reset() while read_key_sequence is waiting
  commands.define("_test_rks_reset", function()
    keymap.read_key_sequence()
  end)
  local map2 = keymap.new()
  keymap.bind(map2, "f7", "_test_rks_reset")
  keymap.push(map2)
  H.keys("f7")
  H.eq(commands.busy(), true, "3.2: commands.busy() true while waiting on read_key_sequence")
  keymap.reset()
  keymap.pop(map2)
  H.eq(commands.busy(), false, "3.2: commands.busy() false after keymap.reset()")
end

---------------------------------------------------------------------------
-- 3.3 Org #+begin_src switches crash & synthetic event length clamp
---------------------------------------------------------------------------
do
  local tree = doc.parse("#+begin_src lua -n -r\nreturn 1\n#+end_src\n", "org")
  local blocks = tree:blocks_sync(tree.sections[1])
  H.eq(#blocks, 1, "3.3: #+begin_src with switches parsed without crash")
  H.eq(blocks[1].language, "lua", "3.3: language parsed")
  H.eq(#blocks[1].switches, 2, "3.3: switches collected")
  H.eq(blocks[1].switches[1], "-n", "3.3: first switch")
  H.eq(blocks[1].switches[2], "-r", "3.3: second switch")
end

---------------------------------------------------------------------------
-- 3.4 Buffer teardown order, agenda buffer leak, modes text-only map, undo edge crashes
---------------------------------------------------------------------------
do
  -- Buffer teardown order: buffer_killed hook can still read buffer text
  local b = buffer.new("teardown.txt")
  edit.insert(b, 0, "alive-text", { undo = false })
  local saw_text
  local fn = function(killed)
    if killed == b then saw_text = killed:text() end
  end
  hooks.add("buffer_killed", fn)
  buffer.kill(b)
  hooks.remove("buffer_killed", fn)
  H.eq(saw_text, "alive-text", "3.4: buffer_killed hook runs before cbuf.free")
end

do
  -- Agenda buffer leak: org_agenda_todo kills temporary buffer opened in background
  local tmp = string.format("/tmp/cub_corrupt_34_%d", os.time())
  os.execute("rm -rf " .. tmp .. " && mkdir -p " .. tmp)
  local path = tmp .. "/tasks.org"
  local f = assert(io.open(path, "wb"))
  f:write("* TODO Buy milk\n")
  f:close()
  local saved_files = vars.get("org_agenda_files")
  vars.set("org_agenda_files", { path })
  commands.run("org_todo_list")
  local ab = buffer.get("*Agenda*")
  H.ok(ab ~= nil, "3.4: *Agenda* opened")
  -- Find the line with "Buy milk"
  for ln = 0, ab:line_count() - 1 do
    if ab:line_text(ln):find("Buy milk", 1, true) then
      H.view():set_point(ab:line_to_byte(ln))
      break
    end
  end
  H.eq(buffer.find_by_path(path), nil, "3.4: tasks.org not open before org_agenda_todo")
  commands.run("org_agenda_todo")
  H.eq(buffer.find_by_path(path), nil, "3.4: tasks.org killed after org_agenda_todo")
  buffer.kill(ab)
  vars.set("org_agenda_files", saved_files)
  os.execute("rm -rf " .. tmp)
end

do
  -- modes.lua keeps text-only mode keymaps
  local tmap = keymap.new()
  tmap.text = function() end
  modes.define_minor("_test_text_only_minor", { keymap = tmap })
  local b = fresh_buf("textmap.txt", nil, "")
  modes.enable_minor(b, "_test_text_only_minor")
  local maps = modes.keymaps_for(b)
  local found = false
  for _, m in ipairs(maps) do
    if m == tmap then found = true; break end
  end
  H.ok(found, "3.4: text-only minor mode keymap preserved")
  buffer.kill(b)
end

do
  -- undo.lua edge crashes
  local b = fresh_buf("undo_edge.txt", nil, "abc\n", 0)
  edit.insert(b, 0, "x")
  H.eq(undo.undo_in_region(b), nil, "3.4: undo_in_region with nil start and no chain returns nil")
  H.eq(undo.redo_region(b), nil, "3.4: redo_region with no chain returns nil")
  local mk = undo.mark(b)
  edit.insert(b, 0, "y")
  undo.boundary(b)
  edit.insert(b, 0, "z")
  undo.amalgamate(b, mk)
  H.eq(undo.redo_region(b), nil, "3.4: redo_region after amalgamate returns nil")
  buffer.kill(b)
end

print("test_corruption_lua: ok")
