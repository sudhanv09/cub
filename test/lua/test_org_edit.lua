-- Org editing commands: colours, folding, headings, lists, links, emphasis, picker,
-- read-only/narrow/CRLF/UTF-8 handling, a random structure fuzz and undo.
-- Like the rest of the Lua suite this runs on the interpreter path: no trace warm-up in
-- short one-shot tests, and one code path for random operations.  The tests were also
-- checked with the JIT on (removing this line) and pass there too.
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
local config = require "config"

local dir = "build/test_org_edit_tmp"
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

local buf = H.buf()
buf.name = "test.org"

local function use(b)
  H.view():set_buffer(b)
  buffer.set_current(b)
  return b
end

local function reset(src, line, col)
  if narrow.active(buf) then narrow.widen(buf) end
  buf.read_only = false
  use(buf)
  H.set_text(src or "", 0)
  modes.set_major(buf, "org-mode")
  fold.open_all(H.view())
  if line then
    local ls = buf:line_to_byte(line)
    local le = select(2, buf:line_bounds(line))
    H.view():set_point(math.min(ls + (col or 0), le))
  end
  return buf
end

local function at(line, col) return buf:line_to_byte(line) + (col or 0) end

local function folds(v)
  local rs = fold.ranges(v or H.view())
  local parts = {}
  for i = 1, #rs do parts[i] = rs[i][1] .. "-" .. rs[i][2] end
  return table.concat(parts, ",")
end

local function face_names(v)
  local out = {}
  for _, s in ipairs(decor.spans(v or H.view(), "org")) do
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

-- ---------------------------------------------------------------------------
-- 1. org-mode auto selection and colours, visible range only
-- ---------------------------------------------------------------------------
local org_src = table.concat({
  "* Heading 1",
  "** Heading two",
  "Text with *bold*, /italic/, _under_, +strike+, ~code~, =verbatim=, [[https://example.org][link]] and <https://e.org>.",
  "#+KEYWORD: value",
  "# comment line",
  ":PROPERTIES:",
  ":CUSTOM_ID: sample",
  ":END:",
  "#+begin_src lua",
  "print(1)",
  "#+end_src",
  ":MYDRAWER:",
  "inside",
  ":END:",
  "- [ ] unchecked",
  "- [X] checked",
  "",
}, "\n")
reset(org_src, 0)
H.eq(buf.major_mode, "org-mode", "org-mode for .org")
H.eq(keymap.lookup("tab"), "doc_cycle", "TAB is doc_cycle in Org buffers")
H.eq(keymap.lookup("S-tab"), "doc_global_cycle", "S-TAB is doc_global_cycle in Org buffers")
H.eq(keymap.lookup("M-up"), "doc_move_subtree_up", "M-Up is Org's in Org buffers")
H.eq(keymap.lookup("M-down"), "doc_move_subtree_down", "M-Down is Org's in Org buffers")
H.eq(keymap.lookup("M-g i"), "doc_headings", "M-g i picks headings in Org buffers")
modes.set_major(buf, "fundamental-mode")
H.eq(keymap.lookup("tab"), "indent", "TAB stays indent outside Org")
H.eq(keymap.lookup("M-up"), "move_line_up", "M-Up stays move_line_up outside Org")
H.eq(keymap.lookup("M-g i"), "lsp_symbols", "M-g i stays lsp_symbols outside Org")
modes.set_major(buf, "org-mode")
H.view():sync()
local names = face_names()
for _, name in ipairs {
  "org_heading_1", "org_heading_2", "org_strong", "org_italic", "org_underline",
  "org_strike", "org_code", "org_link", "org_keyword", "org_comment", "org_drawer",
  "org_block_marker", "org_block_body", "org_checkbox",
} do
  H.ok(names[name], "highlighted face present: " .. name)
end
H.eq(faces.resolve("org_block_body").bg, faces.resolve("code").bg, "block body uses the code background")
H.eq(faces.resolve("org_block_body").fg, faces.resolve("default").fg, "block body uses default text colour")
H.eq(faces.resolve("org_block_marker").fg, faces.resolve("shadow").fg, "block markers are muted")
-- Check the begin/end lines and body of a source block specifically.
reset("* H\n#+begin_src lua\nprint(1)\n#+end_src\n", 0)
H.view():sync()
local body_face, marker_lines = faces.id("org_block_body"), 0
local marker_face = faces.id("org_block_marker")
local body_seen = false
for _, sp in ipairs(decor.spans(H.view(), "org")) do
  if sp.face == marker_face then marker_lines = marker_lines + 1 end
  if sp.face == body_face then body_seen = true end
end
H.eq(marker_lines, 2, "begin and end lines are muted markers")
H.ok(body_seen, "source block body has the code background face")
local ri = faces.resolve("org_italic")
H.eq(ri.italic, true, "italic marker gets the italic style")
local ru = faces.resolve("org_underline")
H.eq(ru.underline, true, "underline marker gets an underline")
local rs = faces.resolve("org_strike")
H.eq(rs.fg, faces.resolve("shadow").fg, "strike marker uses the muted colour")

-- Heading extras: TODO/DONE keyword, statistics cookie and tags get their own faces.
reset("* TODO Heading [2/3] :tag:two_2:\n* DONE Finished :x:\n", 0)
H.view():sync()
local found = {}
for _, sp in ipairs(decor.spans(H.view(), "org")) do
  local rec = faces.get_by_id(sp.face)
  local text = buf:read(sp.start, sp.finish - sp.start)
  if rec then found[rec.name .. ":" .. text] = true end
end
H.ok(found["org_todo_keyword:TODO"], "TODO keyword has its own face")
H.ok(found["org_todo_keyword:DONE"], "DONE keyword has its own face")
H.ok(found["org_cookie:[2/3]"], "heading cookie has its own face")
H.ok(found["org_tag::tag:two_2:"], "heading tags have their muted face")
H.eq(faces.resolve("org_tag").fg, faces.resolve("shadow").fg, "tags are muted")

-- Visible range only: a far-away heading is not decorated until scrolled into view.
local parts = { "* Top\n" }
for i = 1, 200 do parts[#parts + 1] = "plain line " .. i .. "\n" end
parts[#parts + 1] = "** Bottom\n"
reset(table.concat(parts), 0)
H.view().scroll_line = 0
H.view():sync()
H.ok(not face_names().org_heading_2, "far heading not decorated")
H.view():set_point(buf:len() - 1)
H.view():sync()
H.ok(face_names().org_heading_2, "scrolled heading decorated")

-- ---------------------------------------------------------------------------
-- 2. Folding: headings, drawers/blocks, TAB elsewhere, S-TAB
-- ---------------------------------------------------------------------------
reset("* A\nbody\n** B\ntext\n* C\n", 0)
local before = H.text()
H.keys("tab")
H.eq(folds(), "0-3", "TAB folds heading")
H.eq(H.text(), before, "folding does not change text")
H.keys("tab")
H.eq(folds(), "2-3", "TAB shows children")
H.keys("tab")
H.eq(folds(), "", "TAB shows subtree")
H.keys("tab")
H.eq(folds(), "0-3", "TAB folds again")
reset("* A\nbody\n** B\ntext\n* C\n", 0)
H.keys("S-tab")
H.eq(folds(), "0-3", "S-TAB overview")
H.keys("S-tab")
H.eq(folds(), "0-1,2-3", "S-TAB contents")
H.keys("S-tab")
H.eq(folds(), "", "S-TAB all")

reset("* H\n#+begin_src lua\nprint(1)\n#+end_src\n:MYDRAWER:\ninside\n:END:\n", 1)
H.keys("tab")
H.eq(folds(), "1-3", "TAB folds block at first line")
H.keys("tab")
H.eq(folds(), "", "TAB opens block")
H.view():set_point(at(4))
H.keys("tab")
H.eq(folds(), "4-6", "TAB folds drawer at first line")
H.keys("tab")
H.eq(folds(), "", "TAB opens drawer")

-- TAB elsewhere keeps normal indent behaviour and does not fold.
reset("* H\ntext\n", 1)
local unit = config.indent_with_tabs and "\t" or string.rep(" ", config.indent_width)
H.keys("tab")
H.eq(H.text(), "* H\n" .. unit .. "text\n", "TAB elsewhere indents")
H.eq(folds(), "", "TAB elsewhere creates no fold")

-- ---------------------------------------------------------------------------
-- 3. Headings: M-RET, C-RET, promote/demote, subtree, move, empty, EOF
-- ---------------------------------------------------------------------------
reset("* A\nbody\n** B\ntext\n* C\n", 0)
before = H.text()
H.keys("M-enter")
H.eq(H.text(), "* A\n* \nbody\n** B\ntext\n* C\n", "M-RET inserts same-level heading")
H.eq(buf:byte_to_line(H.point()), 1, "cursor on new heading")
H.eq(H.point() - buf:line_to_byte(1), 2, "cursor after stars and space")
undo_restores(before, "M-RET heading")

reset("* A\nbody\n** B\ntext\n* C\n", 0)
before = H.text()
H.keys("C-enter")
H.eq(H.text(), "* A\nbody\n** B\ntext\n* \n* C\n", "C-RET inserts after subtree")
H.eq(buf:byte_to_line(H.point()), 4, "cursor on new heading")
undo_restores(before, "C-RET")

reset("* \n* \n", 0)
H.keys("M-enter")
H.eq(H.text(), "* \n* \n* \n", "M-RET with empty heading")
reset("* \n", 0)
H.keys("M-right")
H.eq(H.text(), "** \n", "demote empty heading")
H.keys("M-left")
H.eq(H.text(), "* \n", "promote empty heading")
H.keys("M-left")
H.eq(H.text(), "* \n", "never promote below level 1")
H.ok(H.echo():find("level 1", 1, true), "promote below 1 explains")

reset("** A\nbody\n* B\n", 0)
before = H.text()
H.keys("M-left")
H.eq(H.text(), "* A\nbody\n* B\n", "M-Left promotes heading")
undo_restores(before, "promote")

reset("* A\nbody\n", 0)
before = H.text()
H.keys("M-right")
H.eq(H.text(), "** A\nbody\n", "M-Right demotes heading")
undo_restores(before, "demote")

-- Multi-byte heading and item text.
reset("* héllo wörld\n- café\n", 0)
before = H.text()
H.keys("M-right")
H.eq(H.text(), "** héllo wörld\n- café\n", "multi-byte heading demote")
H.keys("M-left")
H.eq(H.text(), before, "multi-byte heading promote")
H.view():set_point(at(1, 2))
H.keys("M-enter")
H.eq(H.text(), "* héllo wörld\n- café\n- \n", "multi-byte list item insert")

reset("* A\nbody\n** B\ntext\n", 0)
before = H.text()
H.keys("M-S-right")
H.eq(H.text(), "** A\nbody\n*** B\ntext\n", "M-S-Right demotes subtree")
undo_restores(before, "subtree demote")
H.keys("M-S-right")
H.keys("M-S-left")
H.eq(H.text(), before, "M-S-Left restores subtree")
reset("* A\nbody\n** B\n", 0)
before = H.text()
H.keys("M-S-left")
H.eq(H.text(), before, "subtree promote at level 1 does nothing")
H.ok(H.echo():find("level 1", 1, true))

reset("* A\nbody\n* B\ntext\n* C\nend\n", 0)
before = H.text()
H.keys("M-down")
H.eq(H.text(), "* B\ntext\n* A\nbody\n* C\nend\n", "M-Down moves subtree past sibling")
H.keys("M-up")
H.eq(H.text(), before, "M-Up restores subtree order")
H.keys("M-down")
undo_restores(before, "move subtree down")

-- File without a final newline: moving its last subtree up must not glue lines.
reset("* A\nbody\n* B", 2)
before = H.text()
H.keys("M-up")
H.eq(H.text(), "* B\n* A\nbody", "no final newline stays, lines not glued")
H.ok(H.text():sub(-1) ~= "\n", "file still has no final newline")
undo_restores(before, "move last subtree up")

-- A folded subtree being moved keeps its fold at the new position.
reset("* A\nbody\n* B\ntext\n", 0)
H.keys("tab")
H.eq(folds(), "0-1", "A folded before move")
H.keys("M-down")
H.eq(H.text(), "* B\ntext\n* A\nbody\n", "folded subtree moved down")
H.eq(folds(), "2-3", "fold follows moved subtree")
undo_restores("* A\nbody\n* B\ntext\n", "undo folded move")

-- ---------------------------------------------------------------------------
-- 4. Lists: RET, M-RET, renumber, indent/outdent, move, checkbox, cookies
-- ---------------------------------------------------------------------------
reset("- a\n", 0)
H.view():set_point(at(0, 3))
H.keys("enter")
H.eq(H.text(), "- a\n\n", "RET does not continue a list")

reset("- a\n- b\n", 0, 2)
before = H.text()
H.keys("M-enter")
H.eq(H.text(), "- a\n- \n- b\n", "M-RET inserts an unordered item")
H.eq(buf:byte_to_line(H.point()), 1, "cursor on new item")
undo_restores(before, "M-RET item")

reset("- a\n  1. x\n  2. y\n- b\n", 2, 4)
H.keys("M-enter")
H.eq(H.text(), "- a\n  1. x\n  2. y\n  3. \n- b\n", "M-RET continues nested ordered list")

reset("1. a\n2. b\n3. c\n", 0, 3)
before = H.text()
H.keys("M-enter")
H.eq(H.text(), "1. a\n2. \n3. b\n4. c\n", "ordered list renumbers after insert")
undo_restores(before, "ordered insert")

reset("1. [@5] a\n1. b\n", 0, 3)
H.keys("M-enter")
H.eq(H.text(), "5. [@5] a\n6. \n7. b\n", "[@5] counter respected")

reset("1. a\n7. [@7] b\n8. c\n", 1, 3)
before = H.text()
H.keys("M-down")
H.eq(H.text(), "1. a\n2. c\n7. [@7] b\n", "ordered renumber after move")
H.keys("M-up")
H.eq(H.text(), before, "move back restores order/numbers")

reset("- a\n- b\n  - c\n", 1, 2)
before = H.text()
H.keys("M-right")
H.eq(H.text(), "- a\n  - b\n    - c\n", "M-Right indents item with children")
H.eq(buf:byte_to_line(H.point()), 1, "cursor stays on indented item")
undo_restores(before, "indent item")
reset("- a\n- b\n  - c\n", 1, 2)
H.keys("M-right")
H.keys("M-left")
H.eq(H.text(), before, "M-Left outdents item with children")

reset("- a\n- b\n  - c\n- d\n", 1, 2)
before = H.text()
H.keys("M-down")
H.eq(H.text(), "- a\n- d\n- b\n  - c\n", "M-Down moves item with children")
H.eq(buf:byte_to_line(H.point()), 2, "cursor moves with item")
undo_restores(before, "move item")
reset("- a\n- b\n  - c\n- d\n", 1, 2)
H.keys("M-down")
H.keys("M-up")
H.eq(H.text(), before, "M-Up restores item order")

reset("* H [0/2]\n- [ ] p [0/2]\n  - [ ] a\n  - [X] b\n", 2, 4)
before = H.text()
H.keys("C-c C-c")
H.eq(H.text(), "* H [0/1]\n- [X] p [2/2]\n  - [X] a\n  - [X] b\n",
  "checkbox toggles and updates parent and cookies")
undo_restores(before, "checkbox toggle")

reset("* H [0/2]\n- [ ] a\n- [X] b\n", 1, 2)
H.keys("C-c C-c")
H.eq(H.text(), "* H [2/2]\n- [X] a\n- [X] b\n", "heading cookie updates to [2/2]")

-- M-S-RET: checkbox item with cookies updated in the same undo step.
reset("* H [1/2]\n- [ ] a\n- [X] b\n", 1, 2)
before = H.text()
H.keys("M-S-enter")
H.eq(H.text(), "* H [1/3]\n- [ ] a\n- [ ] \n- [X] b\n",
  "M-S-RET inserts a checkbox item and updates the heading cookie")
H.eq(buf:byte_to_line(H.point()), 2, "cursor on new checkbox item")
undo_restores(before, "M-S-RET checkbox item")
reset("- [-] p [1/2]\n  - [ ] a\n  - [X] b\n", 1, 4)
H.keys("M-S-enter")
H.eq(H.text(), "- [-] p [1/3]\n  - [ ] a\n  - [ ] \n  - [X] b\n",
  "M-S-RET updates a parent item cookie")
reset("1. [ ] a\n", 0, 3)
H.keys("M-S-enter")
H.eq(H.text(), "1. [ ] a\n2. [ ] \n", "M-S-RET renumbers an ordered list")
reset("* A\nbody\n", 0, 3)
before = H.text()
H.keys("M-S-enter")
H.eq(H.text(), "* A\n* TODO \nbody\n", "M-S-RET outside lists inserts a TODO heading")
H.eq(H.point() - buf:line_to_byte(1), 7, "cursor after TODO heading prefix")
undo_restores(before, "M-S-RET TODO heading")

reset("* H [0%]\n- [ ] a\n- [X] b\n- [ ] c\n", 1, 3)
H.keys("C-c C-c")
H.eq(H.text(), "* H [66%]\n- [X] a\n- [X] b\n- [ ] c\n", "percentage cookie updates")

-- ---------------------------------------------------------------------------
-- 5. Links
-- ---------------------------------------------------------------------------
reset("hello world\n", 0)
H.view():set_mark(0, true)
H.view():set_point(5)
before = H.text()
H.keys("C-c C-l")
H.type("https://example.org")
H.keys("enter")
H.keys("enter")
H.eq(H.text(), "[[https://example.org][hello]] world\n", "link uses selection as description")
H.eq(H.point(), 30, "cursor after inserted link")
undo_restores(before, "link insert")
-- C-c C-l with no description and no selection inserts [[URL]].
reset("x\n", 0)
H.keys("C-c C-l")
H.type("https://example.org")
H.keys("enter")
H.keys("enter")
H.eq(H.text(), "[[https://example.org]]x\n", "link without description")

reset("see [[https://old.example][Old]] here\n", 0, 8)
H.keys("C-c C-l")
-- URL prompt has old target as initial text: replace it.
H.keys("C-a C-k")
H.type("https://new.example")
H.keys("enter")
H.keys("C-a C-k")
H.type("New")
H.keys("enter")
H.eq(H.text(), "see [[https://new.example][New]] here\n", "C-c C-l edits an existing link")

-- Web links use the opener through the process module.
reset("[[https://example.org/x]]\n", 0, 5)
local proc = require "proc"
local orig_start, calls = proc.start, {}
proc.start = function(opts)
  calls[#calls + 1] = opts.cmd
  return { running = true }
end
H.keys("C-c C-o")
H.eq(calls[1] and calls[1][1], "xdg-open", "web link opener is xdg-open")
H.eq(calls[1] and calls[1][2], "https://example.org/x", "web link target")

-- shell: and elisp: links are never run.
reset("[[shell:echo hi]] [[elisp:(foo)]]\n", 0, 6)
H.keys("C-c C-o")
H.ok(not calls[2], "shell link not run")
H.ok(H.echo():find("Refusing", 1, true), "shell link refusal echoed")
H.view():set_point(at(0, 25))
H.keys("C-c C-o")
H.ok(not calls[2], "elisp link not run")
proc.start = orig_start

-- Internal: heading, CUSTOM_ID, target.
reset("* One\n* Two\n[[*Two]]\n", 2, 3)
H.keys("C-c C-o")
H.eq(buf:byte_to_line(H.point()), 1, "heading link jumps")

reset("* Head\n:PROPERTIES:\n:CUSTOM_ID: cid\n:END:\ntext [[#cid]]\n", 4, 8)
H.keys("C-c C-o")
H.eq(buf:byte_to_line(H.point()), 0, "CUSTOM_ID link jumps")

reset("<<my target>>\nsee [[my target]]\n", 1, 8)
H.keys("C-c C-o")
H.eq(buf:byte_to_line(H.point()), 0, "target link jumps")

-- File links in cub with ::line and ::*Heading.
local tf = dir .. "/target.org"
write(tf, "* Target\nbody\n** Deep\nend\n")
reset("[[file:" .. tf .. "::3]]\n", 0, 5)
H.keys("C-c C-o")
H.eq(H.buf().path, buffer.normalize_path(tf), "file link opens file")
H.eq(H.buf().major_mode, "org-mode", "opened file has org-mode")
H.eq(H.buf():byte_to_line(H.point()), 2, "file link ::3 lands on line 3")
use(buf)
reset("[[file:" .. tf .. "::*Deep]]\n", 0, 5)
H.keys("C-c C-o")
H.eq(H.buf().path, buffer.normalize_path(tf), "file link with heading opens file")
H.eq(H.buf():byte_to_line(H.point()), 2, "file link ::*Deep lands on heading")

-- ---------------------------------------------------------------------------
-- 6. Emphasis
-- ---------------------------------------------------------------------------
reset("hello world\n", 0)
H.view():set_mark(0, true)
H.view():set_point(5)
before = H.text()
H.keys("C-c C-x C-f")
H.type("*")
H.eq(H.text(), "*hello* world\n", "emphasis wraps selection")
H.eq(H.point(), 7, "cursor after wrapping")
undo_restores(before, "emphasis wrap")
H.view():set_mark(0, true)
H.view():set_point(5)
H.keys("C-c C-x C-f")
H.type("*")
H.eq(H.text(), "*hello* world\n", "emphasis wrap again")
H.keys("C-c C-x C-f")
H.type("*")
H.eq(H.text(), "hello world\n", "emphasis unwraps wrapped selection")

-- Multi-byte word and selection.
reset("héllo wörld\n", 0)
H.view():set_mark(0, true)
H.view():set_point(6) -- "héllo" is 6 bytes
H.keys("C-c C-x C-f")
H.type("/")
H.eq(H.text(), "/héllo/ wörld\n", "multi-byte emphasis wrap")
H.keys("C-c C-x C-f")
H.type("/")
H.eq(H.text(), "héllo wörld\n", "multi-byte emphasis unwrap")

-- Emphasis around the selection (markers just outside it).
reset("*hello*\n", 0)
H.view():set_mark(1, true)
H.view():set_point(6)
H.keys("C-c C-x C-f")
H.type("*")
H.eq(H.text(), "hello\n", "unwraps markers around selection")

-- ---------------------------------------------------------------------------
-- 7. Heading list with preview
-- ---------------------------------------------------------------------------
reset("* Alpha\nbody\n** Beta\n* Gamma\n", 0, 2)
H.keys("C-c C-j")
H.ok(prompt.active(), "heading prompt open")
H.eq(H.minibuffer(), "heading: ")
-- The preview highlight must override the heading face's foreground.
local pv = require("window").current().view
local pv_prio, org_prio = -1, -1
for _, sp in ipairs(decor.spans(pv, "preview")) do
  if (sp.priority or 0) > pv_prio then pv_prio = sp.priority or 0 end
end
for _, sp in ipairs(decor.spans(pv, "org")) do
  if (sp.priority or 0) > org_prio then org_prio = sp.priority or 0 end
end
H.ok(pv_prio > org_prio, "preview highlight outranks document faces")
H.type("Gamma")
H.keys("enter")
H.ok(not prompt.active(), "heading prompt closed")
H.eq(buf:byte_to_line(H.point()), 3, "picked heading reached")

H.keys("M-g i")
H.ok(prompt.active(), "M-g i opens heading list in Org buffers")
H.keys("escape")
H.ok(not prompt.active())

-- ---------------------------------------------------------------------------
-- 8. Example/src blocks: escaped heading-like lines are not headings
-- ---------------------------------------------------------------------------
local block_src = table.concat({
  "* Real",
  "#+begin_example",
  ",* not heading",
  "#+end_example",
  "#+begin_src lua",
  "print(1)",
  "#+end_src",
  "** Child",
  "body",
}, "\n") .. "\n"
reset(block_src, 0)
H.keys("C-c C-j")
H.ok(prompt.active())
H.eq(H.completions(), "Real\n  Child", "block lines are not headings")
H.keys("escape")
H.keys("tab")
H.eq(folds(), "0-8", "folding follows real heading subtree only")

-- ---------------------------------------------------------------------------
-- 9. CRLF file
-- ---------------------------------------------------------------------------
local crlf_path = dir .. "/crlf.org"
write(crlf_path, "* A\r\nbody\r\n* B")
local fbuf = open_via_prompt(crlf_path)
H.eq(fbuf.major_mode, "org-mode", "CRLF .org gets org-mode")
H.eq(fbuf:text(), "* A\nbody\n* B", "CRLF held as \\n")
H.view():set_point(fbuf:line_to_byte(2))
H.keys("M-enter")
H.eq(fbuf:text(), "* A\nbody\n* B\n* ", "edit on CRLF file")
H.keys("C-x C-s")
H.eq(slurp(crlf_path), "* A\r\nbody\r\n* B\r\n* ", "saved back with CRLF")
local crlf_list = dir .. "/list.org"
write(crlf_list, "- [ ] a\r\n- [ ] b\r\n")
fbuf = open_via_prompt(crlf_list)
H.view():set_point(fbuf:line_to_byte(0) + 2)
H.keys("C-c C-c")
H.eq(fbuf:text(), "- [X] a\n- [ ] b\n", "checkbox toggle on CRLF file")
H.keys("C-x C-s")
H.eq(slurp(crlf_list), "- [X] a\r\n- [ ] b\r\n", "checkbox saved with CRLF")
use(buf)

-- ---------------------------------------------------------------------------
-- 10. Read-only buffer: nothing changes and the echo area says why
-- ---------------------------------------------------------------------------
reset("* A\nbody\n* B\ntext\n- [ ] item\n", 0)
buf.read_only = true
before = H.text()
for _, keys in ipairs {
  "M-enter", "C-enter", "M-left", "M-right", "M-S-left", "M-S-right",
  "M-up", "M-down", "C-c C-c",
} do
  H.view():set_point(at(0))
  H.keys(keys)
  H.eq(H.text(), before, "read-only: " .. keys .. " changes nothing")
end
H.keys("C-c C-l")
H.ok(not prompt.active(), "read-only: link prompt not opened")
H.eq(H.text(), before, "read-only: link changes nothing")
H.ok(H.echo():find("read%-only") ~= nil, "read-only explains: " .. tostring(H.echo()))
buf.read_only = false

-- ---------------------------------------------------------------------------
-- 11. Narrowed buffer
-- ---------------------------------------------------------------------------
reset("* A\nbody\n* B\ntext\n", 0)
narrow.narrow(buf, 0, buf:line_to_byte(2))
H.view():set_point(at(0))
before = H.text()
H.keys("M-down")
H.eq(H.text(), before, "narrowed: moving past outside sibling does nothing")
H.ok(H.echo():find("narrowed", 1, true), "narrowed explains: " .. tostring(H.echo()))
-- Editing inside the narrowed region works.
H.keys("M-enter")
H.ok(H.text():find("* B\ntext\n", 1, true), "narrowed edit keeps outside text intact")
H.eq(H.text():sub(1, 4), "* A\n", "narrowed edit keeps preceding text")
narrow.widen(buf)

-- Checkbox inside narrow: parent line outside narrow is left alone.
reset("- [ ] p [0/1]\n  - [ ] a\n", 1, 4)
local lo = buf:line_to_byte(1)
local hi = buf:len()
narrow.narrow(buf, lo, hi)
H.view():set_point(lo + 4)
H.keys("C-c C-c")
H.eq(H.text(), "- [ ] p [0/1]\n  - [X] a\n", "narrowed checkbox updates only visible part")
narrow.widen(buf)

-- ---------------------------------------------------------------------------
-- 12. Random structure commands on random documents
-- ---------------------------------------------------------------------------
local seed = 1234567
math.randomseed(seed)
local function rnd(n) return math.random(n) end
local WORDS = { "alpha", "beta", "gamma", "delta", "héllo", "wörld", "x", "" }
local function word()
  local w = WORDS[rnd(#WORDS)]
  if w == "" then w = "item" .. rnd(9) end
  return w
end

local function random_doc()
  local lines = {}
  local level = 0
  local function heading()
    local lv = rnd(3)
    if lv > level + 1 then lv = level + 1 end
    if lv < 1 then lv = 1 end
    if rnd(4) == 0 then lv = 1 end
    level = lv
    lines[#lines + 1] = string.rep("*", lv) .. " " .. word()
  end
  local nblocks = rnd(4) + 2
  if rnd(3) == 0 then lines[#lines + 1] = "preamble " .. word() end
  heading()
  for _ = 1, nblocks do
    local kind = rnd(8)
    if kind == 1 or kind == 2 then
      heading()
    elseif kind == 3 then
      lines[#lines + 1] = "text " .. word() .. " with *bold* and [[https://example.org][link]]"
    elseif kind == 4 then
      lines[#lines + 1] = "#+begin_src lua"
      lines[#lines + 1] = "print(" .. rnd(9) .. ")"
      lines[#lines + 1] = "#+end_src"
    elseif kind == 5 then
      lines[#lines + 1] = ":DRAWER:"
      lines[#lines + 1] = "inside " .. word()
      lines[#lines + 1] = ":END:"
    elseif kind == 6 then
      local marker = rnd(2) == 1 and "- " or "1. "
      lines[#lines + 1] = marker .. (rnd(2) == 1 and "[ ] " or "") .. word()
      if rnd(2) == 1 then
        local in_marker = rnd(2) == 1 and "- " or "1. "
        lines[#lines + 1] = "  " .. in_marker .. (rnd(2) == 1 and "[X] " or "") .. word()
      end
      if rnd(2) == 1 then
        lines[#lines + 1] = (marker:find("1%.") and "2. " or marker) .. word()
      end
    elseif kind == 7 then
      lines[#lines + 1] = "#+KEY: " .. word()
    else
      lines[#lines + 1] = "another " .. word() .. " line"
    end
  end
  local text = table.concat(lines, "\n")
  if rnd(3) ~= 0 then text = text .. "\n" end
  return text
end

local function norm_lines(text)
  local out = {}
  for line in (text .. "\n"):gmatch("(.-)\n") do
    local s = line
    s = s:gsub("^[ \t]*%*+[ \t]*", "")
    s = s:gsub("^[ \t]*[-+*][ \t]+", "")
    s = s:gsub("^[ \t]*%d+[.)][ \t]+", "")
    s = s:gsub("^[ \t]+", "")
    s = s:gsub("%[ %]", "[]"):gsub("%[[xX%-]%]", "[]")
    s = s:gsub("%[%d+/%d+%]", "[]"):gsub("%[%d+%%%]", "[]")
    if s:match("%S") then out[#out + 1] = s end
  end
  table.sort(out)
  return table.concat(out, "\n")
end

local function org_heading_list(text)
  local t = require("doc").parse(text, "org")
  local out = {}
  for _, sec in ipairs(t.sections) do
    if sec.has_heading and not sec.heading then t:blocks_sync(sec) end
    if sec.heading then out[#out + 1] = sec.heading.title or "" end
  end
  table.sort(out)
  return out
end

local function headings_compatible(before, after)
  if #after == #before then
    for i = 1, #before do if before[i] ~= after[i] then return false end end
    return true
  end
  if #after ~= #before + 1 then return false end
  local bi, added_empty = 1, false
  for i = 1, #after do
    if bi <= #before and after[i] == before[bi] then
      bi = bi + 1
    elseif after[i] == "" and not added_empty then
      added_empty = true
    else
      return false
    end
  end
  return added_empty and bi > #before
end

local CMDS = {
  "M-left", "M-right", "M-S-left", "M-S-right", "M-up", "M-down",
  "M-enter", "C-enter", "tab", "C-c C-c",
}
local total = 0
local headings_compared = 0
local pair_checks = 0
for doc_i = 1, 30 do
  local src = random_doc()
  reset(src, 0)
  for step = 1, 100 do
    local line_count = buf:line_count()
    local line = rnd(line_count) - 1
    local le = select(2, buf:line_bounds(line))
    local ls = buf:line_to_byte(line)
    local col = rnd(math.max(0, le - ls) + 1) - 1
    local keys = CMDS[rnd(#CMDS)]
    if keys == "tab" then col = 0 end
    H.view():set_point(ls + col)
    local before_text = H.text()
    local before_norm = norm_lines(before_text)
    local before_heads = org_heading_list(before_text)
    headings_compared = headings_compared + #before_heads
    H.keys(keys)
    total = total + 1
    H.eq(norm_lines(H.text()), before_norm,
      "no line lost after " .. keys .. " (command " .. total .. ")")
    local after_heads = org_heading_list(H.text())
    H.ok(headings_compatible(before_heads, after_heads),
      "Org headings keep titles/count (plus an intended empty insertion) after " .. keys
      .. " (#" .. total .. ")")
    if H.text() ~= before_text and step % 13 == 0 then
      H.keys("C-/")
      H.eq(H.text(), before_text, "one undo restores after " .. keys)
    end
  end
  -- Promote then demote restores byte-identically (find a heading above level 1).
  local tree = require("doc").for_buffer(buf):tree()
  local sec
  for _, s in ipairs(tree.sections) do
    if s.heading and s.heading.level > 1 then sec = s break end
  end
  if sec then
    H.view():set_point(buf:line_to_byte(tree:line_start_of(sec)))
    local t0 = H.text()
    H.keys("M-left")
    H.keys("M-right")
    H.eq(H.text(), t0, "promote+demote byte-identical")
    pair_checks = pair_checks + 1
    H.keys("C-/")
    H.keys("C-/")
    H.eq(H.text(), t0, "undo after promote+demote")
  end
  -- Move down then up restores byte-identically (find a heading with a sibling).
  tree = require("doc").for_buffer(buf):tree()
  local mov
  for _, s in ipairs(tree.sections) do
    if s.heading and tree:next_sibling(s.heading) then mov = s break end
  end
  if mov then
    H.view():set_point(buf:line_to_byte(tree:line_start_of(mov)))
    local t0 = H.text()
    H.keys("M-down")
    if H.text() ~= t0 then
      H.keys("M-up")
      H.eq(H.text(), t0, "move down+up byte-identical")
      pair_checks = pair_checks + 1
      H.keys("C-/")
      H.keys("C-/")
      H.eq(H.text(), t0, "undo after move down+up")
    end
  end
end
H.ok(total >= 3000, "at least 3000 random structure commands: " .. total)
H.ok(pair_checks > 0, "inverse pair checks ran: " .. pair_checks)
H.ok(headings_compared > 1000, "more than 1000 real Org headings compared: " .. headings_compared)

print("org editing tests: ok (" .. total .. " random structure commands, "
  .. headings_compared .. " headings compared)")
