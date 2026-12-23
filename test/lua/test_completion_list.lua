-- completion_list: the candidate list panel, visible rows, notes, highlights, scrolling,
-- sizing, environment, and caching across selection moves.
jit.off()
local H = dofile("test/lua/helpers.lua")
local core = require "core"
local buffer = require "buffer"
local commands = require "commands"
local completion = require "completion"
local completion_list = require "completion_list"
local decor = require "decor"
local echo = require "echo"
local faces = require "faces"
local marginalia = require "marginalia"
local minibuffer = require "minibuffer"
local prompt = require "prompt"
local vars = require "vars"
local view = require "view"
local window = require "window"

local function source(names, extra)
  local src = {
    category = "name",
    sort = "alpha",
    candidates = function()
      local out = {}
      for i, n in ipairs(names) do
        out[i] = type(n) == "table" and n or { text = n }
      end
      return out
    end,
  }
  for k, v in pairs(extra or {}) do src[k] = v end
  return src
end

local result
local function open(src, opts, label)
  opts = opts or {}
  opts.source = src
  result = "unset"
  commands.run(function() result = prompt.read(label or "Pick", opts) end)
end

local function raw_lines()
  local b = buffer.get(" *completions*")
  if not b then return nil end
  local out = {}
  for line in (b:text() .. "\n"):gmatch("(.-)\n") do out[#out + 1] = line end
  return out
end

local function activity()
  local calls = 0
  local envs = {}
  marginalia.annotate = function(_, cand, env)
    calls = calls + 1
    envs[cand.text] = env
    if cand.text == "init.lua" then
      return { { text = " key", face = "completion_key" } }
    elseif cand.text == "main.lua" then
      return { { text = "plain" } }
    elseif cand.text:sub(1, 3) == "日" then
      return { { text = "note" } }
    end
    return nil
  end
  return function() return calls end, envs
end

local real_annotate = marginalia.annotate
local real_spans = completion.spans
local span_mode = "substring"
completion.spans = function(res, cand)
  if span_mode == "all" then
    return { { 0, #cand.text } }
  end
  local out = {}
  if res.field == "" then return out end
  local pos = 1
  while true do
    local s, e = cand.text:find(res.field, pos, true)
    if not s then break end
    out[#out + 1] = { s - 1, e }
    pos = e + 1
  end
  return out
end

local prompts = {}
local real_set_prompt = core.ui.set_prompt
core.ui.set_prompt = function(id, text, face)
  prompts[id] = text
  real_set_prompt(id, text, face)
end

local count_calls, envs = activity()
local main_buf = buffer.current()
local metrics0 = core.ui.metrics()
local PAD_X = core.ui.scale_px(vars.get("ui.pad_x"))
local COLS = math.floor((metrics0.fb_w - 2 * PAD_X) / metrics0.char_w)
local NOTE_COL = math.floor(COLS * 0.6)
local CAND_COLS = NOTE_COL - 2

-- No candidates: no list, no message; one candidate: one row.
vars.set("completion_count", 3)
open(source({}), nil, "Empty")
H.eq(H.completions(), nil, "no candidates, no list")
H.eq(completion_list.owner(), nil)
H.eq(prompts[minibuffer.active().view.id], "0/0 Empty: ", "0/0 when nothing matches")
H.eq(H.echo(), "", "no message for no match")
H.keys("enter")
H.eq(result, "", "Enter takes the typed text")
H.eq(H.completions(), nil)

open(source({ "only" }), nil, "One")
H.eq(H.completions(), "only", "one candidate")
H.eq(#raw_lines(), 1, "one row")
H.eq(prompts[minibuffer.active().view.id], "-/1 One: ", "typed text selected")
H.keys("down")
H.eq(H.selected(), "only")
H.eq(prompts[minibuffer.active().view.id], "1/1 One: ")
H.keys("enter")
H.eq(result, "only")

-- Exactly completion_count rows and one more candidate caps the height.
open(source({ "a1", "a2", "a3" }), nil, "Exact")
H.eq(H.completions(), "a1\na2\na3")
H.eq(#raw_lines(), 3)
H.keys("escape")
vars.set("completion_count", 3)
open(source({ "a1", "a2", "a3", "a4" }), nil, "Over")
H.eq(H.completions(), "a1\na2\na3", "capped to completion_count")
H.eq(completion_list.state().count, 4)
H.keys("M->")
H.eq(H.selected(), "a4")
H.eq(H.completions(), "a2\na3\na4", "selected row kept in sight with context")
H.keys("M-<")
H.eq(H.selected(), "a1")
H.eq(H.completions(), "a1\na2\na3")
H.keys("escape")

-- 1000 candidates: only visible rows are built, notes only for them; selection moves
-- reuse the text and notes when the visible rows did not change.
local huge = {}
for i = 1, 1000 do huge[i] = string.format("item%04d", i) end
vars.set("completion_count", 3)
count_calls, envs = activity()
open(source(huge), nil, "Huge")
H.eq(completion_list.state().count, 1000)
H.eq(H.completions(), "item0001\nitem0002\nitem0003")
H.eq(count_calls(), 3, "annotate only visible rows")
local b = buffer.get(" *completions*")
local gen = b.gen
H.keys("down")
H.eq(H.selected(), "item0001")
H.eq(b.gen, gen, "selection within the viewport does not rewrite the rows")
H.eq(count_calls(), 3, "nor rebuild the notes")
H.keys("down down")
H.eq(H.selected(), "item0003")
H.eq(completion_list.state().first, 2, "scrolled to keep one row of context")
H.eq(H.completions(), "item0002\nitem0003\nitem0004")
H.eq(count_calls(), 6, "new visible rows build their notes")
H.keys("M->")
H.eq(H.selected(), "item1000")
H.eq(completion_list.state().first, 998)
H.eq(H.completions(), "item0998\nitem0999\nitem1000")
H.keys("M-<")
H.eq(H.selected(), "item0001")
H.eq(H.completions(), "item0001\nitem0002\nitem0003")
H.keys("escape")

-- Rows: prefix, note column, note faces, match spans, selected-row highlight and priorities.
vars.set("completion_count", 10)
span_mode = "all"
count_calls, envs = activity()
local pref = {
  category = "file",
  sort = "alpha",
  boundary = function(t) return #(t:match("^.*/") or "") end,
  candidates = function()
    return {
      { text = "init.lua", prefix = "aa/" },
      { text = "main.lua", prefix = "bb/" },
    }
  end,
}
open(pref, { initial = "l/" }, "Pref")
H.eq(H.completions(), "aa/init.lua\nbb/main.lua", "prefix in front when it differs")
H.keys("down")
local lines = raw_lines()
H.eq(#lines, 2)
local first_line, second_line = lines[1], lines[2]
local note_at = first_line:find(" key", 1, true) - 1
H.eq(note_at, 13, "note starts at widest candidate plus two")
H.eq(second_line:find("plain", 1, true) - 1, 13, "notes share one column")
H.eq(envs["init.lua"].cols, COLS - 13, "env.cols is the room left for the note")
H.eq(envs["init.lua"].full, "aa/init.lua", "env.full is the completed input")
H.eq(envs["init.lua"].buf, main_buf, "env.buf is the buffer the prompt was opened from")
H.ok(first_line:sub(note_at + 1, note_at + 4) == " key")
H.ok(#first_line == COLS and #second_line == COLS, "rows are padded to the full width")

local spans = decor.spans(b, "completions")
local function span_with(face, start_lo, start_hi)
  local id = faces.id(face)
  for _, sp in ipairs(spans) do
    if sp.face == id and sp.start >= (start_lo or 0) and sp.start < (start_hi or math.huge) then
      return sp
    end
  end
end
local hl = span_with("completions_highlight")
H.ok(hl, "selected row highlighted")
H.eq(hl.start, 0, "highlight starts at row start")
H.eq(hl.finish, #first_line, "highlight covers the whole row including the note")
local match = span_with("completion_match", 0)
H.ok(match, "matched part highlighted")
H.eq(match.start, 3, "match span shifted for the candidate prefix")
H.eq(match.finish, 3 + #"init.lua")
H.ok(match.priority > hl.priority, "match foreground wins over the selected row")
local key = span_with("completion_key", 0)
H.ok(key, "note face kept")
H.eq(key.start, note_at, "note span at the note column")
H.ok(key.priority > hl.priority, "note foreground wins over the selected row")
local key2 = span_with("completion_annotation", 0)
H.ok(key2, "notes without a face get completion_annotation")
H.eq(key2.start, #first_line + 1 + 13, "on the second row at the note column")
H.keys("escape")

-- Long candidates are cut with …; 日本 at the cut is never split; notes stay at 60%.
span_mode = "substring"
count_calls, envs = activity()
local long_names = { string.rep("日", 30), string.rep("x", 120), "short" }
open(source(long_names), nil, "Long")
lines = raw_lines()
local shown_wide, shown_ascii
for _, row in ipairs(completion_list.state().rows) do
  if row:sub(1, 3) == "日" then shown_wide = row end
  if row:sub(1, 1) == "x" then shown_ascii = row end
end
H.eq(shown_wide, string.rep("日", 21) .. "…", "wide candidate cut at a character boundary")
H.eq(core.text.width(shown_ascii), CAND_COLS, "long ASCII candidate cut to the candidate room")
H.eq(shown_ascii:sub(-3), "…")
for r = 1, 3 do
  H.ok(core.text.width(lines[r]:gsub("%s+$", "")) <= COLS)
end
H.keys("escape")

-- Without a visible note, a candidate may use the full row width.
open(source({ string.rep("z", 300) }), nil, "Wide")
H.eq(core.text.width(H.completions()), COLS, "no note: the candidate uses the full width")
H.keys("escape")

-- Control characters and newlines show as spaces on one row.
open(source({ "a\nb\tc\1d" }), nil, "Ctrl")
H.eq(H.completions(), "a b c d", "control characters become spaces")
H.eq(#raw_lines(), 1, "one row")
H.keys("escape")

-- Changing completion_count while the list is open lays it out again.
vars.set("completion_count", 5)
open(source(huge), nil, "Count")
H.eq(#raw_lines(), 5)
vars.set("completion_count", 2)
window.layout()
window.sync_all()
H.eq(#raw_lines(), 2, "list laid out again")
H.eq(H.completions(), "item0001\nitem0002")
H.keys("escape")
H.eq(vars.get("completion_count"), 2)
H.ok(not vars.set("completion_count", 0), "completion_count rejects 0")
H.ok(not vars.set("completion_count", 51), "and 51")
H.ok(vars.set("completion_count", 10))
H.eq(vars.get("completion_count"), 10)
H.eq(vars.info("completion_count").doc, "Rows of the candidate list.")

-- No list is visible while which-key is shown over the prompt, and it comes back after.
do
  local delay = vars.get("which_key_delay")
  vars.set("which_key_delay", 0)
  open(source({ "apple", "apricot", "banana" }), nil, "Which")
  H.ok(H.completions(), "list shown")
  local ffi = core.ffi
  H.keys("C-x")
  local ev = ffi.new("CubEvent")
  ev.kind = core.EV.TIMER
  ev.time_ms = core.sys.now() + 10
  H.dispatch(ev)
  H.ok(require("which_key").visible(), "which-key shown")
  H.eq(H.completions(), nil, "the list steps aside")
  H.keys("C-g")
  H.ok(H.completions(), "list back after which-key")
  H.keys("C-g")
  vars.set("which_key_delay", delay)
end

-- The real renderer: a small frame, resizing, font size and display scale while the list
-- is open; the dump includes the list rectangle, rows and selected row.
do
  local screen = require "screen"
  local config = require "config"
  local S = screen.open { width = 480, height = 180, font_px = 14 }
  local b = buffer.new("completion-list-screen")
  window.set_buffer(window.current(), b)
  H.set_text(table.concat(huge, "\n"), 0)
  window.sync_all()
  local items = {}
  for i = 1, 40 do items[i] = string.format("c%03d", i) end
  local src = source(items, { styles = { "basic" } })
  commands.run(function() result = prompt.read("Pick", { source = src }) end)
  window.sync_all()
  local function check_layout(what)
    window.sync_all()
    local st = completion_list.state()
    local m = core.ui.metrics()
    H.ok(st and st.rect, what .. ": list laid out")
    H.eq(st.rect.w, m.fb_w, what .. ": full width")
    H.eq(st.rect.x, 0, what .. ": at the left edge")
    H.eq(st.rect.y + st.rect.h, m.fb_h - m.echo_h, what .. ": directly above the prompt row")
    H.ok(st.rect.h <= math.floor((m.fb_h - m.echo_h) / 2), what .. ": at most half the space")
    H.ok(#st.rows >= 1, what .. ": at least one row")
    return st, m
  end
  local st, m = check_layout("small frame")
  H.ok(#st.rows <= 3, "a short frame shows only the rows that fit")
  S.resize(320, 140)
  check_layout("resize")
  local px = vars.get("font_px")
  vars.set("font_px", px + 4)
  config.apply()
  check_layout("font size")
  S.set_scale(1.5, 480, 210)
  check_layout("display scale")
  local dump = S.dump()
  H.ok(dump:find("completions rect=", 1, true), "dump has the list rectangle")
  H.ok(dump:find('row 1 "c001"', 1, true), "dump has the visible rows")
  local before_index = completion_list.state().index
  H.keys("down")
  H.eq(completion_list.state().index, before_index + 1)
  dump = S.dump()
  H.ok(dump:find('"c001" selected', 1, true), "dump marks the selected row")
  H.keys("C-g")
  H.eq(H.completions(), nil)
  S.close()
  vars.set("font_px", px)
  config.apply()
end

marginalia.annotate = real_annotate
completion.spans = real_spans
core.ui.set_prompt = real_set_prompt
H.eq(commands.busy(), false)
