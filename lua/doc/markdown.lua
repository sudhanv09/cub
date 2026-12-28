-- doc.markdown: CommonMark 0.31.2 blocks and inlines, plus GFM tables,
-- task lists, strikethrough, extended autolinks, footnotes and YAML front
-- matter.  Produces the shared document model from lua/doc.lua.
local inline = require "doc.inline"

local M = {}

local HTML_BLOCK_6 = {
  address = true, article = true, aside = true, base = true, basefont = true, blockquote = true,
  body = true, caption = true, center = true, col = true, colgroup = true, dd = true, details = true,
  dialog = true, dir = true, div = true, dl = true, dt = true, fieldset = true, figcaption = true,
  figure = true, footer = true, form = true, frame = true, frameset = true, h1 = true, h2 = true,
  h3 = true, h4 = true, h5 = true, h6 = true, head = true, header = true, hr = true, html = true,
  iframe = true, legend = true, li = true, link = true, main = true, menu = true, menuitem = true,
  nav = true, noframes = true, ol = true, optgroup = true, option = true, p = true, param = true,
  search = true, section = true, summary = true, table = true, tbody = true, td = true, tfoot = true,
  th = true, thead = true, title = true, tr = true, track = true, ul = true,
}
local HTML_BLOCK_1 = { script = true, pre = true, style = true, textarea = true }

local function expand_line(text)
  local exp, map = {}, {}
  local col = 0
  for o = 0, #text - 1 do
    local b = string.byte(text, o + 1)
    if b == 9 then
      map[col + 1] = o
      local n = 4 - (col % 4)
      for k = 1, n - 1 do map[col + k + 1] = o end
      exp[#exp + 1] = string.rep(" ", n)
      col = col + n
      map[col + 1] = o + 1
    else
      map[col + 1] = o
      exp[#exp + 1] = string.char(b)
      col = col + 1
      map[col + 1] = o + 1
    end
  end
  if col == 0 then map[1] = 0 end
  map[col + 1] = #text
  return table.concat(exp), map
end

local function ensure_exp(p, li)
  local l = p.lines[li]
  if not l.exp then
    local exp, map = expand_line(l.text)
    l.exp, l.map = exp, map
  end
  return l
end

local function build_parser(text, tick)
  local lines, starts = inline.split_lines(text, tick)
  local p = { text = text, lines = lines, starts = starts, n = #lines, blocks = {},
    link_defs = {}, footnotes = {}, marks = {} }
  return p
end

local function vtext(p, v)
  local l = ensure_exp(p, v.li)
  return string.sub(l.exp, v.c1 + 1, v.c2)
end

local function vblank(p, v)
  return vtext(p, v):match("^ *$") ~= nil
end

local function vindent(p, v)
  local t = vtext(p, v)
  local n = #t:match("^ *")
  return n, t
end

local function vstrip(p, v, n)
  local ind = vindent(p, v)
  local cut = math.min(n, ind)
  return { li = v.li, c1 = v.c1 + cut, c2 = v.c2 }
end

-- Original byte offset of column c in line li.
local function abs_col(p, li, c)
  local l = ensure_exp(p, li)
  local off = l.map[c + 1] or #l.text
  return l.start + off
end

local function view_abs_start(p, v) return abs_col(p, v.li, v.c1) end
local function view_abs_end(p, v) return abs_col(p, v.li, v.c2) end

local function mk(p, kind, parent, start, finish, l1, l2, fields)
  local n = { kind = kind, start = start, finish = finish,
    line = l1 - 1, end_line = l2, parent = parent }
  if fields then for k, v in pairs(fields) do n[k] = v end end
  p.blocks[#p.blocks + 1] = n
  if parent then
    if not parent.children then parent.children = {} end
    parent.children[#parent.children + 1] = n
  end
  return n
end

local function norm_label(s)
  s = s:gsub("%s+", " "):gsub("^ ", ""):gsub(" $", ""):lower()
  s = s:gsub("\195\159", "ss"):gsub("\225\186\158", "ss")
  -- Greek uppercase to lowercase (CommonMark case folding).
  -- U+0391..U+039F (0xCE 0x91..0x9F) -> U+03B1..U+03BF (0xCE 0xB1..0xBF)
  s = s:gsub("\206([\145-\159])", function(b)
    return "\206" .. string.char(string.byte(b) + 32)
  end)
  -- U+03A0..U+03A1, U+03A3..U+03A9 (0xCE 0xA0..0xA1, 0xA3..0xA9) -> U+03C0..U+03C1, U+03C3..U+03C9 (0xCF 0x80..0x81, 0x83..0x89)
  s = s:gsub("\206([\160-\161\163-\169])", function(b)
    return "\207" .. string.char(string.byte(b) - 32)
  end)
  -- Final sigma U+03C2 (0xCF 0x82) -> sigma U+03C3 (0xCF 0x83)
  s = s:gsub("\207\130", "\207\131")
  return s
end

-- View helpers that create a single-line range covering stripped content.
local function line_view(p, li) return { li = li, c1 = 0, c2 = #ensure_exp(p, li).exp } end

local function is_blank_line(p, li)
  return ensure_exp(p, li).exp:match("^ *$") ~= nil
end

local function fence_open(p, v)
  local ind, t = vindent(p, v)
  if ind > 3 then return nil end
  local rest = t:sub(ind + 1)
  local m = rest:match("^(`+)%s*$")
  local fence, info = rest:match("^(`+)(.*)$")
  local ch = "`"
  if not fence or info:find("`") then
    fence, info = rest:match("^(~+)(.*)$")
    ch = "~"
  end
  if not fence or #fence < 3 then return nil end
  if ch == "`" and info:find("`") then return nil end
  info = info:match("^%s*(.-)%s*$")
  return { ch = ch, len = #fence, info = info, indent = ind }
end

local function atx_heading(p, v)
  local ind, t = vindent(p, v)
  if ind > 3 then return nil end
  local rest = t:sub(ind + 1)
  local hashes, after = rest:match("^(#+)(.*)$")
  if not hashes or #hashes > 6 then return nil end
  if after ~= "" and not after:match("^[ \t]") then return nil end
  -- closing sequence of #'s preceded by whitespace
  local lead = after:match("^[ \t]*")
  local raw = after:gsub("[ \t]+$", "")
  local before_close = raw:match("^(.-)[ \t]+#+$")
  if before_close then raw = before_close end
  local content = raw:match("^[ \t]*(.-)$") or raw
  local content_col = ind + #hashes + #lead
  local content_end_col = content_col + #content
  return { level = #hashes, content = content, c1 = content_col, c2 = content_end_col }
end

local function thematic_break(p, v)
  local ind, t = vindent(p, v)
  if ind > 3 then return nil end
  local rest = t:sub(ind + 1)
  local c = rest:match("^([%-%*_])")
  if not c then return nil end
  local n = 0
  for i = 1, #rest do
    local x = rest:sub(i, i)
    if x == c then n = n + 1
    elseif x ~= " " and x ~= "\t" then return nil end
  end
  if n >= 3 then return true end
  return nil
end

local function list_marker(p, v)
  local ind, t = vindent(p, v)
  if ind > 3 then return nil end
  local rest = t:sub(ind + 1)
  local bullet, after = rest:match("^([%-%+%*])( +.*)$")
  if not bullet then
    if rest:match("^[%-%+%*] *$") then bullet, after = rest:sub(1, 1), "" end
  end
  local ordered, num, delim
  if not bullet then
    num, delim, after = rest:match("^(%d+)([%.)])( +.*)$")
    if not num then
      num, delim = rest:match("^(%d+)([%.)])$")
      if num then after = "" end
    end
    if num and #num <= 9 then ordered = true else num = nil end
  end
  if not bullet and not ordered then return nil end
  local marker_len = ordered and (#num + 1) or 1
  local spaces = 0
  if after then
    spaces = #after:match("^ *")
    if after:match("^ *$") then spaces = 1 end
  end
  local content_indent
  local spaces_used = spaces
  if spaces >= 5 then spaces_used = 1 end
  content_indent = ind + marker_len + spaces_used
  return {
    ordered = ordered, bullet = ordered and (num .. delim) or bullet,
    num = ordered and tonumber(num) or nil,
    marker_col = ind, marker_len = marker_len, spaces = spaces,
    content_col = content_indent,
  }
end

local function complete_tag(s)
  local i = 1
  local n = #s
  local function ch() return s:sub(i, i) end
  if ch() ~= "<" then return false end
  i = i + 1
  local closing = false
  if ch() == "/" then closing = true i = i + 1 end
  local name = s:match("^[A-Za-z][A-Za-z0-9-]*", i)
  if not name then return false end
  if not closing and HTML_BLOCK_1[name:lower()] then return false end
  i = i + #name
  if closing then
    while i <= n and (ch() == " " or ch() == "\t") do i = i + 1 end
    return i <= n and ch() == ">" and i == n
  end
  while i <= n do
    local c = ch()
    if c == ">" then
      i = i + 1
      while i <= n and (ch() == " " or ch() == "\t") do i = i + 1 end
      return i > n
    elseif c == "/" and s:sub(i + 1, i + 1) == ">" then
      i = i + 2
      while i <= n and (ch() == " " or ch() == "\t") do i = i + 1 end
      return i > n
    elseif c == " " or c == "\t" then
      while i <= n and (ch() == " " or ch() == "\t") do i = i + 1 end
      if i > n then return false end
      if ch() == ">" or (ch() == "/" and s:sub(i + 1, i + 1) == ">") then
        goto continue_loop
      end
      local attr = s:match("^[A-Za-z_:][A-Za-z0-9_.:-]*", i)
      if not attr then return false end
      i = i + #attr
      local after_attr = i
      while i <= n and (ch() == " " or ch() == "\t") do i = i + 1 end
      if ch() == "=" then
        i = i + 1
        while i <= n and (ch() == " " or ch() == "\t") do i = i + 1 end
        local q = ch()
        if q == '"' or q == "'" then
          local close = s:find(q, i + 1, true)
          if not close then return false end
          i = close + 1
        else
          local val = s:match("^[^%s'\"=<>`]+", i)
          if not val then return false end
          i = i + #val
        end
      else
        i = after_attr
      end
      ::continue_loop::
    else
      return false
    end
  end
  return false
end

local function match_html_start(t)
  local ind = #t:match("^ *")
  if ind > 3 then return nil end
  local rest = t:sub(ind + 1)
  local low = rest:lower()
  local prefix, tag = low:match("^(</?)([a-z][a-z0-9]*)")
  if tag then
    local after = rest:sub(#prefix + #tag + 1)
    if prefix == "<" and HTML_BLOCK_1[tag] and (after == "" or after:match("^[ \t>]") ~= nil) then
      return 1
    end
    if HTML_BLOCK_6[tag] and (after == "" or after:match("^[ \t>]") ~= nil or after:match("^/>") ~= nil) then
      return 6
    end
  end
  if low:match("^<!%-%-") then return 2 end
  if low:match("^<%?") then return 3 end
  if rest:match("^<![A-Za-z]") then return 4 end
  if rest:match("^<!%[CDATA%[") then return 5 end
  -- type 7: a complete open or closing tag alone on the line
  if rest:sub(1, 1) == "<" and complete_tag(rest:gsub("[ \t]+$", "")) then return 7 end
  return nil
end

local function html_block_start(p, v)
  return match_html_start(vtext(p, v))
end

local function html_block_end(kind, t)
  local low = t:lower()
  if kind == 1 then return low:find("</script>", 1, true) or low:find("</pre>", 1, true) or low:find("</style>", 1, true) or low:find("</textarea>", 1, true) end
  if kind == 2 then return low:find("-->", 1, true) end
  if kind == 3 then return low:find("?>", 1, true) end
  if kind == 4 then return low:find(">", 1, true) end
  if kind == 5 then return low:find("]]>", 1, true) end
  return nil
end

local function link_def_line(p, v)
  local ind, t = vindent(p, v)
  if ind > 3 then return nil end
  local rest = t:sub(ind + 1)
  local label, after = rest:match("^%[([^%]]+)%]:%s*(.*)$")
  if not label then return nil end
  local dest, rest2
  if after:sub(1, 1) == "<" then
    dest, rest2 = after:match("^<([^<>]*)>(.*)$")
  else
    dest, rest2 = after:match("^([^%s]+)(.*)$")
  end
  if not dest or dest == "" then return nil end
  local title
  local tr = rest2:match("^%s+(.+)$")
  if tr then
    title = tr:match('^"(.*)"%s*$') or tr:match("^'(.*)'%s*$") or tr:match("^%((.*)%)%s*$")
    if not title then
      if tr:match("^[%s]*$") then title = nil else return nil end
    end
  elseif rest2:match("^[ \t]*$") then
    rest2 = ""
  else
    return nil
  end
  return label, dest, title
end

local parse_blocks, interrupts_paragraph

-- Whether a line ends a table: a blank one, one without a bar, one that starts another block, and
-- one that has left the quote or list the table is in.
local function ends_table(p, v)
  return v.lazy or vblank(p, v) or not vtext(p, v):find("|", 1, true) or vindent(p, v) >= 4
    or list_marker(p, v) ~= nil or interrupts_paragraph(p, v)
end

local function split_row(p, v)
  local t = vtext(p, v)
  local cells = {}
  local bars = {}
  -- find unescaped pipes positions (1-based in t)
  local esc = false
  for k = 1, #t do
    local ch = t:sub(k, k)
    if esc then esc = false
    elseif ch == "\\" then esc = true
    elseif ch == "|" then bars[#bars + 1] = k end
  end
  -- The bars around a row are optional.
  local prev = 1
  local bounds = {}
  for bi, b in ipairs(bars) do
    if bi > 1 or not t:sub(1, b - 1):match("^ *$") then bounds[#bounds + 1] = { prev, b - 1 } end
    prev = b + 1
  end
  if #bounds == 0 or t:find("%S", prev) then bounds[#bounds + 1] = { prev, #t } end
  for _, b in ipairs(bounds) do
    local raw = t:sub(b[1], b[2])
    local lead = #raw:match("^ *")
    local trail = #raw:match(" *$")
    local cs = b[1] + lead - 1 -- 0-based within view text
    local ce = b[2] - trail
    if ce < cs then ce = cs end
    cells[#cells + 1] = { cs = cs, ce = ce, text = raw:sub(lead + 1, #raw - trail) }
  end
  return cells
end

-- The cells of a header and the alignments below it when the two lines start a table, else nil.
local function table_start(p, header_v, delim_v)
  if delim_v.lazy then return nil end
  local delim_text = vtext(p, delim_v)
  if not delim_text:find("-", 1, true) then return nil end
  local align = {}
  local ds = delim_text:match("^ *(.-) *$"):gsub("^|", ""):gsub("|$", "")
  for c in (ds .. "|"):gmatch("([^|]*)|") do
    local x = c:match("^[ \t]*(.-)[ \t]*$")
    if not x:match("^:?%-+:?$") then return nil end
    local left = x:sub(1, 1) == ":"
    local right = x:sub(-1) == ":"
    align[#align + 1] = (left and right and "center") or (left and "left") or (right and "right") or "none"
  end
  if not vtext(p, header_v):find("|", 1, true) and not delim_text:find("|", 1, true) then return nil end
  local cells = split_row(p, header_v)
  if #cells ~= #align then return nil end
  return cells, align
end

-- Whether the last of these lines belongs to a table, in whatever quotes and lists. Only an open
-- paragraph goes on in a line that has left its quote or list; a table does not.
local function ends_in_table(p, views)
  local function inner(v)
    while true do
      local ind, t = vindent(p, v)
      local lm = ind <= 3 and list_marker(p, v)
      local skip
      if ind <= 3 and t:sub(ind + 1, ind + 1) == ">" then skip = ind + (t:sub(ind + 2, ind + 2) == " " and 2 or 1)
      elseif lm then skip = lm.content_col end
      if not skip or v.c1 + skip >= v.c2 then return v end
      v = { li = v.li, c1 = v.c1 + skip, c2 = v.c2 }
    end
  end
  for k = #views, 2, -1 do
    local v = views[k]
    if v.lazy or vblank(p, v) then return false end
    if table_start(p, inner(views[k - 1]), inner(v)) then return true end
    if not vtext(p, v):find("|", 1, true) then return false end
  end
  return false
end

local function parse_table(p, views, i, parent)
  local header_v, delim_v = views[i], views[i + 1]
  local header_cells, align = table_start(p, header_v, delim_v)
  if not header_cells then return nil end
  local start_abs = view_abs_start(p, header_v)
  local table_node = mk(p, "table", parent, start_abs, 0, header_v.li, header_v.li,
    { rows = {}, align = align })
  local rows = table_node.rows
  local function add_row(v, cells, row_type)
    local row = mk(p, "table_row", table_node, view_abs_start(p, v), view_abs_end(p, v), v.li, v.li,
      { cells = {}, row_type = row_type })
    for _, c in ipairs(cells) do
      -- map cell bounds back to column offsets in exp
      local base_col = v.c1
      local col_start = base_col + c.cs
      local col_end = base_col + c.ce
      local cell = mk(p, "table_cell", row, abs_col(p, v.li, col_start), abs_col(p, v.li, col_end), v.li, v.li,
        { content_start = abs_col(p, v.li, col_start), content_end = abs_col(p, v.li, col_end), value = c.text })
      row.cells[#row.cells + 1] = cell
    end
    rows[#rows + 1] = row
    return row
  end
  add_row(header_v, header_cells, "header")
  local j = i + 2
  local last_v = delim_v
  while j <= #views do
    if p.tick and j % 8 == 0 then p.tick() end
    local v = views[j]
    if ends_table(p, v) then break end
    local cells = split_row(p, v)
    -- pad/truncate to align count
    while #cells < #align do cells[#cells + 1] = { cs = 0, ce = 0, text = "" } end
    while #cells > #align do cells[#cells] = nil end
    add_row(v, cells, "standard")
    last_v = v
    j = j + 1
  end
  table_node.finish = p.lines[last_v.li].finish
  table_node.end_line = last_v.li
  table_node.rule_start = abs_col(p, delim_v.li, 0)
  table_node.rule_finish = p.lines[delim_v.li].finish
  return table_node, j - 1
end

-- Block starts that interrupt a paragraph (CommonMark + GFM).
function interrupts_paragraph(p, v)
  if vblank(p, v) then return true end
  if atx_heading(p, v) then return true end
  if fence_open(p, v) then return true end
  if thematic_break(p, v) then return true end
  if html_block_start(p, v) then
    local kind = html_block_start(p, v)
    if kind ~= 7 then return true end
  end
  local ind, t = vindent(p, v)
  local rest = t:sub(ind + 1)
  if ind <= 3 and rest:match("^>") then return true end
  if ind <= 3 then
    local lm = list_marker(p, v)
    if lm then
      if lm.ordered then
        if lm.num == 1 and not vblank(p, { li = v.li, c1 = v.c1 + lm.content_col, c2 = v.c2 }) then return true end
      elseif not vblank(p, { li = v.li, c1 = v.c1 + lm.content_col, c2 = v.c2 }) then
        return true
      end
    end
  end
  return false
end

local decode_entity

local function decode_md_string(s)
  s = s:gsub("\\([!\"#$%%&'()*+,%-%./:;<=>?@%[\\%]^_`{|}~])", "%1")
  s = s:gsub("&([A-Za-z0-9#]+);", function(body)
    return decode_entity(body) or ("&" .. body .. ";")
  end)
  return s
end

local function parse_link_def(p, views, i, parent)
  local first = views[i]
  local first_text = vtext(p, first)
  local lead = #first_text:match("^ *")
  if lead > 3 then return nil end
  if first_text:sub(lead + 1, lead + 1) ~= "[" then return nil end
  -- gather non-blank lines
  local lines = {}
  local offs = {}
  local total = 0
  local k = i
  while k <= #views and #lines < 40 do
    local v = views[k]
    if vblank(p, v) then break end
    local t = vtext(p, v)
    offs[#lines + 1] = total
    lines[#lines + 1] = t
    total = total + #t + 1
    k = k + 1
  end
  local s = table.concat(lines, "\n")
  local n = #s
  local pos = 1
  local function ch(off) if off < 1 or off > n then return "" end return s:sub(off, off) end
  -- skip up to three spaces
  while pos <= n and ch(pos) == " " and pos <= 4 do pos = pos + 1 end
  if ch(pos) ~= "[" then return nil end
  pos = pos + 1
  local label_buf = {}
  local label_start = pos
  local closed = false
  while pos <= n do
    local c = ch(pos)
    if c == "\\" and pos < n then
      label_buf[#label_buf + 1] = s:sub(pos, pos + 1)
      pos = pos + 2
    elseif c == "]" then
      closed = true
      break
    elseif c == "[" then
      return nil
    else
      label_buf[#label_buf + 1] = c
      pos = pos + 1
    end
  end
  if not closed then return nil end
  local label_raw = table.concat(label_buf)
  if label_raw == "" or #label_raw > 999 or label_raw:match("^%s*$") then return nil end
  pos = pos + 1
  if ch(pos) ~= ":" then return nil end
  pos = pos + 1
  -- whitespace and up to one line ending
  local newline_count = 0
  while pos <= n do
    local c = ch(pos)
    if c == " " or c == "\t" then pos = pos + 1
    elseif c == "\n" and newline_count == 0 then
      newline_count = newline_count + 1
      pos = pos + 1
    else break end
  end
  if ch(pos) == "" then return nil end
  -- destination
  local dest
  if ch(pos) == "<" then
    local start = pos + 1
    local j = start
    local buf = {}
    while j <= n do
      local c = ch(j)
      if c == "\\" and j < n then buf[#buf + 1] = s:sub(j, j + 1) j = j + 2
      elseif c == ">" then break
      elseif c == "<" or c == "\n" then return nil
      else buf[#buf + 1] = c j = j + 1 end
    end
    if ch(j) ~= ">" then return nil end
    dest = decode_md_string(table.concat(buf))
    pos = j + 1
  else
    local buf = {}
    local depth = 0
    local j = pos
    while j <= n do
      local c = ch(j)
      if c == "\\" and j < n then buf[#buf + 1] = s:sub(j, j + 1) j = j + 2
      elseif c == "(" then depth = depth + 1 buf[#buf + 1] = c j = j + 1
      elseif c == ")" then
        if depth == 0 then break end
        depth = depth - 1
        buf[#buf + 1] = c
        j = j + 1
      elseif c:match("[%s]") or c:byte() < 32 then break
      else buf[#buf + 1] = c j = j + 1 end
    end
    if depth ~= 0 or j == pos then return nil end
    dest = decode_md_string(table.concat(buf))
    pos = j
  end
  local dest_end = pos - 1
  local dest_line_end = s:find("\n", dest_end + 1, true) or (n + 1)
  -- optional title, on the same line or the next line
  local function parse_title(at, allow_newline)
    local j = at
    local saw_nl = false
    while j <= n and (ch(j) == " " or ch(j) == "\t") do j = j + 1 end
    if ch(j) == "\n" then
      if not allow_newline then return nil end
      saw_nl = true
      j = j + 1
      while j <= n and (ch(j) == " " or ch(j) == "\t") do j = j + 1 end
      if ch(j) == "\n" or ch(j) == "" then return nil end
    end
    local opener = ch(j)
    if opener ~= '"' and opener ~= "'" and opener ~= "(" then return nil end
    local closer = opener == "(" and ")" or opener
    j = j + 1
    local buf = {}
    while j <= n do
      local c = ch(j)
      if c == "\\" and j < n then buf[#buf + 1] = s:sub(j, j + 1) j = j + 2
      elseif c == closer then
        local k2 = j + 1
        while k2 <= n and (ch(k2) == " " or ch(k2) == "\t") do k2 = k2 + 1 end
        if k2 > n or ch(k2) == "\n" then
          return decode_md_string(table.concat(buf)), k2, saw_nl
        end
        return nil
      elseif opener == "(" and c == "(" then return nil
      elseif c == "\n" then
        -- no blank line inside a title
        local k2 = j + 1
        while k2 <= n and (ch(k2) == " " or ch(k2) == "\t") do k2 = k2 + 1 end
        if k2 > n or ch(k2) == "\n" then return nil end
        buf[#buf + 1] = c
        j = j + 1
      else
        buf[#buf + 1] = c
        j = j + 1
      end
    end
    return nil
  end
  local title, title_end, title_after = nil, nil, nil
  local after_dest = dest_end + 1
  local rest_pos = after_dest
  while rest_pos <= n and (ch(rest_pos) == " " or ch(rest_pos) == "\t") do rest_pos = rest_pos + 1 end
  local same_line_more = (rest_pos <= n and ch(rest_pos) ~= "\n")
  if same_line_more then
    if rest_pos == after_dest then return nil end
    local t, te = parse_title(after_dest, false)
    if not t then return nil end
    title, title_end = t, te
  else
    local t, te, nl = parse_title(after_dest, true)
    if t then title, title_end = t, te end
  end
  local last_off
  if title then last_off = title_end else last_off = dest_end end
  -- line number of last_off within joined text (1-based line count)
  local prefix = s:sub(1, last_off - 1)
  local _, newlines = prefix:gsub("\n", "")
  local line_no = newlines + 1
  if line_no > #lines then return nil end
  local end_view = views[i + line_no - 1]
  local node = mk(p, "link_definition", parent, view_abs_start(p, first), p.lines[end_view.li].finish,
    first.li, end_view.li, { label = label_raw, dest = dest, title = title })
  local nkey = norm_label(label_raw)
  if not p.link_defs[nkey] then p.link_defs[nkey] = { dest = dest, title = title } end
  return node, i + line_no - 1
end

local function parse_paragraph(p, views, i, parent)
  local lines = {}
  local j = i
  while j <= #views do
    if p.tick and j % 8 == 0 then p.tick() end
    local v = views[j]
    -- setext underline (before block interruption: --- is both)
    if j > i and not v.lazy then
      local ind, t = vindent(p, v)
      if ind <= 3 then
        local rest = t:sub(ind + 1)
        if rest:match("^=+ *$") or rest:match("^-+ *$") then
          -- turn collected lines into a heading
          local level = rest:sub(1, 1) == "=" and 1 or 2
          local first_v = lines[1]
          local last_v = lines[#lines]
          local content_parts = {}
          local cstart = abs_col(p, first_v.li, first_v.c1 + (vindent(p, first_v)))
          local cend = abs_col(p, last_v.li, last_v.c2 - (#vtext(p, last_v):match(" *$")))
          if #lines == 1 then cend = abs_col(p, last_v.li, last_v.c1 + (vindent(p, first_v)) + #vtext(p, first_v):match("^ *(.-)%s*$")) end
          for k = 1, #lines do
            local vv = lines[k]
            local ind2, tt = vindent(p, vv)
            local txt = tt:sub(math.min(ind2, 3) + 1):match("^ *(.-)%s*$")
            content_parts[#content_parts + 1] = txt
          end
          local text_content = table.concat(content_parts, "\n")
          -- recalculate contiguous content range across lines: from first content byte to last line eol (including indentation between)
          cstart = abs_col(p, first_v.li, first_v.c1 + math.min(vindent(p, first_v), 3))
          cend = abs_col(p, last_v.li, last_v.c2)
          cend = p.lines[last_v.li].start + #p.lines[last_v.li].text -- eol original
          while cend > cstart and p.text:sub(cend, cend):match("[ \t]") do cend = cend - 1 end
          local line_info = {}
          for k = 1, #lines do
            local vv = lines[k]
            local ind2, tt = vindent(p, vv)
            local strip = math.min(ind2, 3)
            local c2 = vv.c2
            if k == #lines then
              local trail = #tt:match("[ \t]*$")
              c2 = c2 - trail
            end
            local l = p.lines[vv.li]
            line_info[#line_info + 1] = { li = vv.li, c1 = vv.c1 + strip, c2 = c2,
              abs_start = abs_col(p, vv.li, vv.c1 + strip), abs_end = abs_col(p, vv.li, c2),
              newline_abs = l.start + #l.text }
          end
          local h = mk(p, "heading", parent, view_abs_start(p, first_v), p.lines[v.li].finish, first_v.li, v.li,
            { level = level, title = text_content, title_start = cstart, title_finish = cend,
              content_start = cstart, content_end = cend, setext = true, _lines = line_info })
          return h, j
        end
      end
    end
    if j > i and not v.lazy and interrupts_paragraph(p, v) then break end
    if vblank(p, v) then break end
    lines[#lines + 1] = v
    j = j + 1
  end
  if #lines == 0 then return nil, i end
  local first_line = lines[1]
  local last_line = lines[#lines]
  local start_abs = abs_col(p, first_line.li, first_line.c1 + math.min(vindent(p, first_line), 3))
  local finish_abs = p.lines[last_line.li].finish
  local content_end = p.lines[last_line.li].start + #p.lines[last_line.li].text
  -- strip up to 3 leading spaces on each line for content; semantic content
  -- range covers from first line content start through last line end.
  -- Build a synthetic content string for inline: lines joined with "\n"; but
  -- inline needs source ranges and inline parser works on original bytes.
  -- We record per-line content columns in node._lines for the inline parser.
  local line_info = {}
  for k = 1, #lines do
    local v = lines[k]
    local ind = vindent(p, v)
    local strip = k == 1 and math.min(ind, 4) or #(vtext(p, v):match("^[ \t]*"))
    local c1 = v.c1 + strip
    local c2 = v.c2
    local l = p.lines[v.li]
    line_info[#line_info + 1] = { li = v.li, c1 = c1, c2 = c2,
      abs_start = abs_col(p, v.li, c1), abs_end = abs_col(p, v.li, c2),
      newline_abs = l.start + #l.text }
  end
  local para = mk(p, "paragraph", parent, start_abs, finish_abs, first_line.li, last_line.li,
    { content_start = start_abs, content_end = content_end, _lines = line_info,
      _md = true, _text = table.concat((function()
        local t = {}
        for k = 1, #line_info do
          local li = line_info[k]
          local l = p.lines[li.li]
          t[#t + 1] = string.sub(ensure_exp(p, li.li).exp, li.c1 + 1, li.c2)
        end
        return t
      end)(), "\n") })
  return para, j - 1
end

parse_blocks = function(p, views, parent, opts)
  opts = opts or {}
  local i = 1
  local out = {}
  while i <= #views do
    if p.tick and i % 8 == 0 then p.tick() end
    local v = views[i]
    if vblank(p, v) then
      i = i + 1
    else
      local before = #p.blocks
      local node, nxt
      local ind, t = vindent(p, v)
      local rest = t:sub(ind + 1)
      -- front matter only at the very start of the document
      if not opts.no_front and i == 1 and v.li == 1 and ind == 0 and rest == "---" then
        local j = i + 1
        local endv
        local yaml_like = false
        while j <= #views do
          local r = vtext(p, views[j]):match("^%s*(.-)%s*$")
          if r == "---" or r == "..." then endv = views[j] break end
          if r:match("^[%w_%-]+%s*:") then yaml_like = true end
          j = j + 1
        end
        if endv and yaml_like then
          node = mk(p, "front_matter", parent, view_abs_start(p, v), p.lines[endv.li].finish,
            v.li, endv.li, { format = "yaml",
              value_start = p.lines[v.li].finish,
              value_end = p.lines[endv.li].start })
          node.value = p.text:sub(node.value_start + 1, node.value_end)
          nxt = j
          i = nxt + 1
        end
      end
      if not node then
        -- blockquote
        if ind <= 3 and rest:match("^>") then
          local qviews = {}
          local j = i
          local last_li = v.li
          local content_col = ind + 1
          if rest:sub(2, 2) == " " then content_col = content_col + 1 end
          qviews[#qviews + 1] = { li = v.li, c1 = v.c1 + content_col, c2 = v.c2 }
          local function quote_is_para(qv)
            if vblank(p, qv) then return false end
            local qi, qt = vindent(p, qv)
            if qi >= 4 then return false end
            if fence_open(p, qv) or atx_heading(p, qv) or thematic_break(p, qv)
                or html_block_start(p, qv) then
              return false
            end
            return true
          end
          local para_open = quote_is_para(qviews[#qviews])
          j = j + 1
          while j <= #views do
            if p.tick and j % 8 == 0 then p.tick() end
            local vv = views[j]
            local tt = vtext(p, vv)
            local i2, _ = vindent(p, vv)
            local r2 = tt:sub(i2 + 1)
            if i2 <= 3 and r2:sub(1, 1) == ">" then
              local cc = i2 + 1
              if r2:sub(2, 2) == " " then cc = cc + 1 end
              qviews[#qviews + 1] = { li = vv.li, c1 = vv.c1 + cc, c2 = vv.c2 }
              para_open = quote_is_para(qviews[#qviews])
              last_li = vv.li
              j = j + 1
            elseif not vblank(p, vv) and para_open and not interrupts_paragraph(p, vv)
                and not ends_in_table(p, qviews) then
              -- lazy continuation of a paragraph inside the quote
              qviews[#qviews + 1] = { li = vv.li, c1 = vv.c1, c2 = vv.c2, lazy = true }
              last_li = vv.li
              j = j + 1
            else
              break
            end
          end
          local start_abs = abs_col(p, v.li, ind)
          local bq = mk(p, "quote", parent, start_abs, p.lines[last_li].finish, v.li, last_li, {})
          parse_blocks(p, qviews, bq, opts)
          if not bq.children or #bq.children == 0 then bq.children = {} end
          node = bq
          nxt = j - 1
          i = j
        end
      end
      if not node then
        -- fenced code
        local f = fence_open(p, v)
        if f then
          local j = i + 1
          local endv
          local content_parts = {}
          while j <= #views do
            if p.tick and j % 8 == 0 then p.tick() end
            local vv = views[j]
            local tt = vtext(p, vv)
            local i2, _ = vindent(p, vv)
            local r2 = tt:sub(i2 + 1)
            if i2 <= 3 then
              local cl = r2:match("^" .. (f.ch == "`" and "`+" or "~+") .. " *$")
              if cl and #cl >= f.len then endv = vv break end
            end
            local strip = math.min(i2, f.indent)
            content_parts[#content_parts + 1] = tt:sub(strip + 1)
            j = j + 1
          end
          local last_li = endv and endv.li or (views[j - 1] and views[j - 1].li or v.li)
          local finish_abs = endv and p.lines[endv.li].finish or p.lines[last_li].finish
          local value = #content_parts > 0 and (table.concat(content_parts, "\n") .. "\n") or ""
          local lang, args = f.info:match("^(%S+)%s*(.*)$")
          node = mk(p, "code_block", parent, abs_col(p, v.li, ind), finish_abs, v.li, last_li,
            { fenced = true, fence = f.ch, fence_len = f.len, info = decode_md_string(f.info),
              language = decode_md_string(lang or ""), arguments = decode_md_string(args or ""), switches = {}, value = value,
              content_start = p.lines[v.li].finish,
              content_end = endv and p.lines[endv.li].start or p.lines[last_li].finish })
          nxt = endv and (j) or (j - 1)
          i = (nxt or j - 1) + 1
        end
      end
      if not node then
        -- ATX heading
        local h = atx_heading(p, v)
        if h then
          local ts = abs_col(p, v.li, v.c1 + h.c1)
          local te = abs_col(p, v.li, v.c1 + h.c2)
          node = mk(p, "heading", parent, abs_col(p, v.li, ind), p.lines[v.li].finish, v.li, v.li,
            { level = h.level, title = h.content, title_start = ts, title_finish = te,
              content_start = ts, content_end = te, todo = nil, priority = nil, tags = {}, tag_ranges = {},
              atx = true })
          nxt = i
          i = i + 1
        end
      end
      if not node and thematic_break(p, v) then
        node = mk(p, "rule", parent, abs_col(p, v.li, ind), p.lines[v.li].finish, v.li, v.li, {})
        i = i + 1
      end
      if not node then
        local hkind = html_block_start(p, v)
        if hkind then
          local j = i
          local parts = {}
          local last_li = v.li
          while j <= #views do
            local vv = views[j]
            local tt = vtext(p, vv)
            local i2, _ = vindent(p, vv)
            if j > i and hkind >= 6 and vblank(p, vv) then break end
            if j > i and hkind == 7 and vblank(p, vv) then break end
            parts[#parts + 1] = tt
            last_li = vv.li
            if hkind <= 5 and html_block_end(hkind, tt) then j = j + 1 break end
            j = j + 1
          end
          local value = table.concat(parts, "\n") .. "\n"
          node = mk(p, "html_block", parent, abs_col(p, v.li, ind), p.lines[last_li].finish, v.li, last_li,
            { value = value, html_type = hkind })
          i = j
        end
      end
      if not node then
        local lm = ind <= 3 and list_marker(p, v) or nil
        if lm then
          -- gather list items at this list's type and marker indent
          local start_li = v.li
          local last_li = v.li
          local list = mk(p, "list", parent, abs_col(p, v.li, v.c1 + lm.marker_col), 0, v.li, v.li,
            { ordered = lm.ordered == true, bullet = lm.ordered and nil or lm.bullet,
              counter = lm.num, items = {}, tight = true, descriptive = false })
          local items = list.items
          local tight = true
          local j = i
          while j <= #views do
            local vv = views[j]
            if thematic_break(p, vv) then break end
            local indj, tj = vindent(p, vv)
            local lm2 = list_marker(p, vv)
            if not lm2 or lm2.ordered ~= lm.ordered
                or (lm2.ordered and lm2.bullet:sub(-1) ~= lm.bullet:sub(-1))
                or (not lm2.ordered and lm2.bullet ~= lm.bullet) then
              break
            end
            -- collect this item's content views
            local item_views = {}
            local content_col = lm2.marker_col + lm2.marker_len +
              (lm2.spaces >= 5 and 1 or lm2.spaces)
            local first_col = lm2.marker_col + lm2.marker_len +
              (lm2.spaces >= 5 and 1 or lm2.spaces)
            if lm2.spaces == 0 and vtext(p, vv):match("^%s*[%-%+%*]$") then first_col = lm2.marker_col + lm2.marker_len end
            if lm2.spaces > 0 and lm2.spaces <= 4 then
              first_col = lm2.marker_col + lm2.marker_len + lm2.spaces
            end
            local fv = { li = vv.li, c1 = vv.c1 + first_col, c2 = vv.c2 }
            -- checkbox / task list
            local ctext = vtext(p, fv)
            local cb, after_cb = ctext:match("^%[([ xX])%][ \t]+(.*)$")
            local item_checkbox
            if cb then
              item_checkbox = cb == " " and "off" or "on"
              local skip = 3 + (#ctext - 3 - #after_cb)
              fv = { li = fv.li, c1 = fv.c1 + skip, c2 = fv.c2 }
            end
            item_views[#item_views + 1] = fv
            local item_blank = false
            local k = j + 1
            local last_item_v = vv
            local saw_blank = false
            while k <= #views do
              if p.tick and k % 8 == 0 then p.tick() end
              local nv = views[k]
              local ni, nt = vindent(p, nv)
              if vblank(p, nv) then
                -- look ahead: does the item continue?
                local m = k + 1
                while m <= #views and vblank(p, views[m]) do m = m + 1 end
                if m > #views then
                  k = m
                  break
                end
                local mvv = views[m]
                local mi, mt = vindent(p, mvv)
                local mlm = list_marker(p, mvv)
                local sibling = mlm and mlm.ordered == lm.ordered
                  and (mlm.ordered and mlm.bullet:sub(-1) == lm.bullet:sub(-1) or not mlm.ordered and mlm.bullet == lm.bullet)
                if sibling then
                  for z = k, m - 1 do item_views[#item_views + 1] = { li = views[z].li, c1 = views[z].c1, c2 = views[z].c2 } end
                  k = m
                  break
                end
                -- an item whose marker line is empty cannot start with a blank line
                if #item_views == 1 and vblank(p, item_views[1]) then
                  break
                end
                if mi >= content_col then
                  -- blank inside the item
                  item_blank = true
                  tight = false
                  item_views[#item_views + 1] = { li = nv.li, c1 = math.min(nv.c1 + content_col, nv.c2), c2 = nv.c2 }
                  k = k + 1
                elseif mlm and mlm.marker_col == lm.marker_col then
                  tight = false
                  k = m
                  break
                else
                  k = m
                  break
                end
              elseif ni >= content_col then
                local stripped = { li = nv.li, c1 = nv.c1 + content_col, c2 = nv.c2, lazy = nv.lazy }
                item_views[#item_views + 1] = stripped
                last_item_v = nv
                k = k + 1
              else
                -- sibling item or end of list; maybe lazy paragraph continuation
                if thematic_break(p, nv) then break end
                local mlm = list_marker(p, nv)
                if mlm then break end
                -- lazy continuation only if item ends with an open paragraph
                local lastchild = item_views[#item_views]
                local can_lazy = false
                if #item_views > 0 and not vblank(p, lastchild) and not interrupts_paragraph(p, nv)
                    and not ends_in_table(p, item_views) then
                  -- check if previous content line is paragraphish (not code etc)
                  can_lazy = true
                end
                if can_lazy then
                  item_views[#item_views + 1] = { li = nv.li, c1 = nv.c1, c2 = nv.c2, lazy = true }
                  last_item_v = nv
                  k = k + 1
                else
                  break
                end
              end
            end
            local item_start = abs_col(p, vv.li, vv.c1 + lm2.marker_col)
            local item_finish = p.lines[last_item_v.li].finish
            -- trim trailing blank views from item
            while #item_views > 1 and vblank(p, item_views[#item_views]) do
              local bv = table.remove(item_views)
              item_finish = p.lines[item_views[#item_views].li].finish
            end
            local last_view = item_views[#item_views]
            local item_last_li = last_view.li
            local item = mk(p, "item", list, item_start, p.lines[item_last_li].finish, vv.li, item_last_li,
              { bullet = (lm2.ordered and (lm2.bullet .. " ") or (lm2.bullet .. " ")),
                ordered = lm2.ordered == true, counter = lm2.num, checkbox = item_checkbox,
                content_start = view_abs_start(p, item_views[1]), content_end = p.lines[item_last_li].start + #p.lines[item_last_li].text })
            items[#items + 1] = item
            parse_blocks(p, item_views, item, opts)
            j = k
            last_li = last_item_v.li
            -- early exit if next isn't sibling handled at loop top
          end
          list.finish = p.lines[last_li].finish
          list.end_line = last_li
          local is_loose = false
          for ii, it in ipairs(items) do
            local kids = it.children or {}
            for ci = 1, #kids - 1 do
              if kids[ci + 1].line > kids[ci].end_line then is_loose = true break end
            end
            if is_loose then break end
            if ii < #items and items[ii + 1].line > it.end_line then is_loose = true break end
          end
          list.tight = not is_loose
          node = list
          i = j
        end
      end
      if not node then
        -- indented code
        if ind >= 4 then
          local j = i
          local parts = {}
          local last_li = v.li
          local last_content_li = v.li
          while j <= #views do
            local vv = views[j]
            local ii, tt = vindent(p, vv)
            if vblank(p, vv) then
              parts[#parts + 1] = tt:sub(math.min(ii, 4) + 1)
              j = j + 1
            elseif ii >= 4 then
              parts[#parts + 1] = tt:sub(5)
              last_content_li = vv.li
              last_li = vv.li
              j = j + 1
            else
              break
            end
          end
          while #parts > 0 and parts[#parts]:match("^ *$") do parts[#parts] = nil end
          local value = #parts > 0 and (table.concat(parts, "\n") .. "\n") or ""
          node = mk(p, "code_block", parent, abs_col(p, v.li, v.c1), p.lines[last_content_li].finish,
            v.li, last_content_li, { fenced = false, language = "", arguments = "", switches = {},
              value = value, content_start = view_abs_start(p, v),
              content_end = p.lines[last_content_li].start + #p.lines[last_content_li].text })
          i = j
        end
      end
      if not node then
        -- footnote definition
        local fv = v
        local f_ind, f_t = vindent(p, fv)
        local f_rest = f_t:sub(f_ind + 1)
        local flabel, fafter = f_rest:match("^%[%^([^%]]+)%]:[ \t]*(.*)$")
        if flabel and f_ind <= 3 then
          local def_views = {}
          local first_col = f_ind + (#f_rest - #fafter)
          def_views[1] = { li = fv.li, c1 = fv.c1 + first_col, c2 = fv.c2 }
          local j = i + 1
          local last_li = fv.li
          while j <= #views do
            local vv = views[j]
            local ii, tt = vindent(p, vv)
            if vblank(p, vv) then
              def_views[#def_views + 1] = { li = vv.li, c1 = vv.c1 + math.min(4, #tt), c2 = vv.c2 }
              j = j + 1
            elseif ii >= 4 then
              def_views[#def_views + 1] = { li = vv.li, c1 = vv.c1 + 4, c2 = vv.c2 }
              last_li = vv.li
              j = j + 1
            else
              break
            end
          end
          local fn = mk(p, "footnote_definition", parent, abs_col(p, v.li, f_ind), p.lines[last_li].finish,
            v.li, last_li, { label = flabel, children = {} })
          p.footnotes[norm_label(flabel)] = fn
          parse_blocks(p, def_views, fn, opts)
          node = fn
          i = j
        end
      end
      if not node then
        -- link reference definition (possibly spanning lines)
        local lnode, llast = parse_link_def(p, views, i, parent)
        if lnode then
          node = lnode
          i = llast + 1
        end
      end
      if not node and i + 1 <= #views then
        local tbl, last = parse_table(p, views, i, parent)
        if tbl then
          node = tbl
          i = last + 1
        end
      end
      if not node then
        -- paragraph
        node, nxt = parse_paragraph(p, views, i, parent)
        i = (nxt or i) + 1
      end
      if node and node.kind ~= "list" and node.kind ~= "quote" and node.kind ~= "footnote_definition" then
        -- ranges already set by construction; nothing to do
      end
    end
  end
  return out
end

-- Section scanner ----------------------------------------------------------
-- The line scanner is resumable: `scan_line` updates its context state and
-- writes section builders.  A section stores the context state at its start;
-- states are comparable with state_equal.  All split points are clean
-- top-level contexts (no open fence, HTML block, quote or list).

local function raw_indent(t)
  local i = 0
  while i < #t and t:sub(i + 1, i + 1) == " " and i < 4 do i = i + 1 end
  return i
end

local function raw_atx(t)
  local ind = raw_indent(t)
  if ind > 3 then return nil end
  local r = t:sub(ind + 1)
  local hs = r:match("^#+")
  if not hs or #hs > 6 then return nil end
  local after = r:sub(#hs + 1)
  if after == "" or after:match("^[ \t]") then return #hs end
  return nil
end

local function raw_setext(t)
  local ind = raw_indent(t)
  if ind > 3 then return nil end
  local r = t:sub(ind + 1)
  if r:match("^=+[ \t]*$") then return 1 end
  if r:match("^%-+[ \t]*$") then return 2 end
  return nil
end

local function raw_thematic(t)
  local ind = raw_indent(t)
  if ind > 3 then return false end
  local r = t:sub(ind + 1):gsub("[ \t]+$", "")
  if #r < 3 then return false end
  local c = r:sub(1, 1)
  if c ~= "*" and c ~= "-" and c ~= "_" then return false end
  local count = 0
  for i = 1, #r do
    local x = r:sub(i, i)
    if x == " " or x == "\t" then
    elseif x == c then count = count + 1
    else return false end
  end
  return count >= 3
end

local function raw_fence_open(t)
  local ind = raw_indent(t)
  if ind > 3 then return nil end
  local r = t:sub(ind + 1)
  local ch = r:sub(1, 1)
  if ch ~= "`" and ch ~= "~" then return nil end
  local run = r:match(ch == "`" and "^`+" or "^~+")
  if #run < 3 then return nil end
  local info = r:sub(#run + 1)
  if ch == "`" and info:find("`", 1, true) then return nil end
  return { ch = ch, len = #run, indent = ind, info = info:match("^%s*(.-)%s*$") }
end

local function raw_fence_close(t, f)
  local ind = raw_indent(t)
  if ind > 3 then return false end
  local r = t:sub(ind + 1)
  local run = r:match(f.ch == "`" and "^`+" or "^~+")
  if not run or #run < f.len then return false end
  return r:sub(#run + 1):match("^[ \t]*$") ~= nil
end

local function raw_html_start(t)
  return match_html_start(t)
end

local function raw_html_end(kind, t)
  if kind == 6 or kind == 7 then return false end
  return html_block_end(kind, t)
end

local function raw_list_marker(t)
  local ind = raw_indent(t)
  if ind > 3 then return nil end
  local r = t:sub(ind + 1)
  local bullet, after = r:match("^([%-%+%*])( +.*)$")
  if not bullet and r:match("^[%-%+%*] *$") then bullet, after = r:sub(1, 1), "" end
  local ordered, num
  if not bullet then
    local delim
    num, delim, after = r:match("^(%d+)([%.)])( +.*)$")
    if not num then
      num, delim = r:match("^(%d+)([%.)]) *$")
      if num then after = "" end
    end
    if num and #num <= 9 then ordered = true else num = nil end
  end
  if not bullet and not ordered then return nil end
  local marker_len = ordered and (#num + 1) or 1
  local spaces = 0
  if after then
    spaces = #after:match("^ *")
    if after:match("^ *$") then spaces = 1 end
  end
  local spaces_used = spaces >= 5 and 1 or spaces
  return ind + marker_len + spaces_used, ordered, ordered and tonumber(num) or nil, after:match("^ *$") ~= nil
end

local function raw_refdef(t)
  local ind = raw_indent(t)
  if ind > 3 then return false end
  local r = t:sub(ind + 1)
  return r:match("^%[") ~= nil and r:match("%]:") ~= nil
end

local function raw_interrupts_para(t)
  if t:match("^ *$") then return true end
  if raw_atx(t) then return true end
  if raw_fence_open(t) then return true end
  if raw_thematic(t) then return true end
  local ht = raw_html_start(t)
  if ht and ht ~= 7 then return true end
  local ind = raw_indent(t)
  if ind > 3 then return false end
  local r = t:sub(ind + 1)
  if r:sub(1, 1) == ">" then return true end
  local lm, ordered, num, empty = raw_list_marker(t)
  if lm and not empty and (not ordered or num == 1) then return true end
  return false
end

local function new_state()
  return { fence_char = false, fence_len = 0, fence_indent = 0,
    html = nil, quote = false, list_indent = nil, front = false }
end

local function copy_state(st)
  return { fence_char = st.fence_char, fence_len = st.fence_len,
    fence_indent = st.fence_indent, html = st.html, quote = st.quote,
    list_indent = st.list_indent, front = st.front }
end

local function state_equal(a, b)
  return a.fence_char == b.fence_char and a.fence_len == b.fence_len
    and a.fence_indent == b.fence_indent and a.html == b.html
    and a.quote == b.quote and a.list_indent == b.list_indent
    and a.front == b.front
end

local function state_clean(st)
  return not st.fence_char and not st.html and not st.quote and not st.list_indent and not st.front
end

local CLEAN_STATE = { fence_char = false, fence_len = 0, fence_indent = 0,
  html = nil, quote = false, list_indent = nil, front = false }

local function snapshot_state(st)
  if state_clean(st) then return CLEAN_STATE end
  return copy_state(st)
end

local function new_builder(start_pos, start_line, state)
  return { lines = {}, length = 0, start_pos = start_pos, start_line = start_line,
    state = state, heading_kind = nil, heading_lines = 0,
    heading_bytes = 0, heading_line = nil }
end

local function start_builder(scanner, start_pos, start_line, state)
  local b = scanner.builder
  if b then
    b.lines = {}
    b.length = 0
    b.start_pos = start_pos
    b.start_line = start_line
    b.state = state
    b.heading_kind = nil
    b.heading_lines = 0
    b.heading_bytes = 0
    b.heading_line = nil
  else
    b = new_builder(start_pos, start_line, state)
    scanner.builder = b
  end
  return b
end

local function builder_add(b, raw, text, start_pos, finish_pos, line_index)
  b.lines[#b.lines + 1] = raw
  b.length = b.length + #raw
end

local function builder_section(b)
  local sec = {
    text = table.concat(b.lines), length = b.length, lines = #b.lines,
    state = b.state,
    has_heading = b.heading_kind ~= nil, heading_kind = b.heading_kind,
    heading_lines = b.heading_lines, heading_line = b.heading_line,
    heading_bytes = b.heading_bytes, body_start = 0, body_line = 0,
    blocks = nil, ready = false, stale = false, parsing = false,
  }
  if b.heading_kind then
    sec.heading_bytes = b.heading_bytes
    sec.body_start = b.heading_bytes
    sec.body_line = b.heading_lines
  end
  return sec
end

local scan_line

local function replay_front_matter(scanner)
  local b = scanner.builder
  local replay = scanner.front_lines
  for k = #b.lines, scanner.front_base + 1, -1 do b.lines[k] = nil end
  b.length = scanner.front_len
  scanner.state.front = false
  scanner.front_lines = nil
  scanner.front_yaml = false
  scanner.front_base = nil
  scanner.front_len = nil
  scanner.in_para = false
  if replay then
    for k = 1, #replay do
      local e = replay[k]
      scan_line(scanner, e.raw, e.text, e.start_pos, e.finish_pos, e.line_index)
      if scanner.stopped then break end
    end
  end
end

local function finalize_builder(scanner, force)
  if scanner.state.front and scanner.front_lines then
    replay_front_matter(scanner)
    if scanner.stopped then return end
  end
  local b = scanner.builder
  if b and (#b.lines > 0 or force) then
    scanner.sections[#scanner.sections + 1] = builder_section(b)
  end
end

local function scanner_new(start_pos, start_line, state, on_boundary, base_line)
  return {
    state = copy_state(state), builder = new_builder(start_pos, start_line, snapshot_state(state)),
    sections = {}, line_index = base_line or start_line,
    on_boundary = on_boundary, stopped = false,
    in_para = false, para_index = nil, para_pos = nil, para_line = nil,
    para_state = nil, para_first_text = nil,
  }
end

local function scanner_boundary(scanner, pos, kind, state, line_index)
  if scanner.on_boundary and scanner.on_boundary(pos, kind, state, line_index) then
    scanner.stopped = true
    return true
  end
  return false
end

scan_line = function(scanner, raw, text, start_pos, finish_pos, line_index)
  if scanner.stopped then return end
  local st = scanner.state
  local b = scanner.builder
  local function add()
    builder_add(b, raw, text, start_pos, finish_pos, line_index)
  end
  local exp = text:find("\t", 1, true) and (expand_line(text)) or text
  local fb0 = string.byte(exp, 1)
  local blank = not fb0 or (fb0 == 32 and exp:match("^ *$") ~= nil)

  -- Front matter only at the very first line of the document.
  if st.front then
    if scanner.front_lines then
      scanner.front_lines[#scanner.front_lines + 1] = {
        raw = raw, text = text, start_pos = start_pos, finish_pos = finish_pos, line_index = line_index,
      }
    end
    local trimmed = text:match("^%s*(.-)%s*$")
    if trimmed == "---" or trimmed == "..." then
      if scanner.front_yaml or not scanner.front_lines then
        st.front = false
        scanner.front_lines = nil
        scanner.front_yaml = false
        scanner.front_base = nil
        scanner.front_len = nil
        scanner.in_para = false
        add()
        scanner.line_index = line_index + 1
      else
        replay_front_matter(scanner)
      end
      return
    end
    if trimmed:match("^[%w_%-]+%s*:") then scanner.front_yaml = true end
    scanner.in_para = false
    add()
    scanner.line_index = line_index + 1
    return
  elseif line_index == 0 and text == "---" then
    st.front = true
    scanner.in_para = false
    add()
    scanner.front_base = #b.lines
    scanner.front_len = b.length
    scanner.front_lines = {}
    scanner.front_yaml = false
    scanner.line_index = line_index + 1
    return
  end

  if st.fence_char then
    if raw_fence_close(exp, { ch = st.fence_char, len = st.fence_len, indent = st.fence_indent }) then
      st.fence_char = false
    end
    scanner.in_para = false
    add()
    scanner.line_index = line_index + 1
    return
  end

  if st.html then
    if st.html == 6 or st.html == 7 then
      if blank then st.html = nil end
    elseif raw_html_end(st.html, exp) then
      st.html = nil
    end
    scanner.in_para = false
    add()
    scanner.line_index = line_index + 1
    return
  end

  -- Fast path for ordinary paragraph lines in a clean top-level context.
  if not st.quote and not st.list_indent and not blank then
    local fb = string.byte(exp, 1)
    if fb == 35 then
      if raw_atx(exp) then
        finalize_builder(scanner)
        local bst = snapshot_state(st)
        if scanner_boundary(scanner, start_pos, "atx", bst, line_index) then return end
        local nb = start_builder(scanner, start_pos, line_index, bst)
        nb.heading_kind = "atx"
        nb.heading_lines = 1
        nb.heading_line = text
        nb.heading_bytes = finish_pos - start_pos
        builder_add(nb, raw, text, start_pos, finish_pos, line_index)
        scanner.builder = nb
        scanner.in_para = false
        scanner.line_index = line_index + 1
        return
      else
        if not scanner.in_para then
          scanner.in_para = true
          scanner.para_index = #b.lines + 1
          scanner.para_pos = start_pos
          scanner.para_line = line_index
          scanner.para_state = snapshot_state(st)
          scanner.para_first_text = text
        end
        add()
        scanner.line_index = line_index + 1
        return
      end
    end
    if fb and fb ~= 32 and fb ~= 9 and fb ~= 35 and fb ~= 60 and fb ~= 62
        and fb ~= 96 and fb ~= 126 and fb ~= 45 and fb ~= 43 and fb ~= 42
        and fb ~= 95 and fb ~= 91 and fb ~= 61 and not (fb >= 48 and fb <= 57) then
      if not scanner.in_para then
        scanner.in_para = true
        scanner.para_index = #b.lines + 1
        scanner.para_pos = start_pos
        scanner.para_line = line_index
        scanner.para_state = snapshot_state(st)
        scanner.para_first_text = text
      end
      add()
      scanner.line_index = line_index + 1
      return
    end
  end

  local ind = raw_indent(exp)
  local r = exp:sub(ind + 1)

  if st.quote then
    if blank then
      st.quote = false
      scanner.in_para = false
      add()
      scanner.line_index = line_index + 1
      return
    elseif ind <= 3 and r:sub(1, 1) == ">" then
      scanner.in_para = false
      add()
      scanner.line_index = line_index + 1
      return
    elseif not raw_interrupts_para(exp) then
      scanner.in_para = false
      add()
      scanner.line_index = line_index + 1
      return
    else
      st.quote = false
    end
  end

  if st.list_indent then
    if blank then
      scanner.in_para = false
      add()
      scanner.line_index = line_index + 1
      return
    end
    local li = #exp:match("^ *")
    local lm_next = not raw_thematic(exp) and raw_list_marker(exp)
    if li >= st.list_indent or lm_next then
      if lm_next and li < st.list_indent then st.list_indent = lm_next end
      scanner.in_para = false
      add()
      scanner.line_index = line_index + 1
      return
    else
      st.list_indent = nil
    end
  end

  local f = raw_fence_open(exp)
  if f and not blank then
    st.fence_char, st.fence_len, st.fence_indent = f.ch, f.len, f.indent
    scanner.in_para = false
    add()
    scanner.line_index = line_index + 1
    return
  end

  if blank then
    scanner.in_para = false
    add()
    scanner.line_index = line_index + 1
    return
  end

  -- Setext underline for the open top-level paragraph.
  if scanner.in_para and raw_setext(exp) and not raw_atx(exp) then
    local para_b = scanner.builder
    local pidx = scanner.para_index or 1
    local moved = {}
    for k = pidx, #para_b.lines do moved[#moved + 1] = para_b.lines[k] end
    local moved_len = 0
    for k = 1, #moved do moved_len = moved_len + #moved[k] end
    for k = #para_b.lines, pidx, -1 do para_b.lines[k] = nil end
    para_b.length = para_b.length - moved_len
    if #para_b.lines > 0 then finalize_builder(scanner) end
    local pst = snapshot_state(scanner.para_state)
    if scanner_boundary(scanner, scanner.para_pos, "setext", pst, scanner.para_line) then
      return
    end
    local nb = start_builder(scanner, scanner.para_pos, scanner.para_line, pst)
    for k = 1, #moved do nb.lines[#nb.lines + 1] = moved[k] end
    nb.length = moved_len
    nb.heading_kind = "setext"
    nb.heading_lines = #moved + 1
    nb.heading_line = scanner.para_first_text
    nb.heading_bytes = finish_pos - scanner.para_pos
    scanner.builder = nb
    b = nb
    builder_add(b, raw, text, start_pos, finish_pos, line_index)
    scanner.in_para = false
    scanner.line_index = line_index + 1
    return
  end

  -- ATX heading boundary.
  if raw_atx(exp) then
    finalize_builder(scanner)
    local bst = snapshot_state(st)
    if scanner_boundary(scanner, start_pos, "atx", bst, line_index) then return end
    local nb = start_builder(scanner, start_pos, line_index, bst)
    nb.heading_kind = "atx"
    nb.heading_lines = 1
    nb.heading_line = text
    nb.heading_bytes = finish_pos - start_pos
    builder_add(nb, raw, text, start_pos, finish_pos, line_index)
    scanner.builder = nb
    scanner.in_para = false
    scanner.line_index = line_index + 1
    return
  end

  -- Blockquote line.
  if ind <= 3 and r:sub(1, 1) == ">" then
    st.quote = true
    scanner.in_para = false
    add()
    scanner.line_index = line_index + 1
    return
  end

  -- HTML block start (type 7 cannot interrupt a paragraph).
  local ht = raw_html_start(exp)
  if ht and not (scanner.in_para and ht == 7) then
    if not (ht <= 5 and raw_html_end(ht, exp)) then st.html = ht end
    scanner.in_para = false
    add()
    scanner.line_index = line_index + 1
    return
  end

  local lm, lm_ordered, lm_num, lm_empty = raw_list_marker(exp)
  if lm and not raw_thematic(exp) and not (scanner.in_para and (lm_empty or (lm_ordered and lm_num ~= 1))) then
    st.list_indent = lm
    scanner.in_para = false
    add()
    scanner.line_index = line_index + 1
    return
  end

  if raw_thematic(exp) then
    scanner.in_para = false
    add()
    scanner.line_index = line_index + 1
    return
  end

  if not scanner.in_para and raw_refdef(exp) then
    add()
    scanner.line_index = line_index + 1
    return
  end

  if not scanner.in_para and #exp:match("^ *") >= 4 then
    add()
    scanner.line_index = line_index + 1
    return
  end

  if not scanner.in_para then
    scanner.in_para = true
    scanner.para_index = #b.lines + 1
    scanner.para_pos = start_pos
    scanner.para_line = line_index
    scanner.para_state = snapshot_state(st)
    scanner.para_first_text = text
  end
  add()
  scanner.line_index = line_index + 1
end

local function split_sections(text, tick)
  local sc = scanner_new(0, 0, new_state(), nil, 0)
  local n = #text
  local pos = 1
  local li = 0
  while pos <= n do
    if tick and li % 16 == 0 and li > 0 then tick() end
    local nl = text:find("\n", pos, true)
    local raw
    local finish_pos
    if nl then
      raw = text:sub(pos, nl)
      finish_pos = nl
      pos = nl + 1
    else
      raw = text:sub(pos)
      finish_pos = n
      pos = n + 1
    end
    local textl
    if raw:sub(-2) == "\r\n" then textl = raw:sub(1, -3)
    elseif raw:sub(-1) == "\n" then textl = raw:sub(1, -2)
    elseif raw:sub(-1) == "\r" then textl = raw:sub(1, -2)
    else textl = raw end
    scan_line(sc, raw, textl, finish_pos - #raw, finish_pos, li)
    li = li + 1
  end
  finalize_builder(sc, true)
  if tick then tick() end
  return sc.sections
end

local MarkdownTree = {}

local function fenwick_build(sections, key)
  local n = #sections
  local f = {}
  for i = 1, n do f[i] = sections[i][key] end
  for i = 1, n do
    local j = i + (i & -i)
    if j <= n then f[j] = f[j] + f[i] end
  end
  return f
end

local function fenwick_add(f, n, i, delta)
  while i <= n do
    f[i] = f[i] + delta
    i = i + (i & -i)
  end
end

local function fenwick_sum(f, i)
  local s = 0
  while i > 0 do
    s = s + f[i]
    i = i - (i & -i)
  end
  return s
end

local function fenwick_index(f, n, pos)
  local idx, sum = 0, 0
  local bit = 1
  while bit * 2 <= n do bit = bit * 2 end
  while bit > 0 do
    local nxt = idx + bit
    if nxt <= n and sum + f[nxt] <= pos then
      idx = nxt
      sum = sum + f[nxt]
    end
    bit = math.floor(bit / 2)
  end
  if idx >= n then return n end
  return idx + 1
end

local function build_markdown_tree(text)
  local sections = split_sections(text)
  local tree = {
    format = "markdown", text = text, sections = sections,
    _ords = setmetatable({}, { __mode = "k" }),
    _byte_starts = { [1] = 0 }, _line_starts = { [1] = 0 },
    _prefix_n = #sections > 0 and 1 or 0,
    _total_bytes = #text, _link_defs = nil, _link_defs_dirty = false,
    _link_version = 0,
  }
  for i = 1, #sections do tree._ords[sections[i]] = i end
  tree._fenwick_b = fenwick_build(sections, "length")
  tree._fenwick_l = fenwick_build(sections, "lines")
  tree._prefix_n = #sections
  return tree
end

function MarkdownTree:ensure_prefix(i) end

function MarkdownTree:start_of(section_or_heading)
  local sec = section_or_heading
  if sec.kind == "heading" then sec = sec._section end
  local i = self._ords[sec]
  if not i then error("doc: section not in this document", 2) end
  return fenwick_sum(self._fenwick_b, i - 1)
end

function MarkdownTree:line_start_of(section_or_heading)
  local sec = section_or_heading
  if sec.kind == "heading" then sec = sec._section end
  local i = self._ords[sec]
  if not i then error("doc: section not in this document", 2) end
  return fenwick_sum(self._fenwick_l, i - 1)
end

function MarkdownTree:section_at(pos)
  local n = #self.sections
  if n == 0 then return nil end
  if pos <= 0 then return self.sections[1] end
  return self.sections[fenwick_index(self._fenwick_b, n, pos)]
end

function MarkdownTree:section_at_line(line)
  local n = #self.sections
  if n == 0 then return nil end
  if line <= 0 then return self.sections[1] end
  return self.sections[fenwick_index(self._fenwick_l, n, line)]
end

function MarkdownTree:parse_section_body(section, tick)
  local p = build_parser(section.text, tick)
  p.tick = tick
  local views = {}
  for i = 1, p.n do
    if tick and i % 64 == 0 then tick() end
    views[i] = line_view(p, i)
  end
  parse_blocks(p, views, nil, { no_front = self.sections[1] ~= section })
  local heading
  if section.has_heading then
    for i = 1, #p.blocks do
      local b = p.blocks[i]
      if b.kind == "heading" and b.parent == nil and b.line == 0 then
        heading = b
        table.remove(p.blocks, i)
        break
      end
    end
    section.heading = heading
    if heading then heading._section = section end
  else
    section.heading = nil
  end
  for i = 1, #p.blocks do p.blocks[i]._section = section end
  section._link_defs = p.link_defs
  section._footnotes = p.footnotes
  section.ready = true
  section.stale = false
  section._needs_parse = false
  return p.blocks
end

local function maps_equal(a, b)
  for k, v in pairs(a) do
    local w = b[k]
    if not w or w.dest ~= v.dest or w.title ~= v.title then return false end
  end
  for k in pairs(b) do if not a[k] then return false end end
  return true
end

function MarkdownTree:link_defs()
  if self._link_defs and not self._link_defs_dirty then return self._link_defs end
  local map = {}
  for _, sec in ipairs(self.sections) do
    if not sec._link_defs then self:blocks_sync(sec) end
    for k, v in pairs(sec._link_defs or {}) do
      if not map[k] then map[k] = v end
    end
  end
  local old = self._link_defs
  if not old or not maps_equal(old, map) then
    self._link_version = (self._link_version or 0) + 1
  end
  self._link_defs = map
  self._link_defs_dirty = false
  return map
end

-- Incremental re-scan job ---------------------------------------------------

local CHUNK = 8192

local function job_new(tree, read, k1, scan_start, delta, new_total, min_boundary, shift_from)
  local old = tree.sections
  local base_state = old[k1] and old[k1].state or new_state()
  local base_line = scan_start == 0 and 0 or 1
  local job = {
    tree = tree, read = read, old = old, n = #old, k1 = k1,
    scan_start = scan_start, delta = delta, new_total = new_total,
    min_boundary = min_boundary, shift_from = shift_from,
    g = k1, old_pos = scan_start, resync_g = nil, resync_pos = nil,
    pos = scan_start, carry = "", line_pos = scan_start, line_index = base_line,
    done = false, cancelled = false,
  }
  local function shifted(old_pos)
    if old_pos >= job.shift_from then return old_pos + job.delta end
    return old_pos
  end
  local function on_boundary(pos, kind, state, line_index)
    if pos < job.min_boundary then return false end
    while job.g <= job.n do
      local ss = shifted(job.old_pos)
      if ss < pos then
        job.old_pos = job.old_pos + job.old[job.g].length
        job.g = job.g + 1
      elseif ss == pos then
        local os = job.old[job.g]
        if kind == os.heading_kind and state_equal(state, os.state) then
          job.resync_g = job.g
          job.resync_pos = pos
          job.boundary_line_new = line_index
          job.done = true
          return true
        end
        return false
      else
        return false
      end
    end
    return false
  end
  job.scanner = scanner_new(scan_start, base_line, base_state, on_boundary, base_line)
  job.old_pos = scan_start
  job.g = k1
  job.shifted = shifted
  return job
end

function job_fill(job)
  if #job.carry > 0 and job.carry:find("\n", 1, true) then return true end
  while job.pos < job.new_total do
    local want = math.min(CHUNK, job.new_total - job.pos)
    local chunk = job.read(job.pos, want)
    if not chunk or #chunk == 0 then break end
    if job.carry == "" then job.carry = chunk else job.carry = job.carry .. chunk end
    job.pos = job.pos + #chunk
    if job.carry:find("\n", 1, true) then return true end
    if #chunk < want then break end
  end
  return job.carry ~= "" or job.line_pos < job.new_total
end

function job_next_line(job)
  if job.done then return false end
  if not job_fill(job) then
    if job.scanner.builder and (#job.scanner.builder.lines > 0 or (job.k1 == 1 and job.scan_start == 0)) then
      finalize_builder(job.scanner, job.k1 == 1 and job.scan_start == 0 and #job.scanner.sections == 0)
    end
    job.done = true
    return false
  end
  local nl = job.carry:find("\n", 1, true)
  local raw
  if nl then
    raw = job.carry:sub(1, nl)
    job.carry = job.carry:sub(nl + 1)
  else
    raw = job.carry
    job.carry = ""
  end
  local text
  if raw:sub(-2) == "\r\n" then text = raw:sub(1, -3)
  elseif raw:sub(-1) == "\n" then text = raw:sub(1, -2)
  elseif raw:sub(-1) == "\r" then text = raw:sub(1, -2)
  else text = raw end
  local start_pos = job.line_pos
  local finish_pos = start_pos + #raw
  job.line_pos = finish_pos
  scan_line(job.scanner, raw, text, start_pos, finish_pos, job.line_index)
  job.line_index = job.line_index + 1
  if job.scanner.stopped then job.done = true end
  return true
end

function job_step(job, budget_ms)
  if job.done then return true end
  local deadline = budget_ms and (os.clock() + budget_ms / 1000) or nil
  local count = 0
  while not job.done do
    if not job_next_line(job) then break end
    count = count + 1
    if deadline and count % 8 == 0 and os.clock() >= deadline then break end
  end
  return job.done
end

function MarkdownTree:_apply_scan_job(job)
  local tree = self
  local old = job.old
  local scanned = job.scanner.sections
  local suffix = job.resync_g or (job.n + 1)
  local cancel = require("doc").cancel_section_job
  local count_old = suffix - job.k1
  local count_new = #scanned
  local old_lines, new_lines = 0, 0
  for i = job.k1, suffix - 1 do old_lines = old_lines + (old[i] and old[i].lines or 0) end
  for j = 1, count_new do new_lines = new_lines + scanned[j].lines end
  if count_old == count_new then
    local n = #tree.sections
    for i = job.k1, suffix - 1 do
      if old[i] and cancel then cancel(old[i]) end
      tree._ords[old[i]] = nil
    end
    for j = 1, count_new do
      local idx = job.k1 + j - 1
      local sec = scanned[j]
      local dlen = sec.length - (old[idx] and old[idx].length or 0)
      local dlines = sec.lines - (old[idx] and old[idx].lines or 0)
      tree.sections[idx] = sec
      tree._ords[sec] = idx
      if dlen ~= 0 then fenwick_add(tree._fenwick_b, n, idx, dlen) end
      if dlines ~= 0 then fenwick_add(tree._fenwick_l, n, idx, dlines) end
    end
  else
    local newarr = {}
    for i = 1, job.k1 - 1 do newarr[#newarr + 1] = old[i] end
    for j = 1, count_new do newarr[#newarr + 1] = scanned[j] end
    for i = suffix, job.n do newarr[#newarr + 1] = old[i] end
    for i = job.k1, suffix - 1 do
      if old[i] and cancel then cancel(old[i]) end
    end
    tree.sections = newarr
    tree._ords = setmetatable({}, { __mode = "k" })
    for i = 1, #newarr do tree._ords[newarr[i]] = i end
    tree._fenwick_b = fenwick_build(newarr, "length")
    tree._fenwick_l = fenwick_build(newarr, "lines")
  end
  tree._prefix_n = #tree.sections
  tree._total_bytes = job.new_total
  tree.total_len = job.new_total
  tree._link_defs_dirty = true
  tree._scan_job = nil
  tree.pending_resplit = false
end

function MarkdownTree:_schedule_scan_job(job)
  local timer = require "timer"
  local self = self
  local function step()
    if self._scan_job ~= job or job.cancelled then return end
    local ok = job_step(job, self._scan_budget_ms or 0.5)
    if job.done then
      self:_apply_scan_job(job)
    else
      job.handle = timer.after(0, step)
    end
  end
  job.handle = timer.after(0, step)
  self._scan_job = job
  self.pending_resplit = true
end

function MarkdownTree:finish_pending()
  local job = self._scan_job
  if not job then return end
  if job.handle then require("timer").cancel(job.handle); job.handle = nil end
  job_step(job, nil)
  self:_apply_scan_job(job)
end

function MarkdownTree:apply_edit(start, new_finish, old_len, read)
  local new_len = new_finish - start
  local delta2 = new_len - old_len
  local pending = self._scan_job
  local tree_total = self._total_bytes
  local delta, new_total, k1, scan_start, min_boundary, shift_from
  local cur_total
  if pending then
    if pending.handle then require("timer").cancel(pending.handle) end
    pending.cancelled = true
    self._scan_job = nil
    self.pending_resplit = false
    cur_total = pending.new_total + delta2
    delta = cur_total - tree_total
    new_total = cur_total
    k1 = 1
    scan_start = 0
    -- A second edit while the first scan is pending restarts from the start
    -- and scans through the end; no old suffix is reused, so no result can
    -- come from stale text.
    min_boundary = new_total + 1
    shift_from = 0
  else
    cur_total = tree_total + delta2
    delta = delta2
    new_total = cur_total
    local sec = self:section_at(start)
    local sidx = sec and self._ords[sec] or 1
    k1 = sidx
    if sidx > 1 then
      local sstart = self:start_of(sec)
      -- Editing the heading line (or a section without a heading) may move
      -- or remove its boundary, so start one section earlier.  An edit in
      -- the body starts at this section's own clean stored state.
      if (not sec.has_heading) or start <= sstart + sec.heading_bytes then
        k1 = sidx - 1
      end
    end
    while k1 > 1 and not state_clean(self.sections[k1].state or new_state()) do k1 = k1 - 1 end
    scan_start = self:start_of(self.sections[k1])
    min_boundary = start + new_len
    shift_from = start
  end
  local job = job_new(self, read, k1, scan_start, delta, new_total, min_boundary, shift_from)
  local budget = self._scan_budget_ms
  local ok = job_step(job, budget or 0.5)
  if ok then
    self:_apply_scan_job(job)
  else
    self:_schedule_scan_job(job)
  end
  return self
end

function M.parse(text)
  local tree = build_markdown_tree(text)
  local OrgTree = require("doc").OrgTree
  MarkdownTree.__index = MarkdownTree
  setmetatable(MarkdownTree, { __index = OrgTree })
  setmetatable(tree, MarkdownTree)
  return tree
end
M.MarkdownTree = MarkdownTree
M.section_tree = true

-- Inline parsing ----------------------------------------------------------

local ENTITIES = {
["AElig"]="\195\134",["AMP"]="&",["Aacute"]="\195\129",["Abreve"]="\196\130",["Acirc"]="\195\130",["Acy"]="\208\144",["Afr"]="\240\157\148\132",["Agrave"]="\195\128",["Alpha"]="\206\145",["Amacr"]="\196\128",
["And"]="\226\169\147",["Aogon"]="\196\132",["Aopf"]="\240\157\148\184",["ApplyFunction"]="\226\129\161",["Aring"]="\195\133",["Ascr"]="\240\157\146\156",["Assign"]="\226\137\148",["Atilde"]="\195\131",["Auml"]="\195\132",["Backslash"]="\226\136\150",
["Barv"]="\226\171\167",["Barwed"]="\226\140\134",["Bcy"]="\208\145",["Because"]="\226\136\181",["Bernoullis"]="\226\132\172",["Beta"]="\206\146",["Bfr"]="\240\157\148\133",["Bopf"]="\240\157\148\185",["Breve"]="\203\152",["Bscr"]="\226\132\172",
["Bumpeq"]="\226\137\142",["CHcy"]="\208\167",["COPY"]="\194\169",["Cacute"]="\196\134",["Cap"]="\226\139\146",["CapitalDifferentialD"]="\226\133\133",["Cayleys"]="\226\132\173",["Ccaron"]="\196\140",["Ccedil"]="\195\135",["Ccirc"]="\196\136",
["Cconint"]="\226\136\176",["Cdot"]="\196\138",["Cedilla"]="\194\184",["CenterDot"]="\194\183",["Cfr"]="\226\132\173",["Chi"]="\206\167",["CircleDot"]="\226\138\153",["CircleMinus"]="\226\138\150",["CirclePlus"]="\226\138\149",["CircleTimes"]="\226\138\151",
["ClockwiseContourIntegral"]="\226\136\178",["CloseCurlyDoubleQuote"]="\226\128\157",["CloseCurlyQuote"]="\226\128\153",["Colon"]="\226\136\183",["Colone"]="\226\169\180",["Congruent"]="\226\137\161",["Conint"]="\226\136\175",["ContourIntegral"]="\226\136\174",["Copf"]="\226\132\130",["Coproduct"]="\226\136\144",
["CounterClockwiseContourIntegral"]="\226\136\179",["Cross"]="\226\168\175",["Cscr"]="\240\157\146\158",["Cup"]="\226\139\147",["CupCap"]="\226\137\141",["DD"]="\226\133\133",["DDotrahd"]="\226\164\145",["DJcy"]="\208\130",["DScy"]="\208\133",["DZcy"]="\208\143",
["Dagger"]="\226\128\161",["Darr"]="\226\134\161",["Dashv"]="\226\171\164",["Dcaron"]="\196\142",["Dcy"]="\208\148",["Del"]="\226\136\135",["Delta"]="\206\148",["Dfr"]="\240\157\148\135",["DiacriticalAcute"]="\194\180",["DiacriticalDot"]="\203\153",
["DiacriticalDoubleAcute"]="\203\157",["DiacriticalGrave"]="`",["DiacriticalTilde"]="\203\156",["Diamond"]="\226\139\132",["DifferentialD"]="\226\133\134",["Dopf"]="\240\157\148\187",["Dot"]="\194\168",["DotDot"]="\226\131\156",["DotEqual"]="\226\137\144",["DoubleContourIntegral"]="\226\136\175",
["DoubleDot"]="\194\168",["DoubleDownArrow"]="\226\135\147",["DoubleLeftArrow"]="\226\135\144",["DoubleLeftRightArrow"]="\226\135\148",["DoubleLeftTee"]="\226\171\164",["DoubleLongLeftArrow"]="\226\159\184",["DoubleLongLeftRightArrow"]="\226\159\186",["DoubleLongRightArrow"]="\226\159\185",["DoubleRightArrow"]="\226\135\146",["DoubleRightTee"]="\226\138\168",
["DoubleUpArrow"]="\226\135\145",["DoubleUpDownArrow"]="\226\135\149",["DoubleVerticalBar"]="\226\136\165",["DownArrow"]="\226\134\147",["DownArrowBar"]="\226\164\147",["DownArrowUpArrow"]="\226\135\181",["DownBreve"]="\204\145",["DownLeftRightVector"]="\226\165\144",["DownLeftTeeVector"]="\226\165\158",["DownLeftVector"]="\226\134\189",
["DownLeftVectorBar"]="\226\165\150",["DownRightTeeVector"]="\226\165\159",["DownRightVector"]="\226\135\129",["DownRightVectorBar"]="\226\165\151",["DownTee"]="\226\138\164",["DownTeeArrow"]="\226\134\167",["Downarrow"]="\226\135\147",["Dscr"]="\240\157\146\159",["Dstrok"]="\196\144",["ENG"]="\197\138",
["ETH"]="\195\144",["Eacute"]="\195\137",["Ecaron"]="\196\154",["Ecirc"]="\195\138",["Ecy"]="\208\173",["Edot"]="\196\150",["Efr"]="\240\157\148\136",["Egrave"]="\195\136",["Element"]="\226\136\136",["Emacr"]="\196\146",
["EmptySmallSquare"]="\226\151\187",["EmptyVerySmallSquare"]="\226\150\171",["Eogon"]="\196\152",["Eopf"]="\240\157\148\188",["Epsilon"]="\206\149",["Equal"]="\226\169\181",["EqualTilde"]="\226\137\130",["Equilibrium"]="\226\135\140",["Escr"]="\226\132\176",["Esim"]="\226\169\179",
["Eta"]="\206\151",["Euml"]="\195\139",["Exists"]="\226\136\131",["ExponentialE"]="\226\133\135",["Fcy"]="\208\164",["Ffr"]="\240\157\148\137",["FilledSmallSquare"]="\226\151\188",["FilledVerySmallSquare"]="\226\150\170",["Fopf"]="\240\157\148\189",["ForAll"]="\226\136\128",
["Fouriertrf"]="\226\132\177",["Fscr"]="\226\132\177",["GJcy"]="\208\131",["GT"]=">",["Gamma"]="\206\147",["Gammad"]="\207\156",["Gbreve"]="\196\158",["Gcedil"]="\196\162",["Gcirc"]="\196\156",["Gcy"]="\208\147",
["Gdot"]="\196\160",["Gfr"]="\240\157\148\138",["Gg"]="\226\139\153",["Gopf"]="\240\157\148\190",["GreaterEqual"]="\226\137\165",["GreaterEqualLess"]="\226\139\155",["GreaterFullEqual"]="\226\137\167",["GreaterGreater"]="\226\170\162",["GreaterLess"]="\226\137\183",["GreaterSlantEqual"]="\226\169\190",
["GreaterTilde"]="\226\137\179",["Gscr"]="\240\157\146\162",["Gt"]="\226\137\171",["HARDcy"]="\208\170",["Hacek"]="\203\135",["Hat"]="^",["Hcirc"]="\196\164",["Hfr"]="\226\132\140",["HilbertSpace"]="\226\132\139",["Hopf"]="\226\132\141",
["HorizontalLine"]="\226\148\128",["Hscr"]="\226\132\139",["Hstrok"]="\196\166",["HumpDownHump"]="\226\137\142",["HumpEqual"]="\226\137\143",["IEcy"]="\208\149",["IJlig"]="\196\178",["IOcy"]="\208\129",["Iacute"]="\195\141",["Icirc"]="\195\142",
["Icy"]="\208\152",["Idot"]="\196\176",["Ifr"]="\226\132\145",["Igrave"]="\195\140",["Im"]="\226\132\145",["Imacr"]="\196\170",["ImaginaryI"]="\226\133\136",["Implies"]="\226\135\146",["Int"]="\226\136\172",["Integral"]="\226\136\171",
["Intersection"]="\226\139\130",["InvisibleComma"]="\226\129\163",["InvisibleTimes"]="\226\129\162",["Iogon"]="\196\174",["Iopf"]="\240\157\149\128",["Iota"]="\206\153",["Iscr"]="\226\132\144",["Itilde"]="\196\168",["Iukcy"]="\208\134",["Iuml"]="\195\143",
["Jcirc"]="\196\180",["Jcy"]="\208\153",["Jfr"]="\240\157\148\141",["Jopf"]="\240\157\149\129",["Jscr"]="\240\157\146\165",["Jsercy"]="\208\136",["Jukcy"]="\208\132",["KHcy"]="\208\165",["KJcy"]="\208\140",["Kappa"]="\206\154",
["Kcedil"]="\196\182",["Kcy"]="\208\154",["Kfr"]="\240\157\148\142",["Kopf"]="\240\157\149\130",["Kscr"]="\240\157\146\166",["LJcy"]="\208\137",["LT"]="<",["Lacute"]="\196\185",["Lambda"]="\206\155",["Lang"]="\226\159\170",
["Laplacetrf"]="\226\132\146",["Larr"]="\226\134\158",["Lcaron"]="\196\189",["Lcedil"]="\196\187",["Lcy"]="\208\155",["LeftAngleBracket"]="\226\159\168",["LeftArrow"]="\226\134\144",["LeftArrowBar"]="\226\135\164",["LeftArrowRightArrow"]="\226\135\134",["LeftCeiling"]="\226\140\136",
["LeftDoubleBracket"]="\226\159\166",["LeftDownTeeVector"]="\226\165\161",["LeftDownVector"]="\226\135\131",["LeftDownVectorBar"]="\226\165\153",["LeftFloor"]="\226\140\138",["LeftRightArrow"]="\226\134\148",["LeftRightVector"]="\226\165\142",["LeftTee"]="\226\138\163",["LeftTeeArrow"]="\226\134\164",["LeftTeeVector"]="\226\165\154",
["LeftTriangle"]="\226\138\178",["LeftTriangleBar"]="\226\167\143",["LeftTriangleEqual"]="\226\138\180",["LeftUpDownVector"]="\226\165\145",["LeftUpTeeVector"]="\226\165\160",["LeftUpVector"]="\226\134\191",["LeftUpVectorBar"]="\226\165\152",["LeftVector"]="\226\134\188",["LeftVectorBar"]="\226\165\146",["Leftarrow"]="\226\135\144",
["Leftrightarrow"]="\226\135\148",["LessEqualGreater"]="\226\139\154",["LessFullEqual"]="\226\137\166",["LessGreater"]="\226\137\182",["LessLess"]="\226\170\161",["LessSlantEqual"]="\226\169\189",["LessTilde"]="\226\137\178",["Lfr"]="\240\157\148\143",["Ll"]="\226\139\152",["Lleftarrow"]="\226\135\154",
["Lmidot"]="\196\191",["LongLeftArrow"]="\226\159\181",["LongLeftRightArrow"]="\226\159\183",["LongRightArrow"]="\226\159\182",["Longleftarrow"]="\226\159\184",["Longleftrightarrow"]="\226\159\186",["Longrightarrow"]="\226\159\185",["Lopf"]="\240\157\149\131",["LowerLeftArrow"]="\226\134\153",["LowerRightArrow"]="\226\134\152",
["Lscr"]="\226\132\146",["Lsh"]="\226\134\176",["Lstrok"]="\197\129",["Lt"]="\226\137\170",["Map"]="\226\164\133",["Mcy"]="\208\156",["MediumSpace"]="\226\129\159",["Mellintrf"]="\226\132\179",["Mfr"]="\240\157\148\144",["MinusPlus"]="\226\136\147",
["Mopf"]="\240\157\149\132",["Mscr"]="\226\132\179",["Mu"]="\206\156",["NJcy"]="\208\138",["Nacute"]="\197\131",["Ncaron"]="\197\135",["Ncedil"]="\197\133",["Ncy"]="\208\157",["NegativeMediumSpace"]="\226\128\139",["NegativeThickSpace"]="\226\128\139",
["NegativeThinSpace"]="\226\128\139",["NegativeVeryThinSpace"]="\226\128\139",["NestedGreaterGreater"]="\226\137\171",["NestedLessLess"]="\226\137\170",["NewLine"]="\010",["Nfr"]="\240\157\148\145",["NoBreak"]="\226\129\160",["NonBreakingSpace"]="\194\160",["Nopf"]="\226\132\149",["Not"]="\226\171\172",
["NotCongruent"]="\226\137\162",["NotCupCap"]="\226\137\173",["NotDoubleVerticalBar"]="\226\136\166",["NotElement"]="\226\136\137",["NotEqual"]="\226\137\160",["NotEqualTilde"]="\226\137\130\204\184",["NotExists"]="\226\136\132",["NotGreater"]="\226\137\175",["NotGreaterEqual"]="\226\137\177",["NotGreaterFullEqual"]="\226\137\167\204\184",
["NotGreaterGreater"]="\226\137\171\204\184",["NotGreaterLess"]="\226\137\185",["NotGreaterSlantEqual"]="\226\169\190\204\184",["NotGreaterTilde"]="\226\137\181",["NotHumpDownHump"]="\226\137\142\204\184",["NotHumpEqual"]="\226\137\143\204\184",["NotLeftTriangle"]="\226\139\170",["NotLeftTriangleBar"]="\226\167\143\204\184",["NotLeftTriangleEqual"]="\226\139\172",["NotLess"]="\226\137\174",
["NotLessEqual"]="\226\137\176",["NotLessGreater"]="\226\137\184",["NotLessLess"]="\226\137\170\204\184",["NotLessSlantEqual"]="\226\169\189\204\184",["NotLessTilde"]="\226\137\180",["NotNestedGreaterGreater"]="\226\170\162\204\184",["NotNestedLessLess"]="\226\170\161\204\184",["NotPrecedes"]="\226\138\128",["NotPrecedesEqual"]="\226\170\175\204\184",["NotPrecedesSlantEqual"]="\226\139\160",
["NotReverseElement"]="\226\136\140",["NotRightTriangle"]="\226\139\171",["NotRightTriangleBar"]="\226\167\144\204\184",["NotRightTriangleEqual"]="\226\139\173",["NotSquareSubset"]="\226\138\143\204\184",["NotSquareSubsetEqual"]="\226\139\162",["NotSquareSuperset"]="\226\138\144\204\184",["NotSquareSupersetEqual"]="\226\139\163",["NotSubset"]="\226\138\130\226\131\146",["NotSubsetEqual"]="\226\138\136",
["NotSucceeds"]="\226\138\129",["NotSucceedsEqual"]="\226\170\176\204\184",["NotSucceedsSlantEqual"]="\226\139\161",["NotSucceedsTilde"]="\226\137\191\204\184",["NotSuperset"]="\226\138\131\226\131\146",["NotSupersetEqual"]="\226\138\137",["NotTilde"]="\226\137\129",["NotTildeEqual"]="\226\137\132",["NotTildeFullEqual"]="\226\137\135",["NotTildeTilde"]="\226\137\137",
["NotVerticalBar"]="\226\136\164",["Nscr"]="\240\157\146\169",["Ntilde"]="\195\145",["Nu"]="\206\157",["OElig"]="\197\146",["Oacute"]="\195\147",["Ocirc"]="\195\148",["Ocy"]="\208\158",["Odblac"]="\197\144",["Ofr"]="\240\157\148\146",
["Ograve"]="\195\146",["Omacr"]="\197\140",["Omega"]="\206\169",["Omicron"]="\206\159",["Oopf"]="\240\157\149\134",["OpenCurlyDoubleQuote"]="\226\128\156",["OpenCurlyQuote"]="\226\128\152",["Or"]="\226\169\148",["Oscr"]="\240\157\146\170",["Oslash"]="\195\152",
["Otilde"]="\195\149",["Otimes"]="\226\168\183",["Ouml"]="\195\150",["OverBar"]="\226\128\190",["OverBrace"]="\226\143\158",["OverBracket"]="\226\142\180",["OverParenthesis"]="\226\143\156",["PartialD"]="\226\136\130",["Pcy"]="\208\159",["Pfr"]="\240\157\148\147",
["Phi"]="\206\166",["Pi"]="\206\160",["PlusMinus"]="\194\177",["Poincareplane"]="\226\132\140",["Popf"]="\226\132\153",["Pr"]="\226\170\187",["Precedes"]="\226\137\186",["PrecedesEqual"]="\226\170\175",["PrecedesSlantEqual"]="\226\137\188",["PrecedesTilde"]="\226\137\190",
["Prime"]="\226\128\179",["Product"]="\226\136\143",["Proportion"]="\226\136\183",["Proportional"]="\226\136\157",["Pscr"]="\240\157\146\171",["Psi"]="\206\168",["QUOT"]="\"",["Qfr"]="\240\157\148\148",["Qopf"]="\226\132\154",["Qscr"]="\240\157\146\172",
["RBarr"]="\226\164\144",["REG"]="\194\174",["Racute"]="\197\148",["Rang"]="\226\159\171",["Rarr"]="\226\134\160",["Rarrtl"]="\226\164\150",["Rcaron"]="\197\152",["Rcedil"]="\197\150",["Rcy"]="\208\160",["Re"]="\226\132\156",
["ReverseElement"]="\226\136\139",["ReverseEquilibrium"]="\226\135\139",["ReverseUpEquilibrium"]="\226\165\175",["Rfr"]="\226\132\156",["Rho"]="\206\161",["RightAngleBracket"]="\226\159\169",["RightArrow"]="\226\134\146",["RightArrowBar"]="\226\135\165",["RightArrowLeftArrow"]="\226\135\132",["RightCeiling"]="\226\140\137",
["RightDoubleBracket"]="\226\159\167",["RightDownTeeVector"]="\226\165\157",["RightDownVector"]="\226\135\130",["RightDownVectorBar"]="\226\165\149",["RightFloor"]="\226\140\139",["RightTee"]="\226\138\162",["RightTeeArrow"]="\226\134\166",["RightTeeVector"]="\226\165\155",["RightTriangle"]="\226\138\179",["RightTriangleBar"]="\226\167\144",
["RightTriangleEqual"]="\226\138\181",["RightUpDownVector"]="\226\165\143",["RightUpTeeVector"]="\226\165\156",["RightUpVector"]="\226\134\190",["RightUpVectorBar"]="\226\165\148",["RightVector"]="\226\135\128",["RightVectorBar"]="\226\165\147",["Rightarrow"]="\226\135\146",["Ropf"]="\226\132\157",["RoundImplies"]="\226\165\176",
["Rrightarrow"]="\226\135\155",["Rscr"]="\226\132\155",["Rsh"]="\226\134\177",["RuleDelayed"]="\226\167\180",["SHCHcy"]="\208\169",["SHcy"]="\208\168",["SOFTcy"]="\208\172",["Sacute"]="\197\154",["Sc"]="\226\170\188",["Scaron"]="\197\160",
["Scedil"]="\197\158",["Scirc"]="\197\156",["Scy"]="\208\161",["Sfr"]="\240\157\148\150",["ShortDownArrow"]="\226\134\147",["ShortLeftArrow"]="\226\134\144",["ShortRightArrow"]="\226\134\146",["ShortUpArrow"]="\226\134\145",["Sigma"]="\206\163",["SmallCircle"]="\226\136\152",
["Sopf"]="\240\157\149\138",["Sqrt"]="\226\136\154",["Square"]="\226\150\161",["SquareIntersection"]="\226\138\147",["SquareSubset"]="\226\138\143",["SquareSubsetEqual"]="\226\138\145",["SquareSuperset"]="\226\138\144",["SquareSupersetEqual"]="\226\138\146",["SquareUnion"]="\226\138\148",["Sscr"]="\240\157\146\174",
["Star"]="\226\139\134",["Sub"]="\226\139\144",["Subset"]="\226\139\144",["SubsetEqual"]="\226\138\134",["Succeeds"]="\226\137\187",["SucceedsEqual"]="\226\170\176",["SucceedsSlantEqual"]="\226\137\189",["SucceedsTilde"]="\226\137\191",["SuchThat"]="\226\136\139",["Sum"]="\226\136\145",
["Sup"]="\226\139\145",["Superset"]="\226\138\131",["SupersetEqual"]="\226\138\135",["Supset"]="\226\139\145",["THORN"]="\195\158",["TRADE"]="\226\132\162",["TSHcy"]="\208\139",["TScy"]="\208\166",["Tab"]="\009",["Tau"]="\206\164",
["Tcaron"]="\197\164",["Tcedil"]="\197\162",["Tcy"]="\208\162",["Tfr"]="\240\157\148\151",["Therefore"]="\226\136\180",["Theta"]="\206\152",["ThickSpace"]="\226\129\159\226\128\138",["ThinSpace"]="\226\128\137",["Tilde"]="\226\136\188",["TildeEqual"]="\226\137\131",
["TildeFullEqual"]="\226\137\133",["TildeTilde"]="\226\137\136",["Topf"]="\240\157\149\139",["TripleDot"]="\226\131\155",["Tscr"]="\240\157\146\175",["Tstrok"]="\197\166",["Uacute"]="\195\154",["Uarr"]="\226\134\159",["Uarrocir"]="\226\165\137",["Ubrcy"]="\208\142",
["Ubreve"]="\197\172",["Ucirc"]="\195\155",["Ucy"]="\208\163",["Udblac"]="\197\176",["Ufr"]="\240\157\148\152",["Ugrave"]="\195\153",["Umacr"]="\197\170",["UnderBar"]="_",["UnderBrace"]="\226\143\159",["UnderBracket"]="\226\142\181",
["UnderParenthesis"]="\226\143\157",["Union"]="\226\139\131",["UnionPlus"]="\226\138\142",["Uogon"]="\197\178",["Uopf"]="\240\157\149\140",["UpArrow"]="\226\134\145",["UpArrowBar"]="\226\164\146",["UpArrowDownArrow"]="\226\135\133",["UpDownArrow"]="\226\134\149",["UpEquilibrium"]="\226\165\174",
["UpTee"]="\226\138\165",["UpTeeArrow"]="\226\134\165",["Uparrow"]="\226\135\145",["Updownarrow"]="\226\135\149",["UpperLeftArrow"]="\226\134\150",["UpperRightArrow"]="\226\134\151",["Upsi"]="\207\146",["Upsilon"]="\206\165",["Uring"]="\197\174",["Uscr"]="\240\157\146\176",
["Utilde"]="\197\168",["Uuml"]="\195\156",["VDash"]="\226\138\171",["Vbar"]="\226\171\171",["Vcy"]="\208\146",["Vdash"]="\226\138\169",["Vdashl"]="\226\171\166",["Vee"]="\226\139\129",["Verbar"]="\226\128\150",["Vert"]="\226\128\150",
["VerticalBar"]="\226\136\163",["VerticalLine"]="|",["VerticalSeparator"]="\226\157\152",["VerticalTilde"]="\226\137\128",["VeryThinSpace"]="\226\128\138",["Vfr"]="\240\157\148\153",["Vopf"]="\240\157\149\141",["Vscr"]="\240\157\146\177",["Vvdash"]="\226\138\170",["Wcirc"]="\197\180",
["Wedge"]="\226\139\128",["Wfr"]="\240\157\148\154",["Wopf"]="\240\157\149\142",["Wscr"]="\240\157\146\178",["Xfr"]="\240\157\148\155",["Xi"]="\206\158",["Xopf"]="\240\157\149\143",["Xscr"]="\240\157\146\179",["YAcy"]="\208\175",["YIcy"]="\208\135",
["YUcy"]="\208\174",["Yacute"]="\195\157",["Ycirc"]="\197\182",["Ycy"]="\208\171",["Yfr"]="\240\157\148\156",["Yopf"]="\240\157\149\144",["Yscr"]="\240\157\146\180",["Yuml"]="\197\184",["ZHcy"]="\208\150",["Zacute"]="\197\185",
["Zcaron"]="\197\189",["Zcy"]="\208\151",["Zdot"]="\197\187",["ZeroWidthSpace"]="\226\128\139",["Zeta"]="\206\150",["Zfr"]="\226\132\168",["Zopf"]="\226\132\164",["Zscr"]="\240\157\146\181",["aacute"]="\195\161",["abreve"]="\196\131",
["ac"]="\226\136\190",["acE"]="\226\136\190\204\179",["acd"]="\226\136\191",["acirc"]="\195\162",["acute"]="\194\180",["acy"]="\208\176",["aelig"]="\195\166",["af"]="\226\129\161",["afr"]="\240\157\148\158",["agrave"]="\195\160",
["alefsym"]="\226\132\181",["aleph"]="\226\132\181",["alpha"]="\206\177",["amacr"]="\196\129",["amalg"]="\226\168\191",["amp"]="&",["and"]="\226\136\167",["andand"]="\226\169\149",["andd"]="\226\169\156",["andslope"]="\226\169\152",
["andv"]="\226\169\154",["ang"]="\226\136\160",["ange"]="\226\166\164",["angle"]="\226\136\160",["angmsd"]="\226\136\161",["angmsdaa"]="\226\166\168",["angmsdab"]="\226\166\169",["angmsdac"]="\226\166\170",["angmsdad"]="\226\166\171",["angmsdae"]="\226\166\172",
["angmsdaf"]="\226\166\173",["angmsdag"]="\226\166\174",["angmsdah"]="\226\166\175",["angrt"]="\226\136\159",["angrtvb"]="\226\138\190",["angrtvbd"]="\226\166\157",["angsph"]="\226\136\162",["angst"]="\195\133",["angzarr"]="\226\141\188",["aogon"]="\196\133",
["aopf"]="\240\157\149\146",["ap"]="\226\137\136",["apE"]="\226\169\176",["apacir"]="\226\169\175",["ape"]="\226\137\138",["apid"]="\226\137\139",["apos"]="'",["approx"]="\226\137\136",["approxeq"]="\226\137\138",["aring"]="\195\165",
["ascr"]="\240\157\146\182",["ast"]="*",["asymp"]="\226\137\136",["asympeq"]="\226\137\141",["atilde"]="\195\163",["auml"]="\195\164",["awconint"]="\226\136\179",["awint"]="\226\168\145",["bNot"]="\226\171\173",["backcong"]="\226\137\140",
["backepsilon"]="\207\182",["backprime"]="\226\128\181",["backsim"]="\226\136\189",["backsimeq"]="\226\139\141",["barvee"]="\226\138\189",["barwed"]="\226\140\133",["barwedge"]="\226\140\133",["bbrk"]="\226\142\181",["bbrktbrk"]="\226\142\182",["bcong"]="\226\137\140",
["bcy"]="\208\177",["bdquo"]="\226\128\158",["becaus"]="\226\136\181",["because"]="\226\136\181",["bemptyv"]="\226\166\176",["bepsi"]="\207\182",["bernou"]="\226\132\172",["beta"]="\206\178",["beth"]="\226\132\182",["between"]="\226\137\172",
["bfr"]="\240\157\148\159",["bigcap"]="\226\139\130",["bigcirc"]="\226\151\175",["bigcup"]="\226\139\131",["bigodot"]="\226\168\128",["bigoplus"]="\226\168\129",["bigotimes"]="\226\168\130",["bigsqcup"]="\226\168\134",["bigstar"]="\226\152\133",["bigtriangledown"]="\226\150\189",
["bigtriangleup"]="\226\150\179",["biguplus"]="\226\168\132",["bigvee"]="\226\139\129",["bigwedge"]="\226\139\128",["bkarow"]="\226\164\141",["blacklozenge"]="\226\167\171",["blacksquare"]="\226\150\170",["blacktriangle"]="\226\150\180",["blacktriangledown"]="\226\150\190",["blacktriangleleft"]="\226\151\130",
["blacktriangleright"]="\226\150\184",["blank"]="\226\144\163",["blk12"]="\226\150\146",["blk14"]="\226\150\145",["blk34"]="\226\150\147",["block"]="\226\150\136",["bne"]="=\226\131\165",["bnequiv"]="\226\137\161\226\131\165",["bnot"]="\226\140\144",["bopf"]="\240\157\149\147",
["bot"]="\226\138\165",["bottom"]="\226\138\165",["bowtie"]="\226\139\136",["boxDL"]="\226\149\151",["boxDR"]="\226\149\148",["boxDl"]="\226\149\150",["boxDr"]="\226\149\147",["boxH"]="\226\149\144",["boxHD"]="\226\149\166",["boxHU"]="\226\149\169",
["boxHd"]="\226\149\164",["boxHu"]="\226\149\167",["boxUL"]="\226\149\157",["boxUR"]="\226\149\154",["boxUl"]="\226\149\156",["boxUr"]="\226\149\153",["boxV"]="\226\149\145",["boxVH"]="\226\149\172",["boxVL"]="\226\149\163",["boxVR"]="\226\149\160",
["boxVh"]="\226\149\171",["boxVl"]="\226\149\162",["boxVr"]="\226\149\159",["boxbox"]="\226\167\137",["boxdL"]="\226\149\149",["boxdR"]="\226\149\146",["boxdl"]="\226\148\144",["boxdr"]="\226\148\140",["boxh"]="\226\148\128",["boxhD"]="\226\149\165",
["boxhU"]="\226\149\168",["boxhd"]="\226\148\172",["boxhu"]="\226\148\180",["boxminus"]="\226\138\159",["boxplus"]="\226\138\158",["boxtimes"]="\226\138\160",["boxuL"]="\226\149\155",["boxuR"]="\226\149\152",["boxul"]="\226\148\152",["boxur"]="\226\148\148",
["boxv"]="\226\148\130",["boxvH"]="\226\149\170",["boxvL"]="\226\149\161",["boxvR"]="\226\149\158",["boxvh"]="\226\148\188",["boxvl"]="\226\148\164",["boxvr"]="\226\148\156",["bprime"]="\226\128\181",["breve"]="\203\152",["brvbar"]="\194\166",
["bscr"]="\240\157\146\183",["bsemi"]="\226\129\143",["bsim"]="\226\136\189",["bsime"]="\226\139\141",["bsol"]="\\",["bsolb"]="\226\167\133",["bsolhsub"]="\226\159\136",["bull"]="\226\128\162",["bullet"]="\226\128\162",["bump"]="\226\137\142",
["bumpE"]="\226\170\174",["bumpe"]="\226\137\143",["bumpeq"]="\226\137\143",["cacute"]="\196\135",["cap"]="\226\136\169",["capand"]="\226\169\132",["capbrcup"]="\226\169\137",["capcap"]="\226\169\139",["capcup"]="\226\169\135",["capdot"]="\226\169\128",
["caps"]="\226\136\169\239\184\128",["caret"]="\226\129\129",["caron"]="\203\135",["ccaps"]="\226\169\141",["ccaron"]="\196\141",["ccedil"]="\195\167",["ccirc"]="\196\137",["ccups"]="\226\169\140",["ccupssm"]="\226\169\144",["cdot"]="\196\139",
["cedil"]="\194\184",["cemptyv"]="\226\166\178",["cent"]="\194\162",["centerdot"]="\194\183",["cfr"]="\240\157\148\160",["chcy"]="\209\135",["check"]="\226\156\147",["checkmark"]="\226\156\147",["chi"]="\207\135",["cir"]="\226\151\139",
["cirE"]="\226\167\131",["circ"]="\203\134",["circeq"]="\226\137\151",["circlearrowleft"]="\226\134\186",["circlearrowright"]="\226\134\187",["circledR"]="\194\174",["circledS"]="\226\147\136",["circledast"]="\226\138\155",["circledcirc"]="\226\138\154",["circleddash"]="\226\138\157",
["cire"]="\226\137\151",["cirfnint"]="\226\168\144",["cirmid"]="\226\171\175",["cirscir"]="\226\167\130",["clubs"]="\226\153\163",["clubsuit"]="\226\153\163",["colon"]=":",["colone"]="\226\137\148",["coloneq"]="\226\137\148",["comma"]=",",
["commat"]="@",["comp"]="\226\136\129",["compfn"]="\226\136\152",["complement"]="\226\136\129",["complexes"]="\226\132\130",["cong"]="\226\137\133",["congdot"]="\226\169\173",["conint"]="\226\136\174",["copf"]="\240\157\149\148",["coprod"]="\226\136\144",
["copy"]="\194\169",["copysr"]="\226\132\151",["crarr"]="\226\134\181",["cross"]="\226\156\151",["cscr"]="\240\157\146\184",["csub"]="\226\171\143",["csube"]="\226\171\145",["csup"]="\226\171\144",["csupe"]="\226\171\146",["ctdot"]="\226\139\175",
["cudarrl"]="\226\164\184",["cudarrr"]="\226\164\181",["cuepr"]="\226\139\158",["cuesc"]="\226\139\159",["cularr"]="\226\134\182",["cularrp"]="\226\164\189",["cup"]="\226\136\170",["cupbrcap"]="\226\169\136",["cupcap"]="\226\169\134",["cupcup"]="\226\169\138",
["cupdot"]="\226\138\141",["cupor"]="\226\169\133",["cups"]="\226\136\170\239\184\128",["curarr"]="\226\134\183",["curarrm"]="\226\164\188",["curlyeqprec"]="\226\139\158",["curlyeqsucc"]="\226\139\159",["curlyvee"]="\226\139\142",["curlywedge"]="\226\139\143",["curren"]="\194\164",
["curvearrowleft"]="\226\134\182",["curvearrowright"]="\226\134\183",["cuvee"]="\226\139\142",["cuwed"]="\226\139\143",["cwconint"]="\226\136\178",["cwint"]="\226\136\177",["cylcty"]="\226\140\173",["dArr"]="\226\135\147",["dHar"]="\226\165\165",["dagger"]="\226\128\160",
["daleth"]="\226\132\184",["darr"]="\226\134\147",["dash"]="\226\128\144",["dashv"]="\226\138\163",["dbkarow"]="\226\164\143",["dblac"]="\203\157",["dcaron"]="\196\143",["dcy"]="\208\180",["dd"]="\226\133\134",["ddagger"]="\226\128\161",
["ddarr"]="\226\135\138",["ddotseq"]="\226\169\183",["deg"]="\194\176",["delta"]="\206\180",["demptyv"]="\226\166\177",["dfisht"]="\226\165\191",["dfr"]="\240\157\148\161",["dharl"]="\226\135\131",["dharr"]="\226\135\130",["diam"]="\226\139\132",
["diamond"]="\226\139\132",["diamondsuit"]="\226\153\166",["diams"]="\226\153\166",["die"]="\194\168",["digamma"]="\207\157",["disin"]="\226\139\178",["div"]="\195\183",["divide"]="\195\183",["divideontimes"]="\226\139\135",["divonx"]="\226\139\135",
["djcy"]="\209\146",["dlcorn"]="\226\140\158",["dlcrop"]="\226\140\141",["dollar"]="$",["dopf"]="\240\157\149\149",["dot"]="\203\153",["doteq"]="\226\137\144",["doteqdot"]="\226\137\145",["dotminus"]="\226\136\184",["dotplus"]="\226\136\148",
["dotsquare"]="\226\138\161",["doublebarwedge"]="\226\140\134",["downarrow"]="\226\134\147",["downdownarrows"]="\226\135\138",["downharpoonleft"]="\226\135\131",["downharpoonright"]="\226\135\130",["drbkarow"]="\226\164\144",["drcorn"]="\226\140\159",["drcrop"]="\226\140\140",["dscr"]="\240\157\146\185",
["dscy"]="\209\149",["dsol"]="\226\167\182",["dstrok"]="\196\145",["dtdot"]="\226\139\177",["dtri"]="\226\150\191",["dtrif"]="\226\150\190",["duarr"]="\226\135\181",["duhar"]="\226\165\175",["dwangle"]="\226\166\166",["dzcy"]="\209\159",
["dzigrarr"]="\226\159\191",["eDDot"]="\226\169\183",["eDot"]="\226\137\145",["eacute"]="\195\169",["easter"]="\226\169\174",["ecaron"]="\196\155",["ecir"]="\226\137\150",["ecirc"]="\195\170",["ecolon"]="\226\137\149",["ecy"]="\209\141",
["edot"]="\196\151",["ee"]="\226\133\135",["efDot"]="\226\137\146",["efr"]="\240\157\148\162",["eg"]="\226\170\154",["egrave"]="\195\168",["egs"]="\226\170\150",["egsdot"]="\226\170\152",["el"]="\226\170\153",["elinters"]="\226\143\167",
["ell"]="\226\132\147",["els"]="\226\170\149",["elsdot"]="\226\170\151",["emacr"]="\196\147",["empty"]="\226\136\133",["emptyset"]="\226\136\133",["emptyv"]="\226\136\133",["emsp"]="\226\128\131",["emsp13"]="\226\128\132",["emsp14"]="\226\128\133",
["eng"]="\197\139",["ensp"]="\226\128\130",["eogon"]="\196\153",["eopf"]="\240\157\149\150",["epar"]="\226\139\149",["eparsl"]="\226\167\163",["eplus"]="\226\169\177",["epsi"]="\206\181",["epsilon"]="\206\181",["epsiv"]="\207\181",
["eqcirc"]="\226\137\150",["eqcolon"]="\226\137\149",["eqsim"]="\226\137\130",["eqslantgtr"]="\226\170\150",["eqslantless"]="\226\170\149",["equals"]="=",["equest"]="\226\137\159",["equiv"]="\226\137\161",["equivDD"]="\226\169\184",["eqvparsl"]="\226\167\165",
["erDot"]="\226\137\147",["erarr"]="\226\165\177",["escr"]="\226\132\175",["esdot"]="\226\137\144",["esim"]="\226\137\130",["eta"]="\206\183",["eth"]="\195\176",["euml"]="\195\171",["euro"]="\226\130\172",["excl"]="!",
["exist"]="\226\136\131",["expectation"]="\226\132\176",["exponentiale"]="\226\133\135",["fallingdotseq"]="\226\137\146",["fcy"]="\209\132",["female"]="\226\153\128",["ffilig"]="\239\172\131",["fflig"]="\239\172\128",["ffllig"]="\239\172\132",["ffr"]="\240\157\148\163",
["filig"]="\239\172\129",["fjlig"]="fj",["flat"]="\226\153\173",["fllig"]="\239\172\130",["fltns"]="\226\150\177",["fnof"]="\198\146",["fopf"]="\240\157\149\151",["forall"]="\226\136\128",["fork"]="\226\139\148",["forkv"]="\226\171\153",
["fpartint"]="\226\168\141",["frac12"]="\194\189",["frac13"]="\226\133\147",["frac14"]="\194\188",["frac15"]="\226\133\149",["frac16"]="\226\133\153",["frac18"]="\226\133\155",["frac23"]="\226\133\148",["frac25"]="\226\133\150",["frac34"]="\194\190",
["frac35"]="\226\133\151",["frac38"]="\226\133\156",["frac45"]="\226\133\152",["frac56"]="\226\133\154",["frac58"]="\226\133\157",["frac78"]="\226\133\158",["frasl"]="\226\129\132",["frown"]="\226\140\162",["fscr"]="\240\157\146\187",["gE"]="\226\137\167",
["gEl"]="\226\170\140",["gacute"]="\199\181",["gamma"]="\206\179",["gammad"]="\207\157",["gap"]="\226\170\134",["gbreve"]="\196\159",["gcirc"]="\196\157",["gcy"]="\208\179",["gdot"]="\196\161",["ge"]="\226\137\165",
["gel"]="\226\139\155",["geq"]="\226\137\165",["geqq"]="\226\137\167",["geqslant"]="\226\169\190",["ges"]="\226\169\190",["gescc"]="\226\170\169",["gesdot"]="\226\170\128",["gesdoto"]="\226\170\130",["gesdotol"]="\226\170\132",["gesl"]="\226\139\155\239\184\128",
["gesles"]="\226\170\148",["gfr"]="\240\157\148\164",["gg"]="\226\137\171",["ggg"]="\226\139\153",["gimel"]="\226\132\183",["gjcy"]="\209\147",["gl"]="\226\137\183",["glE"]="\226\170\146",["gla"]="\226\170\165",["glj"]="\226\170\164",
["gnE"]="\226\137\169",["gnap"]="\226\170\138",["gnapprox"]="\226\170\138",["gne"]="\226\170\136",["gneq"]="\226\170\136",["gneqq"]="\226\137\169",["gnsim"]="\226\139\167",["gopf"]="\240\157\149\152",["grave"]="`",["gscr"]="\226\132\138",
["gsim"]="\226\137\179",["gsime"]="\226\170\142",["gsiml"]="\226\170\144",["gt"]=">",["gtcc"]="\226\170\167",["gtcir"]="\226\169\186",["gtdot"]="\226\139\151",["gtlPar"]="\226\166\149",["gtquest"]="\226\169\188",["gtrapprox"]="\226\170\134",
["gtrarr"]="\226\165\184",["gtrdot"]="\226\139\151",["gtreqless"]="\226\139\155",["gtreqqless"]="\226\170\140",["gtrless"]="\226\137\183",["gtrsim"]="\226\137\179",["gvertneqq"]="\226\137\169\239\184\128",["gvnE"]="\226\137\169\239\184\128",["hArr"]="\226\135\148",["hairsp"]="\226\128\138",
["half"]="\194\189",["hamilt"]="\226\132\139",["hardcy"]="\209\138",["harr"]="\226\134\148",["harrcir"]="\226\165\136",["harrw"]="\226\134\173",["hbar"]="\226\132\143",["hcirc"]="\196\165",["hearts"]="\226\153\165",["heartsuit"]="\226\153\165",
["hellip"]="\226\128\166",["hercon"]="\226\138\185",["hfr"]="\240\157\148\165",["hksearow"]="\226\164\165",["hkswarow"]="\226\164\166",["hoarr"]="\226\135\191",["homtht"]="\226\136\187",["hookleftarrow"]="\226\134\169",["hookrightarrow"]="\226\134\170",["hopf"]="\240\157\149\153",
["horbar"]="\226\128\149",["hscr"]="\240\157\146\189",["hslash"]="\226\132\143",["hstrok"]="\196\167",["hybull"]="\226\129\131",["hyphen"]="\226\128\144",["iacute"]="\195\173",["ic"]="\226\129\163",["icirc"]="\195\174",["icy"]="\208\184",
["iecy"]="\208\181",["iexcl"]="\194\161",["iff"]="\226\135\148",["ifr"]="\240\157\148\166",["igrave"]="\195\172",["ii"]="\226\133\136",["iiiint"]="\226\168\140",["iiint"]="\226\136\173",["iinfin"]="\226\167\156",["iiota"]="\226\132\169",
["ijlig"]="\196\179",["imacr"]="\196\171",["image"]="\226\132\145",["imagline"]="\226\132\144",["imagpart"]="\226\132\145",["imath"]="\196\177",["imof"]="\226\138\183",["imped"]="\198\181",["in"]="\226\136\136",["incare"]="\226\132\133",
["infin"]="\226\136\158",["infintie"]="\226\167\157",["inodot"]="\196\177",["int"]="\226\136\171",["intcal"]="\226\138\186",["integers"]="\226\132\164",["intercal"]="\226\138\186",["intlarhk"]="\226\168\151",["intprod"]="\226\168\188",["iocy"]="\209\145",
["iogon"]="\196\175",["iopf"]="\240\157\149\154",["iota"]="\206\185",["iprod"]="\226\168\188",["iquest"]="\194\191",["iscr"]="\240\157\146\190",["isin"]="\226\136\136",["isinE"]="\226\139\185",["isindot"]="\226\139\181",["isins"]="\226\139\180",
["isinsv"]="\226\139\179",["isinv"]="\226\136\136",["it"]="\226\129\162",["itilde"]="\196\169",["iukcy"]="\209\150",["iuml"]="\195\175",["jcirc"]="\196\181",["jcy"]="\208\185",["jfr"]="\240\157\148\167",["jmath"]="\200\183",
["jopf"]="\240\157\149\155",["jscr"]="\240\157\146\191",["jsercy"]="\209\152",["jukcy"]="\209\148",["kappa"]="\206\186",["kappav"]="\207\176",["kcedil"]="\196\183",["kcy"]="\208\186",["kfr"]="\240\157\148\168",["kgreen"]="\196\184",
["khcy"]="\209\133",["kjcy"]="\209\156",["kopf"]="\240\157\149\156",["kscr"]="\240\157\147\128",["lAarr"]="\226\135\154",["lArr"]="\226\135\144",["lAtail"]="\226\164\155",["lBarr"]="\226\164\142",["lE"]="\226\137\166",["lEg"]="\226\170\139",
["lHar"]="\226\165\162",["lacute"]="\196\186",["laemptyv"]="\226\166\180",["lagran"]="\226\132\146",["lambda"]="\206\187",["lang"]="\226\159\168",["langd"]="\226\166\145",["langle"]="\226\159\168",["lap"]="\226\170\133",["laquo"]="\194\171",
["larr"]="\226\134\144",["larrb"]="\226\135\164",["larrbfs"]="\226\164\159",["larrfs"]="\226\164\157",["larrhk"]="\226\134\169",["larrlp"]="\226\134\171",["larrpl"]="\226\164\185",["larrsim"]="\226\165\179",["larrtl"]="\226\134\162",["lat"]="\226\170\171",
["latail"]="\226\164\153",["late"]="\226\170\173",["lates"]="\226\170\173\239\184\128",["lbarr"]="\226\164\140",["lbbrk"]="\226\157\178",["lbrace"]="{",["lbrack"]="[",["lbrke"]="\226\166\139",["lbrksld"]="\226\166\143",["lbrkslu"]="\226\166\141",
["lcaron"]="\196\190",["lcedil"]="\196\188",["lceil"]="\226\140\136",["lcub"]="{",["lcy"]="\208\187",["ldca"]="\226\164\182",["ldquo"]="\226\128\156",["ldquor"]="\226\128\158",["ldrdhar"]="\226\165\167",["ldrushar"]="\226\165\139",
["ldsh"]="\226\134\178",["le"]="\226\137\164",["leftarrow"]="\226\134\144",["leftarrowtail"]="\226\134\162",["leftharpoondown"]="\226\134\189",["leftharpoonup"]="\226\134\188",["leftleftarrows"]="\226\135\135",["leftrightarrow"]="\226\134\148",["leftrightarrows"]="\226\135\134",["leftrightharpoons"]="\226\135\139",
["leftrightsquigarrow"]="\226\134\173",["leftthreetimes"]="\226\139\139",["leg"]="\226\139\154",["leq"]="\226\137\164",["leqq"]="\226\137\166",["leqslant"]="\226\169\189",["les"]="\226\169\189",["lescc"]="\226\170\168",["lesdot"]="\226\169\191",["lesdoto"]="\226\170\129",
["lesdotor"]="\226\170\131",["lesg"]="\226\139\154\239\184\128",["lesges"]="\226\170\147",["lessapprox"]="\226\170\133",["lessdot"]="\226\139\150",["lesseqgtr"]="\226\139\154",["lesseqqgtr"]="\226\170\139",["lessgtr"]="\226\137\182",["lesssim"]="\226\137\178",["lfisht"]="\226\165\188",
["lfloor"]="\226\140\138",["lfr"]="\240\157\148\169",["lg"]="\226\137\182",["lgE"]="\226\170\145",["lhard"]="\226\134\189",["lharu"]="\226\134\188",["lharul"]="\226\165\170",["lhblk"]="\226\150\132",["ljcy"]="\209\153",["ll"]="\226\137\170",
["llarr"]="\226\135\135",["llcorner"]="\226\140\158",["llhard"]="\226\165\171",["lltri"]="\226\151\186",["lmidot"]="\197\128",["lmoust"]="\226\142\176",["lmoustache"]="\226\142\176",["lnE"]="\226\137\168",["lnap"]="\226\170\137",["lnapprox"]="\226\170\137",
["lne"]="\226\170\135",["lneq"]="\226\170\135",["lneqq"]="\226\137\168",["lnsim"]="\226\139\166",["loang"]="\226\159\172",["loarr"]="\226\135\189",["lobrk"]="\226\159\166",["longleftarrow"]="\226\159\181",["longleftrightarrow"]="\226\159\183",["longmapsto"]="\226\159\188",
["longrightarrow"]="\226\159\182",["looparrowleft"]="\226\134\171",["looparrowright"]="\226\134\172",["lopar"]="\226\166\133",["lopf"]="\240\157\149\157",["loplus"]="\226\168\173",["lotimes"]="\226\168\180",["lowast"]="\226\136\151",["lowbar"]="_",["loz"]="\226\151\138",
["lozenge"]="\226\151\138",["lozf"]="\226\167\171",["lpar"]="(",["lparlt"]="\226\166\147",["lrarr"]="\226\135\134",["lrcorner"]="\226\140\159",["lrhar"]="\226\135\139",["lrhard"]="\226\165\173",["lrm"]="\226\128\142",["lrtri"]="\226\138\191",
["lsaquo"]="\226\128\185",["lscr"]="\240\157\147\129",["lsh"]="\226\134\176",["lsim"]="\226\137\178",["lsime"]="\226\170\141",["lsimg"]="\226\170\143",["lsqb"]="[",["lsquo"]="\226\128\152",["lsquor"]="\226\128\154",["lstrok"]="\197\130",
["lt"]="<",["ltcc"]="\226\170\166",["ltcir"]="\226\169\185",["ltdot"]="\226\139\150",["lthree"]="\226\139\139",["ltimes"]="\226\139\137",["ltlarr"]="\226\165\182",["ltquest"]="\226\169\187",["ltrPar"]="\226\166\150",["ltri"]="\226\151\131",
["ltrie"]="\226\138\180",["ltrif"]="\226\151\130",["lurdshar"]="\226\165\138",["luruhar"]="\226\165\166",["lvertneqq"]="\226\137\168\239\184\128",["lvnE"]="\226\137\168\239\184\128",["mDDot"]="\226\136\186",["macr"]="\194\175",["male"]="\226\153\130",["malt"]="\226\156\160",
["maltese"]="\226\156\160",["map"]="\226\134\166",["mapsto"]="\226\134\166",["mapstodown"]="\226\134\167",["mapstoleft"]="\226\134\164",["mapstoup"]="\226\134\165",["marker"]="\226\150\174",["mcomma"]="\226\168\169",["mcy"]="\208\188",["mdash"]="\226\128\148",
["measuredangle"]="\226\136\161",["mfr"]="\240\157\148\170",["mho"]="\226\132\167",["micro"]="\194\181",["mid"]="\226\136\163",["midast"]="*",["midcir"]="\226\171\176",["middot"]="\194\183",["minus"]="\226\136\146",["minusb"]="\226\138\159",
["minusd"]="\226\136\184",["minusdu"]="\226\168\170",["mlcp"]="\226\171\155",["mldr"]="\226\128\166",["mnplus"]="\226\136\147",["models"]="\226\138\167",["mopf"]="\240\157\149\158",["mp"]="\226\136\147",["mscr"]="\240\157\147\130",["mstpos"]="\226\136\190",
["mu"]="\206\188",["multimap"]="\226\138\184",["mumap"]="\226\138\184",["nGg"]="\226\139\153\204\184",["nGt"]="\226\137\171\226\131\146",["nGtv"]="\226\137\171\204\184",["nLeftarrow"]="\226\135\141",["nLeftrightarrow"]="\226\135\142",["nLl"]="\226\139\152\204\184",["nLt"]="\226\137\170\226\131\146",
["nLtv"]="\226\137\170\204\184",["nRightarrow"]="\226\135\143",["nVDash"]="\226\138\175",["nVdash"]="\226\138\174",["nabla"]="\226\136\135",["nacute"]="\197\132",["nang"]="\226\136\160\226\131\146",["nap"]="\226\137\137",["napE"]="\226\169\176\204\184",["napid"]="\226\137\139\204\184",
["napos"]="\197\137",["napprox"]="\226\137\137",["natur"]="\226\153\174",["natural"]="\226\153\174",["naturals"]="\226\132\149",["nbsp"]="\194\160",["nbump"]="\226\137\142\204\184",["nbumpe"]="\226\137\143\204\184",["ncap"]="\226\169\131",["ncaron"]="\197\136",
["ncedil"]="\197\134",["ncong"]="\226\137\135",["ncongdot"]="\226\169\173\204\184",["ncup"]="\226\169\130",["ncy"]="\208\189",["ndash"]="\226\128\147",["ne"]="\226\137\160",["neArr"]="\226\135\151",["nearhk"]="\226\164\164",["nearr"]="\226\134\151",
["nearrow"]="\226\134\151",["nedot"]="\226\137\144\204\184",["nequiv"]="\226\137\162",["nesear"]="\226\164\168",["nesim"]="\226\137\130\204\184",["nexist"]="\226\136\132",["nexists"]="\226\136\132",["nfr"]="\240\157\148\171",["ngE"]="\226\137\167\204\184",["nge"]="\226\137\177",
["ngeq"]="\226\137\177",["ngeqq"]="\226\137\167\204\184",["ngeqslant"]="\226\169\190\204\184",["nges"]="\226\169\190\204\184",["ngsim"]="\226\137\181",["ngt"]="\226\137\175",["ngtr"]="\226\137\175",["nhArr"]="\226\135\142",["nharr"]="\226\134\174",["nhpar"]="\226\171\178",
["ni"]="\226\136\139",["nis"]="\226\139\188",["nisd"]="\226\139\186",["niv"]="\226\136\139",["njcy"]="\209\154",["nlArr"]="\226\135\141",["nlE"]="\226\137\166\204\184",["nlarr"]="\226\134\154",["nldr"]="\226\128\165",["nle"]="\226\137\176",
["nleftarrow"]="\226\134\154",["nleftrightarrow"]="\226\134\174",["nleq"]="\226\137\176",["nleqq"]="\226\137\166\204\184",["nleqslant"]="\226\169\189\204\184",["nles"]="\226\169\189\204\184",["nless"]="\226\137\174",["nlsim"]="\226\137\180",["nlt"]="\226\137\174",["nltri"]="\226\139\170",
["nltrie"]="\226\139\172",["nmid"]="\226\136\164",["nopf"]="\240\157\149\159",["not"]="\194\172",["notin"]="\226\136\137",["notinE"]="\226\139\185\204\184",["notindot"]="\226\139\181\204\184",["notinva"]="\226\136\137",["notinvb"]="\226\139\183",["notinvc"]="\226\139\182",
["notni"]="\226\136\140",["notniva"]="\226\136\140",["notnivb"]="\226\139\190",["notnivc"]="\226\139\189",["npar"]="\226\136\166",["nparallel"]="\226\136\166",["nparsl"]="\226\171\189\226\131\165",["npart"]="\226\136\130\204\184",["npolint"]="\226\168\148",["npr"]="\226\138\128",
["nprcue"]="\226\139\160",["npre"]="\226\170\175\204\184",["nprec"]="\226\138\128",["npreceq"]="\226\170\175\204\184",["nrArr"]="\226\135\143",["nrarr"]="\226\134\155",["nrarrc"]="\226\164\179\204\184",["nrarrw"]="\226\134\157\204\184",["nrightarrow"]="\226\134\155",["nrtri"]="\226\139\171",
["nrtrie"]="\226\139\173",["nsc"]="\226\138\129",["nsccue"]="\226\139\161",["nsce"]="\226\170\176\204\184",["nscr"]="\240\157\147\131",["nshortmid"]="\226\136\164",["nshortparallel"]="\226\136\166",["nsim"]="\226\137\129",["nsime"]="\226\137\132",["nsimeq"]="\226\137\132",
["nsmid"]="\226\136\164",["nspar"]="\226\136\166",["nsqsube"]="\226\139\162",["nsqsupe"]="\226\139\163",["nsub"]="\226\138\132",["nsubE"]="\226\171\133\204\184",["nsube"]="\226\138\136",["nsubset"]="\226\138\130\226\131\146",["nsubseteq"]="\226\138\136",["nsubseteqq"]="\226\171\133\204\184",
["nsucc"]="\226\138\129",["nsucceq"]="\226\170\176\204\184",["nsup"]="\226\138\133",["nsupE"]="\226\171\134\204\184",["nsupe"]="\226\138\137",["nsupset"]="\226\138\131\226\131\146",["nsupseteq"]="\226\138\137",["nsupseteqq"]="\226\171\134\204\184",["ntgl"]="\226\137\185",["ntilde"]="\195\177",
["ntlg"]="\226\137\184",["ntriangleleft"]="\226\139\170",["ntrianglelefteq"]="\226\139\172",["ntriangleright"]="\226\139\171",["ntrianglerighteq"]="\226\139\173",["nu"]="\206\189",["num"]="#",["numero"]="\226\132\150",["numsp"]="\226\128\135",["nvDash"]="\226\138\173",
["nvHarr"]="\226\164\132",["nvap"]="\226\137\141\226\131\146",["nvdash"]="\226\138\172",["nvge"]="\226\137\165\226\131\146",["nvgt"]=">\226\131\146",["nvinfin"]="\226\167\158",["nvlArr"]="\226\164\130",["nvle"]="\226\137\164\226\131\146",["nvlt"]="<\226\131\146",["nvltrie"]="\226\138\180\226\131\146",
["nvrArr"]="\226\164\131",["nvrtrie"]="\226\138\181\226\131\146",["nvsim"]="\226\136\188\226\131\146",["nwArr"]="\226\135\150",["nwarhk"]="\226\164\163",["nwarr"]="\226\134\150",["nwarrow"]="\226\134\150",["nwnear"]="\226\164\167",["oS"]="\226\147\136",["oacute"]="\195\179",
["oast"]="\226\138\155",["ocir"]="\226\138\154",["ocirc"]="\195\180",["ocy"]="\208\190",["odash"]="\226\138\157",["odblac"]="\197\145",["odiv"]="\226\168\184",["odot"]="\226\138\153",["odsold"]="\226\166\188",["oelig"]="\197\147",
["ofcir"]="\226\166\191",["ofr"]="\240\157\148\172",["ogon"]="\203\155",["ograve"]="\195\178",["ogt"]="\226\167\129",["ohbar"]="\226\166\181",["ohm"]="\206\169",["oint"]="\226\136\174",["olarr"]="\226\134\186",["olcir"]="\226\166\190",
["olcross"]="\226\166\187",["oline"]="\226\128\190",["olt"]="\226\167\128",["omacr"]="\197\141",["omega"]="\207\137",["omicron"]="\206\191",["omid"]="\226\166\182",["ominus"]="\226\138\150",["oopf"]="\240\157\149\160",["opar"]="\226\166\183",
["operp"]="\226\166\185",["oplus"]="\226\138\149",["or"]="\226\136\168",["orarr"]="\226\134\187",["ord"]="\226\169\157",["order"]="\226\132\180",["orderof"]="\226\132\180",["ordf"]="\194\170",["ordm"]="\194\186",["origof"]="\226\138\182",
["oror"]="\226\169\150",["orslope"]="\226\169\151",["orv"]="\226\169\155",["oscr"]="\226\132\180",["oslash"]="\195\184",["osol"]="\226\138\152",["otilde"]="\195\181",["otimes"]="\226\138\151",["otimesas"]="\226\168\182",["ouml"]="\195\182",
["ovbar"]="\226\140\189",["par"]="\226\136\165",["para"]="\194\182",["parallel"]="\226\136\165",["parsim"]="\226\171\179",["parsl"]="\226\171\189",["part"]="\226\136\130",["pcy"]="\208\191",["percnt"]="%",["period"]=".",
["permil"]="\226\128\176",["perp"]="\226\138\165",["pertenk"]="\226\128\177",["pfr"]="\240\157\148\173",["phi"]="\207\134",["phiv"]="\207\149",["phmmat"]="\226\132\179",["phone"]="\226\152\142",["pi"]="\207\128",["pitchfork"]="\226\139\148",
["piv"]="\207\150",["planck"]="\226\132\143",["planckh"]="\226\132\142",["plankv"]="\226\132\143",["plus"]="+",["plusacir"]="\226\168\163",["plusb"]="\226\138\158",["pluscir"]="\226\168\162",["plusdo"]="\226\136\148",["plusdu"]="\226\168\165",
["pluse"]="\226\169\178",["plusmn"]="\194\177",["plussim"]="\226\168\166",["plustwo"]="\226\168\167",["pm"]="\194\177",["pointint"]="\226\168\149",["popf"]="\240\157\149\161",["pound"]="\194\163",["pr"]="\226\137\186",["prE"]="\226\170\179",
["prap"]="\226\170\183",["prcue"]="\226\137\188",["pre"]="\226\170\175",["prec"]="\226\137\186",["precapprox"]="\226\170\183",["preccurlyeq"]="\226\137\188",["preceq"]="\226\170\175",["precnapprox"]="\226\170\185",["precneqq"]="\226\170\181",["precnsim"]="\226\139\168",
["precsim"]="\226\137\190",["prime"]="\226\128\178",["primes"]="\226\132\153",["prnE"]="\226\170\181",["prnap"]="\226\170\185",["prnsim"]="\226\139\168",["prod"]="\226\136\143",["profalar"]="\226\140\174",["profline"]="\226\140\146",["profsurf"]="\226\140\147",
["prop"]="\226\136\157",["propto"]="\226\136\157",["prsim"]="\226\137\190",["prurel"]="\226\138\176",["pscr"]="\240\157\147\133",["psi"]="\207\136",["puncsp"]="\226\128\136",["qfr"]="\240\157\148\174",["qint"]="\226\168\140",["qopf"]="\240\157\149\162",
["qprime"]="\226\129\151",["qscr"]="\240\157\147\134",["quaternions"]="\226\132\141",["quatint"]="\226\168\150",["quest"]="?",["questeq"]="\226\137\159",["quot"]="\"",["rAarr"]="\226\135\155",["rArr"]="\226\135\146",["rAtail"]="\226\164\156",
["rBarr"]="\226\164\143",["rHar"]="\226\165\164",["race"]="\226\136\189\204\177",["racute"]="\197\149",["radic"]="\226\136\154",["raemptyv"]="\226\166\179",["rang"]="\226\159\169",["rangd"]="\226\166\146",["range"]="\226\166\165",["rangle"]="\226\159\169",
["raquo"]="\194\187",["rarr"]="\226\134\146",["rarrap"]="\226\165\181",["rarrb"]="\226\135\165",["rarrbfs"]="\226\164\160",["rarrc"]="\226\164\179",["rarrfs"]="\226\164\158",["rarrhk"]="\226\134\170",["rarrlp"]="\226\134\172",["rarrpl"]="\226\165\133",
["rarrsim"]="\226\165\180",["rarrtl"]="\226\134\163",["rarrw"]="\226\134\157",["ratail"]="\226\164\154",["ratio"]="\226\136\182",["rationals"]="\226\132\154",["rbarr"]="\226\164\141",["rbbrk"]="\226\157\179",["rbrace"]="}",["rbrack"]="]",
["rbrke"]="\226\166\140",["rbrksld"]="\226\166\142",["rbrkslu"]="\226\166\144",["rcaron"]="\197\153",["rcedil"]="\197\151",["rceil"]="\226\140\137",["rcub"]="}",["rcy"]="\209\128",["rdca"]="\226\164\183",["rdldhar"]="\226\165\169",
["rdquo"]="\226\128\157",["rdquor"]="\226\128\157",["rdsh"]="\226\134\179",["real"]="\226\132\156",["realine"]="\226\132\155",["realpart"]="\226\132\156",["reals"]="\226\132\157",["rect"]="\226\150\173",["reg"]="\194\174",["rfisht"]="\226\165\189",
["rfloor"]="\226\140\139",["rfr"]="\240\157\148\175",["rhard"]="\226\135\129",["rharu"]="\226\135\128",["rharul"]="\226\165\172",["rho"]="\207\129",["rhov"]="\207\177",["rightarrow"]="\226\134\146",["rightarrowtail"]="\226\134\163",["rightharpoondown"]="\226\135\129",
["rightharpoonup"]="\226\135\128",["rightleftarrows"]="\226\135\132",["rightleftharpoons"]="\226\135\140",["rightrightarrows"]="\226\135\137",["rightsquigarrow"]="\226\134\157",["rightthreetimes"]="\226\139\140",["ring"]="\203\154",["risingdotseq"]="\226\137\147",["rlarr"]="\226\135\132",["rlhar"]="\226\135\140",
["rlm"]="\226\128\143",["rmoust"]="\226\142\177",["rmoustache"]="\226\142\177",["rnmid"]="\226\171\174",["roang"]="\226\159\173",["roarr"]="\226\135\190",["robrk"]="\226\159\167",["ropar"]="\226\166\134",["ropf"]="\240\157\149\163",["roplus"]="\226\168\174",
["rotimes"]="\226\168\181",["rpar"]=")",["rpargt"]="\226\166\148",["rppolint"]="\226\168\146",["rrarr"]="\226\135\137",["rsaquo"]="\226\128\186",["rscr"]="\240\157\147\135",["rsh"]="\226\134\177",["rsqb"]="]",["rsquo"]="\226\128\153",
["rsquor"]="\226\128\153",["rthree"]="\226\139\140",["rtimes"]="\226\139\138",["rtri"]="\226\150\185",["rtrie"]="\226\138\181",["rtrif"]="\226\150\184",["rtriltri"]="\226\167\142",["ruluhar"]="\226\165\168",["rx"]="\226\132\158",["sacute"]="\197\155",
["sbquo"]="\226\128\154",["sc"]="\226\137\187",["scE"]="\226\170\180",["scap"]="\226\170\184",["scaron"]="\197\161",["sccue"]="\226\137\189",["sce"]="\226\170\176",["scedil"]="\197\159",["scirc"]="\197\157",["scnE"]="\226\170\182",
["scnap"]="\226\170\186",["scnsim"]="\226\139\169",["scpolint"]="\226\168\147",["scsim"]="\226\137\191",["scy"]="\209\129",["sdot"]="\226\139\133",["sdotb"]="\226\138\161",["sdote"]="\226\169\166",["seArr"]="\226\135\152",["searhk"]="\226\164\165",
["searr"]="\226\134\152",["searrow"]="\226\134\152",["sect"]="\194\167",["semi"]=";",["seswar"]="\226\164\169",["setminus"]="\226\136\150",["setmn"]="\226\136\150",["sext"]="\226\156\182",["sfr"]="\240\157\148\176",["sfrown"]="\226\140\162",
["sharp"]="\226\153\175",["shchcy"]="\209\137",["shcy"]="\209\136",["shortmid"]="\226\136\163",["shortparallel"]="\226\136\165",["shy"]="\194\173",["sigma"]="\207\131",["sigmaf"]="\207\130",["sigmav"]="\207\130",["sim"]="\226\136\188",
["simdot"]="\226\169\170",["sime"]="\226\137\131",["simeq"]="\226\137\131",["simg"]="\226\170\158",["simgE"]="\226\170\160",["siml"]="\226\170\157",["simlE"]="\226\170\159",["simne"]="\226\137\134",["simplus"]="\226\168\164",["simrarr"]="\226\165\178",
["slarr"]="\226\134\144",["smallsetminus"]="\226\136\150",["smashp"]="\226\168\179",["smeparsl"]="\226\167\164",["smid"]="\226\136\163",["smile"]="\226\140\163",["smt"]="\226\170\170",["smte"]="\226\170\172",["smtes"]="\226\170\172\239\184\128",["softcy"]="\209\140",
["sol"]="/",["solb"]="\226\167\132",["solbar"]="\226\140\191",["sopf"]="\240\157\149\164",["spades"]="\226\153\160",["spadesuit"]="\226\153\160",["spar"]="\226\136\165",["sqcap"]="\226\138\147",["sqcaps"]="\226\138\147\239\184\128",["sqcup"]="\226\138\148",
["sqcups"]="\226\138\148\239\184\128",["sqsub"]="\226\138\143",["sqsube"]="\226\138\145",["sqsubset"]="\226\138\143",["sqsubseteq"]="\226\138\145",["sqsup"]="\226\138\144",["sqsupe"]="\226\138\146",["sqsupset"]="\226\138\144",["sqsupseteq"]="\226\138\146",["squ"]="\226\150\161",
["square"]="\226\150\161",["squarf"]="\226\150\170",["squf"]="\226\150\170",["srarr"]="\226\134\146",["sscr"]="\240\157\147\136",["ssetmn"]="\226\136\150",["ssmile"]="\226\140\163",["sstarf"]="\226\139\134",["star"]="\226\152\134",["starf"]="\226\152\133",
["straightepsilon"]="\207\181",["straightphi"]="\207\149",["strns"]="\194\175",["sub"]="\226\138\130",["subE"]="\226\171\133",["subdot"]="\226\170\189",["sube"]="\226\138\134",["subedot"]="\226\171\131",["submult"]="\226\171\129",["subnE"]="\226\171\139",
["subne"]="\226\138\138",["subplus"]="\226\170\191",["subrarr"]="\226\165\185",["subset"]="\226\138\130",["subseteq"]="\226\138\134",["subseteqq"]="\226\171\133",["subsetneq"]="\226\138\138",["subsetneqq"]="\226\171\139",["subsim"]="\226\171\135",["subsub"]="\226\171\149",
["subsup"]="\226\171\147",["succ"]="\226\137\187",["succapprox"]="\226\170\184",["succcurlyeq"]="\226\137\189",["succeq"]="\226\170\176",["succnapprox"]="\226\170\186",["succneqq"]="\226\170\182",["succnsim"]="\226\139\169",["succsim"]="\226\137\191",["sum"]="\226\136\145",
["sung"]="\226\153\170",["sup"]="\226\138\131",["sup1"]="\194\185",["sup2"]="\194\178",["sup3"]="\194\179",["supE"]="\226\171\134",["supdot"]="\226\170\190",["supdsub"]="\226\171\152",["supe"]="\226\138\135",["supedot"]="\226\171\132",
["suphsol"]="\226\159\137",["suphsub"]="\226\171\151",["suplarr"]="\226\165\187",["supmult"]="\226\171\130",["supnE"]="\226\171\140",["supne"]="\226\138\139",["supplus"]="\226\171\128",["supset"]="\226\138\131",["supseteq"]="\226\138\135",["supseteqq"]="\226\171\134",
["supsetneq"]="\226\138\139",["supsetneqq"]="\226\171\140",["supsim"]="\226\171\136",["supsub"]="\226\171\148",["supsup"]="\226\171\150",["swArr"]="\226\135\153",["swarhk"]="\226\164\166",["swarr"]="\226\134\153",["swarrow"]="\226\134\153",["swnwar"]="\226\164\170",
["szlig"]="\195\159",["target"]="\226\140\150",["tau"]="\207\132",["tbrk"]="\226\142\180",["tcaron"]="\197\165",["tcedil"]="\197\163",["tcy"]="\209\130",["tdot"]="\226\131\155",["telrec"]="\226\140\149",["tfr"]="\240\157\148\177",
["there4"]="\226\136\180",["therefore"]="\226\136\180",["theta"]="\206\184",["thetasym"]="\207\145",["thetav"]="\207\145",["thickapprox"]="\226\137\136",["thicksim"]="\226\136\188",["thinsp"]="\226\128\137",["thkap"]="\226\137\136",["thksim"]="\226\136\188",
["thorn"]="\195\190",["tilde"]="\203\156",["times"]="\195\151",["timesb"]="\226\138\160",["timesbar"]="\226\168\177",["timesd"]="\226\168\176",["tint"]="\226\136\173",["toea"]="\226\164\168",["top"]="\226\138\164",["topbot"]="\226\140\182",
["topcir"]="\226\171\177",["topf"]="\240\157\149\165",["topfork"]="\226\171\154",["tosa"]="\226\164\169",["tprime"]="\226\128\180",["trade"]="\226\132\162",["triangle"]="\226\150\181",["triangledown"]="\226\150\191",["triangleleft"]="\226\151\131",["trianglelefteq"]="\226\138\180",
["triangleq"]="\226\137\156",["triangleright"]="\226\150\185",["trianglerighteq"]="\226\138\181",["tridot"]="\226\151\172",["trie"]="\226\137\156",["triminus"]="\226\168\186",["triplus"]="\226\168\185",["trisb"]="\226\167\141",["tritime"]="\226\168\187",["trpezium"]="\226\143\162",
["tscr"]="\240\157\147\137",["tscy"]="\209\134",["tshcy"]="\209\155",["tstrok"]="\197\167",["twixt"]="\226\137\172",["twoheadleftarrow"]="\226\134\158",["twoheadrightarrow"]="\226\134\160",["uArr"]="\226\135\145",["uHar"]="\226\165\163",["uacute"]="\195\186",
["uarr"]="\226\134\145",["ubrcy"]="\209\158",["ubreve"]="\197\173",["ucirc"]="\195\187",["ucy"]="\209\131",["udarr"]="\226\135\133",["udblac"]="\197\177",["udhar"]="\226\165\174",["ufisht"]="\226\165\190",["ufr"]="\240\157\148\178",
["ugrave"]="\195\185",["uharl"]="\226\134\191",["uharr"]="\226\134\190",["uhblk"]="\226\150\128",["ulcorn"]="\226\140\156",["ulcorner"]="\226\140\156",["ulcrop"]="\226\140\143",["ultri"]="\226\151\184",["umacr"]="\197\171",["uml"]="\194\168",
["uogon"]="\197\179",["uopf"]="\240\157\149\166",["uparrow"]="\226\134\145",["updownarrow"]="\226\134\149",["upharpoonleft"]="\226\134\191",["upharpoonright"]="\226\134\190",["uplus"]="\226\138\142",["upsi"]="\207\133",["upsih"]="\207\146",["upsilon"]="\207\133",
["upuparrows"]="\226\135\136",["urcorn"]="\226\140\157",["urcorner"]="\226\140\157",["urcrop"]="\226\140\142",["uring"]="\197\175",["urtri"]="\226\151\185",["uscr"]="\240\157\147\138",["utdot"]="\226\139\176",["utilde"]="\197\169",["utri"]="\226\150\181",
["utrif"]="\226\150\180",["uuarr"]="\226\135\136",["uuml"]="\195\188",["uwangle"]="\226\166\167",["vArr"]="\226\135\149",["vBar"]="\226\171\168",["vBarv"]="\226\171\169",["vDash"]="\226\138\168",["vangrt"]="\226\166\156",["varepsilon"]="\207\181",
["varkappa"]="\207\176",["varnothing"]="\226\136\133",["varphi"]="\207\149",["varpi"]="\207\150",["varpropto"]="\226\136\157",["varr"]="\226\134\149",["varrho"]="\207\177",["varsigma"]="\207\130",["varsubsetneq"]="\226\138\138\239\184\128",["varsubsetneqq"]="\226\171\139\239\184\128",
["varsupsetneq"]="\226\138\139\239\184\128",["varsupsetneqq"]="\226\171\140\239\184\128",["vartheta"]="\207\145",["vartriangleleft"]="\226\138\178",["vartriangleright"]="\226\138\179",["vcy"]="\208\178",["vdash"]="\226\138\162",["vee"]="\226\136\168",["veebar"]="\226\138\187",["veeeq"]="\226\137\154",
["vellip"]="\226\139\174",["verbar"]="|",["vert"]="|",["vfr"]="\240\157\148\179",["vltri"]="\226\138\178",["vnsub"]="\226\138\130\226\131\146",["vnsup"]="\226\138\131\226\131\146",["vopf"]="\240\157\149\167",["vprop"]="\226\136\157",["vrtri"]="\226\138\179",
["vscr"]="\240\157\147\139",["vsubnE"]="\226\171\139\239\184\128",["vsubne"]="\226\138\138\239\184\128",["vsupnE"]="\226\171\140\239\184\128",["vsupne"]="\226\138\139\239\184\128",["vzigzag"]="\226\166\154",["wcirc"]="\197\181",["wedbar"]="\226\169\159",["wedge"]="\226\136\167",["wedgeq"]="\226\137\153",
["weierp"]="\226\132\152",["wfr"]="\240\157\148\180",["wopf"]="\240\157\149\168",["wp"]="\226\132\152",["wr"]="\226\137\128",["wreath"]="\226\137\128",["wscr"]="\240\157\147\140",["xcap"]="\226\139\130",["xcirc"]="\226\151\175",["xcup"]="\226\139\131",
["xdtri"]="\226\150\189",["xfr"]="\240\157\148\181",["xhArr"]="\226\159\186",["xharr"]="\226\159\183",["xi"]="\206\190",["xlArr"]="\226\159\184",["xlarr"]="\226\159\181",["xmap"]="\226\159\188",["xnis"]="\226\139\187",["xodot"]="\226\168\128",
["xopf"]="\240\157\149\169",["xoplus"]="\226\168\129",["xotime"]="\226\168\130",["xrArr"]="\226\159\185",["xrarr"]="\226\159\182",["xscr"]="\240\157\147\141",["xsqcup"]="\226\168\134",["xuplus"]="\226\168\132",["xutri"]="\226\150\179",["xvee"]="\226\139\129",
["xwedge"]="\226\139\128",["yacute"]="\195\189",["yacy"]="\209\143",["ycirc"]="\197\183",["ycy"]="\209\139",["yen"]="\194\165",["yfr"]="\240\157\148\182",["yicy"]="\209\151",["yopf"]="\240\157\149\170",["yscr"]="\240\157\147\142",
["yucy"]="\209\142",["yuml"]="\195\191",["zacute"]="\197\186",["zcaron"]="\197\190",["zcy"]="\208\183",["zdot"]="\197\188",["zeetrf"]="\226\132\168",["zeta"]="\206\182",["zfr"]="\240\157\148\183",["zhcy"]="\208\182",
["zigrarr"]="\226\135\157",["zopf"]="\240\157\149\171",["zscr"]="\240\157\147\143",["zwj"]="\226\128\141",["zwnj"]="\226\128\140"
}

local function encode_utf8(cp)
  if cp < 0x80 then return string.char(cp) end
  if cp < 0x800 then
    return string.char(0xC0 + math.floor(cp / 0x40), 0x80 + (cp % 0x40))
  elseif cp < 0x10000 then
    return string.char(0xE0 + math.floor(cp / 0x1000), 0x80 + (math.floor(cp / 0x40) % 0x40), 0x80 + (cp % 0x40))
  else
    return string.char(0xF0 + math.floor(cp / 0x40000), 0x80 + (math.floor(cp / 0x1000) % 0x40),
      0x80 + (math.floor(cp / 0x40) % 0x40), 0x80 + (cp % 0x40))
  end
end

decode_entity = function(body)
  if body:sub(1, 1) == "#" then
    local hex = body:match("^#[xX](%x+)$")
    local dec = body:match("^#(%d+)$")
    if not hex and not dec then return nil end
    local cp = tonumber(hex or dec, hex and 16 or 10)
    if not cp or cp > 0x10FFFF then return nil end
    if cp == 0 or (cp >= 0xD800 and cp <= 0xDFFF) then return "\239\191\189" end
    return encode_utf8(cp)
  end
  return ENTITIES[body]
end

local function is_ascii_punct(c)
  return c ~= "" and c:match("^[!\"#$%%&'()*+,%-%./:;<=>?@%[\\%]^_`{|}~]$") ~= nil
end

local function is_md_space(c)
  if c == "" then return true end
  if c:match("^[ \t\n\r\v\f]$") then return true end
  return c == "\194\160" or c == "\226\128\128" or c == "\226\128\129" or c == "\226\128\130"
    or c == "\226\128\131" or c == "\226\128\132" or c == "\226\128\133"
    or c == "\226\128\134" or c == "\226\128\135" or c == "\226\128\168"
    or c == "\226\128\169" or c == "\226\128\175" or c == "\226\129\159"
    or c == "\227\128\128"
end

local function is_unicode_punct(c)
  if c == "" then return false end
  local b = c:byte()
  if b < 128 then return is_ascii_punct(c) end
  return c == "\226\128\156" or c == "\226\128\157" or c == "\226\128\148" or c == "\226\128\147"
    or c == "\226\128\166" or c == "\194\171" or c == "\194\187" or c == "\226\128\152" or c == "\226\128\153"
    or c == "\194\163" or c == "\226\130\172" or c == "\194\165" or c == "\194\167"
    or c == "\194\169" or c == "\194\174" or c == "\226\132\162"
end

local function char_at(text, off, n)
  if off < 0 or off >= n then return "" end
  return string.sub(text, off + 1, off + 1)
end

local function prev_char(text, off)
  if off <= 0 then return "" end
  local b = string.byte(text, off)
  if b < 128 then return string.sub(text, off, off) end
  local s = off
  while s > 1 do
    local cur = string.byte(text, s)
    if cur < 0x80 or cur >= 0xC0 then break end
    local prev = string.byte(text, s - 1)
    if prev < 0x80 then break end
    s = s - 1
  end
  return string.sub(text, s, off)
end

local function next_char(text, off, n)
  if off >= n then return "" end
  local b = string.byte(text, off + 1)
  local len = 1
  if b >= 0xF0 then len = 4 elseif b >= 0xE0 then len = 3 elseif b >= 0xC0 then len = 2 end
  return string.sub(text, off + 1, math.min(n, off + len))
end

-- Builds the virtual inline string and boundary map for a block node.
local function inline_source(tree, node)
  local sec = node._section
  local text = sec and sec.text or tree.text
  local cs, ce
  if node.kind == "heading" then cs, ce = node.title_start, node.title_finish
  elseif node.kind == "paragraph" then cs, ce = node.content_start, node.content_end
  elseif node.kind == "table_cell" then cs, ce = node.content_start, node.content_end
  else return nil end
  if ce <= cs then return { text = "", map = { [0] = cs, [1] = cs } } end
  if node._lines then
    local parts, starts = {}, {}
    local vpos = 0
    local map = {}
    for k, li in ipairs(node._lines) do
      if k > 1 then
        parts[#parts + 1] = "\n"
        local above = node._lines[k - 1]
        map[vpos] = above.newline_abs or above.abs_end
        vpos = vpos + 1
      end
      local seg = text:sub(li.abs_start + 1, li.abs_end)
      parts[#parts + 1] = seg
      for b = 0, #seg - 1 do
        map[vpos + b] = li.abs_start + b
      end
      vpos = vpos + #seg
    end
    map[vpos] = node._lines[#node._lines].abs_end
    return { text = table.concat(parts), map = map, boundary = vpos + 1 }
  end
  local seg = text:sub(cs + 1, ce)
  local map = {}
  for b = 0, #seg do map[b] = cs + b end
  return { text = seg, map = map, boundary = #seg + 1 }
end

function M.inline(tree, node)
  local version = tree._link_version
  if node._inline and node._inline_version == version then return node._inline end
  local src = inline_source(tree, node)
  if not src then return nil end
  local defs
  if tree.link_defs then defs = tree:link_defs() else defs = tree._link_defs or {} end
  local root = M.inline_string(src, defs)
  node._inline = root
  node._inline_version = tree._link_version
  return root
end

function M.inline_string(src, defs)
  local text = src.text
  local map = src.map
  local n = #text
  local function abs(v) return map[v] or map[n] or 0 end
  local roott = { kind = "root", start = abs(0), finish = abs(n), children = {} }

  local function ch(off) return char_at(text, off, n) end
  local function sub(s, e) return string.sub(text, s + 1, e) end

  local function match_inline_html(at, stop)
    local s = string.sub(text, at + 1, stop)
    local comment = nil
    if s:sub(1, 5) == "<!-->" then comment = "<!-->"
    elseif s:sub(1, 6) == "<!--->" then comment = "<!--->"
    elseif s:sub(1, 4) == "<!--" then
      local ce = s:find("-->", 5, true)
      if ce then comment = s:sub(1, ce + 2) end
    end
    local m = comment or s:match("^<%?.-%?>") or s:match("^<!%[CDATA%[.-%]%]>")
      or s:match("^<![A-Z][^>]*>") or s:match("^</[A-Za-z][A-Za-z0-9-]*%s*>")
    if m then return at + #m end
    local name = s:match("^<([A-Za-z][A-Za-z0-9-]*)")
    if not name then return nil end
    local i = 2 + #name
    local function c() return s:sub(i, i) end
    if c() == ">" then return at + i end
    if c() == "/" and s:sub(i + 1, i + 1) == ">" then return at + i + 1 end
    if not (c() == " " or c() == "\t" or c() == "\n") then return nil end
    while i <= #s do
      local cch = c()
      if cch == " " or cch == "\t" or cch == "\n" then
        i = i + 1
      elseif cch == ">" then
        return at + i
      elseif cch == "/" and s:sub(i + 1, i + 1) == ">" then
        return at + i + 1
      else
        local attr = s:match("^[A-Za-z_:][A-Za-z0-9_.:-]*", i)
        if not attr then return nil end
        i = i + #attr
        while i <= #s and (c() == " " or c() == "\t" or c() == "\n") do i = i + 1 end
        if c() == "=" then
          i = i + 1
          while i <= #s and (c() == " " or c() == "\t" or c() == "\n") do i = i + 1 end
          local q = c()
          if q == '"' or q == "'" then
            local close = s:find(q, i + 1, true)
            if not close then return nil end
            i = close + 1
          else
            local val = s:match("^[^%s'\"=<>`]+", i)
            if not val then return nil end
            i = i + #val
          end
          local nx = c()
          if not (nx == "" or nx == " " or nx == "\t" or nx == "\n" or nx == ">"
              or (nx == "/" and s:sub(i + 1, i + 1) == ">")) then
            return nil
          end
        end
      end
    end
    return nil
  end

  local function parse_range(s, e, inside_link)
    local toks = {}
    local function emit_text(a, b, val)
      if b <= a then return end
      val = val or sub(a, b)
      local last = toks[#toks]
      if last and last.kind == "text" and last.vfinish == a then
        last.vfinish = b
        last.value = last.value .. val
      else
        toks[#toks + 1] = { kind = "text", vstart = a, vfinish = b, value = val }
      end
    end

    local function parse_link(start, is_image)
      -- start at '['
      local depth = 0
      local j = start + 1
      local close
      while j < e do
        local c = ch(j)
        if c == "\\" then j = j + 2
        elseif c == "`" then
          local run = string.match(text, "^(`+)", j + 1)
          local len = #run
          local found
          local search = j + len
          while search < e do
            local idx = string.find(text, string.rep("`", len), search + 1, true)
            if not idx then break end
            local s0 = idx - 1
            local before = s0 > 0 and ch(s0 - 1) or ""
            local after = s0 + len < e and ch(s0 + len) or ""
            if before ~= "`" and after ~= "`" then found = s0 + len break end
            search = s0 + 1
          end
          if found then j = found else j = j + len end
        elseif c == "<" then
          local auto = string.match(text, "^<([^<>\n]+)>", j + 1)
          if auto and (auto:match("^[A-Za-z][A-Za-z0-9+.-]+:[^ \t\n<>]*$")
              or auto:match("^[A-Za-z0-9.!#$%%&'*+/=?^_`{|}~-]+@[A-Za-z0-9.-]+%.[A-Za-z]+$")) then
            j = j + 2 + #auto
          else
            local hend = match_inline_html(j, e)
            if hend then j = hend else j = j + 1 end
          end
        elseif c == "\\" then
          j = j + 2
        elseif c == "[" then depth = depth + 1
          j = j + 1
        elseif c == "]" then
          if depth == 0 then close = j break end
          depth = depth - 1
          j = j + 1
        else
          j = j + 1
        end
      end
      if not close then return nil end
      local label = sub(start + 1, close)
      local after = close + 1
      local dest, title, finish
      local function parse_dest(off)
        local i = off
        while i < e and ch(i):match("[ \t\n]") do i = i + 1 end
        local d
        if ch(i) == ")" then return "", nil, i + 1 end
        if ch(i) == "<" then
          local k = i + 1
          while k < e and ch(k) ~= ">" and ch(k) ~= "\n" do
            if ch(k) == "\\" then k = k + 1 end
            k = k + 1
          end
          if ch(k) ~= ">" then return nil end
          d = sub(i + 1, k)
          i = k + 1
        else
          local dep = 0
          local k = i
          while k < e do
            local c = ch(k)
            if c == "\\" then k = k + 1
            elseif c:match("[ \t\n]") then break
            elseif c == "(" then dep = dep + 1
            elseif c == ")" then
              if dep == 0 then break end
              dep = dep - 1
            end
            k = k + 1
          end
          if k == i then return nil end
          d = sub(i, k)
          i = k
        end
        d = d:gsub("\\([!\"#$%%&'()*+,%-%./:;<=>?@%[\\%]^_`{|}~])", "%1"):gsub("&([A-Za-z0-9#]+);", function(body)
          return decode_entity(body) or ("&" .. body .. ";")
        end)
        local save = i
        while i < e and ch(i):match("[ \t\n]") do i = i + 1 end
        local ttl
        local q = ch(i)
        if q == '"' or q == "'" or q == "(" then
          local close_q = q == "(" and ")" or q
          local k = i + 1
          local buf = {}
          local ok = false
          while k < e do
            local c = ch(k)
            if c == "\\" and k + 1 < e then
              buf[#buf + 1] = sub(k + 1, k + 2)
              k = k + 2
            elseif c == close_q then
              ok = true
              k = k + 1
              break
            else
              buf[#buf + 1] = c
              k = k + 1
            end
          end
          if ok then
            ttl = table.concat(buf):gsub("&([A-Za-z0-9#]+);", function(body)
              return decode_entity(body) or ("&" .. body .. ";")
            end)
            i = k
          else
            i = save
          end
        else
          i = save
        end
        while i < e and ch(i):match("[ \t\n]") do i = i + 1 end
        if ch(i) ~= ")" then return nil end
        return d, ttl, i + 1
      end
      local ref_label
      if ch(after) == "(" then
        local d, t, f = parse_dest(after + 1)
        if d then
          dest, title, finish = d, t, f
        else
            local def = defs[norm_label(label)]
          if not def then return nil end
          dest, title = def.dest, def.title
          finish = close + 1
        end
      elseif ch(after) == "[" then
        local k = after + 1
        local close2
        while k < e do
          if ch(k) == "\\" then k = k + 2
          elseif ch(k) == "]" then close2 = k break
          else k = k + 1 end
        end
        if not close2 then return nil end
        local ref = sub(after + 1, close2)
        ref_label = ref == "" and label or ref
        local def = defs[norm_label(ref_label)]
        if not def then return nil end
        dest, title = def.dest, def.title
        finish = close2 + 1
      else
        local def = defs[norm_label(label)]
        if not def then return nil end
        dest, title = def.dest, def.title
        finish = close + 1
      end
      local kind = is_image and "image" or "link"
      local children = parse_range(start + 1, close, false)
      if kind == "link" then
        local function contains_link(nodes)
          for _, nd in ipairs(nodes) do
            if nd.kind == "link" or nd.kind == "url" then return true end
            if nd.children and contains_link(nd.children) then return true end
          end
          return false
        end
        if contains_link(children) then return nil end
      end
      local nd = { kind = kind, vstart = is_image and (start - 1) or start, vfinish = finish,
        target = dest, title = title, children = children,
        link_kind = dest:match("^https?://") and "https" or dest:match("^mailto:") and "mailto" or "url" }
      if is_image then nd.description = label end
      return nd
    end

    local i = s
    while i < e do
      local c = ch(i)
      if c == "\\" then
        local nx = ch(i + 1)
        if nx == "\n" then
          toks[#toks + 1] = { kind = "line_break", vstart = i, vfinish = i + 2 }
          i = i + 2
        elseif is_ascii_punct(nx) then
          toks[#toks + 1] = { kind = "text", vstart = i, vfinish = i + 2, value = nx }
          i = i + 2
        else
          emit_text(i, i + 1)
          i = i + 1
        end
      elseif c == "`" then
        local run = string.match(text, "^(`+)", i + 1)
        local len = #run
        local search = i + len
        local found
        while search < e do
          local idx = string.find(text, string.rep("`", len), search + 1, true)
          if not idx then break end
          local s0 = idx - 1
          local before = s0 > 0 and ch(s0 - 1) or ""
          local after = s0 + len < e and ch(s0 + len) or ""
          if before ~= "`" and after ~= "`" then found = s0 break end
          search = s0 + 1
        end
        if found then
          local val = sub(i + len, found)
          val = val:gsub("[\r\n]", " ")
          if #val >= 2 and val:sub(1, 1) == " " and val:sub(-1) == " " and val:match("%S") then
            val = val:sub(2, -2)
          end
          toks[#toks + 1] = { kind = "code", vstart = i, vfinish = found + len, value = val }
          i = found + len
        else
          emit_text(i, i + len)
          i = i + len
        end
      elseif c == "<" then
        local rest = string.match(text, "^<([^<>\n]+)>", i + 1)
        local consumed
        if rest then
          local is_scheme = rest:match("^[A-Za-z][A-Za-z0-9+.-]+:[^ \t\n<>]*$")
          local is_email = rest:match("^[A-Za-z0-9.!#$%%&'*+/=?^_`{|}~-]+@[A-Za-z0-9.-]+%.[A-Za-z]+$")
          if is_scheme or is_email then
            local finish = i + 2 + #rest
            local target = is_email and ("mailto:" .. rest) or rest
            toks[#toks + 1] = { kind = "url", vstart = i, vfinish = finish, target = target,
              value = rest, display = rest, link_kind = is_email and "mailto" or "url", autolink = true }
            i = finish
            consumed = true
          end
        end
        if not consumed then
          local hend = match_inline_html(i, e)
          if hend then
            toks[#toks + 1] = { kind = "html", vstart = i, vfinish = hend, value = sub(i, hend) }
            i = hend
          else
            emit_text(i, i + 1)
            i = i + 1
          end
        end
      elseif c == "&" then
        local body = string.match(text, "^&(#?[A-Za-z0-9]+);", i + 1)
        local val = body and decode_entity(body)
        if val then
          toks[#toks + 1] = { kind = "entity", vstart = i, vfinish = i + #body + 2, value = val, name = body }
          i = i + #body + 2
        else
          emit_text(i, i + 1)
          i = i + 1
        end
      elseif c == "!" and ch(i + 1) == "[" then
        local link = parse_link(i + 1, true)
        if link then
          link.vstart = i
          toks[#toks + 1] = link
          i = link.vfinish
        else
          emit_text(i, i + 1)
          i = i + 1
        end
      elseif c == "[" then
        if ch(i + 1) == "^" then
          local label = string.match(text, "^%[%^([^%]]+)%]", i + 1)
          if label then
            local finish = i + 2 + #label + 1
            toks[#toks + 1] = { kind = "footnote_ref", vstart = i, vfinish = finish, label = label }
            i = finish
          else
            emit_text(i, i + 1)
            i = i + 1
          end
        else
          local link
          if not inside_link then link = parse_link(i, false) end
          if link then
            toks[#toks + 1] = link
            i = link.vfinish
          else
            emit_text(i, i + 1)
            i = i + 1
          end
        end
      elseif c == "~" then
        local run = string.match(text, "^~+", i + 1)
        local len = #run
        if len >= 2 then
          local before = prev_char(text, i)
          local after = next_char(text, i + len, e)
          local left = not (after == "" or after:match("%s"))
          local right = not (before == "" or before:match("%s"))
          toks[#toks + 1] = { kind = "delim", char = "~", count = len, orig = len,
            vstart = i, vfinish = i + len, can_open = left, can_close = right }
        else
          emit_text(i, i + 1)
        end
        i = i + len
      elseif c == "*" or c == "_" then
        local run = string.match(text, c == "*" and "^%*+" or "^_+", i + 1)
        local len = #run
        local before = prev_char(text, i)
        local after = next_char(text, i + len, e)
        local before_space = is_md_space(before)
        local after_space = is_md_space(after)
        local before_punct = is_unicode_punct(before)
        local after_punct = is_unicode_punct(after)
        local left = (not after_space) and (not after_punct or before_space or before_punct)
        local right = (not before_space) and (not before_punct or after_space or after_punct)
        local can_open, can_close
        if c == "*" then
          can_open, can_close = left, right
        else
          can_open = left and ((not right) or before_punct)
          can_close = right and ((not left) or after_punct)
        end
        toks[#toks + 1] = { kind = "delim", char = c, count = len, orig = len,
          vstart = i, vfinish = i + len, can_open = can_open, can_close = can_close }
        i = i + len
      elseif c == "\n" then
        local last = toks[#toks]
        local trailing
        if last and last.kind == "text" then
          trailing = last.value:match("[ \t]+$")
          if trailing then
            last.value = last.value:sub(1, -#trailing - 1)
            last.vfinish = last.vfinish - #trailing
            if last.value == "" then table.remove(toks) end
          end
        end
        local j = i + 1
        while j < e and (ch(j) == " " or ch(j) == "\t") do j = j + 1 end
        if trailing and #trailing >= 2 and j < e then
          toks[#toks + 1] = { kind = "line_break", vstart = i, vfinish = i + 1 }
          i = j
          goto continue
        end
        emit_text(i, i + 1, "\n")
        i = j
      elseif c == "h" or c == "w" or c == "H" or c == "W" then
        local ok_before = i == s or ch(i - 1):match("[%s%(%[{]") ~= nil
        if ok_before then
          local bpos = i - 1
          while bpos >= s and ch(bpos):match("[ \t]") do bpos = bpos - 1 end
          if bpos >= s and ch(bpos) == "<" then ok_before = false end
        end
        local word = ok_before and string.match(text, "^(https?://[^%s<]+)", i + 1) or nil
        if not word and ok_before then word = string.match(text, "^(www%.[^%s<]+)", i + 1) end
        if word then
          local finish = inline.trim_url(text, i, math.min(e, i + #word))
          local val = sub(i, finish)
          if val:match("%.") then
            -- do not include a trailing entity or unmatched punctuation (trim_url handles)
            local target = val:match("^www%.") and ("http://" .. val) or val
            toks[#toks + 1] = { kind = "url", vstart = i, vfinish = finish, target = target,
              value = val, display = val, link_kind = "url", autolink = true }
            i = finish
            goto continue
          end
        end
        if ok_before then
          local email = string.match(text, "^([A-Za-z0-9._%+%-]+@[A-Za-z0-9.-]+%.[A-Za-z]+)", i + 1)
          if email then
            local finish = i + #email
            toks[#toks + 1] = { kind = "url", vstart = i, vfinish = finish,
              target = "mailto:" .. email, value = email, display = email, link_kind = "mailto", autolink = true }
            i = finish
            goto continue
          end
        end
        emit_text(i, i + 1)
        i = i + 1
      else
        local j = i + 1
        while j < e do
          local x = ch(j)
          if x == "\\" or x == "`" or x == "*" or x == "_" or x == "~" or x == "[" or x == "!" or x == "<" or x == "&" or x == "\n"
            or x == "h" or x == "H" or x == "w" or x == "W" then break end
          j = j + 1
        end
        emit_text(i, j)
        i = j
      end
      ::continue::
    end
    local lt = toks[#toks]
    if lt and lt.kind == "text" then
      local tr = lt.value:match("[ \t]+$")
      if tr then
        lt.value = lt.value:sub(1, -#tr - 1)
        lt.vfinish = lt.vfinish - #tr
        if lt.value == "" then table.remove(toks) end
      end
    end

    -- emphasis and strike matching
    local function resolve(toklist)
      local changed = true
      while changed do
        changed = false
        for ci = 1, #toklist do
          local cl = toklist[ci]
          if cl.kind == "delim" and cl.can_close and cl.count > 0 then
            for oi = ci - 1, 1, -1 do
              local op = toklist[oi]
              if op.kind == "delim" and op.can_open and op.char == cl.char and op.count > 0 then
                local bad = false
                if cl.char ~= "~" then
                  local both = (op.can_close or cl.can_open)
                  bad = both and ((op.orig + cl.orig) % 3 == 0) and not (op.orig % 3 == 0 and cl.orig % 3 == 0)
                end
                if not bad then
                  local use
                  if cl.char == "~" then
                    if op.count < 2 or cl.count < 2 then use = 0 else use = 2 end
                  else
                    use = (op.count >= 2 and cl.count >= 2) and 2 or 1
                  end
                  if use > 0 then
                    local kind = cl.char == "~" and "strike" or (use == 2 and "bold" or "italic")
                    local open_start = op.vstart + (op.count - use)
                    local close_end = cl.vstart + use
                    local children = {}
                    for z = oi + 1, ci - 1 do
                      local nd = toklist[z]
                      if nd.kind == "delim" then
                        if nd.count > 0 then
                          children[#children + 1] = { kind = "text", vstart = nd.vstart, vfinish = nd.vstart + nd.count,
                            value = string.rep(nd.char, nd.count) }
                        end
                      else
                        children[#children + 1] = nd
                      end
                    end
                    local emph = { kind = kind, vstart = open_start, vfinish = close_end, children = children }
                    local newtoks = {}
                    for z = 1, oi - 1 do newtoks[#newtoks + 1] = toklist[z] end
                    local oprem = op.count - use
                    if oprem > 0 then
                      newtoks[#newtoks + 1] = { kind = "delim", char = op.char, count = oprem, orig = op.orig,
                        vstart = op.vstart, vfinish = open_start, can_open = op.can_open, can_close = op.can_close }
                    end
                    newtoks[#newtoks + 1] = emph
                    local clrem = cl.count - use
                    if clrem > 0 then
                      newtoks[#newtoks + 1] = { kind = "delim", char = cl.char, count = clrem, orig = cl.orig,
                        vstart = close_end, vfinish = cl.vfinish, can_open = cl.can_open, can_close = cl.can_close }
                    end
                    for z = ci + 1, #toklist do newtoks[#newtoks + 1] = toklist[z] end
                    toklist = newtoks
                    changed = true
                    break
                  end
                end
              end
            end
            if changed then break end
          end
        end
      end
      local result = {}
      for _, t in ipairs(toklist) do
        if t.kind == "delim" then
          if t.count > 0 then
            result[#result + 1] = { kind = "text", vstart = t.vstart, vfinish = t.vstart + t.count,
              value = string.rep(t.char, t.count) }
          end
        else
          result[#result + 1] = t
        end
      end
      return result
    end
    return resolve(toks)
  end

  local function finalize(nodes)
    local out = {}
    for _, nd in ipairs(nodes) do
      if nd.vstart then
        nd.start = abs(nd.vstart)
        nd.finish = abs(nd.vfinish)
        nd.vstart, nd.vfinish = nil, nil
      end
      if nd.children then nd.children = finalize(nd.children) end
      out[#out + 1] = nd
    end
    return out
  end
  roott.children = finalize(parse_range(0, n, false))
  return roott
end

return M
