local H = dofile("test/lua/helpers.lua")
local doc = require "doc"
local core = require "core"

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
local first_para
for _, b in ipairs(blocks) do if b.kind == "paragraph" then first_para = b break end end
local root = doc.inline(tree, first_para)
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

-- TODO keywords count outside of verbatim blocks only, also when an edit opens or closes one.
do
  local function words(tree)
    local out = {}
    for _, sec in ipairs(tree.sections) do
      for i, value in ipairs(sec.todo_words or {}) do
        out[#out + 1] = value .. (sec.todo_words.typ[i] and "!" or "")
      end
    end
    return table.concat(out, ";")
  end
  H.eq(words(doc.parse("#+TODO: A | B\n#+begin_example\n#+TODO: C\n#+end_example\n#+BEGIN_SRC org\n#+TODO: D\n"
    .. "* H\n#+begin_quote\n#+TYP_TODO: E\n#+end_quote\n#+begin_src\n#+begin_example\n#+todo: F\n#+end_example\n", "org")),
    "A | B;D;E!", "verbatim, unclosed, quote, closed inside unclosed")
  local pieces = { "#+TODO: A | B\n", "#+TYP_TODO: C | D\n", "#+begin_example\n", "#+end_example\n", "#+begin_src x\n",
    "#+end_src\n", "* A one\n", "* C two\n", "*\tstars\n", "text\n", "#+", "\n", "e", "" }
  local random = math.random
  math.randomseed(75)
  local text = "#+TODO: A | B\n* A one\n#+begin_example\n#+TODO: C\n#+end_example\n"
  local kept = doc.parse(text, "org")
  for n = 1, 3000 do
    local s = random(0, #text)
    local f = math.min(#text, s + random(0, #text > 400 and 60 or 12))
    local ins = pieces[random(#pieces)]
    text = text:sub(1, s) .. ins .. text:sub(f + 1)
    kept:apply_edit(s, s + #ins, f - s, function(st, len) return text:sub(st + 1, st + len) end)
    local fresh = doc.parse(text, "org")
    H.eq(words(kept), words(fresh), "todo keywords after edit " .. n)
    H.ok(same_doc(kept, fresh), "tree after edit " .. n)
  end
end

-- Empty document edits: Org uses one empty preamble section; edits from and to
-- the empty document must match a fresh parse (same convention as Markdown).
do
  local cases = {
    { "", 0, 0, "* A\n\ntext\n" },
    { "* A\n", 0, 4, "" },
    { "* A\n* B\n", 0, 8, "x\n" },
    { "* A\n", 4, 4, "* B\n" },
    { "", 0, 0, "" },
  }
  for ci, c in ipairs(cases) do
    local text = c[1]
    local kept = doc.parse(text, "org")
    if text == "" then H.eq(#kept.sections, 1, "empty org single section " .. ci) end
    local s, f, ins = c[2], c[3], c[4]
    text = text:sub(1, s) .. ins .. text:sub(f + 1)
    kept:apply_edit(s, s + #ins, f - s, function(st, n) return text:sub(st + 1, st + n) end)
    local fresh = doc.parse(text, "org")
    H.eq(#kept.sections, #fresh.sections, "empty edit sections " .. ci)
    H.eq(doc.rebuild(kept), text, "empty edit rebuild " .. ci)
    H.ok(same_doc(kept, fresh), "empty edit tree " .. ci)
  end
end

-- ---------------------------------------------------------------------------
-- 20,000 random edits: kept document equals a fresh parse, untouched section
-- tables stay identical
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
    local kr, fr = doc.rebuild(kept), doc.rebuild(fresh)
    local dp = 1
    while dp <= #kr and dp <= #fr and kr:sub(dp, dp) == fr:sub(dp, dp) do dp = dp + 1 end
    local function secs(t)
      local o = {}
      for ii, sc in ipairs(t.sections) do o[#o+1] = ii .. ":" .. #sc.text .. (sc.heading and ("h" .. sc.heading.level) or "-") .. ":" .. string.format("%q", sc.text) end
      return table.concat(o, "\n")
    end
    error(string.format("random edit %d failed (%s): start=%d old_len=%d ins=%q\nold=%q\ntext=%q\nkept=%q (len %d)\nfresh=%q (len %d)\nfirst diff %d kept=%q fresh=%q\nKEPT SECS:\n%s\nFRESH SECS:\n%s",
      iter, why, start, old_len, ins, old_text, text, kr, #kr, fr, #fr, dp, kr:sub(dp, dp + 20), fr:sub(dp, dp + 20), secs(kept), secs(fresh)))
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

-- ---------------------------------------------------------------------------
-- Edits with document-wide facts: radio targets and references in other
-- sections, and #+LINK abbreviations, are maintained per section and inline
-- objects after edits match a fresh parse.

local fact_base = table.concat {
  "* R1\n<<<alpha target>>> text alpha target here\n",
  "* R2\nref alpha target and <<<beta>>> here\n",
  "* L1\n#+LINK: gh https://github.com/%s\n[[gh:repo][desc]]\n",
  "* L2\n#+LINK: gh http://old.example/%s\n[[gh:x]] plus *bold*\n",
  "* R3\nplain text referencing beta and <<<gamma>>>\n",
}
local fact_bits = {
  "<<<alpha target>>> ", "alpha target ", "<<<beta>>> ", "beta ",
  "<<<gamma>>> ", "gamma ", "<<<delta>>> ", "delta ",
  "#+LINK: gh https://example.org/%s\n", "#+LINK: gh http://a/%s\n",
  "[[gh:foo][bar]] ", "[[gh:foo]] ", "*bold* ", "/it/ ",
  "* New\n", "\n", "text ", "x", "", " ",
}
local fseed = 24680
local function frnd(m)
  fseed = (fseed * 1103515245 + 12345) % 2147483648
  return fseed % m
end
local function node_scalar_shape(n)
  local keys = {}
  for k, v in pairs(n) do
    local tk = type(v)
    if (tk == "string" or tk == "number" or tk == "boolean")
        and string.sub(k, 1, 1) ~= "_" and k ~= "parent"
        and k ~= "section" and k ~= "tree" and k ~= "doc" then
      keys[#keys + 1] = k
    end
  end
  table.sort(keys)
  local parts = {}
  for _, k in ipairs(keys) do parts[#parts + 1] = k .. "=" .. tostring(n[k]) end
  return table.concat(parts, ",")
end
local function inline_shape_of(root, out, depth)
  if not root then return end
  out[#out + 1] = string.format("%d:%s", depth, node_scalar_shape(root))
  for _, c in ipairs(root.children or {}) do inline_shape_of(c, out, depth + 1) end
end
local function full_shape(tree)
  local org = require "doc.org"
  local out = {}
  local ld = org.link_defs(tree)
  local lkeys = {}
  for k in pairs(ld) do lkeys[#lkeys + 1] = k end
  table.sort(lkeys)
  for _, k in ipairs(lkeys) do out[#out + 1] = "link:" .. k .. "=" .. ld[k] end
  for _, t in ipairs(org.radio_targets(tree)) do out[#out + 1] = "radio:" .. t end
  for si, sec in ipairs(tree.sections) do
    out[#out + 1] = string.format("sec:%d:%q", si, sec.text)
    if sec.heading then
      out[#out + 1] = "h:" .. node_scalar_shape(sec.heading)
      inline_shape_of(org.inline(tree, sec.heading), out, 1)
    end
    for bi, b in ipairs(tree:blocks_sync(sec)) do
      out[#out + 1] = string.format("b:%d:%s", bi, node_scalar_shape(b))
      inline_shape_of(org.inline(tree, b), out, 1)
    end
  end
  return table.concat(out, "\n")
end

local ftext = fact_base
local fkept = doc.parse(ftext, "org")
local fact_edits = 3000
local fact_checked = 0
for iter = 1, fact_edits do
  local len = #ftext
  local start = frnd(len + 1)
  local old_len = frnd(4) == 0 and frnd(math.min(24, len - start) + 1) or 0
  local ins
  local r = frnd(10)
  if r == 0 then
    ins = ""
  elseif r <= 4 then
    local b = frnd(#fact_bits) + 1
    ins = fact_bits[b]
  else
    local c = string.sub("ab*[]:#<>LINK ", frnd(13) + 1, frnd(13) + 1)
    ins = c
  end
  local fin = start + old_len
  ftext = string.sub(ftext, 1, start) .. ins .. string.sub(ftext, fin + 1)
  if #ftext > 2000 then
    ftext = fact_base
    fkept = doc.parse(ftext, "org")
  else
    local read = function(s, n) return ftext:sub(s + 1, s + n) end
    fkept:apply_edit(start, start + #ins, old_len, read)
  end
  if iter % 3 == 0 or iter == fact_edits then
    local fresh = doc.parse(ftext, "org")
    local ok, why = same_doc(fkept, fresh)
    if ok then
      local a, b = full_shape(fkept), full_shape(fresh)
      if a ~= b then
        local al, bl = {}, {}
        for line in (a .. "\n"):gmatch("(.-)\n") do al[#al + 1] = line end
        for line in (b .. "\n"):gmatch("(.-)\n") do bl[#bl + 1] = line end
        for i = 1, math.max(#al, #bl) do
          if al[i] ~= bl[i] then
            why = string.format("facts/inline line %d: kept=%q fresh=%q text=%q", i, al[i], bl[i], ftext)
            break
          end
        end
        ok = false
      end
    end
    if not ok then
      error(string.format("fact edit %d failed (%s): text=%q", iter, tostring(why), ftext))
    end
    fact_checked = fact_checked + 1
  end
end
H.ok(fact_checked > 500, "document-wide fact edits checked")
H.eq(doc.rebuild(fkept), ftext, "fact edit rebuild")

-- ---------------------------------------------------------------------------
-- Random documents from hostile Org fragments (broken blocks, NUL, invalid
-- UTF-8, CRLF, half headings, TODO lines), edited through a real buffer.
-- (Smaller rounds of build/orgcheck.lua's generator.)

local bits = {
  "* A\n", "** TODO [#A] b :x:y:\n", "*** DONE c\n", "*bold*\n", "\n", "\n\n",
  "- item\n", "  - [ ] sub\n", "1. one\n", "#+begin_src lua\n", "#+end_src\n",
  "#+BEGIN_QUOTE\n", "#+END_QUOTE\n", ":PROPERTIES:\n", ":ID: 1\n", ":END:\n",
  "| a | b |\n", "|---+---|\n", "text here\n", "* ", "*", " ", "\n* ", "x",
  "\t", "#+TODO: NEXT | GONE\n", "* NEXT z\n",
  "SCHEDULED: <2026-12-24 Thu +1w>\n", "\r\n", "* crlf\r\n", "\0", "\255",
  "é", "[fn:1] note\n", "# comment\n", ": fixed\n", "-----\n", "#+TODO:",
  ":END", "*\n", "**\n",
}
local brnd = math.random
math.randomseed(4242)
local function rnd_doc(maxn)
  local o = {}
  for i = 1, brnd(0, maxn) do o[i] = bits[brnd(#bits)] end
  return table.concat(o)
end
local function dump(v, seen, depth)
  if type(v) ~= "table" then return type(v) == "string" and ("%q"):format(v) or tostring(v) end
  if seen[v] then return "<ref>" end
  seen[v] = true
  local keys = {}
  for k in pairs(v) do
    if type(k) == "number" or (type(k) == "string" and k:sub(1, 1) ~= "_" and k ~= "parent"
        and k ~= "gen" and k ~= "stale" and k ~= "tree" and k ~= "doc") then
      keys[#keys + 1] = k
    end
  end
  table.sort(keys, function(a, b) return tostring(a) < tostring(b) end)
  local out = {}
  for i, k in ipairs(keys) do
    if type(v[k]) ~= "function" then out[#out + 1] = tostring(k) .. "=" .. dump(v[k], seen, depth + 1) end
  end
  return "{" .. table.concat(out, ",") .. "}"
end
local function show(t)
  local out = {}
  for i, sec in ipairs(t.sections) do
    if t.blocks_sync then t:blocks_sync(sec) end
    out[i] = t:start_of(sec) .. "/" .. t:line_start_of(sec) .. " " .. dump(sec, {}, 0)
  end
  return out
end
local rounds, hostile_edits = 80, 0
for round = 1, rounds do
  local b = require("buffer").new("hostile" .. round .. ".org")
  H.view():set_buffer(b)
  require("buffer").set_current(b)
  edit.replace(b, 0, 0, rnd_doc(40))
  local d = doc.for_buffer(b, { format = "org" })
  d:tree()
  for _ = 1, 30 do
    local len = b:len()
    local st = brnd(0, len)
    local fin = math.min(len, st + (brnd() < 0.4 and 0 or brnd(0, brnd() < 0.2 and 80 or 12)))
    edit.replace(b, st, fin, brnd() < 0.3 and "" or rnd_doc(brnd() < 0.8 and 1 or 5))
    hostile_edits = hostile_edits + 1
    if brnd() < 0.5 then
      local tr = d:tree()
      local a, f = show(tr), show(doc.parse(b:text(), "org"))
      local bad = #a ~= #f and ("sections " .. #a .. " vs " .. #f)
      for i = 1, #f do
        if not bad and a[i] ~= f[i] then bad = "section " .. i end
      end
      if bad then error(string.format("hostile edit %d (round %d): %s", hostile_edits, round, bad)) end
    end
  end
  require("buffer").kill(b, { force = true })
end
H.ok(hostile_edits > 0, "hostile edits ran")

-- A replaced section's parse job is cancelled.
local ctree = doc.parse(bigtext, "org")
local csec = ctree.sections[1]
ctree:blocks(csec)
H.ok(csec.parsing, "job started")
local cnew = bigtext:sub(1, 200) .. "y" .. bigtext:sub(201)
ctree:apply_edit(200, 201, 0, function(s, n) return cnew:sub(s + 1, s + n) end)
H.ok(csec._job == nil and not csec.parsing, "replaced section job cancelled")

-- 2 MB in one section: no timer event over 4 ms, and a typed letter event is
-- also under 4 ms.
local mbparts = { "* Big\n" }
local mblen = #mbparts[1]
local mbi = 0
local mbunit = "A paragraph line with *bold* and a link https://example.org/x.\n"
while mblen < 2 * 1024 * 1024 do
  mbi = mbi + 1
  local l = mbi .. " " .. mbunit
  mbparts[#mbparts + 1] = l
  mblen = mblen + #l
end
local mbtext = table.concat(mbparts)
local mbuf = require("buffer").new("two-meg.org", { hidden = true })
core.buf.insert(mbuf.id, 0, mbtext)
local mdoc = doc.for_buffer(mbuf)
local mtree = mdoc:tree()
local msec = mtree.sections[1]
mtree:blocks(msec)
local mtimer = require("timer")
local mnow = core.sys.now()
local mcount = 0
while msec.parsing do
  local t = os.clock()
  mtimer.fire(mnow + 100000)
  local ms = (os.clock() - t) * 1000
  mcount = mcount + 1
  H.ok(ms <= 4, "2 MB timer slice <= 4 ms (got " .. ms .. ")")
end
H.ok(mcount >= 1 and msec.ready, "2 MB section parsed in timer slices")
local mpos = math.floor(#mbtext / 2)
local t0 = os.clock()
edit.insert(mbuf, mpos, "x")
local ems = (os.clock() - t0) * 1000
H.ok(ems <= 4, "letter in 2 MB section <= 4 ms (got " .. ems .. ")")
local mt2 = mdoc:tree()
local ms2 = mt2:section_at(mpos)
local pblocks, pstale = mt2:blocks(ms2)
while ms2.parsing do
  local t = os.clock()
  mtimer.fire(core.sys.now() + 100000)
  H.ok((os.clock() - t) * 1000 <= 4, "2 MB reparse slice <= 4 ms")
end
require("buffer").kill(mbuf, { force = true })
