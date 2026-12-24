-- doc: one document model for Org and Markdown, with parsers and incremental
-- upkeep for buffers.
--
-- Org model: SECTIONS
--   An Org document is an array `tree.sections`: the preamble (the text before
--   the first heading, if non-empty), then one section per heading line, up to
--   the next heading line of any level.  A section is a plain table:
--       { text, length, lines,
--         heading = { kind="heading", level, todo, priority, title,
--                     title_start, title_finish, tags, tag_ranges, ... } | nil,
--         heading_line, heading_bytes, body_start, body_line,
--         blocks = blocks | nil, ready = bool, stale = bool, parsing = bool }
--   `section.text` is the exact source of the section.  The heading's title /
--   tag ranges and all body block ranges are RELATIVE TO THE SECTION START
--   (bytes 0-based half-open, lines 0-based with exclusive end_line).  Heading
--   lines are line 0; body_line is 1 for a heading section and 0 for the
--   preamble.  Use tree:start_of(section) / tree:abs_start(node) for document
--   positions.  Bodies are parsed on demand and cached in section.blocks.
--
--   A line matching ^%*+[ \t] starts a section regardless of context, so
--   splitting needs no parser context.  Prefix sums of section byte lengths and
--   line counts are valid up to tree._prefix_n; an edit in section k lowers
--   _prefix_n to k and they are extended lazily when asked.
--
--   Tree methods (Org):
--     tree:start_of(section) / end_of(section) / line_start_of(section)
--     tree:section_at(pos) / section_at_line(line)   (binary search)
--     tree:blocks(section, opts) -> blocks, stale     parse body on demand;
--         a section body over 64 KB parses in 2 ms timer slices and returns
--         the previous blocks with stale=true until ready
--     tree:finish_section(section) / blocks_sync(section)
--     tree:abs_start(node) / abs_finish(node) / abs_range(node)
--     tree:blocks_at(pos)
--     tree:heading_at(line)
--     tree:parent(section_or_heading) / children / next_sibling / previous_sibling
--     tree:subtree(section_or_heading) -> first_line, last_line (0-based inclusive)
--     tree:apply_edit(start, new_finish, old_len, read)   used by for_buffer
--
-- Markdown section tree
--   Markdown uses the same section model and tree methods as Org.  Sections
--   start at top-level ATX/Setext headings outside fenced code, HTML blocks,
--   quotes and lists; a section stores the scanner context state at its start
--   (fence, HTML block, quote/list, front matter).  An empty document has one
--   empty preamble section in both formats.  Block and inline ranges are
--   section-relative.  `tree:apply_edit` re-scans from a settled section with
--   a resumable line scanner and splices only the changed sections.  If a
--   scan cannot settle within the first slice it continues in timer slices.
--   While a re-scan is pending, `tree.sections` and queries (`section_at`,
--   `blocks_sync`, `heading_at`, inline) keep returning the last settled tree;
--   `tree:finish_pending()` or the timer completes the pending scan and applies
--   the new sections.  Link reference definitions are cached per section;
--   `tree:link_defs()` rebuilds from the caches and bumps the inline cache
--   version only when the merged map changes (first definition wins).
--
-- Inline: doc.inline(tree, node) returns
--   { kind="root", start, finish, children={ inline nodes } } with positions
--   relative to the node's section (same coordinate system as the node).
--   Kinds: text, bold, italic, underline, strike, code, verbatim, link, url,
--   image, timestamp, footnote_ref, stat_cookie, tag_target, line_break,
--   entity, math (Markdown also: html).
--
-- API
--   doc.parse(text, format) -> tree
--   doc.rebuild(tree) -> text
--   doc.inline(tree, node)
--   doc.for_buffer(buf) -> d   d:tree(), d:refresh(), d:close()
--   doc.parse_sliced(text, format, opts) -> job   job:step(ms), job:tree(), job:run()
--       Parser errors are raised, never turned into a block.
local inline = require "doc.inline"

local M = {}

local function line_of_start(starts, pos)
  local lo, hi = 1, #starts
  while lo < hi do
    local mid = math.floor((lo + hi + 1) / 2)
    if starts[mid] <= pos then lo = mid else hi = mid - 1 end
  end
  return lo - 1
end
M.line_of_start = line_of_start

-- -------------------------------------------------------------------------
-- Legacy flat tree (used by Markdown until Stage 3)

local LegacyTree = {}
LegacyTree.__index = LegacyTree

function LegacyTree:blocks_at(pos)
  local out = {}
  for i = 1, #self.blocks do
    local b = self.blocks[i]
    if b.start <= pos and pos < b.finish then out[#out + 1] = b end
  end
  return out
end

function LegacyTree:heading_at(line)
  local hs = self._headings
  if not hs then
    hs = {}
    for i = 1, #self.blocks do
      if self.blocks[i].kind == "heading" then hs[#hs + 1] = self.blocks[i] end
    end
    self._headings = hs
  end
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

function LegacyTree:subtree(heading)
  return heading.line, heading.end_line - 1
end

function LegacyTree:children(node)
  if node.children then return node.children end
  local out = {}
  for i = 1, #self.blocks do
    if self.blocks[i].parent == node then out[#out + 1] = self.blocks[i] end
  end
  node.children = out
  return out
end
M.Tree = LegacyTree

function M.slice(tree, s, e)
  if e <= s then return "" end
  if tree.text then return string.sub(tree.text, s + 1, e) end
  return tree.buf:read(s, e - s)
end

function M.finalize(tree)
  local blocks = tree.blocks or {}
  if not tree._line_starts then
    local _, starts = inline.split_lines(tree.text or "")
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
  setmetatable(tree, LegacyTree)
  return tree
end

-- -------------------------------------------------------------------------
-- Org section tree

local OrgTree = {}
OrgTree.__index = OrgTree
M.OrgTree = OrgTree

local function build_org(text)
  local org = require "doc.org"
  local sections, todo_set = org.split(text)
  local tree = {
    format = "org", text = text, sections = sections,
    _todo_set = todo_set, _todo_counts = {},
    _ords = setmetatable({}, { __mode = "k" }),
    _byte_starts = { [1] = 0 }, _line_starts = { [1] = 0 },
    _prefix_n = #sections > 0 and 1 or 0,
    _total_bytes = #text,
  }
  for i = 1, #sections do
    local sec = sections[i]
    tree._ords[sec] = i
    local tw = sec.todo_words
    if tw then
      for j = 1, #tw do
        local v = tw[j]
        tree._todo_counts[v] = (tree._todo_counts[v] or 0) + 1
      end
    end
  end
  setmetatable(tree, OrgTree)
  return tree
end

function OrgTree:ensure_prefix(i)
  local n = #self.sections
  if i > n then i = n end
  if i <= self._prefix_n then return end
  local bs, ls = self._byte_starts, self._line_starts
  local secs = self.sections
  for k = self._prefix_n + 1, i do
    local prev = secs[k - 1]
    bs[k] = bs[k - 1] + prev.length
    ls[k] = ls[k - 1] + prev.lines
  end
  self._prefix_n = i
end

function OrgTree:ord(section_or_heading)
  local sec = section_or_heading
  if sec.kind == "heading" then sec = sec._section end
  return self._ords[sec]
end

function OrgTree:start_of(section_or_heading)
  local i = self:ord(section_or_heading)
  if not i then error("doc: section not in this document", 2) end
  self:ensure_prefix(i)
  return self._byte_starts[i]
end

function OrgTree:line_start_of(section_or_heading)
  local i = self:ord(section_or_heading)
  if not i then error("doc: section not in this document", 2) end
  self:ensure_prefix(i)
  return self._line_starts[i]
end

function OrgTree:end_of(section_or_heading)
  local sec = section_or_heading
  if sec.kind == "heading" then sec = sec._section end
  return self:start_of(sec) + sec.length
end

function OrgTree:section_at(pos)
  local n = #self.sections
  if n == 0 then return nil end
  if pos <= 0 then return self.sections[1] end
  local lo, hi = 1, n
  while lo < hi do
    local mid = math.floor((lo + hi + 1) / 2)
    self:ensure_prefix(mid)
    if self._byte_starts[mid] <= pos then lo = mid else hi = mid - 1 end
  end
  return self.sections[lo]
end

function OrgTree:section_at_line(line)
  local n = #self.sections
  if n == 0 then return nil end
  if line <= 0 then return self.sections[1] end
  local lo, hi = 1, n
  while lo < hi do
    local mid = math.floor((lo + hi + 1) / 2)
    self:ensure_prefix(mid)
    if self._line_starts[mid] <= line then lo = mid else hi = mid - 1 end
  end
  return self.sections[lo]
end

function OrgTree:abs_start(node)
  local sec = node._section
  if not sec then
    if self._ords[node] then return self:start_of(node) end
    return node.start
  end
  return self:start_of(sec) + node.start
end

function OrgTree:abs_finish(node)
  local sec = node._section
  if not sec then
    if self._ords[node] then return self:start_of(node) + node.length end
    return node.finish
  end
  return self:start_of(sec) + node.finish
end

function OrgTree:abs_range(node)
  return self:abs_start(node), self:abs_finish(node)
end

local function cancel_section_job(section)
  local job = section._job
  if job then
    job.cancelled = true
    if job.handle then
      require("timer").cancel(job.handle)
      job.handle = nil
    end
    section._job = nil
    section.parsing = false
  end
end
M.cancel_section_job = cancel_section_job

local function start_section_job(tree, section, prev_blocks)
  cancel_section_job(section)
  section.blocks = prev_blocks
  section.stale = prev_blocks ~= nil
  section.ready = false
  section.parsing = true
  section._needs_parse = false
  local co = coroutine.create(function()
    return tree:parse_section_body(section, function() coroutine.yield() end)
  end)
  section._job = { co = co, tree = tree }
  local timer = require "timer"
  local function step()
    local job = section._job
    if not job or job.cancelled then return end
    local deadline = os.clock() + 0.0012
    while coroutine.status(job.co) ~= "dead" do
      local ok, res = coroutine.resume(job.co)
      if not ok then
        section._job = nil
        section.parsing = false
        error("doc: section parse: " .. tostring(res), 0)
      end
      if coroutine.status(job.co) == "dead" then
        section.blocks = res
        section.ready = true
        section.stale = false
        section.parsing = false
        section._job = nil
        return
      end
      if os.clock() >= deadline then break end
    end
    if section._job and not job.cancelled then job.handle = timer.after(0, step) end
  end
  local j0 = section._job
  if j0 then j0.handle = timer.after(0, step) end
end

function OrgTree:parse_section_body(section, tick)
  local org = require "doc.org"
  return org.parse_body(section, self._todo_set, tick)
end

function OrgTree:blocks(section, opts)
  if not section.ready and not section.parsing and (section.blocks == nil or section._needs_parse) then
    if section.length - section.body_start > 65536 and not (opts and opts.sync) then
      start_section_job(self, section, section.blocks)
    else
      section.blocks = self:parse_section_body(section)
      section.ready = true
      section.stale = false
      section._needs_parse = false
    end
  end
  return section.blocks, section.stale
end

function OrgTree:blocks_sync(section)
  if section._job then
    local job = section._job
    if job.handle then
      require("timer").cancel(job.handle)
      job.handle = nil
    end
    while coroutine.status(job.co) ~= "dead" do
      local ok, res = coroutine.resume(job.co)
      if not ok then
        section._job = nil
        section.parsing = false
        section._needs_parse = false
        error("doc: section parse: " .. tostring(res), 0)
      end
      if coroutine.status(job.co) == "dead" then
        section.blocks = res
        section.ready = true
        section.stale = false
        section.parsing = false
        section._needs_parse = false
        section._job = nil
      end
    end
  elseif section.blocks == nil or section._needs_parse then
    self:blocks(section, { sync = true })
  end
  return section.blocks
end

function OrgTree:finish_section(section) return self:blocks_sync(section) end

function OrgTree:all_blocks()
  local out = {}
  for i = 1, #self.sections do
    local sec = self.sections[i]
    local blocks = self:blocks_sync(sec) or {}
    for j = 1, #blocks do out[#out + 1] = blocks[j] end
  end
  return out
end

function OrgTree:blocks_at(pos)
  local sec = self:section_at(pos)
  if not sec then return {} end
  local rel = pos - self:start_of(sec)
  local out = {}
  if sec.heading and rel < sec.heading_bytes then out[#out + 1] = sec.heading end
  local blocks = self:blocks(sec) or {}
  for i = 1, #blocks do
    local b = blocks[i]
    if b.start <= rel and rel < b.finish then out[#out + 1] = b end
  end
  return out
end

function OrgTree:_section_index(sec)
  if sec.kind == "heading" then sec = sec._section end
  return self._ords[sec], sec
end

function OrgTree:heading_at(line)
  local sec = self:section_at_line(line)
  if not sec then return nil end
  local i = self._ords[sec]
  while i >= 1 do
    local s = self.sections[i]
    if s.heading then return s.heading end
    i = i - 1
  end
  return nil
end

function OrgTree:parent(section_or_heading)
  local i, sec = self:_section_index(section_or_heading)
  if not i or not sec.heading then return nil end
  local level = sec.heading.level
  for k = i - 1, 1, -1 do
    local h = self.sections[k].heading
    if h and h.level < level then return h end
  end
  return nil
end

function OrgTree:children(section_or_heading)
  local i, sec = self:_section_index(section_or_heading)
  if not i or not sec.heading then return {} end
  local target = sec.heading
  local level = target.level
  local out = {}
  local stack = { sec }
  for k = i + 1, #self.sections do
    local h = self.sections[k].heading
    if h then
      while #stack > 0 and stack[#stack].heading.level >= h.level do
        table.remove(stack)
      end
      local parent_sec = stack[#stack]
      if parent_sec == sec then out[#out + 1] = h end
      stack[#stack + 1] = self.sections[k]
    end
  end
  return out
end

function OrgTree:next_sibling(section_or_heading)
  local i, sec = self:_section_index(section_or_heading)
  if not i or not sec.heading then return nil end
  local level = sec.heading.level
  for k = i + 1, #self.sections do
    local h = self.sections[k].heading
    if h then
      if h.level < level then return nil end
      if h.level == level then return h end
    end
  end
  return nil
end

function OrgTree:previous_sibling(section_or_heading)
  local i, sec = self:_section_index(section_or_heading)
  if not i or not sec.heading then return nil end
  local level = sec.heading.level
  for k = i - 1, 1, -1 do
    local h = self.sections[k].heading
    if h then
      if h.level < level then return nil end
      if h.level == level then return h end
    end
  end
  return nil
end

function OrgTree:subtree(section_or_heading)
  local i, sec = self:_section_index(section_or_heading)
  if not i then return 0, -1 end
  local first_line = self:line_start_of(sec)
  if not sec.heading then
    return first_line, first_line + sec.lines - 1
  end
  local level = sec.heading.level
  local last_sec = sec
  for k = i + 1, #self.sections do
    local h = self.sections[k].heading
    if h and h.level <= level then break end
    last_sec = self.sections[k]
  end
  local last_line = self:line_start_of(last_sec) + last_sec.lines - 1
  return first_line, last_line
end

local function todo_set_from_counts(counts)
  local set = {}
  local any = false
  for value, count in pairs(counts) do
    if count > 0 then
      any = true
      -- replicate add_todo_words parsing from org.lua
      for tok in value:gmatch("%S+") do
        if tok ~= "|" then
          local word = tok:match("^([^%(%|]+)") or tok
          if word ~= "" then set[word] = true end
        end
      end
    end
  end
  if not any then set = { TODO = true, DONE = true } end
  return set
end

local function sets_equal(a, b)
  for k in pairs(a) do if not b[k] then return false end end
  for k in pairs(b) do if not a[k] then return false end end
  return true
end

function OrgTree:_apply_todo_changes(removed, added)
  local changed = false
  local counts = self._todo_counts
  local function dec(words)
    if not words then return end
    for j = 1, #words do
      local v = words[j]
      local c = counts[v]
      if c then
        counts[v] = c - 1
        if c == 1 then changed = true end
      end
    end
  end
  local function inc(words)
    if not words then return end
    for j = 1, #words do
      local v = words[j]
      if not counts[v] or counts[v] == 0 then changed = true end
      counts[v] = (counts[v] or 0) + 1
    end
  end
  for i = 1, #removed do dec(removed[i].todo_words) end
  for i = 1, #added do inc(added[i].todo_words) end
  if not changed then return end
  local new_set = todo_set_from_counts(counts)
  if sets_equal(new_set, self._todo_set) then return end
  self._todo_set = new_set
  local org = require "doc.org"
  for i = 1, #self.sections do
    local sec = self.sections[i]
    if sec.heading_line then org.reparse_heading(sec, new_set) end
  end
end

function OrgTree:apply_edit(start, new_finish, old_len, read)
  local new_len = new_finish - start
  local delta = new_len - old_len
  local n = #self.sections
  -- Fast path: an edit wholly inside one section's body that cannot create or
  -- remove a heading or a TODO keyword line keeps section boundaries.  This
  -- avoids re-splitting large sections for an ordinary typed letter.
  local fast_sec = self:section_at(start)
  local fast_sec2 = old_len > 0 and self:section_at(start + old_len - 1) or fast_sec
  if fast_sec == fast_sec2 and n > 0 then
    local idx = self._ords[fast_sec]
    local sec_start = self:start_of(fast_sec)
    local rel_start = start - sec_start
    local rel_end = rel_start + old_len
    if (not fast_sec.heading) or rel_start >= fast_sec.heading_bytes then
      local old_sec_text = fast_sec.text
      local ls = rel_start
      while ls > 0 and string.sub(old_sec_text, ls, ls) ~= "\n" do ls = ls - 1 end
      local le = rel_end
      while le < #old_sec_text and string.sub(old_sec_text, le + 1, le + 1) ~= "\n" do le = le + 1 end
      local ins = read(start, new_len)
      local old_block = string.sub(old_sec_text, ls + 1, le)
      local new_block = string.sub(old_sec_text, ls + 1, rel_start) .. ins .. string.sub(old_sec_text, rel_end + 1, le)
      local has_heading = false
      for line in (new_block .. "\n"):gmatch("([^\n]*)\n") do
        if line:match("^%*+[ \t]") then has_heading = true break end
      end
      -- TODO keywords count outside of blocks only, so the lines around a block matter too.
      local todo_hit = false
      for _, block in ipairs({ old_block:lower(), new_block:lower() }) do
        if block:find("#+", 1, true) and (block:find("#+todo", 1, true) or block:find("#+seq_todo", 1, true)
            or block:find("#+typ_todo", 1, true) or block:find("#+begin_", 1, true)
            or block:find("#+end_", 1, true)) then
          todo_hit = true
        end
      end
      local new_text
      if not has_heading and not todo_hit then
        new_text = read(sec_start, #old_sec_text + delta)
        -- The newline before the next heading must survive, or the next
        -- heading stops being a heading line (sections merge).
        if idx < n and string.sub(old_sec_text, -1) == "\n" and string.sub(new_text, -1) ~= "\n" then
          has_heading = true
        end
      end
      if not has_heading and not todo_hit then
        local old_nl = select(2, old_block:gsub("\n", ""))
        local new_nl = select(2, new_block:gsub("\n", ""))
        local old_tail = (#old_sec_text > 0 and string.sub(old_sec_text, -1) ~= "\n") and 1 or 0
        local new_tail = (#new_text > 0 and string.sub(new_text, -1) ~= "\n") and 1 or 0
        local new_lines = fast_sec.lines + new_nl - old_nl + new_tail - old_tail
        local ns = {
          text = new_text, length = #new_text, lines = new_lines,
          heading_line = fast_sec.heading_line, heading_bytes = fast_sec.heading_bytes,
          todo_words = fast_sec.todo_words,
          body_start = fast_sec.body_start, body_line = fast_sec.body_line,
          blocks = nil, ready = false, stale = false, parsing = false,
        }
        if fast_sec.heading then
          local h = fast_sec.heading
          h._section = ns
          ns.heading = h
        end
        cancel_section_job(fast_sec)
        if #new_text - ns.body_start > 65536 and fast_sec.blocks ~= nil then
          ns.blocks = fast_sec.blocks
          ns.stale = true
          ns._needs_parse = true
        end
        self.sections[idx] = ns
        self._ords[ns] = idx
        if idx <= self._prefix_n then self._prefix_n = idx end
        self._total_bytes = self._total_bytes + delta
        local org = require "doc.org"
        org.sections_changed(self, { fast_sec }, { ns })
        return self
      end
    end
  end
  local old_text = new_len
  -- (old_text is the inserted byte length; kept for the general path below)
  local sec1 = self:section_at(start)
  local old_end = start + old_len
  local sec2 = old_len > 0 and self:section_at(old_end - 1) or sec1
  local k1 = self._ords[sec1]
  local k2 = self._ords[sec2]
  if k1 > 1 then k1 = k1 - 1 end
  if k2 < n then k2 = k2 + 1 end
  local old_start = self:start_of(self.sections[k1])
  local old_finish = self:end_of(self.sections[k2])
  local new_end = old_finish + delta
  local seg_text = read(old_start, new_end - old_start)
  local org = require "doc.org"
  local new_secs, new_todo = org.split(seg_text)
  -- Reuse old section tables whose exact text and heading boundary agree.
  local olds, used = {}, {}
  for i = k1, k2 do olds[#olds + 1] = self.sections[i] end
  local added, removed = {}, {}
  for i = 1, #new_secs do
    local ns = new_secs[i]
    local reused
    for j = 1, #olds do
      local os = olds[j]
      if not used[j] and os.length == ns.length and os.text == ns.text and os.lines == ns.lines
          and os.heading_line == ns.heading_line and os.heading_bytes == ns.heading_bytes then
        used[j] = true
        reused = os
        break
      end
    end
    if reused then
      new_secs[i] = reused
    else
      -- If the global TODO set changed, this section's heading is re-read below.
      added[#added + 1] = ns
      -- A large edited section keeps its previous blocks while it reparses.
      if #new_secs == #olds then
        local os = olds[i]
        if os and os.blocks ~= nil and (os.ready or os.parsing or os._needs_parse) and os.length > 65536 then
          cancel_section_job(os)
          ns.blocks = os.blocks
          ns.ready = false
          ns.parsing = false
          ns.stale = true
          ns._needs_parse = true
        end
      end
    end
  end
  for j = 1, #olds do
    if not used[j] then
      cancel_section_job(olds[j])
      removed[#removed + 1] = olds[j]
    end
  end
  local count_old = k2 - k1 + 1
  local count_new = #new_secs
  local newarr = {}
  for i = 1, k1 - 1 do newarr[i] = self.sections[i] end
  for i = 1, count_new do newarr[k1 + i - 1] = new_secs[i] end
  local shift = count_new - count_old
  for i = k2 + 1, n do newarr[i + shift] = self.sections[i] end
  self.sections = newarr
  for i = k1, #newarr do self._ords[newarr[i]] = i end
  -- starts for section k1 remain valid; later prefix entries are dropped
  if k1 <= self._prefix_n then self._prefix_n = k1 end
  self._total_bytes = self._total_bytes + delta
  self:_apply_todo_changes(removed, added)
  for i = 1, #added do org.reparse_heading(added[i], self._todo_set) end
  org.sections_changed(self, removed, added)
  return self
end

-- -------------------------------------------------------------------------
-- Public parse / rebuild / inline

local FORMATS = { org = "doc.org", markdown = "doc.markdown" }

function M.parse(text, format)
  format = format or "org"
  if format == "org" then return build_org(text) end
  local mod = require(FORMATS[format] or format)
  local tree = mod.parse(text, format)
  tree.format = format
  tree.text = text
  tree.total_len = #text
  if tree.sections then return tree end
  return M.finalize(tree)
end

function M.rebuild(tree)
  if tree.sections then
    local parts = {}
    for i = 1, #tree.sections do parts[i] = tree.sections[i].text end
    return table.concat(parts)
  end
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

-- Sliced parsing: coroutine + external timer.  Errors surface.
function M.parse_sliced(text, format, opts)
  opts = opts or {}
  format = format or "org"
  local job = { done = false, format = format }
  if format == "org" or (require(FORMATS[format] or format).section_tree) then
    local tree = format == "org" and build_org(text) or M.parse(text, format)
    local org = require "doc.org"
    local co = coroutine.create(function()
      for i = 1, #tree.sections do
        local sec = tree.sections[i]
        if sec.blocks == nil then
          sec.blocks = tree:parse_section_body(sec, function() coroutine.yield() end)
          sec.ready = true
          sec.parsing = false
          sec.stale = false
        end
      end
      return tree
    end)
    function job:step(budget_ms)
      if self.done then return true end
      local deadline = os.clock() + (budget_ms or 2) / 1000
      while true do
        local ok, res = coroutine.resume(co)
        if not ok then error("doc: parse: " .. tostring(res), 0) end
        if coroutine.status(co) == "dead" then
          self.target = res
          self.done = true
          if opts.on_done then opts.on_done(res) end
          return true
        end
        if os.clock() >= deadline then return false end
      end
    end
    function job:tree() return self.done and self.target or nil end
    function job:run()
      while not self.done do self:step(3) end
      return self.target
    end
    job.sections_tree = tree
    return job
  end
  local mod = require(FORMATS[format] or format)
  local co = coroutine.create(function() return mod.parse(text, format) end)
  function job:step(budget_ms)
    if self.done then return true end
    local deadline = os.clock() + (budget_ms or 2) / 1000
    while true do
      local ok, res = coroutine.resume(co)
      if not ok then error("doc: parse: " .. tostring(res), 0) end
      if coroutine.status(co) == "dead" then
        local tree = res
        tree.format = format
        tree.text = text
        tree.total_len = #text
        M.finalize(tree)
        self.target = tree
        self.done = true
        if opts.on_done then opts.on_done(tree) end
        return true
      end
      if os.clock() >= deadline then return false end
    end
  end
  function job:tree() return self.done and self.target or nil end
  function job:run()
    while not self.done do self:step(3) end
    return self.target
  end
  return job
end

-- Incremental tree for a buffer.
local buffer_states = setmetatable({}, { __mode = "k" })
local hooks_installed = false

local function format_from_buf(buf)
  local mode = buf.major_mode or ""
  if type(mode) == "table" then mode = mode.name or "" end
  mode = mode:lower()
  if mode:find("markdown") then return "markdown" end
  if mode ~= "org-mode" and buf.path and buf.path:lower():match("%.md$") then return "markdown" end
  return "org"
end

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
  hooks.add("major_mode_changed", function(buf)
    local d = buffer_states[buf]
    local format = d and (d.opts.format or format_from_buf(buf))
    if d and format ~= d.format then
      d:dirty_all()
      d.format = format
    end
  end)
  hooks.add("buffer_killed", function(buf)
    buffer_states[buf] = nil
  end)
end

local BufDoc = {}
BufDoc.__index = BufDoc

function BufDoc:refresh()
  local text = self.buf:text()
  local tree = M.parse(text, self.format)
  self._tree = tree
  self.dirty = false
end

function BufDoc:dirty_all()
  local t = rawget(self, "_tree")
  if t and t.sections then
    for i = 1, #t.sections do cancel_section_job(t.sections[i]) end
  end
  self._tree = nil
  self.dirty = true
end

function BufDoc:tree()
  if rawget(self, "_tree") == nil then self:refresh() end
  return rawget(self, "_tree")
end

function BufDoc:close()
  buffer_states[self.buf] = nil
  self.closed = true
end

function BufDoc:_after_change(start, new_finish, old_len)
  local tree = rawget(self, "_tree")
  if not tree then return end
  if tree.sections then
    local buf = self.buf
    tree:apply_edit(start, new_finish, old_len, function(s, n) return buf:read(s, n) end)
  else
    self._tree = nil
    self.dirty = true
  end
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
