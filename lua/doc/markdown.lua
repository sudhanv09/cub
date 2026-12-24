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

local function build_parser(text)
  local lines, starts = inline.split_lines(text)
  local p = { text = text, lines = lines, starts = starts, n = #lines, blocks = {},
    link_defs = {}, footnotes = {}, marks = {} }
  for i = 1, #lines do
    local l = lines[i]
    local exp, map = expand_line(l.text)
    l.exp, l.map = exp, map
  end
  return p
end

local function vtext(p, v)
  local l = p.lines[v.li]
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
  local l = p.lines[li]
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
  return s
end

-- View helpers that create a single-line range covering stripped content.
local function line_view(p, li) return { li = li, c1 = 0, c2 = #p.lines[li].exp } end

local function is_blank_line(p, li)
  return p.lines[li].exp:match("^ *$") ~= nil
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
  if ch() == "/" then i = i + 1 end
  local name = s:match("^[A-Za-z][A-Za-z0-9-]*", i)
  if not name then return false end
  i = i + #name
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
      end
      ::continue_loop::
    else
      return false
    end
  end
  return false
end

local function html_block_start(p, v)
  local ind, t = vindent(p, v)
  if ind > 3 then return nil end
  local rest = t:sub(ind + 1)
  local low = rest:lower()
  local prefix, tag = low:match("^(</?)([a-z][a-z0-9]*)")
  if tag then
    local after = rest:sub(#prefix + #tag + 1)
    local valid_after = after == "" or after:match("^[%s>]") ~= nil or after:match("^/%s*>") ~= nil
    if prefix == "<" and HTML_BLOCK_1[tag] and valid_after then return 1 end
    if HTML_BLOCK_6[tag] and valid_after then return 6 end
  end
  if low:match("^<!%-%-") then return 2 end
  if low:match("^<%?") then return 3 end
  if rest:match("^<![A-Z]") then return 4 end
  if rest:match("^<!%[CDATA%[") then return 5 end
  -- type 7: a complete open or closing tag alone on the line
  if complete_tag(rest:gsub("%s+$", "")) then return 7 end
  return nil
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

local parse_blocks

local function parse_table(p, views, i, parent)
  -- header row at views[i], delimiter at views[i+1]
  local function split_row(v)
    local t = vtext(p, v)
    local cells = {}
    local s = t
    local trimmed = s:match("^ *|?(.*)|? *$") or s
    local cstart = #t - #trimmed
    -- walk chars splitting on unescaped |
    local cur_start = nil
    local pos = 1
    local bars = {}
    -- find unescaped pipes positions (1-based in t)
    local esc = false
    for k = 1, #t do
      local ch = t:sub(k, k)
      if esc then esc = false
      elseif ch == "\\" then esc = true
      elseif ch == "|" then bars[#bars + 1] = k end
    end
    -- skip leading pipe at indentation start
    local first = bars[1]
    local content_start = first and (first + 1) or 1
    local last = bars[#bars]
    local content_end = (last and last > first) and (last - 1) or #t
    local prev = content_start
    local bounds = {}
    for bi = 1, #bars do
      local b = bars[bi]
      if bi == 1 and t:sub(1, b - 1):match("^ *$") then
        prev = b + 1
      elseif bi == #bars and t:sub(b + 1, #t):match("^ *$") then
        bounds[#bounds + 1] = { prev, b - 1 }
      else
        bounds[#bounds + 1] = { prev, b - 1 }
        prev = b + 1
      end
    end
    if #bounds == 0 then bounds[1] = { 1, #t } end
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
  local delim_v = views[i + 1]
  local delim_text = vtext(p, delim_v)
  local d_trim = delim_text:match("^ *(.-) *$")
  local align = {}
  local dcells = {}
  local d_has_pipe = d_trim:find("|", 1, true) ~= nil
  local ds = d_trim
  if ds:sub(1, 1) == "|" then ds = ds:sub(2) end
  if ds:sub(-1) == "|" then ds = ds:sub(1, -2) end
  if d_has_pipe then
    for cell in (ds .. "|"):gmatch("([^|]*)|") do dcells[#dcells + 1] = cell end
  else
    dcells[1] = ds
  end
  for _, c in ipairs(dcells) do
    local x = c:match("^ *(.*) *$")
    if not x or not x:match("^:?%-+:?$") then return nil end
    local left = x:sub(1, 1) == ":"
    local right = x:sub(-1) == ":"
    align[#align + 1] = (left and right and "center") or (left and "left") or (right and "right") or "none"
  end
  local header_v = views[i]
  local header_cells = split_row(header_v)
  if #header_cells ~= #align then return nil end
  -- header must contain a pipe or delimiter has a pipe (GFM: header row must match delimiter count)
  local header_text = vtext(p, header_v)
  if not header_text:find("|", 1, true) and not delim_text:find("|", 1, true) then return nil end
  if #header_cells ~= #align then return nil end
  local start_abs = view_abs_start(p, header_v)
  local table_node = mk(p, "table", parent, start_abs, 0, header_v.li, header_v.li,
    { rows = {}, align = align })
  local rows = table_node.rows
  local function add_row(v, cells, row_type)
    local row = mk(p, "table_row", table_node, view_abs_start(p, v), view_abs_end(p, v), v.li, v.li,
      { cells = {}, row_type = row_type })
    -- skip leading/trailing pipes for cell absolute ranges
    local t = vtext(p, v)
    local bar_indices = {}
    for k = 1, #t do if t:sub(k, k) == "|" and (k == 1 or t:sub(k - 1, k - 1) ~= "\\") then bar_indices[#bar_indices + 1] = k end end
    for ci, c in ipairs(cells) do
      -- map cell bounds back to column offsets in exp
      local base_col = v.c1
      local lead_pipe = (bar_indices[1] and t:sub(1, bar_indices[1] - 1):match("^ *$")) and 1 or 0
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
    local v = views[j]
    if vblank(p, v) then break end
    local t = vtext(p, v)
    -- a row without a pipe ends the table
    if not t:find("|", 1, true) then break end
    local cells = split_row(v)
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
local function interrupts_paragraph(p, v)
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
  local prefix = s:sub(1, last_off)
  local _, newlines = prefix:gsub("\n", "")
  local line_no = newlines + 1
  if line_no > #lines then return nil end
  local end_view = views[i + line_no - 1]
  local node = mk(p, "link_definition", parent, view_abs_start(p, first), p.lines[end_view.li].finish,
    first.li, end_view.li, { label = label_raw, dest = dest, title = title })
  local nkey = norm_label(decode_md_string(label_raw))
  if not p.link_defs[nkey] then p.link_defs[nkey] = { dest = dest, title = title } end
  return node, i + line_no - 1
end

local function parse_paragraph(p, views, i, parent)
  local lines = {}
  local j = i
  while j <= #views do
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
    local strip = math.min(ind, 4)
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
          t[#t + 1] = string.sub(l.exp, li.c1 + 1, li.c2)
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
    local v = views[i]
    if vblank(p, v) then
      i = i + 1
    else
      local before = #p.blocks
      local node, nxt
      local ind, t = vindent(p, v)
      local rest = t:sub(ind + 1)
      -- front matter only at the very start of the document
      if not opts.no_front and i == 1 and v.li == 1 and rest == "---" then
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
          local para_open = not vblank(p, qviews[#qviews])
          j = j + 1
          while j <= #views do
            local vv = views[j]
            local tt = vtext(p, vv)
            local i2, _ = vindent(p, vv)
            local r2 = tt:sub(i2 + 1)
            if i2 <= 3 and r2:sub(1, 1) == ">" then
              local cc = i2 + 1
              if r2:sub(2, 2) == " " then cc = cc + 1 end
              qviews[#qviews + 1] = { li = vv.li, c1 = vv.c1 + cc, c2 = vv.c2 }
              para_open = not vblank(p, qviews[#qviews])
              last_li = vv.li
              j = j + 1
            elseif not vblank(p, vv) and para_open and not interrupts_paragraph(p, vv) then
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
            { fenced = true, fence = f.ch, fence_len = f.len, info = f.info,
              language = lang or "", arguments = args or "", switches = {}, value = value,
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
                local stripped = { li = nv.li, c1 = nv.c1 + content_col, c2 = nv.c2 }
                item_views[#item_views + 1] = stripped
                last_item_v = nv
                k = k + 1
              else
                -- sibling item or end of list; maybe lazy paragraph continuation
                local mlm = list_marker(p, nv)
                if mlm then break end
                -- lazy continuation only if item ends with an open paragraph
                local lastchild = item_views[#item_views]
                local can_lazy = false
                if #item_views > 0 and not vblank(p, lastchild) and not interrupts_paragraph(p, nv) then
                  -- check if previous content line is paragraphish (not code etc)
                  can_lazy = true
                end
                if can_lazy then
                  item_views[#item_views + 1] = { li = nv.li, c1 = nv.c1, c2 = nv.c2 }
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
            local last_li = last_view.li
            local item = mk(p, "item", list, item_start, p.lines[last_li].finish, vv.li, last_li,
              { bullet = (lm2.ordered and (lm2.bullet .. " ") or (lm2.bullet .. " ")),
                ordered = lm2.ordered == true, counter = lm2.num, checkbox = item_checkbox,
                content_start = view_abs_start(p, item_views[1]), content_end = p.lines[last_li].start + #p.lines[last_li].text })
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

function M.parse(text)
  local p = build_parser(text)
  local views = {}
  for i = 1, p.n do views[i] = line_view(p, i) end
  parse_blocks(p, views, nil, {})
  local tree = { format = "markdown", text = text, blocks = p.blocks, signs = {},
    _line_starts = p.starts, _link_defs = p.link_defs, _footnotes = p.footnotes }
  return tree
end

-- Inline parsing ----------------------------------------------------------

local ENTITIES = {
  amp = "&", lt = "<", gt = ">", quot = '"', apos = "'", nbsp = "\194\160",
  copy = "\194\169", reg = "\194\174", trade = "\226\132\162", mdash = "\226\128\148",
  ndash = "\226\128\147", hellip = "\226\128\166", lsquo = "\226\128\152", rsquo = "\226\128\153",
  ldquo = "\226\128\156", rdquo = "\226\128\157", laquo = "\194\171", raquo = "\194\187",
  times = "\195\151", divide = "\195\183", deg = "\194\176", plusmn = "\194\177", middot = "\194\183",
  bull = "\226\128\162", euro = "\226\130\172", pound = "\194\163", yen = "\194\165", cent = "\194\162",
  sect = "\194\167", para = "\194\182", frac12 = "\194\189", frac14 = "\194\188", frac34 = "\194\190",
  sup2 = "\194\178", sup3 = "\194\179", micro = "\194\181", acute = "\194\180", uml = "\194\168",
  hearts = "\226\153\165", spades = "\226\153\160", clubs = "\226\153\163", diams = "\226\153\166",
  larr = "\226\134\144", rarr = "\226\134\146", uarr = "\226\134\145", darr = "\226\134\147",
  harr = "\226\134\148", infin = "\226\136\158", ne = "\226\137\160", le = "\226\137\164", ge = "\226\137\165",
  minus = "\226\136\146", lowast = "\226\136\151", radic = "\226\136\154", asymp = "\226\137\136",
  equiv = "\226\137\161", sum = "\226\136\145", prod = "\226\136\143", int = "\226\136\171",
  alpha = "\206\177", beta = "\206\178", gamma = "\206\179", delta = "\206\180", pi = "\207\128",
  sigma = "\207\131", omega = "\207\137", Delta = "\206\148", Omega = "\206\169",
  Ouml = "\195\150", ouml = "\195\182", Auml = "\195\132", auml = "\195\164", Uuml = "\195\156",
  uuml = "\195\188", szlig = "\195\159", aelig = "\195\166", AElig = "\195\134",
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
    if not cp or cp == 0 or cp > 0x10FFFF or (cp >= 0xD800 and cp <= 0xDFFF) then return "\239\191\189" end
    return encode_utf8(cp)
  end
  return ENTITIES[body]
end

local function is_ascii_punct(c)
  return c ~= "" and c:match("^[!\"#$%%&'()*+,%-%./:;<=>?@%[\\%]^_`{|}~]$") ~= nil
end

local function is_unicode_punct(c)
  if c == "" then return false end
  local b = c:byte()
  if b < 128 then return is_ascii_punct(c) end
  return c == "\226\128\156" or c == "\226\128\157" or c == "\226\128\148" or c == "\226\128\147"
    or c == "\226\128\166" or c == "\194\171" or c == "\194\187" or c == "\226\128\152" or c == "\226\128\153"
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
    local bb = string.byte(text, s - 1)
    if bb < 0x80 or bb >= 0xC0 then break end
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

local function norm_label(s)
  s = s:gsub("%s+", " "):gsub("^ ", ""):gsub(" $", ""):lower()
  s = s:gsub("\195\159", "ss"):gsub("\225\186\158", "ss")
  return s
end

-- Builds the virtual inline string and boundary map for a block node.
local function inline_source(tree, node)
  local text = tree.text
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
        map[vpos] = li.newline_abs or li.abs_end
        vpos = vpos + 1
      end
      local seg = tree.text:sub(li.abs_start + 1, li.abs_end)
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
  if node._inline then return node._inline end
  local src = inline_source(tree, node)
  if not src then return nil end
  local defs = tree._link_defs or {}
  local root = M.inline_string(src, defs)
  node._inline = root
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
    local m = s:match("^<!%-%-.-%-%->") or s:match("^<%?.-%?>") or s:match("^<!%[CDATA%[.-%]%]>")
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
        if not d then return nil end
        dest, title, finish = d, t, f
      elseif ch(after) == "[" then
        local k = after + 1
        local close2
        while k < e do
          if ch(k) == "]" then close2 = k break end
          k = k + 1
        end
        if not close2 then return nil end
        local ref = sub(after + 1, close2)
        ref_label = ref == "" and label or ref
        if ref_label:find("[", 1, true) then return nil end
        local def = defs[norm_label(ref_label)]
        if not def then return nil end
        dest, title = def.dest, def.title
        finish = close2 + 1
      else
        if label:find("[", 1, true) then return nil end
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
        local before_space = before == "" or before:match("%s")
        local after_space = after == "" or after:match("%s")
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
        if last and last.kind == "text" then
          local trailing = last.value:match(" +$")
          if trailing and #trailing >= 2 then
            last.value = last.value:sub(1, -#trailing - 1)
            last.vfinish = last.vfinish - #trailing
            toks[#toks + 1] = { kind = "line_break", vstart = i, vfinish = i + 1 }
            i = i + 1
            goto continue
          end
        end
        emit_text(i, i + 1, "\n")
        i = i + 1
      elseif c == "h" or c == "w" or c == "H" or c == "W" then
        local ok_before = i == s or ch(i - 1):match("[%s%(%[{]") ~= nil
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
