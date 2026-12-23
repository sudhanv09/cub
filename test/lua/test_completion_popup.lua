local H = dofile("test/lua/helpers.lua")
local core = require "core"
local buffer = require "buffer"
local edit = require "edit"
local popup = require "completion_popup"
local words = require "completion_words"
local window = require "window"
local timer = require "timer"
local vars = require "vars"
local hooks = require "hooks"
local commands = require "commands"

local function index()
  for _ = 1, 10000 do
    if not words.building() then return end
    timer.fire(core.sys.now() + 100000)
  end
  error("the index never finished")
end

local function show(b)
  window.current().view:set_buffer(b)
  window.select(window.current())
end

local function new_buffer(name, text)
  local b = buffer.new(name)
  b.special = false
  edit.insert(b, 0, text, { undo = false })
  hooks.run("buffer_opened", b)
  return b
end

local main = new_buffer("main.lua", "")
show(main)
local other = new_buffer("other.lua", "alphabet alpine albatross zebra\nbetamax 1alpha\n")
index()
H.eq(words.building(), false, "small buffers need no timer")
H.eq(timer.pending(), 0)

local function rows()
  local st = popup.state()
  return st and table.concat(st.rows, " ") or nil
end

local function fresh(text, point)
  H.keys("escape")
  H.set_text(text or "", point or #(text or ""))
  H.keys("f13") -- an event with point off any word Escape was pressed on
  popup.forget()
  index()
end

-- Opens with the third letter, in that event; every letter filters.
fresh()
H.type("al")
H.eq(rows(), nil)
H.type("p")
H.eq(rows(), "alpine alphabet", "shorter first; 1alpha is no identifier")
H.eq(popup.state().index, 0)
H.type("h")
H.eq(rows(), "alphabet")
H.keys("backspace")
H.eq(rows(), "alpine alphabet")
H.keys("backspace")
H.eq(rows(), nil, "below the minimum")
H.keys("backspace")
H.type("x")
H.eq(rows(), nil, "backspace alone never opens")

-- A non-match keeps nothing on screen; Backspace brings the list back.
fresh()
H.type("alpq")
H.eq(rows(), nil)
H.keys("backspace")
H.eq(rows(), "alpine alphabet")

-- Words starting with the field come first; a space closes.
fresh()
H.type("bet")
H.eq(rows(), "betamax alphabet")
H.type(" ")
H.eq(rows(), nil)

-- Enter is a new line unless a candidate is selected.
fresh()
H.type("alp")
H.keys("enter")
H.eq(H.text(), "alp\n")
H.eq(rows(), nil)

fresh()
H.type("alp")
H.keys("down down")
H.eq(popup.state().index, 2)
H.keys("enter")
H.eq(H.text(), "alphabet")
H.eq(H.point(), 8)
H.eq(rows(), nil)
-- One undo brings back what was typed, and the index follows.
H.eq(words.count("alphabet"), 2)
H.keys("C-/")
H.eq(H.text(), "alp")
H.eq(words.count("alphabet"), 1)
H.eq(words.count("alp"), 1)

-- Up from nothing selects the last; C-n / C-p move; Tab takes the selection or the first.
fresh()
H.type("alp")
H.keys("up")
H.eq(popup.state().index, 2)
H.keys("C-n")
H.eq(popup.state().index, 0)
H.keys("C-n C-p C-n")
H.eq(popup.state().index, 1)
H.keys("tab")
H.eq(H.text(), "alpine")
fresh()
H.type("alp")
H.keys("tab")
H.eq(H.text(), "alpine")

-- Escape and C-g close until the next word.
for _, key in ipairs { "escape", "C-g" } do
  fresh()
  H.type("alp")
  H.keys(key)
  H.eq(rows(), nil)
  H.type("h")
  H.eq(rows(), nil, key .. ": same word")
  H.keys("backspace")
  H.eq(rows(), nil)
  H.type(" alp")
  H.eq(rows(), "alpine alphabet", key .. ": the next word")
end

-- Leaving the word closes; moving inside it refilters.
fresh()
H.type("alph")
H.keys("C-b")
H.eq(rows(), "alpine alphabet")
H.keys("C-a")
H.eq(rows(), nil)
fresh()
H.type("alp")
H.keys("M-x")
H.eq(rows(), nil, "a prompt closes it")
H.keys("escape")
fresh()
H.type("alp")
show(other)
H.keys("f13")
H.eq(rows(), nil, "another buffer")
show(main)
fresh()
H.type("alp")
do
  local ev = H.key_event("a")
  ev.kind, ev.button = core.EV.FOCUS, 0
  H.dispatch(ev)
end
H.eq(rows(), nil, "focus lost")

-- By hand at any length, also after Escape.
fresh()
H.type("ze")
H.eq(rows(), nil)
H.keys("C-M-i")
H.eq(rows(), "zebra")
H.keys("backspace")
H.eq(rows(), "zebra", "opened by hand it stays at one letter")
H.keys("tab")
H.eq(H.text(), "zebra")

-- Off: read-only, prose, special, prompts, macros, the variable.
local function off(msg)
  H.type("alp")
  H.eq(rows(), nil, msg)
end
fresh()
main.read_only = true
off("read-only")
main.read_only = false
for _, mode in ipairs { "text-mode", "markdown-mode" } do
  fresh()
  main.major_mode = mode
  off(mode)
end
main.major_mode = nil
fresh()
main.special = true
off("special")
main.special = false
fresh()
H.keys("M-x")
off("prompt")
H.keys("escape")
fresh()
H.keys("f3")
H.ok(require("cmd.macro").recording(), "recording")
off("recording")
H.keys("f4")
fresh()
H.keys("f4")
H.eq(H.text(), "alp")
H.eq(rows(), nil, "replay")
fresh()
vars.set_local(main, "completion_popup", false)
off("variable")
vars.set_local(main, "completion_popup", true)
fresh()
vars.set("completion_popup_min_length", 4)
off("minimum length")
H.type("h")
H.eq(rows(), "alphabet")
vars.set("completion_popup_min_length", 3)

-- *scratch* is a special buffer that has the popup, over its own words too.
do
  local scratch = buffer.get("*scratch*")
  H.eq(scratch.special, true)
  show(scratch)
  fresh("scribble_word\n")
  H.type("scr")
  H.eq(rows(), "scribble_word")
  fresh()
  show(main)
end

-- The list hangs from the word's row, its text in line with the word.
do
  fresh("x = ")
  H.type("alp")
  local x, y, h = core.ui.pos_rect(H.view().id, 4)
  local r = popup.state().rect
  H.eq(r.y, y + h, "below the row")
  H.eq(r.x + core.ui.scale_px(6), x, "in line with the word")
end

-- An open popup closes when the buffer stops allowing it.
for _, case in ipairs {
  { "recording starts", "f3", "f4" },
  { "read-only", "C-x C-q", "C-x C-q" },
  { "rectangle mark", "C-x space", "C-g" },
} do
  fresh()
  H.type("alp")
  H.eq(rows(), "alpine alphabet")
  H.keys(case[2])
  H.eq(rows(), nil, case[1])
  H.keys(case[3])
end

-- Ranking: exact start, start ignoring case, humps and word parts, the middle, letters in
-- order; then recently used before near.
do
  local ranked = new_buffer("rank.lua", "gct Gcx getCount get_count bigct gxcxt\n")
  index()
  fresh()
  H.type("gc")
  H.keys("C-M-i")
  H.eq(rows(), "gct Gcx getCount get_count bigct gxcxt")
  for _, case in ipairs { { "gC", "Gcx gct getCount get_count" }, { "get_c", "get_count getCount" } } do
    fresh()
    H.type(case[1])
    H.keys("C-M-i")
    H.eq(rows(), case[2], case[1])
  end
  local rank = require "completion_rank"
  local function spans(field, text)
    local out = {}
    for _, sp in ipairs(rank.compile(field):spans(text, text:lower())) do
      out[#out + 1] = text:sub(sp[1] + 1, sp[2])
    end
    return table.concat(out, ",")
  end
  H.eq(spans("gC", "getCount"), "g,C")
  H.eq(spans("get_c", "getCount"), "getC")
  H.eq(spans("hs", "HTTPServer"), "H,S")
  H.eq(spans("cou", "getCount"), "Cou")
  H.eq(rank.compile("Ct"):tier("bigct", "bigct"), nil, "a capital must be a capital")
  -- Used words come first among equals, typed out or taken.
  fresh()
  H.type("getCount gc")
  H.keys("C-M-i")
  H.eq(rows():match("^%S+ %S+ %S+"), "gct Gcx getCount")
  H.keys("escape")
  fresh("getCount\n" .. string.rep("\n", 3) .. "get_count ")
  H.type("get")
  H.eq(rows(), "get_count getCount", "nearest first")
  buffer.kill(ranked)
end

-- Edits elsewhere add and remove words; the last use deletes a word.
H.eq(words.count("zebra"), 1)
edit.insert(other, 0, "quokka quokka\n")
H.eq(words.count("quokka"), 2)
edit.delete(other, 0, 7)
H.eq(words.count("quokka"), 1)
fresh()
H.type("quo")
H.eq(rows(), "quokka")
edit.delete(other, 0, 7)
H.eq(words.count("quokka"), 0)
fresh()
H.type("quo")
H.eq(rows(), nil)
-- Joining and splitting words.
edit.insert(other, 0, "foobar ")
edit.insert(other, 3, " ")
H.eq(words.count("foobar"), 0)
H.eq(words.count("foo"), 1)
H.eq(words.count("bar"), 1)
edit.delete(other, 3, 4)
H.eq(words.count("foobar"), 1)
H.eq(words.count("foo"), 0)

-- A run too long to be a word, edited: its pieces count once they are short enough.
do
  local blob = new_buffer("blob.lua", string.rep("x", 300))
  index()
  edit.insert(blob, 100, " ")
  H.eq(words.count(string.rep("x", 100)), 1)
  H.eq(words.count(string.rep("x", 200)), 0)
  edit.insert(blob, blob:len(), "y")
  edit.delete(blob, 100, 101)
  H.eq(words.count(string.rep("x", 100)), 0)
  buffer.kill(blob)
end

-- A large buffer is indexed in steps; edits during the build are counted once.
do
  local parts = {}
  for i = 1, 20000 do parts[i] = "bulk" .. i .. " shared" end
  local big = new_buffer("big.lua", table.concat(parts, "\n"))
  H.eq(words.building(), true)
  timer.fire(core.sys.now() + 100000)
  H.eq(words.building(), true, "one slice is not the whole buffer")
  edit.insert(big, 0, "early shared ")
  edit.insert(big, big:len(), " late shared")
  edit.delete(big, 0, 6)
  index()
  H.eq(words.count("shared"), 20002)
  H.eq(words.count("early"), 0)
  H.eq(words.count("late"), 1)
  H.eq(words.count("bulk20000"), 1)
  -- A change over the indexed and the unindexed part.
  buffer.kill(big)
  H.eq(words.count("shared"), 0)
  big = new_buffer("big2.lua", table.concat(parts, "\n"))
  timer.fire(core.sys.now() + 100000)
  edit.delete(big, 0, big:len() - 7)
  index()
  H.eq(words.count("shared"), 1)
  H.eq(words.count("bulk1"), 0)
  buffer.kill(big)
end

-- The current buffer's words come before other buffers'.
fresh("alpaca_long_name\n")
H.type("alp")
H.eq(rows(), "alpaca_long_name alpine alphabet")

-- A click takes the row.
do
  local st = popup.state()
  local m = core.ui.metrics()
  local r = st.rect
  local function mouse(kind)
    local ev = H.key_event("a")
    ev.kind, ev.button = kind, 1
    ev.x, ev.y = r.x + math.floor(r.w / 2), r.y + math.floor(r.h / #st.rows * 1.5)
    H.dispatch(ev)
  end
  H.ok(r.y >= m.line_h * 2, "under the word")
  H.ok(r.x >= 0 and r.x + r.w <= m.fb_w and r.y + r.h <= m.fb_h - m.echo_h, "inside the window")
  mouse(core.EV.MOUSE_DOWN)
  mouse(core.EV.MOUSE_UP)
  H.eq(H.text(), "alpaca_long_name\nalpine")
end

-- Above the word at the bottom of the window; its left edge follows the word's start.
do
  local m = core.ui.metrics()
  fresh()
  H.type("alp")
  local top = popup.state().rect
  fresh(string.rep("\n", 200))
  H.type("alp")
  local bottom = popup.state().rect
  H.ok(bottom.y + bottom.h <= m.fb_h - m.echo_h - m.line_h, "above")
  fresh("    ")
  H.type("alp")
  H.eq(popup.state().rect.x - top.x, 4 * m.char_w)
end

-- Scrolling past the visible rows keeps the order.
do
  local names = {}
  for i = 1, 30 do names[i] = string.format("item%02d", i) end
  local many = new_buffer("many.lua", table.concat(names, " "))
  index()
  fresh()
  H.type("ite")
  H.eq(popup.state().count, 30)
  H.eq(#popup.state().rows, 10)
  H.keys("up")
  H.eq(popup.state().rows[10], "item30")
  H.keys("up up up up up up up up up up up")
  H.eq(popup.state().index, 19)
  H.eq(popup.state().rows[1], "item19")
  H.keys("tab")
  H.eq(H.text(), "item19")
  buffer.kill(many)
end

-- A late source joins below the selection; an outdated answer is dropped.
do
  local answers = {}
  popup.register("late", {
    priority = 5,
    range = function(buf, pos) return words.word_start(buf, pos) end,
    candidates = function(_, _, _, done) answers[#answers + 1] = done end,
  })
  fresh()
  H.type("alp")
  H.keys("down")
  answers[#answers] { { text = "alpXX" } }
  H.keys("f13")
  H.eq(rows(), "alpine alpXX alphabet")
  H.eq(popup.state().index, 1)

  fresh()
  answers = {}
  H.type("alp")
  local old = answers[1]
  H.type("h")
  old { { text = "alphOLD" } }
  H.keys("f13")
  H.eq(rows(), "alphabet")
  answers[#answers] { { text = "alphNEW" } }
  H.keys("f13")
  H.eq(rows(), "alphNEW alphabet")

  -- The only source to answer opens the popup when it does.
  fresh()
  answers = {}
  H.type("qqq")
  H.eq(rows(), nil)
  answers[#answers] { { text = "qqqlate" } }
  H.keys("f13")
  H.eq(rows(), "qqqlate")
  H.keys("enter")
  H.eq(H.text(), "qqq\n")
  popup.register("late", { range = function() end, candidates = function() return {} end })
end

-- Paths: relative to the buffer's file, listed once.
do
  local dir = os.tmpname()
  os.remove(dir)
  dir = dir .. ".d"
  assert(core.file.mkdir(dir))
  assert(core.file.mkdir(dir .. "/sub"))
  assert(core.file.touch(dir .. "/sub/readme.txt"))
  assert(core.file.touch(dir .. "/sub/recipe"))
  main:set_path(dir .. "/main.lua")
  local list, reads = core.file.list, 0
  core.file.list = function(path) reads = reads + 1 return list(path) end
  fresh()
  H.type("sub/")
  H.eq(rows(), "recipe readme.txt")
  H.type("rea")
  H.eq(rows(), "readme.txt")
  H.keys("backspace backspace")
  H.eq(rows(), "recipe readme.txt")
  H.eq(reads, 1, "the directory is read once")
  H.type("ead")
  H.keys("tab")
  H.eq(H.text(), "sub/readme.txt")
  fresh()
  H.type("x // sub")
  H.eq(rows(), nil, "a comment is no path")
  core.file.list = list
  core.file.remove(dir .. "/sub/readme.txt")
  core.file.remove(dir .. "/sub/recipe")
  core.file.rmdir(dir .. "/sub")
  core.file.rmdir(dir)
end

-- Narrowed to the middle of a line, x counts from where the visible part starts.
do
  fresh("hidden hidden shown ", 14)
  H.view():set_mark(20, true)
  commands.run("narrow_to_region")
  H.view():set_point(20)
  H.keys("f13")
  H.type("alp")
  local id = H.view().id
  local first = core.ui.pos_rect(id, 14)
  H.eq(core.ui.pos_rect(id, 20) - first, 6 * core.ui.metrics().char_w)
  H.eq(popup.state().rect.x + core.ui.scale_px(6), core.ui.pos_rect(id, 20))
  H.keys("escape")
  commands.run("widen")
end

-- On a very long unwrapped line the word is found as cheaply as the cursor: not by measuring
-- from the line start on every event.
do
  local line = new_buffer("long.c", "alpine " .. string.rep("ab\tcd ", 700000))
  show(line)
  H.view().wrap = false
  H.view():set_point(line:len())
  index()
  H.keys("f13")
  H.type(" alpi")
  H.eq(rows(), "alpine")
  local t = os.clock()
  for _ = 1, 40 do H.keys("f13") end
  H.ok(os.clock() - t < 0.15, "40 events took " .. (os.clock() - t))

  -- And where the cursor would be, on either side of the point's checkpoints.
  local view = H.view()
  local id = view.id
  local point = view:point()
  local function check(pos)
    local x = core.ui.pos_rect(id, pos)
    local cursor_x = core.ui.pos_rect(id, point)
    local want_cursor, want = core.ui.point_x(id), nil
    view:set_point(pos) view:push()
    want = core.ui.point_x(id)
    view:set_point(point) view:push()
    H.eq(cursor_x - x, want_cursor - want, "x of byte " .. pos)
  end
  for _, back in ipairs { 0, 3, 200, 300, 5000 } do check(point - back) end
  H.keys("escape")
  show(main)
  buffer.kill(line)
end

print("test_completion_popup: ok")
