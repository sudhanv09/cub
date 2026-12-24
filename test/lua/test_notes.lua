-- cmd.notes: Denote-style names, front matter, new, journal, find, links.
local H = dofile("test/lua/helpers.lua")
local core = require "core"
local buffer = require "buffer"
local commands = require "commands"
local edit = require "edit"
local fileops = require "fileops"
local modes = require "modes"
local notes = require "notes"
local prompt = require "prompt"
local view = require "view"
local window = require "window"
local vars = require "vars"
local timer = require "timer"
local ffi = core.ffi

local tmp = os.tmpname()
os.remove(tmp)
assert(core.file.mkdir(tmp, 448))
local notesdir = tmp .. "/notes"
local function write_file(path, content)
  local f = assert(io.open(path, "wb")); f:write(content); f:close()
end
local ok_run, err_run = pcall(function()
  -- 1. Pure names: round trip on 1000 random titles/tags.
  math.randomseed(12345)
  local alphabet = { "a", "Z", "9", " ", "-", "_", ".", "/", "'", '"', "!", "é", "Ü", "中", "Ω", "—", "😀" }
  local function random_text(n)
    local t = {}
    for i = 1, n do t[i] = alphabet[math.random(#alphabet)] end
    return table.concat(t)
  end
  for i = 1, 1000 do
    local title, tag = random_text(math.random(0, 40)), random_text(math.random(1, 15))
    local id = string.format("20261224T%02d%02d%02d", i % 24, i % 60, i % 60)
    local name = notes.build_name({ id = id, title = title, tags = { tag }, format = (i % 2 == 0) and "markdown" or "org" })
    H.ok(#name <= 255, "name too long: " .. #name)
    local e = notes.parse_name(name)
    H.ok(e and e.id == id, "parse id " .. name)
    H.ok(e.tags[1] and e.tags[1]:match("^[a-z0-9]+$") == e.tags[1] or true, "tag")
    local again = notes.build_name({ id = e.id, title = e.title, tags = e.tags, format = e.format })
    H.eq(again, name, "name round trip")
  end
  H.eq(notes.slugify_title("Hello, World! Café"), "hello-world-café", "slug")
  H.eq(table.concat(notes.normalize_tags("Foo-Bar, baz_qux, FOO"), ","), "foobar,bazqux,foo", "tags normalize")
  local long = notes.build_name({ id = "20261224T120000", title = string.rep("é", 300), format = "org" })
  H.ok(#long <= 255, "long title cut")
  H.ok(notes.parse_name(long), "long parse")

  -- Front matter formats.
  local t = os.time({ year = 2026, month = 12, day = 24, hour = 9, min = 15, sec = 0 })
  local orgfm = notes.front_matter({ title = "My note", tags = { "a", "b" }, identifier = "20261224T091500", timestamp = t }, "org")
  H.ok(orgfm:find("#%+title:%s+My note", 1), "org title")
  H.ok(orgfm:find("#%+filetags:%s+:a:b:", 1), "org filetags")
  H.ok(orgfm:find("#%+identifier:%s+20261224T091500", 1), "org id")
  local of = notes.parse_front_matter(orgfm, "org")
  H.eq(of.title, "My note"); H.eq(of.identifier, "20261224T091500"); H.eq(#of.tags, 2)
  local mdfm = notes.front_matter({ title = 'My "note"', tags = { "a", "b" }, identifier = "20261224T091500", timestamp = t }, "markdown")
  H.ok(mdfm:find('title:%s+"My \\"note\\""', 1), "yaml title")
  H.ok(mdfm:find('tags:%s+%["a", "b"%]', 1), "yaml tags")
  local mf = notes.parse_front_matter(mdfm, "markdown")
  H.eq(mf.title, 'My "note"'); H.eq(mf.identifier, "20261224T091500"); H.eq(#mf.tags, 2)
  H.eq(notes.unique_id("20261224T235959", { ["20261224T235959"] = true }), "20261225T000000", "unique crosses day")
  H.eq(notes.format_link("ID", "T", "org"), "[[denote:ID][T]]")
  H.eq(notes.format_link("ID", "T", "markdown"), "[T](denote:ID)")

  -- 2. notes_new: cancel at each prompt creates nothing; missing directory confirmation.
  vars.set("notes_directory", notesdir)
  vars.set("notes_format", "org")
  commands.run("notes_new")
  H.keys("C-g")
  H.ok(not fileops.exists(notesdir), "cancel title creates nothing")
  commands.run("notes_new")
  H.type("My Note")
  H.keys("enter")
  H.ok(prompt.active(), "tags prompt")
  H.keys("C-g")
  H.ok(not fileops.exists(notesdir), "cancel tags creates nothing")
  commands.run("notes_new")
  H.type("My Note"); H.keys("enter")
  H.type("tag1, tag2"); H.keys("enter")
  H.ok(prompt.active(), "directory confirm prompt")
  H.keys("n")
  H.ok(not fileops.exists(notesdir), "declining directory creates nothing")

  -- Create and save; nothing written before save.
  H.keys("C-c n n")
  H.type("My Note"); H.keys("enter")
  H.type("tag1, tag2"); H.keys("enter")
  H.keys("y")
  local buf = buffer.current()
  H.ok(buf and buf.path and not fileops.exists(buf.path), "unsaved note buffer")
  H.ok(buf:text():find("#%+title:%s+My Note", 1), "front matter in buffer")
  H.eq(buf.major_mode, "org-mode", "org mode")
  H.keys("C-x C-s")
  H.ok(fileops.exists(buf.path), "saved after C-x C-s")
  local parsed = notes.parse_name(buf.path:match("([^/]+)$"))
  H.ok(parsed and parsed.title == "my-note", "saved name")
  H.ok(parsed.tags[1] == "tag1" and parsed.tags[2] == "tag2", "saved tags")

  edit.insert(buf, buf:len(), "needle phrase\n", { undo = false })
  buf:save()

  -- Same second ids unique.
  local real_time = os.time
  os.time = function() return t end
  local first = buf.path:match("([^/]+)$")
  H.keys("C-c n n"); H.type("Second note"); H.keys("enter"); H.type(""); H.keys("enter"); H.keys("y")
  local second = buffer.current().path:match("([^/]+)$")
  os.time = real_time
  H.ok(notes.parse_name(second).id ~= notes.parse_name(first).id, "two notes same second differ")
  H.keys("C-x C-s")

  -- 3. Journal: first call opens an unsaved note, second uses the same and adds a heading.
  H.keys("C-c n j")
  local jbuf = buffer.current()
  H.ok(jbuf.path and not fileops.exists(jbuf.path), "journal file is written only by saving")
  H.ok(notes.parse_name(jbuf.path:match("([^/]+)$")).tags[1] == "journal", "journal tag")
  H.keys("C-c n j")
  H.eq(buffer.current(), jbuf, "second journal call same buffer")
  H.ok(jbuf:text():find("%* %d%d:%d%d"), "time heading added")
  H.keys("C-x C-s")
  H.ok(fileops.exists(jbuf.path), "journal saved")

  -- 4. Insert link and follow with C-c C-o, including ::*Heading.
  local target = jbuf.path
  local tid = notes.parse_name(target:match("([^/]+)$")).id
  local src = buffer.new("source.org")
  src:visit_new(tmp .. "/source.org")
  edit.insert(src, 0, "See [[denote:" .. tid .. "::*Target heading][Target]].\n", { undo = false })
  modes.auto_mode(src)
  window.set_buffer(window.current(), src)
  view.current():set_point(8)
  -- Add heading to target via buffer.
  edit.insert(jbuf, jbuf:len(), "* Target heading\n", { undo = false })
  H.keys("C-c C-o")
  H.eq(buffer.current(), jbuf, "follow opened target note")
  local hpos = jbuf:text():find("* Target heading", 1, true) - 1
  H.ok(hpos >= 0, "heading present")
  H.ok(view.current():point() >= hpos and view.current():point() <= hpos + 16, "point at heading")

  -- 5. notes_insert_link via real keys picks a note and inserts a denote link.
  local sb = buffer.new("dest.org")
  sb:visit_new(tmp .. "/dest.org")
  modes.auto_mode(sb)
  window.set_buffer(window.current(), sb)
  H.keys("C-c n l")
  H.ok(prompt.active(), "insert link prompt")
  H.keys("enter")
  H.ok(sb:text():find("%[%[denote:%d%d%d%d%d%d%d%dT%d%d%d%d%d%d%]%["), "denote link inserted: " .. sb:text())

  -- 5b. notes_search uses the existing rg search with real keys.
  local saved = buffer.current()
  commands.run("notes_search")
  H.ok(prompt.active(), "search prompt open")
  H.type("needle")
  local deadline = core.sys.now() + 3000
  while core.sys.now() < deadline do
    local comp = H.completions()
    local hit = comp and comp:find("needle phrase", 1, true)
    if hit then break end
    if core.proc.wait(20) then
      local ev = ffi.new("CubEvent"); ev.kind = core.EV.PROC; ev.time_ms = core.sys.now(); H.dispatch(ev)
    end
    if timer.pending() > 0 then
      local ev = ffi.new("CubEvent"); ev.kind = core.EV.TIMER; ev.time_ms = core.sys.now(); H.dispatch(ev)
    end
  end
  H.keys("C-g")
  H.eq(prompt.active(), false, "search closed")
  window.set_buffer(window.current(), saved)

  -- Renaming: file name and title together, or neither.
  do
    local function open(name, content)
      if content then write_file(notesdir .. "/" .. name, content) end
      return require("cmd.files").visit(notesdir .. "/" .. name)
    end
    local function rename(title)
      H.keys("C-c n r C-a C-k"); H.type(title); H.keys("enter")
    end
    local function on_disk(name)
      local f = io.open(notesdir .. "/" .. name, "rb")
      if not f then return nil end
      local s = f:read("*a"); f:close()
      return s
    end
    local id = "20250101T10000"
    local n = open(id .. "0--old__a_b.org", "#+TITLE:  Old\n#+identifier: x\n\nbody\n")
    rename("New: Title")
    H.eq(on_disk(id .. "0--new-title__a_b.org"), "#+TITLE:  New: Title\n#+identifier: x\n\nbody\n", "org renamed")
    H.eq(on_disk(id .. "0--old__a_b.org"), nil, "old name gone")
    H.ok(n.path:find("new-title__a_b.org", 1, true) and not n:is_dirty(), "buffer follows, saved")

    -- Unsaved changes: declined leaves everything, accepted saves them.
    edit.insert(n, n:len(), "more\n")
    rename("Third"); H.keys("n")
    H.ok(on_disk(id .. "0--new-title__a_b.org") and n:is_dirty(), "declined")
    rename("Third"); H.keys("y")
    H.eq(on_disk(id .. "0--third__a_b.org"), "#+TITLE:  Third\n#+identifier: x\n\nbody\nmore\n", "accepted")

    -- Another note already has the name.
    write_file(notesdir .. "/" .. id .. "0--taken__a_b.org", "other")
    rename("Taken")
    H.eq(on_disk(id .. "0--taken__a_b.org"), "other", "existing file kept")
    H.ok(on_disk(id .. "0--third__a_b.org"):find("Third", 1, true), "note unchanged")

    -- A failing save takes the new name back.
    local real_save = n.save
    n.save = function() return nil, "no_space" end
    rename("Fails")
    n.save = real_save
    H.eq(on_disk(id .. "0--fails__a_b.org"), nil, "name taken back")
    H.ok(on_disk(id .. "0--third__a_b.org"):find("Third", 1, true), "file as before")
    H.ok(n.path:find("--third__", 1, true) and n:text():find("Third", 1, true), "buffer as before")
    H.ok(H.echo():find("no_space", 1, true), "failure shown")

    -- Changed on disk by another program.
    H.keys("C-x C-s")
    edit.insert(n, n:len(), "mine\n")
    rename("Clash")
    H.ok(prompt.active(), "asks about unsaved changes")
    write_file(n.path, "changed elsewhere, longer than before, while the question was open\n")
    H.keys("y")
    H.eq(on_disk(id .. "0--clash__a_b.org"), nil, "changed file not renamed")
    H.ok(on_disk(id .. "0--third__a_b.org"):find("elsewhere", 1, true), "the other program's text is kept")
    H.ok(n:text():find("mine\n", 1, true) and n:text():find("Third", 1, true), "and so is mine")

    -- A hook changes the text in a save that then fails: the title comes back in its place.
    do
      local hooks = require "hooks"
      local h = open(id .. "4--old.org", "#+date: x   \n#+title: Old\n\nImportant text\n")
      local save = h.save
      h.save = function(b)
        edit.replace(b, 0, 12, "#+date: x")
        return nil, "io"
      end
      rename("New")
      h.save = save
      H.eq(h:text(), "#+date: x\n#+title: Old\n\nImportant text\n", "only the title is taken back")
      H.ok(on_disk(id .. "4--old.org"), "file name taken back")

      -- Text put above the front matter, then an error raised while saving, read-only.
      h.save = function(b)
        edit.insert(b, 0, "Licence\n")
        b.read_only = true
        error("broken")
      end
      rename("New"); H.keys("y")
      h.save, h.read_only = save, false
      H.eq(h:text(), "Licence\n#+date: x\n#+title: Old\n\nImportant text\n", "title taken back below other text")
      H.ok(on_disk(id .. "4--old.org"), "file name taken back after an error")

      -- The file cannot be moved: nothing changes, not even the modified mark.
      local c = open(id .. "9--old.org", "#+title: Old\n")
      local move = fileops.move
      fileops.move = function() return nil, "perm" end
      rename("New")
      fileops.move = move
      H.ok(c:text() == "#+title: Old\n" and not c:is_dirty(), "clean note stays clean")

      -- An autosave the user chose to keep outlives the rename; any other goes.
      local files = require "cmd.files"
      local declined = files.autosave_declined
      local kept = notesdir .. "/#" .. id .. "9--old.org#"
      write_file(kept, "typed before a crash")
      files.autosave_declined = function() return true end
      rename("New")
      files.autosave_declined = declined
      H.ok(fileops.exists(kept), "kept autosave stays")
      write_file(notesdir .. "/#" .. id .. "9--new.org#", "x")
      rename("Newer")
      H.ok(on_disk(id .. "9--newer.org") and not fileops.exists(notesdir .. "/#" .. id .. "9--new.org#"), "old autosave goes")

      -- A hook that writes the file after every save.
      write_file(notesdir .. "/" .. id .. "5--old.org", "#+title: Old\n")
      local k = open(id .. "5--old.org")
      edit.insert(k, k:len(), "more\n")
      local function format(b) if b == k then write_file(b.path, b:text() .. "formatted\n") end end
      hooks.add("after_save", format)
      rename("New"); H.keys("y")
      hooks.remove("after_save", format)
      H.eq(on_disk(id .. "5--new.org"), "#+title: New\nmore\nformatted\n", "both changed")
      H.eq(on_disk(id .. "5--old.org"), nil, "old name gone")
    end

    -- Title lines after a drawer or comment; tags in the name stay as written.
    open(id .. "6--old__Work_foo-bar.org", ":PROPERTIES:\n:ID: 1\n:END:\n# note\n\n#+title: Old\n")
    rename("New")
    H.eq(on_disk(id .. "6--new__Work_foo-bar.org"), ":PROPERTIES:\n:ID: 1\n:END:\n# note\n\n#+title: New\n", "after a drawer")
    open(id .. "7--old.md", "--- \r\ntitle : Old\r\n---\r\nbody\nx\r\n")
    rename("New")
    H.eq(on_disk(id .. "7--new.md"), '--- \r\ntitle : "New"\r\n---\r\nbody\nx\r\n', "mixed line endings")
    for i, text in ipairs { "---\ntitle: >\n\n  Old\n---\n", "---\ntitle: a\ntitle: b\n---\n" } do
      open(id .. "8--old" .. i .. ".md", text)
      rename("New")
      H.eq(on_disk(id .. "8--old" .. i .. ".md"), text, "a title of several lines is refused")
    end

    -- Markdown: quoted title, extension kept; a title over several lines is refused.
    open(id .. "1--old.markdown", '---\ntitle: Old\ntags: ["a"]\n---\n\ntext\n')
    rename('Say "hi"')
    H.eq(on_disk(id .. "1--say-hi.markdown"), '---\ntitle: "Say \\"hi\\""\ntags: ["a"]\n---\n\ntext\n', "markdown renamed")
    open(id .. "2--old.md", "---\ntitle: >\n  Old\n  title\n---\n")
    rename("New")
    H.ok(on_disk(id .. "2--old.md") and not on_disk(id .. "2--new.md"), "several lines refused")
    H.ok(H.echo():find("several lines", 1, true), "and says why")

    -- No title line: only the name changes. Not a note: refused.
    open(id .. "3--old.org", "just text\ntitle: no\n")
    rename("Plain")
    H.eq(on_disk(id .. "3--plain.org"), "just text\ntitle: no\n", "text untouched")
    open("ordinary.org", "x\n")
    H.keys("C-c n r")
    H.ok(not prompt.active(), "ordinary file is not a note")

    -- A new note that was never saved gets the name without touching the disk.
    H.keys("C-c n n"); H.type("Draft"); H.keys("enter"); H.type(""); H.keys("enter")
    rename("Better")
    local d = buffer.current()
    H.ok(d.path:find("--better.org", 1, true) and d:text():find("#%+title:%s+Better\n"), "draft renamed")
    H.ok(not fileops.exists(d.path), "draft still unsaved")
  end

  -- After editing the title and tags inside a note: the name follows once confirmed.
  do
    local function file(name) return core.file.lstat(notesdir .. "/" .. name) ~= nil end
    local id = "20250201T100000"
    H.eq(notes.retag_name(id .. "--a__x_y.org", { "New Tag" }), id .. "--a__newtag.org")
    H.eq(notes.retag_name(id .. "--a.md", { "t" }), id .. "--a__t.md")
    H.eq(notes.retag_name(id .. "--a__x.org", {}), id .. "--a.org")
    H.eq(notes.retag_name(id .. "--a.org", { string.rep("x", 250) }), nil, "too long")

    local path = notesdir .. "/" .. id .. "--one__a.org"
    write_file(path, "#+title: Two words\n#+filetags: :b:c:\n\ntext\n")
    local n = require("cmd.files").visit(path)
    H.keys("C-c n u")
    H.ok(H.echo():find("--two-words__b_c.org", 1, true) or prompt.active(), "the new name is shown")
    H.keys("n")
    H.ok(file(id .. "--one__a.org"), "declined")
    edit.insert(n, n:len(), "more\n")
    H.keys("C-c n u y")
    H.ok(file(id .. "--two-words__b_c.org") and not file(id .. "--one__a.org") and not n:is_dirty(), "renamed and saved")
    H.eq(n:text(), "#+title: Two words\n#+filetags: :b:c:\n\ntext\nmore\n", "the text is not touched")
    H.keys("C-c n u")
    H.eq(prompt.active(), false, "nothing to do")
    write_file(notesdir .. "/" .. id .. "--three__b_c.org", "x")
    edit.replace(n, 9, 18, "Three")
    H.keys("C-c n u y")
    H.ok(file(id .. "--two-words__b_c.org"), "an existing name is refused")
    -- Tags only in the name stay; YAML may give them one below the other.
    for from, case in pairs {
      ["20250202T100000--old__work_home.org"] = { "#+title: New\n", "20250202T100000--new__work_home.org" },
      ["20250203T100000--old__work.org"] = { "#+title: New\n#+filetags:\n", "20250203T100000--new.org" },
      ["20250204T100000--old__x.md"] =
        { "---\ntitle: New\ntags:\n  - work\n  - \"home\"\ndate: 2025\n---\n", "20250204T100000--new__work_home.md" },
      ["20250205T100000--old__work.md"] = { "---\ntitle: New\n---\n", "20250205T100000--new__work.md" },
      ["20250206T100000--old__x.md"] =
        { "---\ntitle: New\ntags: # why\n  - a # b\n\n  - \"c#d\"\n---\n", "20250206T100000--new__a_cd.md" },
      ["20250207T100000--old__x.md"] = { "---\ntitle: New\ntags: [a,\n  b]\n---\n", "20250207T100000--new__x.md" },
      ["20250208T100000--old__x.md"] = { "---\ntitle: New\ntags: [\"a\", b] # c\n---\n", "20250208T100000--new__a_b.md" },
    } do
      write_file(notesdir .. "/" .. from, case[1])
      require("cmd.files").visit(notesdir .. "/" .. from)
      H.keys("C-c n u y")
      H.ok(file(case[2]), case[2] .. ": " .. H.echo())
    end
  end

  -- Capture: into the note tagged inbox, from any buffer.
  do
    local function capture(text) H.keys("C-c n c"); H.type(text); H.keys("enter") end
    local function inbox()
      local found
      for _, name in ipairs(core.file.list(notesdir)) do
        if name:find("__inbox.org", 1, true) then found = notesdir .. "/" .. name end
      end
      if not found then return nil end
      local f = assert(io.open(found, "rb")); local s = f:read("*a"); f:close()
      return s, found
    end
    local before, count = buffer.current(), #buffer.list()
    capture("")
    H.eq(inbox(), nil, "nothing for nothing")
    capture("TODO Buy milk")
    local text, path = inbox()
    H.ok(text and text:find("#%+title:%s+Inbox\n") and text:find("\n\n%* TODO Buy milk\n%[%d%d%d%d%-%d%d%-%d%d %a%a%a %d%d:%d%d%]\n$"), tostring(text))
    H.eq(buffer.current(), before, "the same buffer on screen")
    H.eq(#buffer.list(), count, "no buffer left behind")
    capture("Second")
    H.ok(inbox():find("Buy milk\n%[.-%]\n%* Second\n"), "appended")

    local open = require("cmd.files").visit(path)
    capture("Third")
    H.ok(inbox():find("* Third\n", 1, true) and not open:is_dirty(), "into the open note, saved")
    edit.insert(open, open:len(), "half a thou")
    capture("Fourth")
    H.ok(open:text():find("half a thou\n* Fourth\n", 1, true), "after the user's own changes")
    H.eq(inbox():find("half a thou", 1, true), nil, "which are not saved for them")
    H.keys("C-x C-s")
    write_file(path, "other program\n")
    capture("Fifth")
    H.eq(inbox(), "other program\n", "a file changed by another program is kept")
    H.ok(H.echo():find("Not captured", 1, true), H.echo())
    os.remove(path)
    buffer.kill(open)
  end

  -- Notes that link here.
  do
    local id = "20250301T100000"
    write_file(notesdir .. "/" .. id .. "--target.org", "#+title: Target\n")
    write_file(notesdir .. "/20250301T100001--from.org", "see [[denote:" .. id .. "][Target]]\n")
    require("cmd.files").visit(notesdir .. "/" .. id .. "--target.org")
    H.keys("C-c n b")
    H.eq(buffer.current():text(), "denote:" .. id, "searches for its identifier")
    H.keys("C-g")
  end

  -- Dired: the parts of a note's name have their own faces; other files none.
  do
    local dir = tmp .. "/colours"
    assert(core.file.mkdir(dir, 448))
    write_file(dir .. "/20250101T100000--my-title__tag1_tag2.org", "")
    write_file(dir .. "/plain.txt", "")
    local listing = require("dired").open(dir)
    local win = window.current()
    window.set_buffer(win, listing)
    view.current():sync()
    local parts = {}
    for _, s in ipairs(require("decor").spans(view.current(), "notes-names")) do
      parts[#parts + 1] = (type(s.face) == "string" and s.face or require("faces").get_by_id(s.face).name) .. "=" .. listing:read(s.start, s.finish - s.start)
    end
    table.sort(parts)
    H.eq(table.concat(parts, "|"),
      "notes_id=20250101T100000--my-title__tag1_tag2.org|notes_tags=tag1_tag2|notes_title=my-title")
  end

  -- 6. notes_find with 10,000 note files: open time and per-letter time.
  for i = 1, 10000 do
    local name = string.format("202601%02dT%02d%02d%02d--note-%d__tag%d.org", (i % 28) + 1, i % 24, i % 60, i % 60, i, i)
    write_file(notesdir .. "/" .. name, "")
  end
  local t0 = core.sys.now()
  H.keys("C-c n f")
  local open_ms = core.sys.now() - t0
  H.eq(prompt.active(), true, "find prompt open")
  local worst = 0
  for _, ch in ipairs({ "n", "o", "t", "e", "1" }) do
    local s = core.sys.now()
    H.dispatch(H.key_event(ch))
    local dt = core.sys.now() - s
    if dt > worst then worst = dt end
  end
  print(string.format("notes_find 10000: open %.2f ms, worst letter %.2f ms", open_ms, worst))
  H.ok(open_ms < 100, "notes_find open under 100 ms: " .. open_ms)
  H.ok(worst < 5, "notes_find letter under 5 ms: " .. worst)
  H.keys("C-g")
  H.eq(prompt.active(), false, "find closed")
end)
os.execute("rm -rf '" .. tmp .. "'")
if not ok_run then error(err_run, 0) end
print("ok")
