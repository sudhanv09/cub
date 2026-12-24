-- actions: C-. on completion candidates and on the thing at point, built-in actions,
-- keeping a prompt open, cancelling, prompting actions, errors, undo and repeat.
jit.off()
local H = dofile("test/lua/helpers.lua")
local actions = require "actions"
local buffer = require "buffer"
local commands = require "commands"
local core = require "core"
local dired = require "dired"
local echo = require "echo"
local edit = require "edit"
local prompt = require "prompt"
local sources = require "completion_sources"
local view = require "view"
local window = require "window"

local ROOT = "build/test_actions_tmp"
os.execute("rm -rf " .. ROOT)
os.execute("mkdir -p " .. ROOT .. "/sub")
local function write(path, text)
  local f = assert(io.open(path, "wb"))
  f:write(text)
  f:close()
end
write(ROOT .. "/main.txt", "main\n")
write(ROOT .. "/target.txt", "target\n")
write(ROOT .. "/sub/child.txt", "child\n")

local scratch = buffer.get("*scratch*")
local function make_current(buf)
  view.current():set_buffer(buf)
  buffer.set_current(buf)
end
local function which_text()
  local wb = buffer.get("*which-key*")
  return wb and wb:text() or ""
end

-- API: define, list, universal first; custom error action.
do
  local seen = {}
  actions.define("zzact", "z", "zap", function(value, cand)
    seen.value, seen.cand = value, cand
  end)
  local list = actions.list("zzact")
  H.eq(list[1].key, "w", "universal copy comes first")
  H.eq(list[2].key, "i", "universal insert comes second")
  local z
  for _, a in ipairs(list) do if a.key == "z" then z = a end end
  H.ok(z and z.name == "zap", "defined action listed")
  H.ok(not pcall(actions.define, "x", "a b", "bad", function() end), "multi-key action refused")
  actions.define("zzact", "e", "boom", function() error("boom", 0) end)
end

-- M-x prompt: menu, cancel returns to the same input and selection, describe, copy,
-- insert with undo and repeat.
do
  H.set_text("X", 0)
  H.keys("M-x")
  H.type("open_fil")
  H.eq(H.selected(), "open_file", "M-x selection")
  H.keys("C-.")
  local txt = which_text()
  H.eq(txt:match("^([^\n]*)"), "Actions on command open_file:", "action menu names the target")
  H.ok(txt:find("describe_function", 1, true), "command menu lists describe_function")
  H.ok(txt:find("where_is", 1, true), "command menu lists where_is")
  H.ok(txt:find("set_key", 1, true), "command menu lists set_key")
  H.keys("escape")
  H.eq(H.minibuffer(), "M-x: open_fil", "escape returns to the prompt text")
  H.eq(H.selected(), "open_file", "escape returns to the same selection")
  H.keys("C-.")
  H.keys("C-g")
  H.eq(H.minibuffer(), "M-x: open_fil", "C-g returns to the prompt")
  H.eq(H.selected(), "open_file", "C-g keeps the selection")
  H.keys("C-.")
  H.keys("w")
  H.eq(core.sys.clip_get(), "open_file", "copy action copies the candidate")
  H.eq(H.minibuffer(), nil, "non-keep action cancels the prompt")

  -- describe action opens *Help*.
  H.keys("M-x")
  H.type("open_fil")
  H.keys("C-.")
  H.keys("d")
  local help = buffer.get("*Help*")
  H.ok(help ~= nil and help.alive ~= false, "*Help* shown")
  H.ok(help:text():find("open_file", 1, true), "describe_function showed the command")
  -- return to scratch
  local s = scratch
  make_current(s)
  H.set_text("X", 0)

  -- insert action, undo and repeat (C-x z).
  H.keys("M-x")
  H.type("open_file")
  H.keys("C-.")
  H.keys("i")
  H.eq(H.text(), "open_fileX", "insert action inserts at point")
  H.eq(commands.last, "actions_run", "action ran as a command")
  H.keys("C-x z")
  H.eq(H.text(), "open_fileopen_fileX", "repeat repeats the action")
  H.keys("C-/")
  H.eq(H.text(), "open_fileX", "undo reverses the repeated action")
  H.keys("C-/")
  H.eq(H.text(), "X", "undo reverses the first action")
end

-- Action error is displayed like a command error and the prompt is cancelled.
do
  local result = "unset"
  commands.define("zz_actions_prompt", function()
    result = prompt.read("pick", {
      source = { category = "zzact", candidates = function() return { { text = "v1" } } end },
    })
  end, "action test prompt")
  commands.run("zz_actions_prompt")
  H.eq(H.minibuffer(), "pick: ", "custom prompt open")
  H.keys("C-.")
  H.keys("e")
  H.eq(result, nil, "cancelled prompt returned nil")
  H.eq(H.minibuffer(), nil, "prompt closed after error")
  H.ok(H.echo():find("boom", 1, true), "action error echoed")
end

-- Buffer prompt: kill two buffers in a row keeping the prompt open; modified asks; rename
-- prompts; save; copy path.
do
  local a = buffer.new("act_a.txt", { path = ROOT .. "/act_a.txt" })
  local b = buffer.new("act_b.txt", { path = ROOT .. "/act_b.txt" })
  local s = scratch
  make_current(s)
  H.keys("C-x b")
  H.type("act_")
  H.eq(H.selected(), "act_a.txt", "buffer prompt selects act_a")
  H.keys("C-.")
  local txt = which_text()
  H.ok(txt:find("kill_buffer", 1, true), "buffer menu lists kill_buffer")
  H.ok(txt:find("switch_to_buffer_other_window", 1, true), "buffer menu lists switch other")
  H.ok(txt:find("copy_buffer_path", 1, true), "buffer menu lists copy path")
  H.keys("k")
  H.eq(a.alive, false, "first buffer killed")
  H.eq(H.minibuffer(), "switch to buffer: act_", "prompt stays open after kill")
  H.eq(H.selected(), "act_b.txt", "list refreshed to the next buffer")
  H.keys("C-.")
  H.keys("k")
  H.eq(b.alive, false, "second buffer killed")
  H.eq(H.minibuffer(), "switch to buffer: act_", "prompt still open")
  H.eq(H.completions(), nil, "no buffers left to list")
  H.keys("escape")
  H.eq(H.minibuffer(), nil, "escape closes the kept prompt")

  -- Modified buffer: kill asks, n keeps prompt and buffer, y kills; rename prompts.
  local c = buffer.new("act_c.txt", { path = ROOT .. "/act_c.txt" })
  edit.insert(c, 0, "dirty")
  make_current(s)
  H.keys("C-x b")
  H.type("act_c")
  H.keys("C-.")
  H.keys("k")
  H.eq(H.minibuffer(), "Kill modified buffer? (y/n): ", "modified kill asks")
  H.keys("n")
  H.eq(c.alive, true, "declined kill keeps the buffer")
  H.eq(H.minibuffer(), "switch to buffer: act_c", "prompt kept after decline")
  H.keys("C-.")
  H.keys("r")
  H.eq(H.minibuffer(), "Rename buffer: act_c.txt", "rename action prompts")
  H.keys("C-a C-k")
  H.type("renamed_c.txt")
  H.keys("enter")
  H.eq(c.name, "renamed_c.txt", "rename action renamed the buffer")
  H.eq(H.minibuffer(), nil, "original prompt cancelled before rename")

  -- Kill modified with yes keeps prompt.
  make_current(s)
  H.keys("C-x b")
  H.type("renamed_c")
  H.keys("C-.")
  H.keys("k")
  H.eq(H.minibuffer(), "Kill modified buffer? (y/n): ", "modified kill asks again")
  H.keys("y")
  H.eq(c.alive, false, "confirmed kill killed the buffer")
  H.eq(H.minibuffer(), "switch to buffer: renamed_c", "prompt kept after confirmed kill")
  H.keys("escape")

  -- Save action saves a buffer with a path.
  local d = buffer.new("act_d.txt", { path = ROOT .. "/act_d.txt" })
  edit.insert(d, 0, "hello")
  os.remove(ROOT .. "/act_d.txt")
  make_current(s)
  H.keys("C-x b")
  H.type("act_d")
  H.keys("C-.")
  H.keys("s")
  H.eq(d:is_dirty(), false, "save action saved")
  local f = io.open(ROOT .. "/act_d.txt", "rb")
  H.ok(f and f:read("*a") == "hello", "save action wrote the file")
  if f then f:close() end
  H.eq(H.minibuffer(), nil, "save cancelled the prompt")

  -- Copy path action.
  make_current(s)
  H.keys("C-x b")
  H.type("act_d")
  H.keys("C-.")
  H.keys("p")
  H.eq(core.sys.clip_get(), buffer.normalize_path(ROOT .. "/act_d.txt"), "copy path action")
  H.eq(H.minibuffer(), nil, "copy path cancelled the prompt")
end

-- File prompt: copy absolute/relative path, open in other window, Dired, delete asks.
do
  local main = buffer.new("main.txt", { path = ROOT .. "/main.txt" })
  make_current(main)
  H.keys("C-x C-f")
  H.type("target")
  H.eq(H.selected(), "target.txt", "file prompt selection")
  H.keys("C-.")
  local txt = which_text()
  H.ok(txt:find("find_file_other_window", 1, true), "file menu lists open other window")
  H.ok(txt:find("delete_file_and_buffer", 1, true), "file menu lists delete")
  H.ok(txt:find("dired", 1, true), "file menu lists dired")
  H.keys("a")
  local target_abs = buffer.normalize_path(ROOT .. "/target.txt")
  H.eq(core.sys.clip_get(), target_abs, "copy absolute path")
  H.eq(H.minibuffer(), nil, "file action cancelled prompt")

  H.keys("C-x C-f")
  H.type("target")
  H.keys("C-.")
  H.keys("l")
  local cwd = buffer.normalize_path(os.getenv("PWD") or ".")
  H.eq(core.sys.clip_get(), target_abs:sub(#cwd + 2), "copy relative path")

  local wins = #window.list()
  local origin_win = window.current()
  H.keys("C-x C-f")
  H.type("target")
  H.keys("C-.")
  H.keys("o")
  H.ok(#window.list() >= wins and window.current() ~= origin_win, "open other window used another window")
  H.eq(buffer.current().path, target_abs, "file opened in the other window")
  H.eq(H.minibuffer(), nil, "open other cancelled prompt")

  -- dired action opens the file's directory with the entry selected.
  H.keys("C-x C-f")
  H.type("target")
  H.keys("C-.")
  H.keys("j")
  local db = buffer.current()
  H.ok(db.dired ~= nil, "Dired buffer shown")
  H.eq(db.dired.dir, buffer.normalize_path(ROOT), "Dired at the file's directory")
  local line = db:byte_to_line(view.current():point())
  H.ok(db:line_text(line):find("target.txt", 1, true), "Dired selected the file entry")

  -- delete asks; n keeps file, y deletes.
  local copy = ROOT .. "/sub/child.txt"
  make_current(main)
  H.keys("C-x C-f")
  H.type("sub/child")
  H.keys("C-.")
  H.keys("d")
  H.eq(H.minibuffer(), "Delete " .. require("buffer").normalize_path(copy) .. " and kill its buffer? (y/n): ", "delete asks")
  H.keys("n")
  H.ok(io.open(copy, "rb") ~= nil, "declined delete kept the file")
  -- open target path from dired prompt instead: use open prompt for child again
  H.keys("C-x C-f")
  H.type("sub/child")
  H.keys("C-.")
  H.keys("d")
  H.keys("y")
  local f = io.open(copy, "rb")
  H.eq(f, nil, "confirmed delete removed the file")
  if f then f:close() end
end

-- A file action works on the file that is shown, whatever cub's working directory is.
do
  local root = buffer.normalize_path(ROOT)
  os.execute("mkdir -p '" .. ROOT .. "/proj/sub' '" .. ROOT .. "/~'")
  write(ROOT .. "/proj/sub/notes.txt", "project\n")
  write(ROOT .. "/~/tilde.txt", "tilde\n")
  write(ROOT .. "/cash$HOME.txt", "dollar\n")
  local notes = root .. "/proj/sub/notes.txt"
  local function copied(message, want)
    core.sys.clip_set("nothing copied")
    H.keys("C-.")
    H.keys("a")
    H.eq(core.sys.clip_get(), want, message)
  end
  local function generated(name, text, fields)
    local b = buffer.new(name, { special = true })
    make_current(b)
    H.set_text(text, 0)
    b.read_only = true
    for k, v in pairs(fields) do b[k] = v end
    return b
  end

  -- Project file list: names are relative to the project.
  make_current(scratch)
  commands.define("zz_actions_project", function()
    prompt.read("project file", {
      source = require("project").file_source(root .. "/proj", function(_, add, done)
        add({ notes })
        done()
      end),
    })
  end, "project file action test prompt")
  commands.run("zz_actions_project")
  copied("project file", notes)
  commands.run("zz_actions_project")
  H.keys("C-.")
  H.keys("d")
  H.eq(H.minibuffer(), "Delete " .. notes .. " and kill its buffer? (y/n): ", "delete names the project's file")
  H.keys("n")

  -- Names on disk are no shell text: "$HOME" and a directory "~" stay as they are.
  make_current(buffer.get("main.txt"))
  H.keys("C-x C-f")
  H.type("cash")
  copied("name with a dollar sign", root .. "/cash$HOME.txt")
  local db = dired.open(root .. "/~")
  make_current(db)
  view.current():set_point((dired.name_range(db, dired.line_of(db, "tilde.txt"))))
  copied("Dired in a directory named ~", root .. "/~/tilde.txt")

  -- Status buffer: the file of the line, also with spaces; other names are below the root.
  generated("*vcs: proj*", "  modified  my notes.txt\nsub/notes.txt\n", {
    vcs_repo = { root = root .. "/proj" },
    vcs = { lines = { { kind = "file", entry = { path = "my notes.txt" } }, { kind = "diff" } } },
  })
  view.current():set_point(15)
  copied("file line of the status buffer", root .. "/proj/my notes.txt")
  view.current():set_point(#"  modified  my notes.txt\n" + 1)
  copied("name in the status buffer", notes)

  -- Search results: the path part is the entry's file, the rest is text of that file.
  generated("*Grep actions*", "my notes.txt:3:1:see sub/notes.txt\n", {
    _grep_entries = { [0] = { abs = root .. "/proj/my notes.txt" } },
    _grep_state = { dir = root .. "/proj" },
  })
  copied("path of a search result", root .. "/proj/my notes.txt")
  view.current():set_point(#"my notes.txt:3:1:see s")
  copied("name inside a search result", notes)
  generated("*Dired Search actions*", "my notes.txt:3: text\n", {
    search_entries = { [0] = { path = root .. "/proj/my notes.txt" } },
    search_args = { "text", false, {}, root .. "/proj" },
  })
  copied("path of a Dired search result", root .. "/proj/my notes.txt")

  -- Shell output: names are relative to where the command ran.
  generated("*Shell actions*", "sub/notes.txt\n", { shell_dir = root .. "/proj" })
  copied("name in shell output", notes)

  -- A relative name whose directory is not known is text, not a file.
  generated("*Unknown actions*", "sub/notes.txt\n", {})
  H.keys("C-.")
  H.ok(not which_text():find("delete_file_and_buffer", 1, true), "no file actions without a directory")
  H.keys("escape")

  -- A candidate that does not say which file it is gets no file action.
  commands.define("zz_actions_vague", function()
    prompt.read("vague", {
      source = {
        category = "file",
        candidates = function() return { { text = "main.txt", data = { path = "main.txt" } } } end,
      },
    })
  end, "vague file action test prompt")
  commands.run("zz_actions_vague")
  copied("vague candidate", "nothing copied")
  H.ok(H.echo():find("main.txt", 1, true), "refusal names the candidate")
  make_current(scratch)
end

-- Line prompt: copy the chosen line.
do
  local lbuf = buffer.new("lines.txt")
  make_current(lbuf)
  H.set_text("alpha beta\nsecond line\n", 0)
  H.keys("M-s l")
  H.eq(H.selected(), "alpha beta", "line prompt selection")
  H.keys("C-.")
  H.ok(which_text():find("copy", 1, true), "line menu has copy")
  H.keys("w")
  H.eq(core.sys.clip_get(), "alpha beta", "line copy")
  H.eq(H.minibuffer(), nil, "line action cancelled prompt")
end

-- Point actions: region, URL, file name, symbol, Dired entry, Buffer List entry.
do
  local b = buffer.new("point.txt")
  make_current(b)
  H.set_text("hello world", 0)
  H.keys("C-space M-f")
  H.keys("C-.")
  H.ok(which_text():find("copy", 1, true), "region menu has copy")
  H.keys("w")
  H.eq(core.sys.clip_get(), "hello", "region copy")
  H.eq(H.selection() ~= nil, true, "region action did not destroy selection")
  H.keys("C-g")

  H.set_text("visit https://example.com/x now", 0)
  view.current():set_point(10)
  H.keys("C-.")
  local url_menu = which_text()
  H.ok(url_menu:find("copy", 1, true), "URL menu has copy")
  H.ok(not url_menu:find("find_file_other_window", 1, true), "URL menu has no file actions")
  H.keys("w")
  H.eq(core.sys.clip_get(), "https://example.com/x", "URL copy")

  H.set_text("see " .. ROOT .. "/main.txt, ok", 0)
  view.current():set_point(12)
  H.keys("C-.")
  H.ok(which_text():find("copy_absolute_path", 1, true), "file at point has file actions")
  H.keys("a")
  H.eq(core.sys.clip_get(), buffer.normalize_path(ROOT .. "/main.txt"), "file at point copy")

  H.set_text("hello world", 0)
  view.current():set_point(0)
  H.keys("C-.")
  H.ok(which_text():find("copy", 1, true) and not which_text():find("copy_absolute_path", 1, true),
    "symbol has no file actions")
  H.ok(which_text():find("definition", 1, true) and which_text():find("references", 1, true)
    and which_text():find("highlight", 1, true), "symbol actions")
  H.keys("h")
  H.eq(echo.last, "Highlighted hello", "highlight from the menu")
  H.keys("C-.")
  H.keys("w")
  H.eq(core.sys.clip_get(), "hello", "symbol copy")

  -- Empty line: nothing to act on, no menu.
  H.set_text("   ", 0)
  view.current():set_point(0)
  local before = echo.last
  H.keys("C-.")
  H.eq(buffer.get("*which-key*"), nil, "no menu without a thing at point")
  H.eq(echo.last, "Nothing to act on", "echo says nothing to act on")

  -- Dired entry.
  local db = dired.open(buffer.normalize_path(ROOT))
  make_current(db)
  local l = dired.line_of(db, "main.txt")
  local nr = dired.name_range(db, l)
  view.current():set_point(nr)
  H.keys("C-.")
  H.ok(which_text():find("copy_absolute_path", 1, true), "Dired entry has file actions")
  H.keys("a")
  H.eq(core.sys.clip_get(), buffer.normalize_path(ROOT .. "/main.txt"), "Dired entry copy")

  -- Buffer list entry.
  local target = buffer.new("blist_entry.txt", { path = ROOT .. "/blist_entry.txt" })
  make_current(scratch)
  H.keys("C-x C-b")
  local mb = buffer.current()
  local line
  for i = 0, mb:line_count() - 1 do
    if mb:line_text(i):find("blist_entry.txt", 1, true) then line = i break end
  end
  H.ok(line ~= nil, "buffer list has the entry")
  view.current():set_point(mb:line_to_byte(line))
  H.keys("C-.")
  H.ok(which_text():find("copy_buffer_path", 1, true), "Buffer List entry has buffer actions")
  H.keys("p")
  H.eq(core.sys.clip_get(), buffer.normalize_path(ROOT .. "/blist_entry.txt"),
    "Buffer List entry copy path")
end

-- The head line names its target and long targets are cut in the middle.
do
  local long = string.rep("x", 400) .. "-tail.txt"
  commands.define("zz_actions_long", function()
    prompt.read("pick", {
      source = {
        category = "buffer",
        candidates = function() return { { text = long } } end,
      },
    })
  end, "long action target test prompt")
  commands.run("zz_actions_long")
  H.keys("C-.")
  local head = which_text():match("^([^\n]*)")
  H.ok(head:sub(1, #"Actions on buffer ") == "Actions on buffer ", "buffer target named")
  H.ok(head:find("…", 1, true) ~= nil, "long target cut in the middle")
  H.ok(head:find("-tail.txt:$") ~= nil, "end of the target kept")
  H.ok(#head < #long, "head line shortened")
  H.keys("escape")
  H.keys("C-g")
  H.eq(H.minibuffer(), nil, "prompt closed")
end


os.execute("rm -rf " .. ROOT)
