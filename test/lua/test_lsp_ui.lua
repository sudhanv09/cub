-- What the user sees of a language server, against test/lua/fake_lsp.py --ui, and
-- against clangd when it is installed.
local H = dofile("test/lua/helpers.lua")
local ffi = require "ffi"
local core = require "core"
local proc = require "proc"
local buffer = require "buffer"
local edit = require "edit"
local undo = require "undo"
local commands = require "commands"
local decor = require "decor"
local faces = require "faces"
local echo = require "echo"
local window = require "window"
local lsp = require "lsp"
local diagnostics = require "lsp.diagnostics"
local hover = require "lsp.hover"

local cwd = os.getenv("PWD")
local FAKE = cwd .. "/test/lua/fake_lsp.py"
local root = os.tmpname()
os.remove(root)
assert(core.file.mkdir(root))

cub.config.lsp = true
cub.config.lsp_sync_delay_ms = 20
cub.config.lsp_linger_ms = 20
cub.config.lsp_diagnostic_delay_ms = 30
cub.config.autosave_idle_ms = 0

---------------------------------------------------------------------------
-- Helpers
---------------------------------------------------------------------------

local function dispatch(kind)
  local ev = ffi.new("CubEvent")
  ev.kind = kind
  ev.time_ms = core.sys.now()
  H.dispatch(ev)
end

local function pump(pred, what, ms)
  local deadline = core.proc.now() + (ms or 5000)
  while true do
    dispatch(core.EV.TIMER)
    local got = pred()
    if got then return got end
    if core.proc.now() > deadline then
      local log = buffer.get("*lsp-log*")
      error("timed out waiting for " .. what .. "; echo: " .. H.echo() .. "\n" .. (log and log:text() or ""), 2)
    end
    if core.proc.wait(2) then dispatch(core.EV.PROC) end
  end
end

local function idle(ms)
  local deadline = core.proc.now() + ms
  pump(function() return core.proc.now() > deadline end, "time", ms + 1000)
end

local function write_file(path, content)
  local f = assert(io.open(path, "wb"))
  f:write(content)
  f:close()
end

local function read_file(path)
  local f = io.open(path, "rb")
  local s = f and f:read("*a")
  if f then f:close() end
  return s
end

local n = 0
local function project(files)
  n = n + 1
  local dir = root .. "/p" .. n
  assert(core.file.mkdir(dir))
  assert(core.file.mkdir(dir .. "/.git"))
  for name, content in pairs(files) do write_file(dir .. "/" .. name, content) end
  return dir
end

local function fake(name, args)
  local spec = { name = name, cmd = { "python3", FAKE, "--name", name, "--ui" }, root_markers = { ".git" } }
  for _, a in ipairs(args or {}) do spec.cmd[#spec.cmd + 1] = a end
  return spec
end

local function use(...)
  local list = { ... }
  cub.config.lsp_servers = { ["text-mode"] = list[1] and list or { fake("fake") } }
end

local function open(path)
  commands.run(function() require("cmd.files").visit(path) end)
  return buffer.current()
end

local function ready(buf, count)
  pump(function()
    local list = lsp.clients(buf)
    if #list < (count or 1) then return false end
    for _, c in ipairs(list) do
      if c.state ~= "ready" or not c.docs[buf].open then return false end
    end
    return true
  end, "the server of " .. buf.name)
  return buf
end

local function counted(buf, k)
  pump(function() return #diagnostics.of(buf) == k end, k .. " diagnostics, have " .. #diagnostics.of(buf))
end

-- Point before the first `needle` after byte `from`.
local function at(needle, from)
  local pos = assert(H.buf():find(needle, from or 0), needle)
  H.view():set_point(pos)
  dispatch(core.EV.TIMER)
  return pos
end

local function underlines(buf)
  local out, names = {}, {}
  for _, kind in ipairs { "error", "warning", "info", "hint" } do names[faces.id("diagnostic_" .. kind)] = kind end
  for _, s in ipairs(decor.spans(buf, "lsp_diagnostics")) do
    out[#out + 1] = buf:read(s.start, s.finish - s.start) .. ":" .. names[s.face]
  end
  return table.concat(out, " ")
end

local function mode_line()
  dispatch(core.EV.TIMER)
  return select(2, H.mode_line())
end

local function in_prompt() return require("minibuffer").depth() > 0 end

local function prompt(label)
  pump(in_prompt, "the prompt " .. label)
  H.ok(H.minibuffer():find(label, 1, true), H.minibuffer())
end

-- The rows of the candidate list, joined with "|".
local function rows() return ((H.completions() or ""):gsub("\n", "|")) end

local function close_all()
  while in_prompt() do H.keys("C-g") end
  window.delete_others()
  for _, b in ipairs(buffer.list()) do
    if b.path or b.name == "*Diagnostics*" then
      undo.mark_saved(b)
      buffer.kill(b)
    end
  end
  pump(function() return proc.wait(nil, 0) end, "servers to end")
  echo.show("")
end

local tests = {}
local function test(name, fn) tests[#tests + 1] = { name, fn } end

---------------------------------------------------------------------------
-- Diagnostics
---------------------------------------------------------------------------

test("diagnostics: underlines, counts, echo, edits, outdated, next and previous", function()
  use()
  local dir = project { ["a.txt"] = "start\nan ERR here\nWARN and HINT\n\nlast INFO\n" }
  local buf = ready(open(dir .. "/a.txt"))
  counted(buf, 4)
  H.eq(underlines(buf), "ERR:error WARN:warning HINT:hint INFO:info")
  H.ok(mode_line():find("E1 W1 I1 H1", 1, true), mode_line())

  -- the message of the line after a rest, not over a prompt or a newer message
  echo.show("")
  at("here")
  H.eq(H.echo(), "")
  pump(function() return H.echo() == "error: ERR found by fake (fake c-err)" end, "the message")
  H.keys("down")
  pump(function() return H.echo():match("^warning:") end, "the next line's message")
  H.keys("down")
  H.eq(H.echo(), "", "gone with its line")
  at("here")
  echo.show("something else")
  idle(80)
  H.eq(H.echo(), "something else")
  H.keys("left")
  commands.run(function() require("prompt").read("busy") end)
  local shown = H.echo()
  idle(80)
  H.eq(H.echo(), shown, "never over a prompt")
  H.keys("C-g")

  -- places follow edits until the server answers again
  cub.config.lsp_sync_delay_ms = 60000
  at("start")
  H.type("new line")
  H.keys("enter")
  H.eq(underlines(buf), "ERR:error WARN:warning HINT:hint INFO:info")
  at("RR")
  H.type("x")
  H.eq(diagnostics.of(buf)[1].e - diagnostics.of(buf)[1].s, 4, "grown with the text")

  -- outdated: an older version, and the current version of a text changed since
  local c = lsp.clients(buf)[1]
  local uri = c.docs[buf].uri
  local function publish(version)
    hooks = require "hooks"
    hooks.run("lsp_notification", c, "textDocument/publishDiagnostics", { uri = uri, version = version, diagnostics = {} })
  end
  publish(c.docs[buf].version)
  H.eq(#diagnostics.of(buf), 4)
  lsp.flush(buf)
  publish(c.docs[buf].version - 1)
  H.eq(#diagnostics.of(buf), 4)
  cub.config.lsp_sync_delay_ms = 20
  -- the edit broke "ERR": the new ones say so
  counted(buf, 3)

  H.view():set_point(0)
  H.keys("M-g n")
  H.eq(buf:read(H.point(), 4), "WARN")
  H.ok(H.echo():match("^warning:"), H.echo())
  H.keys("M-2 M-g n")
  H.eq(buf:read(H.point(), 4), "INFO")
  H.keys("M-g n")
  H.eq(buf:read(H.point(), 4), "WARN")
  H.ok(H.echo():match("^Wrapped: warning"), H.echo())
  H.keys("M-g p")
  H.eq(buf:read(H.point(), 4), "INFO")
  close_all()
end)

test("messages at line ends: point's line, all, none, and not while typing", function()
  use()
  local dir = project { ["a.txt"] = "ok\nWARN then ERR\nHINT\n" }
  local buf = ready(open(dir .. "/a.txt"))
  counted(buf, 3)
  local function messages()
    dispatch(core.EV.TIMER)
    local out = {}
    for _, item in ipairs(require("inline").items(buf, "lsp_diagnostics")) do
      out[#out + 1] = buf:byte_to_line(item.pos) .. " " .. item.text
      H.eq(item.kind, "end")
    end
    return table.concat(out, ", ")
  end
  local text = buf:text()
  H.eq(messages(), "", "point's line has none")
  H.keys("down")
  H.eq(messages(), "1 ERR found by fake", "the worst of the line")
  H.keys("down")
  H.eq(messages(), "2 HINT found by fake")
  H.eq(buf:text(), text)

  H.keys("up")
  cub.config.lsp_diagnostic_delay_ms = 200
  H.type("x")
  H.eq(messages(), "", "away while the line is typed on")
  H.type("y")
  H.eq(messages(), "")
  pump(function() return messages() == "1 ERR found by fake" end, "the message to come back")
  cub.config.lsp_diagnostic_delay_ms = 30

  cub.config.lsp_inline_diagnostics = "all"
  H.eq(messages(), "1 ERR found by fake, 2 HINT found by fake")
  H.type("z")
  H.eq(messages(), "2 HINT found by fake", "the other lines keep theirs")
  cub.config.lsp_inline_diagnostics = false
  H.eq(messages(), "")
  cub.config.lsp_inline_diagnostics = "line"
  idle(100)
  H.eq(messages(), "1 ERR found by fake")
  commands.run("lsp_stop")
  counted(buf, 0)
  H.eq(messages(), "")
  close_all()
end)

test("diagnostics of two servers, and pulled ones", function()
  use(fake("pushes"), fake("pulls", { "--pull", "--encoding", "utf-8" }))
  local dir = project { ["a.txt"] = "é𝄞 ERR\n" }
  local buf = ready(open(dir .. "/a.txt"), 2)
  counted(buf, 2)
  H.eq(underlines(buf), "ERR:error ERR:error", "both encodings")
  H.ok(mode_line():find("E2", 1, true))
  H.view():set_point(buf:len())
  H.type("WARN")
  counted(buf, 4)
  -- nothing changes for this edit: the pulled report is "unchanged" and stays
  at("é")
  H.type(" ")
  lsp.flush(buf)
  idle(100)
  H.eq(#diagnostics.of(buf), 4)
  commands.run("lsp_stop")
  counted(buf, 0)
  H.eq(underlines(buf), "")
  H.ok(not mode_line():find("E2", 1, true))
  close_all()
end)

test("diagnostic lists with preview, and of the project", function()
  use()
  local dir = project { ["a.txt"] = "x\nERR one\nWARN two\n", ["lib.txt"] = "def y\nERR in lib\n" }
  local of_lib
  local hook = require("hooks").add("lsp_notification", function(_, _, params)
    of_lib = of_lib or params.uri == lsp.uri(dir .. "/lib.txt")
  end)
  local buf = ready(open(dir .. "/a.txt"))
  counted(buf, 2)
  pump(function() return of_lib end, "the report about lib.txt")
  require("hooks").remove("lsp_notification", hook)

  commands.run("lsp_diagnostics")
  local list = buffer.current()
  H.eq(list.name, "*Diagnostics*")
  H.eq(list:text(), "a.txt:2:1: error: ERR found by fake\na.txt:3:1: warning: WARN found by fake")
  H.keys("n enter")
  H.eq(buffer.current(), buf)
  H.eq(buf:byte_to_line(H.point()), 2)
  window.delete_others()

  commands.run("lsp_project_diagnostics")
  list = buffer.current()
  H.eq(list:line_count(), 3, list:text())
  H.ok(list:text():find("lib.txt:2:1: error", 1, true))
  H.keys("n n enter")
  H.eq(buffer.current().path, dir .. "/lib.txt")
  H.eq(buffer.current():byte_to_line(H.point()), 1)
  buffer.kill(buffer.current())
  window.delete_others()
  window.current().view:set_buffer(buf)
  buffer.set_current(buf)
  H.view():set_point(0)

  H.keys("C-u")
  H.keys("M-g d")
  prompt("diagnostic")
  H.eq(rows(), "E ERR found by fake|W WARN found by fake|E ERR found by fake")
  H.keys("down down")
  local preview = window.current().view
  H.eq(preview.buf.path, dir .. "/lib.txt", "previewed")
  H.eq(#lsp.clients(preview.buf), 0)
  H.keys("enter")
  H.eq(buffer.current().path, dir .. "/lib.txt")
  H.eq(buffer.current():byte_to_line(H.point()), 1)
  close_all()
end)

---------------------------------------------------------------------------
-- Going places
---------------------------------------------------------------------------

test("definition and references: jump, list with preview, back", function()
  use()
  local dir = project {
    ["a.txt"] = "def one\nuse one two\ndef two\n  def two\n",
    ["lib.txt"] = "\n\nsee one here\n",
  }
  local buf = ready(open(dir .. "/a.txt"))
  local from = at("one two")
  H.keys("M-.")
  pump(function() return H.point() ~= from end, "the definition")
  H.eq(H.point(), 4)
  H.keys("M-,")
  H.eq(H.point(), from, "back")

  H.keys("M-?")
  prompt("references")
  H.eq(rows(), "def one|use one two|see one here")
  H.keys("down down")
  H.eq(window.current().view.buf.path, dir .. "/lib.txt")
  H.keys("C-g")
  H.eq(window.current().view.buf, buf)
  H.eq(H.point(), from)
  H.eq(buffer.find_by_path(dir .. "/lib.txt"), nil, "the preview's buffer is gone")
  H.keys("M-?")
  prompt("references")
  H.keys("down down enter")
  H.eq(buffer.current().path, dir .. "/lib.txt")
  H.eq(buffer.current():byte_to_line(H.point()), 2)
  H.keys("M-,")
  H.eq(buffer.current(), buf)
  H.eq(H.point(), from)

  at("two")
  H.keys("M-.")
  prompt("definition")
  H.eq(rows(), "def two|def two")
  H.keys("C-g")

  for _, command in ipairs { "lsp_declaration", "lsp_implementation", "lsp_type_definition" } do
    local here = at("one two")
    commands.run(command)
    pump(function() return H.point() ~= here end, command)
    H.eq(H.point(), 4)
    H.keys("M-,")
  end

  at("use")
  H.keys("M-.")
  pump(function() return H.echo() == "No definition found" end, "nothing")
  close_all()
  cub.config.lsp_servers = { ["text-mode"] = false }
  buf = open(dir .. "/a.txt")
  H.keys("M-?")
  H.eq(H.echo(), "No language server for this buffer")
  close_all()
end)

test("two servers: one place is one jump, documentation of both", function()
  use(fake("one"), fake("two", { "--encoding", "utf-8" }))
  local dir = project { ["a.txt"] = "é def one\né use one\n" }
  local buf = ready(open(dir .. "/a.txt"), 2)
  local from = at("one", 8)
  H.keys("M-.")
  pump(function() return H.point() ~= from end, "the definition")
  H.ok(not in_prompt())
  H.eq(H.point(), buf:find("one", 0))
  H.keys("C-c l h")
  local s = pump(function() return hover.state() end, "the popup")
  local all = {}
  dispatch(core.EV.TIMER)
  s = hover.state()
  for _, l in ipairs(s.lines) do all[#all + 1] = l.text end
  local content = table.concat(all, "\n")
  H.ok(content:find("of one,", 1, true) and content:find("of two,", 1, true), content)
  close_all()
end)

test("an answer arriving after point moved is dropped", function()
  use(fake("slow", { "--ui-delay", "150" }))
  local dir = project { ["a.txt"] = "def one\nuse one\n" }
  ready(open(dir .. "/a.txt"))
  local from = at("one", 8)
  H.keys("M-.")
  H.keys("right")
  idle(300)
  H.eq(H.point(), from + 1)
  commands.run("lsp_hover")
  H.keys("left")
  idle(300)
  H.eq(hover.state(), nil)
  commands.run("lsp_symbols")
  H.type("z")
  idle(300)
  H.ok(not in_prompt())
  commands.run("lsp_format")
  H.type("z")
  idle(300)
  H.eq(H.buf():text(), "def one\nuse zzone\n")
  close_all()
end)

test("symbols of the file and of the workspace", function()
  use(fake("one"), fake("two"))
  local dir = project {
    ["a.txt"] = "def alpha\n  def beta\nx\ndef gamma\n",
    ["lib.txt"] = "def delta\ndef gadget\n",
  }
  local buf = ready(open(dir .. "/a.txt"), 2)
  H.keys("M-g i")
  prompt("symbol")
  H.eq(rows(), "alpha|  beta|gamma", "one server's view")
  H.keys("down down")
  H.eq(window.current().view:point(), assert(buf:find("gamma", 0)))
  H.keys("enter")
  H.eq(H.point(), buf:find("gamma", 0))
  H.keys("M-,")
  H.eq(H.point(), 0)

  commands.run("lsp_workspace_symbols")
  prompt("workspace symbol")
  H.eq(rows(), "")
  H.type("ga")
  pump(function() return rows() ~= "" end, "symbols")
  H.ok(rows():find("gamma", 1, true) and rows():find("gadget", 1, true), rows())
  -- the server's matching, not the list's: "gm" is found in "gamma"
  H.keys("backspace")
  H.type("m")
  pump(function() return rows():match("^gamma") and not rows():find("gadget") end, "gm")
  H.keys("enter")
  H.eq(H.point(), buf:find("gamma", 0))
  close_all()
end)

---------------------------------------------------------------------------
-- Documentation
---------------------------------------------------------------------------

test("markdown of the hover popup", function()
  local function lines(md)
    local out = {}
    for i, l in ipairs(hover.render(md)) do
      local faces = {}
      for _, s in ipairs(l.spans) do faces[#faces + 1] = s.face .. "=" .. l.text:sub(s.s + 1, s.e) end
      out[i] = l.text .. (#faces > 0 and " {" .. table.concat(faces, " ") .. "}" or "")
    end
    return table.concat(out, "\n")
  end
  H.eq(lines("## Title\n\n\n```c\nint a_b; *x*\n```\nA `co*de` and **bold** *it* [a](b) snake_case_name 2 * 3\n\\*no\\*\n---\n"),
    "Title {completion_match=Title}\n\nint a_b; *x* {code=int a_b; *x*}\n"
    .. "A co*de and bold it a snake_case_name 2 * 3 {code=co*de strong=bold emphasis=it link=a}\n"
    .. "*no*\n──────── {shadow=────────}")
end)

test("hover popup shows the diagnostics at point above the documentation", function()
  use()
  local dir = project { ["a.txt"] = "an ERR x\n" }
  local buf = ready(open(dir .. "/a.txt"))
  counted(buf, 1)
  at("ERR")
  H.keys("C-c l h")
  local s = pump(function()
    dispatch(core.EV.TIMER)
    local s = hover.state()
    return s and s.rect and s
  end, "the popup")
  H.eq(s.lines[1].text, "error: ERR found by fake (fake c-err)")
  local span = s.lines[1].spans[1]
  H.eq(span.face, "diagnostic_error_text")
  H.eq(span.s, 0)
  H.eq(span.e, #s.lines[1].text)
  H.eq(s.lines[2].text, "")
  H.eq(s.lines[3].text, "ERR")
  -- Elsewhere on the line: the same diagnostic as in the echo area.
  H.keys("C-g")
  at("x")
  H.keys("C-c l h")
  s = pump(function()
    dispatch(core.EV.TIMER)
    local s = hover.state()
    return s and s.rect and s
  end, "the popup elsewhere on the line")
  H.eq(s.lines[1].text, "error: ERR found by fake (fake c-err)")
  H.eq(s.lines[3].text, "x")
  close_all()
end)

test("hover popup shows just the diagnostic when there is no documentation", function()
  use(fake("nodoc", { "--no-ui-doc" }))
  local dir = project { ["a.txt"] = "an WARN x\n" }
  local buf = ready(open(dir .. "/a.txt"))
  counted(buf, 1)
  at("WARN")
  H.keys("C-c l h")
  local s = pump(function()
    dispatch(core.EV.TIMER)
    local s = hover.state()
    return s and s.rect and s
  end, "the popup")
  H.eq(#s.lines, 1)
  H.eq(s.lines[1].text, "warning: WARN found by nodoc (nodoc c-warn)")
  H.eq(s.lines[1].spans[1].face, "diagnostic_warning_text")
  H.eq(H.echo(), "", "not No documentation here")
  close_all()
end)

test("hover popup at point, scrolled, closed by the next command", function()
  use()
  local dir = project { ["a.txt"] = "word\n" }
  ready(open(dir .. "/a.txt"))
  H.keys("C-c l h")
  local s = pump(function()
    dispatch(core.EV.TIMER)
    local s = hover.state()
    return s and s.rect and s
  end, "the popup")
  H.eq(s.lines[1].text, "word")
  H.eq(s.lines[2].text, "int word;")
  H.eq(s.top, 1)
  H.ok(s.rows <= 15 and s.rows < #s.lines)
  H.keys("C-v")
  H.eq(hover.state().top, s.rows)
  H.keys("M-v")
  H.eq(hover.state().top, 1)
  hover.scroll(1000)
  H.eq(hover.state().top, #s.lines - s.rows + 1)
  H.keys("right")
  H.eq(hover.state(), nil)
  H.keys("C-c l h")
  pump(function() return hover.state() end, "the popup")
  H.keys("C-g")
  H.eq(hover.state(), nil)
  H.eq(H.text(), "word\n")
  close_all()
end)

test("signature help while arguments are typed", function()
  use()
  local dir = project { ["a.txt"] = "\n" }
  ready(open(dir .. "/a.txt"))
  H.type("f(")
  pump(function() return H.echo() == "f([int a], int b)" end, "the signature")
  H.type("1,")
  pump(function() return H.echo() == "f(int a, [int b])" end, "the second parameter")
  H.type("2)")
  pump(function() return H.echo() == "" end, "gone after the call")
  H.type("\ng(")
  pump(function() return H.echo() ~= "" end, "again")
  H.keys("up")
  H.eq(H.echo(), "")
  close_all()
end)

---------------------------------------------------------------------------
-- Changing
---------------------------------------------------------------------------

test("rename: across files, one undo step, refused and stale", function()
  use()
  local dir = project { ["a.txt"] = "def old\nold old\n", ["lib.txt"] = "old lib\n" }
  local buf = ready(open(dir .. "/a.txt"))
  at("def")
  H.keys("C-c l r")
  pump(function() return H.echo() == "Nothing here can be renamed" end, "refusal")
  at("old")
  H.keys("C-c l r")
  prompt("rename to")
  H.eq(require("minibuffer").active().buf:text(), "old")
  H.keys("C-a C-k")
  H.type("young")
  H.keys("enter")
  pump(function() return buf:text() == "def young\nyoung young\n" end, "the rename")
  H.ok(H.echo():match("Edited 1 file not open before"), H.echo())
  local lib = assert(buffer.find_by_path(dir .. "/lib.txt"))
  H.eq(lib:text(), "young lib\n")
  H.ok(lib:is_dirty())
  H.keys("C-/")
  H.eq(buf:text(), "def old\nold old\n", "one step")
  close_all()

  use(fake("slow", { "--ui-delay", "100" }))
  buf = ready(open(dir .. "/a.txt"))
  at("old")
  H.keys("C-c l r")
  prompt("rename to")
  H.type("er")
  H.keys("enter")
  H.type("z")
  idle(250)
  H.eq(buf:text(), "def zold\nold old\n", "an answer for the old text is dropped")
  close_all()
end)

test("code actions: a resolved edit for changed text is dropped", function()
  use(fake("slow", { "--ui-delay", "100" }))
  local dir = project { ["a.txt"] = "an ERR x\n" }
  local buf = ready(open(dir .. "/a.txt"))
  H.view():set_point(0)
  H.keys("C-c l a")
  prompt("code action")
  H.type("Lazy")
  H.keys("enter")
  H.type("typed ")
  pump(function() return H.echo():find("changed", 1, true) end, "the drop", 3000)
  H.eq(buf:text(), "typed an ERR x\n")
  close_all()
end)

test("code actions: a command's edit for changed text is dropped", function()
  use(fake("slow", { "--command-delay", "150" }))
  local dir = project { ["a.txt"] = "an ERR x\n" }
  local buf = ready(open(dir .. "/a.txt"))
  H.view():set_point(0)
  H.keys("C-c l a")
  prompt("code action")
  H.type("Wrap")
  H.keys("enter")
  H.type("typed ")
  pump(function() return H.echo():find("changed", 1, true) end, "the drop", 3000)
  H.eq(buf:text(), "typed an ERR x\n")
  close_all()
end)

test("code actions: an edit, a command, one to resolve", function()
  use()
  local dir = project { ["a.txt"] = "an ERR x\n" }
  local buf = ready(open(dir .. "/a.txt"))
  counted(buf, 1)
  local function act(title)
    H.view():set_point(0)
    H.keys("C-c l a")
    prompt("code action")
    H.eq(rows(), "Fix c-err|Wrap it|Lazy")
    H.type(title)
    H.keys("enter")
  end
  act("Fix")
  H.eq(buf:text(), "an ok x\n")
  H.keys("C-/")
  counted(buf, 1)
  act("Wrap")
  pump(function() return buf:text() == "an ERR x\nwrapped\n" end, "the command's edit")
  counted(buf, 1)
  act("Lazy")
  pump(function() return buf:text():match("^resolved\n") end, "the resolved edit")
  close_all()
end)

test("format the buffer or the region, point stays", function()
  use()
  local dir = project { ["a.txt"] = "one   \ntwo é   \nthree   \n" }
  local buf = ready(open(dir .. "/a.txt"))
  at("é")
  H.keys("C-c l f")
  pump(function() return buf:text() == "one\ntwo é\nthree\n" end, "formatting")
  H.eq(H.echo(), "Formatted")
  H.eq(buf:read(H.point(), 2), "é")
  H.keys("C-c l f")
  pump(function() return H.echo() == "Already formatted" end, "nothing to do")
  H.keys("C-/")
  H.eq(buf:text(), "one   \ntwo é   \nthree   \n")
  H.view():set_point(0)
  H.keys("C-space down C-c l f")
  pump(function() return buf:text() == "one\ntwo é   \nthree   \n" end, "the region alone")
  close_all()
end)

---------------------------------------------------------------------------
-- A real server
---------------------------------------------------------------------------

test("lone \\r: diagnostics and navigation show no wrong places", function()
  use(fake("cr", { "--cr-lines" }))
  local dir = project {
    ["a.txt"] = "x = 1\rWARN here\nERR later\n",
    ["lib.txt"] = "x\rdef foo\ruse foo\n",
  }
  local buf = ready(open(dir .. "/a.txt"))
  pump(function() return H.echo():find("lone", 1, true) end, "the reason")
  H.eq(#diagnostics.of(buf), 0)
  H.eq(underlines(buf), "")
  local lib = ready(open(dir .. "/lib.txt"))
  local use_pos = assert(lib:find("foo", 10))
  H.view():set_point(use_pos)
  dispatch(core.EV.TIMER)
  H.keys("M-.")
  pump(function() return H.echo():find("lone", 1, true) end, "the refusal")
  H.eq(H.point(), use_pos, "no wrong jump")
  close_all()
end)

test("ruff: formatting keeps invalid UTF-8 bytes", function()
  local probe = proc.start { cmd = { "ruff", "--version" } }
  if not probe then
    print("SKIP ruff is not installed")
    return
  end
  proc.wait(probe, 10000)
  local dir = project { ["a.py"] = "x  =  1  # caf\xe9 au lait\n" }
  cub.config.lsp_servers = { ["python-mode"] = { { name = "ruff", cmd = { "ruff", "server" } } } }
  local buf = ready(open(dir .. "/a.py"))
  H.keys("C-c l f")
  pump(function() return H.echo() == "Formatted" end, "formatting")
  H.eq(buf:text(), "x = 1  # caf\xe9 au lait\n")
  close_all()
end)

test("clangd: two renames in a row over files the first opened", function()
  local probe = proc.start { cmd = { "clangd", "--version" } }
  if not probe then
    print("SKIP clangd is not installed")
    return
  end
  proc.wait(probe, 10000)
  local dir = project {
    ["h.h"] = "int foo(int x);\nextern int total;\n",
    ["a.c"] = "#include \"h.h\"\nint foo(int x) { return x + 1; }\nint total = 0;\n",
    ["b.c"] = "#include \"h.h\"\nint use(void) {\n  total = foo(1) + foo(2) + total;\n  return total;\n}\n",
  }
  write_file(dir .. "/compile_commands.json", ([[
[
  {"directory": "%s", "command": "clang -xc a.c", "file": "a.c"},
  {"directory": "%s", "command": "clang -xc b.c", "file": "b.c"}
]
]]):format(dir, dir))
  cub.config.lsp_servers = { ["c-mode"] = { { name = "clangd", cmd = { "clangd", "--enable-config=false" } } } }
  local buf = ready(open(dir .. "/a.c"))
  idle(1000)
  local function rename(needle, to)
    at(needle)
    H.keys("C-c l r")
    prompt("rename to")
    H.keys("C-a C-k")
    H.type(to)
    H.keys("enter")
  end
  rename("foo", "compute_checksum_value")
  pump(function()
    local b = buffer.find_by_path(dir .. "/b.c")
    return b and b:find("compute_checksum_value", 0)
  end, "the first rename", 20000)
  rename("total", "sum")
  local b = assert(buffer.find_by_path(dir .. "/b.c"))
  local h = assert(buffer.find_by_path(dir .. "/h.h"))
  pump(function()
    return b:find("sum = compute_checksum_value(1) + compute_checksum_value(2) + sum;", 0)
      and h:find("extern int sum;", 0)
  end, "the second rename", 20000)
  H.ok(b:find("return sum;", 0), b:text())
  H.ok(b:is_dirty() and h:is_dirty())
  H.ok(not read_file(dir .. "/h.h"):find("compute_checksum", 1, true), "disk untouched")
  close_all()
end)

test("clangd: diagnostics, definition, hover, symbols, rename", function()
  local probe = proc.start { cmd = { "clangd", "--version" } }
  if not probe then
    print("SKIP clangd is not installed")
    return
  end
  proc.wait(probe, 10000)
  local dir = project {
    ["compile_flags.txt"] = "-xc\n",
    ["m.c"] = "/* Twice x. */\nint twice(int x) { return 2 * x; }\n\nint main(void) {\n  return twice(y);\n}\n",
  }
  cub.config.lsp_servers = { ["c-mode"] = { { name = "clangd", cmd = { "clangd", "--enable-config=false" } } } }
  local buf = ready(open(dir .. "/m.c"))
  pump(function() return #diagnostics.of(buf) == 1 end, "the error", 20000)
  H.ok(underlines(buf) == "y:error", underlines(buf))
  H.ok(mode_line():find("E1", 1, true))
  H.view():set_point(0)
  H.keys("M-g n")
  H.ok(H.echo():match("^error: .*undeclared"), H.echo())
  H.keys("delete")
  H.type("21")
  pump(function() return #diagnostics.of(buf) == 0 end, "the error to go", 20000)

  local call = at("twice(21)")
  H.keys("M-.")
  pump(function() return H.point() ~= call end, "the definition", 20000)
  H.eq(buf:read(H.point(), 5), "twice")
  H.keys("C-c l h")
  local s = pump(function() return hover.state() end, "hover", 20000)
  local all = {}
  for _, l in ipairs(hover.render("")) do all[#all + 1] = l.text end
  dispatch(core.EV.TIMER)
  s = hover.state()
  for _, l in ipairs(s.lines) do all[#all + 1] = l.text end
  H.ok(table.concat(all, "\n"):find("Twice x", 1, true), table.concat(all, "\n"))
  H.keys("C-g")
  H.keys("M-g i")
  prompt("symbol")
  H.eq(rows(), "twice|main")
  H.keys("C-g")
  H.keys("C-c l r")
  prompt("rename to")
  H.keys("C-a C-k")
  H.type("double_of")
  H.keys("enter")
  pump(function() return buf:find("double_of(21)", 0) end, "the rename", 20000)
  H.ok(buf:find("int double_of(int x)", 0))
  close_all()
end)

test("a failing diagnostics or navigate work job does not block later large lists", function()
  use()
  local lines = {}
  for i = 1, 220 do lines[i] = "line " .. i end
  local dir = project { ["big.txt"] = table.concat(lines, "\n") .. "\n" }
  local buf = ready(open(dir .. "/big.txt"))
  local c = lsp.clients(buf)[1]
  local hooks = require "hooks"

  -- 1. Diagnostics queue: >200 items with a malformed range throws inside job.step.
  local bad = {}
  for i = 1, 210 do
    bad[i] = {
      range = i == 1 and {} or { start = { line = i - 1, character = 0 }, ["end"] = { line = i - 1, character = 4 } },
      severity = 1,
      message = "bad " .. i,
    }
  end
  hooks.run("lsp_notification", c, "textDocument/publishDiagnostics", {
    uri = c.docs[buf].uri, diagnostics = bad,
  })
  pump(function() return H.echo():find("lsp:", 1, true) end, "diagnostics failure logged")

  local good = {}
  for i = 1, 210 do
    good[i] = {
      range = { start = { line = i - 1, character = 0 }, ["end"] = { line = i - 1, character = 4 } },
      severity = 1,
      message = "good " .. i,
    }
  end
  hooks.run("lsp_notification", c, "textDocument/publishDiagnostics", {
    uri = c.docs[buf].uri, diagnostics = good,
  })
  pump(function() return #diagnostics.of(buf) == 210 end, "later large diagnostics list still ran")

  -- 2. Navigate queue: malformed symbol throws inside document_symbols_job, then valid symbols still open.
  local orig_gather = lsp.gather
  local call_n = 0
  lsp.gather = function(b, method, make_params, done, opts)
    if method == "textDocument/documentSymbol" then
      call_n = call_n + 1
      if call_n == 1 then
        done({ { c = c, result = { { name = "broken", kind = 12, selectionRange = {} } } } }, nil)
      else
        done({ { c = c, result = { {
          name = "recovered", kind = 12,
          selectionRange = { start = { line = 0, character = 0 }, ["end"] = { line = 0, character = 4 } },
        } } } }, nil)
      end
      return { cancel = function() end }
    end
    return orig_gather(b, method, make_params, done, opts)
  end
  local ok_nav, err_nav = pcall(function()
    commands.run("lsp_symbols")
    pump(function() return H.echo():find("lsp:", 1, true) end, "navigate failure logged")
    commands.run("lsp_symbols")
    prompt("symbol")
    H.eq(rows(), "recovered")
    H.keys("C-g")
  end)
  lsp.gather = orig_gather
  assert(ok_nav, err_nav)
  close_all()
end)

---------------------------------------------------------------------------

local failed = 0
for _, t in ipairs(tests) do
  local ok, err = xpcall(t[2], debug.traceback)
  if ok then
    print("ok   " .. t[1])
  else
    failed = failed + 1
    print("FAIL " .. t[1] .. "\n" .. tostring(err))
    pcall(close_all)
  end
end

local function remove(path)
  local st = core.file.lstat(path)
  if not st then return end
  if st.type == "dir" then
    for _, name in ipairs(core.file.list(path)) do
      name = name:gsub("/$", "")
      if name ~= "." and name ~= ".." then remove(path .. "/" .. name) end
    end
    assert(core.file.rmdir(path))
  else
    assert(core.file.remove(path))
  end
end
core.sys.quit()
proc.wait(nil, 5000)
remove(root)
if failed > 0 then error(failed .. " tests failed") end
