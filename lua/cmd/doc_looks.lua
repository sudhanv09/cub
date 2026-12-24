-- cmd.doc_looks: how Org and Markdown text is shown. The text itself never changes.
--
-- Markers (*bold*, the target of a link, "##") are hidden and stars and list signs show as
-- bullets, except on the line of point, where everything shows as it is. A bullet is as wide
-- as what it stands for. Table cells keep their markers: hiding them would move the bars.
--
-- Settings: doc_hide_markers
-- Commands: doc_toggle_markers
local buffer = require "buffer"
local commands = require "commands"
local core = require "core"
local doc = require "doc"
local echo = require "echo"
local hooks = require "hooks"
local inline = require "inline"
local timer = require "timer"
local vars = require "vars"
local view = require "view"

local M = {}

local NS = "doc-looks"
local FORMAT = { ["org-mode"] = "org", ["markdown-mode"] = "markdown" }
local HEADING_BULLETS = { "●", "○", "■", "□" }
local LIST_BULLETS = { "•", "◦", "▪" }

vars.define("doc_hide_markers", {
  default = true,
  type = "boolean",
  buffer_local = true,
  doc = "Whether Org and Markdown hide markers and show bullets, except on the line of point.",
})

---------------------------------------------------------------------------
-- What to hide
---------------------------------------------------------------------------

-- The width of the marker around the text of an inline node, nil when it has none.
local MARKER = { bold = 1, italic = 1, underline = 1, strike = 1, code = 1, verbatim = 1 }

local function hide_inline(add, format, text, nodes)
  for _, n in ipairs(nodes) do
    local s, f = n.start, n.finish
    if format == "org" and MARKER[n.kind] then
      add(s, s + 1)
      add(f - 1, f)
    elseif MARKER[n.kind] then
      local first = text:sub(s + 1, s + 1)
      local run = #text:match("^%" .. first .. "+", s + 1)
      local size = n.kind == "bold" and 2 or n.kind == "italic" and 1 or run
      add(s, s + size)
      add(f - size, f)
    elseif n.kind == "link" and format == "org" then
      add(s, n.desc_start or n.target_start)
      add(n.desc_finish or n.target_finish, f)
    elseif n.kind == "link" and n.children and n.children[1] then
      add(s, n.children[1].start)
      add(n.children[#n.children].finish, f)
    elseif n.kind == "url" and text:sub(s + 1, s + 1) == "<" then
      add(s, s + 1)
      add(f - 1, f)
    end
    if n.children then hide_inline(add, format, text, n.children) end
  end
end

-- The items of the lines [first, last]: { items by line }, and whether a section is still
-- being parsed and is missing.
local function compute(buf, tree, first, last)
  local format, lines, waiting = tree.format or "org", {}, false

  local function put(item)
    local line = buf:byte_to_line(item.pos)
    if line < first or line > last then return end
    local list = lines[line]
    if not list then
      list = {}
      lines[line] = list
    end
    list[#list + 1] = item
  end

  local sec = tree:section_at_line(first)
  while sec and tree:line_start_of(sec) <= last do
    local base, text = tree:start_of(sec), sec.text
    local gone = 0 -- columns hidden so far
    -- Hides the bytes [s, f) of the section, line by line.
    local function add(s, f)
      while s < f do
        local nl = text:find("\n", s + 1, true)
        local stop = nl and math.min(nl - 1, f) or f
        if stop > s then
          put { pos = base + s, finish = base + stop, kind = "hide" }
          gone = gone + core.text.width(text:sub(s + 1, stop))
        end
        s = stop + 1
      end
    end
    local function bullet(s, f, sign, face)
      put { pos = base + s, text = string.rep(" ", f - s - 1) .. sign, face = face }
      add(s, f)
    end
    local function walk(node)
      local root = doc.inline(tree, node)
      if root then hide_inline(add, format, text, root.children) end
    end

    local blocks, stale = tree:blocks(sec)
    waiting = waiting or stale or blocks == nil
    local h = sec.heading
    if h then
      if format == "org" then
        bullet(0, h.level, HEADING_BULLETS[(h.level - 1) % #HEADING_BULLETS + 1], "org_heading_" .. math.min(h.level, 6))
      elseif not h.setext then
        add(h.start, h.title_start)
        local eol = (text:find("[\r\n]", h.title_finish + 1) or #text + 1) - 1
        add(h.title_finish, eol)
      end
      gone = 0
      walk(h)
      -- Tags stay in their column.
      if gone > 0 and h.tag_ranges and h.tag_ranges[1] then
        put { pos = base + h.tag_ranges[1].start - 1, text = string.rep(" ", gone), face = "shadow" }
      end
    end

    local top = tree:line_start_of(sec)
    for _, b in ipairs(not stale and blocks or {}) do
      if top + b.line <= last and top + b.end_line > first then
        if b.kind == "paragraph" then
          walk(b)
        elseif b.kind == "item" and not b.ordered then
          local at = text:match("^[ \t]*()[-+*][ \t\r\n]", b.start + 1)
          if at then
            local depth, up = 0, b.parent
            while up do
              if up.kind == "item" then depth = depth + 1 end
              up = up.parent
            end
            bullet(at - 1, at, LIST_BULLETS[math.min(depth, #LIST_BULLETS - 1) + 1], "org_bullet")
          end
        end
      end
    end
    local i = tree:ord(sec)
    sec = i and tree.sections[i + 1]
  end
  return lines, waiting
end

---------------------------------------------------------------------------
-- Views
---------------------------------------------------------------------------

local shown = setmetatable({}, { __mode = "k" }) -- view -> what its items were made for

local function clear(v)
  if shown[v] then
    shown[v] = nil
    inline.clear(v, NS)
  end
end

local function refresh(v)
  local buf = v.buf
  if not FORMAT[buf.major_mode] or not vars.get("doc_hide_markers", buf) then return clear(v) end

  -- A page around the visible lines: hiding text brings more of them on screen.
  local vr = core.ui.visible_range(v.id)
  local page = v:visible_lines()
  local first = math.max(0, vr.first_line - page)
  local last = math.min(buf:line_count() - 1, vr.last_line + page)
  local st = shown[v]
  local same = st and st.buf == buf and st.gen == buf.gen and st.mode == buf.major_mode
    and st.first <= vr.first_line and st.last >= math.min(vr.last_line, last)
  if not same then
    local tree = doc.for_buffer(buf):tree()
    if tree.finish_pending then tree:finish_pending() end
    local lines, waiting = compute(buf, tree, first, last)
    st = { buf = buf, gen = buf.gen, mode = buf.major_mode, first = first, last = last, lines = lines }
    shown[v] = st
    if waiting then
      timer.after(30, function()
        if shown[v] == st and v.buf == buf then
          st.gen = nil
          v:invalidate()
        end
      end)
    end
  end

  local point_line = buf:byte_to_line(v:point())
  if same and (st.point_line == point_line or not (st.lines[st.point_line] or st.lines[point_line])) then
    st.point_line = point_line
    return
  end
  st.point_line = point_line
  local items = {}
  for line, list in pairs(st.lines) do
    if line ~= point_line then
      for _, item in ipairs(list) do items[#items + 1] = item end
    end
  end
  inline.set(v, NS, items)
end

hooks.add("view_before_decor", refresh)

commands.define("doc_toggle_markers", function()
  local buf = buffer.current()
  local on = not vars.get("doc_hide_markers", buf)
  vars.set_local(buf, "doc_hide_markers", on)
  for v in pairs(shown) do
    if v.buf == buf then v:invalidate() end
  end
  view.current():invalidate()
  echo.show(on and "Markers hidden except on this line" or "Markers shown")
end, "Show or hide the markers of Org and Markdown in this buffer")

return M
