-- cmd.doc_looks: how Org and Markdown text is shown. The text itself never changes.
--
-- Markers (*bold*, the target of a link, "##") are hidden and stars and list signs show as
-- bullets, except on the line of point, where everything shows as it is. A bullet is as wide
-- as what it stands for. Table cells keep their markers: hiding them would move the bars.
-- A link to a picture file without a description (Org), ![alt](file) (Markdown): the picture
-- shows below the line, also while point is on it. Only files, never the web.
--
-- In Org, text shows indented to the title of its heading, and the rows of a wrapped list
-- item start below its text.
--
-- Settings: doc_hide_markers, doc_show_pictures, org_indent
-- Commands: doc_toggle_markers, doc_toggle_pictures, org_indent_mode
local buffer = require "buffer"
local commands = require "commands"
local core = require "core"
local doc = require "doc"
local doc_edit = require "cmd.doc_edit"
local echo = require "echo"
local faces = require "faces"
local hooks = require "hooks"
local inline = require "inline"
local org = require "doc.org"
local pictures = require "pictures"
local timer = require "timer"
local vars = require "vars"
local view = require "view"

local ffi = core.ffi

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

vars.define("doc_show_pictures", {
  default = true,
  type = "boolean",
  buffer_local = true,
  doc = "Whether Org and Markdown show linked picture files below their line.",
})

vars.define("org_indent", {
  default = true,
  type = "boolean",
  buffer_local = true,
  doc = "Whether Org text shows indented under its heading. The file does not change.",
})

---------------------------------------------------------------------------
-- What to hide
---------------------------------------------------------------------------

-- Inline nodes with the same marker before and after their text.
local MARKER = { bold = true, italic = true, underline = true, strike = true, code = true, verbatim = true }

-- Hides the markers of inline nodes, in the order of the text. picture(node) -> whether the
-- node's picture is shown.
local function hide_inline(add, picture, format, text, nodes)
  for _, n in ipairs(nodes) do
    local s, f = n.start, n.finish
    local from, to = s, f -- what stays: [from, to)
    if MARKER[n.kind] then
      local size = 1
      if format == "markdown" and n.kind == "bold" then
        size = 2
      elseif format == "markdown" and n.kind ~= "italic" then
        size = #text:match(text:byte(s + 1) == 96 and "^`+" or "^~+", s + 1)
      end
      from, to = s + size, f - size
    elseif n.kind == "image" then
      if picture(n) then
        from = text:find("[", s + 1, true)
        to = from + #(n.description or "")
      end
    elseif n.kind == "link" and format == "org" and n.format ~= "angle" then
      from, to = n.desc_start or n.target_start, n.desc_finish or n.target_finish
      if n.image and not n.desc_start then picture(n) end
    elseif n.kind == "link" and n.children and n.children[1] then
      from, to = n.children[1].start, n.children[#n.children].finish
    elseif (n.kind == "url" or n.kind == "link") and text:byte(s + 1) == 60 then
      from, to = s + 1, f - 1
    end
    add(s, from)
    if n.children then hide_inline(add, picture, format, text, n.children) end
    add(to, f)
  end
end

-- The indentation of an Org section's lines [first, last]: for each an "at" item of blanks
-- and a "hang" item for its further rows. With .indent set, they also stay on the line of point.
local function indent_items(buf, tree, sec, first, last)
  local out = {}
  local base, top = tree:start_of(sec), tree:line_start_of(sec)
  local depth = sec.heading and sec.heading.level + 1 or 0
  local blank = string.rep(" ", depth)
  local tab = string.rep(" ", vars.get("tab_width", buf) or 8)
  local face = faces.id("shadow")
  local at_end = base + #sec.text == buf:len()
  for line = first, math.min(last, buf:line_count() - 1 - top) do
    local ls, le = buf:line_bounds(top + line)
    local at, to = ls - base, le - base
    if at > #sec.text or at == #sec.text and not at_end then break end
    local lead = 0
    if line > 0 or not sec.heading then
      if depth > 0 then
        out[#out + 1] = { at = at, line = line, text = blank, width = depth, face = face, kind = "at", indent = true }
      end
      local text = sec.text:sub(at + 1, to)
      lead = text:match("^[ \t]*[-+][ \t]+()") or text:match("^[ \t]+%*[ \t]+()")
        or text:match("^[ \t]*%d+[.)][ \t]+()") or text:match("^[ \t]*()")
      lead = #text:sub(1, lead - 1):gsub("\t", tab)
    end
    if depth + lead > 0 then
      out[#out + 1] = { at = at, to = to, line = line, cells = depth + lead, kind = "hang", indent = true }
    end
  end
  return out
end

-- Two lists of items sorted by .at as one; those of `a` first where they meet.
local function merged(a, b)
  if not a[1] then return b end
  local out, j = {}, 1
  for _, item in ipairs(b) do
    while a[j] and a[j].at <= item.at do
      out[#out + 1] = a[j]
      j = j + 1
    end
    out[#out + 1] = item
  end
  for i = j, #a do out[#out + 1] = a[i] end
  return out
end

-- The items of a section on its lines [first, last], as inline.set_sorted takes them, with
-- .line, .at and .to, their place in the section.
-- opts: { hiding, showing, indenting, max_w, max_h, pictures }.
-- The second result says that they hold only until something else changes.
local function section_items(buf, tree, sec, blocks, first, last, opts)
  local format, text = tree.format or "org", sec.text
  local base, top = tree:start_of(sec), tree:line_start_of(sec)
  local out, passing = {}, false

  local function put(item)
    item.line = buf:byte_to_line(base + item.at) - top
    if item.line >= first and item.line <= last then out[#out + 1] = item end
  end
  -- Hides the bytes [s, f), line by line; returns their columns.
  local function add(s, f)
    while opts.hiding and s < f do
      local nl = text:find("\n", s + 1, true)
      local stop = nl and math.min(nl - 1, f) or f
      if stop > s then put { at = s, to = stop, kind = "hide" } end
      s = stop + 1
    end
  end
  local function label(at, str, face)
    if opts.hiding then put { at = at, text = str, width = core.text.width(str), face = faces.id(face), kind = "at" } end
  end
  local function bullet(s, f, sign, face)
    label(s, string.rep(" ", f - s - 1) .. sign, face)
    add(s, f)
  end
  local function picture(n)
    local target = n.target
    if not opts.showing or target:match("^%a[%w+.-]+:") and not target:match("^file:") then return false end
    if format == "markdown" then
      target = target:gsub("%%(%x%x)", function(hex) return string.char(tonumber(hex, 16)) end)
    end
    passing = true -- it may load, or change on disk
    local id = pictures.get(opts.pictures, doc_edit.file_target(buf, target), opts.max_w, opts.max_h)
    if id then put { at = n.start, image = id, kind = "image" } end
    return id ~= nil
  end
  local function walk(node)
    local root = doc.inline(tree, node)
    if root then hide_inline(add, picture, format, text, root.children) end
  end

  local h = sec.heading
  if h and first == 0 then
    if format == "org" then
      bullet(0, h.level, HEADING_BULLETS[(h.level - 1) % #HEADING_BULLETS + 1], "org_heading_" .. math.min(h.level, 6))
    elseif not h.setext then
      add(h.start, h.title_start)
    end
    local before = #out
    walk(h)
    if format == "markdown" and not h.setext then
      add(h.title_finish, (text:find("[\r\n]", h.title_finish + 1) or #text + 1) - 1)
    elseif h.tag_ranges and h.tag_ranges[1] then
      -- Tags stay in their column.
      local gone = 0
      for i = before + 1, #out do
        if out[i].to then gone = gone + core.text.width(text:sub(out[i].at + 1, out[i].to)) end
      end
      if gone > 0 then label(h.tag_ranges[1].start - 1, string.rep(" ", gone), "shadow") end
    end
  end

  for _, b in ipairs(blocks) do
    if b.line <= last and b.end_line > first then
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
  if opts.indenting then out = merged(indent_items(buf, tree, sec, first, last), out) end
  return out, passing
end

---------------------------------------------------------------------------
-- Views
---------------------------------------------------------------------------

-- Sections up to this many lines are kept whole, so that an edit makes only its own again.
local KEPT_LINES = 200

-- view -> { buf, mode, opts, first, last (lines), gen, point_line,
--           kept = { section -> { text, blocks, heading, links, items } },
--           parts = { { sec, text, top, items } } }
local shown = setmetatable({}, { __mode = "k" })

local function clear(v)
  local st = shown[v]
  if st then
    shown[v] = nil
    inline.clear(v, NS)
    pictures.release(st.opts.pictures)
  end
end

hooks.add("view_destroyed", function(v)
  local st = shown[v]
  shown[v] = nil
  if st then pictures.release(st.opts.pictures) end
end)

-- The items of a part for its section's text of now, which is not parsed yet: those before
-- and after what has changed.
local function carried(buf, part, text, base, top)
  local old_len, new_len = #part.text, #text
  local old, new = ffi.cast("const char*", part.text), ffi.cast("const char*", text)
  local most = math.min(old_len, new_len)
  local head, tail = 0, 0
  while head < most and old[head] == new[head] do head = head + 1 end
  while tail < most - head and old[old_len - tail - 1] == new[new_len - tail - 1] do tail = tail + 1 end
  local items = {}
  for _, item in ipairs(part.items) do
    local hang = item.kind == "hang"
    -- Indentation stays at the start of its line when text is typed there.
    local by = not (item.indent and item.at <= head) and item.at >= old_len - tail and new_len - old_len
      or (not hang and item.to or item.at) <= head and 0
    if by then
      local moved = {}
      for key, value in pairs(item) do moved[key] = value end
      moved.at = item.at + by
      moved.pos = base + moved.at
      moved.line = buf:byte_to_line(moved.pos) - top
      if item.to then
        -- The line of a "hang" item may itself have changed.
        moved.to = hang and (text:find("\n", moved.at + 1, true) or new_len + 1) - 1 or item.to + by
        moved.finish = base + moved.to
      end
      items[#items + 1] = moved
    end
  end
  return items
end

-- Whether a section on the lines [first, last] is still being parsed.
local function parsing(tree, first, last)
  local i = tree:ord(tree:section_at_line(first))
  while i and tree.sections[i] and tree:line_start_of(tree.sections[i]) <= last do
    local blocks, stale = tree:blocks(tree.sections[i])
    if stale or not blocks then return true end
    i = i + 1
  end
  return false
end

-- Finds the items of the lines [st.first, st.last]. Whether a section is still being parsed.
local function collect(st, buf, tree)
  local parts, kept = {}, setmetatable({}, { __mode = "k" })
  local waiting = parsing(tree, st.first, st.last)
  -- A changed link definition or radio target elsewhere changes what is a link here. Not while
  -- a section is parsed in the background: this would parse it at once.
  if not waiting then
    if tree.link_defs then tree:link_defs() else org.radio_targets(tree) end
  end
  local sec = tree:section_at_line(st.first)
  while sec do
    local base, top = tree:start_of(sec), tree:line_start_of(sec)
    if top > st.last then break end
    local blocks, stale = tree:blocks(sec)
    if stale or not blocks then
      for _, part in ipairs(st.parts or {}) do
        if part.sec == sec or part.top == top then
          parts[#parts + 1] = { sec = sec, text = sec.text, top = top, items = carried(buf, part, sec.text, base, top) }
          break
        end
      end
    else
      local links = tree._link_version or tree._radio_version
      local k = st.kept[sec]
      if not k or k.text ~= sec.text or k.blocks ~= blocks or k.heading ~= sec.heading or k.links ~= links then
        local whole = sec.lines <= KEPT_LINES
        local passing
        k = { text = sec.text, blocks = blocks, heading = sec.heading, links = links }
        k.items, passing = section_items(buf, tree, sec, blocks,
          whole and 0 or math.max(0, st.first - top), whole and sec.lines or st.last - top, st.opts)
        if whole and not passing then kept[sec] = k end
      else
        kept[sec] = k
      end
      if k.base ~= base then
        k.base = base
        for _, item in ipairs(k.items) do
          item.pos = base + item.at
          if item.to then item.finish = base + item.to end
        end
      end
      parts[#parts + 1] = { sec = sec, text = sec.text, top = top, items = k.items }
    end
    local i = tree:ord(sec)
    sec = i and tree.sections[i + 1]
  end
  st.parts, st.kept = parts, kept
  pictures.done(st.opts.pictures, waiting)
  return waiting
end

local function refresh(v)
  local buf = v.buf
  local hiding = vars.get("doc_hide_markers", buf)
  local showing = vars.get("doc_show_pictures", buf)
  local indenting = buf.major_mode == "org-mode" and vars.get("org_indent", buf)
  if not FORMAT[buf.major_mode] or not (hiding or showing or indenting) then return clear(v) end

  -- A page around the visible lines: hiding text brings more of them on screen.
  local vr = core.ui.visible_range(v.id)
  local page = v:visible_lines()
  -- Pictures fit the text's width and leave some lines around them. In steps, so that they
  -- are not loaded again for every pixel a window is resized by.
  local max_w = math.floor((core.ui.text_width(v.id) - (indenting and core.ui.scale_px(40) or 0)) / 50) * 50
  local max_h = math.floor(math.min(page * core.ui.metrics().line_h * 0.6, core.ui.scale_px(480)) / 50) * 50
  showing = showing and max_w > 0 and max_h > 0

  local st = shown[v]
  if not st or st.buf ~= buf or st.mode ~= buf.major_mode or st.opts.hiding ~= hiding
    or st.opts.showing ~= showing or st.opts.indenting ~= indenting
    or st.opts.max_w ~= max_w or st.opts.max_h ~= max_h then
    if st then pictures.release(st.opts.pictures) end
    st = { buf = buf, mode = buf.major_mode, kept = {} }
    st.again = function()
      if shown[v] == st then
        st.gen = nil
        v:invalidate()
      end
    end
    st.opts = {
      hiding = hiding, showing = showing, indenting = indenting, max_w = max_w, max_h = max_h,
      pictures = pictures.user(st.again),
    }
    shown[v] = st
  end

  local last_line = buf:line_count() - 1
  local same = st.gen == buf.gen and st.first <= vr.first_line and st.last >= math.min(vr.last_line, last_line)
  if not same then
    st.gen = buf.gen
    st.first, st.last = math.max(0, vr.first_line - page), math.min(last_line, vr.last_line + page)
    local tree = doc.for_buffer(buf):tree()
    if tree.finish_pending then tree:finish_pending() end
    if collect(st, buf, tree) then timer.after(30, st.again) end
  end

  local point_line = buf:byte_to_line(v:point())
  if same and st.point_line == point_line then return end
  st.point_line = point_line
  local items = {}
  for _, part in ipairs(st.parts) do
    local line = point_line - part.top
    for _, item in ipairs(part.items) do
      if item.line ~= line or item.image or item.indent then items[#items + 1] = item end
    end
  end
  inline.set_sorted(v, NS, items)
end

hooks.add("view_before_decor", refresh)

local function toggle(name, on_message, off_message)
  local buf = buffer.current()
  local on = not vars.get(name, buf)
  vars.set_local(buf, name, on)
  for v, st in pairs(shown) do
    if v.buf == buf then
      st.gen = nil
      v:invalidate()
    end
  end
  view.current():invalidate()
  echo.show(on and on_message or off_message)
end

commands.define("doc_toggle_markers", function()
  toggle("doc_hide_markers", "Markers hidden except on this line", "Markers shown")
end, "Show or hide the markers of Org and Markdown in this buffer")

commands.define("org_indent_mode", function()
  toggle("org_indent", "Org text shows indented under its heading", "Org text shows as it is in the file")
end, "Show Org text indented under its heading, or as it is in the file")

commands.define("doc_toggle_pictures", function()
  toggle("doc_show_pictures", "Pictures shown", "Pictures hidden")
end, "Show or hide the pictures of Org and Markdown in this buffer")

return M
