-- Moving headings to other places and files, and the archive: never without a copy on disk.
local H = dofile("test/lua/helpers.lua")
local buffer = require "buffer"
local core = require "core"
local edit = require "edit"
local vars = require "vars"
local view = require "view"

local tmp = os.tmpname()
os.remove(tmp)
assert(core.file.mkdir(tmp, 448))
local function path(name) return tmp .. "/" .. name end
local function write(name, text)
  local f = assert(io.open(path(name), "wb")); f:write(text); f:close()
end
local function disk(name)
  local f = io.open(path(name), "rb")
  if not f then return nil end
  local s = f:read("*a"); f:close()
  return s
end
local function open(name, at)
  local buf = require("cmd.files").visit(path(name))
  if at then view.current():set_point(assert(buf:text():find(at, 1, true), at) - 1) end
  return buf
end
local function refile(to) H.keys("C-c C-w"); H.type(to); H.keys("enter") end

local ok, err = pcall(function()
  vars.set("org_agenda_files", { tmp })
  vars.set("org_tags_column", 0)

  -- Within a file: deeper, further up, further down, undone in one step.
  write("a.org", "* A\n** a1\n* B :t:\nbody\n** b1\n*** b2\n* C\n")
  local a = open("a.org", "* B")
  refile("a.org / A")
  H.eq(a:text(), "* A\n** a1\n** B :t:\nbody\n*** b1\n**** b2\n* C\n", "under A")
  H.keys("C-/")
  H.eq(a:text(), "* A\n** a1\n* B :t:\nbody\n** b1\n*** b2\n* C\n", "one undo step")
  view.current():set_point(a:text():find("** b1", 1, true) - 1)
  refile("a.org / C")
  H.eq(a:text(), "* A\n** a1\n* B :t:\nbody\n* C\n** b1\n*** b2\n", "under C, after it")
  view.current():set_point(a:text():find("* B", 1, true) - 1)
  H.keys("C-c C-w"); H.type("a.org / B")
  H.eq(#(require("minibuffer").active().result and require("minibuffer").active().result.items or {}), 0, "not under itself")
  H.keys("C-g")
  H.eq(a:text(), "* A\n** a1\n* B :t:\nbody\n* C\n** b1\n*** b2\n")
  H.keys("C-x C-s")

  -- To another file that is not open; both are saved, and nothing stays open.
  write("z.org", "#+title: Z\n* Inbox\n** old\n* Last\nno newline")
  local count = #buffer.list()
  view.current():set_point(a:text():find("* B", 1, true) - 1)
  refile("z.org / Inbox")
  H.eq(disk("z.org"), "#+title: Z\n* Inbox\n** old\n** B :t:\nbody\n* Last\nno newline")
  H.eq(disk("a.org"), "* A\n** a1\n* C\n** b1\n*** b2\n", "and gone here")
  H.eq(#buffer.list(), count)
  view.current():set_point(0)
  refile("z.org / Last")
  H.eq(disk("z.org"), "#+title: Z\n* Inbox\n** old\n** B :t:\nbody\n* Last\nno newline\n** A\n*** a1\n", "after a missing line break")

  -- This file has changes of its own: the copy is saved, this file is left to its user.
  view.current():set_point(a:text():find("** b1", 1, true) - 1)
  edit.insert(a, a:len(), "mine\n")
  refile("z.org / Inbox / old")
  H.ok(disk("z.org"):find("** old\n*** b1\n**** b2\nmine\n", 1, true), disk("z.org"))
  H.ok(disk("a.org"):find("b1", 1, true), "still on disk here")
  H.eq(a:text(), "* C\n")
  H.ok(a:is_dirty() and H.echo():find("not saved", 1, true), H.echo())
  H.keys("C-x C-s")

  -- The other file cannot be saved, is write-protected or changed: nothing happens here.
  local function refused(what, why)
    local before = a:text()
    view.current():set_point(0)
    refile("z.org / Last")
    H.eq(a:text(), before, what)
    H.ok(not a:is_dirty(), what .. ": untouched")
    H.ok(H.echo():find(why, 1, true), what .. ": " .. H.echo())
  end
  local before_z = disk("z.org")
  os.execute("chmod 400 '" .. path("z.org") .. "'")
  refused("protected", "write-protected")
  os.execute("chmod 600 '" .. path("z.org") .. "'")
  local save = buffer.Buffer.save
  buffer.Buffer.save = function() return nil, "disk full" end
  refused("disk full", "disk full")
  buffer.Buffer.save = save
  H.eq(disk("z.org"), before_z)
  local z = open("z.org")
  buffer.Buffer.save = function() return nil, "disk full" end
  open("a.org")
  refused("disk full, open", "disk full")
  buffer.Buffer.save = save
  H.eq(z:text(), before_z, "taken back from the open buffer")
  write("z.org", before_z .. "other program\n")
  refused("changed on disk", "changed on disk")
  assert(z:load(path("z.org")))

  -- It is open with changes of its own: moved in the buffer, and this file is not saved.
  edit.insert(z, z:len(), "draft\n")
  open("a.org"); view.current():set_point(0)
  refile("z.org / Last")
  H.ok(z:text():find("draft\n** C\n", 1, true) and not disk("z.org"):find("draft", 1, true), z:text())
  H.eq(disk("a.org"), "* C\n", "the only copy on disk stays")
  H.ok(H.echo():find("save both", 1, true), H.echo())

  -- The archive, as Emacs writes it.
  vars.set("org_tags_column", -77)
  local function archived(name)
    return (disk(name .. "_archive"):gsub("%d%d%d%d%-%d%d%-%d%d %a%a%a %d%d:%d%d", "TIME", 1))
  end
  local file = path("n.org")
  write("n.org", "#+filetags: :f:\n* P :p:\n** Q\n*** TODO Task [#A] x                                  :own:\n"
    .. "SCHEDULED: <2026-12-20 Sun>\n:PROPERTIES:\n:ID: 7\n:END:\nbody\n**** Child\ntext\n\n** Next\n")
  open("n.org", "*** TODO")
  H.keys("C-c $")
  H.eq(disk("n.org"), "#+filetags: :f:\n* P :p:\n** Q\n** Next\n")
  local head = "#    -*- mode: org -*-\n\n\nArchived entries from file " .. file .. "\n\n\n"
  H.eq(archived("n.org"), head .. "* TODO Task [#A] x" .. string.rep(" ", 54) .. ":own:\nSCHEDULED: <2026-12-20 Sun>\n"
    .. ":PROPERTIES:\n:ID: 7\n:ARCHIVE_TIME: TIME\n:ARCHIVE_FILE: " .. file
    .. "\n:ARCHIVE_OLPATH: P/Q\n:ARCHIVE_CATEGORY: n\n:ARCHIVE_TODO: TODO\n:ARCHIVE_ITAGS: f p\n:END:\nbody\n** Child\ntext\n\n")
  write("m.org", "#+CATEGORY: Cat\n* First\n* DONE Second :t:\nCLOSED: [2026-12-01 Tue 10:00]\nend")
  open("m.org", "* First")
  H.keys("C-c C-x C-s C-c C-x C-s")
  H.eq(disk("m.org"), "#+CATEGORY: Cat\n")
  local two = archived("m.org"):gsub("ARCHIVE_TIME: %d[^\n]*", "ARCHIVE_TIME: TIME")
  local props = "\n:ARCHIVE_FILE: " .. path("m.org") .. "\n:ARCHIVE_CATEGORY: Cat\n"
  H.eq(two, "#    -*- mode: org -*-\n\n\nArchived entries from file " .. path("m.org") .. "\n\n\n"
    .. "* First\n:PROPERTIES:\n:ARCHIVE_TIME: TIME" .. props .. ":END:\n\n* DONE Second :t:\nCLOSED: [2026-12-01 Tue 10:00]\n"
    .. ":PROPERTIES:\n:ARCHIVE_TIME: TIME" .. props .. ":ARCHIVE_TODO: DONE\n:END:\nend\n")
  write("l.org", "#+ARCHIVE: %s_old::* Done\n* X\n")
  local l = open("l.org", "* X")
  H.keys("C-c $")
  H.eq(l:text(), "#+ARCHIVE: %s_old::* Done\n* X\n", "a place cub cannot archive to is refused")
end)
os.execute("chmod -R u+w '" .. tmp .. "'; rm -rf '" .. tmp .. "'")
if not ok then error(err, 0) end
print("ok")
