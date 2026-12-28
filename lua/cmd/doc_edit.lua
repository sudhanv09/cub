-- cmd.org: Org-mode editing commands: colours, folding, headings, lists, links, emphasis
-- and a heading picker.
--
-- Format-specific bits (node kinds, inline faces, foldable blocks) sit in the small ORG
-- table; Markdown commands can add their own table beside it later.
--
-- Commands (Org-mode keys)
--   doc_cycle              TAB       fold a heading (folded/children/subtree), toggle a
--                                    block or drawer at its first line, else indent
--   doc_global_cycle       S-TAB     cycle overview, contents, all
--   doc_meta_return        M-RET     new heading of the same level, or new list item
--   doc_ctrl_return        C-RET     new heading after the current subtree
--   doc_promote            M-Left    promote a heading, or outdent a list item
--   doc_demote             M-Right   demote a heading, or indent a list item
--   doc_promote_subtree    M-S-Left  promote every heading in the subtree
--   doc_demote_subtree     M-S-Right demote every heading in the subtree
--   doc_move_subtree_up    M-Up      move the subtree (or list item) past its sibling
--   doc_move_subtree_down  M-Down    move the subtree (or list item) past its sibling
--   doc_toggle_checkbox    C-c C-c   toggle a checkbox and update parents and cookies
--   doc_insert_link        C-c C-l   insert or edit a link (URL, then description)
--   doc_open_link          C-c C-o   follow the link at point
--   doc_emphasize          C-c C-x C-f  followed by * / _ = ~ +: wrap or unwrap
--   doc_headings           C-c C-j, M-g i  pick a heading with preview
--
-- In a table TAB, S-TAB, the Meta-arrows and C-c C-c work on its cells: see cmd.doc_table.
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
local org_agenda = require "org_agenda"
local decor = require "decor"
local narrow = require "narrow"
local xref = require "xref"
local config = require "config"
local proc = require "proc"
local doc_table = require "cmd.doc_table"

local M = {}

local item_ctx_at, parse_bullet, renumber_lists, change_item_indent, collect_parent_updates, list_index, setext_underline_kind

vars.define("org_link_opener", {
  default = nil,
  type = { nullable = "string" },
  doc = "Program that opens web links (nil: xdg-open).",
})

-- Format-specific syntax.  Everything a second format (Markdown) changes about the
-- text syntax lives here; the structural commands below operate on the shared document
-- model and this table.
local ORG = {
  auto_mode = { "%.org$", "%.org_archive$" },
  heading = {
    min_level = 1, max_level = nil,
    prefix = function(level) return string.rep("*", level) .. " " end,
    line_count = function(sec) return 1 end,
    fold_line = function(tree, sec) return tree:line_start_of(sec) end,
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
  todo_keyword = true,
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
  emphasis_keys = {
    ["*"] = "bold", ["/"] = "italic", ["_"] = "underline", ["="] = "verbatim",
    ["~"] = "code", ["+"] = "strike",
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

-- Markdown syntax table.  Same fields as ORG; format-specific functions are attached
-- below once their helpers exist.
local MD = {
  auto_mode = { "%.md$", "%.markdown$", "%.mdown$" },
  heading = {
    min_level = 1, max_level = 6,
    prefix = function(level) return string.rep("#", level) .. " " end,
    line_count = function(sec) return sec.heading_lines or 1 end,
    fold_line = function(tree, sec)
      return tree:line_start_of(sec) + (sec.heading_lines or 1) - 1
    end,
    strip_pattern = "^[ \t]*#+[ \t]*",
  },
  list = {
    bullet_chars = "-+*",
    star_at_column_zero_is_heading = false,
    ordered_delims = ".)",
    number_pattern = "^([ \t]*)(%d+)[.)]",
    line_prefix_pattern = "^[ \t]*%d+[.)]",
    counter_pattern = nil,
  },
  checkbox = { off = "[ ]", on = "[x]", trans = nil },
  cookies = nil,
  todo_keyword = nil,
  link = {
    format = function(url, desc)
      local text = desc ~= "" and desc or url
      local dest = url
      if dest:find("[%s%(%)<>]") then dest = "<" .. dest .. ">" end
      return "[" .. text .. "](" .. dest .. ")"
    end,
    web_prefixes = { "^https?://", "^ftp://", "^mailto:" },
    forbidden_prefixes = { "^shell:", "^elisp:" },
  },
  emphasis_keys = {
    b = "bold", i = "italic", c = "code", s = "strike",
    ["~"] = "strike", ["`"] = "code",
  },
  foldable_blocks = { code_block = true, quote = true, html_block = true },
  block_body_kinds = { code_block = true },
  block_marker_kinds = {},
  inline_face = {
    bold = "org_strong",
    italic = "org_italic",
    strike = "org_strike",
    code = "org_code",
    link = "org_link",
    url = "org_link",
    image = "org_link",
  },
}

local FORMATS = { org = ORG, markdown = MD }

local function format_for_tree(tree)
  return FORMATS[tree and tree.format or "org"] or ORG
end

local function format_for_buf(buf)
  local mode = buf and buf.major_mode or ""
  if mode == "markdown-mode" then return MD end
  if buf and buf.path and buf.path:lower():match("%.md$") then return MD end
  return ORG
end

local HL_NS = "org"

---------------------------------------------------------------------------
-- Small helpers
---------------------------------------------------------------------------

local function light_tree_of(buf)
  local tree = doc.for_buffer(buf):tree()
  if tree.finish_pending then tree:finish_pending() end
  return tree
end

-- Markdown sections get their heading object when the section body is parsed.
-- Commands that inspect headings need all of them ready; visible highlighting does not.
local function ensure_headings(tree)
  if tree.format ~= "markdown" then return end
  for _, sec in ipairs(tree.sections) do
    if sec.has_heading and not sec.heading then tree:blocks_sync(sec) end
  end
end

local function tree_of(buf)
  local tree = light_tree_of(buf)
  ensure_headings(tree)
  return tree
end

---------------------------------------------------------------------------
-- Markdown heading-structure guard
--
-- Structure commands build their edits first.  Before any edit is applied, the candidate
-- text of a window around the edit (from a clean section start before it through one full
-- clean section after it) is parsed with the document model and its headings compared with
-- what the command intends.  A clean section start is a top-level context with no open
-- fence, HTML block, quote, list or front matter, so parsing that window starts with the
-- same state as the full document.  The window is a few sections, not the whole document,
-- so the cost stays small on a 1 MB file.  Refusing before applying any edit also leaves no
-- undo step behind and keeps markers/folds untouched.
---------------------------------------------------------------------------

local function md_clean_state(sec)
  local st = sec and sec.state
  if not st then return true end
  return not st.fence_char and not st.html and not st.quote and not st.list_indent and not st.front
end

local function headings_in_sections(tree, first_idx, last_idx)
  local out = {}
  for i = first_idx, last_idx do
    local sec = tree.sections[i]
    if sec and sec.has_heading and not sec.heading then tree:blocks_sync(sec) end
    local h = sec and sec.heading
    if sec and not h and sec.has_heading then
      -- A leading-space ATX heading: the section knows it has a heading but the block
      -- parser keeps the block (start after the spaces) instead of promoting it.
      for _, b in ipairs(sec.blocks or {}) do
        if b.kind == "heading" and b.parent == nil then h = b; break end
      end
    end
    if h then
      out[#out + 1] = {
        level = h.level,
        title = h.title or "",
        line = tree:line_start_of(sec) + (h.line or 0),
      }
    end
  end
  return out
end

local function headings_of_tree(tree)
  return headings_in_sections(tree, 1, #tree.sections)
end

local function headings_same(a, b)
  if #a ~= #b then return false end
  for i = 1, #a do
    if a[i].level ~= b[i].level or a[i].title ~= b[i].title then return false end
  end
  return true
end

local function heading_counts(heads)
  local counts, order = {}, {}
  for _, h in ipairs(heads) do
    local k = tostring(h.level) .. "\0" .. h.title
    if not counts[k] then order[#order + 1] = k; counts[k] = 0 end
    counts[k] = counts[k] + 1
  end
  return counts, order
end

local function headings_multiset_same(a, b)
  local ca = heading_counts(a)
  local cb = heading_counts(b)
  for k, n in pairs(ca) do if cb[k] ~= n then return false end end
  for k in pairs(cb) do if ca[k] == nil then return false end end
  return true
end

local function md_heading_mismatch(expected, actual)
  if #actual < #expected then
    return "the section has an unclosed code block or container and would swallow a heading"
  elseif #actual > #expected then
    return "a fence or container would end early and expose a heading"
  end
  for i = 1, math.min(#expected, #actual) do
    local e, a = expected[i], actual[i]
    if e.title ~= a.title then return "a heading title would change" end
    if e.level ~= a.level then return "a heading level would change" end
    return "the heading order would change"
  end
  return "the heading structure would change"
end

-- Verify that `edits` ({start, finish, text} in old coordinates) leave the Markdown heading
-- structure as `expect` describes.  expect.kind:
--   "same"     exact sequence of (level, title) unchanged
--   "multiset" the same headings exist; order may change (moving a heading subtree)
--   "levels"   same sequence; headings starting on from_line..to_line get level + delta
--   "insert"   the same sequence plus one heading inserted after old line `after_line`
local function md_guard_edits(buf, tree, fmt, edits, expect, action)
  if fmt ~= MD or #edits == 0 then return true end
  local secs = tree.sections
  if #secs == 0 then return true end

  -- Old byte range touched by the edits.
  local emin, emax = edits[1][1], edits[1][2]
  for i = 2, #edits do
    if edits[i][1] < emin then emin = edits[i][1] end
    if edits[i][2] > emax then emax = edits[i][2] end
  end
  local sec0 = tree:section_at(emin)
  local sidx = sec0 and tree:ord(sec0) or 1
  if sidx > 1 then sidx = sidx - 1 end
  while sidx > 1 and not md_clean_state(secs[sidx]) do sidx = sidx - 1 end

  local probe = emax > emin and emax - 1 or emin
  local sec1 = tree:section_at(probe)
  local eidx = sec1 and tree:ord(sec1) or #secs
  if eidx < 1 then eidx = 1 end
  local last_idx = math.min(#secs, eidx + 1)

  local ws = tree:start_of(secs[sidx])
  local old_we
  if last_idx < #secs then old_we = tree:start_of(secs[last_idx + 1]) else old_we = buf:len() end

  -- Build the candidate text of the window in old coordinates.
  local sorted = {}
  for i = 1, #edits do sorted[i] = { edits[i][1], edits[i][2], edits[i][3] or "" } end
  table.sort(sorted, function(a, b)
    if a[1] ~= b[1] then return a[1] < b[1] end
    return a[2] < b[2]
  end)
  local parts, cur = {}, ws
  for i = 1, #sorted do
    local e = sorted[i]
    if e[1] < ws or e[2] > old_we then return true end
    if e[1] > cur then parts[#parts + 1] = buf:read(cur, e[1] - cur) end
    parts[#parts + 1] = e[3]
    cur = e[2]
  end
  if old_we > cur then parts[#parts + 1] = buf:read(cur, old_we - cur) end
  local candidate = table.concat(parts)

  local ctree = doc.parse(candidate, "markdown")
  local actual = headings_of_tree(ctree)
  local old_window = headings_in_sections(tree, sidx, last_idx)
  local expected = {}
  for i = 1, #old_window do
    local h = old_window[i]
    expected[i] = { level = h.level, title = h.title, line = h.line }
  end

  local ok
  if expect.kind == "multiset" then
    ok = headings_multiset_same(expected, actual)
    if not ok then
      if #actual < #expected then
        echo.error(action .. ": the section has an unclosed code block or container and would swallow a heading")
      elseif #actual > #expected then
        echo.error(action .. ": a fence or container would end early and expose a heading")
      else
        echo.error(action .. ": a heading title would change")
      end
      return false
    end
    return true
  elseif expect.kind == "levels" then
    for _, h in ipairs(expected) do
      if h.line >= expect.from_line and h.line <= expect.to_line then
        h.level = h.level + expect.delta
      end
    end
  elseif expect.kind == "insert" then
    local at = #expected + 1
    for i = 1, #expected do
      if expected[i].line > expect.after_line then at = i; break end
    end
    table.insert(expected, at, { level = expect.level, title = expect.title or "" })
  end

  if not headings_same(expected, actual) then
    echo.error(action .. ": " .. md_heading_mismatch(expected, actual))
    return false
  end
  return true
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

local function line_insert_edit(buf, ins_line, text)
  local ends_nl = ins_line + 1 < buf:line_count()
  local pos = line_after(buf, ins_line)
  local inserted = ends_nl and (text .. "\n") or ("\n" .. text)
  return pos, inserted, ends_nl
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
  local pos, inserted, ends_nl = line_insert_edit(buf, line, text)
  edit.insert(buf, pos, inserted)
  if ends_nl then return pos, line + 1 end
  return pos + 1, line + 1
end

local function guard_line_insert(buf, tree, fmt, ins_line, text, expect, action)
  local pos, inserted = line_insert_edit(buf, ins_line, text)
  return md_guard_edits(buf, tree, fmt, { { pos, pos, inserted } }, expect, action)
end

-- When point is inside a closed Markdown fenced code block, inserting a heading right
-- after the current line would put it inside the fence.  The closing fence line is the
-- safe place to insert after; nil means the fence is unclosed (no safe place).
local function md_closed_fence_end(buf, tree, sec, line)
  if not sec or tree.format ~= "markdown" then return nil end
  local sl = tree:line_start_of(sec)
  local rel = line - sl
  for _, b in ipairs(tree:blocks_sync(sec) or {}) do
    if b.kind == "front_matter" and rel >= b.line and rel < b.end_line then
      local last = sl + b.end_line - 1
      if last >= sl and last < buf:line_count() then
        local close = buf:line_text(last)
        if close == "---" or close == "..." then return last end
      end
      return nil
    elseif b.kind == "code_block" and b.fenced and rel >= b.line and rel < b.end_line then
      local last = sl + b.end_line - 1
      if last >= sl and last < buf:line_count() then
        local open = buf:line_text(sl + b.line)
        local nind = #open:match("^ *")
        local rest = open:sub(nind + 1)
        local ch = rest:sub(1, 1)
        local run = (ch == "`" or ch == "~") and rest:match(ch == "`" and "^`+" or "^~+") or nil
        if run and #run >= 3 then
          local close = buf:line_text(last)
          local cind = #close:match("^ *")
          local cres = close:sub(cind + 1)
          local crun = (cind <= 3) and cres:match(ch == "`" and "^([`]+)%s*$" or "^([~]+)%s*$") or nil
          if crun and #crun >= #run then return last end
        end
      end
      return nil
    end
  end
  return nil
end

-- Candidate edits for the indent command's fallback on TAB (an insert at point without a
-- selection, or one indent unit at the start of each selected non-empty line).
local function md_indent_unit(buf, pos)
  if config.indent_with_tabs then return "\t" end
  local width = math.max(1, config.indent_width)
  local tw = vars.get("tab_width") or config.ui.tab_width
  local col = buf:column(pos, tw)
  return string.rep(" ", width - col % width)
end

local function guard_indent_fallback(buf, tree, fmt)
  if fmt ~= MD then return true end
  local v = view.current()
  local s, e = v:selection()
  local edits = {}
  if not s then
    local pos = v:point()
    edits[1] = { pos, pos, md_indent_unit(buf, pos) }
  else
    local first, last = buf:byte_to_line(s), buf:byte_to_line(e)
    if last > first and e == buf:line_to_byte(last) then last = last - 1 end
    local lo, hi = narrow.bounds(buf)
    for line = last, first, -1 do
      local ls, le = buf:line_bounds(line)
      if le > ls and ls >= lo and ls <= hi then
        edits[#edits + 1] = { ls, ls, md_indent_unit(buf, ls) }
      end
    end
  end
  return md_guard_edits(buf, tree, fmt, edits, { kind = "same" }, "Not indented")
end

local function heading_line_count(tree, sec, fmt)
  return (fmt or format_for_tree(tree)).heading.line_count(sec)
end

local function heading_section(tree, line)
  local sec = tree:section_at_line(line)
  if not sec or not sec.heading then return nil end
  local sl = tree:line_start_of(sec)
  local n = sec.heading_lines or 1
  if line >= sl and line < sl + n then return sec end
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

-- Markdown block swap: preserves lines, inserts blank lines where adjacency would turn a
-- setext heading / thematic break into something else, and returns a full line map.
local function swap_blocks_md(buf, as, ae, bs, be, tree, expect, action)
  local setext, heading_lines = {}, {}
  for _, sec in ipairs(tree.sections) do
    if sec.heading then
      local sl = tree:line_start_of(sec)
      if sec.heading.setext then setext[sl] = true end
      local n = sec.heading_lines or 1
      for l = sl, sl + n - 1 do heading_lines[l] = true end
    end
  end
  local function lines_of(l1, l2)
    local out = {}
    for l = l1, l2 do out[#out + 1] = buf:line_text(l) end
    return out
  end
  local A = lines_of(as, ae)
  local M = (ae + 1 <= bs - 1) and lines_of(ae + 1, bs - 1) or {}
  local B = lines_of(bs, be)
  local function needs_blank(left, left_line, right_first, right_second, right_setext)
    if not left or left:match("^[ \t]*$") then return false end
    if left_line and heading_lines[left_line] then return false end
    if setext_underline_kind(left) then return false end
    if right_setext then return true end
    if not right_first or right_first:match("^[ \t]*$") then return false end
    if setext_underline_kind(right_first) then return true end
    if right_second and setext_underline_kind(right_second)
        and not setext_underline_kind(right_first) then
      return true
    end
    return false
  end
  local recs = {}
  local function push(text, old_line) recs[#recs + 1] = { text = text, old_line = old_line } end
  local prefix_line = as > 0 and buf:line_text(as - 1) or nil
  if needs_blank(prefix_line, as - 1, B[1], B[2], setext[bs]) then push("", nil) end
  local b_start = #recs + 1
  for i, t in ipairs(B) do push(t, bs + i - 1) end
  local b_last = B[#B]
  local a_start_idx = #recs + 1
  if #M > 0 then
    if needs_blank(b_last, be, M[1], M[2], false) then push("", nil) end
    local m_start = #recs + 1
    for i, t in ipairs(M) do push(t, ae + i) end
    local m_last = M[#M]
    if needs_blank(m_last, bs - 1, A[1], A[2], setext[as]) then push("", nil) end
    a_start_idx = #recs + 1
    for i, t in ipairs(A) do push(t, as + i - 1) end
  else
    if needs_blank(b_last, be, A[1], A[2], setext[as]) then push("", nil) end
    a_start_idx = #recs + 1
    for i, t in ipairs(A) do push(t, as + i - 1) end
  end
  local a_last = A[#A]
  local suffix_first, suffix_second
  if be + 1 <= buf:line_count() - 1 then
    suffix_first = buf:line_text(be + 1)
    if be + 2 <= buf:line_count() - 1 then suffix_second = buf:line_text(be + 2) end
  end
  if needs_blank(a_last, ae, suffix_first, suffix_second, setext[be + 1]) then push("", nil) end
  local startA = buf:line_to_byte(as)
  local endB = line_after(buf, be)
  local had_nl = endB > 0 and buf:read(endB - 1, 1) == "\n"
  local texts = {}
  for i, r in ipairs(recs) do texts[i] = r.text end
  local new_text = table.concat(texts, "\n") .. (had_nl and "\n" or "")
  if not md_guard_edits(buf, tree, MD, { { startA, endB, new_text } }, expect, action) then
    return nil
  end
  edit.replace(buf, startA, endB, new_text)
  local old_count = be - as + 1
  local delta = #recs - old_count
  local map_by_old = {}
  for idx, r in ipairs(recs) do
    if r.old_line then map_by_old[r.old_line] = as + idx - 1 end
  end
  local function map(L)
    if L < as then return L end
    if L <= be then return map_by_old[L] end
    return L + delta
  end
  return map, as, be, delta
end

local function restore_folds_identity(v, saved)
  if #saved == 0 then return end
  fold.open_all(v)
  local n = v.buf:line_count()
  for _, r in ipairs(saved) do
    if r[1] >= 0 and r[2] > r[1] and r[2] < n then fold.close(v, r[1], r[2]) end
  end
end

local function restore_folds_swapped(v, saved, map, region_start, region_end, line_delta)
  if #saved == 0 then return end
  fold.open_all(v)
  local n = v.buf:line_count()
  for _, r in ipairs(saved) do
    local s, e = r[1], r[2]
    local ns, ne
    if s < region_start and e >= region_end then
      ns, ne = s, e + (line_delta or 0)
    else
      local ms, me = map(s), map(e)
      if ms and me and ms < me then
        ns, ne = ms, me
      elseif not ms and not me then
        ns, ne = s, e
      end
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

local function item_checkbox_range(buf, sec, sec_start, sl, b, fmt)
  if not b.checkbox then return nil end
  if fmt == ORG and b.checkbox_start then
    return sec_start + b.checkbox_start, sec_start + b.checkbox_finish
  end
  if fmt == MD then
    local abs_line = sl + b.line
    local line_text = buf:line_text(abs_line)
    local s = line_text:find("%[[ xX]%]")
    if not s then return nil end
    local ls = buf:line_to_byte(abs_line)
    return ls + s - 1, ls + s - 1 + 3
  end
  return nil
end

local function compute_spans(buf, tree, first_line, last_line)
  local fmt = format_for_tree(tree)
  local done_states = fmt == ORG and org_agenda.todo_states(tree).done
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
        local face = fmt.inline_face[child.kind]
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
    local blocks = tree:blocks(sec)
    local h = sec.heading
    local hcount = fmt.heading.line_count(sec)
    if h and sl + hcount - 1 >= first_line and sl <= last_line then
      local face = "org_heading_" .. math.min(math.max(h.level, 1), 6)
      for hl = sl, sl + hcount - 1 do
        if hl >= first_line and hl <= last_line then
          local ls, le = buf:line_bounds(hl)
          add(ls, le, face, 0)
          if fmt == ORG and hl == sl then
            local line_text = buf:read(ls, le - ls)
            if h.todo then
              local prefix = line_text:sub(1, h.title_start)
              local ts = prefix:find(h.todo, 1, true)
              if ts then
                add(ls + ts - 1, ls + ts - 1 + #h.todo, "org_todo_keyword", 1)
              end
              if done_states[h.todo] and h.title_finish > h.title_start then
                add(ls + h.title_start, ls + h.title_finish, "org_done_heading", 0)
              end
            end
            if h.tag_ranges and #h.tag_ranges > 0 then
              local first_tag = h.tag_ranges[1]
              local last_tag = h.tag_ranges[#h.tag_ranges]
              local gs = math.max(0, first_tag.start - 1)
              local ge = math.min(#line_text, last_tag.finish + 1)
              if ge > gs then add(ls + gs, ls + ge, "org_tag", 1) end
            end
          end
        end
      end
      local root = doc.inline(tree, h)
      if root then walk_inline(root.children, sec_start, 1) end
    end
    if blocks then
      for _, b in ipairs(blocks) do
        local bl = sl + b.line
        local bel = sl + b.end_line - 1
        if bel >= first_line and bl <= last_line then
          local bs = sec_start + b.start
          local bf = sec_start + b.finish
          local kind = b.kind
          if fmt == ORG then
            if kind == "keyword" then
              add(bs, bf, "org_keyword", 0)
            elseif kind == "comment" or kind == "comment_block" then
              add(bs, bf, "org_comment", 0)
            elseif kind == "drawer" or kind == "properties" then
              add(bs, bf, "org_drawer", 0)
            elseif kind == "planning" then
              local ptext = buf:read(bs, bf - bs)
              for _, pattern in ipairs({ "SCHEDULED:%s*<[^>]*>", "DEADLINE:%s*<[^>]*>", "CLOSED:%s*%[[^%]]*%]" }) do
                local ps, pe = ptext:find(pattern)
                if ps then add(bs + ps - 1, bs + pe, "org_scheduled", 0) end
              end
            end
            local bbl = sl + (b.body_line or b.line)
            if bbl > bl then
              for al = bl, bbl - 1 do
                local als, ale = buf:line_bounds(al)
                add(als, ale, "org_keyword", 0)
              end
            end
            if fmt.block_marker_kinds[kind] then
              local l1s, l1e = buf:line_bounds(bbl)
              add(l1s, l1e, "org_block_marker", 0)
              if bel > bbl then
                local l2s, l2e = buf:line_bounds(bel)
                add(l2s, l2e, "org_block_marker", 0)
              end
              if fmt.block_body_kinds[kind] then
                local cs, ce = sec_start + b.content_start, sec_start + b.content_end
                if ce > cs then add(cs, ce, "org_block_body", 0) end
              end
            end
          elseif fmt == MD then
            if kind == "code_block" then
              if b.fenced then
                local l1s, l1e = buf:line_bounds(bl)
                add(l1s, l1e, "org_block_marker", 0)
                if bel > bl then
                  local l2s, l2e = buf:line_bounds(bel)
                  add(l2s, l2e, "org_block_marker", 0)
                end
                local cs, ce = sec_start + b.content_start, sec_start + b.content_end
                if ce > cs then add(cs, ce, "org_block_body", 0) end
              else
                add(bs, bf, "org_block_body", 0)
              end
            elseif kind == "rule" then
              add(bs, bf, "org_block_marker", 0)
            end
          end
          local cbs, cbe = item_checkbox_range(buf, sec, sec_start, sl, b, fmt)
          if cbs then add(cbs, cbe, "org_checkbox", 2) end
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
  local mode = buf and buf.major_mode
  local fmt = buf and format_for_buf(buf)
  local use_doc = buf and (mode == "org-mode" or mode == "markdown-mode")
  if use_doc and fmt == MD and buf.treesit_lang then use_doc = false end
  if not use_doc then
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
  local tree = light_tree_of(buf)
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

local function doc_fold_active(buf)
  if not buf then return false end
  local mode = buf.major_mode
  if mode == "org-mode" then return true end
  if mode == "markdown-mode" then return not buf.treesit_lang end
  return false
end

local function doc_all_ranges(buf)
  if not doc_fold_active(buf) then return {} end
  local tree = tree_of(buf)
  local fmt = format_for_tree(tree)
  local out = {}
  for _, sec in ipairs(tree.sections) do
    if sec.heading then
      local _, last_line = tree:subtree(sec)
      local fold_start = fmt.heading.fold_line(tree, sec)
      if last_line > fold_start then
        out[#out + 1] = { fold_start, last_line }
      end
    end
  end
  return out
end

local function doc_range_at(buf, line)
  if not doc_fold_active(buf) then return nil end
  local tree = tree_of(buf)
  local fmt = format_for_tree(tree)
  local sec = tree:section_at_line(line)
  if not sec then return nil end
  local sl = tree:line_start_of(sec)
  if sec.heading then
    local hc = fmt.heading.line_count(sec)
    if line >= sl and line < sl + hc then
      local _, last_line = tree:subtree(sec)
      local fold_start = fmt.heading.fold_line(tree, sec)
      if last_line > fold_start then return fold_start, last_line end
      return nil
    end
  end
  local blocks = tree:blocks_sync(sec)
  for _, b in ipairs(blocks or {}) do
    local bl = sl + (b.body_line or b.line)
    if fmt.foldable_blocks[b.kind] and bl == line then
      local e = sl + b.end_line - 1
      if e > bl and e < buf:line_count() then return bl, e end
    end
  end
  return nil
end

fold.register_provider("doc", {
  priority = 40,
  all_ranges = doc_all_ranges,
  range_at = doc_range_at,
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
  local fmt = format_for_tree(tree)
  local _, last_line = tree:subtree(sec)
  local fold_start = fmt.heading.fold_line(tree, sec)
  if last_line <= fold_start then
    echo.show("Nothing to fold")
    return
  end
  local first, last = narrow_lines(buf)
  local clamped_end = math.min(last_line, last)
  if clamped_end <= fold_start then return end
  local ranges = sorted_folds(v)
  local folded = false
  for _, r in ipairs(ranges) do
    if r[1] == fold_start then
      if r[2] >= clamped_end then folded = true end
      break
    end
  end
  if folded then
    fold.open(v, fold_start)
    local any = false
    for _, ch in ipairs(tree:children(sec.heading) or {}) do
      local cs = ch._section
      if cs then
        local _, c2 = tree:subtree(cs)
        local cf = fmt.heading.fold_line(tree, cs)
        if c2 > cf and close_range_clamped(v, cf, c2) then any = true end
      end
    end
    echo.show(any and "Children" or "Subtree")
    return
  end
  local child_folded = false
  for _, ch in ipairs(tree:children(sec.heading) or {}) do
    local cs = ch._section
    if cs then
      local c1 = fmt.heading.fold_line(tree, cs)
      for _, r in ipairs(ranges) do
        if r[1] == c1 then child_folded = true break end
      end
    end
    if child_folded then break end
  end
  if child_folded then
    local snapshot = sorted_folds(v)
    for _, r in ipairs(snapshot) do
      if r[1] >= fold_start and r[2] <= clamped_end then fold.open(v, r[1]) end
    end
    echo.show("Subtree")
    return
  end
  if close_range_clamped(v, fold_start, clamped_end) then
    snap_point_visible(v)
    echo.show("Folded")
  else
    echo.show("Nothing to fold")
  end
end

local function global_cycle_ranges(buf, tree, kind)
  local fmt = format_for_tree(tree)
  local first, last = narrow_lines(buf)
  local out = {}
  for _, sec in ipairs(tree.sections) do
    local h = sec.heading
    if h then
      local sl = tree:line_start_of(sec)
      local fs = fmt.heading.fold_line(tree, sec)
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
      if e and fs >= first and e > fs then out[#out + 1] = { fs, e } end
    end
  end
  table.sort(out, function(a, b)
    if a[1] ~= b[1] then return a[1] < b[1] end
    return a[2] < b[2]
  end)
  return out
end

commands.define("doc_global_cycle", function()
  if doc_table.run("previous_cell") then return end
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
  local fmt = format_for_tree(tree)
  local sl = tree:line_start_of(sec)
  local blocks = tree:blocks_sync(sec)
  for _, b in ipairs(blocks or {}) do
    local bl = sl + (b.body_line or b.line)
    if fmt.foldable_blocks[b.kind] and bl == line then
      local e = sl + b.end_line - 1
      if e > line and e < buf:line_count() then return line, e end
    end
  end
  return nil
end

commands.define("doc_cycle", function()
  if doc_table.run("next_cell") then return end
  local v = view.current()
  local buf = v.buf
  local line = buf:byte_to_line(v:point())
  local tree = tree_of(buf)
  local fmt = format_for_tree(tree)
  local sec = tree:section_at_line(line)
  if sec then
    if heading_section(tree, line) then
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
    if format_for_tree(tree) == MD then
      local sl = tree:line_start_of(sec)
      for _, b in ipairs(tree:blocks_sync(sec) or {}) do
        if b.kind == "code_block" and b.fenced
            and sl + b.end_line - 1 == line and b.end_line - 1 > b.line then
          echo.show("Fence line")
          return
        end
      end
    end
  end
  if not guard_indent_fallback(buf, tree, fmt) then return end
  commands.run("indent")
end, "Cycle an Org fold at point, or indent")

---------------------------------------------------------------------------
-- Headings
---------------------------------------------------------------------------

local function heading_new_text(fmt, level, todo)
  if todo and fmt.todo_keyword then
    return fmt.heading.prefix(level) .. todo .. " "
  end
  return fmt.heading.prefix(level)
end

setext_underline_kind = function(text)
  local ind = #text:match("^ *")
  if ind > 3 then return nil end
  local rest = text:sub(ind + 1)
  if rest:match("^=+[ \t]*$") then return 1 end
  if rest:match("^%-+[ \t]*$") then return 2 end
  return nil
end

ORG.heading.level_edits = function(buf, tree, sec, delta)
  local h = sec.heading
  if delta < 0 and h.level <= 1 then return nil, "Cannot promote below level 1" end
  local line = tree:line_start_of(sec)
  local ls = buf:line_to_byte(line)
  local e = ORG.heading.edit(ls, buf:line_text(line), delta)
  if not e then return {} end
  return { e }
end

MD.heading.level_edits = function(buf, tree, sec, delta)
  local h = sec.heading
  local new_level = h.level + delta
  if new_level < MD.heading.min_level then return nil, "Cannot promote below level 1" end
  if new_level > MD.heading.max_level then return nil, "Cannot demote past level 6" end
  local sl = tree:line_start_of(sec)
  local hcount = sec.heading_lines or 1
  if h.setext then
    local ul_line = sl + hcount - 1
    local us, ue = buf:line_bounds(ul_line)
    local ul = buf:read(us, ue - us)
    if new_level <= 2 then
      local ind, run, trail = ul:match("^( *)([=%-]+)([ \t]*)$")
      if not run then return {} end
      local ch = new_level == 1 and "=" or "-"
      local newul = ind .. string.rep(ch, #run) .. trail
      if newul == ul then return {} end
      return { { us, ue, newul } }
    end
    if hcount > 2 then
      return nil, "Cannot convert a multi-line setext heading to ATX"
    end
    local ts, te = buf:line_bounds(sl)
    local text = string.rep("#", new_level) .. " " .. h.title
    local range_end = ue
    local had_nl = range_end < buf:len() and buf:read(range_end, 1) == "\n"
    if had_nl then range_end = range_end + 1 end
    return { { ts, range_end, text .. (had_nl and "\n" or "") } }
  end
  local ls, le = buf:line_bounds(sl)
  local txt = buf:read(ls, le - ls)
  local ind, hashes, rest = txt:match("^( *)(#+)(.*)$")
  if not hashes then return {} end
  local newtxt
  local before, sp, closing, trail = rest:match("^(.-)([ \t]+)(#+)([ \t]*)$")
  if before and closing then
    newtxt = ind .. string.rep("#", new_level) .. before .. sp
      .. string.rep("#", new_level) .. trail
  else
    newtxt = ind .. string.rep("#", new_level) .. rest
  end
  if newtxt == txt then return {} end
  return { { ls, le, newtxt } }
end

local function restore_heading_point(v, buf, old_start_line, old_title_abs, old_point)
  local tree = tree_of(buf)
  local sec = tree:section_at_line(old_start_line)
  if not sec or not sec.heading then
    v:set_point(old_point)
    return
  end
  local title_abs = tree:start_of(sec) + sec.heading.title_start
  local title_end = tree:start_of(sec) + sec.heading.title_finish
  local newpt
  if old_point >= old_title_abs then
    newpt = math.min(title_abs + (old_point - old_title_abs), title_end)
  else
    local lb = buf:line_to_byte(old_start_line)
    local le = select(2, buf:line_bounds(old_start_line))
    newpt = math.min(lb + math.max(0, old_point - lb), le)
  end
  v:set_point(newpt)
end

local function restore_folds_mapped(v, saved, map)
  if #saved == 0 then return end
  fold.open_all(v)
  local n = v.buf:line_count()
  for _, r in ipairs(saved) do
    local s = map(r[1])
    local e = map(r[2])
    if s and e and s >= 0 and e > s and e < n then fold.close(v, s, e) end
  end
end

commands.define("doc_meta_return", function()
  local buf, v = buffer.current(), view.current()
  if read_only(buf) then return end
  local tree = tree_of(buf)
  local fmt = format_for_tree(tree)
  local line = buf:byte_to_line(v:point())
  local item = item_ctx_at(tree, line)
  if item then
    local p = parse_bullet(buf:line_text(item.first), fmt)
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
    if not guard_line_insert(buf, tree, fmt, item.last, text, { kind = "same" }, "Not inserted") then return end
    local _, newline = insert_line_after(buf, item.last, text)
    local tree2 = tree_of(buf)
    local sec2 = tree2:section_at_line(newline)
    if sec2 then renumber_lists(buf, tree2, sec2, fmt) end
    local le = select(2, buf:line_bounds(newline))
    v:set_point(le)
    v:deactivate_mark()
    return
  end
  local sec = current_heading(tree, line)
  local level = sec and sec.heading.level or 1
  local ins_line = line
  local hsec = heading_section(tree, line)
  if hsec then
    ins_line = tree:line_start_of(hsec) + fmt.heading.line_count(hsec) - 1
  else
    ins_line = md_closed_fence_end(buf, tree, sec or tree:section_at_line(line), line) or ins_line
  end
  local pos = line_after(buf, ins_line)
  if not in_narrow(buf, pos, pos) then echo.error("Outside narrowed region"); return end
  local text = heading_new_text(fmt, level, false)
  if not guard_line_insert(buf, tree, fmt, ins_line, text,
      { kind = "insert", after_line = ins_line, level = level, title = "" }, "Not inserted") then return end
  local start = insert_line_after(buf, ins_line, text)
  v:set_point(start + #text)
  v:deactivate_mark()
end, "Insert a new heading of the same level, or a new list item")

commands.define("doc_ctrl_return", function()
  local buf, v = buffer.current(), view.current()
  if read_only(buf) then return end
  local tree = tree_of(buf)
  local fmt = format_for_tree(tree)
  local line = buf:byte_to_line(v:point())
  local sec = current_heading(tree, line)
  if not sec then
    echo.show("No heading at point")
    return
  end
  local _, last = tree:subtree(sec)
  local pos = line_after(buf, last)
  if not in_narrow(buf, pos, pos) then echo.error("Outside narrowed region"); return end
  local text = heading_new_text(fmt, sec.heading.level, false)
  if not guard_line_insert(buf, tree, fmt, last, text,
      { kind = "insert", after_line = last, level = sec.heading.level, title = "" }, "Not inserted") then return end
  local start = insert_line_after(buf, last, text)
  v:set_point(start + #text)
  v:deactivate_mark()
end, "Insert a new Org heading after the current subtree")

commands.define("doc_meta_return_checked", function()
  local buf, v = buffer.current(), view.current()
  if read_only(buf) then return end
  local tree = tree_of(buf)
  local fmt = format_for_tree(tree)
  local line = buf:byte_to_line(v:point())
  local item = item_ctx_at(tree, line)
  if item then
    local p = parse_bullet(buf:line_text(item.first), fmt)
    local check = fmt.checkbox.off .. " "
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
    if not guard_line_insert(buf, tree, fmt, item.last, text, { kind = "same" }, "Not inserted") then return end
    local _, newline = insert_line_after(buf, item.last, text)
    local tree2 = tree_of(buf)
    local sec2 = tree2:section_at_line(newline)
    if sec2 then
      renumber_lists(buf, tree2, sec2, fmt)
      if fmt.cookies then
        local tree3 = tree_of(buf)
        local sec3 = tree3:section_at_line(newline)
        local ctx3 = item_ctx_at(tree3, newline)
        local edits = {}
        if sec3 and ctx3 then collect_parent_updates(buf, tree3, sec3, ctx3.item, edits) end
        if #edits > 0 then apply_edits(buf, edits, { skip_outside = true }) end
      end
    end
    local le = select(2, buf:line_bounds(newline))
    v:set_point(le)
    v:deactivate_mark()
    return
  end
  local sec = current_heading(tree, line)
  local level = sec and sec.heading.level or 1
  local ins_line = line
  local hsec = heading_section(tree, line)
  if hsec then
    ins_line = tree:line_start_of(hsec) + fmt.heading.line_count(hsec) - 1
  else
    ins_line = md_closed_fence_end(buf, tree, sec or tree:section_at_line(line), line) or ins_line
  end
  local pos = line_after(buf, ins_line)
  if not in_narrow(buf, pos, pos) then echo.error("Outside narrowed region"); return end
  local text = heading_new_text(fmt, level, org_agenda.todo_states(tree).words[1])
  if not guard_line_insert(buf, tree, fmt, ins_line, text,
      { kind = "insert", after_line = ins_line, level = level, title = "" }, "Not inserted") then return end
  local start = insert_line_after(buf, ins_line, text)
  v:set_point(start + #text)
  v:deactivate_mark()
end, "Insert a checked list item, or a TODO heading")

local function list_item_children(sec, item, tree)
  local out = {}
  for _, ch in ipairs(item.children or {}) do
    if ch.kind == "list" then
      for _, it in ipairs(ch.items) do out[#out + 1] = it end
    end
  end
  return out
end

local function shift_heading(v, tree, fmt, sec, delta)
  local buf = v.buf
  local edits, err = fmt.heading.level_edits(buf, tree, sec, delta)
  if not edits then
    echo.error(err or "Cannot change heading level")
    return false
  end
  if #edits == 0 then return true end
  for _, e in ipairs(edits) do
    if not in_narrow(buf, e[1], e[2]) then
      echo.error("Outside narrowed region")
      return false
    end
  end
  local old_start = tree:line_start_of(sec)
  local old_last_hline = old_start + fmt.heading.line_count(sec) - 1
  if not md_guard_edits(buf, tree, fmt, edits,
      { kind = "levels", from_line = old_start, to_line = old_last_hline, delta = delta },
      delta < 0 and "Not promoted" or "Not demoted") then
    return false
  end
  local saved = sorted_folds(v)
  local old_title_abs = tree:start_of(sec) + sec.heading.title_start
  local old_point = v:point()
  if not apply_edits(buf, edits) then return false end
  restore_folds_identity(v, saved)
  restore_heading_point(v, buf, old_start, old_title_abs, old_point)
  return true
end

local function item_shift_cmd(buf, v, tree, fmt, line, delta)
  local ctx = item_ctx_at(tree, line)
  if not ctx then
    echo.show("Not at a heading or list item")
    return false
  end
  local saved = sorted_folds(v)
  local old_line, old_col = point_line_col(v, buf)
  local old_ws = buf:line_text(old_line):match("^[ \t]*")
  if not change_item_indent(buf, tree, ctx, delta, fmt) then return false end
  local tree2 = tree_of(buf)
  local sec2 = tree2:section_at_line(old_line)
  local override = delta > 0 and { line = ctx.first, start = 1 } or nil
  if sec2 then renumber_lists(buf, tree2, sec2, fmt, override) end
  restore_folds_identity(v, saved)
  local new_ws = buf:line_text(old_line):match("^[ \t]*")
  local col = old_col
  if old_col >= #old_ws then col = old_col + (#new_ws - #old_ws) end
  set_point_line_col(v, buf, old_line, math.max(0, col))
  return true
end

commands.define("doc_promote", function()
  if doc_table.run("column_left") then return end
  local buf, v = buffer.current(), view.current()
  if read_only(buf) then return end
  local tree = tree_of(buf)
  local fmt = format_for_tree(tree)
  local line = buf:byte_to_line(v:point())
  local sec = heading_section(tree, line)
  if sec then
    shift_heading(v, tree, fmt, sec, -1)
    return
  end
  item_shift_cmd(buf, v, tree, fmt, line, -1)
end, "Promote a heading, or outdent a list item with its children")

commands.define("doc_demote", function()
  if doc_table.run("column_right") then return end
  local buf, v = buffer.current(), view.current()
  if read_only(buf) then return end
  local tree = tree_of(buf)
  local fmt = format_for_tree(tree)
  local line = buf:byte_to_line(v:point())
  local sec = heading_section(tree, line)
  if sec then
    shift_heading(v, tree, fmt, sec, 1)
    return
  end
  item_shift_cmd(buf, v, tree, fmt, line, 1)
end, "Demote a heading, or indent a list item with its children")

local function subtree_shift(v, line, delta)
  local buf = v.buf
  local tree = tree_of(buf)
  local fmt = format_for_tree(tree)
  local sec = heading_section(tree, line)
  if not sec then
    echo.show("Not on a heading")
    return
  end
  if delta < 0 and sec.heading.level <= 1 then
    echo.error("Cannot promote below level 1")
    return
  end
  local last_line = select(2, tree:subtree(sec))
  local idx0 = tree:ord(sec)
  local heads = {}
  local max_level = 0
  for i = idx0, #tree.sections do
    local s = tree.sections[i]
    local sl = tree:line_start_of(s)
    if sl > last_line then break end
    if s.heading then
      heads[#heads + 1] = s
      if s.heading.level > max_level then max_level = s.heading.level end
    end
  end
  if delta > 0 and fmt.heading.max_level and max_level + 1 > fmt.heading.max_level then
    echo.error("Cannot demote past level " .. fmt.heading.max_level)
    return
  end
  local edits = {}
  local blocks = {}
  for _, s in ipairs(heads) do
    local ls, err = fmt.heading.level_edits(buf, tree, s, delta)
    if not ls then
      echo.error(err or "Cannot change heading level")
      return
    end
    local sl = tree:line_start_of(s)
    local old_count = fmt.heading.line_count(s)
    local delta_lines = 0
    for _, e in ipairs(ls) do
      if not in_narrow(buf, e[1], e[2]) then
        echo.error("Outside narrowed region")
        return
      end
      edits[#edits + 1] = e
      local old_nl = select(2, (e[3] ~= nil and buf:read(e[1], e[2] - e[1]) or ""):gsub("\n", ""))
      local new_nl = select(2, (e[3] or ""):gsub("\n", ""))
      if old_nl ~= nil then delta_lines = delta_lines + (new_nl - old_nl) end
    end
    blocks[#blocks + 1] = { start_line = sl, old_lines = old_count,
      new_lines = old_count + delta_lines, delta_lines = delta_lines }
  end
  local function map_line(L)
    local out = L
    for _, b in ipairs(blocks) do
      if L >= b.start_line and L < b.start_line + b.old_lines then
        local off = L - b.start_line
        if off >= b.new_lines then off = math.max(0, b.new_lines - 1) end
        return b.start_line + off
      elseif L >= b.start_line + b.old_lines then
        out = out + b.delta_lines
      end
    end
    return out
  end
  local old_start = tree:line_start_of(sec)
  if not md_guard_edits(buf, tree, fmt, edits,
      { kind = "levels", from_line = old_start, to_line = last_line, delta = delta },
      delta < 0 and "Not promoted" or "Not demoted") then
    return
  end
  local saved = sorted_folds(v)
  local old_title_abs = tree:start_of(sec) + sec.heading.title_start
  local old_point = v:point()
  local old_point_line = buf:byte_to_line(old_point)
  local old_root_count = fmt.heading.line_count(sec)
  if not apply_edits(buf, edits) then return end
  restore_folds_mapped(v, saved, map_line)
  if old_point_line >= old_start and old_point_line < old_start + old_root_count then
    restore_heading_point(v, buf, old_start, old_title_abs, old_point)
  else
    local new_line = map_line(old_point_line)
    local old_lb = buf:line_to_byte(old_point_line)
    set_point_line_col(v, buf, new_line, math.max(0, old_point - old_lb))
  end
end

commands.define("doc_promote_subtree", function()
  if doc_table.run("delete_column") then return end
  local buf, v = buffer.current(), view.current()
  if read_only(buf) then return end
  subtree_shift(v, buf:byte_to_line(v:point()), -1)
end, "Promote every heading in the current subtree")

commands.define("doc_demote_subtree", function()
  if doc_table.run("insert_column") then return end
  local buf, v = buffer.current(), view.current()
  if read_only(buf) then return end
  subtree_shift(v, buf:byte_to_line(v:point()), 1)
end, "Demote every heading in the current subtree")

local function move_heading(v, line, delta)
  local buf = v.buf
  local tree = tree_of(buf)
  local fmt = format_for_tree(tree)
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
  local map, rstart, rend, delta
  if fmt == MD then
    map, rstart, rend, delta = swap_blocks_md(buf, as, ae, bs, be, tree,
      { kind = "multiset" }, "Not moved")
    if not map then return end
  else
    map, rstart, rend = swap_blocks(buf, as, ae, bs, be)
  end
  restore_folds_swapped(v, saved, map, rstart, rend, delta)
  local new_line = map(old_line) or old_line
  set_point_line_col(v, buf, new_line, old_col)
end

---------------------------------------------------------------------------
-- List items
---------------------------------------------------------------------------

parse_bullet = function(text, fmt)
  fmt = fmt or ORG
  local indent, rest = text:match("^([ \t]*)(.*)$")
  local chars = fmt.list.bullet_chars
  local delims = fmt.list.ordered_delims
  local marker, sep, after = rest:match("^([" .. chars .. "])([ \t]+)(.*)$")
  if marker then
    local heading_like = marker == "*" and #indent == 0
      and fmt.list.star_at_column_zero_is_heading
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
renumber_lists = function(buf, tree, sec, fmt, override)
  fmt = fmt or ORG
  local sec_line = tree:line_start_of(sec)
  local blocks = tree:blocks_sync(sec)
  if fmt == MD then
    local digit_edits, shifts = {}, {}
    for _, b in ipairs(blocks or {}) do
      if b.kind == "list" and b.ordered then
        local start = b.counter or (b.items[1] and b.items[1].counter) or 1
        if override then
          for _, it in ipairs(b.items) do
            if sec_line + it.line == override.line then start = override.start end
          end
        end
        for idx, it in ipairs(b.items) do
          local ln = sec_line + it.line
          if it.ordered then
            local txt = buf:line_text(ln)
            local pre, digits = txt:match(fmt.list.number_pattern)
            if digits then
              local n = start + idx - 1
              local nd = tostring(n)
              if tonumber(digits) ~= n then
                digit_edits[#digit_edits + 1] = { line = ln, new = nd }
              end
              local wdelta = #nd - #digits
              if wdelta ~= 0 then
                local last = sec_line + math.max(it.end_line, it.line + 1) - 1
                for l = ln + 1, last do
                  shifts[l] = (shifts[l] or 0) + wdelta
                end
              end
            end
          end
        end
      end
    end
    local shift_edits = {}
    for l, delta in pairs(shifts) do
      if delta ~= 0 then
        local ls = buf:line_to_byte(l)
        local txt = buf:line_text(l)
        if not txt:match("^[ \t]*$") then
          if delta > 0 then
            shift_edits[#shift_edits + 1] = { ls, ls, string.rep(" ", delta) }
          else
            local ws = txt:match("^ *")
            local n = math.min(#ws, -delta)
            if n > 0 then shift_edits[#shift_edits + 1] = { ls, ls + n, "" } end
          end
        end
      end
    end
    if #shift_edits > 0 then
      local lo, hi = narrow.bounds(buf)
      local keep = {}
      for _, e in ipairs(shift_edits) do
        if e[1] >= lo and e[2] <= hi then keep[#keep + 1] = e end
      end
      if #keep > 0 then apply_edits(buf, keep) end
    end
    if #digit_edits > 0 then
      local lo, hi = narrow.bounds(buf)
      local edits = {}
      for _, d in ipairs(digit_edits) do
        local ln = d.line
        local ls = buf:line_to_byte(ln)
        local txt = buf:line_text(ln)
        local pre, digits = txt:match(fmt.list.number_pattern)
        if digits then
          local s = ls + #pre
          if s >= lo and s + #digits <= hi then
            edits[#edits + 1] = { s, s + #digits, d.new }
          end
        end
      end
      if #edits > 0 then apply_edits(buf, edits) end
    end
    return
  end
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
          local pre, digits = txt:match(fmt.list.number_pattern)
          if digits then
            local cookie = tonumber(txt:match(fmt.list.counter_pattern))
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

change_item_indent = function(buf, tree, ctx, delta, fmt)
  fmt = fmt or ORG
  local function md_info(text)
    local p = parse_bullet(text, MD)
    if not p then return nil end
    local ind = #p.indent
    local mlen = p.ordered and (#p.digits + 1) or #p.marker
    local sep_len = #(p.sep or "")
    local spaces_used
    if sep_len == 0 then spaces_used = 1
    elseif sep_len >= 5 then spaces_used = 1
    else spaces_used = sep_len end
    return { indent = ind, content = ind + mlen + spaces_used, parse = p }
  end
  if fmt == MD then
    local first, last = ctx.first, ctx.last
    local cur = md_info(buf:line_text(first))
    if not cur then
      echo.show("Not on a list item")
      return false
    end
    local unit_w = config.indent_with_tabs and 8 or math.max(1, config.indent_width)
    local target
    if delta > 0 then
      local idx = list_index(ctx.list, ctx.item)
      local prev = idx and idx > 1 and ctx.list.items[idx - 1] or nil
      if prev then
        local pline = tree:line_start_of(ctx.sec) + prev.line
        local pinfo = md_info(buf:line_text(pline))
        target = pinfo and pinfo.content or (cur.indent + unit_w)
      else
        target = cur.indent + unit_w
      end
      if target <= cur.indent then target = cur.indent + unit_w end
    else
      if cur.indent == 0 then
        echo.show("Cannot outdent item")
        return false
      end
      local parent_item = ctx.list and ctx.list.parent
      if parent_item and parent_item.kind == "item" then
        local pline = tree:line_start_of(ctx.sec) + parent_item.line
        local pinfo = md_info(buf:line_text(pline))
        target = pinfo and pinfo.indent or 0
      else
        target = math.max(0, cur.indent - unit_w)
      end
      if target >= cur.indent then target = 0 end
    end
    local change = target - cur.indent
    if change == 0 then return true end
    local edits = {}
    for l = first, last do
      local ls = buf:line_to_byte(l)
      local txt = buf:line_text(l)
      if not txt:match("^[ \t]*$") then
        if change > 0 then
          edits[#edits + 1] = { ls, ls, string.rep(" ", change) }
          if l == first and cur.parse.ordered and cur.parse.digits ~= "1" then
            local digit_pos = ls + #cur.parse.indent
            edits[#edits + 1] = { digit_pos, digit_pos + #cur.parse.digits, "1" }
          end
        else
          local ws = txt:match("^ *")
          local n = math.min(#ws, -change)
          if n > 0 then edits[#edits + 1] = { ls, ls + n, "" } end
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
    if not md_guard_edits(buf, tree, fmt, edits, { kind = "same" },
        delta > 0 and "Not indented" or "Not outdented") then
      return false
    end
    return apply_edits(buf, edits)
  end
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
  if not md_guard_edits(buf, tree, fmt, edits, { kind = "same" },
      delta > 0 and "Not indented" or "Not outdented") then
    return false
  end
  return apply_edits(buf, edits)
end

list_index = function(list, item)
  if not list or not list.items then return nil end
  for i = 1, #list.items do
    if list.items[i] == item then return i end
  end
  return nil
end

local function move_item(v, line, delta)
  local buf = v.buf
  local tree = tree_of(buf)
  local fmt = format_for_tree(tree)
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
  local list_start = (fmt == MD and list and list.counter) or nil
  local old_line, old_col = point_line_col(v, buf)
  local was_on_item_first = old_line == ctx.first
  local old_prefix = buf:line_text(ctx.first):match(fmt.list.line_prefix_pattern)
  local map, rstart, rend, delta
  if fmt == MD then
    map, rstart, rend, delta = swap_blocks_md(buf, as, ae, bs, be, tree,
      { kind = "same" }, "Not moved")
    if not map then return end
  else
    map, rstart, rend = swap_blocks(buf, as, ae, bs, be)
  end
  restore_folds_swapped(v, saved, map, rstart, rend, delta)
  local new_line = map(old_line) or old_line
  local item_line = map(ctx.first) or ctx.first
  local tree2 = tree_of(buf)
  local sec2 = tree2:section_at_line(new_line)
  local override = list_start and { line = item_line, start = list_start } or nil
  if sec2 then renumber_lists(buf, tree2, sec2, fmt, override) end
  local new_prefix = buf:line_text(item_line):match(fmt.list.line_prefix_pattern)
  local col = old_col
  if was_on_item_first and old_prefix and new_prefix and old_col >= #old_prefix then
    col = old_col + (#new_prefix - #old_prefix)
  end
  set_point_line_col(v, buf, new_line, math.max(0, col))
end

commands.define("doc_move_subtree_up", function()
  if doc_table.run("row_up") then return end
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

commands.define("doc_move_subtree_down", function()
  if doc_table.run("row_down") then return end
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

local function item_checkbox_state(item, overrides)
  if overrides and overrides[item] ~= nil then return overrides[item] end
  return item and item.checkbox or nil
end

local function count_children(sec, item, overrides)
  local kids = list_item_children(sec, item)
  local total, done = 0, 0
  for _, k in ipairs(kids) do
    local st = item_checkbox_state(k, overrides)
    if st then
      total = total + 1
      if st == "on" then done = done + 1 end
    end
  end
  return done, total
end

local function count_heading_items(sec, tree, overrides)
  local blocks = tree:blocks_sync(sec)
  local total, done = 0, 0
  for _, b in ipairs(blocks or {}) do
    if b.kind == "list" and b.parent == nil then
      for _, it in ipairs(b.items) do
        local st = item_checkbox_state(it, overrides)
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
  local overrides = {}
  local ancestor = item and item.parent and item.parent.parent
  while ancestor and ancestor.kind == "item" do
    local done, total = count_children(sec, ancestor, overrides)
    if total > 0 then
      if ancestor.checkbox then
        local c = ORG.checkbox
        local new_state = done == total and "on" or (done == 0 and "off" or "trans")
        overrides[ancestor] = new_state
        local want = c[new_state]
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
    local done, total = count_heading_items(sec, tree, overrides)
    if total > 0 then
      cookie_edits_on_line(buf, tree:line_start_of(sec), done, total, edits)
    end
  end
end

commands.define("doc_toggle_checkbox", function()
  if doc_table.run("align") then return end
  local buf, v = buffer.current(), view.current()
  if read_only(buf) then return end
  local line = buf:byte_to_line(v:point())
  local tree = tree_of(buf)
  local fmt = format_for_tree(tree)
  local ctx = item_ctx_at(tree, line)
  if not ctx or not ctx.item.checkbox then
    echo.show("No checkbox at point")
    return
  end
  local lo, hi = narrow.bounds(buf)
  local sec_start = tree:start_of(ctx.sec)
  local sl = tree:line_start_of(ctx.sec)
  local cb_s, cb_e = item_checkbox_range(buf, ctx.sec, sec_start, sl, ctx.item, fmt)
  if not cb_s or cb_s < lo or cb_e > hi then
    echo.error("Outside narrowed region")
    return
  end
  local old_line, old_col = point_line_col(v, buf)
  local cur = buf:read(cb_s, cb_e - cb_s)
  local new = cur == fmt.checkbox.off and fmt.checkbox.on or fmt.checkbox.off
  if not md_guard_edits(buf, tree, fmt, { { cb_s, cb_e, new } }, { kind = "same" }, "Not toggled") then
    return
  end
  edit.replace(buf, cb_s, cb_e, new)

  if fmt.cookies then
    local tree2 = tree_of(buf)
    local sec2 = tree2:section_at_line(line)
    local ctx2 = item_ctx_at(tree2, line)
    local edits = {}
    if sec2 and ctx2 then collect_parent_updates(buf, tree2, sec2, ctx2.item, edits) end
    if #edits > 0 then apply_edits(buf, edits, { skip_outside = true }) end
  end
  set_point_line_col(v, buf, old_line, old_col)
  v:deactivate_mark()
end, "Toggle the checkbox at point and update parents and cookies")

---------------------------------------------------------------------------
-- Links
---------------------------------------------------------------------------

local function find_link_in_inline(node, rel)
  local best
  local function visit(n)
    if (n.kind == "link" or n.kind == "url")
        and n.start <= rel and rel <= n.finish then
      if not best or (n.finish - n.start) < (best.finish - best.start) then best = n end
    end
    for _, ch in ipairs(n.children or {}) do visit(ch) end
  end
  visit(node)
  return best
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

local function link_description(buf, fmt, link)
  if fmt == ORG then return link.node.description or "" end
  local raw = buf:read(link.abs_start, link.abs_finish - link.abs_start)
  if link.node.kind == "url" then return link.node.value or raw end
  if raw:sub(1, 1) == "[" then
    local depth = 0
    local i = 2
    while i <= #raw do
      local c = raw:sub(i, i)
      if c == "\\" then
        i = i + 2
      elseif c == "[" then depth = depth + 1; i = i + 1
      elseif c == "]" then
        if depth == 0 then return raw:sub(2, i - 1) end
        depth = depth - 1; i = i + 1
      else
        i = i + 1
      end
    end
  end
  return raw
end

commands.define("doc_insert_link", function()
  local buf, v = buffer.current(), view.current()
  if read_only(buf) then return end
  local tree = tree_of(buf)
  local fmt = format_for_tree(tree)
  if tree.link_defs then tree:link_defs() end
  local pos = v:point()
  local link = link_at_pos(buf, tree, pos)
  if link then
    local url = prompt_line("URL: ", link.target or "")
    if url == nil then return end
    if url == "" then echo.show("Empty link"); return end
    local desc = prompt_line("Description: ", link_description(buf, fmt, link))
    if desc == nil then return end
    local text = fmt.link.format(url, desc)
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
  local text = fmt.link.format(url, desc)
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
end, "Insert or edit a link")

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

local function github_slug(text)
  local lowered = text:lower()
  local out = {}
  for i = 1, #lowered do
    local b = lowered:byte(i)
    if b >= 128 then
      out[#out + 1] = lowered:sub(i, i)
    else
      local c = string.char(b)
      if c:match("[%w%-_ ]") then out[#out + 1] = c end
    end
  end
  local slug = table.concat(out)
  slug = slug:gsub(" +", "-")
  return slug
end

local function md_heading_anchors(tree)
  local counts, map = {}, {}
  for _, sec in ipairs(tree.sections) do
    local h = sec.heading
    if h then
      local base = github_slug(h.title)
      local n = counts[base] or 0
      counts[base] = n + 1
      local slug = n == 0 and base or (base .. "-" .. n)
      if not map[slug] then map[slug] = sec end
    end
  end
  return map
end

local function percent_decode(s)
  return (s:gsub("%%(%x%x)", function(hex)
    return string.char(tonumber(hex, 16))
  end))
end

local function find_md_anchor(tree, anchor)
  anchor = percent_decode(anchor):lower()
  local map = md_heading_anchors(tree)
  return map[anchor]
end

local function follow_md_file(buf, path, anchor)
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
  if anchor and anchor ~= "" then
    local tree = tree_of(tb)
    local sec = find_md_anchor(tree, anchor)
    if sec then
      pos = tree:start_of(sec)
    else
      echo.error("Heading anchor not found: " .. anchor)
    end
  end
  v:set_point(pos)
end

ORG.link.open = function(buf, v, tree, link, target)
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
  local low = target:lower()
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
end

MD.link.open = function(buf, v, tree, link, target)
  local hash = target:find("#", 1, true)
  local path, anchor
  if hash then
    path = target:sub(1, hash - 1)
    anchor = target:sub(hash + 1)
  else
    path = target
  end
  if path == "" then
    local sec = find_md_anchor(tree, anchor or "")
    if not sec then echo.error("Heading anchor not found: " .. tostring(anchor)); return end
    jump_same_buffer(v, tree:start_of(sec))
    return
  end
  local full = expand_link_path(buf, percent_decode(path))
  follow_md_file(buf, full, anchor)
end

commands.define("doc_open_link", function()
  local buf, v = buffer.current(), view.current()
  local tree = tree_of(buf)
  local fmt = format_for_tree(tree)
  if tree.link_defs then tree:link_defs() end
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
  if low:sub(1, 7) == "denote:" then
    require("cmd.notes").follow_link(buf, v, target:sub(8))
    return
  end
  for _, pat in ipairs(fmt.link.forbidden_prefixes) do
    if low:match(pat) then
      echo.error("Refusing to run link: " .. target)
      return
    end
  end
  for _, pat in ipairs(fmt.link.web_prefixes) do
    if low:match(pat) then
      follow_web(buf, target)
      return
    end
  end
  fmt.link.open(buf, v, tree, link, target)
end, "Follow the link at point")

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

local ORG_EMPH_MARKER = {
  bold = "*", italic = "/", underline = "_", verbatim = "=", code = "~", strike = "+",
}

ORG.emphasis_wrap = function(kind, text)
  local m = ORG_EMPH_MARKER[kind]
  return m .. text .. m
end

ORG.emphasis_unwrap = function(kind, text)
  local m = ORG_EMPH_MARKER[kind]
  local n = #m
  if #text >= 2 * n and text:sub(1, n) == m and text:sub(-n) == m then
    return text:sub(n + 1, #text - n)
  end
end

ORG.emphasis_outer = function(buf, s, e, kind)
  local m = ORG_EMPH_MARKER[kind]
  local n = #m
  if s >= n and e + n <= buf:len()
      and buf:read(s - n, n) == m and buf:read(e, n) == m then
    return n, n
  end
end

local function max_backtick_run(text)
  local max = 0
  for run in text:gmatch("`+") do
    if #run > max then max = #run end
  end
  return max
end

MD.emphasis_wrap = function(kind, text)
  if kind == "bold" then return "**" .. text .. "**" end
  if kind == "italic" then return "*" .. text .. "*" end
  if kind == "strike" then return "~~" .. text .. "~~" end
  if kind == "code" then
    local fence = string.rep("`", max_backtick_run(text) + 1)
    local need_pad = text:sub(1, 1) == "`" or text:sub(-1) == "`"
      or (text:sub(1, 1) == " " and text:sub(-1) == " " and text:find("%S") ~= nil)
    local pad = need_pad and " " or ""
    return fence .. pad .. text .. pad .. fence
  end
end

MD.emphasis_unwrap = function(kind, text)
  if kind == "bold" then
    if #text >= 4 and text:sub(1, 2) == "**" and text:sub(-2) == "**" then
      return text:sub(3, #text - 2)
    end
  elseif kind == "italic" then
    if #text >= 2 and text:sub(1, 1) == "*" and text:sub(-1) == "*"
        and text:sub(1, 2) ~= "**" and text:sub(-2) ~= "**" then
      return text:sub(2, #text - 1)
    end
  elseif kind == "strike" then
    if #text >= 4 and text:sub(1, 2) == "~~" and text:sub(-2) == "~~" then
      return text:sub(3, #text - 2)
    end
  elseif kind == "code" then
    local open = text:match("^(`+)")
    if open then
      local close = text:match("(`+)$")
      if close and #close == #open then
        local inner = text:sub(#open + 1, #text - #close)
        if inner:sub(1, 1) == " " and inner:sub(-1) == " " and inner:find("%S") then
          inner = inner:sub(2, -2)
        end
        return inner
      end
    end
  end
end

MD.emphasis_outer = function(buf, s, e, kind)
  local len = buf:len()
  if kind == "bold" or kind == "strike" then
    local m = kind == "bold" and "**" or "~~"
    local n = #m
    if s >= n and e + n <= len and buf:read(s - n, n) == m and buf:read(e, n) == m then
      return n, n
    end
  elseif kind == "italic" then
    if s >= 1 and e + 1 <= len and buf:read(s - 1, 1) == "*" and buf:read(e, 1) == "*" then
      local before = s >= 2 and buf:read(s - 2, 1) or ""
      local after = e + 1 < len and buf:read(e + 1, 1) or ""
      if before ~= "*" and after ~= "*" then return 1, 1 end
    end
  elseif kind == "code" then
    local n1, n2 = 0, 0
    local p = s - 1
    while p >= 1 and buf:read(p, 1) == "`" do n1 = n1 + 1; p = p - 1 end
    p = e + 1
    while p <= len and buf:read(p - 1, 1) == "`" do n2 = n2 + 1; p = p + 1 end
    if n1 > 0 and n1 == n2 then return n1, n2 end
  end
end

commands.define("doc_emphasize", function()
  local buf, v = buffer.current(), view.current()
  if read_only(buf) then return end
  local fmt = format_for_buf(buf)
  echo.show("Emphasis marker: ")
  local key = keymap.read_key()
  if not key then return end
  echo.clear()
  local kind = fmt.emphasis_keys[key]
  if not kind then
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
  local sel = buf:read(s, e - s)
  local inner = fmt.emphasis_unwrap(kind, sel)
  if inner then
    edit.replace(buf, s, e, inner)
    v:set_point(s + #inner)
  else
    local ll, rr = fmt.emphasis_outer(buf, s, e, kind)
    if ll and s - ll >= lo and e + rr <= hi then
      edit.replace(buf, s - ll, e + rr, sel)
      v:set_point(s - ll + #sel)
    else
      local wrapped = fmt.emphasis_wrap(kind, sel)
      edit.replace(buf, s, e, wrapped)
      v:set_point(s + #wrapped)
    end
  end
  v:deactivate_mark()
end, "Wrap or unwrap the selection in emphasis markers")

---------------------------------------------------------------------------
-- Heading list
---------------------------------------------------------------------------

commands.define("doc_headings", function()
  local buf = buffer.current()
  local tree = tree_of(buf)
  local fmt = format_for_tree(tree)
  local places = {}
  for _, sec in ipairs(tree.sections) do
    local h = sec.heading
    if h then
      local line = tree:line_start_of(sec)
      local last_line = line + fmt.heading.line_count(sec) - 1
      local ls = buf:line_to_byte(line)
      local _, le = buf:line_bounds(last_line)
      local title = h.title
      if title == "" then title = (buf:line_text(line):gsub(fmt.heading.strip_pattern, "")) end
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
end, "Pick a heading with preview")

---------------------------------------------------------------------------
-- Mode and keymap
---------------------------------------------------------------------------

local DOC_KEYS = {
  { "tab", "doc_cycle" },
  { "S-tab", "doc_global_cycle" },
  { "M-enter", "doc_meta_return" },
  { "M-S-enter", "doc_meta_return_checked" },
  { "C-enter", "doc_ctrl_return" },
  { "M-left", "doc_promote" },
  { "M-right", "doc_demote" },
  { "M-S-left", "doc_promote_subtree" },
  { "M-S-right", "doc_demote_subtree" },
  { "M-up", "doc_move_subtree_up" },
  { "M-down", "doc_move_subtree_down" },
  { "M-S-up", "doc_table_delete_row" },
  { "M-S-down", "doc_table_insert_row" },
  { "C-c -", "doc_table_insert_rule" },
  { "C-c C-c", "doc_toggle_checkbox" },
  { "C-c C-l", "doc_insert_link" },
  { "C-c C-o", "doc_open_link" },
  { "C-c C-x C-f", "doc_emphasize" },
  { "C-c C-j", "doc_headings" },
  { "M-g i", "doc_headings" },
}

local function make_doc_keymap(name)
  local map = keymap.new()
  map.name = name
  map.mode_owner = name
  for _, kv in ipairs(DOC_KEYS) do keymap.bind(map, kv[1], kv[2]) end
  return map
end

local org_map = make_doc_keymap("org-mode")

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

local md_spec = modes.get_major("markdown-mode")
if md_spec then
  md_spec.keymap = make_doc_keymap("markdown-mode")
  md_spec.cleanup = clear_org_decor
  modes.gen = modes.gen + 1
end

M.follow_file_link = follow_file
-- file_target(buf, target) -> path, search: the file a link's target names, seen from buf's folder.
M.file_target = split_file_target

return M
