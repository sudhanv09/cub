local H = dofile("test/lua/helpers.lua")
local doc = require "doc"

-- ---------------------------------------------------------------------------
-- Section splitting, lazy bodies, heading fields, reloading after edits

local src = io.open("test/data/doc/sample.org"):read("*a")
local tree = doc.parse(src, "org")
H.eq(doc.rebuild(tree), src, "org rebuild exact")
H.ok(#tree.sections >= 2, "sections split")
H.eq(tree.sections[1].heading, nil, "preamble has no heading")
local hsec = tree.sections[2]
H.eq(hsec.heading.level, 1)
H.eq(hsec.heading.todo, "NEXT")
H.eq(hsec.heading.priority, "A")
H.eq(hsec.heading.title, "Heading")
H.eq(table.concat(hsec.heading.tags, ","), "tag,two")
H.eq(tree:start_of(hsec), #tree.sections[1].text)
H.eq(tree:section_at(tree:start_of(hsec) + 10), hsec)
H.eq(tree:section_at_line(tree:line_start_of(hsec) + 1), hsec)
H.ok(tree.sections[1].blocks == nil, "body is not parsed when opened")
local blocks = tree:blocks(hsec, { sync = true })
local seen = {}
for _, b in ipairs(blocks) do seen[b.kind] = true end
for _, k in ipairs { "paragraph", "list", "item", "table", "code_block", "properties", "quote", "comment", "rule" } do
  H.ok(seen[k], "node kind present: " .. k)
end
local root = doc.inline(tree, blocks[1])
local ik = {}
local function walk(ns)
  for _, n in ipairs(ns) do ik[n.kind] = true; if n.children then walk(n.children) end end
end
walk(root.children)
for _, k in ipairs { "bold", "italic", "underline", "strike", "code", "verbatim", "link", "url",
  "timestamp", "footnote_ref", "stat_cookie", "tag_target", "entity" } do
  H.ok(ik[k], "inline kind: " .. k)
end

-- char-by-char completeness: uncovered nonblank bytes may not exist
local function coverage(tree)
  local bad = 0
  for _, sec in ipairs(tree.sections) do
    local bl = tree:blocks_sync(sec) or {}
    local covered = {}
    if sec.heading then
      for p = 0, sec.heading_bytes - 1 do covered[p] = true end
    end
    for _, b in ipairs(bl) do
      for p = b.start, b.finish - 1 do covered[p] = true end
    end
    local pos = 0
    for line in (sec.text .. "\n"):gmatch("([^\n]*)\n") do
      if not line:match("^[ \t\r]*$") then
        for off = 0, #line - 1 do
          local c = line:sub(off + 1, off + 1)
          if not covered[pos + off] and c ~= " " and c ~= "\t" and c ~= "\r" then bad = bad + 1 end
        end
      end
      pos = pos + #line + 1
    end
  end
  return bad
end
H.eq(coverage(tree), 0, "every nonblank byte belongs to a node")

-- nesting and outline come from the section array
local nested = doc.parse("* A\n** B\n*** C\ntext\n** D\n* E\n", "org")
local sec = nested.sections
H.eq(nested:parent(sec[1].heading), nil, "root parent")
H.eq(nested:parent(sec[2].heading), sec[1].heading, "child parent")
H.eq(nested:parent(sec[3].heading), sec[2].heading, "grandchild parent")
H.eq(nested:next_sibling(sec[2].heading), sec[4].heading, "next sibling")
H.eq(nested:previous_sibling(sec[4].heading), sec[2].heading, "previous sibling")
local kids = nested:children(sec[1].heading)
H.eq(#kids, 2, "two children")
H.eq(kids[1].title, "B")
H.eq(kids[2].title, "D")
local first, last = nested:subtree(sec[1].heading)
H.eq(first, 0, "subtree first line")
H.eq(last, 4, "subtree last line")
H.eq(nested:heading_at(3).title, "C", "heading at nested line")

H.eq(doc.rebuild(doc.parse("", "org")), "", "empty org")
local weird = "\0\255\r\n* H\r\nbody\r\n"
H.eq(doc.rebuild(doc.parse(weird, "org")), weird, "binary CRLF rebuild")
H.eq(coverage(doc.parse(weird, "org")), 0, "binary coverage")

-- TODO keywords from keyword lines, and re-reading headings after they change
local todo = doc.parse("#+TODO: NEXT | DONE2\n* NEXT x\n* TODO y\n", "org")
H.eq(todo.sections[1].heading, nil)
H.eq(todo.sections[2].heading.todo, "NEXT")
H.eq(todo.sections[3].heading.todo, nil)
local t1 = doc.parse("start\n#+TODO: NEXT | DONE2\n* NEXT x\n* TODO y\n", "org")
local prefix = "#+TODO: NEXT | DONE2\n"
local newtext = prefix .. "start\n#+TODO: NEXT | DONE2\n* NEXT x\n* TODO y\n"
t1:apply_edit(0, #prefix, 0, function(s, n) return newtext:sub(s + 1, s + n) end)
H.eq(doc.rebuild(t1), newtext, "edit text")
local fresh_todo = doc.parse(newtext, "org")
for i = 1, #fresh_todo.sections do
  local a, b = t1.sections[i], fresh_todo.sections[i]
  H.eq(a.text, b.text, "todo edit section text")
  if a.heading or b.heading then
    H.eq(a.heading and a.heading.todo, b.heading and b.heading.todo, "todo heading keyword")
  end
end

-- ---------------------------------------------------------------------------
-- for_buffer follows edits
H.set_text(src, 0)
local buf = H.buf()
local edit = require "edit"
local d = doc.for_buffer(buf)
local function shape(t)
  local parts = {}
  for i, sec in ipairs(t.sections) do
    parts[#parts + 1] = string.format("S%d|%q|%d|%d", i, sec.text, sec.lines, sec.heading_bytes or 0)
    if sec.heading then
      local h = sec.heading
      parts[#parts + 1] = table.concat { h.level, h.todo or "", h.priority or "", h.title, table.concat(h.tags, ",") }
    end
    local bl = t:blocks_sync(sec)
    for _, b in ipairs(bl) do
      parts[#parts + 1] = table.concat { b.kind, b.start, b.finish, b.line, b.end_line, b.parent and b.parent.kind or "-" }
    end
  end
  return table.concat(parts, "\n")
end
H.eq(shape(d:tree()), shape(doc.parse(buf:text(), "org")), "initial buffer tree")
edit.insert(buf, 3, "X")
H.eq(shape(d:tree()), shape(doc.parse(buf:text(), "org")), "tree after insert")
edit.delete(buf, 0, 3)
H.eq(shape(d:tree()), shape(doc.parse(buf:text(), "org")), "tree after delete")
H.eq(doc.rebuild(d:tree()), buf:text(), "buffer rebuild")
d:close()

-- ---------------------------------------------------------------------------
-- 20,000 random edits: kept document equals a fresh parse, untouched section
-- tables stay identical

local base = table.concat {
  "#+TITLE: Random\n",
  "* One :a:\n",
  "Paragraph with *bold* and /italic/.\n",
  "- item\n  - nested\n",
  "| a | b |\n|---+---|\n",
  "** Two\n",
  "#+begin_src lua\nprint(1)\n#+end_src\n",
  "* Three\n",
  ":PROPERTIES:\n:ID: x\n:END:\n",
}

local function block_shape(bl)
  local out = {}
  for i = 1, #bl do
    local b = bl[i]
    out[i] = table.concat { b.kind, b.start, b.finish, b.line, b.end_line, b.parent and b.parent.kind or "-" }
  end
  return table.concat(out, ";")
end

local function same_doc(kept, fresh)
  if #kept.sections ~= #fresh.sections then return false, "section count" end
  for i = 1, #kept.sections do
    local a, b = kept.sections[i], fresh.sections[i]
    if a.text ~= b.text or a.lines ~= b.lines then return false, "section text " .. i end
    if (a.heading == nil) ~= (b.heading == nil) then return false, "heading nil " .. i end
    if a.heading then
      local x, y = a.heading, b.heading
      if x.level ~= y.level or x.todo ~= y.todo or x.priority ~= y.priority
          or x.title ~= y.title or table.concat(x.tags, ",") ~= table.concat(y.tags, ",") then
        return false, "heading fields " .. i
      end
      if x.title_start ~= y.title_start or x.title_finish ~= y.title_finish then
        return false, "heading title range " .. i
      end
    end
    local ba = kept:blocks_sync(a)
    local bb = fresh:blocks_sync(b)
    if block_shape(ba) ~= block_shape(bb) then return false, "blocks " .. i end
  end
  return true
end

local seed = 987654321
local function rnd(m)
  seed = (seed * 1103515245 + 12345) % 2147483648
  return seed % m
end
local alphabet = "abcXYZ *_/|#:-\n\t[]()+~123"

local text = base
local kept = doc.parse(text, "org")
local undo = {}
for iter = 1, 20000 do
  local old_sections = kept.sections
  local old_n = #old_sections
  local old_text = text
  local op = rnd(100)
  local start, old_len, ins
  if op < 55 then
    local pos = rnd(#text + 1)
    ins = alphabet:sub(rnd(#alphabet) + 1, rnd(#alphabet) + 1):sub(1, 1)
    if ins == "" then ins = "x" end
    start, old_len = pos, 0
  elseif op < 75 then
    local a = rnd(#text)
    old_len = math.min(rnd(5) + 1, #text - a)
    start, ins = a, ""
  elseif op < 88 then
    -- whole line or heading line insertion
    local line = ({ "* H\n", "** Sub\n", "\n", "- x\n", "#+begin_src lua\n", "#+end_src\n" })[rnd(6) + 1]
    local pos = rnd(#text + 1)
    start, old_len, ins = pos, 0, line
  elseif op < 95 then
    -- delete a whole line
    if #text > 0 then
      local pos = rnd(#text)
      local ls = text:sub(1, pos):match(".*()\n")
      ls = ls or 0
      local le = text:find("\n", pos + 1, true) or #text
      start, old_len, ins = ls, le - ls, ""
    else
      start, old_len, ins = 0, 0, "x"
    end
  else
    -- undo previous edit
    if #undo > 0 then
      local u = table.remove(undo)
      text = u
      kept = doc.parse(text, "org")
      goto continue
    end
    start, old_len, ins = 0, 0, "u"
  end
  local new_finish = start + #ins
  text = text:sub(1, start) .. ins .. text:sub(start + old_len + 1)
  undo[#undo + 1] = old_text
  local read = function(s, n) return text:sub(s + 1, s + n) end
  kept:apply_edit(start, new_finish, old_len, read)
  local fresh = doc.parse(text, "org")
  local ok, why = same_doc(kept, fresh)
  if not ok then
    error(string.format("random edit %d failed (%s): start=%d old_len=%d ins=%q\ntext=%q\nkept=%q\nfresh=%q",
      iter, why, start, old_len, ins, text, doc.rebuild(kept), doc.rebuild(fresh)))
  end
  -- if the section count did not change, every old section outside the byte
  -- range touched by the edit must still be the same table at the same index
  if #kept.sections == old_n and old_len == #ins then
    -- boundaries may expand by one section; sections well away are untouched
    local first = kept:section_at(start)
    local last = kept:section_at(start + #ins)
    local i1 = kept._ords[first]
    local i2 = kept._ords[last]
    for i = 1, old_n do
      if i < i1 - 1 or i > i2 + 1 then
        if kept.sections[i] ~= old_sections[i] then
          error("untouched section table changed at edit " .. iter .. " index " .. i)
        end
      end
    end
  end
  ::continue::
end
H.ok(same_doc(kept, doc.parse(text, "org")), "final random edit state")
H.eq(coverage(kept), 0, "random document coverage")

-- ---------------------------------------------------------------------------
-- Large section: previous blocks and stale flag while reparsing; errors surface

local big_lines = { "* Big\n" }
local unit = "A paragraph with *bold* and a link https://example.org/x.\n"
for i = 1, 1200 do big_lines[i + 1] = unit end
local bigtext = table.concat(big_lines)
local bt = doc.parse(bigtext, "org")
local bsec = bt.sections[1]
H.ok(bsec.length > 65536, "large section size")
local prev0, stale0 = bt:blocks(bsec)
H.ok(prev0 == nil and stale0 == false and bsec.parsing, "large section starts async")
local oldblocks = bt:finish_section(bsec)
H.ok(bsec.ready and #oldblocks > 0, "large section finished")
local ins_text = "x"
local bnew = bigtext:sub(1, 200) .. ins_text .. bigtext:sub(201)
bt:apply_edit(200, 201, 0, function(s, n) return bnew:sub(s + 1, s + n) end)
local nsec = bt:section_at(200)
H.ok(nsec.stale, "edited large section marked stale")
local prev, stale = bt:blocks(nsec)
H.ok(prev == oldblocks and stale == true, "caller gets previous blocks with flag")
H.ok(nsec.parsing, "reparse started asynchronously")
local newblocks = bt:finish_section(nsec)
local freshbig = doc.parse(bnew, "org")
local fblocks = freshbig:finish_section(freshbig.sections[1])
H.eq(block_shape(newblocks), block_shape(fblocks), "reparsed large section equals fresh")

local org = require "doc.org"
local saved_parse_body = org.parse_body
org.parse_body = function() error("intentional parser failure") end
local job = doc.parse_sliced("* H\nbody\n", "org", {})
local ok, err = pcall(function() job:step(2) end)
org.parse_body = saved_parse_body
H.ok(not ok and tostring(err):find("intentional parser failure", 1, true), "parser errors surface")
