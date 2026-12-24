-- org_dump.lua: canonical dump of our Org document tree in the same format
-- as scripts/org_oracle.el.  Use as `local dump = dofile("scripts/org_dump.lua")`.
local M = {}

local function esc(s)
  if type(s) ~= "string" then s = tostring(s) end
  return (s:gsub("\\", "\\\\"):gsub("\n", "\\n"):gsub("\t", "\\t"):gsub("\r", "\\r"))
end

local function trim_right(s) return (s:gsub("[ \t]+$", "")) end

local UNITS = { h = "hour", d = "day", w = "week", m = "month", y = "year" }
local REP = { ["+"] = "cumulate", ["++"] = "catch-up", [".+"] = "restart" }

local function ts_summary(ts, raw)
  if not ts then return "" end
  local function v(x) if x == nil then return "" end return tostring(x) end
  local end_ts = ts.end_ts
  local has_range = end_ts ~= nil or ts.end_hour ~= nil
  local active = ts.active and true or false
  local typ = active and (has_range and "active-range" or "active")
    or (has_range and "inactive-range" or "inactive")
  local range_type = end_ts and "daterange" or (ts.end_hour and "timerange" or "")
  local ys, ms, ds = v(ts.year), v(ts.month), v(ts.day)
  local hs, mins = v(ts.hour), v(ts.minute)
  local ye, me, de, he, mine
  if end_ts then
    ye, me, de = v(end_ts.year), v(end_ts.month), v(end_ts.day)
    he, mine = v(end_ts.hour), v(end_ts.minute)
  else
    ye, me, de = ys, ms, ds
    he = v(ts.end_hour or ts.hour)
    mine = v(ts.end_minute or ts.minute)
  end
  local rs = ts
  if not rs.repeat_kind and end_ts then rs = end_ts end
  local ws = ts
  if not ws.warn_n and end_ts then ws = end_ts end
  local rep_type = rs.repeat_kind and REP[rs.repeat_kind] or ""
  local rep_val = rs.repeat_kind and v(rs.repeat_n) or ""
  local rep_unit = rs.repeat_kind and (UNITS[rs.repeat_unit] or rs.repeat_unit) or ""
  local warn_type = ws.warn_n and "all" or ""
  local warn_val = ws.warn_n and v(ws.warn_n) or ""
  local warn_unit = ws.warn_n and (UNITS[ws.warn_unit] or ws.warn_unit) or ""
  return table.concat({
    esc(raw or ""), typ, range_type,
    ys .. "," .. ms .. "," .. ds .. "," .. hs .. "," .. mins,
    ye .. "," .. me .. "," .. de .. "," .. he .. "," .. mine,
    rep_type .. "," .. rep_val .. "," .. rep_unit,
    warn_type .. "," .. warn_val .. "," .. warn_unit,
  }, "|")
end

local KNOWN_LINK = {
  http = true, https = true, ftp = true, file = true, mailto = true, news = true,
  shell = true, elisp = true, doi = true, help = true, id = true, attachment = true,
}
local function derive_type_path(target, link_kind, link_defs)
  local t = target or ""
  local typ, path
  if t:sub(1, 1) == "#" then
    typ, path = "custom-id", t:sub(2)
  elseif t:sub(1, 1) == "*" then
    typ, path = "fuzzy", t
  else
    local scheme, rest = t:match("^([A-Za-z][A-Za-z0-9+.-]*):(.*)$")
    if scheme and link_defs and link_defs[scheme:lower()] then
      local fmt = link_defs[scheme:lower()]
      if rest:sub(1, 1) == ":" then rest = rest:sub(2) end
      local expanded = fmt:gsub("%%s", function() return rest end)
      local s2, r2 = expanded:match("^([A-Za-z][A-Za-z0-9+.-]*):(.*)$")
      if s2 and KNOWN_LINK[s2:lower()] then
        typ, path = s2:lower(), r2
        if typ == "file" then path = r2:match("^(.-)::") or r2 end
      else
        typ, path = "fuzzy", expanded
      end
    elseif scheme and KNOWN_LINK[scheme:lower()] then
      typ = scheme:lower()
      path = rest
      if typ == "file" then path = rest:match("^(.-)::") or rest end
    elseif t:match("^[~./]") or t:find("/", 1, true) or t:match("%.[A-Za-z0-9]+$") then
      typ, path = "file", t
    else
      typ = "fuzzy"
      path = t
    end
  end
  if typ == "fuzzy" then
    path = path:gsub("\r?\n[ \t]*", " ")
    path = path:gsub("\n[ \t]*", " ")
    path = path:gsub("\r\n", " ")
  end
  return typ, path
end

function M.dump(tree)
  local out = {}
  local link_defs = {}
  for _, sec in ipairs(tree.sections or {}) do
    for line in (sec.text .. "\n"):gmatch("(.-)\n") do
      local k, v = line:match("^[ \t]*#%+[Ll][Ii][Nn][Kk]:[ \t]*(%S+)[ \t]+(.*)$")
      if k then link_defs[k:lower()] = v:gsub("[ \t]+$", "") end
    end
  end
  local function emit(kind, begin, finish, parent, fields)
    local keys = {}
    for k in pairs(fields or {}) do keys[#keys + 1] = k end
    table.sort(keys)
    local line = string.format("%s\t%d\t%d\t%s", kind, begin, finish, parent or "")
    for _, k in ipairs(keys) do
      local val = fields[k]
      if val ~= nil and val ~= "" then line = line .. "\t" .. k .. "=" .. esc(tostring(val)) end
    end
    out[#out + 1] = line
  end

  local function emit_inline(node, sec, sec_start, parent_kind)
    if node.kind == "text" then return end
    if node.kind == "root" then
      for _, c in ipairs(node.children or {}) do emit_inline(c, sec, sec_start, parent_kind) end
      return
    end
    local begin = sec_start + node.start
    local finish = sec_start + node.finish
    local kind = node.kind
    local fields = {}
    if kind == "link" or kind == "url" then
      if node.radio_target then
        fields.type = "radio"
        fields.path = node.value
        fields.format = "plain"
      else
        local typ, path = derive_type_path(node.target or node.value, node.link_kind, link_defs)
        fields.type = typ
        fields.path = path
        fields.format = node.format or (kind == "url" and "plain" or "bracket")
      end
      -- Keep children parsed, but link description objects are not emitted by
      -- the oracle inside link text in the same way; inline children below.
      kind = kind
    elseif kind == "timestamp" then
      local raw = sec and sec.text:sub(node.start + 1, node.finish) or ""
      fields.ts = ts_summary(node, raw)
    elseif kind == "entity" then fields.name = node.name
    elseif kind == "code" or kind == "verbatim" then fields.value = node.value
    elseif kind == "footnote_ref" then fields.label = node.label
    elseif kind == "stat_cookie" then fields.value = node.value
    elseif kind == "tag_target" then fields.value = node.value; fields.radio = node.radio and "true" or "false"
    elseif kind == "html" then fields.value = node.value
    elseif kind == "math" then fields.value = node.value
    end
    emit(kind, begin, finish, parent_kind, fields)
    if node.kind == "footnote_ref" and node.definition_start and node.definition_finish > node.definition_start then
      local org = require "doc.org"
      local r = org.inline_range(sec, node.definition_start, node.definition_finish)
      if r then
        for _, c in ipairs(r.children) do emit_inline(c, sec, sec_start, kind) end
      end
    end
    -- Inline children (emphasis etc.) follow; link children are description
    -- objects in the oracle only when description is parsed as objects.
    if node.children and kind ~= "link" then
      for _, c in ipairs(node.children) do emit_inline(c, sec, sec_start, kind) end
    elseif kind == "link" and node.children then
      for _, c in ipairs(node.children) do
        if c.kind ~= "text" then emit_inline(c, sec, sec_start, kind) end
      end
    end
  end

  local function emit_block(sec, sec_start, node, parent_kind)
    local begin = sec_start + node.start
    local finish = sec_start + node.finish
    local kind = node.kind
    local fields = {}
    if kind == "list" then
      fields.type = node.descriptive and "descriptive" or (node.ordered and "ordered" or "unordered")
    elseif kind == "item" then
      fields.bullet = node.bullet and trim_right(node.bullet)
      fields.checkbox = node.checkbox
    elseif kind == "table_row" then
      fields.type = node.row_type
    elseif kind == "code_block" then
      fields.language = node.language
      fields.parameters = node.arguments
      if node.switches and #node.switches > 0 then fields.switches = table.concat(node.switches, ",") end
      fields.value = node.value
    elseif kind == "example" or kind == "comment_block" or kind == "fixed_width" or kind == "comment" then
      fields.value = node.value
    elseif kind == "export" then
      fields.type = node.export_type and node.export_type:upper() or ""
      fields.value = node.value
    elseif kind == "block" then
      fields.type = node.block_name
      fields.parameters = node.parameters
    elseif kind == "drawer" then
      fields.name = node.name
    elseif kind == "properties" then
      fields.name = "PROPERTIES"
    elseif kind == "property" then
      fields.key = node.key
      fields.value = node.value
    elseif kind == "planning" then
      local function tsf(ts)
        if not ts then return "" end
        local raw = sec.text:sub(ts.start + 1, ts.finish)
        return ts_summary(ts, raw)
      end
      fields.scheduled = tsf(node.scheduled)
      fields.deadline = tsf(node.deadline)
      fields.closed = tsf(node.closed)
    elseif kind == "keyword" then
      fields.key = node.key
      fields.value = node.value
    elseif kind == "footnote_definition" then
      fields.label = node.label
    end
    emit(kind, begin, finish, parent_kind, fields)
    local inline_kinds = { paragraph = true, table_cell = true, item = true }
    if kind == "item" and not (node.tag and node.tag ~= "") then
      -- no inline objects for items without a description tag
    elseif inline_kinds[kind] then
      local r = require("doc").inline(tree, node)
      if r then emit_inline(r, sec, sec_start, kind) end
    elseif kind == "heading" then
      -- heading handled by section emitter
    end
  end

  local sections = tree.sections or {}
  local n = #sections
  -- Collect actual radio targets from parsed inline objects (not text inside
  -- code blocks or examples), then reparse inline trees with that set.
  if n > 0 then
    local doc = require "doc"
    local saved = tree._radio_targets
    tree._radio_targets = {}
    local seen, rlist = {}, {}
    local function collect(nodes)
      for _, nd in ipairs(nodes or {}) do
        if nd.kind == "tag_target" and nd.radio and nd.value and not seen[nd.value] then
          seen[nd.value] = true
          rlist[#rlist + 1] = nd.value
        end
        if nd.children then collect(nd.children) end
      end
    end
    local function collect_node(section, node)
      local ok, r = pcall(doc.inline, tree, node)
      if ok and r then collect(r.children) end
    end
    for i = 1, n do
      local sec = sections[i]
      if sec.heading then collect_node(sec, sec.heading) end
      local blocks = tree:blocks_sync(sec)
      for _, b in ipairs(blocks or {}) do collect_node(sec, b) end
    end
    for i = 1, n do
      local sec = sections[i]
      if sec.heading then sec.heading._inline = nil end
      local blocks = tree:blocks_sync(sec)
      for _, b in ipairs(blocks or {}) do b._inline = nil end
    end
    table.sort(rlist, function(a, b) return #a > #b end)
    tree._radio_targets = rlist
  end
  local function heading_end_index(idx)
    local sec = sections[idx]
    if not sec.heading then return idx end
    local level = sec.heading.level
    local last = idx
    for k = idx + 1, n do
      local h = sections[k].heading
      if h and h.level <= level then break end
      last = k
    end
    return last
  end
  local function trimmed_section_end(sec, sec_start)
    local t = sec.text
    -- remove trailing blank lines (lines containing only spaces/tabs/CR)
    local pos = #t
    local changed = true
    while changed and pos > 0 do
      changed = false
      if t:sub(pos, pos) == "\n" then
        local ls = pos - 1
        while ls > 0 and t:sub(ls, ls) ~= "\n" do ls = ls - 1 end
        local line = t:sub(ls + 1, pos - 1):gsub("\r$", "")
        if line:match("^[ \t]*$") then
          pos = ls
          changed = true
        end
      elseif t:sub(pos, pos):match("[ \t]") then
        -- a final partial line of blank whitespace without a newline
        local ls = pos
        while ls > 0 and t:sub(ls, ls) ~= "\n" do ls = ls - 1 end
        if t:sub(ls + 1, pos):match("^[ \t]*$") then
          pos = ls
          changed = true
        end
      end
    end
    return sec_start + pos
  end
  for i = 1, n do
    local sec = sections[i]
    local sec_start = tree:start_of(sec)
    local h = sec.heading
    if h then
      local parent = tree:parent(h)
      local last = heading_end_index(i)
      local blocks_for_sec = tree:blocks_sync(sec)
      local has_children = last > i
      local has_body = #(blocks_for_sec or {}) > 0
      local last_sec = sections[last]
      local hfinish
      if has_children or has_body then
        hfinish = tree:end_of(last_sec)
      else
        hfinish = trimmed_section_end(last_sec, tree:start_of(last_sec))
      end
      local fields = {
        level = h.level and tostring(h.level), todo = h.todo, priority = h.priority,
        tags = h.tags and #h.tags > 0 and table.concat(h.tags, ",") or nil,
        title = h.title or "",
      }
      emit("heading", sec_start, hfinish, parent and "heading" or "", fields)
      -- inline objects in the title
      if h.title and h.title ~= "" then
        local ok, r = pcall(require("doc").inline, tree, h)
        if ok and r then emit_inline(r, sec, sec_start, "heading") end
      end
    end
    local blocks = tree:blocks_sync(sec)
    for _, b in ipairs(blocks or {}) do
      local pkind
      if b.parent then pkind = b.parent.kind
      elseif h then pkind = "heading" else pkind = "" end
      emit_block(sec, sec_start, b, pkind)
    end
  end
  return out
end

return M
