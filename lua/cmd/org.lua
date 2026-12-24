-- cmd.org: Org-mode editing commands: colours, folding, headings, lists, links, emphasis
-- and a heading picker.
--
-- Format-specific bits (node kinds, inline faces, foldable blocks) sit in the small ORG
-- table; Markdown commands can add their own table beside it later.
--
-- Commands (Org-mode keys)
--   org_cycle              TAB       fold a heading (folded/children/subtree), toggle a
--                                    block or drawer at its first line, else indent
--   org_global_cycle       S-TAB     cycle overview, contents, all
--   org_meta_return        M-RET     new heading of the same level, or new list item
--   org_ctrl_return        C-RET     new heading after the current subtree
--   org_promote            M-Left    promote a heading, or outdent a list item
--   org_demote             M-Right   demote a heading, or indent a list item
--   org_promote_subtree    M-S-Left  promote every heading in the subtree
--   org_demote_subtree     M-S-Right demote every heading in the subtree
--   org_move_subtree_up    M-Up      move the subtree (or list item) past its sibling
--   org_move_subtree_down  M-Down    move the subtree (or list item) past its sibling
--   org_toggle_checkbox    C-c C-c   toggle a checkbox and update parents and cookies
--   org_insert_link        C-c C-l   insert or edit a link (URL, then description)
--   org_open_link          C-c C-o   follow the link at point
--   org_emphasize          C-c C-x C-f  followed by * / _ = ~ +: wrap or unwrap
--   org_headings           C-c C-j, M-g i  pick a heading with preview
--
-- Variables
--   org_link_opener   program used for web links (nil: xdg-open)
local core = require "core"
local buffer = require "buffer"
local view = require "view"
local edit = require "edit"
local commands = require "commands"
local keymap = require "keymap"
local modes = require "modes"
local echo = require "echo"
local prompt = require "prompt"
local vars = require "vars"
local hooks = require "hooks"
local doc = require "doc"
local fold = require "fold"
local decor = require "decor"
local narrow = require "narrow"
local xref = require "xref"
local config = require "config"
local proc = require "proc"

local M = {}

local item_ctx_at, parse_bullet, renumber_lists, change_item_indent, collect_parent_updates

vars.define("org_link_opener", {
  default = nil,
  type = { nullable = "string" },
  doc = "Program that opens web links (nil: xdg-open).",
})

-- Format-specific syntax.  Everything a second format (Markdown) changes about the
-- text syntax lives here; the structural commands below operate on the shared document
-- model and this table.
local ORG = {
  auto_mode = { "%.org$" },
  heading = {
    prefix = function(level) return string.rep("*", level) .. " " end,
    -- Returns the edit { start, finish, text } promoting/demoting a heading line, or nil.
    edit = function(line_start, line_text, delta)
      if delta < 0 then
        local stars = line_text:match("^%*+")
        if not stars or #stars <= 1 then return nil end
        return { line_start, line_start + 1, "" }
      end
      return { line_start, line_start, "*" }
    end,
    strip_pattern = "^%*+[ \t]*",
  },
  list = {
    bullet_chars = "-+*",
    star_at_column_zero_is_heading = true,
    ordered_delims = ".)",
    number_pattern = "^([ \t]*)(%d+)[.)]",
    line_prefix_pattern = "^[ \t]*%d+[.)]",
    counter_pattern = "^[ \t]*%d+[.)][ \t]*%[@(%d+)%]",
  },
  checkbox = { off = "[ ]", on = "[X]", trans = "[-]" },
  todo_keyword = "TODO",
  cookies = {
    find_count = "%[%d+/%d+%]",
    find_percent = "%[%d+%%%]",
    match_count = "%[(%d+)/(%d+)%]",
    match_percent = "%[(%d+)%%%]",
    format_count = "[%d/%d]",
    format_percent = "[%d%%]",
  },
  link = {
    format = function(url, desc)
      if desc ~= "" then return "[[" .. url .. "][" .. desc .. "]]" end
      return "[[" .. url .. "]]"
    end,
    file_prefix = "file:",
    file_uri_prefix = "file://",
    search_delimiter = "::",
    heading_prefix = "*",
    custom_id_prefix = "#",
    custom_id_key = "CUSTOM_ID",
    web_prefixes = { "^https?://", "^ftp://", "^mailto:" },
    forbidden_prefixes = { "^shell:", "^elisp:" },
  },
  emphasis_markers = {
    ["*"] = true, ["/"] = true, ["_"] = true, ["="] = true, ["~"] = true, ["+"] = true,
  },
  foldable_blocks = {
    code_block = true, example = true, export = true, block = true,
    quote = true, verse = true, comment_block = true,
    drawer = true, properties = true,
  },
  block_body_kinds = { code_block = true, example = true, export = true },
  block_marker_kinds = {
    code_block = true, example = true, export = true, block = true,
    quote = true, verse = true,
  },
  inline_face = {
    bold = "org_strong",
    italic = "org_italic",
    underline = "org_underline",
    strike = "org_strike",
    code = "org_code",
    verbatim = "org_code",
    link = "org_link",
    url = "org_link",
    tag_target = "org_link",
    stat_cookie = "org_cookie",
  },
}

local HL_NS = "org"

---------------------------------------------------------------------------
-- Small helpers
---------------------------------------------------------------------------

local function tree_of(buf)
  return doc.for_buffer(buf):tree()
end

local function read_only(buf)
  if buf.read_only then
    echo.error("Buffer is read-only")
    return true
  end
  return false
end

local function narrow_lines(buf)
  local first, last = narrow.line_bounds(buf)
  if last >= buf:line_count() then last = buf:line_count() - 1 end
  if first < 0 then first = 0 end
  if last < first then last = first end
  return first, last
end

local function in_narrow(buf, s, e)
  local lo, hi = narrow.bounds(buf)
  return s >= lo and e <= hi
end

local function line_after(buf, line)
  if line + 1 < buf:line_count() then return buf:line_to_byte(line + 1) end
  return buf:len()
end

local function point_line_col(v, buf)
  local pos = v:point()
  local line = buf:byte_to_line(pos)
  local ls = buf:line_to_byte(line)
  return line, pos - ls
end

local function set_point_line_col(v, buf, line, col)
  local lc = buf:line_count()
  if line < 0 then line = 0 end
  if line >= lc then line = lc - 1 end
  local ls = buf:line_to_byte(line)
  local le = select(2, buf:line_bounds(line))
  v:set_point(math.min(ls + col, le))
end

local function apply_edits(buf, edits, opts)
  if #edits == 0 then return true end
  table.sort(edits, function(a, b)
    if a[1] ~= b[1] then return a[1] > b[1] end
    return a[2] > b[2]
  end)
  local lo, hi = narrow.bounds(buf)
  local skip = opts and opts.skip_outside
  for _, e in ipairs(edits) do
    if e[1] >= lo and e[2] <= hi then
      edit.replace(buf, e[1], e[2], e[3])
    elseif not skip then
      echo.error("Outside narrowed region")
      return false
    end
  end
  return true
end

-- Inserts a new line `text` after `line`, returning the new line's start byte and number.
-- A file without a final newline stays without one.
local function insert_line_after(buf, line, text)
  local ends_nl = line + 1 < buf:line_count()
  local pos = line_after(buf, line)
  if ends_nl then
    edit.insert(buf, pos, text .. "\n")
    return pos, line + 1
  end
  edit.insert(buf, pos, "\n" .. text)
  return pos + 1, line + 1
end

local function heading_section(tree, line)
  local sec = tree:section_at_line(line)
  if sec and sec.heading and tree:line_start_of(sec) == line then return sec end
  return nil
end

local function current_heading(tree, line)
  local sec = tree:section_at_line(line)
  if sec and sec.heading then return sec end
  return nil
end

local function swap_blocks(buf, as, ae, bs, be)
  local startA = buf:line_to_byte(as)
  local startB = buf:line_to_byte(bs)
  local endA = buf:line_to_byte(ae + 1)
  local endB = line_after(buf, be)
  local textX = buf:read(startA, endA - startA)
  local textM = buf:read(endA, startB - endA)
  local textY = buf:read(startB, endB - startB)
  local new_text
  if textY:sub(-1) == "\n" then
    new_text = textY .. textM .. textX
  else
    new_text = textY .. "\n" .. textM .. textX:sub(1, -2)
  end
  edit.replace(buf, startA, endB, new_text)
  local lenB = be - bs + 1
  local lenM = bs - ae - 1
  local function map(L)
    if L >= as and L <= ae then
      return as + lenB + lenM + (L - as)
    elseif L >= bs and L <= be then
      return as + (L - bs)
    elseif L > ae and L < bs then
      return as + lenB + (L - (ae + 1))
    end
    return nil
  end
  return map, as, be
end

local function restore_folds_identity(v, saved)
  if #saved == 0 then return end
  fold.open_all(v)
  local n = v.buf:line_count()
  for _, r in ipairs(saved) do
    if r[1] >= 0 and r[2] > r[1] and r[2] < n then fold.close(v, r[1], r[2]) end
  end
end

local function restore_folds_swapped(v, saved, map, region_start, region_end)
  if #saved == 0 then return end
  fold.open_all(v)
  local n = v.buf:line_count()
  for _, r in ipairs(saved) do
    local s, e = r[1], r[2]
    local ns, ne
    local ms, me = map(s), map(e)
    if s < region_start and e >= region_end then
      ns, ne = s, e
    elseif ms and me and ms < me then
      ns, ne = ms, me
    elseif not ms and not me then
      ns, ne = s, e
    end
    if ns and ns >= 0 and ne > ns and ne < n then fold.close(v, ns, ne) end
  end
end

---------------------------------------------------------------------------
-- Highlighting (visible range only, driven by the document model)
---------------------------------------------------------------------------

local hl_cache = setmetatable({}, { __mode = "k" }) -- view -> cache

local function visible_lines(v, buf)
  local first, last
  if core.ui.visible_range then
    local ok, vr = pcall(core.ui.visible_range, v.id)
    if ok and vr then first, last = vr.first_line, vr.last_line end
  end
  if not first then
    first = v.scroll_line or 0
    last = first + (v:visible_lines() or 1) - 1
  end
  local n = buf:line_count()
  if first < 0 then first = 0 end
  if last < first then last = first end
  if last >= n then last = n - 1 end
  if first >= n then first = math.max(0, n - 1) end
  return first, last
end

local function compute_spans(buf, tree, first_line, last_line)
  local spans = {}
  local ws = buf:line_to_byte(first_line)
  local we = last_line + 1 < buf:line_count() and buf:line_to_byte(last_line + 1) or buf:len()
  local function add(s, f, face, prio)
    if f > s and f > ws and s < we then
      spans[#spans + 1] = { start = s, finish = f, face = face, priority = prio or 0 }
    end
  end
  local function walk_inline(children, sec_start, prio)
    for _, child in ipairs(children or {}) do
      local s = sec_start + child.start
      local f = sec_start + child.finish
      if f > ws and s < we then
        local face = ORG.inline_face[child.kind]
        if face then add(s, f, face, prio) end
        if child.children then walk_inline(child.children, sec_start, prio) end
      end
    end
  end

  local sec = tree:section_at_line(first_line)
  while sec do
    local sl = tree:line_start_of(sec)
    if sl > last_line then break end
    local sec_start = tree:start_of(sec)
    local h = sec.heading
    if h and sl >= first_line and sl <= last_line then
      local ls, le = buf:line_bounds(sl)
      local face = "org_heading_" .. math.min(math.max(h.level, 1), 6)
      add(ls, le, face, 0)
      local line_text = buf:read(ls, le - ls)
      if h.todo then
        local prefix = line_text:sub(1, h.title_start)
        local ts = prefix:find(h.todo, 1, true)
        if ts then
          add(ls + ts - 1, ls + ts - 1 + #h.todo, "org_todo_keyword", 1)
        end
      end
      if h.tag_ranges and #h.tag_ranges > 0 then
        local first_tag = h.tag_ranges[1]
        local last_tag = h.tag_ranges[#h.tag_ranges]
        local gs = math.max(0, first_tag.start - 1)
        local ge = math.min(#line_text, last_tag.finish + 1)
        if ge > gs then add(ls + gs, ls + ge, "org_tag", 1) end
      end
      local root = doc.inline(tree, h)
      if root then walk_inline(root.children, sec_start, 1) end
    end
    local blocks = tree:blocks(sec)
    if blocks then
      for _, b in ipairs(blocks) do
        local bl = sl + b.line
        local bel = sl + b.end_line - 1
        if bel >= first_line and bl <= last_line then
          local bs = sec_start + b.start
          local bf = sec_start + b.finish
          local kind = b.kind
          if kind == "keyword" then
            add(bs, bf, "org_keyword", 0)
          elseif kind == "comment" or kind == "comment_block" then
            add(bs, bf, "org_comment", 0)
          elseif kind == "drawer" or kind == "properties" then
            add(bs, bf, "org_drawer", 0)
          end
          if ORG.block_marker_kinds[kind] then
            local l1s, l1e = buf:line_bounds(bl)
            add(l1s, l1e, "org_block_marker", 0)
            if bel > bl then
              local l2s, l2e = buf:line_bounds(bel)
              add(l2s, l2e, "org_block_marker", 0)
            end
            if ORG.block_body_kinds[kind] then
              local cs, ce = sec_start + b.content_start, sec_start + b.content_end
              if ce > cs then add(cs, ce, "org_block_body", 0) end
            end
          end
          if kind == "item" and b.checkbox_start then
            add(sec_start + b.checkbox_start, sec_start + b.checkbox_finish, "org_checkbox", 2)
          end
          if kind == "paragraph" or kind == "table_cell" or kind == "footnote_definition"
              or kind == "keyword" or kind == "property" or (kind == "item" and b.tag_start) then
            local root = doc.inline(tree, b)
            if root then walk_inline(root.children, sec_start, 1) end
          end
        end
      end
    end
    local idx = tree:ord(sec)
    sec = idx and tree.sections[idx + 1] or nil
  end
  return spans
end

local function highlight_view(v)
  local buf = v and v.buf
  local st = hl_cache[v]
  if not buf or buf.major_mode ~= "org-mode" then
    if st and st.active then
      decor.clear(v, HL_NS)
      st.active = false
    end
    return
  end
  local first, last = visible_lines(v, buf)
  local lo, hi = narrow.bounds(buf)
  if st and st.active and st.buf_id == buf.id and st.gen == buf.gen
      and st.first == first and st.last == last and st.lo == lo and st.hi == hi
      and st.mgen == modes.gen then
    return
  end
  local tree = tree_of(buf)
  local spans = compute_spans(buf, tree, first, last)
  decor.set(v, HL_NS, spans, { priority = 0 })
  hl_cache[v] = {
    active = true, buf_id = buf.id, gen = buf.gen, first = first, last = last,
    lo = lo, hi = hi, mgen = modes.gen,
  }
end

local function clear_org_decor(buf)
  for v, st in pairs(hl_cache) do
    if v.buf == buf and st.active then
      decor.clear(v, HL_NS)
      st.active = false
    end
  end
end

hooks.add("view_before_decor", function(v)
  highlight_view(v)
end)

---------------------------------------------------------------------------
-- Fold provider and folding commands
---------------------------------------------------------------------------

local function org_all_ranges(buf)
  if not buf or buf.major_mode ~= "org-mode" then return {} end
  local tree = tree_of(buf)
  local out = {}
  for _, sec in ipairs(tree.sections) do
    if sec.heading then
      local first_line, last_line = tree:subtree(sec)
      if last_line > first_line then
        out[#out + 1] = { first_line, last_line }
      end
    end
  end
  return out
end

local function org_range_at(buf, line)
  if not buf or buf.major_mode ~= "org-mode" then return nil end
  local tree = tree_of(buf)
  local sec = tree:section_at_line(line)
  if not sec then return nil end
  local sl = tree:line_start_of(sec)
  if sec.heading and sl == line then
    local first_line, last_line = tree:subtree(sec)
    if last_line > first_line then return first_line, last_line end
    return nil
  end
  local blocks = tree:blocks_sync(sec)
  for _, b in ipairs(blocks or {}) do
    if ORG.foldable_blocks[b.kind] and sl + b.line == line then
      local e = sl + b.end_line - 1
      if e > sl + b.line and e < buf:line_count() then return sl + b.line, e end
    end
  end
  return nil
end

fold.register_provider("org", {
  priority = 40,
  all_ranges = org_all_ranges,
  range_at = org_range_at,
})

local function fold_ranges_equal(a, b)
  if #a ~= #b then return false end
  for i = 1, #a do
    if a[i][1] ~= b[i][1] or a[i][2] ~= b[i][2] then return false end
  end
  return true
end

local function sorted_folds(v)
  local list = fold.ranges(v)
  table.sort(list, function(a, b)
    if a[1] ~= b[1] then return a[1] < b[1] end
    return a[2] < b[2]
  end)
  return list
end

local function snap_point_visible(v)
  local buf = v.buf
  local line = buf:byte_to_line(v:point())
  if fold.is_hidden(v, line) then
    local hdr = fold.visible_header(v, line)
    v:set_point(buf:line_to_byte(hdr))
  end
end

local function close_range_clamped(v, s, e)
  local buf = v.buf
  local first, last = narrow_lines(buf)
  if s < first then s = first end
  if e > last then e = last end
  if e > s and e < buf:line_count() then
    return fold.close(v, s, e)
  end
  return false
end

local function heading_cycle(v, sec, line)
  local buf = v.buf
  local tree = tree_of(buf)
  local first_line, last_line = tree:subtree(sec)
  if last_line <= first_line then
    echo.show("Nothing to fold")
    return
  end
  local first, last = narrow_lines(buf)
  local clamped_end = math.min(last_line, last)
  if clamped_end <= first_line then return end
  local ranges = sorted_folds(v)
  local folded = false
  for _, r in ipairs(ranges) do
    if r[1] == first_line then
      if r[2] >= clamped_end then folded = true end
      break
    end
  end
  if folded then
    fold.open(v, first_line)
    local any = false
    for _, ch in ipairs(tree:children(sec.heading) or {}) do
      local cs = ch._section
      if cs then
        local c1, c2 = tree:subtree(cs)
        if c2 > c1 and close_range_clamped(v, c1, c2) then any = true end
      end
    end
    echo.show(any and "Children" or "Subtree")
    return
  end
  local child_folded = false
  for _, ch in ipairs(tree:children(sec.heading) or {}) do
    local cs = ch._section
    if cs then
      local c1 = tree:line_start_of(cs)
      for _, r in ipairs(ranges) do
        if r[1] == c1 then child_folded = true break end
      end
    end
    if child_folded then break end
  end
  if child_folded then
    local snapshot = sorted_folds(v)
    for _, r in ipairs(snapshot) do
      if r[1] >= first_line and r[2] <= clamped_end then fold.open(v, r[1]) end
    end
    echo.show("Subtree")
    return
  end
  if close_range_clamped(v, first_line, clamped_end) then
    snap_point_visible(v)
    echo.show("Folded")
  else
    echo.show("Nothing to fold")
  end
end

local function global_cycle_ranges(buf, tree, kind)
  local first, last = narrow_lines(buf)
  local out = {}
  for _, sec in ipairs(tree.sections) do
    local h = sec.heading
    if h then
      local sl = tree:line_start_of(sec)
      local e
      if kind == "overview" then
        if tree:parent(h) == nil then
          local _, se = tree:subtree(sec)
          e = math.min(se, last)
        end
      else
        local idx = tree:ord(sec)
        local next_sec = tree.sections[idx + 1]
        local next_line = next_sec and tree:line_start_of(next_sec) or (sl + sec.lines)
        e = math.min(next_line - 1, last)
      end
      if e and sl >= first and e > sl then out[#out + 1] = { sl, e } end
    end
  end
  table.sort(out, function(a, b)
    if a[1] ~= b[1] then return a[1] < b[1] end
    return a[2] < b[2]
  end)
  return out
end

commands.define("org_global_cycle", function()
  local v = view.current()
  local buf = v.buf
  local tree = tree_of(buf)
  local current = sorted_folds(v)
  local overview = global_cycle_ranges(buf, tree, "overview")
  local contents = global_cycle_ranges(buf, tree, "contents")
  local target, label
  if #current == 0 then
    target, label = overview, "Overview"
  elseif fold_ranges_equal(current, overview) then
    target, label = contents, "Contents"
  else
    target, label = {}, "All"
  end
  fold.open_all(v)
  for _, r in ipairs(target) do close_range_clamped(v, r[1], r[2]) end
  snap_point_visible(v)
  echo.show(label)
end, "Cycle Org global folding: overview, contents, all")

local function block_at_line(buf, tree, sec, line)
  local sl = tree:line_start_of(sec)
  local blocks = tree:blocks_sync(sec)
  for _, b in ipairs(blocks or {}) do
    if ORG.foldable_blocks[b.kind] and sl + b.line == line then
      local e = sl + b.end_line - 1
      if e > line and e < buf:line_count() then return line, e end
    end
  end
  return nil
end

commands.define("org_cycle", function()
  local v = view.current()
  local buf = v.buf
  local line = buf:byte_to_line(v:point())
  local tree = tree_of(buf)
  local sec = tree:section_at_line(line)
  if sec then
    local sl = tree:line_start_of(sec)
    if sec.heading and sl == line then
      heading_cycle(v, sec, line)
      return
    end
    local bs, be = block_at_line(buf, tree, sec, line)
    if bs then
      if fold.open(v, bs) then
        echo.show("Opened fold")
      elseif close_range_clamped(v, bs, be) then
        echo.show("Closed fold")
      end
      return
    end
  end
  commands.run("indent")
end, "Cycle an Org fold at point, or indent")

---------------------------------------------------------------------------
-- Headings
---------------------------------------------------------------------------

commands.define("org_meta_return", function()
  local buf, v = buffer.current(), view.current()
  if read_only(buf) then return end
  local tree = tree_of(buf)
  local line = buf:byte_to_line(v:point())
  local item = item_ctx_at(tree, line)
  if item then
    local p = parse_bullet(buf:line_text(item.first))
    local text
    if p and p.ordered then
      text = p.indent .. tostring((item.item.counter or 1) + 1) .. p.delim .. " "
    elseif p then
      text = p.indent .. p.marker .. " "
    else
      text = "- "
    end
    local pos = line_after(buf, item.last)
    if not in_narrow(buf, pos, pos) then echo.error("Outside narrowed region"); return end
    local _, newline = insert_line_after(buf, item.last, text)
    local tree2 = tree_of(buf)
    local sec2 = tree2:section_at_line(newline)
    if sec2 then renumber_lists(buf, tree2, sec2) end
    local le = select(2, buf:line_bounds(newline))
    v:set_point(le)
    v:deactivate_mark()
    return
  end
  local sec = current_heading(tree, line)
  local level = sec and sec.heading.level or 1
  local pos = line_after(buf, line)
  if not in_narrow(buf, pos, pos) then echo.error("Outside narrowed region"); return end
  local text = ORG.heading.prefix(level)
  local start = insert_line_after(buf, line, text)
  v:set_point(start + #text)
  v:deactivate_mark()
end, "Insert a new Org heading of the same level, or a new list item")

commands.define("org_ctrl_return", function()
  local buf, v = buffer.current(), view.current()
  if read_only(buf) then return end
  local tree = tree_of(buf)
  local line = buf:byte_to_line(v:point())
  local sec = current_heading(tree, line)
  if not sec then
    echo.show("No heading at point")
    return
  end
  local _, last = tree:subtree(sec)
  local pos = line_after(buf, last)
  if not in_narrow(buf, pos, pos) then echo.error("Outside narrowed region"); return end
  local text = ORG.heading.prefix(sec.heading.level)
  local start = insert_line_after(buf, last, text)
  v:set_point(start + #text)
  v:deactivate_mark()
end, "Insert a new Org heading after the current subtree")

commands.define("org_meta_return_checked", function()
  local buf, v = buffer.current(), view.current()
  if read_only(buf) then return end
  local tree = tree_of(buf)
  local line = buf:byte_to_line(v:point())
  local item = item_ctx_at(tree, line)
  if item then
    local p = parse_bullet(buf:line_text(item.first))
    local check = ORG.checkbox.off .. " "
    local text
    if p and p.ordered then
      text = p.indent .. tostring((item.item.counter or 1) + 1) .. p.delim .. " " .. check
    elseif p then
      text = p.indent .. p.marker .. " " .. check
    else
      text = check
    end
    local pos = line_after(buf, item.last)
    if not in_narrow(buf, pos, pos) then echo.error("Outside narrowed region"); return end
    local _, newline = insert_line_after(buf, item.last, text)
    local tree2 = tree_of(buf)
    local sec2 = tree2:section_at_line(newline)
    if sec2 then
      renumber_lists(buf, tree2, sec2)
      local tree3 = tree_of(buf)
      local sec3 = tree3:section_at_line(newline)
      local ctx3 = item_ctx_at(tree3, newline)
      local edits = {}
      if sec3 and ctx3 then collect_parent_updates(buf, tree3, sec3, ctx3.item, edits) end
      if #edits > 0 then apply_edits(buf, edits, { skip_outside = true }) end
    end
    local le = select(2, buf:line_bounds(newline))
    v:set_point(le)
    v:deactivate_mark()
    return
  end
  local sec = current_heading(tree, line)
  local level = sec and sec.heading.level or 1
  local pos = line_after(buf, line)
  if not in_narrow(buf, pos, pos) then echo.error("Outside narrowed region"); return end
  local text = ORG.heading.prefix(level) .. ORG.todo_keyword .. " "
  local start = insert_line_after(buf, line, text)
  v:set_point(start + #text)
  v:deactivate_mark()
end, "Insert a checked Org list item, or a TODO heading")

local function list_item_children(sec, item, tree)
  local out = {}
  for _, ch in ipairs(item.children or {}) do
    if ch.kind == "list" then
      for _, it in ipairs(ch.items) do out[#out + 1] = it end
    end
  end
  return out
end

local function change_heading_line(buf, line, delta)
  local ls = buf:line_to_byte(line)
  local e = ORG.heading.edit(ls, buf:line_text(line), delta)
  if not e then return false end
  if e[2] > e[1] then
    edit.delete(buf, e[1], e[2])
  else
    edit.insert(buf, e[1], e[3])
  end
  return true
end

commands.define("org_promote", function()
  local buf, v = buffer.current(), view.current()
  if read_only(buf) then return end
  local tree = tree_of(buf)
  local line = buf:byte_to_line(v:point())
  local sec = heading_section(tree, line)
  if sec then
    if sec.heading.level <= 1 then
      echo.error("Cannot promote below level 1")
      return
    end
    local saved = sorted_folds(v)
    local old_line, old_col = point_line_col(v, buf)
    change_heading_line(buf, line, -1)
    restore_folds_identity(v, saved)
    set_point_line_col(v, buf, old_line, old_col > 0 and old_col - 1 or 0)
    return
  end
  local ctx = item_ctx_at(tree, line)
  if ctx then
    local saved = sorted_folds(v)
    local old_line, old_col = point_line_col(v, buf)
    local old_ws = buf:line_text(ctx.first):match("^[ \t]*")
    if not change_item_indent(buf, tree, ctx, -1) then return end
    local tree2 = tree_of(buf)
    local sec2 = tree2:section_at_line(old_line)
    if sec2 then renumber_lists(buf, tree2, sec2) end
    restore_folds_identity(v, saved)
    local new_ws = buf:line_text(old_line):match("^[ \t]*")
    local col = old_col
    if old_col >= #old_ws then col = old_col + (#new_ws - #old_ws) end
    set_point_line_col(v, buf, old_line, math.max(0, col))
    return
  end
  echo.show("Not at a heading or list item")
end, "Promote an Org heading, or outdent a list item with its children")

commands.define("org_demote", function()
  local buf, v = buffer.current(), view.current()
  if read_only(buf) then return end
  local tree = tree_of(buf)
  local line = buf:byte_to_line(v:point())
  local sec = heading_section(tree, line)
  if sec then
    local saved = sorted_folds(v)
    local old_line, old_col = point_line_col(v, buf)
    change_heading_line(buf, line, 1)
    restore_folds_identity(v, saved)
    set_point_line_col(v, buf, old_line, old_col > 0 and old_col + 1 or 0)
    return
  end
  local ctx = item_ctx_at(tree, line)
  if ctx then
    local saved = sorted_folds(v)
    local old_line, old_col = point_line_col(v, buf)
    local old_ws = buf:line_text(ctx.first):match("^[ \t]*")
    if not change_item_indent(buf, tree, ctx, 1) then return end
    local tree2 = tree_of(buf)
    local sec2 = tree2:section_at_line(old_line)
    if sec2 then renumber_lists(buf, tree2, sec2) end
    restore_folds_identity(v, saved)
    local new_ws = buf:line_text(old_line):match("^[ \t]*")
    local col = old_col
    if old_col >= #old_ws then col = old_col + (#new_ws - #old_ws) end
    set_point_line_col(v, buf, old_line, math.max(0, col))
    return
  end
  echo.show("Not at a heading or list item")
end, "Demote an Org heading, or indent a list item with its children")

local function subtree_shift(v, line, delta)
  local buf = v.buf
  local sec = heading_section(tree_of(buf), line)
  if not sec then
    echo.show("Not on a heading")
    return
  end
  if delta < 0 and sec.heading.level <= 1 then
    echo.error("Cannot promote below level 1")
    return
  end
  local tree = tree_of(buf)
  local first_line, last_line = tree:subtree(sec)
  local idx0 = tree:ord(sec)
  local edits = {}
  local lo, hi = narrow.bounds(buf)
  for i = idx0, #tree.sections do
    local s = tree.sections[i]
    local sl = tree:line_start_of(s)
    if sl > last_line then break end
    if s.heading then
      local ls = buf:line_to_byte(sl)
      if ls < lo or ls > hi then
        echo.error("Outside narrowed region")
        return
      end
      local e = ORG.heading.edit(ls, buf:line_text(sl), delta)
      if e then edits[#edits + 1] = e end
    end
  end
  local saved = sorted_folds(v)
  local old_line, old_col = point_line_col(v, buf)
  local point_edited = false
  local old_ls = buf:line_to_byte(old_line)
  for _, e in ipairs(edits) do
    if e[1] == old_ls then point_edited = true break end
  end
  if not apply_edits(buf, edits) then return end
  restore_folds_identity(v, saved)
  local col = old_col
  if point_edited and old_col > 0 then col = old_col + delta end
  set_point_line_col(v, buf, old_line, math.max(0, col))
end

commands.define("org_promote_subtree", function()
  local buf, v = buffer.current(), view.current()
  if read_only(buf) then return end
  subtree_shift(v, buf:byte_to_line(v:point()), -1)
end, "Promote every heading in the current subtree")

commands.define("org_demote_subtree", function()
  local buf, v = buffer.current(), view.current()
  if read_only(buf) then return end
  subtree_shift(v, buf:byte_to_line(v:point()), 1)
end, "Demote every heading in the current subtree")

local function move_heading(v, line, delta)
  local buf = v.buf
  local tree = tree_of(buf)
  local sec = heading_section(tree, line)
  if not sec then
    echo.show("Not on a heading")
    return
  end
  local sidx = tree:ord(sec)
  local s = tree:line_start_of(sec)
  local _, e = tree:subtree(sec)
  local other_sec
  if delta < 0 then
    other_sec = tree:previous_sibling(sec.heading)
  else
    other_sec = tree:next_sibling(sec.heading)
  end
  if not other_sec then
    echo.show(delta < 0 and "No previous sibling" or "No next sibling")
    return
  end
  local osec = other_sec._section
  local os, oe
  if delta < 0 then
    os = tree:line_start_of(osec)
    local _, pe = tree:subtree(osec)
    oe = pe
  else
    os = tree:line_start_of(osec)
    local _, pe = tree:subtree(osec)
    oe = pe
  end
  local as, ae, bs, be
  if delta < 0 then
    as, ae, bs, be = os, oe, s, e
  else
    as, ae, bs, be = s, e, os, oe
  end
  if bs ~= ae + 1 then
    -- Sections are contiguous; be defensive anyway.
    echo.show("Sibling is not adjacent")
    return
  end
  local startA = buf:line_to_byte(as)
  local endB = line_after(buf, be)
  if not in_narrow(buf, startA, endB) then echo.error("Outside narrowed region"); return end
  local saved = sorted_folds(v)
  local old_line, old_col = point_line_col(v, buf)
  local map, rstart, rend = swap_blocks(buf, as, ae, bs, be)
  restore_folds_swapped(v, saved, map, rstart, rend)
  local new_line = map(old_line) or old_line
  set_point_line_col(v, buf, new_line, old_col)
end

---------------------------------------------------------------------------
-- List items
---------------------------------------------------------------------------

parse_bullet = function(text)
  local indent, rest = text:match("^([ \t]*)(.*)$")
  local chars = ORG.list.bullet_chars
  local delims = ORG.list.ordered_delims
  local marker, sep, after = rest:match("^([" .. chars .. "])([ \t]+)(.*)$")
  if marker then
    local heading_like = marker == "*" and #indent == 0
      and ORG.list.star_at_column_zero_is_heading
    if not heading_like then
      return { indent = indent, marker = marker, sep = sep, rest = after, ordered = false }
    end
  end
  local num, delim, sp, rest2 = rest:match("^(%d+)([" .. delims .. "])([ \t]+)(.*)$")
  if num then
    return { indent = indent, num = tonumber(num), digits = num, delim = delim,
      sep = sp, rest = rest2, ordered = true }
  end
  marker = rest:match("^([" .. chars .. "])$")
  if marker then
    return { indent = indent, marker = marker, sep = "", rest = "", ordered = false }
  end
  num, delim = rest:match("^(%d+)([" .. delims .. "])$")
  if num then
    return { indent = indent, num = tonumber(num), digits = num, delim = delim,
      sep = "", rest = "", ordered = true }
  end
  return nil
end

local function find_item_at(tree, sec, line)
  local rel = line - tree:line_start_of(sec)
  local blocks = tree:blocks_sync(sec)
  local best
  for _, b in ipairs(blocks or {}) do
    if b.kind == "item" then
      local endline = math.max(b.end_line, b.line + 1)
      if rel >= b.line and rel < endline then
        if not best or b.line >= best.line then best = b end
      end
    end
  end
  return best
end

item_ctx_at = function(tree, line)
  local sec = tree:section_at_line(line)
  if not sec then return nil end
  local item = find_item_at(tree, sec, line)
  if not item then return nil end
  local sl = tree:line_start_of(sec)
  local first = sl + item.line
  local last = sl + math.max(item.end_line, item.line + 1) - 1
  return { sec = sec, item = item, list = item.parent, first = first, last = last }
end

-- Renumbers ordered items (and runs of ordered items inside a mixed list) in one section,
-- honouring [@N] counters.  Line count never changes.
renumber_lists = function(buf, tree, sec)
  local sec_line = tree:line_start_of(sec)
  local blocks = tree:blocks_sync(sec)
  local edits = {}
  local lo, hi = narrow.bounds(buf)
  for _, b in ipairs(blocks or {}) do
    if b.kind == "list" then
      local prev = nil
      for _, it in ipairs(b.items) do
        if it.ordered then
          local ln = sec_line + it.line
          local ls = buf:line_to_byte(ln)
          local txt = buf:line_text(ln)
          local pre, digits = txt:match(ORG.list.number_pattern)
          if digits then
            local cookie = tonumber(txt:match(ORG.list.counter_pattern))
            local n
            if cookie then n = cookie
            elseif prev then n = prev + 1
            else n = it.counter or 1 end
            prev = n
            if tonumber(digits) ~= n then
              local s = ls + #pre
              if s >= lo and s + #digits <= hi then
                edits[#edits + 1] = { s, s + #digits, tostring(n) }
              end
            end
          else
            prev = nil
          end
        else
          prev = nil
        end
      end
    end
  end
  if #edits > 0 then apply_edits(buf, edits) end
end

change_item_indent = function(buf, tree, ctx, delta)
  local unit = config.indent_with_tabs and "\t" or string.rep(" ", math.max(1, config.indent_width))
  local unit_w = config.indent_with_tabs and 8 or math.max(1, config.indent_width)
  local first, last = ctx.first, ctx.last
  local item_text = buf:line_text(first)
  if delta < 0 and not item_text:match("^[ \t]") then
    echo.show("Cannot outdent item")
    return false
  end
  local edits = {}
  for l = first, last do
    local ls = buf:line_to_byte(l)
    local txt = buf:line_text(l)
    if not txt:match("^[ \t]*$") then
      if delta > 0 then
        edits[#edits + 1] = { ls, ls, unit }
      else
        local ws = txt:match("^[ \t]*")
        local remove
        if ws:sub(1, 1) == "\t" then
          remove = 1
        else
          local n = 0
          while n < #ws and n < unit_w and ws:sub(n + 1, n + 1) == " " do n = n + 1 end
          remove = n
        end
        if remove > 0 then edits[#edits + 1] = { ls, ls + remove, "" } end
      end
    end
  end
  local lo, hi = narrow.bounds(buf)
  for _, e in ipairs(edits) do
    if e[1] < lo or e[2] > hi then
      echo.error("Outside narrowed region")
      return false
    end
  end
  return apply_edits(buf, edits)
end

local function list_index(list, item)
  if not list or not list.items then return nil end
  for i = 1, #list.items do
    if list.items[i] == item then return i end
  end
  return nil
end

local function move_item(v, line, delta)
  local buf = v.buf
  local tree = tree_of(buf)
  local ctx = item_ctx_at(tree, line)
  if not ctx then
    echo.show("Not on a list item")
    return
  end
  local list = ctx.list
  local idx = list and list_index(list, ctx.item)
  if not idx then
    echo.show("Not on a list item")
    return
  end
  local other = list.items[idx + delta]
  if not other then
    echo.show(delta < 0 and "No previous item" or "No next item")
    return
  end
  local sl = tree:line_start_of(ctx.sec)
  local ofirst = sl + other.line
  local olast = sl + math.max(other.end_line, other.line + 1) - 1
  local as, ae, bs, be
  if delta < 0 then
    as, ae, bs, be = ofirst, olast, ctx.first, ctx.last
  else
    as, ae, bs, be = ctx.first, ctx.last, ofirst, olast
  end
  local startA = buf:line_to_byte(as)
  local endB = line_after(buf, be)
  if not in_narrow(buf, startA, endB) then echo.error("Outside narrowed region"); return end
  local saved = sorted_folds(v)
  local old_line, old_col = point_line_col(v, buf)
  local was_on_item_first = old_line == ctx.first
  local old_prefix = buf:line_text(ctx.first):match(ORG.list.line_prefix_pattern)
  local map, rstart, rend = swap_blocks(buf, as, ae, bs, be)
  restore_folds_swapped(v, saved, map, rstart, rend)
  local new_line = map(old_line) or old_line
  local item_line = map(ctx.first) or ctx.first
  local tree2 = tree_of(buf)
  local sec2 = tree2:section_at_line(new_line)
  if sec2 then renumber_lists(buf, tree2, sec2) end
  local new_prefix = buf:line_text(item_line):match(ORG.list.line_prefix_pattern)
  local col = old_col
  if was_on_item_first and old_prefix and new_prefix and old_col >= #old_prefix then
    col = old_col + (#new_prefix - #old_prefix)
  end
  set_point_line_col(v, buf, new_line, math.max(0, col))
end

commands.define("org_move_subtree_up", function()
  local buf, v = buffer.current(), view.current()
  if read_only(buf) then return end
  local line = buf:byte_to_line(v:point())
  local tree = tree_of(buf)
  if heading_section(tree, line) then
    move_heading(v, line, -1)
  else
    move_item(v, line, -1)
  end
end, "Move the current heading subtree or list item up past its sibling")

commands.define("org_move_subtree_down", function()
  local buf, v = buffer.current(), view.current()
  if read_only(buf) then return end
  local line = buf:byte_to_line(v:point())
  local tree = tree_of(buf)
  if heading_section(tree, line) then
    move_heading(v, line, 1)
  else
    move_item(v, line, 1)
  end
end, "Move the current heading subtree or list item down past its sibling")

---------------------------------------------------------------------------
-- Checkboxes and statistics cookies
---------------------------------------------------------------------------

local function next_cookie(text, from)
  local a = text:find(ORG.cookies.find_count, from)
  local b = text:find(ORG.cookies.find_percent, from)
  if a and b then return a < b and a or b end
  return a or b
end

local function cookie_edits_on_line(buf, line, done, total, edits)
  local ls, le = buf:line_bounds(line)
  local text = buf:read(ls, le - ls)
  local from = 1
  while true do
    local s = next_cookie(text, from)
    if not s then break end
    local e = text:find("]", s, true)
    if not e then break end
    local sub = text:sub(s, e)
    local repl
    local a, b = sub:match(ORG.cookies.match_count)
    if a then
      repl = string.format(ORG.cookies.format_count, done, total)
    else
      local p = sub:match(ORG.cookies.match_percent)
      if p then repl = string.format(ORG.cookies.format_percent, math.floor(done * 100 / total)) end
    end
    if repl and repl ~= sub then
      edits[#edits + 1] = { ls + s - 1, ls + e, repl }
    end
    from = e + 1
  end
end

local function item_checkbox_state(item)
  return item and item.checkbox or nil
end

local function count_children(sec, item)
  local kids = list_item_children(sec, item)
  local total, done = 0, 0
  for _, k in ipairs(kids) do
    local st = item_checkbox_state(k)
    if st then
      total = total + 1
      if st == "on" then done = done + 1 end
    end
  end
  return done, total
end

local function count_heading_items(sec, tree)
  local blocks = tree:blocks_sync(sec)
  local total, done = 0, 0
  for _, b in ipairs(blocks or {}) do
    if b.kind == "list" and b.parent == nil then
      for _, it in ipairs(b.items) do
        local st = item_checkbox_state(it)
        if st then
          total = total + 1
          if st == "on" then done = done + 1 end
        end
      end
    end
  end
  return done, total
end

collect_parent_updates = function(buf, tree, sec, item, edits)
  local sec_start = tree:start_of(sec)
  local ancestor = item and item.parent and item.parent.parent
  while ancestor and ancestor.kind == "item" do
    local done, total = count_children(sec, ancestor)
    if total > 0 then
      if ancestor.checkbox then
        local c = ORG.checkbox
        local want = done == total and c.on or (done == 0 and c.off or c.trans)
        local as = sec_start + ancestor.checkbox_start
        local ae = sec_start + ancestor.checkbox_finish
        if buf:read(as, ae - as) ~= want then
          edits[#edits + 1] = { as, ae, want }
        end
      end
      local aline = tree:line_start_of(sec) + ancestor.line
      cookie_edits_on_line(buf, aline, done, total, edits)
    end
    ancestor = ancestor.parent and ancestor.parent.parent
  end
  if sec.heading then
    local done, total = count_heading_items(sec, tree)
    if total > 0 then
      cookie_edits_on_line(buf, tree:line_start_of(sec), done, total, edits)
    end
  end
end

commands.define("org_toggle_checkbox", function()
  local buf, v = buffer.current(), view.current()
  if read_only(buf) then return end
  local line = buf:byte_to_line(v:point())
  local tree = tree_of(buf)
  local ctx = item_ctx_at(tree, line)
  if not ctx or not ctx.item.checkbox then
    echo.show("No checkbox at point")
    return
  end
  local lo, hi = narrow.bounds(buf)
  local sec_start = tree:start_of(ctx.sec)
  local cb_s = sec_start + ctx.item.checkbox_start
  local cb_e = sec_start + ctx.item.checkbox_finish
  if cb_s < lo or cb_e > hi then
    echo.error("Outside narrowed region")
    return
  end
  local old_line, old_col = point_line_col(v, buf)
  local cur = buf:read(cb_s, cb_e - cb_s)
  local new = cur == ORG.checkbox.off and ORG.checkbox.on or ORG.checkbox.off
  edit.replace(buf, cb_s, cb_e, new)

  local tree2 = tree_of(buf)
  local sec2 = tree2:section_at_line(line)
  local ctx2 = item_ctx_at(tree2, line)
  local edits = {}
  if sec2 and ctx2 then collect_parent_updates(buf, tree2, sec2, ctx2.item, edits) end
  if #edits > 0 then apply_edits(buf, edits, { skip_outside = true }) end
  set_point_line_col(v, buf, old_line, old_col)
  v:deactivate_mark()
end, "Toggle the Org checkbox at point and update parents and cookies")

---------------------------------------------------------------------------
-- Links
---------------------------------------------------------------------------

local function find_link_in_inline(node, rel)
  if (node.kind == "link" or node.kind == "url")
      and node.start <= rel and rel <= node.finish then
    return node
  end
  for _, ch in ipairs(node.children or {}) do
    local found = find_link_in_inline(ch, rel)
    if found then return found end
  end
end

local function link_at_pos(buf, tree, pos)
  local sec = tree:section_at(pos)
  if not sec then return nil end
  local sec_start = tree:start_of(sec)
  local rel = pos - sec_start
  local candidates = {}
  if sec.heading and rel >= sec.heading.start and rel <= sec.heading.finish then
    candidates[#candidates + 1] = sec.heading
  end
  local blocks = tree:blocks_sync(sec)
  for _, b in ipairs(blocks or {}) do
    if b.start <= rel and rel <= b.finish then
      local k = b.kind
      if k == "paragraph" or k == "table_cell" or k == "footnote_definition"
          or k == "verse" or k == "keyword" or k == "property"
          or (k == "item" and b.tag_start) then
        candidates[#candidates + 1] = b
      end
    end
  end
  table.sort(candidates, function(a, b)
    return (a.finish - a.start) < (b.finish - b.start)
  end)
  for _, node in ipairs(candidates) do
    local root = doc.inline(tree, node)
    if root then
      local link = find_link_in_inline(root, rel)
      if link then
        return {
          node = link, sec = sec,
          abs_start = sec_start + link.start,
          abs_finish = sec_start + link.finish,
          target = link.target or link.value,
        }
      end
    end
  end
  return nil
end

local function prompt_line(label, initial)
  return prompt.read(label, { initial = initial or "" })
end

commands.define("org_insert_link", function()
  local buf, v = buffer.current(), view.current()
  if read_only(buf) then return end
  local tree = tree_of(buf)
  local pos = v:point()
  local link = link_at_pos(buf, tree, pos)
  if link then
    local url = prompt_line("URL: ", link.target or "")
    if url == nil then return end
    if url == "" then echo.show("Empty link"); return end
    local desc = prompt_line("Description: ", link.node.description or "")
    if desc == nil then return end
    local text = ORG.link.format(url, desc)
    if not in_narrow(buf, link.abs_start, link.abs_finish) then
      echo.error("Outside narrowed region")
      return
    end
    edit.replace(buf, link.abs_start, link.abs_finish, text)
    v:set_point(link.abs_start + #text)
    v:deactivate_mark()
    return
  end
  local s, e = v:selection()
  local default_desc = s and buf:read(s, e - s) or ""
  local url = prompt_line("URL: ", "")
  if url == nil then return end
  if url == "" then echo.show("Empty link"); return end
  local desc = prompt_line("Description: ", default_desc)
  if desc == nil then return end
  local text = ORG.link.format(url, desc)
  if s then
    if not in_narrow(buf, s, e) then echo.error("Outside narrowed region"); return end
    edit.replace(buf, s, e, text)
    v:set_point(s + #text)
  else
    if not in_narrow(buf, pos, pos) then echo.error("Outside narrowed region"); return end
    edit.insert(buf, pos, text)
    v:set_point(pos + #text)
  end
  v:deactivate_mark()
end, "Insert or edit an Org link")

local function expand_link_path(buf, p)
  if p:sub(1, 1) == "~" then
    local home = os.getenv("HOME") or "~"
    p = home .. p:sub(2)
  end
  if p:sub(1, 1) ~= "/" then
    local dir
    if buf.path and buf.path ~= "" then
      dir = buf.path:match("^(.*)/") or "."
    else
      dir = os.getenv("PWD") or "."
    end
    p = dir .. "/" .. p
  end
  return buffer.normalize_path(p)
end

local function split_file_target(buf, target)
  local p = target
  local uri = ORG.link.file_uri_prefix
  local prefix = ORG.link.file_prefix
  if p:sub(1, #uri) == uri then
    p = p:sub(#uri + 1)
  elseif p:sub(1, #prefix) == prefix then
    p = p:sub(#prefix + 1)
  end
  local delim = ORG.link.search_delimiter
  local idx = p:find(delim, 1, true)
  local path, search
  if idx then
    path, search = p:sub(1, idx - 1), p:sub(idx + #delim)
  else
    path = p
  end
  if path == "" then path = buf.path or "" end
  return expand_link_path(buf, path), search
end

local function find_heading_by_title(tree, title)
  local ci
  for _, sec in ipairs(tree.sections) do
    local h = sec.heading
    if h then
      if h.title == title then return sec end
      if not ci and h.title:lower() == title:lower() then ci = sec end
    end
  end
  return ci
end

local function find_custom_id(tree, id)
  for _, sec in ipairs(tree.sections) do
    local blocks = tree:blocks_sync(sec)
    local sec_start = tree:start_of(sec)
    for _, b in ipairs(blocks or {}) do
      if (b.kind == "property" or b.kind == "keyword") and b.key == ORG.link.custom_id_key
          and b.value == id then
        if sec.heading then return sec_start end
        return sec_start + b.start
      end
    end
  end
  return nil
end

local function find_tag_target_in(children, sec_start, name)
  for _, node in ipairs(children or {}) do
    if node.kind == "tag_target" and node.value == name then
      return sec_start + node.start
    end
    if node.children then
      local found = find_tag_target_in(node.children, sec_start, name)
      if found then return found end
    end
  end
end

local function find_target(tree, name)
  for _, sec in ipairs(tree.sections) do
    local sec_start = tree:start_of(sec)
    if sec.heading then
      local root = doc.inline(tree, sec.heading)
      if root then
        local found = find_tag_target_in(root.children, sec_start, name)
        if found then return found end
      end
    end
    local blocks = tree:blocks_sync(sec)
    for _, b in ipairs(blocks or {}) do
      local root = doc.inline(tree, b)
      if root then
        local found = find_tag_target_in(root.children, sec_start, name)
        if found then return found end
      end
    end
  end
  return nil
end

local function jump_same_buffer(v, pos)
  xref.push()
  v:set_point(pos)
end

local function follow_file(buf, path, search)
  if not core.file.stat(path) then
    echo.error("No such file: " .. path)
    return
  end
  local same = buf.path and buffer.normalize_path(buf.path) == path
  local tb = buf
  if not same then
    xref.push()
    tb = require("cmd.files").visit(path)
    if not tb then return end
  else
    xref.push()
  end
  local v = view.current()
  local pos = 0
  if search and search ~= "" then
    if search:match("^%d+$") then
      local line = math.max(0, tonumber(search) - 1)
      if line >= tb:line_count() then line = tb:line_count() - 1 end
      pos = tb:line_to_byte(line)
    elseif search:sub(1, 1) == ORG.link.heading_prefix then
      local tree = tree_of(tb)
      local sec = find_heading_by_title(tree, search:sub(2))
      if sec then
        pos = tree:start_of(sec)
      else
        echo.show("Heading not found: " .. search:sub(2))
      end
    elseif search:sub(1, 1) == ORG.link.custom_id_prefix then
      local tree = tree_of(tb)
      pos = find_custom_id(tree, search:sub(2)) or 0
    else
      local tree = tree_of(tb)
      pos = find_target(tree, search) or 0
    end
  end
  v:set_point(pos)
end

local function follow_web(buf, target)
  local opener = vars.get("org_link_opener") or "xdg-open"
  local p, message = proc.start({
    cmd = { opener, target },
    on_stderr = function() end,
  })
  if not p then echo.error(message or ("Cannot run " .. opener)) end
end

commands.define("org_open_link", function()
  local buf, v = buffer.current(), view.current()
  local tree = tree_of(buf)
  local link = link_at_pos(buf, tree, v:point())
  if not link then
    echo.show("No link at point")
    return
  end
  local target = link.target
  if not target or target == "" then
    echo.show("Empty link")
    return
  end
  local low = target:lower()
  for _, pat in ipairs(ORG.link.forbidden_prefixes) do
    if low:match(pat) then
      echo.error("Refusing to run link: " .. target)
      return
    end
  end
  for _, pat in ipairs(ORG.link.web_prefixes) do
    if low:match(pat) then
      follow_web(buf, target)
      return
    end
  end
  if target:sub(1, 1) == ORG.link.heading_prefix then
    local title = target:sub(#ORG.link.heading_prefix + 1)
    local sec = find_heading_by_title(tree, title)
    if not sec then echo.error("Heading not found: " .. title); return end
    jump_same_buffer(v, tree:start_of(sec))
    return
  end
  if target:sub(1, 1) == ORG.link.custom_id_prefix then
    local id = target:sub(#ORG.link.custom_id_prefix + 1)
    local pos = find_custom_id(tree, id) or find_target(tree, target)
    if not pos then echo.error("Target not found: " .. target); return end
    jump_same_buffer(v, pos)
    return
  end
  local fprefix = ORG.link.file_prefix
  if low:sub(1, #fprefix) == fprefix then
    local path, search = split_file_target(buf, target)
    follow_file(buf, path, search)
    return
  end
  if target:match("^[%a][%w+.-]*:") then
    echo.error("Unsupported link: " .. target)
    return
  end
  local path_like = target:match("^/") or target:match("^~/") or target:match("^%.%.?/")
    or target:match("%.[%w]+$")
  if path_like then
    local path, search = split_file_target(buf, target)
    follow_file(buf, path, search)
    return
  end
  local pos = find_target(tree, target)
  if pos then
    jump_same_buffer(v, pos)
    return
  end
  local path, search = split_file_target(buf, target)
  if core.file.stat(path) then
    follow_file(buf, path, search)
    return
  end
  echo.error("Target not found: " .. target)
end, "Follow the Org link at point")

---------------------------------------------------------------------------
-- Emphasis
---------------------------------------------------------------------------

local function word_bounds(buf, pos)
  local len = buf:len()
  local s, e = pos, pos
  while s > 0 do
    local p = buf:prev_char(s)
    local c = buf:read(p, s - p)
    if c:match("%s") then break end
    s = p
  end
  while e < len do
    local n = buf:next_char(e)
    local c = buf:read(e, n - e)
    if c:match("%s") then break end
    e = n
  end
  return s, e
end

commands.define("org_emphasize", function()
  local buf, v = buffer.current(), view.current()
  if read_only(buf) then return end
  echo.show("Emphasis marker: ")
  local key = keymap.read_key()
  if not key then return end
  echo.clear()
  if not ORG.emphasis_markers[key] then
    echo.error("Not an emphasis marker: " .. tostring(key))
    return
  end
  local s, e = v:selection()
  if not s then
    s, e = word_bounds(buf, v:point())
    if s == e then
      echo.show("No selection or word at point")
      return
    end
  end
  local lo, hi = narrow.bounds(buf)
  if s < lo or e > hi then
    echo.error("Outside narrowed region")
    return
  end
  local m = key
  local sel = buf:read(s, e - s)
  local ml = #m
  if #sel >= 2 * ml and sel:sub(1, ml) == m and sel:sub(-ml) == m then
    local inner = sel:sub(ml + 1, #sel - ml)
    edit.replace(buf, s, e, inner)
    v:set_point(s + #inner)
  elseif s - ml >= lo and e + ml <= hi
      and buf:read(s - ml, ml) == m and buf:read(e, ml) == m then
    edit.replace(buf, s - ml, e + ml, sel)
    v:set_point(s - ml + #sel)
  else
    edit.replace(buf, s, e, m .. sel .. m)
    v:set_point(s + #m + #sel + #m)
  end
  v:deactivate_mark()
end, "Wrap or unwrap the selection in Org emphasis markers")

---------------------------------------------------------------------------
-- Heading list
---------------------------------------------------------------------------

commands.define("org_headings", function()
  local buf = buffer.current()
  local tree = tree_of(buf)
  local places = {}
  for _, sec in ipairs(tree.sections) do
    local h = sec.heading
    if h then
      local line = tree:line_start_of(sec)
      local ls, le = buf:line_bounds(line)
      local title = h.title
      if title == "" then title = (buf:line_text(line):gsub(ORG.heading.strip_pattern, "")) end
      places[#places + 1] = {
        buf = buf, pos = ls, finish = le,
        text = string.rep(" ", (h.level - 1) * 2) .. title,
        note = tostring(line + 1),
      }
    end
  end
  if #places == 0 then
    echo.show("No headings")
    return
  end
  xref.pick("heading", places, { source = { styles = { "orderless" } } })
end, "Pick an Org heading with preview")

---------------------------------------------------------------------------
-- Mode and keymap
---------------------------------------------------------------------------

local org_map = keymap.new()
keymap.bind(org_map, "tab", "org_cycle")
keymap.bind(org_map, "S-tab", "org_global_cycle")
keymap.bind(org_map, "M-enter", "org_meta_return")
keymap.bind(org_map, "M-S-enter", "org_meta_return_checked")
keymap.bind(org_map, "C-enter", "org_ctrl_return")
keymap.bind(org_map, "M-left", "org_promote")
keymap.bind(org_map, "M-right", "org_demote")
keymap.bind(org_map, "M-S-left", "org_promote_subtree")
keymap.bind(org_map, "M-S-right", "org_demote_subtree")
keymap.bind(org_map, "M-up", "org_move_subtree_up")
keymap.bind(org_map, "M-down", "org_move_subtree_down")
keymap.bind(org_map, "C-c C-c", "org_toggle_checkbox")
keymap.bind(org_map, "C-c C-l", "org_insert_link")
keymap.bind(org_map, "C-c C-o", "org_open_link")
keymap.bind(org_map, "C-c C-x C-f", "org_emphasize")
keymap.bind(org_map, "C-c C-j", "org_headings")
keymap.bind(org_map, "M-g i", "org_headings")

modes.define_major("org-mode", {
  label = "Org",
  keymap = org_map,
  auto_mode = ORG.auto_mode,
  pairs = { ["("] = ")", ["["] = "]", ["{"] = "}", ['"'] = '"', ["`"] = "`" },
  indent_open = {},
  indent_close = {},
  comment_start = "#",
  doc = "Major mode for editing Org documents.",
  cleanup = clear_org_decor,
})

return M
