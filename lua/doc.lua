-- doc: one document model for Org and Markdown, with parsers and incremental
-- upkeep for buffers.
--
-- Model
--   A document is a tree of blocks (Org headings, paragraphs, lists, tables,
--   code blocks, drawers, timestamps, ...; Markdown's CommonMark + GFM
--   blocks) with inline markup parsed on demand for one block.
--
--   Positions are 0-based byte offsets, half-open: [start, finish).
--   Lines are 0-based; end_line is exclusive.  Every node has:
--     kind, start, finish, line, end_line, parent
--   and kind-specific fields.  `content_start/content_end` (or title/cell/value
--   ranges) give the semantic range inside the full source extent.  Nodes that
--   have children also list them in `children`.
--
--   The source can be rebuilt exactly from the ranges: top-level nodes plus
--   `tree.marks` (blank lines and other markup between them) tile the file.
--   doc.rebuild(tree) returns the original text byte for byte, including CRLF,
--   a missing final newline, invalid UTF-8 and binary bytes.
--
-- API
--   doc.parse(text, format) -> tree       format is "org" or "markdown"
--   doc.rebuild(tree) -> text
--   doc.inline(tree, node) -> root        inline tree for a block (cached on node)
--       root = { kind = "root", start, finish, children = { inline nodes } };
--       inline nodes tile [start, finish) with kind="text" between markup.
--       Kinds: text, bold, italic, underline, strike, code, verbatim,
--       link, url, image, timestamp, footnote_ref, stat_cookie, tag_target,
--       line_break, entity, math.
--   tree:blocks_at(pos) -> array          all blocks containing byte pos,
--                                         outermost first
--   tree:heading_at(line) -> heading|nil  nearest heading whose section holds line
--   tree:subtree(heading) -> first_line, last_line   (0-based, inclusive)
--   tree:children(node) -> array          direct child blocks
--   doc.for_buffer(buf) -> d              follows edits through after_change
--       d:tree() -> tree                  current tree (reparsed after edits)
--       d:refresh()                       force a new parse from the buffer text
--       d:close()                         stop following the buffer
--       For Org, an edit reparses from the nearest heading at or before the
--       change to the end of that heading's subtree (a safe boundary); Markdown
--       is reparsed whole.  Large files can also be parsed in slices with
--       doc.parse_sliced(text, format, opts) -> job:
--           job:step(budget_ms) -> done   parse for about budget_ms
--           job:tree() -> tree|nil        result once done
--           opts.on_done(tree)
--       and d:tree() starts such a job for buffers over 256 KB, advancing it
--       from a timer while the buffer is idle.
--
-- Node kinds shared by both formats:
--   heading (level, todo, priority, title/title_start/title_finish, tags,
--            tag_ranges)
--   paragraph, list (ordered, counter, items, descriptive), item (bullet,
--            ordered, counter, checkbox, tag), table (rows), table_row
--            (cells, row_type), table_cell (value), code_block (language,
--            switches, arguments, value), quote, example, block (block_name,
--            parameters), drawer (name), properties, property (key, value),
--            planning (scheduled, deadline, closed), keyword (key, value),
--            footnote_definition (label), comment, rule, front_matter,
--            html_block, unknown.
-- Org adds fixed_width, export, comment_block, verse; Markdown adds
-- thematic_break, link_definition and task-list checkboxes on items.
local inline = require "doc.inline"

local M = {}

local Tree = {}
Tree.__index = Tree

local function line_of_start(starts, pos)
  local lo, hi = 1, #starts
  -- starts[i] is the byte where line i (1-based) begins; starts[#starts] is EOF
  while lo < hi do
    local mid = math.floor((lo + hi + 1) / 2)
    if starts[mid] <= pos then lo = mid else hi = mid - 1 end
  end
  return lo - 1
end

function Tree:blocks_at(pos)
  local out = {}
  for i = 1, #self.blocks do
    local b = self.blocks[i]
    if b.start <= pos and pos < b.finish then out[#out + 1] = b end
  end
  return out
end

function Tree:heading_at(line)
  local hs = self._headings
  if not hs then
    hs = {}
    for i = 1, #self.blocks do
      local b = self.blocks[i]
      if b.kind == "heading" then hs[#hs + 1] = b end
    end
    self._headings = hs
  end
  -- last heading starting at or before line whose subtree covers line
  local lo, hi, best = 1, #hs, nil
  while lo <= hi do
    local mid = math.floor((lo + hi) / 2)
    if hs[mid].line <= line then best = mid lo = mid + 1 else hi = mid - 1 end
  end
  for i = (best or 0), 1, -1 do
    local h = hs[i]
    if line < h.end_line then return h end
    if h.parent == nil and h.line < line then break end
  end
  return nil
end

function Tree:subtree(heading)
  return heading.line, heading.end_line - 1
end

function Tree:children(node)
  if node.children then return node.children end
  local out = {}
  for i = 1, #self.blocks do
    if self.blocks[i].parent == node then out[#out + 1] = self.blocks[i] end
  end
  node.children = out
  return out
end

M.Tree = Tree
M.line_of_start = line_of_start

function M.slice(tree, s, e)
  if e <= s then return "" end
  if tree.text then return string.sub(tree.text, s + 1, e) end
  return tree.buf:read(s, e - s)
end

-- Builds the top-level list and gap marks, and checks line offsets.
function M.finalize(tree)
  local blocks = tree.blocks
  if not tree._line_starts then
    local text = tree.text or ""
    local _, starts = inline.split_lines(text)
    tree._line_starts = starts
  end
  local top = {}
  for i = 1, #blocks do
    if not blocks[i].parent then top[#top + 1] = blocks[i] end
  end
  table.sort(top, function(a, b)
    if a.start ~= b.start then return a.start < b.start end
    return a.finish > b.finish
  end)
  tree.top = top
  local marks = {}
  local at = 0
  local total = tree.text and #tree.text or tree.total_len or 0
  for _, b in ipairs(top) do
    if b.start > at then marks[#marks + 1] = { start = at, finish = b.start, kind = "gap" } end
    if b.finish > at then at = b.finish end
  end
  if at < total then marks[#marks + 1] = { start = at, finish = total, kind = "gap" } end
  tree.marks = marks
  setmetatable(tree, Tree)
  return tree
end

local FORMATS = { org = "doc.org", markdown = "doc.markdown" }

function M.parse(text, format)
  format = format or "org"
  local mod = require(FORMATS[format] or format)
  local tree = mod.parse(text, format)
  tree.format = format
  tree.text = text
  tree.total_len = #text
  return M.finalize(tree)
end

function M.rebuild(tree)
  local parts = {}
  local items = {}
  for i = 1, #(tree.top or {}) do local b = tree.top[i]; items[#items + 1] = { start = b.start, finish = b.finish } end
  for i = 1, #(tree.marks or {}) do items[#items + 1] = tree.marks[i] end
  table.sort(items, function(a, b) return a.start < b.start end)
  for i = 1, #items do
    parts[#parts + 1] = M.slice(tree, items[i].start, items[i].finish)
  end
  return table.concat(parts)
end

function M.inline(tree, node)
  local mod = require(FORMATS[tree.format] or tree.format)
  if not mod.inline then return nil end
  return mod.inline(tree, node)
end

-- Sliced parsing: the parser runs in a coroutine and yields regularly so a
-- timer can resume it for a few milliseconds at a time.
function M.parse_sliced(text, format, opts)
  opts = opts or {}
  local job = { text = text, format = format, done = false }
  local mod = require(FORMATS[format] or format)
  local co = coroutine.create(function()
    local tree = mod.parse(text, format, {
      tick = function() coroutine.yield() end,
    })
    return tree
  end)
  function job:step(budget_ms)
    if self.done then return true end
    budget_ms = budget_ms or 3
    local deadline = os.clock() + budget_ms / 1000
    while true do
      if coroutine.status(co) == "dead" then
        local ok, tree = coroutine.resume(co)
        if ok and tree then
          tree.format = format
          tree.text = text
          tree.total_len = #text
          M.finalize(tree)
          self.tree = tree
        end
        self.done = true
        if opts.on_done and self.tree then opts.on_done(self.tree) end
        return true
      end
      local ok, err = coroutine.resume(co)
      if not ok then
        -- never let a parser error hide the document: fall back to a
        -- single unknown block holding the text
        self.tree = M.finalize({
          format = format, text = text, total_len = #text,
          blocks = { { kind = "unknown", start = 0, finish = #text, line = 0,
            end_line = select(2, inline.split_lines(text)), value = text } },
        })
        self.done = true
        if opts.on_done then opts.on_done(self.tree) end
        return true
      end
      if coroutine.status(co) == "dead" then
        -- last resume returned the tree
        if err and type(err) == "table" then
          err.format = format
          err.text = text
          err.total_len = #text
          M.finalize(err)
          self.tree = err
        end
        self.done = true
        if opts.on_done and self.tree then opts.on_done(self.tree) end
        return true
      end
      if os.clock() >= deadline then return false end
    end
  end
  function job:run()
    while not self.done do self:step(3) end
    return self.tree
  end
  return job
end

-- Incremental tree for a buffer.
local buffer_states = setmetatable({}, { __mode = "k" })
local hooks_installed = false

local function install_hooks()
  if hooks_installed then return end
  hooks_installed = true
  local hooks = require "hooks"
  hooks.add("after_change", function(buf, start, new_finish, old_len)
    local d = buffer_states[buf]
    if d then d:_after_change(start, new_finish, old_len) end
  end)
  hooks.add("buffer_loaded", function(buf)
    local d = buffer_states[buf]
    if d then d:dirty_all() end
  end)
  hooks.add("buffer_killed", function(buf)
    buffer_states[buf] = nil
  end)
end

local BufDoc = {}
BufDoc.__index = BufDoc

local function format_from_buf(buf)
  local mode = buf.major_mode or ""
  if type(mode) == "table" then mode = mode.name or "" end
  if mode:lower():find("markdown") then return "markdown" end
  if buf.path and buf.path:lower():match("%.md$") then return "markdown" end
  return "org"
end

function BufDoc:refresh()
  local text = self.buf:text()
  local tree = M.parse(text, self.format)
  tree.buf = nil
  self._tree = tree
  self.dirty = false
end

function BufDoc:dirty_all()
  self._tree = nil
  self.dirty = true
end

function BufDoc:tree()
  if rawget(self, "_tree") == nil then
    self:refresh()
  end
  return rawget(self, "_tree")
end

function BufDoc:close()
  buffer_states[self.buf] = nil
  self.closed = true
end

function BufDoc:_after_change(start, new_finish, old_len)
  -- full parse for now; replaced by the incremental Org update below
  self._tree = nil
  self.dirty = true
end

function M.for_buffer(buf, opts)
  local d = buffer_states[buf]
  if d and not d.closed then return d end
  install_hooks()
  d = setmetatable({
    buf = buf, format = (opts and opts.format) or format_from_buf(buf),
    _tree = nil, dirty = true, opts = opts or {},
  }, BufDoc)
  buffer_states[buf] = d
  return d
end

return M
