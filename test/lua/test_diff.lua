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

local dir = os.tmpname() .. ".diff"
assert(os.execute("mkdir " .. dir) == 0)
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
  sh(string.format("touch -d '2001-01-01 00:%02d:%02d' %s", math.floor(stamp / 60), stamp % 60, path))
end
-- Background merges wait a second after the last edit: the clock can be moved on.
local real_now, later = core.sys.now, 0
core.sys.now = function() return real_now() + later end
local function focus(on)
  later = later + 2000
  local ev = ffi.new("CubEvent")
  ev.kind = core.EV.FOCUS
  ev.button = on and 1 or 0
  H.dispatch(ev)
end
local commands = require "commands"
local function resolve() commands.run("resolve_revert_conflict") end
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
-- changes that touch clash, as in diff3
for _, case in ipairs {
  { "a\nb\n", "X\na\nb\n", "A\nb\n" },
  { "a\nb\n", "A\nb\n", "a\nY\nb\n" },
  { "a\nb\n", "A\nb\n", "a\nB\n" },
  { "end\n", "end\nx = 1\n", "CHANGED\nx = 1\n" },
  { "a\nb\n", "a\nB", "a\nb\nc\n" },
} do
  p, c = diff.merge(case[1], case[2], case[3])
  H.eq(c, 1, "touching changes clash: " .. case[2])
end
p, c = diff.merge("a\nb\nc\n", "a\nX\nb\nc\n", "a\nb\nc\nY\n")
H.eq(c, 0); H.eq(joined_text(p), "a\nX\nb\nc\nY\n", "one unchanged line between is enough")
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
-- against git merge-file: repetitive lines, fixed seed
---------------------------------------------------------------------------

if os.execute("git --version >/dev/null 2>&1") ~= 0 then
  io.write("SKIP test_diff: git not found, merges not compared with git merge-file\n")
else
  math.randomseed(1224)
  local letters = { "a\n", "b\n", "c\n", "\n", "}\n" }
  local function put(name, text) spit(dir .. "/git-" .. name, text) end
  for trial = 1, 250 do
    local k = math.random(2, #letters)
    local base = {}
    for i = 1, math.random(0, trial % 10 == 0 and 200 or 14) do base[i] = letters[math.random(k)] end
    local function mutate()
      local t = {}
      for i = 1, #base do t[i] = base[i] end
      for _ = 1, math.random(1, 3) do
        local at, kind = math.random(1, #t + 1), math.random(3)
        if kind ~= 1 then for _ = 1, math.random(1, 3) do table.remove(t, at) end end
        if kind ~= 2 then for _ = 1, math.random(1, 3) do table.insert(t, at, letters[math.random(k)]) end end
      end
      local text = table.concat(t)
      if math.random(10) == 1 then text = text:gsub("\n$", "") end
      return text
    end
    local b, o, t = table.concat(base), mutate(), mutate()
    put("b", b); put("o", o); put("t", t)
    local pipe = io.popen("cd " .. dir .. " && git merge-file -p --diff3 git-o git-b git-t; echo \"#$?\"")
    local out = pipe:read("*a")
    pipe:close()
    local git, status = out:match("^(.*)#(%d+)\n$")
    local p, c = diff.merge(b, o, t)
    local what = string.format("trial %d b=%q o=%q t=%q", trial, b, o, t)
    if tonumber(status) > 0 then
      H.ok(c > 0, "git reports a conflict: " .. what)
    elseif c == 0 then
      H.eq(joined_text(p), git, what)
    end
  end
end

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

-- the highlighted text of a view buffer
local decor = require "decor"
local function marked(b)
  local span = decor.spans(b, "revert_conflict")[1]
  return b:read(span.start, span.finish - span.start)
end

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
resolve()
H.eq(require("commands").busy(), true, "clash view waits for keys")
H.eq(#window.list(), 2, "two side-by-side windows")
H.eq(window.list()[1].view.buf.name, "*Conflict: yours*")
H.eq(window.list()[2].view.buf.name, "*Conflict: disk*")
H.ok(window.list()[1].view.buf:text():find("     1  Oa\n", 1, true), "yours on the left")
H.ok(window.list()[2].view.buf:text():find("     1  D1\n", 1, true), "disk on the right")
H.eq(echo.last:find("Conflict 1/3", 1, true) ~= nil, true, "first clash named")
H.keys("y")
H.keys("n")
H.eq(marked(window.list()[1].view.buf), "     3  Oc\n")
H.eq(marked(window.list()[2].view.buf), "     3  D3\n")
H.keys("t")
H.keys("n")
H.eq(marked(window.list()[1].view.buf), "     5  Oe\n")
H.eq(marked(window.list()[2].view.buf), "     5  D5\n")
H.keys("b")
H.keys("p")
H.eq(marked(window.list()[1].view.buf), "     3  Oc\n", "previous goes back")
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
resolve()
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
resolve()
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
resolve()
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
change(tp, "a\nb\nC\nd\n")
focus(true)
H.eq(tbuf:text(), "Xa\nb\nC\nd\n")
H.eq(echo.last, "Merged 1 change from disk")
change(tp, "a\nb\nC\nD\n")
focus(true)
H.eq(tbuf:text(), "Xa\nb\nC\nD\n")
H.eq(echo.last, "Merged 1 change from disk")
H.ok(tbuf:is_dirty())
kill(tbuf)

-- CRLF buffers stay CRLF, and final-newline settings apply on save after a merge
local crp = dir .. "/crlf.txt"
change(crp, "a\r\nb\r\nc\r\n")
local crbuf = open(crp)
H.ok(core.buf.crlf(crbuf.id))
H.view():set_point(0)
H.type("X")
change(crp, "a\r\nb\r\nC\r\n")
focus(true)
H.eq(crbuf:text(), "Xa\nb\nC\n")
H.keys("C-x C-s")
H.eq(slurp(crp), "Xa\r\nb\r\nC\r\n")
kill(crbuf)

local nlp = dir .. "/finalnl.txt"
change(nlp, "a\nb\nc")
local nlbuf = open(nlp)
H.view():set_point(0)
H.type("X")
config.ensure_final_newline = true
change(nlp, "a\nb\nC")
focus(true)
H.eq(nlbuf:text(), "Xa\nb\nC")
H.keys("C-x C-s")
H.eq(slurp(nlp), "Xa\nb\nC\n")
config.ensure_final_newline = false
kill(nlbuf)

-- files above revert_conflict_max_bytes keep the old ask-on-save behaviour
vars.set("revert_conflict_max_bytes", 4)
local largep = dir .. "/large.txt"
change(largep, "abcd\n")
local largebuf = open(largep)
H.view():set_point(0)
H.type("X")
H.eq(largebuf.base_text, false, "too large to keep base text")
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

---------------------------------------------------------------------------
-- review 1: a background check never opens the view and waits for a pause
---------------------------------------------------------------------------

local function reset()
  for _, b in ipairs(buffer.list()) do
    if b.path or b.name:find("Conflict", 1, true) then buffer.kill(b) end
  end
  window.delete_others()
  echo.show("")
end
local function busy() return commands.busy() end
local function mode_right()
  window.sync_all()
  return select(2, H.mode_line())
end
-- Opens `name` holding `text`, then types `typed` at `pos`.
local function edited(name, text, typed, pos)
  reset()
  local path = dir .. "/" .. name
  change(path, text)
  local b = open(path)
  H.view():set_point(pos or 0)
  H.type(typed)
  return b, path
end
local function focus_now()
  local ev = ffi.new("CubEvent")
  ev.kind = core.EV.FOCUS
  ev.button = 1
  H.dispatch(ev)
end

local b1, p1 = edited("r1", "one\ntwo\n", "X")
change(p1, "ONE\ntwo\n")
focus(true)
H.eq(busy(), false, "no view opens by itself")
H.eq(#window.list(), 1)
H.eq(b1:text(), "Xone\ntwo\n", "a clash changes nothing")
H.eq(echo.last, "r1 changed on disk and clashes with your changes; M-x resolve_revert_conflict, or save")
H.ok(mode_right():find("Disk-changed", 1, true), "state in the mode line")
echo.show("")
focus(true)
H.eq(echo.last, "", "one message per version on disk")
H.type("tf")
H.eq(b1:text(), "Xtfone\ntwo\n", "keys typed afterwards go into the buffer")
change(p1, "UNO\ntwo\n")
focus(true)
H.ok(echo.last:find("clashes", 1, true), "a new version is reported again")
change(p1, "EINS\ntwo\n")
resolve()
H.eq(marked(window.list()[1].view.buf), "     1  Xtfone\n", "the view takes the present buffer")
H.eq(marked(window.list()[2].view.buf), "     1  EINS\n", "and the present disk")
H.keys("t")
H.keys("f")
H.eq(b1:text(), "EINS\ntwo\n")
H.ok(not mode_right():find("Disk-changed", 1, true))

local b2, p2 = edited("r2", "a\nb\nc\n", "X")
change(p2, "a\nb\nC\n")
focus_now()
H.eq(b2:text(), "Xa\nb\nc\n", "not within a second of an edit")
later = later + 1500
focus_now()
H.eq(b2:text(), "Xa\nb\nC\n")

local b3, p3 = edited("r3", "a\nb\nc\n", "X")
H.keys("C-x (")
change(p3, "a\nb\nC\n")
focus(true)
H.eq(b3:text(), "Xa\nb\nc\n", "not while a macro is being defined")
H.keys("C-x )")
focus(true)
H.eq(b3:text(), "Xa\nb\nC\n")

vars.set("revert_conflict", "diff")
local b4, p4 = edited("r4", "a\nb\nc\n", "X")
change(p4, "a\nb\nC\n")
focus(true)
H.eq(busy(), false, "diff mode does not open the view either")
H.eq(b4:text(), "Xa\nb\nc\n")
H.eq(echo.last, "r4 changed on disk; M-x resolve_revert_conflict, or save")
vars.set("revert_conflict", "merge")

---------------------------------------------------------------------------
-- review 2: after a merge or reload no older state counts as saved
---------------------------------------------------------------------------

local undo = require "undo"
local function undo_step()
  H.keys("C-g")
  H.keys("C-/")
end

local m1, q1 = edited("m1", "a\nb\nc\n", "X")
change(q1, "a\nb\nC\n")
focus(true)
undo_step()
undo_step()
H.eq(m1:text(), "a\nb\nc\n")
H.ok(m1:is_dirty(), "the text from before the merge is not what the file holds")
H.keys("C-?")
H.keys("C-?")
H.eq(m1:text(), "Xa\nb\nC\n")
H.ok(m1:is_dirty())
H.keys("C-x C-s")
H.ok(not m1:is_dirty())
H.eq(m1.base_text, nil)
undo_step()
H.ok(m1:is_dirty(), "undo past the save")

-- save, then undo: the saved text is the base again
local m2, q2 = edited("m2", "a\nb\nc\n", "X")
H.keys("C-x C-s")
undo_step()
H.eq(m2:text(), "a\nb\nc\n")
H.eq(m2.base_text, "Xa\nb\nc\n")
change(q2, "Xa\nb\nC\n")
focus(true)
H.eq(m2:text(), "a\nb\nC\n", "merged with the undo kept")

-- undo to clean and redo again
local m3, q3 = edited("m3", "a\nb\nc\n", "X")
undo_step()
H.ok(not m3:is_dirty())
H.eq(m3.base_text, nil, "no copy of an unmodified buffer")
H.keys("C-?")
H.eq(m3.base_text, "a\nb\nc\n")
change(q3, "a\nb\nC\n")
focus(true)
H.eq(m3:text(), "Xa\nb\nC\n")

-- reload, undo it, then the file changes again
reset()
local q4 = dir .. "/m4"
change(q4, "a\nb\nc\n")
local m4 = open(q4)
change(q4, "A\nb\nc\n")
focus(true)
H.eq(m4:text(), "A\nb\nc\n")
undo_step()
H.ok(m4:is_dirty())
H.eq(m4.base_text, "a\nb\nc\n", "the undone version is unseen")
change(q4, "A\nb\nC\n")
focus(true)
H.eq(m4:text(), "A\nb\nC\n", "a new version merges with everything not seen")

-- a merge that ends in the disk's text is clean
local m5, q5 = edited("m5", "a\nb\n", "X")
change(q5, "Xa\nb\nc\n")
focus(true)
H.eq(m5:text(), "Xa\nb\nc\n")
H.ok(not m5:is_dirty())
H.eq(m5.base_text, nil)
undo_step()
H.ok(m5:is_dirty())

---------------------------------------------------------------------------
-- review 3: lines are not glued where a side has no final newline
---------------------------------------------------------------------------

local n1, r1 = edited("n1", "a\n", "")
require("edit").replace(n1, 0, n1:len(), "ours")
change(r1, "theirs\n")
resolve()
H.keys("b")
H.keys("f")
H.eq(n1:text(), "ours\ntheirs\n")

local n2, r2 = edited("n2", "a\nb\n", "")
require("edit").replace(n2, 0, n2:len(), "a\nB")
change(r2, "a\nb\nc\n")
resolve()
H.keys("b")
H.keys("f")
H.eq(n2:text(), "a\nB\nb\nc\n", "both sides keep their lines apart")

---------------------------------------------------------------------------
-- review 4: the disk changes, vanishes or cannot be read while saving
---------------------------------------------------------------------------

local function asks_overwrite()
  H.eq(H.minibuffer(), "File changed on disk; overwrite? (y/n): ")
end

local s1, t1 = edited("s1", "one\ntwo\n", "X")
change(t1, "ONE\ntwo\n")
H.keys("C-x C-s")
change(t1, "ONE\nTWO\n")
H.keys("t")
H.keys("f")
H.eq(slurp(t1), "ONE\nTWO\n", "the later change is merged before writing")
H.ok(not s1:is_dirty())

local s2, t2 = edited("s2", "one\ntwo\n", "X")
change(t2, "ONE\ntwo\n")
H.keys("C-x C-s")
sh("rm " .. t2)
H.keys("y")
H.keys("f")
asks_overwrite()
H.type("n")
H.eq(core.file.stat(t2), nil, "nothing written")
H.ok(s2:is_dirty())

if os.getenv("USER") ~= "root" then
  local s3, t3 = edited("s3", "one\ntwo\n", "X")
  change(t3, "ONE\ntwo\n")
  sh("chmod 000 " .. t3)
  H.keys("C-x C-s")
  asks_overwrite()
  H.type("n")
  sh("chmod 644 " .. t3)
  H.eq(slurp(t3), "ONE\ntwo\n")
  H.ok(s3:is_dirty())
end

---------------------------------------------------------------------------
-- review 5: the view shows the clash among its lines
---------------------------------------------------------------------------

local text = {}
for i = 1, 20 do text[i] = "line " .. i .. "\n" end
text = table.concat(text)
local v1, u1 = edited("v1", text, "X", text:find("line 10", 1, true) - 1)
change(u1, "top\n" .. text:gsub("line 10\n", "disk 10\n"))
resolve()
local left, right = window.list()[1].view, window.list()[2].view
H.eq(left.buf:text(), "     7  line 7\n     8  line 8\n     9  line 9\n    10  Xline 10\n"
  .. "    11  line 11\n    12  line 12\n    13  line 13\n")
H.eq(right.buf:text(), "     8  line 7\n     9  line 8\n    10  line 9\n    11  disk 10\n"
  .. "    12  line 11\n    13  line 12\n    14  line 13\n")
H.eq(marked(left.buf), "    10  Xline 10\n")
H.eq(marked(right.buf), "    11  disk 10\n")
H.eq(left.scroll_line, 0)
H.eq(right.scroll_line, 0)
H.ok(echo.last:find("line 10", 1, true), echo.last)
H.keys("c")

-- near the top of one file only, the clashes still start on the same row
local v2, u2 = edited("v2", "a\nb\n", "X")
change(u2, "A\nb\n")
resolve()
H.keys("c")
change(u2, "n1\nn2\na\nb\n")
require("edit").replace(v2, 0, v2:len(), "m1\nm2\na\nb\n")
resolve()
left, right = window.list()[1].view, window.list()[2].view
H.eq(left.buf:byte_to_line(decor.spans(left.buf, "revert_conflict")[1].start),
  right.buf:byte_to_line(decor.spans(right.buf, "revert_conflict")[1].start))
H.keys("c")

---------------------------------------------------------------------------
-- review 6: every way out restores the windows and ends the session
---------------------------------------------------------------------------

local w1, x1 = edited("w1", "one\ntwo\n", "X")
change(x1, "ONE\ntwo\n")
local function view_opens()
  window.delete_others()
  window.set_buffer(window.current(), w1)
  resolve()
  H.eq(busy(), true, "the view opens")
  H.eq(#window.list(), 2)
end
local function gone(what)
  H.eq(busy(), false, what .. " ends the view")
  H.eq(#window.list(), 1, what .. " restores the windows")
  H.eq(window.current().view.buf, w1, what)
  H.eq(w1:text(), "Xone\ntwo\n", what)
  for _, b in ipairs(buffer.list()) do H.ok(not b.name:find("Conflict", 1, true), what) end
end
for _, keys in ipairs { "c", "C-g" } do
  view_opens()
  H.keys(keys)
  gone(keys)
end
view_opens()
H.keys("C-x 0")
gone("deleting a window")
view_opens()
H.keys("C-x 1")
gone("deleting the other window")
view_opens()
buffer.kill(window.list()[2].view.buf)
H.keys("right")
gone("killing a view buffer")
view_opens()
window.set_buffer(window.current(), buffer.get_or_create("elsewhere"))
H.keys("right")
gone("showing another buffer")

local real_set = decor.set
view_opens()
decor.set = function() error("boom", 0) end
H.keys("n")
decor.set = real_set
gone("an error in a command of the view")
view_opens()
H.keys("y")
local edit = require "edit"
local real_replace = edit.replace
edit.replace = function(b, ...)
  if b == w1 then error("boom", 0) end
  return real_replace(b, ...)
end
H.keys("f")
edit.replace = real_replace
gone("an error while applying")
decor.set = function() error("boom", 0) end
window.set_buffer(window.current(), w1)
resolve()
decor.set = real_set
gone("an error while opening")

---------------------------------------------------------------------------
-- line endings changed on disk
---------------------------------------------------------------------------

reset()
-- Edits line one of `from`, lets the disk become `to`, saves; returns buffer and bytes.
local function endings(name, from, to)
  local b, path = edited(name, from, "X")
  change(path, to)
  focus(true)
  local said = echo.last
  H.keys("C-x C-s")
  H.eq(prompt.active(), false, name)
  H.eq(busy(), false, name)
  return slurp(path), said, b, path
end
local function says(said, ending, name)
  H.ok(said:find("; line endings are now " .. ending, 1, true), name .. ": " .. said)
end

local bytes, said = endings("e1", "a\nb\n", "a\r\nb\r\n")
H.eq(bytes, "Xa\r\nb\r\n", "LF -> CRLF")
says(said, "CRLF", "e1")
bytes, said = endings("e2", "a\r\nb\r\n", "a\nb\n")
H.eq(bytes, "Xa\nb\n", "CRLF -> LF")
says(said, "LF", "e2")
bytes, said = endings("e3", "a\nb\nc\n", "a\r\nb\r\nC\r\n")
H.eq(bytes, "Xa\r\nb\r\nC\r\n", "endings together with a change")
says(said, "CRLF", "e3")
-- CRLF buffer, the disk turns mixed: the bytes a fresh read would keep, never \r\r\n
bytes, said = endings("e4", "a\r\nb\r\n", "a\r\nb\r\nc\n")
H.eq(bytes, "Xa\r\nb\r\nc\n", "CRLF -> mixed")
says(said, "mixed", "e4")
bytes = endings("e5", "a\r\nb\r\nc\r\n", "a\r\nb\r\nc\nd\r\n")
H.eq(bytes, "Xa\r\nb\r\nc\nd\r\n", "one LF line among CRLF")
bytes = endings("e6", "a\nb\nc\n", "a\nb\nc\r\n")
H.eq(bytes, "Xa\nb\nc\r\n", "LF -> mixed")
bytes, said = endings("e7", "a\r\nb\r\nc\n", "a\r\nb\r\nc\r\n")
H.eq(bytes, "Xa\r\nb\r\nc\r\n", "mixed -> CRLF")
says(said, "CRLF", "e7")
bytes = endings("e8", "a\nb\nc\r\n", "a\nb\nc\n")
H.eq(bytes, "Xa\nb\nc\n", "mixed -> LF")

-- a clash on a line that also changed its ending
local b, path = edited("e9", "a\r\nb\r\n", "X")
change(path, "A\r\nb\n")
H.keys("C-x C-s")
H.keys("t")
H.keys("f")
H.eq(slurp(path), "A\r\nb\n")

-- only the endings changed, and the merge is one undo step that takes them back
b, path = edited("e10", "a\r\nb\r\n", "X")
change(path, "a\r\nb\r\nc\n")
focus(true)
undo_step()
H.eq(b:text(), "Xa\nb\n")
H.ok(core.buf.crlf(b.id), "undo restores CRLF")
H.keys("C-?")
H.ok(not core.buf.crlf(b.id))
H.keys("C-x C-s")
H.eq(slurp(path), "Xa\r\nb\r\nc\n")

b, path = edited("e11", "a\nb\n", "X")
change(path, "a\r\nb\r\n")
focus(true)
H.eq(echo.last, "Merged 0 changes from disk; line endings are now CRLF")
H.ok(b:is_dirty())
H.keys("C-x C-s")
H.eq(slurp(path), "Xa\r\nb\r\n")

-- a reload that changes the endings can be undone with them
reset()
path = dir .. "/e12"
change(path, "a\r\nb\r\n")
b = open(path)
change(path, "a\r\nb\n")
focus(true)
undo_step()
H.ok(core.buf.crlf(b.id), "the undo takes the endings back")
vars.set("revert_conflict", "ask")
H.keys("C-x C-s")
H.type("y")
H.eq(slurp(path), "a\r\nb\r\n")
vars.set("revert_conflict", "merge")

---------------------------------------------------------------------------
-- an undone merge leaves the disk's changes unseen until redone
---------------------------------------------------------------------------

reset()
local text9 = "a\nb\nc\nd\ne\n"
-- Line 1 typed into, line 3 then changed on disk and merged by the background check.
local function merged_then_undone(name)
  local b, path = edited(name, text9, "X")
  change(path, (text9:gsub("c\n", "C\n")))
  focus(true)
  H.eq(b:text(), "Xa\nb\nC\nd\ne\n")
  undo_step()
  H.eq(b:text(), "Xa\nb\nc\nd\ne\n", name)
  H.eq((b:disk_state()), "changed", name .. ": the disk's version counts as unseen")
  return b, path
end

local g1, h1 = merged_then_undone("g1")
focus(true)
H.eq(g1:text(), "Xa\nb\nc\nd\ne\n", "the background check does not merge it again")
H.ok(mode_right():find("Disk-changed", 1, true))
H.keys("C-x C-s")
H.eq(slurp(h1), "Xa\nb\nC\nd\ne\n", "save merges the disk's change back in")

-- redo ends the state
local g2, h2 = merged_then_undone("g2")
H.keys("C-?")
H.eq((g2:disk_state()), "same")
H.ok(not mode_right():find("Disk-changed", 1, true))
H.eq(g2.base_text, "a\nb\nC\nd\ne\n")
change(h2, (text9:gsub("c\n", "C\n"):gsub("e\n", "E\n")))
focus(true)
H.eq(g2:text(), "Xa\nb\nC\nd\nE\n", "and later changes merge against it")

-- ask mode asks
local g3, h3 = merged_then_undone("g3")
vars.set("revert_conflict", "ask")
H.keys("C-x C-s")
H.eq(H.minibuffer(), "File changed on disk; overwrite? (y/n): ")
H.type("n")
H.eq(slurp(h3), "a\nb\nC\nd\ne\n")
vars.set("revert_conflict", "merge")

-- two merges, both undone, then one redone
local g4, h4 = edited("g4", text9, "X")
change(h4, (text9:gsub("c\n", "C\n")))
focus(true)
change(h4, (text9:gsub("c\n", "C\n"):gsub("e\n", "E\n")))
focus(true)
undo_step()
undo_step()
H.eq(g4:text(), "Xa\nb\nc\nd\ne\n")
H.eq(g4.base_text, text9, "both disk versions are unseen")
H.keys("C-?")
H.eq(g4.base_text, "a\nb\nC\nd\ne\n")
H.eq((g4:disk_state()), "changed", "the second one still is")
H.keys("C-x C-s")
H.eq(slurp(h4), "Xa\nb\nC\nd\nE\n")

-- an auto-revert of an unmodified buffer, undone
reset()
local h5 = dir .. "/g5"
change(h5, text9)
local g5 = open(h5)
change(h5, (text9:gsub("c\n", "C\n")))
focus(true)
undo_step()
H.eq(g5:text(), text9)
H.eq((g5:disk_state()), "changed")
H.keys("C-?")
H.eq((g5:disk_state()), "same")
H.ok(not g5:is_dirty())
undo_step()
H.keys("C-x C-s")
H.eq(slurp(h5), "a\nb\nC\nd\ne\n", "saving brings the change back, not the old text")

-- saved after the merge: undoing past the save is an ordinary undo
local g6, h6 = edited("g6", text9, "X")
change(h6, (text9:gsub("c\n", "C\n")))
focus(true)
H.keys("C-x C-s")
undo_step()
H.eq((g6:disk_state()), "same")
H.keys("C-x C-s")
H.eq(slurp(h6), "Xa\nb\nc\nd\ne\n")
H.eq(prompt.active(), false)

-- undo in a region that takes back merged lines: the next save asks
local g7, h7 = edited("g7", text9, "X")
change(h7, (text9:gsub("c\n", "C\n")))
focus(true)
H.view():set_point(g7:line_to_byte(2))
H.view():set_mark(g7:line_to_byte(3), true)
H.keys("C-/")
H.eq(g7:text(), "Xa\nb\nc\nd\ne\n")
H.keys("C-x C-s")
H.eq(H.minibuffer(), "File changed on disk; overwrite? (y/n): ")
H.type("n")

---------------------------------------------------------------------------
-- big files are reported, not reloaded or merged by themselves
---------------------------------------------------------------------------

reset()
local timer = require "timer"
local many = string.rep("line\n", 4100) -- more than the background merges
local b10, h10 = edited("big-merge", many, "X")
change(h10, many .. "tail\n")
focus(true)
H.eq(b10:text(), "X" .. many, "too many lines to merge in the background")
H.eq(echo.last, "big-merge changed on disk; M-x resolve_revert_conflict, or save")
H.ok(mode_right():find("Disk-changed", 1, true))
resolve()
H.eq(b10:text(), "X" .. many .. "tail\n", "merged on demand")

reset()
local huge = string.rep(string.rep("x", 99) .. "\n", 11000) -- above 1 MiB
local h11 = dir .. "/big-reload"
change(h11, huge)
local b11 = open(h11)
change(h11, huge .. "tail\n")
focus(true)
H.eq(b11:len(), #huge, "too large to reload in the background")
H.eq(echo.last, "big-reload changed on disk; M-x resolve_revert_conflict")
resolve()
H.eq(b11:len(), #huge + 5)

-- several changed files: what does not fit one event follows on a timer
reset()
local part = string.rep(string.rep("x", 99) .. "\n", 7000) -- two exceed one event's work
local many_bufs = {}
for i = 1, 3 do
  local path = dir .. "/part" .. i
  change(path, part)
  many_bufs[i] = open(path)
  change(path, part .. i .. "\n")
end
local function reloaded()
  local n = 0
  for i = 1, 3 do
    if many_bufs[i]:len() > #part then n = n + 1 end
  end
  return n
end
focus(true)
H.eq(reloaded(), 1, "one per event")
for _ = 1, 2 do
  later = later + 10
  timer.fire(core.sys.now())
end
H.eq(reloaded(), 3)

os.execute("rm -rf " .. dir)
