-- Random test for measuring and layout with a real font (DESIGN.md sections 8 and 9).
--
-- Each seed builds a mixed text (prose, scaled headings, code, bold, italic, tabs,
-- control characters, empty lines, one long line) and applies random steps: edits,
-- variable_pitch_mode, wrap, face redefinition, font and window size, scrolling,
-- paging, motion, recenter, folding, a second view. After every step:
--   * a new view with empty caches gives the same rows, point_x and pos_at;
--   * pos_at(point_x(p)) == p for positions on screen;
--   * point is fully visible after a view was synced to it;
--   * rows follow each other and cover the visible text exactly once, none lower
--     than the base line height unless all its text is in smaller or other-family faces;
--   * C-l leaves point's row fully visible;
--   * C-n followed by C-p returns to the same position;
--   * the mode line's %p and the scrollbar agree with the rows on screen;
--   * C-u N C-v and C-u N M-v move N pages of visual rows.
--
-- By hand: CUB_FUZZ_SEEDS=1-2000 CUB_FUZZ_STEPS=30 ./build/cub --batch test/lua/test_fonts_fuzz.lua
-- CUB_FUZZ_KEEP=1 continues past failures; CUB_FUZZ_TRACE=1 prints every step.
local H = dofile("test/lua/helpers.lua")
local core = require "core"
local screen = require "screen"
local vars = require "vars"
local buffer = require "buffer"
local view = require "view"
local window = require "window"
local decor = require "decor"
local faces = require "faces"
local fonts = require "fonts"
local fold = require "fold"
local edit = require "edit"
local commands = require "commands"
local ffi = core.ffi

local ok, S = pcall(screen.open, { width = 640, height = 400, font_px = 16 })
if not ok then
  local err = tostring(S)
  assert(err:find("font", 1, true), err)
  print("fonts fuzz skipped: no usable font (" .. err .. ")")
  return
end

local C = ffi.C

---------------------------------------------------------------------------
-- Deterministic random numbers (Park-Miller, exact in doubles)
---------------------------------------------------------------------------

local state = 1
local function seed_rng(seed)
  state = (seed * 7919 + 13) % 2147483647
  if state == 0 then state = 1 end
end
local function rand(n)
  state = (state * 48271) % 2147483647
  return state % n
end
local function between(lo, hi) return lo + rand(hi - lo + 1) end
local function pick(t) return t[rand(#t) + 1] end

---------------------------------------------------------------------------
-- Faces and text
---------------------------------------------------------------------------

fonts.define("fz_serif", { family = "serif" })
assert(fonts.prose(), "prose family")

local FACE_BASE = {
  fz_h1 = { bold = true, scale = 1.25 },
  fz_small = { scale = 0.8 },
  fz_big = { scale = 2.0 },
  fz_code = { family = "mono" },
  fz_bold = { bold = true },
  fz_ital = { italic = true },
}
local FACES = { "fz_h1", "fz_small", "fz_big", "fz_code", "fz_bold", "fz_ital" }
local HEADINGS = { "fz_h1", "fz_small", "fz_big" }
local INLINE = { "fz_code", "fz_bold", "fz_ital" }
local specs = {}

local WORDS = {
  "the", "quick", "brown", "fox", "AVATAR", "Wave", "To", "jumps", "over", "lazy", "dog",
  "iiii", "WWWW", "fi", "ffl", "naïve", "café", "x", "a,b.", "(y)", "0123456789",
}

local function words(n)
  local t = {}
  for i = 1, n do t[i] = pick(WORDS) end
  return table.concat(t, " ")
end

-- A line and the face covering it (nil for none).
local function random_line()
  local k = rand(12)
  if k == 0 then return "" end
  if k <= 2 then return words(between(1, 5)), pick(HEADINGS) end
  if k == 3 then return string.rep("\t", between(1, 3)) .. "if x then\ty = " .. words(2) .. " end", "fz_code" end
  if k == 4 then return words(2) .. "\t" .. words(1) .. "\t\t" .. words(2) end
  if k == 5 then return "ab\1cd\27" .. words(1) .. "\127 \2\3 " .. words(2) end
  return words(between(1, 22))
end

---------------------------------------------------------------------------
-- Dump parsing
---------------------------------------------------------------------------

local function dump_views(ids)
  core.ui.set_views(ids)
  local len = tonumber(C.cub_screen_dump(0, nil, 0))
  assert(len > 0, "empty dump")
  local out = ffi.new("char[?]", len)
  C.cub_screen_dump(0, out, len)
  local views, cur = {}, nil
  for line in ffi.string(out, len):gmatch("[^\n]+") do
    local id, tx, ty, mx, ty1 = line:match("^%a+ id=(%d+) rect=%S+ text=(%d+),(%d+),(%d+),(%d+)")
    if id then
      cur = { tx = tonumber(tx), ty = tonumber(ty), mx = tonumber(mx), ty1 = tonumber(ty1), rows = {} }
      views[tonumber(id)] = cur
    elseif line:match("^  row ") then
      local ln, s, e, y, h, rest = line:match("^  row %d+ line=(%d+) bytes=(%d+)%.%.(%d+) y=(%-?%d+) h=(%d+)(.*)$")
      cur.rows[#cur.rows + 1] = {
        line = tonumber(ln) - 1, s = tonumber(s), e = tonumber(e), y = tonumber(y), h = tonumber(h),
        fold_end = tonumber(rest:match("^ fold=(%d+)")), text = line:gsub("^  row %d+ ", ""),
      }
      if cur.rows[#cur.rows].fold_end then
        cur.rows[#cur.rows].fold_end = cur.rows[#cur.rows].fold_end - 1
      end
    elseif line:match("^  mode_line ") then
      cur.percent = line:match('right="Ln %d+, Col %d+%s+(%S+)')
    elseif line:match("^  scrollbar ") then
      local ty, th, y, h = line:match("track=(%d+)%+(%d+) thumb=(%d+)%+(%d+)")
      cur.bar = { ty = tonumber(ty), th = tonumber(th), y = tonumber(y), h = tonumber(h), text = line }
    elseif line:match("^  cursor ") then
      local x, y, h = line:match(" x=(%-?%d+) y=(%-?%d+) h=(%d+)$")
      cur.cursor = { x = tonumber(x), y = tonumber(y), h = tonumber(h), text = line }
    end
  end
  return views
end

local function leaf_windows()
  local list, win = { window.current() }, window.current()
  while true do
    win = window.next(win)
    if win == list[1] then return list end
    list[#list + 1] = win
  end
end

local function layout_ids()
  local ids = {}
  for _, w in ipairs(leaf_windows()) do ids[#ids + 1] = w.view.id end
  return ids
end

---------------------------------------------------------------------------
-- One seed
---------------------------------------------------------------------------

local probe_buf, probe_view
local base_heights = {}

-- Line height of the base font (mono, or prose when `prose`) at the current size.
local function base_height(prose)
  local key = (prose and "p" or "m") .. vars.get("font_px")
  local h = base_heights[key]
  if h then return h end
  if not probe_view then
    probe_buf = buffer.new("fz-probe")
    edit.insert(probe_buf, 0, "x")
    probe_view = view.new(probe_buf)
    probe_view.wrap = false
  end
  vars.set_local(probe_buf, "variable_pitch", prose)
  core.ui.set_rect(probe_view.id, { x = 0, y = 0, w = 200, h = 200, flags = 0 })
  probe_view:invalidate()
  probe_view:sync()
  h = dump_views({ probe_view.id })[probe_view.id].rows[1].h
  core.ui.set_views(layout_ids())
  base_heights[key] = h
  return h
end

local trace
local function log(fmt, ...)
  trace[#trace + 1] = string.format(fmt, ...)
  if os.getenv("CUB_FUZZ_TRACE") then print(trace[#trace]) end
end

local function fail(fmt, ...) error(string.format(fmt, ...), 0) end

local function redraw()
  window.sync_all()
  C.cub_screen_draw()
end

-- Byte offsets of the character starts in [s, e].
local function boundaries(buf, s, e)
  local text = buf:read(s, e - s)
  local t = {}
  for i = 1, #text do
    local b = text:byte(i)
    if b < 128 or b >= 192 then t[#t + 1] = s + i - 1 end
  end
  t[#t + 1] = e
  return t
end

-- At most `n` elements of `t`, keeping both ends.
local function sample(t, n)
  if #t <= n then return t end
  local out = { t[1], t[#t] }
  for _ = 1, n - 2 do out[#out + 1] = pick(t) end
  return out
end

local function hidden_line(v, line)
  return fold.is_hidden(v, line)
end

-- A new view on v's buffer with v's state and empty caches.
local function fresh_copy(v, rect)
  local w = view.new(v.buf)
  w.wrap, w.scroll_line, w.scroll_row_byte, w.scroll_y_px = v.wrap, v.scroll_line, v.scroll_row_byte, v.scroll_y_px
  w.scroll_x, w.follow, w.fill_column, w.show_whitespace = v.scroll_x, false, v.fill_column, v.show_whitespace
  w.mark_active = v.mark_active
  w._mark.pos, w._point.pos = v._mark.pos, v._point.pos
  core.ui.set_rect(w.id, rect)
  core.ui.set_folds(w.id, fold.ranges(v))
  w:sync()
  return w
end

local function check_coverage(v, d)
  local buf = v.buf
  local rows = d.rows
  if #rows == 0 then fail("no rows") end
  local last_line = buf:line_count() - 1
  if rows[1].y > d.ty or rows[1].y + rows[1].h <= d.ty then
    fail("first row y=%d h=%d does not cover the top %d", rows[1].y, rows[1].h, d.ty)
  end
  local prose = v.family ~= 0
  local base_h = base_height(prose)
  local low = {} -- spans that may make a row lower than the base font
  for _, ns in ipairs({ "fz" }) do
    for _, sp in ipairs(decor.spans(buf, ns)) do
      local spec = specs[faces.get_by_id(sp.face).name]
      if (spec.scale and spec.scale < 1) or spec.family then low[#low + 1] = sp end
    end
  end
  for i, r in ipairs(rows) do
    local ls, le = buf:line_bounds(r.line)
    if hidden_line(v, r.line) then fail("row %d shows hidden line %d", i - 1, r.line) end
    if r.s < ls or r.e > le or r.s > r.e then fail("row %d bytes %d..%d outside line %d..%d", i - 1, r.s, r.e, ls, le) end
    if not v.wrap and (r.s ~= ls or r.e ~= le) then fail("unwrapped row %d bytes %d..%d, line %d..%d", i - 1, r.s, r.e, ls, le) end
    if r.h < base_h then
      local at = r.s
      while at < r.e do
        local nxt = at
        for _, sp in ipairs(low) do
          if sp.start <= at and sp.finish > nxt then nxt = sp.finish end
        end
        if nxt == at then break end
        at = nxt
      end
      if r.s == r.e or at < r.e then fail("row %d h=%d lower than the base line height %d", i - 1, r.h, base_h) end
    end
    local n = rows[i + 1]
    if n then
      if n.y ~= r.y + r.h then fail("row %d starts at y=%d, previous ends at %d", i, n.y, r.y + r.h) end
      if n.line == r.line then
        if n.s ~= r.e or r.fold_end then fail("row %d bytes start %d after %d..%d", i, n.s, r.s, r.e) end
      else
        local want = (r.fold_end or r.line) + 1
        if n.line ~= want or r.e ~= le or n.s ~= buf:line_to_byte(want) then
          fail("row %d is line %d byte %d after line %d bytes %d..%d", i, n.line, n.s, r.line, r.s, r.e)
        end
      end
    end
  end
  local r = rows[#rows]
  local _, le = buf:line_bounds(r.line)
  if r.y + r.h < d.ty1 and not ((r.fold_end or r.line) >= last_line and r.e == le) then
    fail("rows end at y=%d before %d and line %d byte %d is not the end", r.y + r.h, d.ty1, r.line, r.e)
  end
end

-- %p and the scrollbar against the rows, which check_coverage has validated.
local function check_position(v, d)
  local buf, rows = v.buf, d.rows
  local lines, len = buf:line_count(), buf:len()
  local at_top = rows[1].s == 0 and rows[1].y >= d.ty
  local last_line = lines - 1
  if hidden_line(v, last_line) then last_line = fold.visible_header(v, last_line) end
  local at_bot = false
  for i = #rows, 1, -1 do
    local r = rows[i]
    if r.y + r.h <= d.ty1 then
      local _, le = buf:line_bounds(r.line)
      at_bot = r.line > last_line or (r.line == last_line and r.e == le)
      break
    end
  end
  local want
  if at_top or at_bot then
    want = not at_top and "Bot" or (at_bot and "All" or "Top")
  elseif len == 0 then
    want = "All"
  else
    want = math.max(1, math.min(99, math.ceil(rows[1].s * 100 / len))) .. "%"
  end
  if d.percent ~= want then fail("mode line says %s, rows say %s", tostring(d.percent), want) end

  local bar = d.bar
  if (bar ~= nil) == (at_top and at_bot) then
    fail("scrollbar %s although %%p is %s", bar and "shown" or "missing", want)
  end
  if not bar then return end
  if bar.y < bar.ty or bar.y + bar.h > bar.ty + bar.th then fail("thumb outside its track: %s", bar.text) end
  if at_top and bar.y ~= bar.ty then fail("at the top, but %s", bar.text) end
  if at_bot and bar.y + bar.h ~= bar.ty + bar.th then fail("at the bottom, but %s", bar.text) end
  if lines > 1 and bar.th > 20 and bar.h >= bar.th then fail("thumb fills its track: %s", bar.text) end
end

local function check_point_visible(v, d, what)
  local c = d.cursor
  if not c or not c.y then
    fail("%s: point %d offscreen (scroll %d/%d/%d x=%d)", what, v:point(), v.scroll_line, v.scroll_row_byte,
      v.scroll_y_px, v.scroll_x)
  end
  local area = d.ty1 - d.ty
  if c.h > area then
    if c.y ~= d.ty then fail("%s: tall row of the point does not start at the top: %s", what, c.text) end
  elseif c.y < d.ty or c.y + c.h > d.ty1 then
    fail("%s: point not fully visible, text y %d..%d: %s", what, d.ty, d.ty1, c.text)
  end
  if c.x < d.tx or c.x > d.mx then fail("%s: point outside text x %d..%d: %s", what, d.tx, d.mx, c.text) end
end

-- Syncs v to its point, checks that it is visible, and restores the scroll position.
local function check_follow(win)
  local v = win.view
  local saved = { v.scroll_line, v.scroll_row_byte, v.scroll_y_px, v.scroll_x, v.follow }
  v:set_point(v:point(), { keep_goal = true })
  if not v.follow then return end
  redraw()
  check_point_visible(v, dump_views({ v.id })[v.id], "synced to point")
  core.ui.set_views(layout_ids())
  v.scroll_line, v.scroll_row_byte, v.scroll_y_px, v.scroll_x = saved[1], saved[2], saved[3], saved[4]
  v.follow = false
  redraw()
  v.follow = saved[5]
end

local function check_views(win)
  local v = win.view
  local buf = v.buf
  local rect = { x = win.rect.x, y = win.rect.y, w = win.rect.w, h = win.rect.h, flags = win.rect.flags }
  if not rect.flags then
    rect.flags = core.ui.VIEW.SHOW_MODE_LINE
  end
  local w = fresh_copy(v, rect)
  local dumps = dump_views({ v.id, w.id })
  local d, f = dumps[v.id], dumps[w.id]
  local good, err = pcall(function()
    if d.tx ~= f.tx or d.ty1 ~= f.ty1 or d.mx ~= f.mx then
      fail("fresh view has another text area: %d,%d,%d vs %d,%d,%d", d.tx, d.mx, d.ty1, f.tx, f.mx, f.ty1)
    end
    for i = 1, math.max(#d.rows, #f.rows) do
      local a, b = d.rows[i] and d.rows[i].text, f.rows[i] and f.rows[i].text
      if a ~= b then
        fail("row %d differs from a fresh view\n  long-lived: %s\n  fresh:      %s", i - 1,
          tostring(a):sub(1, 200), tostring(b):sub(1, 200))
      end
    end
    check_coverage(v, d)
    check_position(v, d)

    -- point_x and pos_at at sampled positions of sampled rows.
    local saved = v._point.pos
    local scroll_x = v.wrap and 0 or v.scroll_x
    for _, row in ipairs(sample(d.rows, 5)) do
      local y0, y1 = math.max(row.y, d.ty), math.min(row.y + row.h, d.ty1)
      if y1 > y0 then
        local y = math.floor((y0 + y1) / 2)
        local starts = boundaries(buf, row.s, row.e)
        -- The end of a wrapped row belongs to the next one.
        local _, le = buf:line_bounds(row.line)
        if row.e < le then starts[#starts] = nil end
        if not v.wrap and #starts > 64 and scroll_x > 0 then
          -- Aim at the horizontally scrolled part of a long line.
          local from = core.ui.pos_at(w.id, d.tx, y)
          local to = core.ui.pos_at(w.id, d.mx - 1, y)
          local seen = {}
          for _, p in ipairs(starts) do
            if p >= from and p <= to then seen[#seen + 1] = p end
          end
          starts = seen
        end
        for _, p in ipairs(sample(starts, 6)) do
          v._point.pos, w._point.pos = p, p
          v:push()
          w:push()
          local px, fx = core.ui.point_x(v.id), core.ui.point_x(w.id)
          if px ~= fx then fail("point_x(%d) = %d, fresh view %d", p, px, fx) end
          local x = d.tx - scroll_x + fx
          if x >= d.tx and x < d.mx then
            local a, b = core.ui.pos_at(v.id, x, y), core.ui.pos_at(w.id, x, y)
            if a ~= b then fail("pos_at(%d, %d) = %d, fresh view %d", x, y, a, b) end
            if a ~= p then fail("pos_at(point_x(%d)) = %d (point_x %d, y %d, scroll_x %d)", p, a, fx, y, scroll_x) end
          end
        end
      end
    end
    v._point.pos = saved
    v:push()
  end)
  w:destroy()
  core.ui.set_views(layout_ids())
  if not good then error(err, 0) end
end

local function check_vertical()
  local v = view.current()
  local d = dump_views({ v.id })[v.id]
  core.ui.set_views(layout_ids())
  local row = pick(d.rows)
  local starts = boundaries(v.buf, row.s, row.e)
  local _, le = v.buf:line_bounds(row.line)
  if row.e < le then starts[#starts] = nil end
  if #starts == 0 then return end
  local p = pick(starts)
  log("check C-n C-p from %d", p)
  v:set_point(p)
  redraw()
  local x = core.ui.point_x(v.id)
  S.keys("C-n")
  local q = v:point()
  -- On the last row C-n stays: a same-row destination has nothing to come back from.
  v:push()
  local s0 = core.ui.visual_line_bounds(v.id, p)
  local s1 = core.ui.visual_line_bounds(v.id, q)
  if s0 == s1 then return end
  S.keys("C-p")
  if v:point() ~= p then
    fail("C-n C-p from %d (x %d) went through %d and ended at %d (x %d)", p, x, q, v:point(), core.ui.point_x(v.id))
  end
end

local function define_face(name, spec)
  specs[name] = spec
  faces.define(name, spec)
end

local function spec_string(spec)
  local t = {}
  for k, val in pairs(spec) do t[#t + 1] = k .. "=" .. tostring(val) end
  table.sort(t)
  return table.concat(t, " ")
end

local seed_count = 0

local function setup()
  commands.run("delete_other_windows")
  S.resize(640, 400)
  vars.set("font_px", 16)
  core.ui.set_font_size(16)
  window.layout()
  for _, name in ipairs(FACES) do define_face(name, FACE_BASE[name]) end

  seed_count = seed_count + 1
  local buf = buffer.new("fuzz-" .. seed_count)
  local parts, spans, pos = {}, {}, 0
  local nlines = between(8, 30)
  local long_at = between(2, nlines)
  for i = 1, nlines do
    local line, face = random_line()
    if i == long_at then
      line, face = words(900):sub(1, between(3000, 5200)), nil
      line = line:gsub("[\128-\255]+$", "")
    end
    if face then
      spans[#spans + 1] = { start = pos, finish = pos + #line, face = face }
    elseif #line > 0 then
      for _ = 1, rand(3) do
        local a, b = line:find("%a+", between(1, math.min(#line, 200)))
        if a then spans[#spans + 1] = { start = pos + a - 1, finish = pos + b, face = pick(INLINE) } end
      end
    end
    parts[#parts + 1] = line
    pos = pos + #line + 1
  end
  local text = table.concat(parts, "\n") .. (rand(2) == 0 and "\n" or "")
  edit.insert(buf, 0, text)
  view.current():set_buffer(buf)
  buffer.set_current(buf)
  local len = buf:len()
  for _, sp in ipairs(spans) do sp.finish = math.min(sp.finish, len) end
  table.sort(spans, function(a, b) return a.start < b.start end)
  decor.set(buf, "fz", spans)
  view.current():set_point(0)
  if rand(3) > 0 then
    commands.run("variable_pitch_mode")
    log("variable_pitch_mode")
  end
  if rand(2) == 0 then
    commands.run("visual_line_mode")
    log("visual_line_mode")
  end
  redraw()
end

local function random_pos(buf)
  local p = rand(buf:len() + 1)
  return buf:char_to_byte(buf:char_index(p))
end

local function goto_pos(v, p)
  local line = v.buf:byte_to_line(p)
  if hidden_line(v, line) then
    p = v.buf:line_to_byte(fold.visible_header(v, line))
  end
  v:set_point(p)
end

local STEPS = {
  { 3, function(v)
    goto_pos(v, random_pos(v.buf))
    log("set_point %d", v:point())
  end },
  { 3, function(v)
    local text = pick({ "a", "WAVE ", "\t", "\1", "é", "\n", "\n\n", words(3), words(30) })
    log("type %q at %d", text, v:point())
    local p = v:point()
    edit.insert(v.buf, p, text)
    v:set_point(p + #text)
  end },
  { 2, function(v)
    local p = v:point()
    local q = math.min(v.buf:len(), p + pick({ 1, 1, 5, 40, 300 }))
    q = v.buf:char_to_byte(v.buf:char_index(q))
    log("delete %d..%d", p, q)
    if q > p then edit.delete(v.buf, p, q) end
    v:set_point(p)
  end },
  { 1, function()
    log("variable_pitch_mode")
    commands.run("variable_pitch_mode")
  end },
  { 1, function()
    log("visual_line_mode")
    commands.run("visual_line_mode")
  end },
  { 3, function()
    local name = pick(FACES)
    local spec = {}
    for k, val in pairs(specs[name]) do spec[k] = val end
    local what = rand(4)
    if what == 0 then spec.scale = pick({ 0.8, 1.0, 1.25, 2.0 })
    elseif what == 1 then spec.family = pick({ "mono", "fz_serif", "prose" })
    elseif what == 2 then spec.bold = not spec.bold
    else spec.italic = not spec.italic end
    log("faces.define %s %s", name, spec_string(spec))
    define_face(name, spec)
  end },
  { 2, function(v)
    local len = v.buf:len()
    if len < 2 then return end
    local a = random_pos(v.buf)
    local b = v.buf:char_to_byte(v.buf:char_index(math.min(len, a + between(1, 30))))
    local face = pick(FACES)
    if b <= a then return end
    log("add span %d..%d %s", a, b, face)
    local spans = decor.spans(v.buf, "fz")
    spans[#spans + 1] = { start = a, finish = b, face = face }
    table.sort(spans, function(x, y) return x.start < y.start end)
    decor.set(v.buf, "fz", spans)
  end },
  { 1, function()
    local px = pick({ 11, 13, 16, 19, 24 })
    log("font_px %d", px)
    vars.set("font_px", px)
    core.ui.set_font_size(px)
    window.layout() -- as config.apply does
  end },
  { 1, function()
    local w, h = between(260, 900), between(150, 600)
    log("resize %d %d", w, h)
    S.resize(w, h)
  end },
  { 2, function(v)
    local n = pick({ -20, -5, -1, 1, 3, 10, 30 })
    log("scroll %d rows", n)
    v:scroll(n)
  end },
  { 2, function(v)
    local n = between(-120, 120)
    log("scroll_by_px %d", n)
    v:scroll_by_px(n)
  end },
  { 2, function(v)
    if v.wrap then return end
    local n = pick({ -200, -30, -3, 3, 30, 100, 400 })
    log("scroll_columns %d", n)
    v:scroll_columns(n)
  end },
  { 2, function()
    local k = pick({ "C-v", "M-v" })
    log("key %s", k)
    S.keys(k)
  end },
  { 5, function()
    local k = pick({ "C-n", "C-n", "C-p", "C-p", "C-e", "C-a", "C-f", "C-b" })
    log("key %s", k)
    S.keys(k)
  end },
  { 2, function(v)
    local n, dir = between(1, 3), rand(2) == 0 and 1 or -1
    local p = v:point()
    log("C-u %d %s from %d", n, dir > 0 and "C-v" or "M-v", p)
    local function row_of(q)
      v:push()
      return (core.ui.visual_line_bounds(v.id, q))
    end
    local function press(count, key)
      v:set_point(p)
      redraw()
      local rows = v:page_rows(dir)
      S.keys("C-u")
      S.type(tostring(count))
      S.keys(key)
      return row_of(v:point()), rows
    end
    local paged, rows = press(n, dir > 0 and "C-v" or "M-v")
    local stepped = press(n * rows, dir > 0 and "C-n" or "C-p")
    if paged ~= stepped then
      fail("C-u %d page from %d went to the row at %d, %d rows go to %d", n, p, paged, n * rows, stepped)
    end
  end },
  { 2, function()
    for i = 1, between(1, 3) do
      log("key C-l (%d)", i)
      S.keys("C-l")
      local v = view.current()
      local d = dump_views({ v.id })[v.id]
      core.ui.set_views(layout_ids())
      local c = d.cursor
      if not (c and c.y) then fail("C-l: point %d offscreen", v:point()) end
      if c.h > d.ty1 - d.ty and c.y ~= d.ty or c.h <= d.ty1 - d.ty and (c.y < d.ty or c.y + c.h > d.ty1) then
        fail("C-l: point not fully visible, text y %d..%d: %s", d.ty, d.ty1, c.text)
      end
    end
  end },
  { 2, function(v)
    if rand(3) == 0 then
      log("fold open all")
      fold.open_all(v)
      return
    end
    local lines = v.buf:line_count()
    if lines < 3 then return end
    local a = rand(lines - 1)
    local b = math.min(lines - 1, a + between(1, 4))
    log("fold lines %d..%d", a, b)
    fold.close(v, a, b)
    fold.sync(v)
    local line = v.buf:byte_to_line(v:point())
    if hidden_line(v, line) then v:set_point(v.buf:line_to_byte(fold.visible_header(v, line))) end
  end },
  { 2, function()
    local list = leaf_windows()
    if #list == 1 then
      local dir = pick({ "below", "right" })
      log("split %s", dir)
      pcall(window.split, dir)
    elseif rand(3) == 0 then
      log("delete_other_windows")
      commands.run("delete_other_windows")
    else
      log("other_window")
      commands.run("other_window")
    end
  end },
}

local total_weight = 0
for _, s in ipairs(STEPS) do total_weight = total_weight + s[1] end

local function step()
  local k = rand(total_weight)
  for _, s in ipairs(STEPS) do
    k = k - s[1]
    if k < 0 then return s[2](view.current()) end
  end
end

local function invariants()
  redraw()
  -- A view that follows its point shows it after the ordinary redisplay.
  local cur = view.current()
  if cur.follow then
    check_point_visible(cur, dump_views({ cur.id })[cur.id], "after the step")
    core.ui.set_views(layout_ids())
  end
  for _, win in ipairs(leaf_windows()) do
    check_views(win)
  end
  local win = window.current()
  check_follow(win)
  if rand(3) == 0 then check_vertical() end
end

local function run_seed(seed, nsteps)
  seed_rng(seed)
  trace = {}
  setup()
  log("-- start")
  invariants()
  for _ = 1, nsteps do
    step()
    invariants()
  end
end

local lo, hi = (os.getenv("CUB_FUZZ_SEEDS") or ""):match("^(%d+)%-(%d+)$")
lo, hi = tonumber(lo) or 1, tonumber(hi) or 6
local nsteps = tonumber(os.getenv("CUB_FUZZ_STEPS")) or 25
local keep = os.getenv("CUB_FUZZ_KEEP")
local failed = 0
for seed = lo, hi do
  local good, err = xpcall(run_seed, function(e)
    return type(e) == "string" and e:find("^[%a_/%.]+:%d+:") and debug.traceback(e) or tostring(e)
  end, seed, nsteps)
  if not good then
    failed = failed + 1
    print(string.format("fonts fuzz: seed %d failed after %d steps:\n  %s\nsteps:\n  %s", seed, #trace, err,
      table.concat(trace, "\n  ")))
    if not keep then break end
  end
end
S.close()
H.eq(failed, 0, "failing seeds")
