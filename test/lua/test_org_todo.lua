-- Org todos: TODO states, parent cookies, priority, tags, schedule/deadline and dates.
jit.off()
local H = dofile("test/lua/helpers.lua")
local core = require "core"
local buffer = require "buffer"
local view = require "view"
local modes = require "modes"
local fold = require "fold"
local narrow = require "narrow"
local echo = require "echo"
local faces = require "faces"
local decor = require "decor"
local org_date = require "org_date"
local vars = require "vars"
local edit = require "edit"

local buf = H.buf()
buf.name = "test.org"

local function reset(src, point_line, point_col)
  H.set_text(src, 0)
  modes.set_major(buf, "org-mode")
  fold.open_all(view.current())
  if point_line then
    local ls = buf:line_to_byte(point_line)
    local le = select(2, buf:line_bounds(point_line))
    view.current():set_point(math.min(ls + (point_col or 0), le))
  end
end

local function undo_restores(before, msg)
  H.keys("C-/")
  H.eq(H.text(), before, (msg or "undo") .. ": undo restores exactly")
end

-- The tests of states and cookies leave out the done time; it has its own below.
vars.set("org_log_done", false)

-- TODO cycle: none -> TODO -> DONE -> none, with other words untouched.
reset("* A\n", 0)
H.keys("C-c C-t")
H.eq(H.text(), "* TODO A\n", "none -> TODO")
H.keys("C-c C-t")
H.eq(H.text(), "* DONE A\n", "TODO -> DONE")
H.keys("C-c C-t")
H.eq(H.text(), "* A\n", "DONE -> none")

reset("* A\n", 0)
local before = H.text()
H.keys("C-c C-t")
undo_restores(before, "todo change")

reset("** WAIT NEXT\n", 0)
H.keys("C-c C-t")
H.eq(H.text(), "** TODO WAIT NEXT\n", "unknown state word stays title text")

-- Heading without title and file without final newline.
reset("* ", 0)
H.keys("C-c C-t")
H.eq(H.text(), "* TODO ", "heading without title gets TODO")
reset("* TODO", 0)
H.keys("C-c C-t")
H.eq(H.text(), "* DONE ", "heading without title and no final newline")

-- Parent statistics cookies update with child headings, counts and percent, same undo step.
reset("* P [0/2]\n** TODO A\n** B\n", 1)
before = H.text()
H.keys("C-c C-t")
H.eq(H.text(), "* P [1/1]\n** DONE A\n** B\n", "parent count cookie")
undo_restores(before, "parent cookie undo")

reset("* P [0%]\n** TODO A\n** B\n", 1)
H.keys("C-c C-t")
H.eq(H.text(), "* P [100%]\n** DONE A\n** B\n", "parent percent cookie")

reset("* P [0/2]\n** TODO A\n** DONE B\n", 1)
H.keys("C-c C-t")
H.eq(H.text(), "* P [2/2]\n** DONE A\n** DONE B\n", "second child done")

reset("* P [0/2]\n** DONE A\n** B\n", 1)
H.keys("C-c C-t")
H.eq(H.text(), "* P [0/0]\n** A\n** B\n", "done -> none removes from total")

-- Tags in any script; headings with tags and no title.
reset("* A  :é:日本:\n", 0)
H.keys("C-c C-q C-a C-k enter")
H.eq(H.text(), "* A\n", "tags outside ASCII are cleared")
reset("*  :x:\n", 0)
before = H.text()
H.keys("C-c C-t")
H.eq(H.text(), "* TODO" .. string.rep(" ", 68) .. ":x:\n", "a heading with only tags gets TODO")
undo_restores(before, "TODO before tags")
H.keys("C-c C-q C-a C-k enter")
H.eq(H.text(), "* \n", "clearing its tags leaves a heading")
reset("* P [0/1]  :é:\n** TODO A\n", 1)
H.keys("C-c C-t")
H.eq(H.text(), "* P [1/1]" .. string.rep(" ", 65) .. ":é:\n** DONE A\n", "tags of the parent aligned again")

reset("* TODO 会議 東京:大阪:\n", 0)
H.keys("C-c C-t")
H.eq(H.text(), "* DONE 会議 東京:大阪:\n", "tags need a space before them")
H.keys("C-c C-q enter")
H.eq(H.text(), "* DONE 会議 東京:大阪:\n", "and are not offered for editing without one")
reset("* TODO A\n[[https://x.y][<2027-01-05 Tue +1w>]]\n", 0)
H.keys("C-c C-t")
H.eq(H.text(), "* DONE A\n[[https://x.y][<2027-01-05 Tue +1w>]]\n", "a date in a link does not repeat")

-- States of the file's own.
reset("#+TODO: NEXT WAIT | FIN\n* NEXT Call\n* Plain\n", 1)
H.keys("C-c C-t")
H.eq(H.text(), "#+TODO: NEXT WAIT | FIN\n* WAIT Call\n* Plain\n", "the next one of its line")
H.keys("C-c , a")
H.eq(H.text(), "#+TODO: NEXT WAIT | FIN\n* WAIT [#A] Call\n* Plain\n", "priority goes after an own state")
reset("#+TODO: TODO WAIT | DONE\n* TODO Call\n", 1)
H.keys("C-c C-t")
H.eq(H.text(), "#+TODO: TODO WAIT | DONE\n* WAIT Call\n", "beside TODO and DONE")

-- With keys: one key chooses; those without get a free letter; C-g changes nothing.
reset("#+TODO: TODO(t) NEXT WAIT(W@/!) | DONE(d!)\n* TODO Call\n", 1)
H.keys("C-c C-t")
H.eq(require("prompt").active(), true, "asks first")
H.keys("S-w")
H.ok(H.text():find("* WAIT Call\n", 1, true), H.text())
H.keys("C-c C-t n")
H.ok(H.text():find("* NEXT Call\n", 1, true), H.text())
H.keys("C-c C-t C-g")
H.ok(H.text():find("* NEXT Call\n", 1, true), "cancelled")
H.keys("C-c C-t d")
H.ok(H.text():find("* DONE Call\n", 1, true), H.text())
H.keys("C-c C-t space")
H.ok(H.text():find("\n* Call\n$"), H.text())
-- C-u asks also where no keys are given.
reset("* Call\n", 0)
H.keys("C-u C-c C-t d")
H.ok(H.text():find("* DONE Call\n", 1, true), H.text())
-- A line of words added while editing counts at once.
reset("* TODO Call\n", 0)
edit.insert(buf, 0, "#+TODO: TODO LATER | DONE\n")
view.current():set_point(buf:len() - 1)
H.keys("C-c C-t")
H.ok(H.text():find("* LATER Call\n", 1, true), H.text())

-- Moving a stamp by its repeater, at a fixed time.
do
  local now = { year = 2026, month = 12, day = 24, hour = 13, min = 45 }
  local function moved(stamp, want)
    local got, err = org_date.repeat_stamp(stamp, now)
    H.eq(got or err, want, "repeat " .. stamp)
  end
  moved("<2026-12-01 Tue +1w>", "<2026-12-08 Tue +1w>")
  moved("<2026-12-01 Tue ++1w>", "<2026-12-29 Tue ++1w>")
  moved("<2026-12-24 Thu ++1d>", "<2026-12-25 Fri ++1d>")
  moved("<2027-02-01 Mon ++1d>", "<2027-02-02 Tue ++1d>")
  moved("<2026-12-01 Tue .+1w>", "<2026-12-31 Thu .+1w>")
  moved("<2026-12-01 .+1w>", "<2026-12-31 Thu .+1w>")
  moved("<2027-01-31 Sun +1m>", "<2027-03-03 Wed +1m>")
  moved("<2028-02-29 Tue +1y>", "<2029-03-01 Thu +1y>")
  moved("<2026-12-31 Thu 23:30-23:50 +1h>", "<2027-01-01 Fri 00:30-00:50 +1h>")
  moved("<2026-12-24 Thu 13:45 ++1h>", "<2026-12-24 Thu 14:45 ++1h>")
  moved("<2026-12-24 Thu 9:00-9:30 +1h>", "<2026-12-24 Thu 10:00-10:30 +1h>")
  moved("<2026-12-01 Tue 09:00 .+2h>", "<2026-12-24 Thu 15:45 .+2h>")
  moved("<2026-12-01 Tue 09:00 +1w -3d>", "<2026-12-08 Tue 09:00 +1w -3d>")
  moved("<2026-12-01 Tue +1w --3d>", "<2026-12-08 Tue +1w>")
  moved("<2026-12-01 Tue +1h>", "Cannot repeat by hours without a time: <2026-12-01 Tue +1h>")
  local huge = "<2026-12-01 Tue +" .. string.rep("9", 400) .. "d>"
  moved(huge, "Date out of range: " .. huge)
  moved("<2026-02-31 Tue +1d>", "Invalid date in <2026-02-31 Tue +1d>")
end

-- Marking a repeating heading done moves its dates and leaves it open, in one undo step.
reset("* P [0/1]\n** TODO A  :x:\nSCHEDULED: <2027-01-05 Tue +1w -3d>\nMeet <2027-01-06 Wed +1m>\n"
  .. "# <2027-01-06 Wed +1m>\n** B\n", 3, 2)
before = H.text()
H.keys("C-c C-t")
H.eq(H.text(), "* P [0/1]\n** TODO A" .. string.rep(" ", 65) .. ":x:\nSCHEDULED: <2027-01-12 Tue +1w -3d>\n"
  .. "Meet <2027-02-06 Sat +1m>\n# <2027-01-06 Wed +1m>\n** B\n", "repeating heading moves on")
H.eq(buf:byte_to_line(view.current():point()), 3, "point stays on its line")
H.ok(H.echo():find("<2027-01-12 Tue +1w -3d>", 1, true), "echo names the next date")
undo_restores(before, "repeat")
reset("* TODO A\nSCHEDULED: <2027-01-05 Tue +1w>\nMeet <2027-01-06 Wed +1h>\n", 0)
before = H.text()
H.keys("C-c C-t")
H.eq(H.text(), before, "one date that cannot move stops the whole change")
H.ok(H.echo():find("without a time", 1, true), "and says why")
reset("* TODO A\nDEADLINE: <2027-01-05 Tue +1w> SCHEDULED: <2027-01-02 Sat>\n", 0)
H.keys("C-c C-t")
H.eq(H.text(), "* TODO A\nDEADLINE: <2027-01-12 Tue +1w>\n", "a plain scheduled date ends with the repetition")

reset("* TODO A\nSCHEDULED: <2027-01-05 Tue +0d>\nMeet <2027-01-06 Wed +1w>\n", 0)
H.keys("C-c C-t")
H.eq(H.text(), "* DONE A\nSCHEDULED: <2027-01-05 Tue +0d>\nMeet <2027-01-06 Wed +1w>\n", "+0d first: done for good")

-- CLOSED: written when done, removed when opened again.
do
  vars.set("org_log_done", true)
  local real_date = os.date
  os.date = function(fmt, t) return real_date(fmt, t or os.time({ year = 2026, month = 12, day = 24, hour = 9, min = 5 })) end
  local ok, err = pcall(function()
    reset("* TODO A\nbody\n", 1, 2)
    before = H.text()
    H.keys("C-c C-t")
    H.eq(H.text(), "* DONE A\nCLOSED: [2026-12-24 Thu 09:05]\nbody\n", "done time on a new line")
    H.eq(buf:byte_to_line(view.current():point()), 2, "point moves with its line")
    undo_restores(before, "done time")
    view.current():set_point(buf:line_to_byte(1))
    H.keys("C-c C-t C-c C-t")
    H.eq(H.text(), "* A\nbody\n", "opening again removes the line")
    H.eq(buf:byte_to_line(view.current():point()), 1, "point back on its line")
    reset("* TODO A\n  DEADLINE: <2027-01-05 Tue> CLOSED: [2020-01-01 Wed 10:00]\n", 0)
    H.keys("C-c C-t")
    H.eq(H.text(), "* DONE A\n  CLOSED: [2026-12-24 Thu 09:05] DEADLINE: <2027-01-05 Tue>\n", "beside a deadline")
    H.keys("C-c C-t")
    H.eq(H.text(), "* A\n  DEADLINE: <2027-01-05 Tue>\n", "only the done time goes")
    reset("* TODO A\n  CLOSED: [2020-01-01 Wed 10:00]\n", 0)
    H.keys("C-c C-t")
    H.eq(H.text(), "* DONE A\n  CLOSED: [2026-12-24 Thu 09:05]\n", "replaced alone, indentation kept")
    reset("* TODO A", 0)
    H.keys("C-c C-t")
    H.eq(H.text(), "* DONE A\nCLOSED: [2026-12-24 Thu 09:05]", "without a final newline")
    reset("* TODO A\nSCHEDULED: <2027-01-05 Tue +1w>\n", 0)
    H.keys("C-c C-t")
    H.eq(H.text(), "* TODO A\nSCHEDULED: <2027-01-12 Tue +1w>\n", "a repeating heading gets no done time")
  end)
  os.date = real_date
  vars.set("org_log_done", false)
  if not ok then error(err, 0) end
end

-- Editing a date keeps its repeater.
reset("* A\nSCHEDULED: <2027-01-05 Tue +1w -3d>\n", 0)
H.keys("C-c C-s C-a C-k")
H.type("2027-02-03")
H.keys("enter")
H.eq(H.text(), "* A\nSCHEDULED: <2027-02-03 Wed +1w -3d>\n", "edit keeps repeater and warning")

-- Priority: set, replace, remove, tags realigned, prompt is single-key.
reset("* A\n", 0)
H.keys("C-c ,")
H.type("A")
H.eq(H.text(), "* [#A] A\n", "priority set A")
reset("* TODO [#B] A :x:\n", 0)
before = H.text()
H.keys("C-c ,")
H.type("A")
H.eq(H.text(), "* TODO [#A] A" .. string.rep(" ", 61) .. ":x:\n", "priority replace aligns tags")
undo_restores(before, "priority undo")
H.keys("C-c ,")
H.type(" ")
H.eq(H.text(), "* TODO A" .. string.rep(" ", 66) .. ":x:\n", "priority removed keeps aligned tags")
reset("* A\n", 0)
H.keys("C-c ,")
H.type(" ")
H.set_text("* :x:\n", 0)
H.keys("C-c ,")
H.type("A")
H.ok(H.text():find("^%* %[#A%] +:x:\n$"), "a heading with tags only stays a heading")
H.keys("C-/")
H.eq(H.text(), "* :x:\n", "priority on tags only undone")
H.set_text("* A\n", 0)
H.keys("C-c ,")
H.keys("space")
H.ok(H.echo():find("No priority", 1, true), "removing absent priority says why")
H.eq(H.text(), "* A\n", "absent priority unchanged")

-- Tags with completion from headings and #+TAGS, alignment, multibyte.
reset("#+TAGS: work(home) urgent\n* A :alpha:\n* B\n", 1)
H.keys("C-c C-q")
H.ok(H.completions() and H.completions():find("alpha", 1, true), "tags from the file complete")
H.ok(H.completions():find("work", 1, true), "tags from #+TAGS complete")
H.ok(H.completions():find("urgent", 1, true), "all #+TAGS tags complete")
H.keys("C-a C-k")
H.type("beta:gamma")
H.keys("enter")
H.eq(H.text(), "#+TAGS: work(home) urgent\n* A" .. string.rep(" ", 77 - 3 - 12) .. ":beta:gamma:\n* B\n",
  "tags aligned to 77 and other headings untouched")
H.eq(core.text.width(buf:line_text(1)), 77, "aligned tags end at column 77")
reset("* A\n", 0)
H.keys("C-c C-q")
H.type("é:日本")
H.keys("enter")
local w = core.text.width(buf:line_text(0))
H.eq(w, 77, "multibyte tags aligned by display width")
H.eq(buf:line_text(0):match(":é:日本:$"), ":é:日本:", "multibyte tags kept byte for byte")
reset("* A :x:y:\n", 0)
H.keys("C-c C-q C-a C-k enter")
H.eq(H.text(), "* A\n", "empty tags remove them")
reset("* :x:\n", 0)
H.keys("C-c C-q C-a C-k enter")
H.eq(H.text(), "* \n", "removing tags from untitled heading keeps one space")

-- Schedule and deadline: placement, order, editing, time, no final newline, drawer.
reset("* A\nbody\n", 0)
H.keys("C-c C-s")
H.eq(H.minibuffer():find("2026%-12%-2%d"), nil)
H.type("2027-01-05")
H.ok(H.minibuffer():find("2027-01-05", 1, true), "prompt shows the resulting date")
H.keys("enter")
H.eq(H.text(), "* A\nSCHEDULED: <2027-01-05 Tue>\nbody\n", "schedule inserted under heading")
reset("* A\n:PROPERTIES:\n:X: y\n:END:\n", 0)
H.keys("C-c C-d")
H.type("2027-01-05")
H.keys("enter")
H.eq(H.text(), "* A\nDEADLINE: <2027-01-05 Tue>\n:PROPERTIES:\n:X: y\n:END:\n",
  "deadline goes before drawer")
reset("* A\nSCHEDULED: <2027-01-05 Tue>\n", 0)
before = H.text()
H.keys("C-c C-s")
H.keys("C-a C-k")
H.type("2027-01-06")
H.keys("enter")
H.eq(H.text(), "* A\nSCHEDULED: <2027-01-06 Wed>\n", "schedule edits existing")
undo_restores(before, "schedule edit undo")
reset("* A\nSCHEDULED: <2027-01-05 Tue> DEADLINE: <2027-01-06 Wed>\n", 0)
H.keys("C-c C-d")
H.keys("C-a C-k")
H.type("2027-01-07")
H.keys("enter")
H.eq(H.text(), "* A\nDEADLINE: <2027-01-07 Thu> SCHEDULED: <2027-01-05 Tue>\n",
  "edited entry goes first, others keep order")
reset("* A\n", 0)
H.keys("C-c C-s")
H.type("2027-01-05 14:30")
H.keys("enter")
H.eq(H.text(), "* A\nSCHEDULED: <2027-01-05 Tue 14:30>\n", "time included")
reset("* A\nbody", 0)
H.keys("C-c C-s")
H.type("2027-01-05")
H.keys("enter")
H.eq(H.text(), "* A\nSCHEDULED: <2027-01-05 Tue>\nbody", "no final newline stays absent")
reset("* ", 0)
H.keys("C-c C-s")
H.type("2027-01-05")
H.keys("enter")
H.eq(H.text(), "* \nSCHEDULED: <2027-01-05 Tue>", "heading without title")

-- Date prompt: formats, invalid refused, relative and leap/year dates.
-- Fixed-date parser checks for every accepted form.
local now = { year = 2026, month = 12, day = 24 }
local fixed = {
  { "2027-01-05", "2027-01-05" }, { "5", "2027-01-05" }, { "jan 5", "2027-01-05" },
  { "fri", "2026-12-25" }, { "+3d", "2026-12-27" }, { "+2w", "2027-01-07" },
  { "+1m", "2027-01-24" }, { "tomorrow", "2026-12-25" }, { "14:30", "2026-12-24" },
  { "2027-01-05 14:30", "2027-01-05" },
}
for _, case in ipairs(fixed) do
  local r, err = org_date.parse(case[1], now)
  H.ok(r, case[1] .. ": " .. tostring(err))
  H.eq(org_date.format_iso(r), case[2], "parse " .. case[1])
end
H.eq(org_date.parse("14:30", now).time, "14:30", "parse time")
H.eq(org_date.parse("2027-01-05 14:30", now).time, "14:30", "parse date and time")
-- Through the real prompt, with today's date.
for _, input in ipairs { "2027-01-05", "5", "jan 5", "fri", "+3d", "+2w", "+1m", "tomorrow", "14:30" } do
  reset("* A\n", 0)
  H.keys("C-c C-s")
  H.type(input)
  H.ok(H.minibuffer():find(org_date.format_iso(org_date.parse(input, os.date("*t"))), 1, true),
    "prompt shows resulting date for " .. input)
  H.keys("enter")
  local got = H.text():match("SCHEDULED: <(%d%d%d%d%-%d%d%-%d%d)")
  H.eq(got, org_date.format_iso(org_date.parse(input, os.date("*t"))), "prompt inserts " .. input)
end
reset("* A\n", 0)
H.keys("C-c C-s")
H.type("14:30")
H.keys("enter")
H.eq(H.text():match("SCHEDULED: <[^>]+>"), "SCHEDULED: <" .. os.date("%Y-%m-%d") .. " " ..
  org_date.day_name(tonumber(os.date("%Y")), tonumber(os.date("%m")), tonumber(os.date("%d"))) .. " 14:30>",
  "time-only prompt inserts today with time")
-- Fixed-date parser checks: leap day, year change, month end, invalid.
H.eq(org_date.format_iso(org_date.parse("2028-02-29", now)), "2028-02-29", "leap day accepted")
H.eq(org_date.format_iso(org_date.parse("+1d", { year = 2027, month = 12, day = 31 })), "2028-01-01", "year change")
H.eq(org_date.format_iso(org_date.parse("+1m", { year = 2027, month = 1, day = 31 })), "2027-03-03", "month overflow like Emacs")
local bad, why = org_date.parse("2027-02-29", now)
H.ok(bad == nil and why:find("does not exist", 1, true), "invalid date explains why")
bad, why = org_date.parse("nonsense", now)
H.ok(bad == nil and why ~= nil, "unrecognised date explains why")
reset("* A\n", 0)
H.keys("C-c C-s")
H.type("2027-02-29")
H.ok(H.minibuffer_error(), "invalid date marks the prompt")
H.keys("enter")
H.ok(H.echo():find("does not exist", 1, true), "invalid date refused with reason")
H.ok(H.minibuffer() ~= nil, "invalid date keeps the prompt open")
H.eq(buf:text(), "* A\n", "invalid date changes nothing")
H.keys("escape")
H.eq(H.minibuffer(), nil, "prompt closed")
reset("* A\n", 0)
H.keys("C-c C-s")
H.type("2028-02-29")
H.keys("enter")
H.eq(H.text(), "* A\nSCHEDULED: <2028-02-29 Tue>\n", "leap day scheduled")
reset("* A\n", 0)
H.keys("C-c C-s")
H.type("2027-12-31")
H.keys("enter")
H.eq(H.text(), "* A\nSCHEDULED: <2027-12-31 Fri>\n", "year end scheduled")

-- Read-only and narrowed buffers.
reset("* A\n", 0)
buf.read_only = true
H.keys("C-c C-t")
H.eq(H.text(), "* A\n", "read-only unchanged")
H.eq(H.echo(), "Buffer is read-only", "read-only explained")
buf.read_only = false

reset("* P [0/1]\n** A\n* Q\n", 1)
local pls = buf:line_to_byte(1)
local ple = buf:line_to_byte(2)
narrow.narrow(buf, pls, ple)
view.current():set_point(pls)
H.keys("C-c C-t")
H.eq(H.text(), "* P [0/1]\n** TODO A\n* Q\n", "narrowed heading edits inside, parent outside untouched")
narrow.widen(buf)
reset("* P [0/1]\n** A\n* Q\n", 2)
pls = buf:line_to_byte(2)
ple = buf:len()
narrow.narrow(buf, pls, ple)
view.current():set_point(pls)
H.keys("C-c C-t")
H.eq(H.text(), "* P [0/1]\n** A\n* TODO Q\n", "narrowed heading outside parent leaves parent untouched")
narrow.widen(buf)
reset("* A\n", 0)
pls = buf:line_to_byte(0)
narrow.narrow(buf, pls, pls + 1)
H.keys("C-c C-t")
H.ok(H.echo():find("narrow", 1, true), "heading outside narrowed region refused")
narrow.widen(buf)
H.eq(H.text(), "* A\n", "outside narrow unchanged")

-- Folding does not break commands and undo restores folded state's text.
reset("* A\nbody\n** B\n", 0)
local v = view.current()
fold.close(v, 0, 2)
H.keys("C-c C-t")
H.eq(H.text(), "* TODO A\nbody\n** B\n", "folded heading still gets TODO")
undo_restores("* A\nbody\n** B\n", "folded undo")

-- Faces: done heading and scheduled timestamp are highlighted in the visible range.
reset("* DONE A\n* B\nSCHEDULED: <2027-01-05 Tue>\n", 0)
v:sync()
local seen = {}
for _, sp in ipairs(decor.spans(v, "org")) do
  local rec = faces.get_by_id(sp.face)
  if rec then seen[rec.name] = true end
end
H.ok(seen.org_done_heading, "done heading face present")
H.ok(seen.org_scheduled, "scheduled timestamp face present")

-- Time ranges, typed and kept; the month beside the prompt.
do
  local popup = require "popup"
  reset("* A\n", 0)
  H.keys("C-c C-s"); H.type("2027-01-05 9:30-11:00")
  view.current():sync()
  H.eq(popup.active(), true, "month shown")
  H.keys("enter")
  H.eq(popup.active(), false, "and gone")
  H.eq(H.text(), "* A\nSCHEDULED: <2027-01-05 Tue 09:30-11:00>\n")
  H.keys("C-c C-s enter")
  H.eq(H.text(), "* A\nSCHEDULED: <2027-01-05 Tue 09:30-11:00>\n", "editing keeps the end")
  H.keys("C-c C-s S-right S-down M-S-right enter")
  H.eq(H.text(), "* A\nSCHEDULED: <2027-02-13 Sat 09:30-11:00>\n", "a day, a week, a month")
  H.keys("C-c C-s C-g")
  H.eq(popup.active(), false, "gone when cancelled")
  H.eq(H.text(), "* A\nSCHEDULED: <2027-02-13 Sat 09:30-11:00>\n")
  H.keys("C-c C-s C-a C-k"); H.type("fri 25:00-26:00"); H.keys("enter")
  H.eq(require("prompt").active(), true, "an impossible time is not taken")
  H.keys("C-g")

  -- S-arrows change the date point is on and select elsewhere.
  local v = view.current()
  v:set_point(H.text():find("<", 1, true) + 9)
  H.keys("S-right S-right")
  H.eq(H.text(), "* A\nSCHEDULED: <2027-02-15 Mon 09:30-11:00>\n")
  H.keys("C-/ C-/")
  H.eq(H.text(), "* A\nSCHEDULED: <2027-02-13 Sat 09:30-11:00>\n", "undone")
  v:set_point(0)
  H.keys("S-right S-right")
  local a, b = v:selection()
  H.eq(a .. "-" .. b, "0-2", "selects")
  local lines = org_date.month({ year = 2026, month = 2, day = 3 }, { year = 2026, month = 2, day = 28 })
  H.eq(#lines, 7, "February 2026 starts on a Sunday")
  H.eq(lines[3].text, "                   1")
  H.eq(lines[7].text, "23 24 25 26 27 28")
end

-- Types rather than steps: straight to done, on to the next only when repeated; as in Org.
do
  local types = "#+TYP_TODO: Fred Sara | Fin Canc\n"
  reset(types .. "* Fred A\n", 1)
  H.keys("C-a C-c C-t")
  H.ok(H.text():find("* Fin A", 1, true), H.text())
  reset(types .. "* Fred A\n", 1)
  H.keys("C-a C-c C-t C-c C-t")
  H.ok(H.text():find("* Canc A", 1, true), H.text())
  reset(types .. "* A\n", 1)
  H.keys("C-a C-c C-t C-c C-t")
  H.ok(H.text():find("* Sara A", 1, true), H.text())
  -- A repeating one stays with its person; REPEAT_TO_STATE comes first.
  reset(types .. "* Sara A\nSCHEDULED: <2030-01-01 Tue +1w>\n", 1)
  H.keys("C-a C-c C-t")
  H.ok(H.text():find("* Sara A\nSCHEDULED: <2030-01-08 Tue +1w>\n", 1, true), H.text())
  reset("#+TODO: A B C | D\n* C x\nSCHEDULED: <2030-01-01 Tue +1w>\n:PROPERTIES:\n:REPEAT_TO_STATE: B\n:END:\n", 1)
  H.keys("C-a C-c C-t")
  H.ok(H.text():find("* B x\n", 1, true), H.text())
end

-- Keys cub cannot bind fall back to a letter of the word; "/" only separates logging.
do
  local states = require("org_agenda").parse_states({ "X(ä) W(w@/!) | B(/!) C(?)" })
  H.eq(table.concat({ states.key.X or "-", states.key.W, states.key.B or "-", states.key.C }), "-w-?")
  reset("#+TODO: X(ä) | Y(y)\n* A\n", 1)
  H.keys("C-c C-t x")
  H.ok(H.text():find("* X A", 1, true), H.text())
end

-- A keyword in an example block is text.
reset("#+begin_example\n#+TODO: A | B\n#+end_example\n* TODO T\n", 3)
H.keys("C-c C-t")
H.ok(H.text():find("* DONE T", 1, true), H.text())

print("org todo tests: ok")
