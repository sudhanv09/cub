-- notes: Denote-style note names and front matter, pure functions.
--
-- API
--   notes.slugify_title(text) -> slug
--     Lower case, words joined by single hyphens, punctuation removed, non-ASCII
--     letters kept.
--   notes.normalize_tags(value) -> { tag, ... }
--     Lower case, punctuation/spaces/hyphens/underscores removed inside each tag,
--     empty tags dropped, duplicates removed.
--   notes.build_name(fields) -> filename
--     fields = { id, title, tags, format = "org" | "markdown" }. Name is
--     ID--title__tag1_tag2.org (or .md); the title is cut at a UTF-8 character
--     boundary when the name would exceed 255 bytes.
--   notes.retitle_name(name, title) -> filename
--     A note's name with another title; tags and extension stay as they are.
--   notes.parse_name(filename) -> entry | nil
--     entry = { id, title, slug, tags, format, ext, year, month, day, hour, min, sec,
--               date = "YYYY-MM-DD", time = "HH:MM", datetime = "YYYY-MM-DD HH:MM" }
--   notes.id_for_time(timestamp?) -> id    YYYYMMDDTHHMMSS (local time)
--   notes.unique_id(id, exists) -> id      next free second; exists is a function or set
--   notes.retag_name(name, tags) -> filename | nil
--     The name with these tags; nil when it would exceed 255 bytes.
--   notes.front_matter(fields, format) -> text
--     Denote's Org and Markdown YAML front matter (fields: title, date or timestamp,
--     tags, identifier); ends with a blank line.
--   notes.parse_front_matter(text, format) -> fields | nil
--     fields = { title, date, tags, identifier, format }; tags is nil without a line for them
--   notes.retitle(text, title, format) -> start, finish, line | nil, reason
--     The edit that puts title into the front matter: its title line [start, finish) and
--     the new one. nil alone when there is no title line; with a reason when the title
--     takes more than one line.
--   notes.format_link(id, title, format) -> text
--     [[denote:ID][title]] in Org, [title](denote:ID) in Markdown.
--   notes.format_for_path(path) -> "org" | "markdown"
--   notes.format_for_buffer(buf) -> "org" | "markdown"

local M = {}

---------------------------------------------------------------------------
-- UTF-8 and sluggification
---------------------------------------------------------------------------

local function utf8_decode(s, i)
  local b = s:byte(i)
  if not b then return nil, i + 1 end
  if b < 0x80 then return b, i + 1 end
  if b >= 0xC2 and b <= 0xDF then
    local b2 = s:byte(i + 1)
    if b2 and b2 >= 0x80 and b2 <= 0xBF then
      return (b - 0xC0) * 64 + (b2 - 0x80), i + 2
    end
    return nil, i + 1
  end
  if b >= 0xE0 and b <= 0xEF then
    local b2, b3 = s:byte(i + 1), s:byte(i + 2)
    if b2 and b3 and b2 >= 0x80 and b2 <= 0xBF and b3 >= 0x80 and b3 <= 0xBF
        and not (b == 0xE0 and b2 < 0xA0) and not (b == 0xED and b2 >= 0xA0) then
      return (b - 0xE0) * 4096 + (b2 - 0x80) * 64 + (b3 - 0x80), i + 3
    end
    return nil, i + 1
  end
  if b >= 0xF0 and b <= 0xF4 then
    local b2, b3, b4 = s:byte(i + 1), s:byte(i + 2), s:byte(i + 3)
    if b2 and b3 and b4 and b2 >= 0x80 and b2 <= 0xBF and b3 >= 0x80 and b3 <= 0xBF
        and b4 >= 0x80 and b4 <= 0xBF and not (b == 0xF0 and b2 < 0x90)
        and not (b == 0xF4 and b2 > 0x8F) then
      return (b - 0xF0) * 262144 + (b2 - 0x80) * 4096 + (b3 - 0x80) * 64 + (b4 - 0x80), i + 4
    end
    return nil, i + 1
  end
  return nil, i + 1
end

local function utf8_encode(cp)
  if cp < 0x80 then return string.char(cp) end
  if cp < 0x800 then
    return string.char(0xC0 + math.floor(cp / 64), 0x80 + cp % 64)
  end
  if cp < 0x10000 then
    return string.char(0xE0 + math.floor(cp / 4096), 0x80 + math.floor(cp / 64) % 64,
      0x80 + cp % 64)
  end
  return string.char(0xF0 + math.floor(cp / 262144), 0x80 + math.floor(cp / 4096) % 64,
    0x80 + math.floor(cp / 64) % 64, 0x80 + cp % 64)
end

local function lower_cp(cp)
  if cp >= 65 and cp <= 90 then return cp + 32 end
  if cp >= 0xC0 and cp <= 0xDE and cp ~= 0xD7 then return cp + 32 end
  if cp >= 0x100 and cp <= 0x17F then
    if cp == 0x130 then return 0x69 end
    if cp == 0x131 then return cp end
    if (cp >= 0x139 and cp <= 0x148) or (cp >= 0x179 and cp <= 0x17E) then
      return (cp % 2 == 1) and cp + 1 or cp
    end
    return (cp % 2 == 0) and cp + 1 or cp
  end
  if cp >= 0x391 and cp <= 0x3A9 and cp ~= 0x3A2 then return cp + 32 end
  if cp >= 0x410 and cp <= 0x42F then return cp + 32 end
  if cp >= 0x400 and cp <= 0x40F then return cp + 80 end
  return cp
end

local function is_word_cp(cp)
  if cp < 0x80 then
    return (cp >= 48 and cp <= 57) or (cp >= 65 and cp <= 90) or (cp >= 97 and cp <= 122)
  end
  if cp <= 0xBF then return false end
  if cp == 0xD7 or cp == 0xF7 then return false end
  if (cp >= 0x2000 and cp <= 0x206F) or (cp >= 0x2E00 and cp <= 0x2E7F) then return false end
  if cp >= 0x3000 and cp <= 0x303F then return false end
  if cp >= 0xFE00 and cp <= 0xFE0F then return false end
  if cp >= 0xFE30 and cp <= 0xFE4F then return false end
  if cp == 0xFEFF then return false end
  if cp >= 0xFF00 and cp <= 0xFF0F then return false end
  if cp >= 0xFF1A and cp <= 0xFF20 then return false end
  if cp >= 0xFF3B and cp <= 0xFF40 then return false end
  if cp >= 0xFF5B and cp <= 0xFF65 then return false end
  return true
end

function M.slugify_title(text)
  text = tostring(text or "")
  local words, word = {}, {}
  local i = 1
  while i <= #text do
    local cp, nxt = utf8_decode(text, i)
    if cp and is_word_cp(cp) then
      word[#word + 1] = utf8_encode(lower_cp(cp))
    elseif #word > 0 then
      words[#words + 1] = table.concat(word)
      word = {}
    end
    i = nxt
  end
  if #word > 0 then words[#words + 1] = table.concat(word) end
  return table.concat(words, "-")
end

local function tag_slug(text)
  text = tostring(text or "")
  local out = {}
  local i = 1
  while i <= #text do
    local cp, nxt = utf8_decode(text, i)
    if cp and is_word_cp(cp) then out[#out + 1] = utf8_encode(lower_cp(cp)) end
    i = nxt
  end
  return table.concat(out)
end

function M.normalize_tags(value)
  local raw = {}
  if type(value) == "table" then
    for i = 1, #value do raw[#raw + 1] = value[i] end
  elseif type(value) == "string" then
    for part in value:gmatch("[^,%s]+") do raw[#raw + 1] = part end
  end
  local out, seen = {}, {}
  for i = 1, #raw do
    local tag = tag_slug(raw[i])
    if tag ~= "" and not seen[tag] then
      seen[tag] = true
      out[#out + 1] = tag
    end
  end
  return out
end

---------------------------------------------------------------------------
-- Names
---------------------------------------------------------------------------

local function utf8_cut(s, max_bytes)
  if max_bytes <= 0 then return "" end
  if #s <= max_bytes then return s end
  local i = 1
  while i <= #s do
    local b = s:byte(i)
    local len
    if b < 0x80 then len = 1
    elseif b < 0xE0 then len = 2
    elseif b < 0xF0 then len = 3
    else len = 4 end
    if i + len - 1 > max_bytes then break end
    i = i + len
  end
  return s:sub(1, i - 1)
end

local function format_ext(format)
  if format == nil or format == "org" then return ".org" end
  if format == "markdown" or format == "md" then return ".md" end
  return nil
end

local MAX_NAME_BYTES = 255

function M.build_name(fields)
  fields = fields or {}
  local id = tostring(fields.id or "")
  local ext = format_ext(fields.format)
  if not ext then error("notes.build_name: unknown format " .. tostring(fields.format), 2) end
  local slug = M.slugify_title(fields.title or "")
  local tags = M.normalize_tags(fields.tags or {})
  local tagstr = table.concat(tags, "_")

  local base = #id + #ext
  if base + (slug ~= "" and 2 + #slug or 0) + (tagstr ~= "" and 2 + #tagstr or 0) > MAX_NAME_BYTES then
    -- Keep the tags whole when possible; cut the title.
    local room_for_tags = MAX_NAME_BYTES - base
    if tagstr ~= "" and 2 + #tagstr > room_for_tags then
      tagstr = utf8_cut(tagstr, room_for_tags - 2):gsub("_+$", "")
      if tagstr == "" then tagstr = "" end
    end
    local tags_len = tagstr ~= "" and (2 + #tagstr) or 0
    local room_for_title = MAX_NAME_BYTES - base - tags_len - 2
    if room_for_title < 0 then room_for_title = 0 end
    slug = utf8_cut(slug, room_for_title):gsub("%-+$", "")
  end

  local out = id
  if slug ~= "" then out = out .. "--" .. slug end
  if tagstr ~= "" then out = out .. "__" .. tagstr end
  return out .. ext
end

function M.retitle_name(name, title)
  local id, rest = name:sub(1, 15), name:sub(16)
  local tail = rest:match("__.*$") or rest:match("%.[^.]+$")
  local slug = utf8_cut(M.slugify_title(title), MAX_NAME_BYTES - #id - 2 - #tail):gsub("%-+$", "")
  return id .. (slug ~= "" and "--" .. slug or "") .. tail
end

function M.retag_name(name, tags)
  local ext = name:match("%.[^.]+$") or ""
  local head = name:sub(1, #name - #ext):gsub("__.*$", "")
  local list = table.concat(M.normalize_tags(tags), "_")
  local out = head .. (list ~= "" and "__" .. list or "") .. ext
  return #out <= MAX_NAME_BYTES and out or nil
end

local function parse_id_fields(id)
  local y, mo, d = id:sub(1, 4), id:sub(5, 6), id:sub(7, 8)
  local h, mi, s = id:sub(10, 11), id:sub(12, 13), id:sub(14, 15)
  return {
    year = tonumber(y), month = tonumber(mo), day = tonumber(d),
    hour = tonumber(h), min = tonumber(mi), sec = tonumber(s),
    date = y .. "-" .. mo .. "-" .. d,
    time = h .. ":" .. mi,
    datetime = y .. "-" .. mo .. "-" .. d .. " " .. h .. ":" .. mi,
    day_key = y .. mo .. d,
  }
end

function M.parse_name(name)
  if type(name) ~= "string" or name:find("/", 1, true) then return nil end
  local id, rest = name:match("^(%d%d%d%d%d%d%d%dT%d%d%d%d%d%d)(.*)$")
  if not id then return nil end
  local body, ext = rest:match("^(.*)%.([^.]+)$")
  if not body then return nil end
  ext = ext:lower()
  local format
  if ext == "org" then format = "org"
  elseif ext == "md" or ext == "markdown" then format = "markdown"
  else return nil end
  local title, tagpart = "", nil
  if body ~= "" then
    if body:sub(1, 2) == "--" then
      local i = body:find("__", 3, true)
      if i then
        title = body:sub(3, i - 1)
        tagpart = body:sub(i + 2)
      else
        title = body:sub(3)
      end
    elseif body:sub(1, 2) == "__" then
      tagpart = body:sub(3)
    else
      return nil
    end
    if title == "" and (tagpart == nil or tagpart == "") then return nil end
  end
  local tags = {}
  if tagpart and tagpart ~= "" then
    for tag in tagpart:gmatch("[^_]+") do tags[#tags + 1] = tag end
  end
  local f = parse_id_fields(id)
  return {
    id = id,
    title = title,
    slug = title,
    tags = tags,
    format = format,
    ext = "." .. ext,
    year = f.year, month = f.month, day = f.day,
    hour = f.hour, min = f.min, sec = f.sec,
    date = f.date, time = f.time, datetime = f.datetime, day_key = f.day_key,
  }
end

function M.id_for_time(t)
  local d = os.date("*t", t or os.time())
  return string.format("%04d%02d%02dT%02d%02d%02d", d.year, d.month, d.day, d.hour, d.min, d.sec)
end

local function days_in_month(y, m)
  if m == 2 then
    local leap = (y % 4 == 0 and y % 100 ~= 0) or y % 400 == 0
    return leap and 29 or 28
  end
  if m == 4 or m == 6 or m == 9 or m == 11 then return 30 end
  return 31
end

function M.id_next(id)
  local y = tonumber(id:sub(1, 4))
  local mo = tonumber(id:sub(5, 6))
  local d = tonumber(id:sub(7, 8))
  local h = tonumber(id:sub(10, 11))
  local mi = tonumber(id:sub(12, 13))
  local s = tonumber(id:sub(14, 15))
  if not (y and mo and d and h and mi and s) then return id end
  s = s + 1
  if s >= 60 then
    s = 0
    mi = mi + 1
    if mi >= 60 then
      mi = 0
      h = h + 1
      if h >= 24 then
        h = 0
        d = d + 1
        if d > days_in_month(y, mo) then
          d = 1
          mo = mo + 1
          if mo > 12 then mo = 1; y = y + 1 end
        end
      end
    end
  end
  return string.format("%04d%02d%02dT%02d%02d%02d", y, mo, d, h, mi, s)
end

function M.unique_id(id, exists)
  local function taken(x)
    if type(exists) == "function" then return exists(x) and true or false end
    if type(exists) == "table" then return exists[x] ~= nil end
    return false
  end
  local guard = 0
  while taken(id) and guard < 400000 do
    id = M.id_next(id)
    guard = guard + 1
  end
  return id
end

---------------------------------------------------------------------------
-- Front matter
---------------------------------------------------------------------------

local WEEKDAYS = { "Sun", "Mon", "Tue", "Wed", "Thu", "Fri", "Sat" }

local function org_timestamp(t)
  local d = os.date("*t", t)
  return string.format("[%04d-%02d-%02d %s %02d:%02d]",
    d.year, d.month, d.day, WEEKDAYS[d.wday] or "Sun", d.hour, d.min)
end

local function rfc3339(t)
  local d = os.date("*t", t)
  local base = string.format("%04d-%02d-%02dT%02d:%02d:%02d",
    d.year, d.month, d.day, d.hour, d.min, d.sec)
  local z = os.date("%z", t) or "+0000"
  local sign, hh, mm = tostring(z):match("^([+-])(%d%d)(%d%d)$")
  if sign then return base .. sign .. hh .. ":" .. mm end
  return base .. "+00:00"
end

local function single_line(s)
  return tostring(s or ""):gsub("[\r\n]+", " ")
end

local function yaml_quote(s)
  s = single_line(s)
  s = s:gsub("\\", "\\\\"):gsub('"', '\\"')
  return '"' .. s .. '"'
end

local function yaml_unquote(s)
  s = s:match("^%s*(.-)%s*$") or ""
  if #s >= 2 and s:sub(1, 1) == '"' and s:sub(-1) == '"' then
    s = s:sub(2, -2)
    s = s:gsub('\\"', '"'):gsub("\\\\", "\\")
    return s
  end
  if #s >= 2 and s:sub(1, 1) == "'" and s:sub(-1) == "'" then
    return (s:sub(2, -2):gsub("''", "'"))
  end
  return s
end

function M.front_matter(fields, format)
  fields = fields or {}
  format = format or "org"
  local title = single_line(fields.title or "")
  local tags = M.normalize_tags(fields.tags or {})
  local id = tostring(fields.identifier or fields.id or "")
  local date
  if fields.date ~= nil then
    date = tostring(fields.date)
  elseif format == "markdown" then
    date = rfc3339(fields.timestamp or os.time())
  else
    date = org_timestamp(fields.timestamp or os.time())
  end
  if format == "markdown" then
    local tag_items = {}
    for i = 1, #tags do tag_items[i] = yaml_quote(tags[i]) end
    local lines = {
      "---",
      string.format("%-12s%s", "title:", yaml_quote(title)),
      string.format("%-12s%s", "date:", date),
      string.format("%-12s[%s]", "tags:", table.concat(tag_items, ", ")),
      string.format("%-12s%s", "identifier:", yaml_quote(id)),
      "---",
    }
    return table.concat(lines, "\n") .. "\n\n"
  end
  local tagfield = #tags > 0 and (":" .. table.concat(tags, ":") .. ":") or ":"
  local lines = {
    string.format("%-14s%s", "#+title:", title),
    string.format("%-14s%s", "#+date:", date),
    string.format("%-14s%s", "#+filetags:", tagfield),
    string.format("%-14s%s", "#+identifier:", id),
  }
  return table.concat(lines, "\n") .. "\n\n"
end

local function split_lines(text)
  local out = {}
  local pos = 1
  local n = #text
  if text:sub(1, 3) == "\239\187\191" then pos = 4 end
  while pos <= n do
    local nl = text:find("\n", pos, true)
    local line
    if nl then
      line = text:sub(pos, nl - 1)
      pos = nl + 1
    else
      line = text:sub(pos)
      pos = n + 1
    end
    if line:sub(-1) == "\r" then line = line:sub(1, -2) end
    out[#out + 1] = line
  end
  return out
end

-- Lines that may stand between the keywords at the top of an Org file: blank lines,
-- comments and property drawers.
local function between_keywords(line)
  return line:find("^%s*$") or line:find("^#%s") or line == "#" or line:find("^%s*:[^%s:]+:")
end

local function parse_org_front(lines)
  local fields = {}
  local any = false
  local i = 1
  while i <= #lines do
    local key, value = lines[i]:match("^#%+([%w_%-]+):%s*(.-)%s*$")
    if not key and not between_keywords(lines[i]) then break end
    key = key and key:lower()
    if key == "title" then fields.title = value; any = true
    elseif key == "date" then fields.date = value; any = true
    elseif key == "filetags" then
      any = true
      local inner = value
      if inner:sub(1, 1) == ":" and inner:sub(-1) == ":" then inner = inner:sub(2, -2) end
      fields.tags = {}
      for tag in inner:gmatch("[^:]+") do fields.tags[#fields.tags + 1] = tag end
    elseif key == "identifier" then fields.identifier = value; any = true
    end
    i = i + 1
  end
  if not any then return nil end
  fields.format = "org"
  return fields
end

local function parse_tags_yaml(value)
  value = value:match("^%s*(.-)%s*$") or ""
  local inner = value
  if inner:sub(1, 1) == "[" and inner:sub(-1) == "]" then inner = inner:sub(2, -2) end
  local out = {}
  local i, n = 1, #inner
  while i <= n do
    while i <= n and (inner:sub(i, i) == " " or inner:sub(i, i) == "\t" or inner:sub(i, i) == ",") do
      i = i + 1
    end
    if i > n then break end
    local ch = inner:sub(i, i)
    if ch == '"' or ch == "'" then
      local j = i + 1
      local buf = {}
      while j <= n do
        local c = inner:sub(j, j)
        if ch == '"' and c == "\\" and j < n then
          buf[#buf + 1] = inner:sub(j + 1, j + 1)
          j = j + 2
        elseif c == ch then
          if ch == "'" and inner:sub(j + 1, j + 1) == "'" then
            buf[#buf + 1] = "'"
            j = j + 2
          else
            break
          end
        else
          buf[#buf + 1] = c
          j = j + 1
        end
      end
      local tag = table.concat(buf)
      if tag ~= "" then out[#out + 1] = tag end
      i = j + 1
    else
      local j = inner:find(",", i, true) or (n + 1)
      local tag = inner:sub(i, j - 1):match("^%s*(.-)%s*$")
      if tag ~= "" then out[#out + 1] = tag end
      i = j + 1
    end
  end
  return out
end

-- The line without a "# comment" outside of quotes, and without blanks at its end.
local function without_yaml_comment(line)
  local quote
  for i = 1, #line do
    local c = line:sub(i, i)
    local starts = i == 1 or line:find("^[%s%[,]", i - 1)
    if quote then
      if c == quote then quote = nil end
    elseif starts and (c == '"' or c == "'") then
      quote = c
    elseif starts and c == "#" and not line:find("^[%[,]", i - 1) then
      line = line:sub(1, i - 1)
      break
    end
  end
  return line:match("^(.-)%s*$")
end

local function parse_markdown_front(lines)
  if not lines[1] or not lines[1]:find("^%-%-%-[ \t]*$") then return nil end
  local endi
  for i = 2, #lines do
    if lines[i]:find("^%-%-%-[ \t]*$") or lines[i]:find("^%.%.%.[ \t]*$") then endi = i; break end
  end
  if not endi then return nil end
  local fields = {}
  local any = false
  for i = 2, endi - 1 do
    local key, value = lines[i]:match("^([%w_%-]+)[ \t]*:%s*(.-)%s*$")
    if key then
      key = key:lower()
      if key == "title" then fields.title = yaml_unquote(value); any = true
      elseif key == "date" then fields.date = yaml_unquote(value); any = true
      elseif key == "tags" then
        any = true
        value = without_yaml_comment(value)
        -- A "[" list that goes on below is not read: tags stay unknown.
        if value:sub(1, 1) ~= "[" or value:sub(-1) == "]" then fields.tags = parse_tags_yaml(value) end
        -- Or one "- tag" below the other.
        for j = i + 1, value == "" and endi - 1 or i do
          local line = without_yaml_comment(lines[j])
          local item = line:match("^[ \t]*%-[ \t]+(.-)$")
          if not item and line ~= "" then break end
          item = item and yaml_unquote(item) or ""
          if item ~= "" then fields.tags[#fields.tags + 1] = item end
        end
      elseif key == "identifier" then fields.identifier = yaml_unquote(value); any = true
      end
    end
  end
  if not any then return nil end
  fields.format = "markdown"
  return fields
end

function M.parse_front_matter(text, format)
  if type(text) ~= "string" then return nil end
  local lines = split_lines(text)
  if format == "markdown" or format == "md" then return parse_markdown_front(lines) end
  return parse_org_front(lines)
end

function M.retitle(text, title, format)
  local markdown = format == "markdown"
  local pos = text:sub(1, 3) == "\239\187\191" and 4 or 1
  if markdown then
    pos = text:match("^%-%-%-[ \t]*\r?\n()", pos)
    if not pos then return nil end
  end
  local start, finish, head, several
  local closed = not markdown
  while pos <= #text do
    local nl = text:find("\n", pos, true) or #text + 1
    local line = text:sub(pos, nl - 1):gsub("\r$", "")
    if markdown then
      closed = line:find("^%-%-%-[ \t]*$") or line:find("^%.%.%.[ \t]*$")
      if closed then break end
    elseif not line:find("^#%+[%w_%-]+:") and not between_keywords(line) then
      break
    end
    local key = line:match(markdown and "^[%w_%-]+[ \t]*:%s*" or "^#%+[%w_%-]+:%s*")
    if key and key:lower():find("^#?%+?title[ \t]*:") then
      -- A second title line, or in YAML an indented line after the first.
      several = start ~= nil or markdown and text:find("^[ \t\r\n]*[ \t][^ \t\r\n]", nl + 1) ~= nil
      start, finish, head = pos - 1, pos - 1 + #line, key
    end
    pos = nl + 1
  end
  if not start or not closed then return nil end
  if several then return nil, "The title takes several lines; change it by hand" end
  if not head:find("%s$") then head = head .. " " end
  return start, finish, head .. (markdown and yaml_quote(title) or single_line(title))
end

function M.format_for_path(path)
  if type(path) == "string" then
    local low = path:lower()
    if low:match("%.md$") or low:match("%.markdown$") or low:match("%.mdown$") then
      return "markdown"
    end
  end
  return "org"
end

function M.format_for_buffer(buf)
  if buf and buf.major_mode == "markdown-mode" then return "markdown" end
  if buf and buf.path and buf.path:lower():match("%.md$") then return "markdown" end
  return M.format_for_path(buf and buf.path)
end

function M.format_link(id, title, format)
  title = single_line(title or "")
  if title == "" then title = id end
  if format == "markdown" then
    return "[" .. title .. "](denote:" .. id .. ")"
  end
  return "[[denote:" .. id .. "][" .. title .. "]]"
end

return M
