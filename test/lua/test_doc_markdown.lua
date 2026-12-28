local H = dofile("test/lua/helpers.lua")
local doc = require "doc"
local json = require "json"

local function esc(s)
  return (s:gsub("&", "&amp;"):gsub("<", "&lt;"):gsub(">", "&gt;"):gsub('"', "&quot;"))
end
local function esc_attr(s) return esc(s) end
local function encode_url(u)
  local safe = {}
  for c in ("ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-_.~!$&'()*+,;=:@/?%#"):gmatch(".") do safe[c] = true end
  return (u:gsub(".", function(c)
    if safe[c] then return c end
    return string.format("%%%02X", string.byte(c))
  end))
end
local function render_inline_nodes(nodes, out)
  for _, n in ipairs(nodes or {}) do
    local k = n.kind
    if k == "text" or k == "entity" then out[#out + 1] = esc(n.value or "")
    elseif k == "code" then out[#out + 1] = "<code>" .. esc(n.value or "") .. "</code>"
    elseif k == "bold" then out[#out + 1] = "<strong>"; render_inline_nodes(n.children, out); out[#out + 1] = "</strong>"
    elseif k == "italic" then out[#out + 1] = "<em>"; render_inline_nodes(n.children, out); out[#out + 1] = "</em>"
    elseif k == "strike" then out[#out + 1] = "<del>"; render_inline_nodes(n.children, out); out[#out + 1] = "</del>"
    elseif k == "link" then
      out[#out + 1] = '<a href="' .. esc_attr(encode_url(n.target or "")) .. '"'
      if n.title then out[#out + 1] = ' title="' .. esc_attr(n.title) .. '"' end
      out[#out + 1] = ">"
      render_inline_nodes(n.children, out)
      out[#out + 1] = "</a>"
    elseif k == "url" then
      local href = n.target or n.value or ""
      out[#out + 1] = '<a href="' .. esc_attr(encode_url(href)) .. '">' .. esc(n.display or n.value or href) .. "</a>"
    elseif k == "image" then
      local alt = {}
      local function plain(ns)
        for _, x in ipairs(ns or {}) do
          if x.kind == "text" or x.kind == "code" or x.kind == "entity" then alt[#alt + 1] = x.value or ""
          elseif x.children then plain(x.children) end
        end
      end
      plain(n.children)
      out[#out + 1] = '<img src="' .. esc_attr(encode_url(n.target or "")) .. '" alt="' .. esc_attr(table.concat(alt)) .. '"'
      if n.title then out[#out + 1] = ' title="' .. esc_attr(n.title) .. '"' end
      out[#out + 1] = " />"
    elseif k == "line_break" then out[#out + 1] = "<br />\n"
    elseif k == "html" then out[#out + 1] = n.value or ""
    elseif k == "footnote_ref" then
      local id = (n.label or ""):gsub("%s+", "-"):lower()
      out[#out + 1] = '<sup><a href="#fn-' .. esc_attr(id) .. '" id="fnref-' .. esc_attr(id) .. '">' .. esc(n.label or "") .. "</a></sup>"
    else
      if n.children then render_inline_nodes(n.children, out) end
    end
  end
end
local function inline_html(tree, node)
  local r = doc.inline(tree, node)
  local out = {}
  render_inline_nodes(r and r.children, out)
  return table.concat(out)
end
local function render_block(tree, node, out, tight)
  local k = node.kind
  if k == "paragraph" then
    local body = inline_html(tree, node)
    if tight then out[#out + 1] = body else out[#out + 1] = "<p>" .. body .. "</p>\n" end
  elseif k == "heading" then
    out[#out + 1] = "<h" .. node.level .. ">" .. inline_html(tree, node) .. "</h" .. node.level .. ">\n"
  elseif k == "rule" then out[#out + 1] = "<hr />\n"
  elseif k == "code_block" then
    local cls = ""
    if node.fenced and node.language and node.language ~= "" then cls = ' class="language-' .. esc_attr(node.language) .. '"' end
    out[#out + 1] = "<pre><code" .. cls .. ">" .. esc(node.value or "") .. "</code></pre>\n"
  elseif k == "html_block" then
    local v = node.value or ""
    if v ~= "" and v:sub(-1) ~= "\n" then v = v .. "\n" end
    out[#out + 1] = v
  elseif k == "quote" then
    out[#out + 1] = "<blockquote>\n"
    for _, c in ipairs(node.children or {}) do render_block(tree, c, out, false) end
    out[#out + 1] = "</blockquote>\n"
  elseif k == "list" then
    local tag = node.ordered and "ol" or "ul"
    out[#out + 1] = "<" .. tag
    if node.ordered and node.counter and node.counter ~= 1 then out[#out + 1] = ' start="' .. node.counter .. '"' end
    out[#out + 1] = ">\n"
    local tightlist = node.tight and true or false
    for _, item in ipairs(node.children or {}) do
      local kids = item.children or {}
      out[#out + 1] = "<li>"
      if #kids > 0 and not (kids[1].kind == "paragraph" and tightlist) then out[#out + 1] = "\n" end
      for ci, c in ipairs(kids) do
        if c.kind == "paragraph" and tightlist then
          out[#out + 1] = inline_html(tree, c)
          if ci < #kids then out[#out + 1] = "\n" end
        else render_block(tree, c, out, false) end
      end
      out[#out + 1] = "</li>\n"
    end
    out[#out + 1] = "</" .. tag .. ">\n"
  elseif k == "table" then
    local rows = node.rows or {}
    out[#out + 1] = "<table>\n"
    local function attr(ci)
      local a = node.align and node.align[ci]
      if a and a ~= "none" then return ' align="' .. a .. '"' end
      return ""
    end
    if rows[1] then
      out[#out + 1] = "<thead>\n<tr>\n"
      for ci, cell in ipairs(rows[1].cells or {}) do out[#out + 1] = "<th" .. attr(ci) .. ">" .. inline_html(tree, cell) .. "</th>\n" end
      out[#out + 1] = "</tr>\n</thead>\n"
    end
    if #rows > 1 then
      out[#out + 1] = "<tbody>\n"
      for ri = 2, #rows do
        out[#out + 1] = "<tr>\n"
        for ci, cell in ipairs(rows[ri].cells or {}) do out[#out + 1] = "<td" .. attr(ci) .. ">" .. inline_html(tree, cell) .. "</td>\n" end
        out[#out + 1] = "</tr>\n"
      end
      out[#out + 1] = "</tbody>\n"
    end
    out[#out + 1] = "</table>\n"
  elseif k == "link_definition" or k == "front_matter" then
    -- no HTML
  else
    for _, c in ipairs(node.children or {}) do render_block(tree, c, out, tight) end
  end
end
local function render(tree)
  local out = {}
  for _, sec in ipairs(tree.sections or {}) do
    local blocks = tree:blocks_sync(sec)
    if sec.heading then render_block(tree, sec.heading, out, false) end
    for _, b in ipairs(blocks or {}) do
      if b.parent == nil then render_block(tree, b, out, false) end
    end
  end
  return table.concat(out)
end

local md = io.open("test/data/doc/sample.md"):read("*a")
local t = doc.parse(md, "markdown")
H.eq(doc.rebuild(t), md, "markdown rebuild")
local html = render(t)
H.ok(html:find("<h1>Heading <em>one</em></h1>", 1, true), "heading")
H.ok(html:find("<table>", 1, true), "table")
H.ok(html:find('<code class="language-lua">', 1, true), "code language")
H.eq(t.sections[1].blocks[1].kind, "front_matter")

-- Random edits per seed; a full check runs EDITS=16000 (over a minute).
local EDITS = tonumber(os.getenv("EDITS") or "1500")

-- CommonMark 0.31.2 examples (stored JSON, no Emacs or network needed).
-- Known failures (allowed, 648/652 pass):
--   1,2,3  Tabs: indented code expands tabs into spaces instead of preserving
--          internal tab columns.
--   611    Autolinks: GFM extended autolinks intentionally link a bare URL at
--          paragraph start (CommonMark 0.31.2 has no extended autolinks).
local data = json.decode(io.open("test/data/doc/commonmark_examples.json"):read("*a"))
local pass, total = 0, #data
local fails = {}
for _, ex in ipairs(data) do
  local tree = doc.parse(ex.markdown, "markdown")
  local got = render(tree)
  if got == ex.html then pass = pass + 1
  else fails[#fails + 1] = string.format("%d(%s)", ex.example, ex.section)
    if os.getenv("DETAILS") then
      local df = io.open("/tmp/cfail_detail.txt", "a")
      df:write(string.format("=== %d %s\nMD:%q\nEXP:%q\nGOT:%q\n", ex.example, ex.section, ex.markdown, ex.html, got))
      df:close()
    end
  end
end
print(string.format("CommonMark 0.31.2 examples: %d/%d pass", pass, total))
if os.getenv("FAILS") then local ff=io.open("/tmp/cfails.txt","w"); ff:write(table.concat(fails," ")); ff:close() end
H.ok(pass >= 648, "CommonMark pass count regressed")

-- Regression tests: Greek link labels, italics inside curly quotes, HTML blocks,
-- and top-level headings present as sections (visible to folding).
do
  -- 1. Greek link labels (including Π/Ρ across UTF-8 boundary and uppercase references)
  H.eq(render(doc.parse("[αγω]: /foo\n\n[ΑΓΩ]\n", "markdown")),
    '<p><a href="/foo">ΑΓΩ</a></p>\n', "uppercase Greek ref matches lowercase def")
  H.eq(render(doc.parse("[ΠΡ]: /pi\n\n[πρ]\n", "markdown")),
    '<p><a href="/pi">πρ</a></p>\n', "Greek Pi/Rho ref matches def")
  H.eq(render(doc.parse("[σ]: /s\n\n[ς]\n", "markdown")),
    '<p><a href="/s">ς</a></p>\n', "Greek final sigma folds to sigma")

  -- 2. Italics inside curly quotes (UTF-8 prev_char preserves leading byte)
  H.eq(render(doc.parse("“_foo_”\n", "markdown")),
    "<p>“<em>foo</em>”</p>\n", "underscore italics inside curly quotes")
  H.eq(render(doc.parse("“*‘bar’*”\n", "markdown")),
    "<p>“<em>‘bar’</em>”</p>\n", "asterisk italics around inner curly quotes")
  H.eq(render(doc.parse("foo *“bar”*\n", "markdown")),
    "<p>foo <em>“bar”</em></p>\n", "asterisk italics around curly-quoted word")
  H.eq(render(doc.parse("foo*“bar”*\n", "markdown")),
    "<p>foo*“bar”*</p>\n", "word before *“ does not open emphasis (CommonMark flanking)")

  -- 3. HTML blocks (lowercase doctype, boolean attributes, <pre/> excluded, quote interruption)
  H.eq(render(doc.parse("<!doctype html>\nfoo\n", "markdown")),
    "<!doctype html>\n<p>foo</p>\n", "lowercase <!doctype html> is HTML block 4")
  H.eq(render(doc.parse("<a foo bar>\nfoo\n", "markdown")),
    "<a foo bar>\nfoo\n", "boolean attributes in type 7 HTML block")
  H.eq(render(doc.parse('<span disabled id="x">\nfoo\n', "markdown")),
    '<span disabled id="x">\nfoo\n', "boolean attribute before key=val in type 7 HTML block")
  H.eq(render(doc.parse("<pre/>\nfoo\n", "markdown")),
    "<p><pre/>\nfoo</p>\n", "<pre/> is neither HTML block 1 nor 7")
  H.eq(render(doc.parse("> quote\n<!--\n# Not heading\n-->\n# Real heading\n", "markdown")),
    "<blockquote>\n<p>quote</p>\n</blockquote>\n<!--\n# Not heading\n-->\n<h1>Real heading</h1>\n",
    "HTML comment interrupts blockquote without splitting fake heading")

  -- 4. Headings missing from folding (every top-level heading must be a section heading)
  local function section_headings(src)
    local tr = doc.parse(src, "markdown")
    local titles = {}
    for _, sec in ipairs(tr.sections) do
      local bs = tr:blocks_sync(sec)
      if sec.heading then titles[#titles + 1] = sec.heading.title end
      for _, b in ipairs(bs) do
        H.ok(not (b.kind == "heading" and not b.parent),
          "top-level heading stranded in section body: " .. tostring(b.title) .. " in " .. string.format("%q", src))
      end
    end
    return table.concat(titles, "|")
  end
  H.eq(section_headings("---\n\n# H1\n"), "H1", "unclosed --- does not hide headings")
  H.eq(section_headings("---\nFoo\n---\nBar\n---\nBaz\n"), "Foo|Bar", "non-YAML --- does not hide setext headings")
  H.eq(section_headings("---\ntitle: x\n# yaml comment\n---\n# H1\n"), "H1", "valid YAML front matter still hides # comments")
  H.eq(section_headings("- a\n  ```\n  x\n    ```\n# H1\n"), "H1", "fence inside list does not swallow following heading")
  H.eq(section_headings("1.   item\n\n   # H1\n"), "H1", "ordered list content_col accounts for delimiter")
  H.eq(section_headings("> quote\n```\ncode\n```\npara\n====\n"), "para", "fence after blockquote clears quote state")
  H.eq(section_headings("- a\n  - b\n\n  # H\n"), "", "heading inside outer item after nested list stays in list")
  H.eq(section_headings("- a\n  - b\n\n  # H\n# Top\n"), "Top", "top-level heading after nested list still splits")
  H.eq(section_headings("1. a\n   - b\n\n   # H\n# Top\n"), "Top", "heading inside ordered outer item after nested list stays in list")
  H.eq(section_headings("para\n10. m\n===\n"), "para\n10. m", "non-1 ordered marker under paragraph still forms setext heading")
end
-- Incremental Markdown edits: sections, fences, setext headings and link
-- reference definitions compared with a fresh parse, blocks and inline objects.
local function md_flat(v)
  return (tostring(v):gsub("\n", "\\n"):gsub("\r", "\\r"))
end
local function md_scalar_shape(n)
  local keys = {}
  for k, v in pairs(n) do
    local tk = type(v)
    if (tk == "string" or tk == "number" or tk == "boolean")
        and k:sub(1, 1) ~= "_" and k ~= "parent" then
      keys[#keys + 1] = k
    end
  end
  table.sort(keys)
  local parts = {}
  for _, k in ipairs(keys) do parts[#parts + 1] = k .. "=" .. md_flat(n[k]) end
  return table.concat(parts, ",")
end
local function md_inline_shape(tree, root, out, depth)
  if not root then return end
  out[#out + 1] = depth .. ":" .. md_scalar_shape(root)
  for _, c in ipairs(root.children or {}) do md_inline_shape(tree, c, out, depth + 1) end
end
local function md_shape(tree)
  local out = {}
  if tree.link_defs then
    local defs = tree:link_defs()
    local keys = {}
    for k in pairs(defs) do keys[#keys + 1] = k end
    table.sort(keys)
    for _, k in ipairs(keys) do out[#out + 1] = "def:" .. k .. "=" .. defs[k].dest .. "|" .. tostring(defs[k].title) end
  end
  for si, sec in ipairs(tree.sections) do
    out[#out + 1] = string.format("sec:%d:%s", si, md_flat(sec.text))
    local blocks = tree:blocks_sync(sec)
    H.eq(sec.has_heading, sec.heading ~= nil, "has_heading matches heading " .. si .. " " .. md_flat(sec.text):sub(1, 60))
    if sec.heading then
      out[#out + 1] = "head:" .. md_scalar_shape(sec.heading)
      md_inline_shape(tree, doc.inline(tree, sec.heading), out, 1)
    end
    for bi, b in ipairs(blocks or {}) do
      out[#out + 1] = string.format("blk:%d:%s", bi, md_scalar_shape(b))
      md_inline_shape(tree, doc.inline(tree, b), out, 1)
    end
  end
  return table.concat(out, "\n")
end
-- Empty document convention and heading-at-EOF boundary edits.  These catch
-- starting from an empty tree (no sections) and edits at the end of a heading
-- line without a trailing newline, which the earlier random test never made.
H.eq(#doc.parse("", "markdown").sections, 1, "empty markdown has one preamble section")
H.eq(#doc.parse("", "org").sections, 1, "empty org has one preamble section")
do
  local edit = require "edit"
  local buffer = require "buffer"
  local function check_case(name, init, s, f, ins)
    local b = buffer.new("case-" .. name .. ".md")
    H.view():set_buffer(b)
    buffer.set_current(b)
    edit.replace(b, 0, 0, init)
    local d = doc.for_buffer(b, { format = "markdown" })
    local t0 = d:tree()
    edit.replace(b, s, f, ins)
    local t = d:tree()
    if t.finish_pending then t:finish_pending() end
    local fresh = doc.parse(b:text(), "markdown")
    H.eq(doc.rebuild(t), b:text(), "markdown case rebuild " .. name)
    local a, bsh = md_shape(t), md_shape(fresh)
    H.eq(a, bsh, "markdown case shape " .. name)
    H.eq(#t.sections, #fresh.sections, "markdown case sections " .. name)
    buffer.kill(b, { force = true })
  end
  check_case("from-empty", "", 0, 0, "# A\n\ntext\n")
  check_case("to-empty", "# A\n", 0, 4, "")
  check_case("replace-all", "# A\n# B\n", 0, 8, "x\n")
  check_case("append-heading", "# A\n", 4, 4, "# B\n")
  check_case("prepend", "# A\n", 0, 0, "\n")
  check_case("heading-eof-append", "# X\n# A", 7, 7, "!")
  check_case("heading-eof-replace-all", "# A\n# B\n", 0, 8, "x\n")
end

-- Leading-space headings: ATX with 1-3 spaces is a heading section with the
-- indent included in the marker range; 4 spaces is indented code.  Setext
-- headings with indented text and/or underline keep correct title ranges.
do
  local function check_heading(text, want_has, check)
    local t = doc.parse(text, "markdown")
    H.eq(#t.sections, 1, "heading case one section " .. string.format("%q", text))
    local sec = t.sections[1]
    local blocks = t:blocks_sync(sec)
    H.eq(sec.has_heading, want_has, "has_heading " .. string.format("%q", text))
    H.eq(sec.has_heading, sec.heading ~= nil, "heading promoted " .. string.format("%q", text))
    if check then check(sec, blocks) end
  end
  for ind = 1, 3 do
    local text = string.rep(" ", ind) .. "# A" .. string.rep(" ", ind) .. "\n"
    check_heading(string.rep(" ", ind) .. "# A\n", true, function(sec)
      local h = sec.heading
      H.eq(h.kind, "heading", "atx kind " .. ind)
      H.eq(h.level, 1, "atx level " .. ind)
      H.eq(h.atx, true, "atx flag " .. ind)
      H.eq(h.start, ind, "atx marker start includes indent " .. ind)
      H.eq(h.title_start, ind + 2, "atx title start " .. ind)
      H.eq(h.title_finish, ind + 3, "atx title finish " .. ind)
      H.eq(h.title, "A", "atx title " .. ind)
    end)
  end
  check_heading("    # C\n", false, function(sec, blocks)
    H.eq(blocks[1].kind, "code_block", "four spaces is code")
  end)
  check_heading("  Title\n  ===\n", true, function(sec)
    local h = sec.heading
    H.eq(h.setext, true, "setext flag")
    H.eq(h.level, 1, "setext level")
    H.eq(h.title_start, 2, "setext title start")
    H.eq(h.title_finish, 7, "setext title finish")
    H.eq(h.title, "Title", "setext title")
    H.eq(h.finish, #sec.text, "setext marker underline finish")
  end)
  check_heading("   Title\n   ---\n", true, function(sec)
    local h = sec.heading
    H.eq(h.setext, true, "setext2 flag")
    H.eq(h.level, 2, "setext2 level")
    H.eq(h.title_start, 3, "setext2 title start")
    H.eq(h.title_finish, 8, "setext2 title finish")
    H.eq(h.title, "Title", "setext2 title")
    H.eq(h.finish, #sec.text, "setext2 finish")
  end)
  check_heading("Title\n  ===\n", true, function(sec)
    local h = sec.heading
    H.eq(h.title_start, 0, "setext3 title start")
    H.eq(h.title_finish, 5, "setext3 title finish")
    H.eq(h.finish, #sec.text, "setext3 finish")
  end)
end

local md_base = table.concat {
  "# Top\n\n",
  "Intro [ref] and [other] here with *em*.\n\n",
  "```lua\n# inside fence\nlocal x = 1\n```\n\n",
  "[ref]: /one \"t\"\n\n",
  "Setext\n------\n\n",
  "Another paragraph [ref].\n\n",
  "~~~\n# also code\n~~~\n\n",
  "<div>\n# inside html\n</div>\n\n",
  "- item\n  # inside list\n- second\n\n",
  "> quote\nlazy line\n> # inside quote\n\n",
  "## Sub\n\n",
  "[other]: /two\n",
}
local md_bits = {
  "```\n", "~~~\n", "---\n", "===\n", "# New\n", "## New\n",
  "[ref]: /new \"t\"\n", "[other]: /three\n", "[ref]: ./changed\n",
  "[ref] ", "*em* ", "text ", "`code` ", "\n", "x", "", " ", "[x](y) ",
  "<div>\n", "</div>\n", "> # quoted\n", "- item\n", "  # indented\n",
  "\r\n", "\255", "\t.",
}
local function md_seed_gen(seed)
  if seed == 0 then seed = 1 end
  return function(m)
    seed = (seed * 48271) % 2147483647
    return seed % m
  end
end
for _, seed0 in ipairs({ 11, 22, 33 }) do
  local rnd = md_seed_gen(seed0)
  local text = md_base
  local kept = doc.parse(text, "markdown")
  local checked = 0
  for iter = 1, EDITS do
    local len = #text
    local start = rnd(len + 1)
    local old_len = rnd(5) == 0 and rnd(math.min(28, len - start) + 1) or 0
    local ins
    local r = rnd(10)
    if r == 0 then ins = ""
    elseif r <= 5 then ins = md_bits[rnd(#md_bits) + 1]
    else ins = string.sub("ab*[]#`~-=:(). \n", rnd(18) + 1, rnd(18) + 1) end
    local fin = start + old_len
    text = string.sub(text, 1, start) .. ins .. string.sub(text, fin + 1)
    if #text > 3000 then
      text = md_base
      kept = doc.parse(text, "markdown")
    else
      local read = function(s, n) return text:sub(s + 1, s + n) end
      kept:apply_edit(start, start + #ins, old_len, read)
      if kept.pending_resplit then kept:finish_pending() end
      local rebuilt = doc.rebuild(kept)
      if rebuilt ~= text then
        error(string.format("markdown rebuild mismatch seed=%d iter=%d: keptlen=%d textlen=%d kept=%q text=%q", seed0, iter, #rebuilt, #text, rebuilt, text))
      end
      local fresh = doc.parse(text, "markdown")
      local a, b = md_shape(kept), md_shape(fresh)
      if a ~= b then
        local al, bl = {}, {}
        for l in (a .. "\n"):gmatch("(.-)\n") do al[#al + 1] = l end
        for l in (b .. "\n"):gmatch("(.-)\n") do bl[#bl + 1] = l end
        local why = "length"
        for i = 1, math.max(#al, #bl) do
          if al[i] ~= bl[i] then
            if os.getenv("MDDBG") then
              for z = math.max(1, i - 3), math.min(#al, i + 3) do
                print("K" .. z .. ":" .. string.format("%q", tostring(al[z])))
                print("F" .. z .. ":" .. string.format("%q", tostring(bl[z])))
              end
            end
            why = string.format("line %d kept=%q fresh=%q", i, tostring(al[i]), tostring(bl[i])) break
          end
        end
        local ks, fs = {}, {}
        for ii, sc in ipairs(kept.sections) do ks[#ks+1] = ii .. ":" .. string.format("%q", sc.text) end
        for ii, sc in ipairs(fresh.sections) do fs[#fs+1] = ii .. ":" .. string.format("%q", sc.text) end
        error(string.format("markdown edit seed=%d iter=%d failed (%s): start=%d old_len=%d ins=%q text=%q\nKEPT %s\nFRESH %s", seed0, iter, why, start, old_len, ins, text, table.concat(ks," | "), table.concat(fs," | ")))
      end
      checked = checked + 1
    end
  end
  H.ok(checked == EDITS, "markdown edit seed " .. seed0 .. " checked " .. checked)
end

-- Sliced work forced: tiny scan budget, edits arriving while a scan is
-- pending, CRLF, no final newline and invalid UTF-8, compared after settling.
local function md_slice_check(text, seed0, edits)
  local rnd = md_seed_gen(seed0)
  local kept = doc.parse(text, "markdown")
  kept._scan_budget_ms = 0.00001
  local checked = 0
  for iter = 1, edits do
    local len = #text
    local start = rnd(len + 1)
    local old_len = rnd(5) == 0 and rnd(math.min(20, len - start) + 1) or 0
    local ins
    local r = rnd(10)
    if r == 0 then ins = ""
    elseif r <= 5 then ins = md_bits[rnd(#md_bits) + 1]
    else ins = string.sub("ab*[]#`~-=:(). \n\r", rnd(19) + 1, rnd(19) + 1) end
    local fin = start + old_len
    text = string.sub(text, 1, start) .. ins .. string.sub(text, fin + 1)
    if #text > 2500 then
      text = text:sub(1, 1800)
    end
    local read = function(s, n) return text:sub(s + 1, s + n) end
    kept:apply_edit(start, start + #ins, old_len, read)
    if kept.pending_resplit then
      -- queries for the old settled part still answer while pending
      assert(kept:section_at(0) ~= nil or #kept.sections == 0)
      kept:blocks_sync(kept.sections[1])
    end
    if iter % 25 == 0 or iter == edits then
      kept:finish_pending()
      local rebuilt = doc.rebuild(kept)
      if rebuilt ~= text then
        error(string.format("sliced markdown rebuild mismatch seed=%d iter=%d", seed0, iter))
      end
      local fresh = doc.parse(text, "markdown")
      local a, b = md_shape(kept), md_shape(fresh)
      if a ~= b then
        error(string.format("sliced markdown edit mismatch seed=%d iter=%d text=%q", seed0, iter, text))
      end
      checked = checked + 1
    end
  end
  return checked
end
H.ok(md_slice_check(md_base, 101, 400) > 10, "sliced markdown LF")
H.ok(md_slice_check((md_base:gsub("\n", "\r\n")):sub(1, -3), 102, 400) > 10, "sliced markdown CRLF no final newline")
H.ok(md_slice_check("# H\n\nbad byte \255 and [ref]\n\n[ref]: /x", 103, 300) > 10, "sliced markdown invalid UTF-8 no final newline")

-- Several edits while a scan is pending; finish_pending gives the exact tree.
do
  local text = md_base
  local kept = doc.parse(text, "markdown")
  kept._scan_budget_ms = 0.000001
  local saw_pending = false
  local edits = { {0, 0, "```\n"}, {2, 2, "x"}, {5, 0, "# P\n"}, {0, 1, ""}, {10, 11, "y\n"} }
  for _, e in ipairs(edits) do
    local start, old_len, ins = e[1], e[2], e[3]
    if start > #text then start = #text end
    if start + old_len > #text then old_len = #text - start end
    text = text:sub(1, start) .. ins .. text:sub(start + old_len + 1)
    kept:apply_edit(start, start + #ins, old_len, function(s, n) return text:sub(s + 1, s + n) end)
    if kept.pending_resplit then saw_pending = true end
  end
  H.ok(saw_pending, "edits while pending observed")
  kept:finish_pending()
  H.eq(doc.rebuild(kept), text, "pending finish rebuild")
  H.eq(md_shape(kept), md_shape(doc.parse(text, "markdown")), "pending finish shape")
end

-- Inline nodes that end their line end before the line break, whatever starts the next line.
for _, text in ipairs { "a [b](c)\nd\ne\n", "**b**\n  d\n", "> `b`\n> d\n", "- *b*\n  d\n", "**b**\r\nd\r\n" } do
  local tree = doc.parse(text, "markdown")
  local found = 0
  for _, b in ipairs(tree:blocks_sync(tree.sections[1])) do
    local root = b.kind == "paragraph" and doc.inline(tree, b)
    for _, n in ipairs(root and root.children or {}) do
      if n.kind ~= "text" and n.kind ~= "softbreak" and n.finish > n.start then
        found = found + 1
        H.ok(not text:sub(n.start + 1, n.finish):find("[\r\n]"), string.format("%q %s", text, n.kind))
      end
    end
  end
  H.ok(found > 0, "no inline node in " .. text)
end

H.eq(doc.rebuild(doc.parse("", "markdown")), "", "empty markdown")
H.eq(doc.rebuild(doc.parse("a\r\nb", "markdown")), "a\r\nb", "CRLF no final newline")
