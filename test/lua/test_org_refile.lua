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

  -- Into the same file, while saving shortens the text above.
  vars.set("trim_trailing_whitespace", true)
  write("s.org", "#+ARCHIVE: %s::\nnotes        \n* Old\nold text\n* Keep\nimportant\n")
  open("s.org", "* Old")
  H.keys("C-c $")
  local s = disk("s.org")
  H.ok(s:find("^#%+ARCHIVE: %%s::\nnotes\n%* Keep\nimportant\n\n%* Old\n:PROPERTIES:\n.-:END:\nold text\n$"), s)

  -- The same while the save fails: the copy leaves the open buffer again.
  write("y.org", "* A\nbody\n")
  write("w.org", "trail     \n* Inbox\n")
  local w = open("w.org")
  local y = open("y.org", "* A")
  buffer.Buffer.save = function(b)
    require("hooks").run("before_save", b)
    if b:text():find("trail ", 1, true) then edit.delete(b, 5, 10) end
    return nil, "disk full"
  end
  refile("w.org / Inbox")
  buffer.Buffer.save = save
  H.eq(w:text(), "trail\n* Inbox\n", "taken back although the text above moved")
  H.eq(y:text(), "* A\nbody\n")
  vars.set("trim_trailing_whitespace", false)

  -- An autosave of an archive that does not exist waits for its user.
  write("v.org", "* A\nbody\n")
  write("#v.org_archive#", "precious\n")
  local held = open("v.org", "* A")
  H.keys("C-c $")
  H.ok(H.echo():find("autosave", 1, true), H.echo())
  H.eq(held:text(), "* A\nbody\n")
  H.eq(disk("#v.org_archive#"), "precious\n")
  H.eq(disk("v.org_archive"), nil)

  -- Files that are not open: CRLF, mixed line ends, binary.
  for name, text in pairs {
    ["crlf.org"] = "* Inbox\r\nx\r\n* Last\r\n", ["mixed.org"] = "* Inbox\r\nx\n* Last\r\n",
  } do
    write(name, text)
    write("src.org", "* Gone\n* Moved\n")
    local src = open("src.org", "* Moved")
    refile(name .. " / Inbox")
    local got = disk(name)
    H.ok(got:find("x\r?\n%*%* Moved\r?\n%* Last"), name .. ": " .. H.echo() .. "\n" .. got)
    H.eq(src:text(), "* Gone\n", name)
    buffer.kill(src)
  end
  write("nul.org", "* Inbox\n\0\n")
  write("src.org", "* Moved\n")
  open("src.org", "* Moved")
  local count = #buffer.list()
  refile("nul.org / Inbox")
  H.ok(H.echo():find("not a text file", 1, true), H.echo())
  H.eq(#buffer.list(), count, "no buffer is left behind")

  -- Where to: only real keywords and drawers count; the first ARCHIVE, the last CATEGORY.
  write("q.org", "#+ARCHIVE: one_%s::\n#+ARCHIVE: two::\n#+CATEGORY: c1\n#+CATEGORY: c2\n* X\n#+begin_example\n"
    .. "#+ARCHIVE: no::\n#+CATEGORY: no\n#+end_example\n* P [1/2]                    :t:\n:ARCHIVE: no::\n** DONE x\n"
    .. "** TODO T\nNOTE: [1] see\n:PROPERTIES:\n:ARCHIVE_FILE: no\n:END:\n")
  open("q.org", "** TODO T")
  H.keys("C-c $")
  H.ok(disk("q.org"):find("* P [1/1]", 1, true), "the parent counts again: " .. disk("q.org"))
  local arch = disk("one_q.org")
  H.ok(arch and arch:find("\n* TODO T\n:PROPERTIES:\n:ARCHIVE_TIME:", 1, true), arch or H.echo())
  H.ok(arch:find(":ARCHIVE_CATEGORY: c2\n", 1, true), arch)
  H.keys("C-/")
  H.ok(H.text():find("* P [1/2]", 1, true) and H.text():find("** TODO T", 1, true), "one undo step")

  -- The path and tags as Emacs gives them; a heading without a state counts nowhere.
  write("path.org", "* A/B [[http://x.y][Link]] :a:\n** Mid [1/2] :b:\n*** T :c:b:\n")
  open("path.org", "*** T")
  H.keys("C-c $")
  H.ok(archived("path.org"):find(":ARCHIVE_OLPATH: A/B Link/Mid\n:ARCHIVE_CATEGORY: path\n:ARCHIVE_ITAGS: a\n", 1, true),
    archived("path.org"))
  H.eq(disk("path.org"), "* A/B [[http://x.y][Link]] :a:\n** Mid [1/2] :b:\n")

  -- Text after ":END:" stays, and a drawer at the top of the file says where to.
  write("end.org", ":PROPERTIES:\n:ARCHIVE: top_%s::\n:END:\n* A\n:PROPERTIES:\n:ID: 1\n:END: precious\nbody\n")
  open("end.org", "* A")
  H.keys("C-c $")
  H.ok((disk("top_end.org") or ""):find(":ID: 1\n:END: precious\nbody\n", 1, true), disk("top_end.org") or H.echo())

  -- The last heading, without a final newline, into the same file.
  write("tail.org", "#+ARCHIVE: %s::\n* A\n* B\nend")
  open("tail.org", "* B")
  H.keys("C-c $")
  H.eq(select(2, disk("tail.org"):gsub("%* B\n", "")), 1, disk("tail.org"))

  -- A save hook that replaces lines or the whole text: a copy too many, never one too few.
  local hooks = require "hooks"
  for _, how in ipairs { "line", "whole" } do
    write("h.org", "#+ARCHIVE: %s::\n* old\ntext\n* Keep\nimportant\n")
    local h = open("h.org", "* old")
    local function rewrite(b)
      local at = b == h and b:text():find("* old", 1, true)
      if not at then return end
      if how == "line" then edit.replace(b, at - 1, at + 4, "* Old")
      else edit.replace(b, 0, b:len(), (b:text():gsub("%* old", "* Old"))) end
    end
    hooks.add("before_save", rewrite)
    H.keys("C-c $")
    hooks.remove("before_save", rewrite)
    H.ok(disk("h.org"):find("\ntext\n* Keep\nimportant\n", 1, true), how .. ": " .. disk("h.org"))
    H.ok(H.echo():find("still here", 1, true), how .. ": " .. H.echo())
    buffer.kill(h)
  end

  -- Archived again: the properties are replaced where they stand.
  write("again.org", "* T\n:PROPERTIES:\n:ARCHIVE_FILE: old\n:ID: 7\n:ARCHIVE_TIME: old\n:END:\n")
  open("again.org", "* T")
  H.keys("C-c $")
  H.eq(archived("again.org"):match(":PROPERTIES:.*$"), ":PROPERTIES:\n:ARCHIVE_FILE: " .. path("again.org")
    .. "\n:ID: 7\n:ARCHIVE_TIME: TIME\n:ARCHIVE_CATEGORY: again\n:END:\n")
end)
os.execute("chmod -R u+w '" .. tmp .. "'; rm -rf '" .. tmp .. "'")
if not ok then error(err, 0) end
print("ok")
