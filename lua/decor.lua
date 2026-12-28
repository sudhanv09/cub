-- decor: named decoration namespaces (face spans over byte ranges) pushed to C3 per view.
--
-- A target is a buffer (the namespace follows edits of that buffer and shows in every view
-- of it) or a view (a table with .buf and .id; shown only in that view, not moved by edits:
-- its owner refreshes it).
--
-- API
--   decor.set(target, ns, spans, opts?)    replaces namespace ns (a string)
--     spans: array of { start, finish, face = name | id, priority = n? } (byte offsets,
--            0 <= start <= finish <= buf:len(); empty spans are dropped). Face names are
--            resolved when set (unknown name = error); priority overrides the namespace's.
--     opts:  { priority = n (namespace default; 0 for a new namespace, kept when omitted),
--              on_invalidate = fn(buf, start, finish) (buffer targets; kept when omitted) }
--   decor.replace_range(target, ns, start, finish, spans)
--                                          drops the spans of ns overlapping [start, finish)
--                                          and adds spans (jit-lock style refontify)
--   decor.clear(target, ns)                removes the namespace
--   decor.namespaces(target) -> names      in creation order
--   decor.spans(target, ns) -> array       copies { start, finish, face, priority } sorted
--                                          by start (priority nil = namespace default)
--   decor.forget(target)                   drops every namespace and the push memo of a buffer or
--                                          view; runs on the buffer_killed hook, view:destroy
--                                          calls it. Needed because weak keys are not ephemerons:
--                                          an on_invalidate closure capturing its buffer would
--                                          otherwise keep the buffer alive
--   decor.slice_and_push(view)             pushes the spans overlapping the view's visible
--                                          range (core.ui.visible_range) to C3
--
-- Edits of a buffer (before_change/after_change hooks): spans entirely after the edit move
-- with the text, spans touching it (finish >= start and start <= start + old_len) are
-- dropped, then every namespace's on_invalidate(buf, start, new_finish) runs so its owner
-- can refontify the range.
--
-- Push order and priorities: buffer namespaces (creation order), then the view's; within a
-- namespace in spans order. C3 composes by ascending (priority, push order): of equal
-- priorities the later span wins. At most core.ui.MAX_SPAN_OVERLAP spans may cover one byte;
-- beyond that the lowest (priority, order) spans are left out of the push.
--
-- slice_and_push is memoized per view on (buffer id, first_line, last_line, first_byte,
-- last_byte, buffer decor generation, view decor generation): any set/clear/replace_range/
-- edit bumps the generation of its target.
local core = require "core"
local ffi = core.ffi
local hooks = require "hooks"
local faces = require "faces"

-- Layout spans move geometry: a face with a scale, a family, or bold/italic
-- in a proportional view. Bold and italic change advances only when the
-- view's family is proportional (in a monospace view they stay on cells),
-- so in a monospace view they are not layout-affecting.
-- Memoized per face generation: faces.get_by_id allocates a fresh table
-- per call, so a 10k-span push would allocate 10k tables.
local layout_face_cache = {}
local layout_face_gen = -1
local function is_layout_face(id, proportional)
  local fgen = faces.gen()
  if fgen ~= layout_face_gen then
    layout_face_cache = {}
    layout_face_gen = fgen
  end
  local cached = layout_face_cache[id]
  if cached ~= nil then
    return proportional and cached.prop or cached.mono
  end
  local rec = faces.get_by_id(id)
  local mono, prop = false, false
  if rec then
    local spec = rec.spec
    mono = spec.scale ~= nil or spec.family ~= nil
    prop = mono or spec.bold == true or spec.italic == true
  end
  layout_face_cache[id] = { mono = mono, prop = prop }
  return proportional and prop or mono
end

local M = {}

-- target -> { gen, names = { ns... }, by_name = { ns -> namespace } }
-- namespace: { priority, on_invalidate, seq, lines = { [line] = { span... } }, multi = { span... } }
-- span: { start, finish, face, priority, seq } (seq: position in set order, keeps buckets ordered)
local states = setmetatable({}, { __mode = "k" })
-- view -> { buf_id, first_line, last_line, first_byte, last_byte, bgen, vgen, n } of the last push
local pushed = setmetatable({}, { __mode = "k" })

-- Generations come from one counter so a forgotten-then-recreated target never repeats a
-- generation a view memo saw.
local last_gen = 0
local function bump()
  last_gen = last_gen + 1
  return last_gen
end

local function buf_of(target) return target.buf or target end

local function state_of(target)
  local st = states[target]
  if st == nil then
    st = { gen = bump(), names = {}, by_name = {} }
    states[target] = st
  end
  return st
end

local function namespace(target, ns)
  local st = state_of(target)
  local n = st.by_name[ns]
  if n == nil then
    n = { priority = 0, seq = 0, lines = {}, multi = {} }
    st.by_name[ns] = n
    st.names[#st.names + 1] = ns
  end
  return st, n
end

local function check_int(v, what)
  if type(v) ~= "number" or v % 1 ~= 0 then error("decor: " .. what .. " must be an integer", 4) end
end

local function face_id(face)
  if type(face) == "string" then
    local id = faces.id(face)
    if id == nil then error("decor: unknown face " .. face, 4) end
    return id
  end
  check_int(face, "face")
  if face < 1 or face >= core.ui.MAX_FACES then error("decor: face id out of range: " .. face, 4) end
  return face
end

-- Inserts s into a seq-ordered bucket.
local function bucket_insert(b, s)
  local i = #b
  while i > 0 and b[i].seq > s.seq do
    b[i + 1] = b[i]
    i = i - 1
  end
  b[i + 1] = s
end

-- Raises on the first invalid span (before anything is changed).
local function validate(buf, spans)
  if type(spans) ~= "table" then error("decor: spans must be an array", 3) end
  local len = buf:len()
  for i = 1, #spans do
    local src = spans[i]
    local start, finish = src.start, src.finish
    check_int(start, "span start")
    check_int(finish, "span finish")
    if start < 0 or finish < start or finish > len then
      error(string.format("decor: span %d..%d out of range (buffer length %d)", start, finish, len), 3)
    end
    face_id(src.face)
    if src.priority ~= nil then check_int(src.priority, "span priority") end
  end
end

-- Adds validated spans: single-line ones to their start line's bucket, others to multi.
local function add_spans(n, buf, spans)
  for i = 1, #spans do
    local src = spans[i]
    local start, finish = src.start, src.finish
    if finish > start then
      n.seq = n.seq + 1
      local s = { start = start, finish = finish, face = face_id(src.face), priority = src.priority, seq = n.seq }
      local line = buf:byte_to_line(start)
      if buf:byte_to_line(finish - 1) == line then
        local b = n.lines[line]
        if b == nil then n.lines[line] = { s } else b[#b + 1] = s end
      else
        n.multi[#n.multi + 1] = s
      end
    end
  end
end

-- Keeps the spans of list for which keep(s) is true, in order. Returns the new length.
local function filter(list, keep, a, b)
  local j = 0
  for i = 1, #list do
    local s = list[i]
    if keep(s, a, b) then
      j = j + 1
      list[j] = s
    end
  end
  for i = #list, j + 1, -1 do list[i] = nil end
  return j
end

local function outside(s, start, finish) return s.finish <= start or s.start >= finish end

function M.set(target, ns, spans, opts)
  if type(ns) ~= "string" then error("decor: namespace must be a string", 2) end
  if opts and opts.priority ~= nil then check_int(opts.priority, "priority") end
  local buf = buf_of(target)
  validate(buf, spans)
  local st, n = namespace(target, ns)
  n.seq, n.lines, n.multi = 0, {}, {}
  add_spans(n, buf, spans)
  if opts then
    if opts.priority ~= nil then n.priority = opts.priority end
    if opts.on_invalidate ~= nil then n.on_invalidate = opts.on_invalidate end
  end
  st.gen = bump()
end

function M.replace_range(target, ns, start, finish, spans)
  if type(ns) ~= "string" then error("decor: namespace must be a string", 2) end
  check_int(start, "start")
  check_int(finish, "finish")
  local buf = buf_of(target)
  local len = buf:len()
  if start < 0 or finish < start or finish > len then
    error(string.format("decor.replace_range: %d..%d out of range (buffer length %d)", start, finish, len), 2)
  end
  validate(buf, spans)
  local st, n = namespace(target, ns)
  if finish > start then
    -- A single-line span overlapping [start, finish) starts on a line in this range.
    local lines = n.lines
    for line = buf:byte_to_line(start), buf:byte_to_line(finish - 1) do
      local b = lines[line]
      if b and filter(b, outside, start, finish) == 0 then lines[line] = nil end
    end
    filter(n.multi, outside, start, finish)
  end
  add_spans(n, buf, spans)
  st.gen = bump()
end

function M.clear(target, ns)
  local st = states[target]
  if st == nil or st.by_name[ns] == nil then return end
  st.by_name[ns] = nil
  for i = 1, #st.names do
    if st.names[i] == ns then table.remove(st.names, i); break end
  end
  st.gen = bump()
end

-- The generations of a view's buffer and view spans; they change with every span change.
function M.generation(view)
  local bst, vst = states[view.buf], states[view]
  return bst and bst.gen or 0, vst and vst.gen or 0
end

function M.forget(target)
  states[target] = nil
  -- Invalidate rather than drop the memo: it holds no references, and its n makes the next
  -- slice push the now-empty set over spans C3 still shows.
  local last_push = pushed[target]
  if last_push then last_push.buf_id = nil end
end

hooks.add("buffer_killed", M.forget)

function M.namespaces(target)
  local st = states[target]
  local out = {}
  if st then for i = 1, #st.names do out[i] = st.names[i] end end
  return out
end

function M.spans(target, ns)
  local st = states[target]
  local n = st and st.by_name[ns]
  local out = {}
  if n == nil then return out end
  local all = {}
  for _, b in pairs(n.lines) do
    for i = 1, #b do all[#all + 1] = b[i] end
  end
  for i = 1, #n.multi do all[#all + 1] = n.multi[i] end
  table.sort(all, function(a, b)
    if a.start ~= b.start then return a.start < b.start end
    return a.seq < b.seq
  end)
  for i = 1, #all do
    local s = all[i]
    out[i] = { start = s.start, finish = s.finish, face = s.face, priority = s.priority }
  end
  return out
end

---------------------------------------------------------------------------
-- Edits
---------------------------------------------------------------------------

-- Reused by after_change: spans leaving a bucket for another line.
local moved_spans, moved_lines = {}, {}

-- Shifts or drops the spans of one buffer namespace for an edit of [start, start + old_len)
-- that now spans [start, start + old_len + delta). start_line: line of start; dl: line delta.
local function shift_namespace(n, start, old_len, delta, start_line, dl)
  local edit_end = start + old_len
  local nmoved = 0
  -- Buckets before start_line - 1 end before start (finish == start can only happen for a
  -- span ending at the start of start_line, i.e. on start_line - 1).
  for line, b in pairs(n.lines) do
    if line >= start_line - 1 then
      local j = 0
      for i = 1, #b do
        local s = b[i]
        if s.finish < start then
          j = j + 1
          b[j] = s
        elseif s.start > edit_end then
          s.start, s.finish = s.start + delta, s.finish + delta
          if dl == 0 then
            j = j + 1
            b[j] = s
          else
            nmoved = nmoved + 1
            moved_spans[nmoved], moved_lines[nmoved] = s, line + dl
          end
        end
      end
      for i = #b, j + 1, -1 do b[i] = nil end
      if j == 0 then n.lines[line] = nil end
    end
  end
  for i = 1, nmoved do
    local line, s = moved_lines[i], moved_spans[i]
    local b = n.lines[line]
    if b == nil then n.lines[line] = { s } else bucket_insert(b, s) end
    moved_spans[i] = nil
  end
  local multi = n.multi
  local j = 0
  for i = 1, #multi do
    local s = multi[i]
    if s.finish < start then
      j = j + 1
      multi[j] = s
    elseif s.start > edit_end then
      s.start, s.finish = s.start + delta, s.finish + delta
      j = j + 1
      multi[j] = s
    end
  end
  for i = #multi, j + 1, -1 do multi[i] = nil end
end

hooks.add("before_change", function(buf, start)
  local st = states[buf]
  if st == nil or #st.names == 0 then return end
  local stack = st.pre_edits
  if not stack then
    stack = {}
    st.pre_edits = stack
  end
  stack[#stack + 1] = {
    line_count = buf:line_count(),
    start_line = buf:byte_to_line(start),
  }
end)

hooks.add("after_change", function(buf, start, new_finish, old_len)
  local st = states[buf]
  if st == nil or not st.pre_edits or #st.pre_edits == 0 then return end
  local pre = table.remove(st.pre_edits)
  local delta = new_finish - start - old_len
  local dl = buf:line_count() - pre.line_count
  local names, by_name = st.names, st.by_name
  local snapshot = {}
  for i = 1, #names do
    local name = names[i]
    snapshot[i] = name
    shift_namespace(by_name[name], start, old_len, delta, pre.start_line, dl)
  end
  st.gen = bump()
  for i = 1, #snapshot do
    local n = by_name[snapshot[i]]
    if n and n.on_invalidate then n.on_invalidate(buf, start, new_finish) end
  end
end)

---------------------------------------------------------------------------
-- Slicing
---------------------------------------------------------------------------

-- The current slice, reused across pushes: span records, effective priorities, dropped flags.
local col, colp, dropped = {}, {}, {}
local ncol = 0
local by_start, active = {}, {}
local arr_cap = 64
local arr = ffi.new("CubSpan[?]", arr_cap)

local function seq_less(a, b) return a.seq < b.seq end
local function start_less(a, b)
  local sa, sb = col[a].start, col[b].start
  if sa ~= sb then return sa < sb end
  return a < b
end

-- Appends the spans of namespace n overlapping [lo, hi) on lines first..last.
local function collect(n, first, last, lo, hi)
  local from = ncol + 1
  local lines = n.lines
  for line = first, last do
    local b = lines[line]
    if b then
      for i = 1, #b do
        local s = b[i]
        if s.start < hi and s.finish > lo then
          ncol = ncol + 1
          col[ncol] = s
        end
      end
    end
  end
  local singles = ncol
  local multi = n.multi
  for i = 1, #multi do
    local s = multi[i]
    if s.start < hi and s.finish > lo then
      ncol = ncol + 1
      col[ncol] = s
    end
  end
  -- Singles on different lines never overlap, so only a mix with multi-line spans needs
  -- the namespace's set order restored.
  if singles >= from and ncol > singles then
    local seg = by_start -- free until cap(); used as scratch here
    local k = 0
    for i = from, ncol do k = k + 1; seg[k] = col[i] end
    for i = #seg, k + 1, -1 do seg[i] = nil end
    table.sort(seg, seq_less)
    for i = 1, k do col[from + i - 1] = seg[i]; seg[i] = nil end
  end
  local p = n.priority
  for i = from, ncol do
    colp[i] = col[i].priority or p
    dropped[i] = false
  end
end

-- Marks the lowest (priority, order) spans dropped wherever more than MAX_SPAN_OVERLAP
-- would cover one byte. Overlap peaks at some span start, so a sweep over starts suffices.
local function cap(max)
  for i = 1, ncol do by_start[i] = i end
  for i = #by_start, ncol + 1, -1 do by_start[i] = nil end
  table.sort(by_start, start_less)
  local nact = 0
  for k = 1, ncol do
    local i = by_start[k]
    local pos = col[i].start
    local j = 0
    for a = 1, nact do
      local x = active[a]
      if col[x].finish > pos then
        j = j + 1
        active[j] = x
      end
    end
    nact = j + 1
    active[nact] = i
    if nact > max then
      local low = 1
      for a = 2, nact do
        local x, y = active[a], active[low]
        if colp[x] < colp[y] or (colp[x] == colp[y] and x < y) then low = a end
      end
      dropped[active[low]] = true
      active[low] = active[nact]
      nact = nact - 1
    end
  end
end

-- Scratch of push_layout_spans, reused between pushes.
local layout_src = {} -- namespaces holding a layout span
local layout_line = {} -- the layout spans starting on one line
local layout_wide = {} -- layout spans over several lines
local act_at, act_end, act_pri = {}, {}, {} -- spans in arr covering the current start

local function start_before(a, b) return a.start < b.start or (a.start == b.start and a.seq < b.seq) end

local function has_layout_span(n, prop)
  for _, b in pairs(n.lines) do
    for i = 1, #b do
      if is_layout_face(b[i].face, prop) then return true end
    end
  end
  for i = 1, #n.multi do
    if is_layout_face(n.multi[i].face, prop) then return true end
  end
  return false
end

-- Writes s as arr[count]. Where more than MAX_SPAN_OVERLAP spans cover one byte the lowest
-- (priority, order) one gets face 0, which core drops, so SpanSet.set cannot reject the push.
-- Returns count + 1 and the new number of covering spans.
local function emit(s, count, nact)
  if count == arr_cap then
    local grown = ffi.new("CubSpan[?]", arr_cap * 2)
    ffi.copy(grown, arr, ffi.sizeof("CubSpan") * count)
    arr, arr_cap = grown, arr_cap * 2
  end
  local start, pri = s.start, s.priority or 0
  local a = arr[count]
  a.start, a["end"], a.face, a.priority = start, s.finish, s.face, pri

  local j = 0
  for i = 1, nact do
    if act_end[i] > start then
      j = j + 1
      act_at[j], act_end[j], act_pri[j] = act_at[i], act_end[i], act_pri[i]
    end
  end
  nact = j + 1
  act_at[nact], act_end[nact], act_pri[nact] = count, s.finish, pri
  if nact > core.ui.MAX_SPAN_OVERLAP then
    local low = 1
    for i = 2, nact do
      if act_pri[i] < act_pri[low] or (act_pri[i] == act_pri[low] and act_at[i] < act_at[low]) then low = i end
    end
    arr[act_at[low]].face = 0
    act_at[low], act_end[low], act_pri[low] = act_at[nact], act_end[nact], act_pri[nact]
    nact = nact - 1
  end
  return count + 1, nact
end

-- Pushes the layout spans (scaled faces) over the whole buffer, so row
-- heights and point_x see the same geometry as drawing. Memoized on the
-- decor generations: a view with no layout span pushes nothing.
function M.push_layout_spans(view)
  local buf = view.buf
  local bst, vst = states[buf], states[view]
  local bgen, vgen = bst and bst.gen or 0, vst and vst.gen or 0
  local prop = view.family ~= 0
  local fgen = faces.gen()
  local last = view._layout_push
  if last and last.buf_id == buf.id and last.bgen == bgen
    and last.vgen == vgen and last.prop == prop and last.fgen == fgen then
    return
  end

  local nsrc, nwide = 0, 0
  if (bst and #bst.names > 0) or (vst and #vst.names > 0) then
    local function take(st)
      for i = 1, #st.names do
        local n = st.by_name[st.names[i]]
        if has_layout_span(n, prop) then
          nsrc = nsrc + 1
          layout_src[nsrc] = n
          for k = 1, #n.multi do
            local s = n.multi[k]
            if is_layout_face(s.face, prop) then
              nwide = nwide + 1
              layout_wide[nwide] = s
            end
          end
        end
      end
    end
    if bst then take(bst) end
    if vst then take(vst) end
  end
  for i = #layout_wide, nwide + 1, -1 do layout_wide[i] = nil end
  if nwide > 1 then table.sort(layout_wide, start_before) end

  -- Spans go out in (start, seq) order. A line's bucket holds only spans starting on it,
  -- so walking the lines needs no sort over the whole buffer.
  local count, nact, w = 0, 0, 1
  for line = 0, nsrc > 0 and buf:line_count() - 1 or -1 do
    local k = 0
    for i = 1, nsrc do
      local b = layout_src[i].lines[line]
      if b then
        for j = 1, #b do
          local s = b[j]
          if is_layout_face(s.face, prop) then
            local m = k
            while m > 0 and start_before(s, layout_line[m]) do
              layout_line[m + 1] = layout_line[m]
              m = m - 1
            end
            layout_line[m + 1] = s
            k = k + 1
          end
        end
      end
    end
    for i = 1, k do
      local s = layout_line[i]
      while w <= nwide and start_before(layout_wide[w], s) do
        count, nact = emit(layout_wide[w], count, nact)
        w = w + 1
      end
      count, nact = emit(s, count, nact)
    end
  end
  for i = w, nwide do count, nact = emit(layout_wide[i], count, nact) end
  for i = 1, nsrc do layout_src[i] = nil end

  local prev_count = last and last.count or 0
  local prev_buf = last and last.buf_id
  if not last then
    last = {}
    view._layout_push = last
  end
  last.buf_id, last.bgen, last.vgen, last.prop, last.fgen, last.count = buf.id, bgen, vgen, prop, fgen, count
  if count == 0 and prev_count == 0 and prev_buf == buf.id then return end
  core.ui.set_layout_spans(view.id, arr, count)
end

function M.slice_and_push(view)
  local buf = view.buf
  local bst, vst = states[buf], states[view]
  local has_any = (bst and #bst.names > 0) or (vst and #vst.names > 0)
  local last_push = pushed[view]
  if not has_any then
    if not last_push or last_push.n == 0 then return end
    last_push.buf_id = buf.id
    last_push.bgen, last_push.vgen = bst and bst.gen or 0, vst and vst.gen or 0
    last_push.n = 0
    core.ui.set_spans(view.id, arr, 0)
    return
  end

  if type(view.push) == "function" and (view._pushed_gen ~= buf.gen
    or view._pushed_scroll_line ~= view.scroll_line
    or view._pushed_scroll_row_byte ~= view.scroll_row_byte
    or view._pushed_scroll_y_px ~= view.scroll_y_px
    or view._pushed_wrap ~= view.wrap) then
    view:push()
  end

  local first_line, last_line, first_byte, last_byte
  local lo, hi
  local vr
  if core.ui.visible_range then
    local ok, res = pcall(core.ui.visible_range, view.id)
    if ok and res then vr = res end
  end
  if vr then
    first_line, last_line = vr.first_line, vr.last_line
    first_byte, last_byte = vr.first_byte, vr.last_byte
    if vr.row_count == 0 then
      lo, hi = 0, 0
    else
      lo, hi = first_byte, last_byte + 1
    end
  else
    first_line = view.scroll_line
    local visible = view:visible_lines()
    local line_count = buf:line_count()
    last_line = math.min(first_line + visible, line_count - 1)
    first_byte = buf:line_to_byte(math.min(first_line, line_count - 1))
    last_byte = last_line + 1 < line_count and buf:line_to_byte(last_line + 1) - 1 or buf:len()
    lo, hi = first_byte, last_byte + 1
  end

  local bgen, vgen = bst and bst.gen or 0, vst and vst.gen or 0
  if last_push and last_push.buf_id == buf.id and last_push.first_line == first_line
    and last_push.last_line == last_line and last_push.first_byte == first_byte
    and last_push.last_byte == last_byte and last_push.bgen == bgen and last_push.vgen == vgen then
    return
  end

  ncol = 0
  if hi > lo then
    if bst then
      for i = 1, #bst.names do collect(bst.by_name[bst.names[i]], first_line, last_line, lo, hi) end
    end
    if vst then
      for i = 1, #vst.names do collect(vst.by_name[vst.names[i]], first_line, last_line, lo, hi) end
    end
    local max = core.ui.MAX_SPAN_OVERLAP
    if ncol > max then cap(max) end
  end

  if last_push == nil then
    last_push = { n = 0 }
    pushed[view] = last_push
  end
  last_push.buf_id = buf.id
  last_push.first_line, last_push.last_line = first_line, last_line
  last_push.first_byte, last_push.last_byte = first_byte, last_byte
  last_push.bgen, last_push.vgen = bgen, vgen
  if ncol == 0 and last_push.n == 0 then return end

  if ncol > arr_cap then
    while arr_cap < ncol do arr_cap = arr_cap * 2 end
    arr = ffi.new("CubSpan[?]", arr_cap)
  end
  local n = 0
  for i = 1, ncol do
    if not dropped[i] then
      local s, a = col[i], arr[n]
      a.start, a["end"], a.face, a.priority = s.start, s.finish, s.face, colp[i]
      n = n + 1
    end
    col[i] = nil
  end
  last_push.n = n
  core.ui.set_spans(view.id, arr, n)
end

return M
