-- The agenda: which rows, in what order, moving through days, visiting, changing states.
jit.off()
local H = dofile("test/lua/helpers.lua")
local core = require "core"
local buffer = require "buffer"
local edit = require "edit"
local vars = require "vars"
local view = require "view"
local window = require "window"

local dir = os.tmpname()
os.remove(dir)
assert(core.file.mkdir(dir, 448))
local function path(name) return dir .. "/" .. name end
local function write(name, text)
  local f = assert(io.open(path(name), "wb"))
  f:write(text)
  f:close()
end
local function on_disk(name)
  local f = assert(io.open(path(name), "rb"))
  local s = f:read("*a")
  f:close()
  return s
end

local real_date = os.date
os.date = function(fmt, t)
  return real_date(fmt, t or os.time({ year = 2026, month = 12, day = 24, hour = 9, min = 5 }))
end

local function text() return buffer.current():text() end
-- Puts point on the first line holding `s`.
local function on(s)
  local at = text():find(s, 1, true)
  H.ok(at, "line with " .. s .. " in\n" .. text())
  local buf = buffer.current()
  view.current():set_point(buf:line_to_byte(buf:byte_to_line(at - 1)))
end

local ok, err = pcall(function()
  vars.set("org_agenda_files", { dir })
  write("work.org", "* TODO [#A] Report :office:\nDEADLINE: <2026-12-22 Tue>\n"
    .. "* TODO Plants\nSCHEDULED: <2026-12-20 Sun ++1w>\n"
    .. "* Meeting <2026-12-24 Thu 10:30-11:00>\n* DONE Old\nDEADLINE: <2026-12-24 Thu>\n"
    .. "* TODO Rent\nDEADLINE: <2026-12-31 Thu>\n* TODO Someday\n")
  write("20261224T100000--a-very-long-note-title-indeed__x.org", "#+title: Trip\n* Trip <2026-12-25 Fri>--<2026-12-26 Sat>\n")
  write("plain.org", "no headings TODO\n")
  write("skipped.txt", "* TODO Not Org\n")

  -- The week: today first; late things, what is due soon, repetitions on later days.
  H.keys("C-c a a")
  local file = "  work              "
  local note = "  a-very-long-not…  "
  H.eq(text(), "Thursday 24 December 2026  today\n"
    .. file .. "10:30-11:00     Meeting\n"
    .. file .. "Due 2d ago      TODO [#A] Report  :office:\n"
    .. file .. "Since 4d        TODO Plants\n"
    .. file .. "Due in 7d       TODO Rent\n"
    .. "\nFriday 25 December 2026\n" .. note .. "Day 1/2         Trip\n"
    .. "\nSaturday 26 December 2026\n" .. note .. "Day 2/2         Trip\n"
    .. "\nSunday 27 December 2026\n" .. file .. "Scheduled       TODO Plants\n"
    .. "\nMonday 28 December 2026\n\nTuesday 29 December 2026\n\nWednesday 30 December 2026", "week")
  H.keys("f")
  H.ok(text():find("^Thursday 31 December 2026\n  work              Deadline        TODO Rent"), "next week")
  H.keys("b b")
  H.ok(text():find("^Thursday 17 December 2026\n"), "earlier")
  H.keys("d")
  H.eq(text(), "Thursday 17 December 2026", "one day")
  H.keys(".")
  H.ok(text():find("^Thursday 24 December 2026  today\n") and not text():find("Friday", 1, true), "today, still one day")
  H.keys("w")
  H.ok(text():find("Friday 25", 1, true), "week again")

  -- Marking done: the file is changed and saved, the point stays with what is left.
  on("Since 4d")
  H.keys("t")
  H.ok(on_disk("work.org"):find("* TODO Plants\nSCHEDULED: <2026-12-27 Sun ++1w>", 1, true), "repeating date moved on, on disk")
  H.ok(H.echo():find("repeats on <2026-12-27", 1, true), "and says so")
  H.ok(not text():find("Since 4d", 1, true), "no longer late")
  on("Report")
  H.keys("t")
  H.ok(on_disk("work.org"):find("* DONE [#A] Report", 1, true) and on_disk("work.org"):find("CLOSED: [2026-12-24", 1, true), "done")
  H.ok(not text():find("Report", 1, true), "gone from the agenda")
  H.eq(buffer.current().name, "*Agenda*", "still in the agenda")

  -- Unsaved changes in the file's buffer count, and are not saved behind the user's back.
  H.eq(buffer.find_by_path(path("work.org")), nil, "temporary buffer was closed after saving")
  local work = buffer.new("work.org")
  assert(work:load(path("work.org")))
  require("hooks").run("buffer_opened", work)
  edit.insert(work, work:len(), "* TODO Typed <2026-12-24 Thu>\n")
  H.keys("g")
  on("Typed")
  H.keys("t")
  H.ok(work:text():find("* DONE Typed", 1, true) and work:is_dirty(), "changed in the buffer")
  H.ok(not on_disk("work.org"):find("Typed", 1, true), "but not saved")
  H.ok(H.echo():find("not saved", 1, true), "and says so")

  -- The todo list: by priority, with the nearest date.
  work:save()
  write("other.org", "* TODO [#A] First\n* TODO [#C] Last\n#+TODO: TODO WAIT | GONE\n* WAIT Reply\n* GONE Never\n")
  H.keys("C-c a t")
  local function before(a, b) return text():find(a, 1, true) < text():find(b, 1, true) end
  H.ok(before("First", "Reply") and before("Reply", "Rent") and before("Someday", "Last"), "by priority: " .. text())
  H.ok(text():find("Due in 7d       TODO Rent", 1, true), "with its deadline")
  H.ok(not text():find("Never", 1, true), "own done state is done")

  -- Visiting.
  on("Someday")
  H.keys("enter")
  H.eq(buffer.current(), work, "file shown")
  H.eq(buffer.current():line_text(buffer.current():byte_to_line(view.current():point())), "* TODO Someday", "at the heading")

  -- A file changed since the agenda was drawn is not touched at the wrong place.
  H.keys("C-c a t")
  write("other.org", "* TODO New\n* TODO [#A] First\n")
  on("First")
  H.keys("t")
  H.eq(on_disk("other.org"), "* TODO New\n* TODO [#A] First\n", "file unchanged")
  H.ok(H.echo():find("press t again", 1, true), "asks to press again")
  on("First")
  H.keys("t")
  H.eq(on_disk("other.org"):match("^[^\n]*\n[^\n]*"), "* TODO New\n* DONE [#A] First", "second time it is right")

  -- Two headings with the same text that changed places.
  local one, two = "* TODO Water\nSCHEDULED: <2026-12-20 Sun>\n", "* TODO Water\nSCHEDULED: <2026-12-22 Tue>\n"
  write("twins.org", one .. two)
  H.keys("C-c a a")
  write("twins.org", two .. one)
  on("Water")
  H.keys("t")
  H.eq(on_disk("twins.org"), two .. one, "neither is changed")
  H.keys("t")
  H.eq(on_disk("twins.org"), two:gsub("$", "") .. (one:gsub("TODO", "DONE"):gsub("SCHED", "CLOSED: [2026-12-24 Thu 09:05] SCHED")),
    "pressed again: the one that was chosen")
  -- The chosen one goes, a look-alike stays; also in another file.
  buffer.kill(buffer.find_by_path(path("twins.org")))
  write("twins.org", one .. two)
  write("twin3.org", one)
  H.keys("g")
  on("twins ")
  H.ok(buffer.current():line_text(buffer.current():byte_to_line(view.current():point())):find("Water", 1, true), "on Water")
  local work_before, twin_before = on_disk("work.org"), on_disk("twin3.org")
  write("twins.org", two)
  H.keys("t t")
  H.eq(on_disk("twins.org"), two, "look-alike in the file unchanged")
  H.eq(on_disk("twin3.org"), twin_before, "look-alike in another file unchanged")
  H.eq(on_disk("work.org"), work_before, "nothing else either")
  H.eq(view.current():point(), 0, "point off every heading")
  -- Entirely alike twice: none is the one.
  buffer.kill(buffer.find_by_path(path("twins.org")))
  write("twins.org", one .. one)
  H.keys("g")
  on("twins ")
  write("twins.org", "# note\n" .. one .. one)
  H.keys("t t")
  H.eq(on_disk("twins.org"), "# note\n" .. one .. one, "two of the same: neither")
  H.eq(view.current():point(), 0, "point off every heading again")
  -- Alike, and the chosen one is deleted.
  H.keys("g")
  on("twins ")
  buffer.kill(buffer.find_by_path(path("twins.org")))
  write("twins.org", one .. "second\n")
  H.keys("t t")
  H.eq(on_disk("twins.org"), one .. "second\n", "the other one is not taken for it")
  os.remove(path("twin3.org"))

  -- Write-protected, and a cursor of another window on the line.
  local wp = require("cmd.files").visit(path("work.org"), true)
  wp:save()
  local other = view.current()
  local rent = wp:text():find("Rent", 1, true) - 1
  other:set_point(rent)
  core.file.chmod(path("work.org"), 256)
  wp.read_only = false
  H.keys("C-c a t")
  on("Rent")
  H.keys("t")
  H.ok(not on_disk("work.org"):find("DONE Rent", 1, true) and H.echo():find("write-protected", 1, true), "not written: " .. H.echo())
  H.eq(wp:text():sub(other:point() + 1, other:point() + 4), "Rent", "the other window's cursor stays")
  core.file.chmod(path("work.org"), 384)
  wp:save()

  -- An autosave from a crash is left for the user to decide on.
  write("crash.org", "* TODO Crash\n")
  os.execute("touch -d '1 hour ago' '" .. path("crash.org") .. "'")
  write("#crash.org#", "* TODO Crash, more typed\n")
  H.keys("g")
  on("TODO Crash")
  H.keys("t")
  H.eq(on_disk("crash.org"), "* TODO Crash\n", "file unchanged")
  H.eq(on_disk("#crash.org#"), "* TODO Crash, more typed\n", "autosave kept")
  -- Kept on request: the change stays in the buffer, the autosave on disk.
  H.keys("enter n C-c a t")
  on("TODO Crash")
  H.keys("t")
  H.eq(on_disk("#crash.org#"), "* TODO Crash, more typed\n", "kept autosave outlives t")
  H.ok(H.echo():find("autosave of the file is kept", 1, true), "and says why it did not save")

  -- Two names of one file are one file.
  core.file.symlink(path("twins.org"), path("twins2.org"))
  H.keys("g")
  H.ok(not text():find("twins2", 1, true), "a link to a file in the list is not listed again")

  -- Another program writes the file while the state is being chosen: its text stays on disk.
  write("race.org", "#+TODO: TODO(t) | DONE(d)\n* TODO Race\n")
  H.keys("g")
  on("TODO Race")
  H.keys("t")
  local external = "* From elsewhere\n#+TODO: TODO(t) | DONE(d)\n* TODO Race\n"
  write("race.org", external)
  H.keys("d y")
  H.eq(on_disk("race.org"), external, "not overwritten")
  H.ok(H.echo():find("changed on disk", 1, true), H.echo())

  -- t on the next heading is not a repetition for the first one.
  write("types.org", "#+TYP_TODO: Fred Sara | Fin\n* Fred one\n* Fred two\n")
  H.keys("g")
  on("Fred one")
  H.keys("t t")
  H.ok(on_disk("types.org"):find("* Fin one", 1, true), on_disk("types.org"))
  H.ok(not on_disk("types.org"):find("* Sara", 1, true), on_disk("types.org"))

  -- Nothing to read.
  H.keys("q")
  H.ok(buffer.current().name ~= "*Agenda*", "closed")
  vars.set("org_agenda_files", { path("missing.org") })
  H.keys("C-c a a")
  H.ok(text():find("Cannot read " .. path("missing.org"), 1, true) and text():find("No Org files", 1, true), "says why it is empty")
  H.keys("enter")
  H.ok(H.echo():find("No heading", 1, true), "no heading here")

  -- A thousand notes: read once, then from memory.
  local many = dir .. "/many"
  assert(core.file.mkdir(many, 448))
  for i = 1, 1000 do
    write(string.format("many/%04d.org", i), "#+title: n\n\n* TODO Task " .. i .. "\nSCHEDULED: <2026-12-" .. 10 + i % 20 .. " Thu>\n" .. string.rep("Some text here.\n", 40))
  end
  vars.set("org_agenda_files", { many })
  local t0 = core.sys.now()
  H.keys("g")
  local first = core.sys.now() - t0
  t0 = core.sys.now()
  H.keys("g")
  print(string.format("agenda of 1000 files: %.0f ms, again %.0f ms", first, core.sys.now() - t0))
end)
os.date = real_date
os.execute("rm -rf '" .. dir .. "'")
if not ok then error(err, 0) end
print("org agenda tests: ok")
