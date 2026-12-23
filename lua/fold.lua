-- fold: per-view code folding with a pluggable provider interface.
--
-- API
--   fold.register_provider(name, spec_or_fn)
--     spec = {
--       range_at   = fn(buf, line) -> start_line, end_line | nil,
--       all_ranges = fn(buf) -> { {start_line, end_line}, ... },
--       priority   = n?   (higher tried first; default 0)
--     }
--     (or a function treated as all_ranges with priority 0)
--   fold.providers() -> sorted array of registered provider names
--   fold.ranges(v?) -> array of { start_line, end_line } currently closed in v
--   fold.is_hidden(v, line) -> bool
--   fold.visible_header(v, line) -> line (fold start_line if hidden, else line)
--   fold.next_visible_line(v, line) -> next visible line (line_count if past end)
--   fold.prev_visible_line(v, line) -> previous visible line (-1 if before 0)
--   fold.reveal(v, pos) -> bool (opens folds strictly hiding pos's line)
--   fold.close(v, start_line, end_line) -> bool
--   fold.open(v, line) -> bool
--   fold.open_all(v) -> bool
--   fold.sync(v) -> pushes folds to C3 if generation or buffer changed
--
-- Buffer-local var:
--   fold_provider (nullable string, default nil = try providers by priority:
--                  marker -> delimiter -> indent)
--
-- Commands:
--   fold_toggle    C-c f f, C-c tab
--   fold_close     C-c f c
--   fold_open      C-c f o
--   fold_close_all C-c f S-m
--   fold_open_all  C-c f S-r
local core = require "core"
local edit = require "edit"
local hooks = require "hooks"
local commands = require "commands"
local buffer = require "buffer"
local view = require "view"
local vars = require "vars"
local modes = require "modes"
local echo = require "echo"

local M = {}

vars.define("fold_provider", {
  default = nil,
  type = { nullable = "string" },
  buffer_local = true,
  doc = "Code folding provider name (nil: try registered providers by priority).",
})

---------------------------------------------------------------------------
-- Range helpers
---------------------------------------------------------------------------

local function copy_ranges(list)
  local out = {}
  for i = 1, #list do
    local f = list[i]
    out[i] = { f[1], f[2] }
  end
  return out
end

-- Sorts and coalesces valid ranges inside [0, line_count - 1] so folds are
-- disjoint, sorted, and match C3's FoldSet invariants.
local function normalize_ranges(list, line_count)
  local valid = {}
  for i = 1, #list do
    local r = list[i]
    local s = r.start_line or r[1]
    local e = r.end_line or r[2]
    if s and e and s >= 0 and e > s and e < line_count then
      valid[#valid + 1] = { s, e }
    end
  end
  if #valid == 0 then return valid end
  table.sort(valid, function(a, b)
    if a[1] ~= b[1] then return a[1] < b[1] end
    return a[2] > b[2]
  end)
  local out = { valid[1] }
  for i = 2, #valid do
    local cur = valid[i]
    local prev = out[#out]
    if cur[1] == prev[2] then
      -- Shared boundary line (e.g. `} else {`): trim prev so cur's header stays visible.
      prev[2] = cur[1] - 1
      if prev[2] <= prev[1] then
        out[#out] = cur
      else
        out[#out + 1] = cur
      end
    elseif cur[1] < prev[2] then
      if cur[2] > prev[2] then prev[2] = cur[2] end
    else
      out[#out + 1] = cur
    end
  end
  return out
end

-- Innermost range covering `line` from a list of { start_line, end_line } with start >= min_line.
local function innermost_covering(ranges, line, min_line)
  min_line = min_line or 0
  local best_s, best_e, best_span
  for i = 1, #ranges do
    local r = ranges[i]
    local s = r.start_line or r[1]
    local e = r.end_line or r[2]
    if s and e and s >= min_line and s <= line and line <= e and e > s then
      local span = e - s
      if not best_span or span < best_span or (span == best_span and s > best_s) then
        best_s, best_e, best_span = s, e, span
      end
    end
  end
  return best_s, best_e
end

local function narrow_line_bounds(buf)
  local narrow = package.loaded.narrow
  if narrow and narrow.active and narrow.active(buf) then
    local first, last = narrow.line_bounds(buf)
    return true, first, last
  end
  return false, 0, math.max(0, buf:line_count() - 1)
end

---------------------------------------------------------------------------
-- Provider registry
---------------------------------------------------------------------------

local providers_by_name = {}
local sorted_providers = {} -- { name, spec, priority }, descending priority then ascending name

local function rebuild_provider_order()
  local list = {}
  for name, entry in pairs(providers_by_name) do
    list[#list + 1] = entry
  end
  table.sort(list, function(a, b)
    if a.priority ~= b.priority then return a.priority > b.priority end
    return a.name < b.name
  end)
  sorted_providers = list
end

function M.register_provider(name, spec_or_fn)
  if type(name) ~= "string" or name == "" then
    error("fold.register_provider: name must be a non-empty string", 2)
  end
  local spec
  if type(spec_or_fn) == "function" then
    spec = { all_ranges = spec_or_fn, priority = 0 }
  elseif type(spec_or_fn) == "table" then
    spec = spec_or_fn
  else
    error("fold.register_provider: expected table or function", 2)
  end
  providers_by_name[name] = {
    name = name,
    spec = spec,
    priority = spec.priority or 0,
  }
  rebuild_provider_order()
end

function M.providers()
  local names = {}
  for name in pairs(providers_by_name) do names[#names + 1] = name end
  table.sort(names)
  return names
end

local function provider_range_at(entry, buf, line, min_line, max_line)
  local spec = entry.spec
  local n = buf:line_count()
  local lo_line = min_line or 0
  local hi_line = max_line or (n - 1)
  local s, e
  if spec.range_at then
    s, e = spec.range_at(buf, line)
  elseif spec.all_ranges then
    local list = spec.all_ranges(buf)
    if list and #list > 0 then
      s, e = innermost_covering(list, line, lo_line)
    end
  end
  if s and e then
    if e > hi_line then e = hi_line end
    if s >= lo_line and s >= 0 and e > s and e < n then
      return s, e
    end
  end
  return nil
end

local function provider_all_ranges(entry, buf)
  local spec = entry.spec
  if not spec.all_ranges then return {} end
  local list = spec.all_ranges(buf)
  if not list or #list == 0 then return {} end
  return normalize_ranges(list, buf:line_count())
end

local function active_range_at(buf, line)
  local _, min_line, max_line = narrow_line_bounds(buf)
  local chosen = vars.get("fold_provider", buf)
  if chosen ~= nil then
    local entry = providers_by_name[chosen]
    if not entry then return nil end
    return provider_range_at(entry, buf, line, min_line, max_line)
  end
  for i = 1, #sorted_providers do
    local s, e = provider_range_at(sorted_providers[i], buf, line, min_line, max_line)
    if s then return s, e end
  end
  return nil
end

local function merge_non_overlapping(accepted, candidates)
  if #accepted == 0 then return candidates end
  if #candidates == 0 then return accepted end
  local out = {}
  local ai, ci = 1, 1
  local an, cn = #accepted, #candidates
  while ai <= an and ci <= cn do
    local a, c = accepted[ai], candidates[ci]
    if a[2] < c[1] then
      out[#out + 1] = a
      ai = ai + 1
    elseif c[2] < a[1] then
      out[#out + 1] = c
      ci = ci + 1
    else
      -- Overlaps a higher-priority fold: keep `a`, skip `c`.
      ci = ci + 1
    end
  end
  while ai <= an do
    out[#out + 1] = accepted[ai]
    ai = ai + 1
  end
  while ci <= cn do
    out[#out + 1] = candidates[ci]
    ci = ci + 1
  end
  return out
end

local function active_all_ranges(buf)
  local chosen = vars.get("fold_provider", buf)
  if chosen ~= nil then
    local entry = providers_by_name[chosen]
    if not entry then return {} end
    return provider_all_ranges(entry, buf)
  end
  local accepted = {}
  for i = 1, #sorted_providers do
    local list = provider_all_ranges(sorted_providers[i], buf)
    if #list > 0 then
      accepted = merge_non_overlapping(accepted, list)
    end
  end
  return accepted
end

---------------------------------------------------------------------------
-- Built-in providers: marker (30), delimiter (20), indent (10)
---------------------------------------------------------------------------

-- 1. Marker provider: {{{ and }}} (nested-aware; works in comments of any language).
local function marker_all_ranges(buf)
  local n = buf:line_count()
  local stack = {}
  local ranges = {}
  for line = 0, n - 1 do
    local text = buf:line_text(line)
    local i = 1
    local len = #text
    while i <= len do
      local os = text:find("{{{", i, true)
      local cs = text:find("}}}", i, true)
      if os and (not cs or os < cs) then
        stack[#stack + 1] = line
        i = os + 3
      elseif cs then
        local start_line = table.remove(stack)
        if start_line and line > start_line then
          ranges[#ranges + 1] = { start_line, line }
        end
        i = cs + 3
      else
        break
      end
    end
  end
  return ranges
end

M.register_provider("marker", {
  priority = 30,
  all_ranges = marker_all_ranges,
})

-- 2. Delimiter provider: multi-line { ... } blocks.
-- Skips comments according to the buffer's major mode (comment_start / comment_end),
-- plus /* ... */ when comment_start == "//" and --[=[ ... ]=] when comment_start == "--",
-- and quoted strings ("...", '...' with backslash escapes). Keeps `} else {` lines visible.
local function mode_comment_syntax(buf)
  local spec = buf and buf.major_mode and modes.get_major(buf.major_mode)
  local cs = spec and spec.comment_start or nil
  local ce = spec and spec.comment_end or nil
  if not cs or cs == "" then return nil, nil, nil, false end
  if ce and ce ~= "" then
    return nil, cs, ce, false
  end
  if cs == "//" then
    return cs, "/*", "*/", false
  end
  if cs == "--" then
    return cs, nil, nil, true
  end
  return cs, nil, nil, false
end

local function delimiter_all_ranges(buf)
  local n = buf:line_count()
  local line_comment, block_open, block_close, lua_long = mode_comment_syntax(buf)
  local stack = {}
  local ranges = {}
  local block_end = nil -- closing literal string for active multi-line block comment
  local last_closed_line = -1
  for line = 0, n - 1 do
    local text = buf:line_text(line)
    local len = #text
    local i = 1
    while i <= len do
      if block_end then
        local _, e = text:find(block_end, i, true)
        if not e then break end
        block_end = nil
        i = e + 1
      else
        local p_tok = text:find("[{}\"\']", i)
        local p_line = line_comment and text:find(line_comment, i, true) or nil
        local p_block = block_open and text:find(block_open, i, true) or nil

        -- Pick earliest match; on tie prefer block_open over line_comment over token.
        local kind, p = nil, nil
        if p_tok then kind, p = "tok", p_tok end
        if p_line and (not p or p_line <= p) then kind, p = "line", p_line end
        if p_block and (not p or p_block <= p) then kind, p = "block", p_block end
        if not p then break end

        if kind == "block" then
          local _, e = text:find(block_close, p + #block_open, true)
          if not e then
            block_end = block_close
            break
          end
          i = e + 1
        elseif kind == "line" then
          if lua_long then
            local eq = text:match("^%[(=*)%[", p + #line_comment)
            if eq then
              local close_pat = "]" .. eq .. "]"
              local _, e = text:find(close_pat, p + #line_comment + 2 + #eq, true)
              if not e then
                block_end = close_pat
                break
              end
              i = e + 1
            else
              break
            end
          else
            break
          end
        else
          local b = text:byte(p)
          if b == 123 then -- '{'
            if last_closed_line == line then
              -- Closing '}' and opening '{' on the same line (e.g. `} else {`):
              -- trim ranges that ended on this line so the line stays visible.
              for r = #ranges, 1, -1 do
                local f = ranges[r]
                if f[2] ~= line then break end
                if line - 1 > f[1] then
                  f[2] = line - 1
                else
                  table.remove(ranges, r)
                end
              end
              last_closed_line = -1
            end
            stack[#stack + 1] = line
            i = p + 1
          elseif b == 125 then -- '}'
            local start_line = table.remove(stack)
            if start_line and line > start_line then
              ranges[#ranges + 1] = { start_line, line }
              last_closed_line = line
            end
            i = p + 1
          else -- '"' or "'"
            local q = b
            local j = p + 1
            while j <= len do
              local cb = text:byte(j)
              if cb == 92 then -- '\'
                j = j + 2
              elseif cb == q then
                j = j + 1
                break
              else
                j = j + 1
              end
            end
            i = j
          end
        end
      end
    end
  end
  return ranges
end

M.register_provider("delimiter", {
  priority = 20,
  all_ranges = delimiter_all_ranges,
})

-- 3. Indent provider: non-blank line whose next non-blank line is strictly more indented.
local function line_indent(text, tab_w)
  local col = 0
  local len = #text
  for i = 1, len do
    local b = text:byte(i)
    if b == 32 then -- ' '
      col = col + 1
    elseif b == 9 then -- '\t'
      col = col + tab_w - (col % tab_w)
    else
      return col
    end
  end
  return nil -- blank line
end

local function indent_tab_width(buf)
  local tw = buf and vars.info("tab_width") and vars.get("tab_width", buf)
  if tw then return tw end
  return (vars.info("ui.tab_width") and vars.get("ui.tab_width")) or 2
end

local function indent_all_ranges(buf)
  local n = buf:line_count()
  local tab_w = indent_tab_width(buf)
  local stack = {} -- { line, indent }
  local last_nb = -1
  local ranges = {}
  for line = 0, n - 1 do
    local ind = line_indent(buf:line_text(line), tab_w)
    if ind ~= nil then
      while #stack > 0 and ind <= stack[#stack][2] do
        local top = table.remove(stack)
        if last_nb > top[1] then
          ranges[#ranges + 1] = { top[1], last_nb }
        end
      end
      stack[#stack + 1] = { line, ind }
      last_nb = line
    end
  end
  while #stack > 0 do
    local top = table.remove(stack)
    if last_nb > top[1] then
      ranges[#ranges + 1] = { top[1], last_nb }
    end
  end
  return ranges
end

local function indent_fold_from(buf, hdr, hdr_ind, tab_w)
  local n = buf:line_count()
  local last_nb = hdr
  for k = hdr + 1, n - 1 do
    local ind = line_indent(buf:line_text(k), tab_w)
    if ind ~= nil then
      if ind <= hdr_ind then break end
      last_nb = k
    end
  end
  if last_nb > hdr then return hdr, last_nb end
  return nil
end

local function indent_range_at(buf, line)
  local n = buf:line_count()
  if line < 0 or line >= n then return nil end
  local tab_w = indent_tab_width(buf)
  local ind = line_indent(buf:line_text(line), tab_w)
  if ind == nil then return nil end
  local s, e = indent_fold_from(buf, line, ind, tab_w)
  if s then return s, e end
  for p = line - 1, 0, -1 do
    local p_ind = line_indent(buf:line_text(p), tab_w)
    if p_ind ~= nil and p_ind < ind then
      return indent_fold_from(buf, p, p_ind, tab_w)
    end
  end
  return nil
end

M.register_provider("indent", {
  priority = 10,
  range_at = indent_range_at,
  all_ranges = indent_all_ranges,
})

---------------------------------------------------------------------------
-- Per-(view, buf) fold state and C3 sync
---------------------------------------------------------------------------

local states_by_buf = setmetatable({}, { __mode = "k" }) -- buf -> { [v] = { folds, gen } }
local last_pushed = setmetatable({}, { __mode = "k" })   -- v -> { buf_id, gen, has_folds }
local pending_edits = setmetatable({}, { __mode = "k" }) -- buf -> stack of edit snapshots
local suppress_reveal = false

local next_gen = 0
local function bump_gen()
  next_gen = next_gen + 1
  return next_gen
end

local function get_state(v, buf)
  buf = buf or (v and v.buf)
  if not v or not buf then return nil end
  local vm = states_by_buf[buf]
  return vm and vm[v] or nil
end

local function ensure_state(v, buf)
  buf = buf or v.buf
  local vm = states_by_buf[buf]
  if not vm then
    vm = setmetatable({}, { __mode = "k" })
    states_by_buf[buf] = vm
  end
  local st = vm[v]
  if not st then
    st = { folds = {}, gen = bump_gen() }
    vm[v] = st
  end
  return st
end

local function is_chrome_buf(buf)
  return not buf or (type(buf.name) == "string" and buf.name:sub(1, 1) == " ")
end

function M.sync(v)
  if not v or not v.buf then return end
  local buf = v.buf
  if is_chrome_buf(buf) then
    local prev = last_pushed[v]
    if prev and prev.has_folds then
      core.ui.set_folds(v.id, nil)
      v:invalidate()
      prev.buf_id, prev.gen, prev.has_folds = buf.id, 0, false
    end
    return
  end
  local st = get_state(v, buf)
  local folds = st and st.folds or nil
  local gen = st and st.gen or 0
  local has_folds = folds ~= nil and #folds > 0
  local prev = last_pushed[v]

  if not has_folds then
    if prev and prev.has_folds then
      core.ui.set_folds(v.id, nil)
      v:invalidate()
      prev.buf_id, prev.gen, prev.has_folds = buf.id, gen, false
    elseif prev then
      prev.buf_id, prev.gen = buf.id, gen
    end
    return
  end

  if prev and prev.buf_id == buf.id and prev.gen == gen then
    return
  end

  -- Prune any fold invalidated outside edit hooks (e.g. buffer:load).
  local line_count = buf:line_count()
  local trimmed = false
  for i = #folds, 1, -1 do
    local f = folds[i]
    if f[1] < 0 or f[2] <= f[1] or f[2] >= line_count then
      table.remove(folds, i)
      trimmed = true
    end
  end
  if trimmed then
    st.gen = bump_gen()
    gen = st.gen
    has_folds = #folds > 0
  end

  if has_folds then
    core.ui.set_folds(v.id, folds)
  else
    core.ui.set_folds(v.id, nil)
  end
  v:invalidate()
  if not prev then
    last_pushed[v] = { buf_id = buf.id, gen = gen, has_folds = has_folds }
  else
    prev.buf_id, prev.gen, prev.has_folds = buf.id, gen, has_folds
  end
end

---------------------------------------------------------------------------
-- Queries & mutation helpers
---------------------------------------------------------------------------

-- Binary search: index of the last fold with start_line <= line, or nil.
local function find_le(folds, line)
  local lo, hi = 1, #folds
  local found
  while lo <= hi do
    local mid = math.floor((lo + hi) / 2)
    if folds[mid][1] <= line then
      found = mid
      lo = mid + 1
    else
      hi = mid - 1
    end
  end
  return found
end

function M.ranges(v)
  v = v or view.current()
  local st = get_state(v)
  if not st then return {} end
  return copy_ranges(st.folds)
end

function M.is_hidden(v, line)
  local st = get_state(v)
  if not st or #st.folds == 0 then return false end
  local idx = find_le(st.folds, line)
  if not idx then return false end
  local f = st.folds[idx]
  return line > f[1] and line <= f[2]
end

function M.visible_header(v, line)
  local st = get_state(v)
  if not st or #st.folds == 0 then return line end
  local idx = find_le(st.folds, line)
  if not idx then return line end
  local f = st.folds[idx]
  if line > f[1] and line <= f[2] then return f[1] end
  return line
end

function M.next_visible_line(v, line)
  local st = get_state(v)
  if not st or #st.folds == 0 then return line + 1 end
  local idx = find_le(st.folds, line)
  if idx then
    local f = st.folds[idx]
    if line >= f[1] and line <= f[2] then return f[2] + 1 end
  end
  return line + 1
end

function M.prev_visible_line(v, line)
  if line <= 0 then return -1 end
  return M.visible_header(v, line - 1)
end

local function fold_containing(folds, line)
  local idx = find_le(folds, line)
  if not idx then return nil end
  local f = folds[idx]
  if line >= f[1] and line <= f[2] then return idx, f end
  return nil
end

function M.reveal(v, pos)
  if not v or not v.buf then return false end
  local st = get_state(v, v.buf)
  if not st or #st.folds == 0 then return false end
  local line = v.buf:byte_to_line(pos)
  local opened = false
  local folds = st.folds
  for i = #folds, 1, -1 do
    local f = folds[i]
    if f[1] < line and line <= f[2] then
      table.remove(folds, i)
      opened = true
    end
  end
  if opened then
    st.gen = bump_gen()
    M.sync(v) -- push immediately so callers like isearch ensure_visible see unfolded rows
  end
  return opened
end

function M.close(v, start_line, end_line)
  if not v or not v.buf or is_chrome_buf(v.buf) then return false end
  local n = v.buf:line_count()
  if not start_line or not end_line or start_line < 0 or end_line <= start_line or end_line >= n then
    return false
  end
  local st = ensure_state(v, v.buf)
  st.folds[#st.folds + 1] = { start_line, end_line }
  st.folds = normalize_ranges(st.folds, n)
  st.gen = bump_gen()
  return true
end

function M.open(v, line)
  if not v or not v.buf then return false end
  local st = get_state(v, v.buf)
  if not st or #st.folds == 0 then return false end
  local idx = fold_containing(st.folds, line)
  if not idx then return false end
  table.remove(st.folds, idx)
  st.gen = bump_gen()
  return true
end

function M.open_all(v)
  if not v or not v.buf then return false end
  local st = get_state(v, v.buf)
  if not st or #st.folds == 0 then return false end
  st.folds = {}
  st.gen = bump_gen()
  return true
end

local function snap_point_out_of_fold(v)
  local st = get_state(v, v.buf)
  if not st or #st.folds == 0 then return end
  local line = v.buf:byte_to_line(v:point())
  local hdr = M.visible_header(v, line)
  if hdr ~= line then
    suppress_reveal = true
    local ok, err = pcall(v.set_point, v, v.buf:line_to_byte(hdr))
    suppress_reveal = false
    if not ok then error(err, 0) end
  end
end

---------------------------------------------------------------------------
-- Hooks
---------------------------------------------------------------------------

hooks.add("view_before_sync", function(v)
  M.sync(v)
end)

hooks.add("view_buffer_changed", function(v, _new_buf, _old_buf)
  M.sync(v)
end)

hooks.add("view_set_point", function(v, pos)
  if suppress_reveal then return end
  M.reveal(v, pos)
end)

hooks.add("view_destroyed", function(v)
  last_pushed[v] = nil
  for _, vm in pairs(states_by_buf) do
    vm[v] = nil
  end
end)

hooks.add("buffer_killed", function(buf)
  states_by_buf[buf] = nil
  pending_edits[buf] = nil
end)

local function clear_buf_folds(buf)
  pending_edits[buf] = nil
  local vm = states_by_buf[buf]
  if vm then
    for v, st in pairs(vm) do
      if #st.folds > 0 then
        st.folds = {}
        st.gen = bump_gen()
      end
      local prev = last_pushed[v]
      if prev and prev.buf_id == buf.id then
        core.ui.set_folds(v.id, nil)
        prev.gen, prev.has_folds = st.gen, false
        v:invalidate()
      end
    end
  end
  local win_mod = package.loaded.window
  local list_fn = win_mod and (win_mod.all or win_mod.list)
  if win_mod and win_mod.current and win_mod.current() and list_fn then
    for _, w in ipairs(list_fn()) do
      local v = w.view
      if v and v.buf == buf then
        core.ui.set_folds(v.id, nil)
        v:invalidate()
      end
    end
  end
end

-- Drop all folds before edit.reset_markers (called by buffer:load on reload/revert).
local orig_reset_markers = edit.reset_markers
edit.reset_markers = function(buf)
  clear_buf_folds(buf)
  return orig_reset_markers(buf)
end

hooks.add("before_change", function(buf, s, e)
  local vm = states_by_buf[buf]
  if not vm or not next(vm) then return end
  local sl = buf:byte_to_line(s)
  local el = buf:byte_to_line(e)
  local stack = pending_edits[buf]
  if not stack then
    stack = {}
    pending_edits[buf] = stack
  end
  stack[#stack + 1] = {
    start_line = sl,
    end_line = el,
    old_lines = buf:line_count(),
    at_bol = (s == buf:line_to_byte(sl)),
    end_at_bol = (e == buf:line_to_byte(el)),
  }
end)

hooks.add("after_change", function(buf, s, new_e, old_len)
  local stack = pending_edits[buf]
  if not stack or #stack == 0 then return end
  local p = table.remove(stack)
  if #stack == 0 then pending_edits[buf] = nil end
  local vm = states_by_buf[buf]
  if not vm then return end

  local new_lines = buf:line_count()
  local dl = new_lines - p.old_lines
  local edit_start = p.start_line
  local edit_end = p.end_line

  -- Full-line insertion right at start of a fold header shifts the fold down.
  local insert_before_bol = (old_len == 0 and dl > 0 and p.at_bol
    and new_e > s and buf:read(new_e - 1, 1) == "\n")
  -- Full-line deletion ending right at start of a fold header only deletes earlier lines.
  local effective_end = edit_end
  if old_len > 0 and p.at_bol and p.end_at_bol and edit_end > edit_start then
    effective_end = edit_end - 1
  end

  for _, st in pairs(vm) do
    local folds = st.folds
    if #folds > 0 then
      local changed = false
      for i = #folds, 1, -1 do
        local f = folds[i]
        if effective_end < f[1] or (insert_before_bol and edit_start == f[1]) then
          if dl ~= 0 then
            f[1] = f[1] + dl
            f[2] = f[2] + dl
            changed = true
          end
          if f[1] < 0 or f[2] <= f[1] or f[2] >= new_lines then
            table.remove(folds, i)
            changed = true
          end
        elseif edit_start > f[2] then
          -- Strictly after fold: untouched.
        else
          -- Inside or on boundary of fold: open/drop it.
          table.remove(folds, i)
          changed = true
        end
      end
      if changed then
        st.gen = bump_gen()
      end
    end
  end
end)

---------------------------------------------------------------------------
-- Commands
---------------------------------------------------------------------------

commands.define("fold_toggle", function()
  local v = view.current()
  local buf = v.buf
  local line = buf:byte_to_line(v:point())
  if M.open(v, line) then
    echo.show("Opened fold")
    return
  end
  local s, e = active_range_at(buf, line)
  if s and M.close(v, s, e) then
    snap_point_out_of_fold(v)
    echo.show("Closed fold")
  else
    echo.show("Nothing to fold")
  end
end, "Toggle code fold at point")

commands.define("fold_close", function()
  local v = view.current()
  local buf = v.buf
  local line = buf:byte_to_line(v:point())
  local s, e = active_range_at(buf, line)
  if s and M.close(v, s, e) then
    snap_point_out_of_fold(v)
    echo.show("Closed fold")
  else
    echo.show("Nothing to fold")
  end
end, "Close code fold at point")

commands.define("fold_open", function()
  local v = view.current()
  local line = v.buf:byte_to_line(v:point())
  if M.open(v, line) then
    echo.show("Opened fold")
  else
    echo.show("No fold at point")
  end
end, "Open code fold at point")

commands.define("fold_close_all", function()
  local v = view.current()
  local buf = v.buf
  if is_chrome_buf(buf) then return end
  local ranges = active_all_ranges(buf)
  local is_narrow, min_line, max_line = narrow_line_bounds(buf)
  if is_narrow and #ranges > 0 then
    local kept = {}
    for i = 1, #ranges do
      local f = ranges[i]
      if f[1] >= min_line and f[1] < max_line then
        local e = math.min(f[2], max_line)
        if e > f[1] then kept[#kept + 1] = { f[1], e } end
      end
    end
    ranges = kept
  end
  if #ranges == 0 then
    echo.show("Nothing to fold")
    return
  end
  local st = ensure_state(v, buf)
  st.folds = ranges
  st.gen = bump_gen()
  snap_point_out_of_fold(v)
  echo.show("Closed " .. #ranges .. " fold" .. (#ranges == 1 and "" or "s"))
end, "Close all top-level folds in the current view")

commands.define("fold_open_all", function()
  local v = view.current()
  M.open_all(v)
  echo.show("Opened all folds")
end, "Open all folds in the current view")

return M
