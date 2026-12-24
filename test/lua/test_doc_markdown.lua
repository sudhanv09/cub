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
  for _, b in ipairs(tree.top or {}) do render_block(tree, b, out, false) end
  return table.concat(out)
end

local md = io.open("test/data/doc/sample.md"):read("*a")
local t = doc.parse(md, "markdown")
H.eq(doc.rebuild(t), md, "markdown rebuild")
local html = render(t)
H.ok(html:find("<h1>Heading <em>one</em></h1>", 1, true), "heading")
H.ok(html:find("<table>", 1, true), "table")
H.ok(html:find('<code class="language-lua">', 1, true), "code language")
H.eq(t.blocks[1].kind, "front_matter")

-- CommonMark 0.31.2 examples (stored JSON, no Emacs or network needed)
local data = json.decode(io.open("test/data/doc/commonmark_examples.json"):read("*a"))
local pass, total = 0, #data
for _, ex in ipairs(data) do
  local tree = doc.parse(ex.markdown, "markdown")
  if render(tree) == ex.html then pass = pass + 1 end
end
print(string.format("CommonMark 0.31.2 examples: %d/%d pass", pass, total))
H.ok(pass >= 619, "CommonMark pass count regressed")
H.eq(doc.rebuild(doc.parse("", "markdown")), "", "empty markdown")
H.eq(doc.rebuild(doc.parse("a\r\nb", "markdown")), "a\r\nb", "CRLF no final newline")
