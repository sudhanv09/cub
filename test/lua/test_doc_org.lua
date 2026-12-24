local H = dofile("test/lua/helpers.lua")
local doc = require "doc"

local src = io.open("test/data/doc/sample.org"):read("*a")
local tree = doc.parse(src, "org")
H.eq(doc.rebuild(tree), src, "org rebuild exact")
local by = {}
for _, b in ipairs(tree.blocks) do by[#by + 1] = b.kind end
local seen = {}
for _, k in ipairs(by) do seen[k] = true end
for _, k in ipairs { "heading", "paragraph", "list", "item", "table", "code_block", "properties",
  "planning", "keyword", "comment", "rule", "quote" } do
  H.ok(seen[k], "node kind present: " .. k)
end
local h = tree.blocks[3]
H.eq(h.kind, "heading")
H.eq(h.level, 1)
H.eq(h.todo, "NEXT")
H.eq(h.priority, "A")
H.eq(h.title, "Heading")
H.eq(table.concat(h.tags, ","), "tag,two")
H.eq(tree:subtree(h), 3, 27)
H.eq(tree:heading_at(10), h)
local p = tree.blocks[5]
local root = doc.inline(tree, p)
local kinds = {}
local function walk(ns)
  for _, n in ipairs(ns) do kinds[n.kind] = true; if n.children then walk(n.children) end end
end
walk(root.children)
for _, k in ipairs { "bold", "italic", "underline", "strike", "code", "verbatim", "link", "url",
  "timestamp", "footnote_ref", "stat_cookie", "tag_target", "entity" } do
  H.ok(kinds[k], "inline kind: " .. k)
end
for _, b in ipairs(tree.blocks) do
  if b.kind == "timestamp" or (b.kind == "planning" and b.scheduled) then
    local ts = b.kind == "timestamp" and b or b.scheduled
    H.eq(ts.year, 2024)
    H.eq(ts.month, 1)
    H.eq(ts.day, 1)
  end
end
H.eq(doc.rebuild(doc.parse("", "org")), "", "empty org")
local weird = "\0\255\r\n* H\r\nbody\r\n"
H.eq(doc.rebuild(doc.parse(weird, "org")), weird, "binary CRLF rebuild")

-- for_buffer follows edits and stays equal to a fresh parse
H.set_text(src, 0)
local buf = H.buf()
local edit = require "edit"
local d = doc.for_buffer(buf)
local function shape(t)
  local out = {}
  for _, b in ipairs(t.blocks) do
    out[#out + 1] = table.concat { b.kind, b.start, b.finish, b.line, b.end_line, b.parent and b.parent.kind or "-" }
  end
  return table.concat(out, "\n")
end
H.eq(shape(d:tree()), shape(doc.parse(buf:text(), "org")), "initial buffer tree")
edit.insert(buf, 3, "X")
H.eq(shape(d:tree()), shape(doc.parse(buf:text(), "org")), "tree after insert")
edit.delete(buf, 0, 3)
H.eq(shape(d:tree()), shape(doc.parse(buf:text(), "org")), "tree after delete")
H.eq(doc.rebuild(d:tree()), buf:text(), "buffer rebuild")
d:close()
