-- doc.org: Org document parser (blocks and inline markup).
--
-- Follows https://orgmode.org/worg/org-syntax.html.  The output is the shared
-- document model described in lua/doc.lua; node kinds follow Org's element
-- names with a few common spellings:
--
--   heading, paragraph, list, item, table, table_row, table_cell,
--   code_block, example, quote, verse, block (other #+begin_*), export,
--   comment_block, drawer, properties, property, planning, keyword,
--   footnote_definition, comment, fixed_width, rule, unknown
--
-- Every node has start/finish (0-based byte offsets, finish exclusive) covering
-- the full source extent, line/end_line (0-based, end_line exclusive) and a
-- parent.  Semantic ranges are content_start/content_end; a heading's title is
-- title_start/title_finish, tags carry tag_ranges.
local inline = require "doc.inline"

local M = {}

local TODO_DEFAULT = { TODO = true, DONE = true }

local function add_todo_words(set, value)
  for tok in value:gmatch("%S+") do
    if tok ~= "|" then
      local word = tok:match("^([^%(%|]+)") or tok
      if word ~= "" then set[word] = true end
    end
  end
end

local function collect_todos(text)
  local set = nil
  for line in (text .. "\n"):gmatch("([^\n]*)\n") do
    local key, value = line:match("^[ \t]*#%+([A-Za-z0-9_-]+):[ \t]*(.*)$")
    if key then
      key = key:upper()
      if key == "TODO" or key == "SEQ_TODO" or key == "TYP_TODO" then
        set = set or {}
        add_todo_words(set, value)
      end
    end
  end
  return set or TODO_DEFAULT
end

local function indent_of(line)
  local ws = line.text:match("^([ \t]*)")
  local col = 0
  for i = 1, #ws do
    local c = ws:byte(i)
    if c == 9 then col = col + 8 - (col % 8) else col = col + 1 end
  end
  return col, #ws
end

local function is_blank(text) return text:match("^[ \t]*$") ~= nil end

local function link_kind(target)
  local low = target:lower()
  if low:match("^https://") then return "https" end
  if low:match("^http://") then return "http" end
  if low:match("^ftp://") then return "ftp" end
  if low:match("^mailto:") then return "mailto" end
  if low:match("^id:") then return "id" end
  if low:match("^file:") then return "file" end
  if low:match("^attachment:") then return "attachment" end
  if low:match("^news:") then return "news" end
  if low:match("^elisp:") then return "elisp" end
  if low:match("^shell:") then return "shell" end
  if low:match("^doi:") then return "doi" end
  if low:match("^help:") then return "help" end
  if target:sub(1, 1) == "#" then return "internal" end
  if target:sub(1, 1) == "*" then return "headline" end
  return "file"
end

local function parse_heading_line(p, idx, todo_set)
  local line = p.lines[idx]
  local stars, rest = line.text:match("^(%*+) +(.*)$")
  if not stars then return nil end
  local level = #stars
  local base = line.start + level
  while base < line.start + #line.text and line.text:sub(base - line.start + 1, base - line.start + 1):match("[ \t]") do
    base = base + 1
  end
  local pos = base
  local eol = line.eol -- exclusive
  local todo
  local word, after = p.text:sub(pos + 1, eol):match("^(%S+)(.*)$")
  if word and todo_set[word] and (after == "" or after:match("^[ \t]") or after:match("^%[#")) then
    todo = word
    pos = pos + #word
    while pos < eol and p.text:sub(pos + 1, pos + 1):match("[ \t]") do pos = pos + 1 end
  end
  local priority
  local pr = p.text:sub(pos + 1, eol):match("^%[#([^%]]+)%]")
  if pr and #pr == 1 then
    priority = pr
    pos = pos + 4
    while pos < eol and p.text:sub(pos + 1, pos + 1):match("[ \t]") do pos = pos + 1 end
  end
  if p.text:sub(pos + 1, eol):match("^COMMENT[ \t]") then
    pos = pos + 7
    while pos < eol and p.text:sub(pos + 1, pos + 1):match("[ \t]") do pos = pos + 1 end
  end
  local title_start = pos
  local title_finish = eol
  local tags = {}
  local tag_ranges = {}
  -- Trailing :a:b: tag group.  Org accepts it adjacent to the title and
  -- treats the earliest colon of the trailing run as the tag start.
  local s = eol
  while s > title_start and p.text:sub(s, s):match("[ \t]") do s = s - 1 end
  if s > title_start and p.text:sub(s, s) == ":" then
    local t = s
    while t > title_start and p.text:sub(t, t):match("[%w_@#%%:%-\128-\255]") do t = t - 1 end
    local cstart
    for off = t, s - 1 do
      if p.text:sub(off + 1, off + 1) == ":" then cstart = off break end
    end
    if cstart and cstart < s - 1 then
      local tok = p.text:sub(cstart + 1, s)
      local ok = tok:sub(1, 1) == ":" and tok:sub(-1) == ":" and not tok:find("::")
      local names = {}
      if ok then
        local pos = cstart + 1
        while pos < s do
          local colon = p.text:find(":", pos + 1, true)
          if not colon or colon > s then ok = false break end
          local nm = p.text:sub(pos + 1, colon - 1)
          if nm == "" or nm:find("[ \t]") then ok = false break end
          names[#names + 1] = { name = nm, start = pos, finish = colon - 1 }
          pos = colon
        end
        if pos ~= s then ok = false end
      end
      if ok and #names > 0 then
        for i = 1, #names do
          tags[#tags + 1] = names[i].name
          tag_ranges[#tag_ranges + 1] = { start = names[i].start, finish = names[i].finish }
        end
        title_finish = cstart
      end
    end
  end
  while title_finish > title_start and p.text:sub(title_finish, title_finish):match("[ \t]") do title_finish = title_finish - 1 end
  return {
    level = level, todo = todo, priority = priority,
    title_start = title_start, title_finish = title_finish,
    title = p.text:sub(title_start + 1, title_finish),
    tags = tags, tag_ranges = tag_ranges,
  }
end

-- Finds the 0-based offset of the unmatched "]" starting at `from`.
local function scan_bracket(text, from, stop)
  local depth = 0
  local i = from
  while i < stop do
    local c = string.sub(text, i + 1, i + 1)
    if c == "[" then depth = depth + 1
    elseif c == "]" then
      if depth == 0 then return i end
      depth = depth - 1
    end
    i = i + 1
  end
end

-- Finds the end of a list, item body, or heading section.  The helpers below
-- assume lines are indexed 1..n (0-based line numbers stored on nodes).

local function new_parser(text, format, tick)
  local lines, starts = inline.split_lines(text, tick)
  local p = {
    text = text, lines = lines, starts = starts, n = #lines,
    format = format or "org", blocks = {}, marks = {},
  }
  return p
end

local function node_span(p, l1, l2, start_override, finish_override)
  local start = start_override or p.lines[l1].start
  local finish = finish_override or (l2 and p.lines[l2].finish or start)
  return { start = start, finish = finish, line = l1 - 1, end_line = (l2 or l1) }
end

local function add_node(p, kind, l1, l2, fields, parent, start_override, finish_override)
  local n = node_span(p, l1, l2, start_override, finish_override)
  n.kind = kind
  n.parent = parent
  if fields then for k, v in pairs(fields) do n[k] = v end end
  p.blocks[#p.blocks + 1] = n
  return n
end

local function is_affiliated_line(text)
  local key = text:match("^[ \t]*#%+([A-Za-z0-9_-]+):")
  if not key then return false end
  key = key:upper()
  return key == "CAPTION" or key == "CAPTIONS" or key == "NAME" or key == "TBLNAME"
    or key == "RESULTS" or key == "HEADER" or key == "HEADERS" or key == "PLOT"
    or key == "DATA" or key == "LABEL" or key:sub(1, 5) == "ATTR_"
end

-- Does a line start an Org block element other than a paragraph?  Used to
-- interrupt paragraph collection and to decide item continuation.
local function block_begin_name(t)
  local name = t:match("^[ \t]*#%+[Bb][Ee][Gg][Ii][Nn]_([%w%-_]+)")
  return name and name:lower() or nil
end

local function block_end_name(t)
  local name = t:match("^[ \t]*#%+[Ee][Nn][Dd]_([%w%-_]+)[ \t]*$")
  return name and name:lower() or nil
end

local function line_starts_element(p, i)
  local line = p.lines[i]
  local t = line.text
  -- A paragraph line starting with a byte that cannot begin any element is
  -- the common case for large files; check that before the patterns.
  local first = string.byte(t, 1)
  if first then
    local ws = first == 32 or first == 9
    if not ws and first ~= 42 and first ~= 35 and first ~= 58 and first ~= 91
        and first ~= 45 and first ~= 43 and first ~= 124
        and not (first >= 48 and first <= 57)
        and not (first >= 65 and first <= 90) then
      return false
    end
  end
  if is_blank(t) then return true end
  if t:match("^%*+ ") then return true end
  local bname = block_begin_name(t)
  if bname then
    for j = i + 1, p.n do
      if p.tick and j % 128 == 0 then p.tick() end
      local tt = p.lines[j].text
      if tt:match("^%*+ ") then break end
      local en = block_end_name(tt)
      if en and en == bname then return true end
    end
  end
  if t:match("^[ \t]*#%+[A-Za-z0-9_-]+:") then return true end
  if t:match("^[ \t]*#+[ \t]") or t:match("^#%s*$") then return true end
  if (t:match("^[ \t]*:[ \t]") or t:match("^[ \t]*:$")) then return true end
  if not (p.in_drawer_depth and p.in_drawer_depth > 0)
      and t:match("^[ \t]*:[A-Za-z0-9_-]+:[ \t]*$") then
    for j = i + 1, p.n do
      if p.tick and j % 128 == 0 then p.tick() end
      local tt = p.lines[j].text
      if tt:match("^%*+ ") then break end
      if tt:match("^[ \t]*:END:[ \t]*$") then return true end
    end
  end
  if t:match("^%[fn:[^%]]+%]") then return true end
  if t:match("^[ \t]*%-%-%-%-%-") then
    if t:match("^[ \t]*-%-%-%-%-+[ \t]*$") then return true end
  end
  if t:match("^[ \t]*|") then return true end
  local ind, wslen = indent_of(line)
  local rest = t:sub(wslen + 1)
  if rest:match("^[-+]") and (rest:match("^[-+][ \t]") or rest:match("^[-+]$")) then return true end
  if rest:match("^%*") and ind > 0 and (rest:match("^%*[ \t]") or rest:match("^%*$")) then return true end
  if rest:match("^%d+[.)][ \t]") or rest:match("^%d+[.)]$") then return true end
  if t:match("^[ \t]*[A-Z]+:") and p.current_heading and i == p.current_heading_i + 1 then
    return true
  end
  return false
end

-- Finds the matching #+end_name for a block; a column-0 line of stars always
-- ends the block (leaving it unterminated).
local function find_block_end(p, begin_idx, name, last)
  local want = name:lower()
  for j = begin_idx + 1, last or p.n do
    if p.tick and j % 32 == 0 then p.tick() end
    local t = p.lines[j].text
    if t:match("^%*+ ") then return nil end
    local ename = block_end_name(t)
    if ename and ename == want then return j end
  end
  return nil
end

-- Parses inline Org markup in [cs, ce) of the source and returns a root node.
-- All offsets in this function are 0-based; ch(off) is the byte at off and
-- sub(s, e) is [s, e).
local function org_inline(p, cs, ce, radio, inside_link)
  local text = p.text
  local root = { kind = "root", start = cs, finish = ce, children = {} }
  local out = root.children
  local function ch(off) return string.sub(text, off + 1, off + 1) end
  local function sub(s, e) return string.sub(text, s + 1, e) end
  local function push(node)
    out[#out + 1] = node
    return node
  end
  local function raw_text(s, e)
    if e <= s then return end
    local last = out[#out]
    if last and last.kind == "text" and last.finish == s then
      last.finish = e
      last.value = sub(last.start, e)
      return
    end
    push { kind = "text", start = s, finish = e, value = sub(s, e) }
  end
  local function text_node(s, e)
    if e <= s then return end
    if inside_link or not radio or #radio == 0 then raw_text(s, e) return end
    local p0 = s
    while p0 < e do
      local best_start, best_target
      for ri = 1, #radio do
        local t = radio[ri]
        local found = string.find(text, t, p0 + 1, true)
        if found then
          local off = found - 1
          local ok = off < e and off >= s and (off + #t) <= e
          if ok then
            local function isword(b)
              return b and ((b >= 48 and b <= 57) or (b >= 65 and b <= 90) or (b >= 97 and b <= 122) or b == 95)
            end
            if off > cs and isword(string.byte(text, off)) then ok = false end
            if off + #t < ce and isword(string.byte(text, off + #t + 1)) then ok = false end
          end
          if ok and (not best_start or off < best_start) then
            best_start, best_target = off, t
          end
        end
      end
      if not best_start then raw_text(p0, e) break end
      if best_start > p0 then raw_text(p0, best_start) end
      push { kind = "url", start = best_start, finish = best_start + #best_target,
        value = best_target, target = best_target, radio_target = true }
      p0 = best_start + #best_target
    end
  end

  local PRE = { ["-"] = true, ["("] = true, ["'"] = true, ['"'] = true, ["{"] = true }
  local POST = { ["-"] = true, ["."] = true, [","] = true, [":"] = true,
    ["!"] = true, ["?"] = true, [";"] = true, ["'"] = true, [")"] = true,
    ["}"] = true, ["["] = true, ['"'] = true, ["\\"] = true }
  local function is_org_ws(c)
    if c == "" then return true end
    if c:match("%s") then return true end
    return c == "\194\160" or c == "\226\128\128" or c == "\226\128\129" or c == "\226\128\130"
      or c == "\226\128\131" or c == "\226\128\132" or c == "\226\128\133" or c == "\226\128\134"
      or c == "\226\128\135" or c == "\226\128\136" or c == "\226\128\137" or c == "\226\128\138"
      or c == "\226\128\139" or c == "\226\128\175" or c == "\226\129\159" or c == "\227\128\128"
  end
  local function prev_char_at(off)
    if off <= cs then return "" end
    local e = off -- 1-based index of last byte of previous char
    local s = e
    while s > cs + 1 do
      local b = string.byte(text, s)
      if b and b >= 0x80 and b < 0xC0 then s = s - 1 else break end
    end
    return string.sub(text, s, e)
  end
  local function next_char_at(off)
    if off >= ce then return "" end
    local b = string.byte(text, off + 1)
    local len = 1
    if b and b >= 0xF0 then len = 4 elseif b and b >= 0xE0 then len = 3 elseif b and b >= 0xC0 then len = 2 end
    return string.sub(text, off + 1, math.min(ce, off + len))
  end
  local function pre_ok(off)
    if off < cs then return true end
    local c = prev_char_at(off + 1)
    if is_org_ws(c) then return true end
    return PRE[c] == true
  end
  local function post_ok(off)
    if off >= ce then return true end
    local c = next_char_at(off)
    if is_org_ws(c) then return true end
    return POST[c] == true
  end

  local function parse_emph(start, marker, kind)
    if not pre_ok(start - 1) then return nil end
    local i = start + 1
    local newlines = 0
    local first = next_char_at(i)
    if first == "" or is_org_ws(first) then return nil end
    while i < ce do
      local c = ch(i)
      if c == "\n" then
        newlines = newlines + 1
      elseif c == marker and i > start + 1 then
        if not is_org_ws(prev_char_at(i)) and post_ok(i + 1) then
          local inner = org_inline(p, start + 1, i, radio, inside_link)
          return { kind = kind, start = start, finish = i + 1,
            value = sub(start + 1, i), children = inner.children }
        end
      end
      i = i + 1
    end
    return nil
  end

  local pos = cs
  while pos < ce do
    local c = ch(pos)
    local consumed
    if c == "\\" then
      if ch(pos + 1) == "\\" then
        local after = pos + 2
        if after >= ce or ch(after) == "\n" or (ch(after) == "\r" and ch(after + 1) == "\n") then
          text_node(pos, pos)
          local finish = pos + 2
          if ch(finish) == "\r" and ch(finish + 1) == "\n" then finish = finish + 2
          elseif ch(finish) == "\n" then finish = finish + 1 end
          local limit = ce
          if string.sub(text, ce + 1, ce + 1) == "\n" then limit = ce + 1 end
          finish = math.min(limit, finish)
          push { kind = "line_break", start = pos, finish = finish }
          consumed = finish
        end
      end
      if not consumed and ch(pos + 1) == "_" then
        local j = pos + 2
        while j < ce and ch(j) == " " do j = j + 1 end
        local spaces = j - (pos + 2)
        if spaces >= 1 and spaces <= 20 then
          local name = "_" .. string.rep(" ", spaces)
          text_node(pos, pos)
          push { kind = "entity", start = pos, finish = j, name = name, value = sub(pos, j) }
          consumed = j
        end
      end
      if not consumed then
        local name = string.match(text, "^\\([A-Za-z][A-Za-z0-9]*)", pos + 1)
        if name and inline.entity(name) then
          local finish = pos + 1 + #name
          if sub(finish, finish + 2) == "{}" then finish = finish + 2 end
          if finish > ce then finish = ce end
          text_node(pos, pos)
          push { kind = "entity", start = pos, finish = finish, name = name, value = sub(pos, finish) }
          consumed = finish
        elseif name then
          local finish = pos + 1 + #name
          if ch(finish) == "{" then
            local depth, j = 1, finish + 1
            while j < ce do
              local x = ch(j)
              if x == "{" then depth = depth + 1
              elseif x == "}" then
                depth = depth - 1
                if depth == 0 then finish = j + 1 break end
              end
              j = j + 1
            end
          elseif sub(finish, finish + 2) == "{}" then finish = finish + 2 end
          if finish > ce then finish = ce end
          text_node(pos, pos)
          push { kind = "math", start = pos, finish = finish, value = sub(pos, finish) }
          consumed = finish
        end
      end
    end
    if not consumed and (c == "<" or c == "[") then
      local ts, finish = inline.timestamp(text, pos + 1)
      if ts and finish - 1 <= ce then
        text_node(pos, pos)
        local n = { kind = "timestamp", start = pos, finish = finish - 1 }
        for k, v in pairs(ts) do n[k] = v end
        push(n)
        consumed = finish - 1
      end
    end
    if not consumed and c == "[" then
      if sub(pos, pos + 2) == "[[" and ch(pos + 2) ~= "[" then
        local target_start = pos + 2
        local target_close = scan_bracket(text, target_start, ce)
        if target_close then
          local after = target_close + 1
          local desc_start, desc_finish, finish
          if ch(after) == "[" then
            local close = scan_bracket(text, after + 1, ce)
            if close and ch(close + 1) == "]" then
              desc_start, desc_finish, finish = after + 1, close, close + 2
            end
          elseif ch(after) == "]" then
            finish = after + 1
          end
          if finish then
            text_node(pos, pos)
            local target = sub(target_start, target_close)
            local desc_text, children
            if desc_start then
              desc_text = sub(desc_start, desc_finish)
              children = org_inline(p, desc_start, desc_finish, radio, true).children
            end
            local lk = link_kind(target)
            push { kind = "link", start = pos, finish = finish, target = target,
              target_start = target_start, target_finish = target_close,
              description = desc_text, desc_start = desc_start, desc_finish = desc_finish,
              link_kind = lk, children = children,
              image = lk == "file" and inline.looks_like_image(target) or false }
            consumed = finish
          end
        end
      end
      if not consumed then
        local close0 = scan_bracket(text, pos + 1, ce)
        if not close0 then
          local close = string.find(text, "]", pos + 2, true)
          if close and close - 1 <= ce then close0 = close - 1 end
        end
        if close0 and close0 < ce then
          local body = sub(pos + 1, close0)
          local is_fn = body:match("^fn:")
          local label, def
          if is_fn then
            local rest = body:sub(4)
            label, def = rest:match("^([^:]*):(.*)$")
            if not label then label, def = rest, nil end
            if label == "" then label = nil end
          end
          if is_fn then
            text_node(pos, pos)
            local def_start
            if def then def_start = pos + 5 + #(label or "") end
            push { kind = "footnote_ref", start = pos, finish = close0 + 1, label = label,
              definition = def, definition_start = def_start, definition_finish = close0 }
            consumed = close0 + 1
          elseif body:match("^%d+%%$") or body:match("^%d+/%d+$") or body == "/" or body == "%" then
            text_node(pos, pos)
            local n = { kind = "stat_cookie", start = pos, finish = close0 + 1, value = "[" .. body .. "]" }
            if body:match("^%d+%%$") then n.percent = tonumber(body:match("^(%d+)%%$"))
            else
              local a, b = body:match("^(%d+)/(%d+)$")
              if a then n.current, n.total = tonumber(a), tonumber(b) end
            end
            push(n)
            consumed = close0 + 1
          end
        end
      end
    end
    if not consumed and c == "<" then
      local angle = string.match(text, "^<([^<>\n]+)>", pos + 1)
      if angle then
        local target
        if angle:match("^[A-Za-z][A-Za-z0-9+.-]*:[^%s]+$") then
          target = angle
        elseif angle:match("^[^%s@]+@[^%s@]+%.[^%s@]+$") then
          target = "mailto:" .. angle
        end
        if target then
          text_node(pos, pos)
          local finish = pos + 2 + #angle
          push { kind = "link", start = pos, finish = finish, target = target,
            link_kind = link_kind(target), format = "angle" }
          consumed = finish
        end
      end
    end
    if not consumed and c == "<" then
      if sub(pos, pos + 3) == "<<<" then
        local close = string.find(text, ">>>", pos + 4, true)
        if close then
          local close0 = close - 1
          if close0 + 3 <= ce and close0 > pos + 3 then
            text_node(pos, pos)
            push { kind = "tag_target", start = pos, finish = close0 + 3, value = sub(pos + 3, close0), radio = true }
            consumed = close0 + 3
          end
        end
      elseif sub(pos, pos + 2) == "<<" then
        local close = string.find(text, ">>", pos + 3, true)
        if close then
          local close0 = close - 1
          if close0 + 2 <= ce and close0 > pos + 2 then
            text_node(pos, pos)
            push { kind = "tag_target", start = pos, finish = close0 + 2, value = sub(pos + 2, close0), radio = false }
            consumed = close0 + 2
          end
        end
      end
    end
    if not consumed and (c == "~" or c == "=") then
      if pre_ok(pos - 1) then
        local marker = c
        local i = pos + 1
        local first = next_char_at(i)
        if first ~= "" and not is_org_ws(first) then
        while i < ce do
          local x = ch(i)
          if x == marker and i > pos + 1 and not is_org_ws(prev_char_at(i)) and post_ok(i + 1) then
            text_node(pos, pos)
            push { kind = marker == "~" and "code" or "verbatim", start = pos, finish = i + 1, value = sub(pos + 1, i) }
            consumed = i + 1
            break
          end
          i = i + 1
        end
        end
      end
    end
    if not consumed and (c == "_" or c == "^") then
      local prev = pos > cs and ch(pos - 1) or ""
      if prev ~= "" and not prev:match("%s") and prev ~= "_" and prev ~= "^" then
        local finish, val
        if ch(pos + 1) == "{" then
          local depth, j, close = 1, pos + 2, nil
          while j < ce do
            local x = ch(j)
            if x == "{" then depth = depth + 1
            elseif x == "}" then
              depth = depth - 1
              if depth == 0 then close = j break end
            elseif x == "\n" then break end
            j = j + 1
          end
          if close then
            local inner = sub(pos + 2, close)
            if inner ~= "" then finish, val = close + 1, inner end
          end
        else
          local j = pos + 1
          if ch(j) == "+" or ch(j) == "-" then j = j + 1 end
          local start_arg = j
          while j < ce and string.match(text, "^[%w.,\\]", j + 1) do j = j + 1 end
          while j > start_arg and not string.match(text, "^%w", j) do j = j - 1 end
          if j > start_arg then finish, val = j, sub(pos + 1, j) end
        end
        if finish then
          text_node(pos, pos)
          push { kind = c == "^" and "superscript" or "subscript", start = pos,
            finish = finish, value = val }
          consumed = finish
        end
      end
      if not consumed and c == "_" then
        local n = parse_emph(pos, c, "underline")
        if n then
          text_node(pos, pos)
          push(n)
          consumed = n.finish
        end
      end
    end
    if not consumed and (c == "*" or c == "/" or c == "+") then
      local kind = c == "*" and "bold" or c == "/" and "italic" or "strike"
      local n = parse_emph(pos, c, kind)
      if n then
        text_node(pos, pos)
        push(n)
        consumed = n.finish
      end
    end
    if not consumed and c == "\\" then
      local open = sub(pos, pos + 2)
      if open == "\\(" or open == "\\[" then
        local close = open == "\\(" and "\\)" or "\\]"
        local found = string.find(text, close, pos + 3, true)
        if found then
          local close0 = found - 1
          if close0 + 2 <= ce then
            text_node(pos, pos)
            push { kind = "math", start = pos, finish = close0 + 2, value = sub(pos, close0 + 2) }
            consumed = close0 + 2
          end
        end
      end
    end
    if not consumed and c == "{" and sub(pos, pos + 3) == "{{{" then
      local found = string.find(text, "}}}", pos + 4, true)
      if found then
        local close0 = found - 1
        if close0 + 3 <= ce then
          local inner = sub(pos + 4, close0)
          if inner:match("^[A-Za-z][A-Za-z0-9_-]*$")
              or inner:match("^[A-Za-z][A-Za-z0-9_-]*%(.*%)$") then
            text_node(pos, pos)
            push { kind = "macro", start = pos, finish = close0 + 3, value = sub(pos, close0 + 3) }
            consumed = close0 + 3
          end
        end
      end
    end
    if not consumed and c == "@" and sub(pos, pos + 2) == "@@" then
      local found = string.find(text, "@@", pos + 3, true)
      if found then
        local close0 = found - 1
        if close0 + 2 <= ce then
          text_node(pos, pos)
          push { kind = "export_snippet", start = pos, finish = close0 + 2, value = sub(pos, close0 + 2) }
          consumed = close0 + 2
        end
      end
    end
    if not consumed and c == "$" then
      local close = string.find(text, "$", pos + 2, true)
      if close then
        local close0 = close - 1
        if close0 + 1 <= ce and close0 > pos + 1 then
          local inner = sub(pos + 1, close0)
          if inner ~= "" and not inner:find("\n") and not inner:match("^%s") and not inner:match("%s$") then
            text_node(pos, pos)
            push { kind = "math", start = pos, finish = close0 + 1, value = sub(pos, close0 + 1) }
            consumed = close0 + 1
          end
        end
      end
    end
    if not consumed and not inside_link and (c == "h" or c == "f" or c == "m") then
      local url = string.match(text, "^(https?://[^%s<>%(%)%[%]\"']+)", pos + 1)
      if not url then url = string.match(text, "^(ftp://[^%s<>%(%)%[%]\"']+)", pos + 1) end
      if not url then url = string.match(text, "^(mailto:[^%s<>%(%)%[%]\"']+)", pos + 1) end
      if not url then url = string.match(text, "^(file:[^%s<>%(%)%[%]\"']+)", pos + 1) end
      if url then
        local before = pos > 0 and ch(pos - 1) or ""
        if pos == cs or before:match("^%s$") or before:match("^[%({\\[]$") then
          local finish = inline.trim_url(text, pos, pos + #url)
          if finish > pos then
            text_node(pos, pos)
            push { kind = "url", start = pos, finish = finish, value = sub(pos, finish),
              target = sub(pos, finish), link_kind = "url" }
            consumed = finish
          end
        end
      end
    end
    if consumed then
      pos = consumed
    else
      local next_special = pos + 1
      while next_special < ce do
        local x = ch(next_special)
        local brk = false
        if x == "h" or x == "f" or x == "m" then
          local rest = sub(next_special, next_special + 12)
          if rest:match("^https?://") or rest:match("^ftp://")
              or rest:match("^mailto:") or rest:match("^file:") then brk = true end
        elseif x == "\\" or x == "<" or x == "[" or x == "~" or x == "=" or x == "*" or x == "/"
            or x == "_" or x == "^" or x == "+" or x == "$"
            or x == "{" or x == "@" then
          brk = true
        end
        if brk then break end
        next_special = next_special + 1
      end
      text_node(pos, next_special)
      pos = next_special
    end
  end
  return root
end

-- Block parsing -----------------------------------------------------------

local parse_elements

-- Parses a table beginning at line i; returns the table node and next line.
local function parse_table(p, i, parent, stop_line)
  local first = i
  local table_node = add_node(p, "table", first, first, { rows = {} }, parent)
  local rows = table_node.rows
  while i <= stop_line do
    local t = p.lines[i].text
    if not t:match("^[ \t]*|") then break end
    local row = add_node(p, "table_row", i, i, { cells = {} }, table_node)
    local _, wslen = indent_of(p.lines[i])
    local raw = t
    local start_col = wslen + 1 -- 0-based col just after the first '|'
    local is_rule = raw:match("^[ \t]*|[%-+|: \t]*|?[ \t]*$") ~= nil and raw:find("%-") ~= nil
    row.row_type = is_rule and "rule" or "standard"
    local col = start_col
    while not is_rule and col <= #raw do
      local bar = raw:find("|", col + 1, true)
      local seg_start = col
      local seg_end = bar and (bar - 1) or #raw
      local seg = raw:sub(seg_start + 1, seg_end)
      local lead = seg:match("^[ \t]*")
      local trail = seg:match("[ \t]*$")
      local cs = p.lines[i].start + seg_start + #lead
      local ce = p.lines[i].start + seg_end - #trail
      if ce < cs then ce = cs end
      local cell = add_node(p, "table_cell", i, i,
        { content_start = cs, content_end = ce, value = p.text:sub(cs + 1, ce), row = row }, row,
        p.lines[i].start + seg_start, p.lines[i].start + seg_end + 1)
      row.cells[#row.cells + 1] = cell
      if not bar then break end
      col = bar
      if col >= #raw then break end
    end
    rows[#rows + 1] = row
    i = i + 1
  end
  while i <= stop_line do
    if p.lines[i].text:match("^[ \t]*#%+[Tt][Bb][Ll][Ff][Mm]:") then i = i + 1 else break end
  end
  local last = i - 1
  table_node.finish = p.lines[last].finish
  table_node.end_line = last
  table_node.children = rows
  return table_node, last
end

local function parse_list(p, i, parent, stop_line)
  local first_line = i
  local list_indent = select(1, indent_of(p.lines[i]))
  local list_ordered
  local items = {}
  local start_counter
  local first_tag
  local cur
  local pending_blanks = 0

  local function item_match(idx)
    local line = p.lines[idx]
    local ind, wslen = indent_of(line)
    local rest = line.text:sub(wslen + 1)
    local bullet, after = rest:match("^([-+])([ \t]+)(.*)$")
    if not bullet then
      bullet, after = rest:match("^(%*)([ \t]+)(.*)$")
      if bullet and ind == 0 then return nil end -- a star at column 0 is a heading or text
    end
    local ordered, num, delim, rest2
    if not bullet then
      if rest == "-" or rest == "+" or (rest == "*" and ind > 0) then
        bullet, after = rest, ""
      end
    end
    if not bullet then
      num, delim, after = rest:match("^(%d+)([.)])([ \t]+)(.*)$")
      if not num then
        num, delim = rest:match("^(%d+)([.)])$")
        after = ""
      end
      if num then ordered = true bullet = num .. delim end
    end
    if not bullet then return nil end
    if not ordered then
      -- bullet with no following whitespace only matches when the line is just the bullet
      if rest ~= bullet and not rest:match("^[-+*][ \t]") then return nil end
      if rest:match("^[-+*]$") then after = "" end
    end
    return {
      indent = ind, ws = wslen, ordered = ordered, bullet = bullet, num = tonumber(num),
      after = after,
    }
  end

  -- Collect item boundaries first: an item at the list's base indent ends the
  -- previous one; two blank lines end the list; a non-blank line indented at
  -- most the list indent that is not an item also ends it.
  local items_lines = {}
  local active_block_end = 0
  while i <= stop_line do
    if active_block_end > 0 and i <= active_block_end then
      if #items_lines > 0 then items_lines[#items_lines].last = i end
      pending_blanks = 0
      i = i + 1
      goto list_continue
    end
    active_block_end = 0
    do
    local m = item_match(i)
    if m and m.indent == list_indent then
      if #items_lines == 0 then list_ordered = m.ordered == true end
      if not start_counter and m.ordered then start_counter = m.num end
      items_lines[#items_lines + 1] = { first = i, first_match = m, last = i }
      i = i + 1
      pending_blanks = 0
    elseif cur == false then
      break
    else
      if is_blank(p.lines[i].text) then
        pending_blanks = pending_blanks + 1
        if pending_blanks >= 2 then break end
        if #items_lines > 0 then items_lines[#items_lines].last = i end
        i = i + 1
      else
        local ind = indent_of(p.lines[i])
        if ind <= list_indent then
          break
        end
        if #items_lines > 0 then items_lines[#items_lines].last = i end
        local bname = block_begin_name(p.lines[i].text)
        if bname then
          local e = find_block_end(p, i, bname)
          if e and e <= stop_line then active_block_end = e end
        else
          local dname = p.lines[i].text:match("^[ \t]*:([A-Za-z0-9_@#%%-]+):[ \t]*$")
          if dname then
            for jj = i + 1, stop_line do
              local tt = p.lines[jj].text
              if tt:match("^%*+ ") then break end
              if tt:match("^[ \t]*:END:[ \t]*$") then
                active_block_end = jj
                break
              end
            end
          end
        end
        pending_blanks = 0
        i = i + 1
      end
    end
    end
    ::list_continue::
  end
  if #items_lines == 0 then return nil, first_line end

  local last_line = items_lines[#items_lines].last
  -- trim trailing blank lines from list extent
  while last_line > items_lines[#items_lines].first and is_blank(p.lines[last_line].text) do
    last_line = last_line - 1
  end
  local list = add_node(p, "list", first_line, last_line,
    { ordered = list_ordered == true, ordered_type = list_ordered and true or false,
      counter = start_counter, descriptive = false }, parent)
  list.items = items
  local prev_finish
  for _, info in ipairs(items_lines) do
    local lfirst = info.first
    local m = info.first_match
    local line = p.lines[lfirst]
    local it_last = info.last
    -- trailing blanks belong to the gap, not the item
    while it_last > lfirst and is_blank(p.lines[it_last].text) do it_last = it_last - 1 end
    local content_start = line.start + m.ws + #m.bullet
    while content_start < line.eol and (p.text:sub(content_start + 1, content_start + 1) == " " or p.text:sub(content_start + 1, content_start + 1) == "\t") do
      content_start = content_start + 1
    end
    local item = add_node(p, "item", lfirst, it_last,
      { bullet = m.bullet .. (m.after ~= "" and " " or ""), ordered = m.ordered == true,
        counter = m.num, indent = m.indent }, list)
    items[#items + 1] = item
    local empty_item = (it_last == lfirst and content_start >= line.eol)
    item.children = {}
    -- checkbox
    local cpos = content_start
    local cb = p.text:sub(cpos + 1, cpos + 3)
    if cb == "[ ]" or cb == "[X]" or cb == "[x]" or cb == "[-]" then
      item.checkbox = (cb == "[ ]" and "off") or (cb == "[-]" and "trans") or "on"
      item.checkbox_start = cpos
      item.checkbox_finish = cpos + 3
      cpos = cpos + 3
      if p.text:sub(cpos + 1, cpos + 1) == " " or p.text:sub(cpos + 1, cpos + 1) == "\t" then cpos = cpos + 1 end
    end
    -- description tag: text up to " :: "
    local rest_line = p.text:sub(cpos + 1, line.eol)
    local tag_text, after_tag
    if not m.ordered then
      tag_text, after_tag = rest_line:match("^(.-)[ \t]+::[ \t]*(.*)$")
    end
    if tag_text and tag_text ~= "" then
      item.tag = tag_text
      item.tag_start = cpos
      item.tag_finish = cpos + #tag_text
      cpos = line.eol - #after_tag
      if #items == 1 then list.descriptive = true end
    end
    item.content_start = cpos
    -- paragraph on the first line, possibly continued on indented lines
    local para_first = lfirst
    local para_last = lfirst
    local first_content_end = line.eol
    if cpos < line.eol or not is_blank(p.text:sub(cpos + 1, line.eol)) then
      -- continue over following plain lines that belong to this item and are not elements
      local j = lfirst + 1
      while j <= it_last do
        if is_blank(p.lines[j].text) then break end
        if not line_starts_element(p, j) then
          -- a nested list/table/etc. stops the first paragraph; plain indented text continues
          local indj = indent_of(p.lines[j])
          if indj > m.indent then
            para_last = j
            j = j + 1
          else
            break
          end
        else
          break
        end
      end
      local para = add_node(p, "paragraph", para_first, para_last,
        { content_start = cpos, content_end = p.lines[para_last].eol }, item,
        cpos, p.lines[para_last].finish)
      para.children = {}
      item.children[#item.children + 1] = para
    end
    -- parse the rest of the item's lines as nested elements
    local rest_from = (para_last or lfirst) + 1
    if rest_from <= it_last then
      local before = #p.blocks
      parse_elements(p, rest_from, it_last, item, { in_list = true, base_indent = m.indent })
      for k = before + 1, #p.blocks do
        local child = p.blocks[k]
        if child.parent == item then item.children[#item.children + 1] = child end
      end
    end
    item.finish = p.lines[it_last].finish
    item.end_line = it_last
    if empty_item or (item.tag and #item.children == 0) then
      item.finish = item.start
      item.end_line = item.line
    end
    prev_finish = item.finish
  end
  list.finish = last_line and p.lines[last_line].finish or list.finish
  list.end_line = last_line
  return list, last_line
end

-- Forward declaration implemented below.
local parse_one

parse_elements = function(p, l1, l2, parent, opts)
  opts = opts or {}
  local out = {}
  local i = l1
  while i <= l2 do
    if p.tick and (i - l1) % 32 == 0 then p.tick() end
    local line = p.lines[i]
    local t = line.text
    if is_blank(t) then
      if p.allow_property_drawer then
        if not p.property_preamble or p.after_comment then p.allow_property_drawer = false end
      end
      p.after_comment = false
      i = i + 1
    else
      -- Affiliated keywords attach to the next element instead of becoming
      -- keyword nodes themselves.
      local aff_start = i
      local j = i
      while j <= l2 and is_affiliated_line(p.lines[j].text) do j = j + 1 end
      local absorb = false
      if j > aff_start and j <= l2 and not is_blank(p.lines[j].text)
          and not p.lines[j].text:match("^%*+ ") then
        local nxt = p.lines[j].text
        if not (nxt:match("^[ \t]*#[ \t]") or nxt:match("^[ \t]*#$")) then
          absorb = true
        end
      end
      local before = #p.blocks
      local node, nxt
      if absorb then
        local saved_allow = p.allow_property_drawer
        p.allow_property_drawer = false
        node, nxt = parse_one(p, j, l2, parent, opts)
        p.allow_property_drawer = saved_allow
        if node then
          node.body_start = node.start
          node.body_line = node.line
          node.start = p.lines[aff_start].start
          node.line = aff_start - 1
        else
          absorb = false
        end
      end
      if not absorb then
        node, nxt = parse_one(p, i, l2, parent, opts)
      end
      if node then
        if node.kind == "comment" then
          if p.allow_property_drawer and p.property_preamble then
            p.after_comment = true
          else
            p.allow_property_drawer = false
          end
        elseif node.kind ~= "planning" then
          p.allow_property_drawer = false
        end
      end
      i = nxt + 1
      for k = before + 1, #p.blocks do
        local b = p.blocks[k]
        if b.parent == parent then out[#out + 1] = b end
      end
    end
  end
  return out
end

-- Parses one element at line i and returns it with the last line it consumed.
parse_one = function(p, i, stop_line, parent, opts)
  local line = p.lines[i]
  local t = line.text
  local sp = p.text

  -- Heading (only at column 0; headings always end enclosing elements)
  if t:match("^%*+ ") then
    local h = parse_heading_line(p, i, p.todo_set)
    if h then
      h.start = line.start
      h.finish = line.finish
      h.line = i - 1
      h.end_line = i
      h.kind = "heading"
      h.parent = parent
      h.line_end = line.finish
      h.content_start = h.title_start
      h.content_end = h.title_finish
      p.blocks[#p.blocks + 1] = h
      p.current_heading = h
      p.current_heading_i = i
      return h, i
    end
  end

  local allow_props = p.allow_property_drawer
  p.allow_property_drawer = false

  -- Block: #+begin_* ... #+end_* (case-insensitive)
  local bname = block_begin_name(t)
  local bparams = bname and t:match("^[ \t]*#%+[Bb][Ee][Gg][Ii][Nn]_[%w%-_]+[ \t]*(.*)$") or nil
  if bname then
    local b = bname
    local endline = find_block_end(p, i, b, stop_line)
    if endline then
      local kind = "block"
      if b == "src" then kind = "code_block"
      elseif b == "example" then kind = "example"
      elseif b == "quote" then kind = "quote"
      elseif b == "verse" then kind = "verse"
      elseif b == "export" then kind = "export"
      elseif b == "comment" then kind = "comment_block" end
      local node = add_node(p, kind, i, endline, { block_name = b, parameters = bparams }, parent)
      if kind == "code_block" then
        local lang, rest = bparams:match("^(%S+)%s*(.*)$")
        node.language, node.switches, node.arguments = "", {}, ""
        if lang then
          if lang:match("^%-") then
            node.arguments = bparams
          else
            node.language = lang
            for tok in rest:gmatch("%S+") do
              if tok:match("^%-") then node.switches[#node.switches + 1] = tok
              else break end
            end
            -- keep the raw remainder after switches as arguments
            local after = rest
            for _, sw in ipairs(node.switches) do
              after = after:match("^%s*" .. sw:gsub("[-%.%+%*%?%[%]%(%)]", "%%%0") .. "%s*(.*)$") or after
            end
            node.arguments = after
            node.args = after
          end
        end
      elseif kind == "export" then
        node.export_type = bparams
      end
      node.content_start = endline > i + 1 and p.lines[i + 1].start or p.lines[i].finish
      node.content_end = endline > i + 1 and p.lines[endline - 1].eol or node.content_start
      node.value_start, node.value_end = node.content_start, node.content_end
      local raw = sp:sub(node.content_start + 1, node.content_end)
      node.raw_value = raw
      if kind == "code_block" or kind == "example" or kind == "export" or kind == "comment_block" then
        local val = raw
        if #raw > 0 then
          local lines = {}
          for line in (raw .. "\n"):gmatch("(.-)\n") do
            lines[#lines + 1] = line:gsub("^([ \t]*),(.)(.*)$", function(ws, c, rest)
              if c == "*" or c == "," then return ws .. c .. rest end
              if c == "#" and rest:sub(1, 1) == "+" then return ws .. "#" .. rest end
              return ws .. "," .. c .. rest
            end)
          end
          val = table.concat(lines, "\n") .. "\n"
        end
        node.value = val
      elseif kind == "verse" then
        node.value = raw
      end
      if kind == "quote" or kind == "block" then
        if endline > i + 1 then
          if is_blank(p.lines[i + 1].text) then
            local bpos = p.lines[i + 1].start
            local z = { kind = "paragraph", start = bpos, finish = bpos,
              line = i, end_line = i + 1, parent = node, children = {},
              content_start = bpos, content_end = bpos }
            p.blocks[#p.blocks + 1] = z
            node.children = { z }
            local kids = parse_elements(p, i + 1, endline - 1, node, opts)
            for k = 1, #kids do node.children[#node.children + 1] = kids[k] end
          else
            node.children = parse_elements(p, i + 1, endline - 1, node, opts)
          end
        else
          node.children = {}
        end
      end
      return node, endline
    end
    -- unterminated: fall through to paragraph
  end

  -- Fixed-width lines (: text)
  if (t:match("^[ \t]*:[ \t]") or t:match("^[ \t]*:$")) then
    local j = i
    while j + 1 <= stop_line and (p.lines[j + 1].text:match("^[ \t]*:[ \t]") or p.lines[j + 1].text:match("^[ \t]*:$")) do j = j + 1 end
    local vals = {}
    for k = i, j do
      local v = p.lines[k].text:match("^[ \t]*:[ \t]?(.*)$") or ""
      vals[#vals + 1] = v
    end
    local node = add_node(p, "fixed_width", i, j, { value = table.concat(vals, "\n") }, parent)
    return node, j
  end

  -- Drawer :NAME: ... :END:
  local dname = t:match("^[ \t]*:([A-Za-z0-9_@#%%-]+):[ \t]*$")
  if dname and not (p.in_drawer_depth and p.in_drawer_depth > 0) then
    local endline
    for j = i + 1, stop_line do
      if p.lines[j].text:match("^[ \t]*:END:[ \t]*$") then endline = j break end
      if p.lines[j].text:match("^%*+ ") then break end
    end
    if endline then
      local is_props = dname == "PROPERTIES" and allow_props
      local node = add_node(p, is_props and "properties" or "drawer", i, endline,
        { name = dname, content_start = i + 1 <= endline - 1 and p.lines[i + 1].start or p.lines[i].finish,
          content_end = i + 1 <= endline - 1 and p.lines[endline - 1].eol or p.lines[i].finish }, parent)
      node.children = {}
      if is_props then
        for j = i + 1, endline - 1 do
          local key, val = p.lines[j].text:match("^[ \t]*:([^:%s]+):[ \t]*(.*)$")
          if key then
            local vs = p.lines[j].start + #p.lines[j].text - #val
            local prop = add_node(p, "property", j, j,
              { key = key, value = val, value_start = vs, value_end = vs + #val }, node)
            node.children[#node.children + 1] = prop
          end
        end
      elseif endline > i + 1 then
        -- A blank line right after a drawer header makes an empty paragraph.
        if is_blank(p.lines[i + 1].text) then
          local bpos = p.lines[i + 1].start
          local z = { kind = "paragraph", start = bpos, finish = bpos,
            line = i, end_line = i + 1, parent = node, children = {},
            content_start = bpos, content_end = bpos }
          p.blocks[#p.blocks + 1] = z
          node.children[#node.children + 1] = z
        end
        p.in_drawer_depth = (p.in_drawer_depth or 0) + 1
        local kids = parse_elements(p, i + 1, endline - 1, node, opts)
        for k = 1, #kids do node.children[#node.children + 1] = kids[k] end
        p.in_drawer_depth = p.in_drawer_depth - 1
      end
      return node, endline
    end
    -- drawer without END is ordinary text (falls through)
  end

  -- Planning line right after a heading
  if t:match("^[ \t]*[A-Z]+:") and p.current_heading and i == p.current_heading_i + 1 then
    local node = add_node(p, "planning", i, i, {}, p.current_heading)
    local pos = line.start
    local found = false
    while pos < line.eol do
      local key, ts_start = sp:match("([A-Z]+):%s*()", pos + 1)
      if not key then break end
      local ts, finish = inline.timestamp(sp, ts_start)
      if ts then
        local tn = { kind = "timestamp", start = ts_start - 1, finish = finish - 1 }
        for k, v in pairs(ts) do tn[k] = v end
        node[key:lower()] = tn
        found = true
        pos = finish - 1
      else
        pos = ts_start - 1
      end
    end
    if found then
      node.content_start = line.start
      node.content_end = line.eol
      p.allow_property_drawer = allow_props
      return node, i
    end
    -- not actually a planning line: remove and fall through
    table.remove(p.blocks)
  end

  -- Dynamic block #+BEGIN: spec ... #+END
  local dyn_spec = t:match("^[ \t]*#%+[Bb][Ee][Gg][Ii][Nn]:[ \t]*(.*)$")
  if dyn_spec then
    local endline
    for j = i + 1, p.n do
      if p.tick and j % 128 == 0 then p.tick() end
      local tt = p.lines[j].text
      if tt:match("^%*+ ") then break end
      if tt:match("^[ \t]*#%+[Ee][Nn][Dd]:?[ \t]*$") then endline = j break end
    end
    if endline then
      local name, params = dyn_spec:match("^(%S+)[ \t]*(.*)$")
      local node = add_node(p, "dynamic-block", i, endline,
        { name = name, parameters = params, spec = dyn_spec }, parent)
      node.children = {}
      if endline > i + 1 then
        if is_blank(p.lines[i + 1].text) then
          local bpos = p.lines[i + 1].start
          local z = { kind = "paragraph", start = bpos, finish = bpos,
            line = i, end_line = i + 1, parent = node, children = {},
            content_start = bpos, content_end = bpos }
          p.blocks[#p.blocks + 1] = z
          node.children[1] = z
        end
        local kids = parse_elements(p, i + 1, endline - 1, node, opts)
        for k = 1, #kids do node.children[#node.children + 1] = kids[k] end
      end
      return node, endline
    end
  end

  -- Keyword #+KEY: value
  local key, val = t:match("^[ \t]*#%+([A-Za-z0-9_-]+):[ \t]*(.*)$")
  if key then
    local vs = line.start + #t - #val
    val = val:gsub("[ \t]+$", "")
    local node = add_node(p, "keyword", i, i,
      { key = key:upper(), value = val, value_start = vs, value_end = vs + #val,
        content_start = line.start, content_end = line.eol }, parent)
    return node, i
  end

  -- Footnote definition: extends to the next heading (section boundary),
  -- next definition, or two consecutive blank lines.
  local fnlabel, fnfirst = t:match("^%[fn:([^%]]+)%][ \t]*(.*)$")
  if fnlabel then
    local extent = i
    local last_nonblank = i
    local blanks = 0
    local j = i + 1
    while j <= stop_line do
      local tt = p.lines[j].text
      if is_blank(tt) then
        blanks = blanks + 1
        if blanks >= 2 then
          extent = last_nonblank
          break
        end
      else
        blanks = 0
        last_nonblank = j
        if tt:match("^%[fn:") then break end
      end
      extent = j
      j = j + 1
    end
    while extent > i and is_blank(p.lines[extent].text) do extent = extent - 1 end
    if extent > i and p.lines[extent + 1] and p.lines[extent + 1].text:match("^%[fn:") then
      while extent > i and is_affiliated_line(p.lines[extent].text) do extent = extent - 1 end
    end
    local first_para_last = i
    while first_para_last + 1 <= extent do
      local k = first_para_last + 1
      local tt = p.lines[k].text
      if is_blank(tt) or tt:match("^[ \t]*%[fn:") or line_starts_element(p, k) then break end
      first_para_last = k
    end
    local node = add_node(p, "footnote_definition", i, extent,
      { label = fnlabel, content_start = line.start + #t - #fnfirst,
        content_end = p.lines[first_para_last].eol }, parent)
    node.children = {}
    if node.content_start < node.content_end then
      local para = add_node(p, "paragraph", i, first_para_last,
        { content_start = node.content_start,
          content_end = p.lines[first_para_last].eol }, node,
        node.content_start, p.lines[first_para_last].finish)
      para.children = {}
      node.children[1] = para
    end
    if first_para_last + 1 <= extent then
      local before = #p.blocks
      parse_elements(p, first_para_last + 1, extent, node, opts)
      for k = before + 1, #p.blocks do
        local b = p.blocks[k]
        if b.parent == node then node.children[#node.children + 1] = b end
      end
    end
    return node, extent
  end

  -- Comment line(s)
  if (t:match("^[ \t]*#[ \t]") or t:match("^[ \t]*#$")) then
    local j = i
    while j + 1 <= stop_line and (p.lines[j + 1].text:match("^[ \t]*#[ \t]") or p.lines[j + 1].text:match("^[ \t]*#$")) do j = j + 1 end
    local vals = {}
    for k = i, j do vals[#vals + 1] = p.lines[k].text:match("^[ \t]*# ?(.*)$") or "" end
    local node = add_node(p, "comment", i, j, { value = table.concat(vals, "\n") }, parent)
    p.allow_property_drawer = allow_props
    return node, j
  end

  -- Horizontal rule
  if t:match("^[ \t]*-%-%-%-%-+[ \t]*$") then
    local node = add_node(p, "rule", i, i, {}, parent)
    return node, i
  end

  -- Table
  if t:match("^[ \t]*|") then
    return parse_table(p, i, parent, stop_line)
  end

  -- List
  local ind, wslen = indent_of(line)
  local rest = t:sub(wslen + 1)
  local bullet_ok = false
  if rest:match("^[-+][ \t]") or rest:match("^[-+]$") then bullet_ok = true end
  if ind > 0 and (rest:match("^%*[ \t]") or rest:match("^%*$")) then bullet_ok = true end
  if rest:match("^%d+[.)][ \t]") or rest:match("^%d+[.)]$") then bullet_ok = true end
  if bullet_ok then
    local list, last = parse_list(p, i, parent, stop_line)
    if list then return list, last end
  end

  -- Paragraph: until blank or a line starting another element.
  local j = i
  while j + 1 <= stop_line and not line_starts_element(p, j + 1) do
    j = j + 1
    if p.tick and j % 32 == 0 then p.tick() end
  end
  local cs, ce = line.start, p.lines[j].eol
  local node = add_node(p, "paragraph", i, j,
    { content_start = cs, content_end = ce }, parent, line.start, p.lines[j].finish)
  node.children = {}
  return node, j
end

-- Heading fields parsed from one heading line (relative to the line start).
local function parse_heading_fields(line_text, todo_set)
  local pmini = { text = line_text, lines = { { start = 0, finish = #line_text, eol = #line_text, text = line_text } }, n = 1 }
  local h = parse_heading_line(pmini, 1, todo_set)
  if not h then return nil end
  h.kind = "heading"
  h.start = 0
  h.line = 0
  h.end_line = 1
  h.content_start = h.title_start
  h.content_end = h.title_finish
  return h
end

function M.reparse_heading(section, todo_set)
  if not section.heading_line then section.heading = nil return end
  local old = section.heading
  local h = parse_heading_fields(section.heading_line, todo_set)
  h.finish = section.heading_bytes
  h.line_end = section.heading_bytes
  h._section = section
  section.heading = h
end

local VERBATIM = { example = true, src = true, export = true, comment = true, verse = true }
local TODO_KEYS = { TODO = true, SEQ_TODO = true, TYP_TODO = true }

local function todo_keyword(line)
  local key, value = line:match("^[ \t]*#%+([A-Za-z0-9_-]+):[ \t]*(.*)$")
  key = key and key:upper()
  if TODO_KEYS[key] then return value, key end
end

-- The values of a section's TODO keyword lines, without those inside verbatim blocks;
-- typ[i] is set for those of TYP_TODO. Nil when there are none.
local function todo_values(text)
  local lines = {}
  for line in (text .. "\n"):gmatch("([^\n]*)\n") do lines[#lines + 1] = (line:gsub("\r$", "")) end
  local values, unclosed = { typ = {} }, {}
  local i = 1
  while i <= #lines do
    local line = lines[i]
    local value, key = todo_keyword(line)
    local name = block_begin_name(line)
    if value then
      values[#values + 1] = value
      values.typ[#values] = key == "TYP_TODO" or nil
    elseif name and VERBATIM[name] and not unclosed[name] then
      local j = i + 1
      while lines[j] and not lines[j]:find("^%*+ ") and block_end_name(lines[j]) ~= name do j = j + 1 end
      if lines[j] and block_end_name(lines[j]) == name then i = j else unclosed[name] = true end
    elseif line:find("^%*+ ") then
      unclosed = {}
    end
    i = i + 1
  end
  return values[1] and values or nil
end

-- Splits an Org document into sections: the preamble (if non-empty), then one
-- section per line matching ^%*+ , whatever stands before it.  Bodies are
-- not parsed here.  Returns sections and the document's TODO keyword set.
function M.split(text)
  local sections = {}
  local n = #text
  local pos = 1
  local line_no = 0
  local sec_start = 0
  local sec_start_line = 0
  local cur_heading_line, cur_heading_bytes = nil, 0
  local has_todos = false
  local function finalize(byte_end, line_end)
    local line_count = line_end - sec_start_line
    if byte_end > sec_start or cur_heading_line or (#sections == 0 and n == 0) then
      local seg = text:sub(sec_start + 1, byte_end)
      local sec = {
        text = seg, length = #seg, lines = line_count,
        heading_line = cur_heading_line, heading_bytes = cur_heading_bytes,
        todo_words = has_todos and todo_values(seg) or nil,
        blocks = nil, ready = false, stale = false, parsing = false,
      }
      sections[#sections + 1] = sec
    end
  end
  while pos <= n do
    line_no = line_no + 1
    local nl = string.find(text, "\n", pos, true)
    local finish = nl or n
    local eol
    if nl then
      eol = nl - 1
      if string.byte(text, nl - 1) == 13 then eol = eol - 1 end
    else
      eol = n
    end
    local line_text = string.sub(text, pos, eol)
    local line_start = pos - 1
    local first_byte = string.byte(line_text, 1)
    if first_byte == 42 and line_text:match("^%*+ ") then
      finalize(line_start, line_no - 1)
      sec_start = line_start
      sec_start_line = line_no - 1
      cur_heading_line = line_text
      cur_heading_bytes = finish - line_start
      has_todos = false
    elseif first_byte == 35 or first_byte == 32 or first_byte == 9 then
      if string.find(line_text, "#+", 1, true) and todo_keyword(line_text) then has_todos = true end
    end
    pos = finish + 1
  end
  finalize(n, line_no)
  -- The document TODO set comes from all keyword lines; default is TODO DONE.
  local todo_set = nil
  for i = 1, #sections do
    local tw = sections[i].todo_words
    if tw then
      todo_set = todo_set or {}
      for j = 1, #tw do add_todo_words(todo_set, tw[j]) end
    end
  end
  todo_set = todo_set or TODO_DEFAULT
  for i = 1, #sections do
    local sec = sections[i]
    if sec.heading_line then
      local h = parse_heading_fields(sec.heading_line, todo_set)
      h.finish = sec.heading_bytes
      h.line_end = sec.heading_bytes
      h._section = sec
      sec.heading = h
      sec.body_start = sec.heading_bytes
      sec.body_line = 1
    else
      sec.body_start = 0
      sec.body_line = 0
    end
  end
  return sections, todo_set
end

-- Parses only the body of one section.  Block ranges are relative to the
-- section start.  `tick` (optional) is called regularly so a coroutine can
-- yield and slice a large section.  The full section text is parsed directly
-- (no body substring copy) and the heading line is skipped.
function M.parse_body(section, todo_set, tick)
  local p = new_parser(section.text, "org", tick)
  p.tick = tick
  p.todo_set = todo_set or TODO_DEFAULT
  p.allow_property_drawer = true
  p.property_preamble = not section.heading
  p.after_comment = false
  if section.heading then
    p.current_heading = section.heading
    p.current_heading_i = 1
  end
  local first_line = section.body_line + 1
  if p.n >= first_line then parse_elements(p, first_line, p.n, nil, {}) end
  -- A file that is only horizontal whitespace with no final newline is a
  -- paragraph in Org.
  if #p.blocks == 0 and #section.text > 0 and not section.text:find("\n", 1, true)
      and section.text:match("^[ \t]+$") then
    local z = { kind = "paragraph", start = 0, finish = #section.text,
      line = 1, end_line = 1, children = {}, content_start = 0,
      content_end = #section.text }
    p.blocks[1] = z
  end
  for i = 1, #p.blocks do p.blocks[i]._section = section end
  return p.blocks
end

function M.inline_range(section, cs, ce)
  local root = org_inline({ text = section.text, lines = {}, n = 0 }, cs, ce)
  root._section = section
  return root
end

-- Document-wide facts live per section so an edit only recomputes the
-- sections it touched.  Radio target lists and link abbreviation maps are
-- cached on the section; aggregates on the tree are updated incrementally.

local EMPTY_RADIO = {}

local function section_link_defs(sec)
  if sec._link_defs then return sec._link_defs end
  local map = {}
  if sec.text:find("#+", 1, true) then
    for line in (sec.text .. "\n"):gmatch("(.-)\n") do
      local k, v = line:match("^[ \t]*#%+[Ll][Ii][Nn][Kk]:[ \t]*(%S+)[ \t]+(.*)$")
      if k then map[k:lower()] = v:gsub("[ \t]+$", "") end
    end
  end
  sec._link_defs = map
  return map
end

local function node_inline_range(node)
  if node.kind == "heading" then
    return node.title_start, node.title_finish
  elseif node.kind == "paragraph" or node.kind == "footnote_definition" then
    return node.content_start, node.content_end
  elseif node.kind == "table_cell" then
    return node.content_start, node.content_end
  elseif node.kind == "verse" then
    return node.content_start, node.content_end
  elseif node.kind == "keyword" then
    return node.value_start, node.value_end
  elseif node.kind == "property" then
    return node.value_start, node.value_end
  elseif node.kind == "item" and node.tag_start then
    return node.tag_start, node.tag_finish
  end
end

local function parse_node_inline(tree, node, radio)
  local sec = node._section
  if not sec then return nil end
  local cs, ce = node_inline_range(node)
  if cs == nil then return nil end
  local root = org_inline({ text = sec.text, lines = {}, n = 0 }, cs, ce or cs, radio, false)
  root._section = sec
  return root
end

local function collect_radio(nodes, seen, list)
  for _, nd in ipairs(nodes or {}) do
    if nd.kind == "tag_target" and nd.radio and nd.value and not seen[nd.value] then
      seen[nd.value] = true
      list[#list + 1] = nd.value
    end
    if nd.children then collect_radio(nd.children, seen, list) end
  end
end

local function append_values(values, seen, list)
  for _, t in ipairs(values) do
    if not seen[t] then
      seen[t] = true
      list[#list + 1] = t
    end
  end
end

local function section_radio_targets(tree, sec)
  if sec._radio_list then return sec._radio_list end
  local list = {}
  if sec.text:find("<<<", 1, true) then
    local seen = {}
    local function scan(node)
      local root = parse_node_inline(tree, node, EMPTY_RADIO)
      if root then collect_radio(root.children, seen, list) end
    end
    if sec.heading then scan(sec.heading) end
    if tree.blocks_sync then
      local blocks = tree:blocks_sync(sec)
      for _, b in ipairs(blocks or {}) do scan(b) end
    else
      for _, b in ipairs(sec.blocks or {}) do scan(b) end
    end
  end
  sec._radio_list = list
  return list
end

-- Returns the document's link abbreviation map, building and caching the
-- per-section maps as needed.
function M.link_defs(tree)
  if tree._link_defs then return tree._link_defs end
  local map = {}
  for _, sec in ipairs(tree.sections or {}) do
    for k, v in pairs(section_link_defs(sec)) do map[k] = v end
  end
  tree._link_defs = map
  return map
end

-- Returns radio target strings ordered longest first, as Org does for
-- matching.  The value is cached on the tree and refreshed from section
-- caches only when an edit changes a section's targets.
function M.radio_targets(tree)
  if tree._radio_targets then return tree._radio_targets end
  local seen, list = {}, {}
  for _, sec in ipairs(tree.sections or {}) do
    append_values(section_radio_targets(tree, sec), seen, list)
  end
  table.sort(list, function(a, b)
    if #a ~= #b then return #a > #b end
    return a < b
  end)
  tree._radio_targets = list
  tree._radio_version = (tree._radio_version or 0) + 1
  return list
end

-- Call after tree.sections has been updated.  Recomputes only the changed
-- sections' facts; if a document-wide fact actually changed, the aggregate is
-- rebuilt from the per-section caches (which are all still valid) and the
-- radio version bumps so stale inline caches reparse lazily.
function M.sections_changed(tree, removed, added)
  removed = removed or {}
  added = added or {}
  if tree._radio_targets then
    local oldv, newv = {}, {}
    for _, sec in ipairs(removed) do
      for _, t in ipairs(section_radio_targets(tree, sec)) do oldv[t] = (oldv[t] or 0) + 1 end
    end
    for _, sec in ipairs(added) do
      for _, t in ipairs(section_radio_targets(tree, sec)) do newv[t] = (newv[t] or 0) + 1 end
    end
    local changed = false
    for t, c in pairs(oldv) do if newv[t] ~= c then changed = true break end end
    if not changed then
      for t, c in pairs(newv) do if oldv[t] ~= c then changed = true break end end
    end
    if changed then
      local seen, list = {}, {}
      for _, sec in ipairs(tree.sections or {}) do
        append_values(section_radio_targets(tree, sec), seen, list)
      end
      table.sort(list, function(a, b)
    if #a ~= #b then return #a > #b end
    return a < b
  end)
      tree._radio_targets = list
      tree._radio_version = (tree._radio_version or 0) + 1
    end
  end
  if tree._link_defs then
    local oldm, newm = {}, {}
    for _, sec in ipairs(removed) do
      for k, v in pairs(section_link_defs(sec)) do oldm[k] = v end
    end
    for _, sec in ipairs(added) do
      for k, v in pairs(section_link_defs(sec)) do newm[k] = v end
    end
    local changed = false
    for k, v in pairs(oldm) do if newm[k] ~= v then changed = true break end end
    if not changed then
      for k, v in pairs(newm) do if oldm[k] ~= v then changed = true break end end
    end
    if changed then
      local map = {}
      for _, sec in ipairs(tree.sections or {}) do
        for k, v in pairs(section_link_defs(sec)) do map[k] = v end
      end
      tree._link_defs = map
    end
  end
end

-- Inline entry point for a node.  Offsets are relative to the node's section.
function M.inline(tree, node)
  local version = tree._radio_version
  if node._inline and node._inline_version == version then return node._inline end
  local sec = node._section
  if not sec then return nil end
  if node_inline_range(node) == nil then return nil end
  local root = parse_node_inline(tree, node, M.radio_targets(tree))
  node._inline = root
  node._inline_version = tree._radio_version
  return root
end

return M
