-- diff and merging files changed on disk (0.6.1): diff.lines / diff.merge, base text,
-- merge into a modified buffer with undo, clash view, cancel, saving over a changed file,
-- deleted files and two changes in a row.
jit.off()
local H = dofile("test/lua/helpers.lua")
local core = require "core"
local ffi = core.ffi
local diff = require "diff"
local vars = require "vars"
local echo = require "echo"
local prompt = require "prompt"
local buffer = require "buffer"
local window = require "window"
local config = require "config"
require "autorevert"

local dir = "/tmp/cub_test_diff"
os.execute("rm -rf " .. dir .. " && mkdir -p " .. dir)
config.autosave_idle_ms = 0
config.autosave_keystrokes = 0

local function spit(path, text)
  local f = assert(io.open(path, "wb"))
  f:write(text)
  f:close()
end
local function slurp(path)
  local f = assert(io.open(path, "rb"))
  local s = f:read("*a")
  f:close()
  return s
end
local stamp = 0
local function sh(cmd) assert(os.execute(cmd .. " >/dev/null 2>&1") == 0, cmd) end
local function change(path, text)
  spit(path, text)
  stamp = stamp + 1
  sh(string.format("touch -d '2001-01-01 00:00:%02d' %s", stamp, path))
end
local function focus(on)
  local ev = ffi.new("CubEvent")
  ev.kind = core.EV.FOCUS
  ev.button = on and 1 or 0
  H.dispatch(ev)
end
local function open(path)
  H.keys("C-x C-f")
  H.type("/" .. path)
  H.keys("enter")
  return H.buf()
end
local function kill(b)
  if b and b.alive then buffer.kill(b) end
end
local function lines_of(text)
  local lines, from = {}, 1
  while from <= #text do
    local nl = text:find("\n", from, true)
    if not nl then lines[#lines + 1] = text:sub(from); break end
    lines[#lines + 1] = text:sub(from, nl)
    from = nl + 1
  end
  return lines
end
-- Applies diff.lines hunks to a, taking replacement lines from b.
local function apply_hunks(a, b, hunks)
  local al, bl = lines_of(a), lines_of(b)
  local out, pos = {}, 0
  for i = 1, #hunks do
    local h = hunks[i]
    H.ok(h[1] - 1 >= pos, "hunks sorted and non-overlapping")
    for k = pos + 1, h[1] - 1 do out[#out + 1] = al[k] end
    for k = h[3], h[3] + h[4] - 1 do out[#out + 1] = bl[k] end
    pos = h[1] - 1 + h[2]
  end
  for k = pos + 1, #al do out[#out + 1] = al[k] end
  return table.concat(out)
end
-- Minimal line edits (Levenshtein on lines) for a simple slow reference.
local function slow_edits(a, b)
  local al, bl = lines_of(a), lines_of(b)
  local n, m = #al, #bl
  local prev = {}
  for j = 0, m do prev[j] = j end
  for i = 1, n do
    local cur = { [0] = i }
    for j = 1, m do
      if al[i] == bl[j] then
        cur[j] = prev[j - 1]
      else
        cur[j] = 1 + math.min(prev[j], cur[j - 1])
      end
    end
    prev = cur
  end
  return prev[m]
end
local function joined_text(pieces)
  local out = {}
  for i = 1, #pieces do
    H.ok(pieces[i].text ~= nil, "no clash expected")
    out[#out + 1] = pieces[i].text
  end
  return table.concat(out)
end
-- Checks hunks apply correctly, are minimal for this slow DP and only change lines.
local function check_hunks(a, b)
  local h = diff.lines(a, b)
  H.eq(apply_hunks(a, b, h), b, "hunks rebuild b")
  local edits = 0
  for i = 1, #h do
    edits = edits + h[i][2] + h[i][4]
    if i > 1 then
      local p = h[i - 1]
      H.ok(p[1] + p[2] <= h[i][1], "sorted non-overlapping hunks")
    end
  end
  H.eq(edits, slow_edits(a, b), "minimal edit count")
end

---------------------------------------------------------------------------
-- diff.lines and diff.merge
---------------------------------------------------------------------------

H.eq(#diff.lines("", ""), 0)
H.eq(#diff.lines("a\nb\n", "a\nb\n"), 0)
H.eq(#diff.lines("a", "a"), 0)
check_hunks("a\nb\nc\n", "a\nx\nc\n")
H.eq(diff.lines("a\nb\nc\n", "a\nx\nc\n")[1][1], 2)
H.eq(diff.lines("a\nb\nc\n", "a\nx\nc\n")[1][3], 2)
check_hunks("", "a\nb")
check_hunks("a\nb", "")
check_hunks("a\nb", "a\nb\n")
check_hunks("a\r\nb\r\n", "a\r\nB\r\n")
check_hunks("a\r\nb\n", "a\r\nb\r\n")
check_hunks("a\0b\nc\n", "a\0b\nd\n")
check_hunks("héllo\nwörld\n", "héllo\nwörld!\n")
-- insertion at the start, middle and end, deletion, adjacent edits
check_hunks("a\nb\n", "x\na\nb\n")
check_hunks("a\nb\n", "a\nx\nb\n")
check_hunks("a\nb\n", "a\nb\nx\n")
check_hunks("a\nb\nc\n", "a\nc\n")
check_hunks("a\nb\nc\nd\n", "A\nb\nC\nd\n")

-- fixed-seed random edit scripts against the slow reference
math.randomseed(20261224)
local alphabet = { "a\n", "b\n", "c\n", "d\n", "x\r\n", "e", "\0z\n", "\n" }
for trial = 1, 400 do
  local function rand_text()
    local t = {}
    local n = math.random(0, 10)
    for i = 1, n do t[i] = alphabet[math.random(#alphabet)] end
    return table.concat(t)
  end
  local a = rand_text()
  local al = lines_of(a)
  local bl = {}
  local i = 1
  while i <= #al do
    local r = math.random(10)
    if r <= 2 then
      i = i + 1
    elseif r <= 4 then
      bl[#bl + 1] = alphabet[math.random(#alphabet)]
      i = i + 1
    elseif r <= 5 then
      bl[#bl + 1] = "new\n"
      bl[#bl + 1] = al[i]
      i = i + 1
    else
      bl[#bl + 1] = al[i]
      i = i + 1
    end
  end
  if math.random(5) == 1 then bl[#bl + 1] = "tail" end
  local b = table.concat(bl)
  check_hunks(a, b)
  -- merge laws
  local p, c = diff.merge(a, b, a)
  H.eq(c, 0, "merge(base, ours, base) has no conflict")
  H.eq(joined_text(p), b, "merge(base, ours, base) = ours")
  p, c = diff.merge(a, a, b)
  H.eq(c, 0, "merge(base, base, theirs) has no conflict")
  H.eq(joined_text(p), b, "merge(base, base, theirs) = theirs")
  p, c = diff.merge(a, b, b)
  H.eq(c, 0, "same change on both sides is no conflict")
  H.eq(joined_text(p), b, "same change taken once")
end

-- edge bytes round-trip through merge pieces
for _, pair in ipairs {
  { "", "" }, { "", "a" }, { "a", "" }, { "a\n", "a" }, { "a\r\n", "a\n" },
  { "\0x", "\0y\0" }, { "line\n", "line" }, { "a\r\nb\r\n", "a\nb\n" },
} do
  local x, y = pair[1], pair[2]
  local p, c = diff.merge(x, y, x)
  H.eq(c, 0); H.eq(joined_text(p), y)
  p, c = diff.merge(x, x, y)
  H.eq(c, 0); H.eq(joined_text(p), y)
  p, c = diff.merge(x, y, y)
  H.eq(c, 0); H.eq(joined_text(p), y)
end

-- non-overlapping changes combine; boundary insertions stay ordered
local p, c = diff.merge("a\nb\nc\nd\n", "A\nb\nc\nd\n", "a\nb\nc\nD\n")
H.eq(c, 0); H.eq(joined_text(p), "A\nb\nc\nD\n")
p, c = diff.merge("a\nb\n", "X\na\nb\n", "A\nb\n")
H.eq(c, 0); H.eq(joined_text(p), "X\nA\nb\n", "insertion at start then replacement")
p, c = diff.merge("a\nb\n", "A\nb\n", "a\nY\nb\n")
H.eq(c, 0); H.eq(joined_text(p), "A\nY\nb\n", "insertion at end boundary")
p, c = diff.merge("a\nb\n", "a\nX\nb\n", "a\nb\nY\n")
H.eq(c, 0); H.eq(joined_text(p), "a\nX\nb\nY\n")
-- insertion at the same point
p, c = diff.merge("a\nb\n", "a\nX\nb\n", "a\nX\nb\n")
H.eq(c, 0); H.eq(joined_text(p), "a\nX\nb\n", "same insertion is no conflict")

-- conflicts: overlapping replacement
p, c = diff.merge("a\nb\nc\n", "a\nOURS\nc\n", "a\nTHEIRS\nc\n")
H.eq(c, 1)
H.eq(#p, 3)
H.eq(p[1].text, "a\n"); H.eq(p[3].text, "c\n")
H.eq(p[2].ours, "OURS\n"); H.eq(p[2].base, "b\n"); H.eq(p[2].theirs, "THEIRS\n")
-- different insertions at the same point
p, c = diff.merge("a\nb\n", "a\nX\nb\n", "a\nY\nb\n")
H.eq(c, 1)
H.eq(p[2].base, ""); H.eq(p[2].ours, "X\n"); H.eq(p[2].theirs, "Y\n")
-- insertion strictly inside the other side's replaced lines
p, c = diff.merge("a\nb\nc\nd\n", "a\nX\nd\n", "a\nb\nY\nc\nd\n")
H.eq(c, 1)
H.eq(p[2].base, "b\nc\n"); H.eq(p[2].ours, "X\n"); H.eq(p[2].theirs, "b\nY\nc\n")

-- bounded work on 50,000 lines
local base50 = {}
for i = 1, 50000 do base50[i] = "line " .. i .. " common text\n" end
local modified = {}
for i = 1, 50000 do
  if i % 500 == 0 then
    modified[i] = "changed line " .. i .. "\n"
  else
    modified[i] = base50[i]
  end
end
local text_a, text_b = table.concat(base50), table.concat(modified)
local t0 = os.clock()
local big = diff.lines(text_a, text_b)
local elapsed = os.clock() - t0
H.eq(#big, 100, "50k scattered hunks")
H.ok(elapsed < 0.25, "50k scattered diff took " .. elapsed .. " s")
local other50 = {}
local different = {}
for i = 1, 50000 do
  other50[i] = "aaa " .. i .. "\n"
  different[i] = "bbb " .. i .. "\n"
end
t0 = os.clock()
local far = diff.lines(table.concat(other50), table.concat(different))
elapsed = os.clock() - t0
H.ok(#far >= 1 and far[1][1] == 1 and far[1][2] == 50000, "entirely different is one replacement")
H.ok(elapsed < 0.25, "50k different diff took " .. elapsed .. " s")

---------------------------------------------------------------------------
-- Files changed on disk and modified buffers
---------------------------------------------------------------------------

-- clean merge into a modified buffer as one undo step, positions follow their text
local mp = dir .. "/merge.txt"
local mlines = {}
for i = 1, 30 do mlines[i] = "line " .. i .. "\n" end
change(mp, table.concat(mlines))
local mbuf = open(mp)
H.view():set_point(mbuf:line_to_byte(4) + 2)
H.type("X")
H.view():set_mark(mbuf:line_to_byte(7) + 1, true)
H.view().scroll_line = 2
H.view().follow = false
local before_merge = mbuf:text()
-- insert two lines at the top and change line 20 on disk
local disk = { "top 1\n", "top 2\n" }
for i = 1, 30 do disk[#disk + 1] = mlines[i] end
disk[2 + 20] = "changed 20\n"
change(mp, table.concat(disk))
focus(true)
H.eq(mbuf:text(), "top 1\ntop 2\nline 1\nline 2\nline 3\nline 4\nliXne 5\nline 6\nline 7\nline 8\nline 9\nline 10\nline 11\nline 12\nline 13\nline 14\nline 15\nline 16\nline 17\nline 18\nline 19\nchanged 20\nline 21\nline 22\nline 23\nline 24\nline 25\nline 26\nline 27\nline 28\nline 29\nline 30\n")
H.eq(echo.last, "Merged 2 changes from disk", "message counts changes from disk")
H.ok(mbuf:is_dirty(), "buffer stays modified")
H.eq(mbuf:byte_to_line(H.view():point()), 4 + 2, "point moved with its line")
H.eq(mbuf:byte_to_line(H.view():raw_mark()), 7 + 2, "mark moved with its line")
H.eq(H.view().scroll_line, 2 + 2, "scroll moved with its text")
H.view().follow = true
H.view():deactivate_mark()
local after_merge = mbuf:text()
H.keys("C-/")
H.eq(mbuf:text(), before_merge, "undo takes the whole merge back")
H.ok(mbuf:is_dirty())
H.keys("C-?")
H.eq(mbuf:text(), after_merge, "redo applies the merge again")
kill(mbuf)

-- clash view: yours left, disk right, next/previous, choices yours/theirs/both
local cp = dir .. "/clash.txt"
change(cp, "a\nb\nc\nd\ne\nf\n")
local cbuf = open(cp)
H.view():set_point(0)
H.type("O") -- line 1: Oa
H.view():set_point(cbuf:line_to_byte(2))
H.type("O") -- line 3: Oc
H.view():set_point(cbuf:line_to_byte(4))
H.type("O") -- line 5: Oe
local ours_clash = cbuf:text()
H.eq(ours_clash, "Oa\nb\nOc\nd\nOe\nf\n")
change(cp, "D1\nb\nD3\nd\nD5\nf\n")
focus(true)
H.eq(require("commands").busy(), true, "clash view waits for keys")
H.eq(#window.list(), 2, "two side-by-side windows")
H.eq(window.list()[1].view.buf.name, "*Conflict: yours*")
H.eq(window.list()[2].view.buf.name, "*Conflict: disk*")
H.eq(window.list()[1].view.buf:text(), "Oa\n", "yours on the left")
H.eq(window.list()[2].view.buf:text(), "D1\n", "disk on the right")
H.eq(echo.last:find("Conflict 1/3", 1, true) ~= nil, true, "first clash named")
H.keys("y")
H.keys("n")
H.eq(window.list()[1].view.buf:text(), "Oc\n")
H.eq(window.list()[2].view.buf:text(), "D3\n")
H.keys("t")
H.keys("n")
H.eq(window.list()[1].view.buf:text(), "Oe\n")
H.eq(window.list()[2].view.buf:text(), "D5\n")
H.keys("b")
H.keys("p")
H.eq(window.list()[1].view.buf:text(), "Oc\n", "previous goes back")
H.keys("n")
H.keys("f")
H.eq(require("commands").busy(), false)
H.eq(#window.list(), 1, "layout restored")
H.eq(cbuf:text(), "Oa\nb\nD3\nd\nOe\nD5\nf\n")
H.ok(cbuf:is_dirty())
H.eq(echo.last:find("resolved 3 clash", 1, true) ~= nil, true, echo.last)
H.keys("C-/")
H.eq(cbuf:text(), ours_clash, "clash resolution is one undo step")
kill(cbuf)

-- cancel leaves the buffer and disk as they were and says the disk differs
local xp = dir .. "/cancel.txt"
change(xp, "one\ntwo\n")
local xbuf = open(xp)
H.view():set_point(0)
H.type("X")
local xours = xbuf:text()
change(xp, "ONE\ntwo\n")
focus(true)
H.eq(require("commands").busy(), true)
H.keys("c")
H.eq(require("commands").busy(), false)
H.eq(xbuf:text(), xours, "cancel leaves the buffer as it was")
H.ok(xbuf:is_dirty())
H.ok(echo.last:find("differs", 1, true) ~= nil, echo.last)
H.eq(slurp(xp), "ONE\ntwo\n")
H.eq(#window.list(), 1)
kill(xbuf)

-- saving over a changed file merges the disk change, then writes the combined text
local sp = dir .. "/save.txt"
change(sp, "a\nb\nc\nd\n")
local sbuf = open(sp)
H.view():set_point(0)
H.type("X")
change(sp, "a\nb\nc\nD\n")
H.keys("C-x C-s")
H.eq(echo.last, "Saved " .. sp)
H.eq(slurp(sp), "Xa\nb\nc\nD\n")
H.eq(sbuf:text(), "Xa\nb\nc\nD\n")
H.ok(not sbuf:is_dirty())
H.eq(prompt.active(), false, "clean merge needs no question")
kill(sbuf)

-- saving over a clash waits for the choice, then writes the chosen result
local scp = dir .. "/save_clash.txt"
change(scp, "one\ntwo\n")
local scbuf = open(scp)
H.view():set_point(0)
H.type("O")
change(scp, "ONE\ntwo\n")
H.keys("C-x C-s")
H.eq(require("commands").busy(), true)
H.eq(slurp(scp), "ONE\ntwo\n", "nothing written before the choice")
H.keys("t")
H.keys("f")
H.eq(echo.last, "Saved " .. scp)
H.eq(slurp(scp), "ONE\ntwo\n")
H.eq(scbuf:text(), "ONE\ntwo\n")
H.ok(not scbuf:is_dirty())
kill(scbuf)

-- cancelling a save over a clash writes nothing
local scc = dir .. "/save_cancel.txt"
change(scc, "one\ntwo\n")
local sccbuf = open(scc)
H.view():set_point(0)
H.type("O")
local sccours = sccbuf:text()
change(scc, "ONE\ntwo\n")
H.keys("C-x C-s")
H.keys("c")
H.eq(sccbuf:text(), sccours)
H.eq(slurp(scc), "ONE\ntwo\n")
H.ok(sccbuf:is_dirty())
H.ok(echo.last:find("differs", 1, true) ~= nil, echo.last)
kill(sccbuf)

-- diff mode always shows the view, even with no clash; finish applies, cancel does not
vars.set("revert_conflict", "diff")
local dp = dir .. "/diffmode.txt"
change(dp, "a\nb\nc\n")
local dbuf = open(dp)
H.view():set_point(0)
H.type("X")
change(dp, "a\nb\nC\n")
focus(true)
H.eq(require("commands").busy(), true, "diff mode opens the view")
H.eq(#window.list(), 2)
H.eq(echo.last, "Changes from disk: f finish, c cancel")
H.keys("c")
H.eq(dbuf:text(), "Xa\nb\nc\n", "cancel keeps the buffer")
H.keys("C-/") -- undo the late edit? actually undo the X edit; just reset cleanly below
H.eq(dbuf:text(), "a\nb\nc\n")
H.eq(slurp(dp), "a\nb\nC\n")
kill(dbuf)
change(dp, "a\nb\nc\n")
local dbuf2 = open(dp)
H.view():set_point(0)
H.type("X")
change(dp, "a\nb\nC\n")
focus(true)
H.eq(require("commands").busy(), true)
H.keys("f")
H.eq(dbuf2:text(), "Xa\nb\nC\n", "finish applies the merged changes")
H.eq(echo.last, "Merged 1 change from disk")
kill(dbuf2)
vars.set("revert_conflict", "merge")

-- file deleted on disk: reported once, modified buffer untouched, save recreates it
local delp = dir .. "/deleted.txt"
change(delp, "keep\n")
local delbuf = open(delp)
H.view():set_point(0)
H.type("X")
local delours = delbuf:text()
sh("rm " .. delp)
echo.show("")
focus(true)
H.eq(echo.last, "File " .. delp .. " was deleted on disk")
H.eq(delbuf:text(), delours)
echo.show("")
focus(true)
H.eq(echo.last, "", "deleted file reported once")
H.keys("C-x C-s")
H.eq(echo.last, "Saved " .. delp)
H.eq(slurp(delp), delours)
kill(delbuf)

-- two changes on disk in a row merge against the updated base
local tp = dir .. "/twice.txt"
change(tp, "a\nb\nc\nd\n")
local tbuf = open(tp)
H.view():set_point(0)
H.type("X")
change(tp, "a\nB\nc\nd\n")
focus(true)
H.eq(tbuf:text(), "Xa\nB\nc\nd\n")
H.eq(echo.last, "Merged 1 change from disk")
change(tp, "a\nB\nc\nD\n")
focus(true)
H.eq(tbuf:text(), "Xa\nB\nc\nD\n")
H.eq(echo.last, "Merged 1 change from disk")
H.ok(tbuf:is_dirty())
kill(tbuf)

-- CRLF buffers stay CRLF, and final-newline settings apply on save after a merge
local crp = dir .. "/crlf.txt"
change(crp, "a\r\nb\r\n")
local crbuf = open(crp)
H.ok(core.buf.crlf(crbuf.id))
H.view():set_point(0)
H.type("X")
change(crp, "a\r\nB\r\n")
focus(true)
H.eq(crbuf:text(), "Xa\nB\n")
H.keys("C-x C-s")
H.eq(slurp(crp), "Xa\r\nB\r\n")
kill(crbuf)

local nlp = dir .. "/finalnl.txt"
change(nlp, "a\nb")
local nlbuf = open(nlp)
H.view():set_point(0)
H.type("X")
config.ensure_final_newline = true
change(nlp, "a\nB")
focus(true)
H.eq(nlbuf:text(), "Xa\nB")
H.keys("C-x C-s")
H.eq(slurp(nlp), "Xa\nB\n")
config.ensure_final_newline = false
kill(nlbuf)

-- files above revert_conflict_max_bytes keep the old ask-on-save behaviour
vars.set("revert_conflict_max_bytes", 4)
local largep = dir .. "/large.txt"
change(largep, "abcd\n")
local largebuf = open(largep)
H.view():set_point(0)
H.type("X")
H.eq(largebuf.base_text, nil, "too large to keep base text")
change(largep, "ABCD\n")
focus(true)
H.eq(largebuf:text(), "Xabcd\n", "large file is untouched on focus")
H.keys("C-x C-s")
H.eq(prompt.active(), true)
H.eq(H.minibuffer(), "File changed on disk; overwrite? (y/n): ")
H.type("n")
H.eq(echo.last, "Save cancelled")
H.eq(slurp(largep), "ABCD\n")
vars.set("revert_conflict_max_bytes", 8 * 1024 * 1024)
kill(largebuf)

os.execute("rm -rf " .. dir)
