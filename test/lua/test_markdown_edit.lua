-- Markdown editing: same command set as Org plus Markdown specifics (setext headings,
-- closing # sequences, marker-width continuation indent, emphasis keys, links/anchors).
jit.off()
local H = dofile("test/lua/helpers.lua")
local core = require "core"
local buffer = require "buffer"
local view = require "view"
local modes = require "modes"
local fold = require "fold"
local decor = require "decor"
local faces = require "faces"
local narrow = require "narrow"
local prompt = require "prompt"
local keymap = require "keymap"
local doc = require "doc"
local treesit = require "treesit"
local proc = require "proc"
local config = require "config"
local edit = require "edit"

local dir = "build/test_markdown_edit_tmp"
os.execute("rm -rf " .. dir .. " && mkdir -p " .. dir)

local function write(path, text)
  local f = assert(io.open(path, "wb"))
  f:write(text)
  f:close()
end

local function slurp(path)
  local f = assert(io.open(path, "rb"))
  local text = f:read("*a")
  f:close()
  return text
end

local buf = buffer.new("mdtest.md")
view.current():set_buffer(buf)
buffer.set_current(buf)
modes.set_major(buf, "markdown-mode")
if buf.treesit_lang then treesit.detach(buf) end

local function fresh(src, line, col)
  local v = view.current()
  local b = buf
  if v.buf ~= b then
    v:set_buffer(b)
    buffer.set_current(b)
  end
  if b.major_mode ~= "markdown-mode" then modes.set_major(b, "markdown-mode") end
  if b.treesit_lang then treesit.detach(b) end
  H.set_text(src, 0)
  fold.open_all(v)
  if line then
    local ls = b:line_to_byte(line)
    local le = select(2, b:line_bounds(line))
    v:set_point(math.min(ls + (col or 0), le))
  end
  return b
end

local function at(line, col) return buf:line_to_byte(line) + (col or 0) end

local function folds(v)
  local rs = fold.ranges(v or view.current())
  local parts = {}
  for i = 1, #rs do parts[i] = rs[i][1] .. "-" .. rs[i][2] end
  return table.concat(parts, ",")
end

local function face_names(v)
  local out = {}
  for _, s in ipairs(decor.spans(v or view.current(), "org")) do
    local rec = faces.get_by_id(s.face)
    if rec then out[rec.name] = true end
  end
  return out
end

local function undo_restores(before, msg)
  H.keys("C-/")
  H.eq(H.text(), before, (msg or "undo") .. ": text restored")
end

local function open_via_prompt(path)
  H.keys("C-x C-f")
  local mb = require("minibuffer").active()
  mb.state.text = path
  H.keys("M-enter")
  return H.buf()
end

local function heading_list(text)
  local t = doc.parse(text, "markdown")
  local out = {}
  for _, sec in ipairs(t.sections) do
    local blocks = t:blocks_sync(sec)
    local h = sec.heading
    if not h and sec.has_heading then
      for _, b in ipairs(blocks or {}) do
        if b.kind == "heading" and b.parent == nil then h = b; break end
      end
    end
    if h then out[#out + 1] = h.title or "" end
  end
  table.sort(out)
  return out
end

-- ---------------------------------------------------------------------------
-- 1. Mode, doc-model colours without tree-sitter, keymap
-- ---------------------------------------------------------------------------
fresh(table.concat({
  "# Heading 1",
  "## Heading two",
  "Text with **bold**, *italic*, ~~strike~~, `code`, [link](https://example.org) and <https://e.org>.",
  "",
  "```lua",
  "print(1)",
  "```",
  "",
  "- [ ] task",
}, "\n") .. "\n", 0)
H.eq(buf.major_mode, "markdown-mode", "markdown-mode for .md")
H.eq(keymap.lookup("tab"), "doc_cycle", "TAB is doc_cycle in Markdown buffers")
H.eq(keymap.lookup("S-tab"), "doc_global_cycle", "S-TAB is doc_global_cycle")
H.eq(keymap.lookup("M-up"), "doc_move_subtree_up", "M-Up is Markdown's")
H.eq(keymap.lookup("M-g i"), "doc_headings", "M-g i picks headings")
view.current():sync()
local names = face_names()
for _, name in ipairs {
  "org_heading_1", "org_heading_2", "org_strong", "org_italic", "org_strike",
  "org_code", "org_link", "org_block_marker", "org_block_body", "org_checkbox",
} do
  H.ok(names[name], "Markdown fallback highlighted face: " .. name)
end

-- A fenced code heading-like line is not a heading.
fresh("```\n# not a heading\n```\n\n# Real\n\n- [ ] task\n", 0)
view.current():sync()
H.ok(face_names().org_heading_1, "heading face present")
H.ok(not face_names().org_heading_2, "no second level heading")
H.keys("C-c C-j")
H.ok(prompt.active(), "heading prompt open")
H.eq(H.completions(), "Real", "fenced # line is not a heading")
H.keys("escape")

-- ---------------------------------------------------------------------------
-- 2. Folding: ATX, setext, fences, S-TAB, TAB elsewhere
-- ---------------------------------------------------------------------------
fresh("# A\ntext\n## B\nbody\n", 0)
H.keys("tab")
H.eq(folds(), "0-3", "TAB folds ATX subtree")
H.keys("tab")
H.eq(folds(), "2-3", "TAB shows children")
H.keys("tab")
H.eq(folds(), "", "TAB shows subtree")
fresh("# A\ntext\n## B\nbody\n", 0)
H.keys("S-tab")
H.eq(folds(), "0-3", "S-TAB overview")
H.keys("S-tab")
H.eq(folds(), "0-1,2-3", "S-TAB contents")
H.keys("S-tab")
H.eq(folds(), "", "S-TAB all")

-- Setext heading fold keeps its underline visible (fold starts on underline line).
fresh("Title\n=====\nbody\n\n# Next\nend\n", 0)
H.keys("tab")
H.eq(folds(), "1-3", "setext fold hides body, keeps title and underline")
H.keys("tab")
H.eq(folds(), "", "setext fold opens")
H.view():set_point(at(1))
H.keys("tab")
H.eq(folds(), "1-3", "TAB on underline also folds the setext heading")

-- Fenced code block folds on its first line.
fresh("```\ncode\n```\nnext\n", 0)
H.keys("tab")
H.eq(folds(), "0-2", "TAB folds fenced code block")
H.keys("tab")
H.eq(folds(), "", "TAB opens fenced code block")

fresh("# H\ntext\n", 1)
local unit = config.indent_with_tabs and "\t" or string.rep(" ", config.indent_width)
H.keys("tab")
H.eq(H.text(), "# H\n" .. unit .. "text\n", "TAB elsewhere indents")
H.eq(folds(), "", "TAB elsewhere creates no fold")

-- ---------------------------------------------------------------------------
-- 3. Headings: M-RET, C-RET, M-S-RET, levels 1-6, setext, closing #, moves
-- ---------------------------------------------------------------------------
fresh("## A\nbody\n", 0)
before = H.text()
H.keys("M-enter")
H.eq(H.text(), "## A\n## \nbody\n", "M-RET inserts same-level heading")
H.eq(buf:byte_to_line(H.point()), 1, "cursor on new heading")
undo_restores(before, "M-RET heading")

fresh("# A\nbody\n## B\ntext\n# C\n", 0)
before = H.text()
H.keys("C-enter")
H.eq(H.text(), "# A\nbody\n## B\ntext\n# \n# C\n", "C-RET inserts after subtree")
undo_restores(before, "C-RET")

fresh("# A\nbody\n", 0)
before = H.text()
H.keys("M-S-enter")
H.eq(H.text(), "# A\n# \nbody\n", "M-S-RET outside lists inserts a plain heading")
undo_restores(before, "M-S-RET heading")

fresh("# \n# \n", 0)
H.keys("M-enter")
H.eq(H.text(), "# \n# \n# \n", "M-RET with empty heading")

fresh("### A\ntext\n", 0)
before = H.text()
H.keys("M-left")
H.eq(H.text(), "## A\ntext\n", "M-Left promotes heading")
undo_restores(before, "promote")
H.keys("M-left")
H.keys("M-left")
H.eq(H.text(), "# A\ntext\n", "promoted to level 1")
H.keys("M-left")
H.eq(H.text(), "# A\ntext\n", "never promote below 1")
H.ok(H.echo():find("level 1", 1, true), "promote below 1 explains")
fresh("###### A\n", 0)
before = H.text()
H.keys("M-right")
H.eq(H.text(), before, "never demote past 6")
H.ok(H.echo():find("past level 6", 1, true), "demote past 6 explains")

-- Subtree demote past 6 does nothing at all and says so.
fresh("##### A\n###### B\n", 0)
before = H.text()
H.keys("M-S-right")
H.eq(H.text(), before, "subtree demote past 6 is a no-op")
H.ok(H.echo():find("past level 6", 1, true), "subtree demote explains")

fresh("# A\nbody\n## B\ntext\n", 0)
before = H.text()
H.keys("M-S-right")
H.eq(H.text(), "## A\nbody\n### B\ntext\n", "M-S-Right demotes whole subtree")
H.keys("M-S-left")
H.eq(H.text(), before, "M-S-Left restores subtree")

-- Closing # sequences follow the level.
fresh("## H ##\ntext\n", 0)
H.keys("M-left")
H.eq(H.text(), "# H #\ntext\n", "promote updates closing # sequence")
H.keys("M-right")
H.eq(H.text(), "## H ##\ntext\n", "demote updates closing # sequence")
fresh("## H ##\ntext\n", 0)
H.keys("M-right")
H.eq(H.text(), "### H ###\ntext\n", "demote to 3 updates closing # sequence")

-- Setext headings: 1 <-> 2 changes underline character and keeps its length;
-- demoting to 3 converts to ATX.
fresh("Title\n=====\nbody\n", 0)
H.keys("M-right")
H.eq(H.text(), "Title\n-----\nbody\n", "setext 1 -> 2 changes underline character")
H.keys("M-right")
H.eq(H.text(), "### Title\nbody\n", "setext 2 -> 3 converts to ATX")
fresh("Title\n-----\nbody\n", 0)
H.keys("M-left")
H.eq(H.text(), "Title\n=====\nbody\n", "setext 2 -> 1 changes underline character")

-- Moving a subtree carries the setext underline and blank-line safety.
fresh("# A\npara\n\nB\n---\nD\n---\n", 3)
before = H.text()
local hbefore = table.concat(heading_list(before), ",")
H.keys("M-down")
H.eq(table.concat(heading_list(H.text()), ","), hbefore,
  "move preserves heading count and titles")
local after_move = H.text()
H.ok(after_move:find("D\n---", 1, true) < after_move:find("B\n---", 1, true),
  "setext subtree moved past sibling with its underline")
undo_restores(before, "setext move undo")

fresh("Intro\n\nB\n---\nbody\n\nOther\n-----\nend\n", 2)
before = H.text()
H.keys("M-down")
H.eq(table.concat(heading_list(H.text()), ","), "B,Other",
  "moving setext headings keeps both titles")
local moved = H.text()
H.ok(moved:find("Other", 1, true) < moved:find("B\n---", 1, true), "subtree moved down")
H.ok(moved:find("Other\n-----", 1, true), "moved setext heading carries its underline")
undo_restores(before, "setext move undo")

-- No final newline.
fresh("Intro\n\n# A\n# B", 3)
before = H.text()
H.keys("M-up")
H.eq(H.text(), "Intro\n\n# B\n# A", "move last heading of a file without final newline")
undo_restores(before, "undo no-final-newline move")

-- Multi-byte headings and items.
fresh("# héllo wörld\n- café\n", 0)
before = H.text()
H.keys("M-right")
H.eq(H.text(), "## héllo wörld\n- café\n", "multi-byte heading demote")
H.keys("M-left")
H.eq(H.text(), before, "multi-byte heading promote")

-- ---------------------------------------------------------------------------
-- 4. Lists: RET, M-RET, ordered renumber + continuation indent, indent/move,
--    checkboxes
-- ---------------------------------------------------------------------------
fresh("- a\n", 0, 3)
H.keys("enter")
H.eq(H.text(), "- a\n\n", "RET does not continue a list")

fresh("- a\n- b\n", 0, 2)
before = H.text()
H.keys("M-enter")
H.eq(H.text(), "- a\n- \n- b\n", "M-RET inserts unordered item")
undo_restores(before, "M-RET item")

fresh("- a\n  1. x\n  2. y\n- b\n", 1, 4)
H.keys("M-enter")
H.eq(H.text(), "- a\n  1. x\n  2. \n  3. y\n- b\n", "nested mixed lists renumber")

-- Marker-width change shifts continuation, children and fenced code body with the fence.
fresh("9. a\n4. b\n   - child\n   ```lua\n   code\n   ```\n", 0, 3)
H.keys("M-enter")
H.eq(H.text(), "9. a\n10. \n11. b\n    - child\n    ```lua\n    code\n    ```\n",
  "renumber 9 -> 10 shifts continuation lines and keeps code relative to fence")
fresh("# Top\n\n1. a\n10. b\n    - child\n", 2, 3)
H.keys("M-enter")
H.eq(H.text(), "# Top\n\n1. a\n2. \n3. b\n   - child\n",
  "renumber 10 -> 3 shrinks continuation indent")

-- Move ordered item and renumber.
fresh("# Top\n\n1. a\n2. b\n3. c\n", 2, 3)
H.keys("M-down")
H.eq(H.text(), "# Top\n\n1. b\n2. a\n3. c\n", "ordered move renumbers")

-- Indent / outdent item with children.
fresh("- a\n- b\n  - c\n", 1, 2)
before = H.text()
H.keys("M-right")
H.eq(H.text(), "- a\n  - b\n    - c\n", "M-Right indents item with children")
undo_restores(before, "indent item")
fresh("- a\n- b\n  - c\n", 1, 2)
H.keys("M-right")
H.keys("M-left")
H.eq(H.text(), "- a\n- b\n  - c\n", "M-Left outdents item with children")
fresh("1. a\n2. b\n", 1, 3)
H.keys("M-right")
H.eq(H.text(), "1. a\n   1. b\n", "ordered item indents to previous content column and new list starts at 1")
H.keys("M-left")
H.eq(H.text(), "1. a\n2. b\n", "ordered item outdents back")

fresh("# Top\n\n- a\n- b\n  - c\n- d\n", 3, 2)
before = H.text()
H.keys("M-down")
H.eq(H.text(), "# Top\n\n- a\n- d\n- b\n  - c\n", "M-Down moves item with children")
H.eq(buf:byte_to_line(H.point()), 4, "cursor moves with item")
undo_restores(before, "move item")

-- Checkboxes and M-S-RET checkbox item.
fresh("- [ ] a\n- [x] b\n", 0, 2)
before = H.text()
H.keys("C-c C-c")
H.eq(H.text(), "- [x] a\n- [x] b\n", "checkbox toggles off -> on")
undo_restores(before, "checkbox toggle")
fresh("- [x] a\n- [ ] b\n", 0, 2)
H.keys("C-c C-c")
H.eq(H.text(), "- [ ] a\n- [ ] b\n", "checkbox toggles on -> off")

fresh("- [ ] a\n- [x] b\n", 0, 2)
H.keys("M-S-enter")
H.eq(H.text(), "- [ ] a\n- [ ] \n- [x] b\n", "M-S-RET inserts a checkbox item")
fresh("1. [ ] a\n", 0, 3)
H.keys("M-S-enter")
H.eq(H.text(), "1. [ ] a\n2. [ ] \n", "M-S-RET renumbers an ordered checkbox item")

-- ---------------------------------------------------------------------------
-- 5. Links
-- ---------------------------------------------------------------------------
fresh("hello world\n", 0)
view.current():set_mark(0, true)
view.current():set_point(5)
before = H.text()
H.keys("C-c C-l")
H.type("https://e.org/a b(c)")
H.keys("enter")
H.keys("enter")
H.eq(H.text(), "[hello](<https://e.org/a b(c)>) world\n",
  "link wraps a URL with spaces/parens in <...>")
undo_restores(before, "link insert")

fresh("x\n", 0)
H.keys("C-c C-l")
H.type("https://example.org")
H.keys("enter")
H.keys("enter")
H.eq(H.text(), "[https://example.org](https://example.org)x\n", "link without description")

fresh("see [Old](https://old.example) here\n", 0, 8)
H.keys("C-c C-l")
H.keys("C-a C-k")
H.type("https://new.example")
H.keys("enter")
H.keys("C-a C-k")
H.type("New")
H.keys("enter")
H.eq(H.text(), "see [New](https://new.example) here\n", "C-c C-l edits an existing link")

-- Web links use the shared opener; shell:/elisp: are refused.
fresh("[web](https://example.org/x) [sh](shell:echo hi) [el](elisp:(foo))\n", 0, 3)
local orig_start, calls = proc.start, {}
proc.start = function(opts)
  calls[#calls + 1] = opts.cmd
  return { running = true }
end
H.keys("C-c C-o")
H.eq(calls[1] and calls[1][1], "xdg-open", "web link opener is xdg-open")
H.eq(calls[1] and calls[1][2], "https://example.org/x", "web link target")
view.current():set_point(at(0, 40))
H.keys("C-c C-o")
H.ok(not calls[2], "shell: link not run")
H.view():set_point(at(0, 65))
H.keys("C-c C-o")
H.ok(not calls[2], "elisp: link not run")
proc.start = orig_start

-- GitHub-style heading anchors in the same file (punctuation, duplicates, unicode).
fresh("# Hello, World!\nbody\n\n# Café\nbody\n\n# Café\nbody\n\n[go](#café)\n\n[dup](#café-1)\n\n[hc](#hello-world)\n", 0, 0)
local function anchor_jump(line_text)
  for l = 0, buf:line_count() - 1 do
    if buf:line_text(l) == line_text then return l end
  end
end
local function jump_link(link_text)
  local l = anchor_jump(link_text)
  view.current():set_point(buf:line_to_byte(l) + 2)
  H.keys("C-c C-o")
  return buf:byte_to_line(H.point())
end
H.eq(jump_link("[go](#café)"), 3, "unicode anchor jumps to first Café heading")
H.eq(jump_link("[dup](#café-1)"), 6, "duplicate headline gets -1 anchor")
H.eq(jump_link("[hc](#hello-world)"), 0, "punctuation is stripped from anchors")

-- File links relative to the file, with #heading anchor and reference links.
write(dir .. "/target.md", "# Target Heading\nbody\n")
local main_path = dir .. "/main.md"
local file_buf = buffer.new("main.md")
view.current():set_buffer(file_buf)
buffer.set_current(file_buf)
modes.set_major(file_buf, "markdown-mode")
file_buf.path = buffer.normalize_path(main_path)
H.set_text("[file](target.md#target-heading)\n", 0)
if file_buf.treesit_lang then treesit.detach(file_buf) end
buf = file_buf
view.current():set_point(3)
H.keys("C-c C-o")
H.eq(H.buf().path, buffer.normalize_path(dir .. "/target.md"), "relative file link opens file")
H.eq(H.buf():byte_to_line(H.point()), 0, "relative file link jumps to #anchor")

local ref_buf = buffer.new("ref.md")
view.current():set_buffer(ref_buf)
buffer.set_current(ref_buf)
modes.set_major(ref_buf, "markdown-mode")
ref_buf.path = buffer.normalize_path(dir .. "/ref.md")
H.set_text("[see][r]\n\n[r]: target.md#target-heading\n", 0)
if ref_buf.treesit_lang then treesit.detach(ref_buf) end
buf = ref_buf
view.current():set_point(3)
H.keys("C-c C-o")
H.eq(H.buf().path, buffer.normalize_path(dir .. "/target.md"), "reference link opens target")
H.eq(H.buf():byte_to_line(H.point()), 0, "reference link jumps to anchor")

-- ---------------------------------------------------------------------------
-- 6. Emphasis
-- ---------------------------------------------------------------------------
for _, pair in ipairs {
  { "b", "**", "bold" }, { "i", "*", "italic" }, { "s", "~~", "strike" },
  { "~", "~~", "strike raw" }, { "c", "`", "code" }, { "`", "`", "code raw" },
} do
  fresh("hello\n", 0)
  view.current():set_mark(0, true)
  view.current():set_point(5)
  H.keys("C-c C-x C-f")
  H.type(pair[1])
  H.eq(H.text(), pair[2] .. "hello" .. pair[2] .. "\n", "emphasis " .. pair[3])
  view.current():set_mark(0, true)
  view.current():set_point(#pair[2] * 2 + 5)
  H.keys("C-c C-x C-f")
  H.type(pair[1])
  H.eq(H.text(), "hello\n", "unwrap " .. pair[3])
end

fresh("hello\n", 0)
view.current():set_mark(0, true)
view.current():set_point(5)
H.keys("C-c C-x C-f")
H.type("*")
H.eq(H.text(), "hello\n", "raw * is ambiguous and not accepted")
H.ok(H.echo():find("Not an emphasis marker", 1, true), "ambiguous marker explains")

-- Code containing backticks uses a longer fence.
fresh("a `b` c\n", 0)
view.current():set_mark(0, true)
view.current():set_point(7)
H.keys("C-c C-x C-f")
H.type("c")
H.eq(H.text(), "``a `b` c``\n", "code with backticks uses a longer fence")
view.current():set_mark(0, true)
view.current():set_point(buf:len() - 1)
H.keys("C-c C-x C-f")
H.type("c")
H.eq(H.text(), "a `b` c\n", "longer code fence unwraps")

-- Markers around the selection.
fresh("**hello**\n", 0)
view.current():set_mark(2, true)
view.current():set_point(7)
H.keys("C-c C-x C-f")
H.type("b")
H.eq(H.text(), "hello\n", "unwraps markers around selection")

fresh("héllo wörld\n", 0)
view.current():set_mark(0, true)
view.current():set_point(6)
H.keys("C-c C-x C-f")
H.type("i")
H.eq(H.text(), "*héllo* wörld\n", "multi-byte emphasis wrap")
view.current():set_mark(0, true)
view.current():set_point(8)
H.keys("C-c C-x C-f")
H.type("i")
H.eq(H.text(), "héllo wörld\n", "multi-byte emphasis unwrap")

-- ---------------------------------------------------------------------------
-- 7. Heading list with preview
-- ---------------------------------------------------------------------------
fresh("# Alpha\nbody\n## Beta\n# Gamma\n", 0, 2)
H.keys("M-g i")
H.ok(prompt.active(), "heading prompt open")
H.eq(H.minibuffer(), "heading: ")
H.type("Gamma")
H.keys("enter")
H.ok(not prompt.active(), "heading prompt closed")
H.eq(buf:byte_to_line(H.point()), 3, "picked heading reached")
fresh("# A\n## B\n", 0)
H.keys("C-c C-j")
H.ok(prompt.active(), "C-c C-j opens heading list")
H.keys("escape")

-- ---------------------------------------------------------------------------
-- 8. Read-only, narrowed, CRLF, no final newline, UTF-8
-- ---------------------------------------------------------------------------
fresh("# A\nbody\n# B\ntext\n- [ ] item\n", 0)
buf.read_only = true
before = H.text()
for _, keys in ipairs {
  "M-enter", "C-enter", "M-S-enter", "M-left", "M-right", "M-S-left",
  "M-S-right", "M-up", "M-down", "C-c C-c",
} do
  view.current():set_point(at(0))
  H.keys(keys)
  H.eq(H.text(), before, "read-only: " .. keys .. " changes nothing")
end
H.keys("C-c C-l")
H.ok(not prompt.active(), "read-only: link prompt not opened")
H.ok(H.echo():find("read%-only") ~= nil, "read-only explains: " .. tostring(H.echo()))
buf.read_only = false

fresh("# A\nbody\n# B\ntext\n", 0)
narrow.narrow(buf, 0, buf:line_to_byte(2))
view.current():set_point(at(0))
before = H.text()
H.keys("M-down")
H.eq(H.text(), before, "narrowed: move past outside sibling does nothing")
H.ok(H.echo():find("narrowed", 1, true), "narrowed explains: " .. tostring(H.echo()))
H.keys("M-enter")
H.ok(H.text():find("# B\ntext\n", 1, true), "narrowed edit keeps outside text intact")
narrow.widen(buf)

local crlf_path = dir .. "/crlf.md"
write(crlf_path, "# A\r\nbody\r\n# B")
local fbuf = open_via_prompt(crlf_path)
H.eq(fbuf.major_mode, "markdown-mode", "CRLF .md gets markdown-mode")
H.eq(fbuf:text(), "# A\nbody\n# B", "CRLF held as \\n")
view.current():set_point(fbuf:line_to_byte(2))
H.keys("M-enter")
H.eq(fbuf:text(), "# A\nbody\n# B\n# ", "edit on CRLF Markdown file")
H.keys("C-x C-s")
H.eq(slurp(crlf_path), "# A\r\nbody\r\n# B\r\n# ", "saved back with CRLF")

-- ---------------------------------------------------------------------------
-- 9. Random structure commands on random documents
-- ---------------------------------------------------------------------------
local seed = 424242
math.randomseed(seed)
local function rnd(n) return math.random(n) end
local WORDS = { "alpha", "beta", "gamma", "delta", "héllo", "wörld", "x" }
local function word()
  local w = WORDS[rnd(#WORDS)]
  if w == "x" then w = "item" .. rnd(9) end
  return w
end

local function random_doc()
  local lines = { "Preamble line " .. word(), "" }
  local function blank()
    if #lines > 0 and lines[#lines] ~= "" then lines[#lines + 1] = "" end
  end
  local nblocks = rnd(5) + 3
  for block = 1, nblocks do
    local kind = rnd(10)
    if block == 1 and (kind < 1 or kind > 3) then kind = rnd(3) end
    if kind == 1 or kind == 2 then
      blank()
      local lv = rnd(6)
      local title = word()
      if rnd(5) == 0 then title = "" end
      if rnd(4) == 0 then
        lines[#lines + 1] = string.rep("#", lv) .. " " .. title .. " " .. string.rep("#", lv)
      else
        lines[#lines + 1] = string.rep("#", lv) .. " " .. title
      end
      lines[#lines + 1] = "body " .. word()
    elseif kind == 3 then
      blank()
      local title = word()
      local ch = rnd(2) == 1 and "=" or "-"
      lines[#lines + 1] = title
      lines[#lines + 1] = string.rep(ch, math.max(1, #title + rnd(3)))
      lines[#lines + 1] = "setext body " .. word()
    elseif kind == 4 then
      blank()
      lines[#lines + 1] = "text " .. word() .. " with **" .. word() .. "** and `" .. word() .. "`"
    elseif kind == 5 then
      blank()
      lines[#lines + 1] = "```lua"
      lines[#lines + 1] = "# fake heading " .. word()
      lines[#lines + 1] = "print(" .. rnd(9) .. ")"
      lines[#lines + 1] = "```"
    elseif kind == 6 then
      blank()
      local marker = rnd(3) == 1 and "- " or (rnd(2) == 1 and "1. " or "2. ")
      lines[#lines + 1] = marker .. (rnd(2) == 1 and "[ ] " or "") .. word()
      if rnd(2) == 1 then
        local nested = rnd(2) == 1 and "  - " or "  1. "
        lines[#lines + 1] = nested .. (rnd(2) == 1 and "[x] " or "") .. word()
      end
      if rnd(2) == 1 then
        lines[#lines + 1] = (marker:find("1%.") and "2. " or marker) .. word()
      end
    elseif kind == 7 then
      blank()
      lines[#lines + 1] = "---"
      blank()
    elseif kind == 8 then
      blank()
      lines[#lines + 1] = "[ref]: https://example.org/" .. word()
    elseif kind == 9 then
      blank()
      lines[#lines + 1] = "para " .. word()
      lines[#lines + 1] = "continued " .. word()
    else
      blank()
      lines[#lines + 1] = "# " .. word()
    end
  end
  local text = table.concat(lines, "\n")
  if rnd(3) ~= 0 then text = text .. "\n" end
  return text
end

local function content_lines(text)
  local out = {}
  for line in (text .. "\n"):gmatch("(.-)\n") do
    if not line:match("^%s*$") then
      local s = line
      local is_rule = s:match("^%s*[=-]+%s*$") ~= nil
      if not is_rule then
        s = s:gsub("^%s*#+%s*", "")
        s = s:gsub("%s+#+%s*$", "")
        s = s:gsub("^%s*[-+*]%s+", "")
        s = s:gsub("^%s*%d+[.)]%s+", "")
        s = s:gsub("^%s+", "")
        s = s:gsub("^%[([ xX])%]%s*", "")
        if s:match("%S") then out[#out + 1] = s end
      end
    end
  end
  table.sort(out)
  return table.concat(out, "\n")
end

local function headings_match(before_t, after_t)
  local a = table.sort(heading_list(before_t))
  local b = table.sort(heading_list(after_t))
  if #a == #b then
    for i = 1, #a do if a[i] ~= b[i] then return false end end
    return true
  end
  if #b == #a + 1 then
    local ai = 1
    local removed_empty = false
    for i = 1, #b do
      if ai <= #a and b[i] == a[ai] then
        ai = ai + 1
      elseif b[i] == "" and not removed_empty then
        removed_empty = true
      else
        return false
      end
    end
    return removed_empty and ai > #a
  end
  return false
end

local CMDS = {
  "M-left", "M-right", "M-S-left", "M-S-right", "M-up", "M-down",
  "M-enter", "C-enter", "M-S-enter", "tab", "S-tab", "C-c C-c",
}
local total = 0
local headings_compared = 0
for _doc = 1, 30 do
  local src = random_doc()
  fresh(src, 0)
  for _step = 1, 100 do
    local line_count = buf:line_count()
    local line = rnd(line_count) - 1
    local ls = buf:line_to_byte(line)
    local le = select(2, buf:line_bounds(line))
    local col = rnd(math.max(0, le - ls) + 1) - 1
    local keys = CMDS[rnd(#CMDS)]
    if keys == "tab" then col = 0 end
    view.current():set_point(ls + col)
    local before_text = H.text()
    local before_content = content_lines(before_text)
    local before_heads = heading_list(before_text)
    headings_compared = headings_compared + #before_heads
    H.keys(keys)
    total = total + 1
    local after_text = H.text()
    H.eq(content_lines(after_text), before_content,
      "no non-blank line content disappears after " .. keys .. " (#" .. total .. ")")
    local after_heads = heading_list(after_text)
    table.sort(before_heads)
    local same = #before_heads == #after_heads
    if same then
      for i = 1, #before_heads do
        if before_heads[i] ~= after_heads[i] then same = false break end
      end
    end
    local inserted = false
    if not same and #after_heads == #before_heads + 1 then
      local ai, removed_empty = 1, false
      inserted = true
      for i = 1, #after_heads do
        if ai <= #before_heads and after_heads[i] == before_heads[ai] then
          ai = ai + 1
        elseif after_heads[i] == "" and not removed_empty then
          removed_empty = true
        else
          inserted = false
          break
        end
      end
      if not (removed_empty and ai > #before_heads) then inserted = false end
    end
    H.ok(same or inserted,
      "headings keep count and titles after " .. keys .. " (#" .. total .. ")\nBEFORE["
      .. table.concat(before_heads, "|") .. "]\nAFTER[" .. table.concat(after_heads, "|")
      .. "]\nTEXT" .. string.format("%q", after_text))
    if after_text ~= before_text then
      H.keys("C-/")
      H.eq(H.text(), before_text, "undo restores exact text after " .. keys .. " (#" .. total .. ")")
      H.keys("M-_")
      H.eq(H.text(), after_text, "redo restores command result after " .. keys)
    end
  end
end
H.ok(total >= 3000, "at least 3000 random structure commands: " .. total)
H.ok(headings_compared > 1000, "more than 1000 real headings compared: " .. headings_compared)

-- Guard refusals: preflight sees the candidate would lose the new heading, applies
-- nothing, leaves cursor/folds alone, and leaves no undo step behind.
fresh("# A\npara\n```lua\n", 0, 0)
H.keys("M-enter")
H.eq(H.text(), "# A\n# \npara\n```lua\n", "first heading insertion succeeds")
local before_refusal = H.text()
view.current():set_point(buf:line_to_byte(3))
local cursor_before = H.point()
H.keys("M-enter")
H.eq(H.text(), before_refusal, "guard refuses a heading swallowed by an unclosed fence")
H.eq(H.point(), cursor_before, "refusal keeps cursor")
H.ok(H.echo():find("^Not inserted:") ~= nil, "refusal explains action: " .. H.echo())
H.ok(H.echo():find("unclosed code block", 1, true) ~= nil
  or H.echo():find("swallow", 1, true) ~= nil, "refusal gives the reason: " .. H.echo())
H.keys("C-/")
H.eq(H.text(), "# A\npara\n```lua\n", "no undo step left by refusal (next undo reverts the prior command)")

-- TAB fallback indent breaking front matter is refused; a heading inside a closed fence
-- is placed after the fence.
fresh("---\ntitle: doc\n  # A\n---\n    - n\n", 0, 0)
local before_tab = H.text()
H.keys("tab")
H.eq(H.text(), before_tab, "guard refuses indent that exposes a heading from front matter")
H.ok(H.echo():find("^Not indented:") ~= nil, "indent refusal explains action: " .. H.echo())
fresh("# H\n```lua\ncode\n```\nbody\n", 2, 0)
H.keys("M-enter")
H.eq(H.text(), "# H\n```lua\ncode\n```\n# \nbody\n",
  "M-RET inside a closed fence inserts the heading after the fence")

-- Guard refusal on a move: the moved lines contain a fence that would swallow a heading.
fresh("| a | b |\n- [ ] t\n<div>\n- a\npara two\n> # in quote\n\n[x][r]\n- \n[x][r]\né世 text\n-----\n```lua\n| a | b |\n> quote\n-----\n", 7, 0)
local before_move = H.text()
local before_folds = folds()
H.keys("M-down")
H.eq(H.text(), before_move, "refusal leaves text byte-identical")
H.eq(folds(), before_folds, "refusal leaves folds unchanged")
H.ok(H.echo():find("^Not moved:") ~= nil, "move refusal explains action: " .. H.echo())
H.ok(H.echo():find("swallow", 1, true) ~= nil, "move refusal gives the reason: " .. H.echo())

print("markdown editing tests: ok (" .. total .. " random structure commands, "
  .. headings_compared .. " headings compared)")
