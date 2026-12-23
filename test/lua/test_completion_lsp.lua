-- The completion popup's "lsp" source against test/lua/fake_lsp.py, and clangd when it is
-- installed.
local H = dofile("test/lua/helpers.lua")
local ffi = require "ffi"
local core = require "core"
local proc = require "proc"
local buffer = require "buffer"
local commands = require "commands"
local lsp = require "lsp"
local popup = require "completion_popup"
local words = require "completion_words"

local FAKE = os.getenv("PWD") .. "/test/lua/fake_lsp.py"
local root = os.tmpname()
os.remove(root)
assert(core.file.mkdir(root))

cub.config.lsp = true
cub.config.lsp_linger_ms = 60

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
      error("timed out waiting for " .. what .. "\n"
        .. (buffer.get("*lsp-log*") and buffer.get("*lsp-log*"):text() or ""), 2)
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

local function ask(c, method, params)
  local done, result
  assert(c:request(method, params, function(_, r) done, result = true, r end))
  pump(function() return done end, method)
  return result
end

local function open(path)
  commands.run(function() require("cmd.files").visit(path) end)
  return buffer.current()
end

local function rows()
  local st = popup.state()
  return st and table.concat(st.rows, "|") or nil
end

local function labels()
  local st = popup.state()
  if not st then return nil end
  local out = {}
  for i, row in ipairs(st.rows) do out[i] = row:match("^%S+") end
  return table.concat(out, " ")
end

local function starts(line, character, length)
  return { start = { line = line, character = character },
    ["end"] = { line = line, character = character + (length or 0) } }
end

local n, client, buf = 0, nil, nil

-- A fresh document of the one server; `answer` is what it offers.
local function document(content, point)
  H.keys("escape")
  H.set_text(content or "", point or #(content or ""))
  H.keys("f13")
  popup.forget()
  while words.building() do require("timer").fire(core.sys.now() + 100000) end
end

local function offer(answer)
  if answer.items and #answer.items == 0 then answer.items = require("json").array({}) end
  ask(client, "fake/completion-answer", answer)
end

local function log() return ask(client, "fake/completion-log", {}) end

local function setup(flags)
  n = n + 1
  local dir = root .. "/p" .. n
  assert(core.file.mkdir(dir))
  write_file(dir .. "/.root", "")
  local cmd = { "python3", FAKE, "--completion" }
  for _, f in ipairs(flags or {}) do cmd[#cmd + 1] = f end
  cub.config.lsp_servers = { ["lua-mode"] = { { name = "fake" .. n, cmd = cmd, root_markers = { ".root" } } } }
  write_file(dir .. "/a.lua", "")
  buf = open(dir .. "/a.lua")
  client = pump(function()
    local c = lsp.clients(buf)[1]
    return c and c.state == "ready" and c.docs[buf].open and c
  end, "the server")
end

local function joined(what, pattern)
  return pump(function() return (rows() or ""):find(pattern) end, what)
end

setup()

-- Words at once, in the event of the letter; the server's items join, and replace the words
-- they offer too.
document("getAll getter = 1\n")
offer { delay = 60, items = {
  { label = " getAll(self)", filterText = "getAll", insertText = "getAll", kind = 2, detail = "table", sortText = "b" },
  { label = "getZ", kind = 6, sortText = "a" },
} }
H.type("get")
H.eq(labels(), "getter getAll", "words without the server: nearest first")
joined("the answer", "getZ")
H.eq(labels(), "getZ getAll(self) getter", "server first, by sortText; getAll once")
H.ok(rows():find("getAll%(self%)%s+method%s+table"), "kind and detail in columns: " .. rows())
H.eq(log()[1].context.triggerKind, 1)

-- Further letters and Backspace only filter.
H.type("A")
H.eq(labels(), "getAll(self)")
H.keys("backspace")
H.eq(labels(), "getZ getAll(self) getter")
idle(100)
H.eq(#log(), 1, "one request")

-- The selected row and those above it stay when the answer joins.
document("getAll getter = 1\n")
offer { delay = 80, items = { { label = "getZ" }, { label = "getter" } } }
H.type("get")
H.keys("down down")
H.eq(popup.state().index, 2)
joined("the answer", "getZ")
H.eq(popup.state().index, 2)
H.eq(labels(), "getter getAll getZ")

-- An incomplete answer is asked for again.
document()
offer { isIncomplete = true, items = { { label = "partial" } } }
H.type("par")
joined("the first answer", "partial")
H.type("t")
pump(function() return #log() == 2 end, "a second request")
H.eq(log()[2].context.triggerKind, 3)

-- An answer for a word that was left is dropped.
document()
offer { delay = 40, items = { { label = "outdated" } } }
H.type("out ")
idle(120)
H.eq(rows(), nil)

-- Trigger characters open it with nothing typed; "->" and "::" but not ">" or ":" alone.
document()
offer { items = { { label = "member" }, { label = "old", deprecated = true } } }
H.type("obj.")
joined("members", "member")
H.eq(labels(), "member old")
local last = log()[#log()]
H.eq(last.context.triggerKind, 2)
H.eq(last.context.triggerCharacter, ".")
H.type("me")
H.eq(labels(), "member")
for _, case in ipairs { { "p->", true }, { "a::", true }, { "a > ", false }, { "a:", false }, { "1.", false } } do
  document()
  offer { items = { { label = "member" } } }
  H.type(case[1])
  if case[2] then
    joined(case[1], "member")
  else
    idle(50)
    H.eq(rows(), nil, case[1])
    H.eq(#log(), 0, case[1])
  end
end

-- Taking: InsertReplaceEdit inserts, the import comes along, one undo takes both back.
document("top\nx = pri rest", 11)
offer { items = { {
  label = "printf", filterText = "printf",
  textEdit = { newText = "printf", insert = starts(1, 4, 3), replace = starts(1, 4, 8) },
  additionalTextEdits = { { range = starts(0, 0), newText = "#include <stdio.h>\n" } },
} } }
H.keys("backspace")
H.type("i")
H.keys("C-M-i")
joined("printf", "printf")
H.keys("tab")
H.eq(H.text(), "#include <stdio.h>\ntop\nx = printf rest")
H.eq(H.point(), #"#include <stdio.h>\ntop\nx = printf")
H.keys("C-/")
H.eq(H.text(), "top\nx = pri rest")

-- A snippet sent although none was asked for goes in as plain text.
document()
offer { items = { { label = "forloop", insertTextFormat = 2, insertText = "for ${1:i} = ${2|1,2|}, $3 do\\$\n$0end" } } }
H.type("for")
joined("the snippet", "forloop")
H.keys("tab")
H.eq(H.text(), "for i = 1,  do$\nend")
H.eq(H.point(), 4, "at the first stop")

-- A commit character takes the selected candidate and is typed after it.
document()
offer { items = { { label = "commit_me", commitCharacters = { ".", ";" } } } }
H.type("com")
joined("the item", "commit_me")
H.type(";")
H.eq(H.text(), "com;", "nothing selected: an ordinary character")
document()
H.type("com")
joined("the item", "commit_me")
H.keys("down")
H.type(";")
H.eq(H.text(), "commit_me;")

-- A server that never answers delays nothing.
document("slowly = 1\n")
offer { delay = 100000, items = { { label = "never" } } }
local t = core.proc.now()
H.type("slo")
H.ok(core.proc.now() - t < 100, "typing waited")
H.eq(labels(), "slowly")
H.keys("escape")

-- Documentation beside the list after a rest; resolve brings it, and the import of an item
-- that did not have one.
setup { "--resolve" }
local function resolved(delay)
  return { resolveDelay = delay, items = { { label = "puts", documentation = "short" } }, resolved = { puts = {
    documentation = { kind = "markdown", value = "```c\nint puts(const char \\*s)\n```\nWrites s and a newline." },
    additionalTextEdits = { { range = starts(0, 0), newText = "#include <stdio.h>\n" } },
  } } }
end
document()
offer(resolved(0))
H.type("put")
joined("puts", "puts")
H.keys("down")
H.eq(popup.state().doc, nil, "not before a rest")
pump(function() local d = popup.state().doc return d and d.text:find("newline") end, "documentation")
local st = popup.state()
H.eq(st.doc.text, "int puts(const char *s)\nWrites s and a newline.")
local r, d = st.rect, st.doc.rect
local m = core.ui.metrics()
H.ok(d.x >= r.x + r.w or d.x + d.w <= r.x, "beside the list")
local _, word_y, row_h = core.ui.pos_rect(H.view().id, 0)
H.ok(d.y >= word_y + row_h, "below the word")
H.ok(d.x >= 0 and d.x + d.w <= m.fb_w and d.y + d.h <= m.fb_h - m.echo_h, "inside the window")
H.keys("enter")
H.eq(H.text(), "#include <stdio.h>\nputs")

-- Taken before it was resolved: inserted at once, the import follows, one undo step.
document()
offer(resolved(60))
H.type("put")
joined("puts", "puts")
H.keys("tab")
H.eq(H.text(), "puts", "at once")
pump(function() return H.text():find("include") end, "the import")
H.eq(H.text(), "#include <stdio.h>\nputs")
H.eq(H.point(), #H.text())
H.keys("C-/")
H.eq(H.text(), "put")

-- Typing on before it arrives keeps what was typed.
document()
offer(resolved(60))
H.type("put")
joined("puts", "puts")
H.keys("tab")
H.type("(")
idle(150)
H.ok(not H.text():find("include"), H.text())

---------------------------------------------------------------------------
-- clangd
---------------------------------------------------------------------------

local probe = proc.start { cmd = { "clangd", "--version" } }
if not probe then
  print("SKIP clangd is not installed")
else
  proc.wait(probe, 10000)
  local dir = root .. "/c"
  assert(core.file.mkdir(dir))
  write_file(dir .. "/compile_flags.txt", "-xc\n")
  write_file(dir .. "/m.c", "struct point { int alpha; int beta; };\n\nint main(void) {\n  struct point p, *q = &p;\n  \n}\n")
  cub.config.lsp_servers = { ["c-mode"] = { { name = "clangd", cmd = { "clangd", "--enable-config=false" } } } }
  -- Before its first build of the file clangd only offers the words in it.
  local built = false
  require("hooks").add("lsp_notification", function(_, method)
    if method == "textDocument/publishDiagnostics" then built = true end
  end)
  buf = open(dir .. "/m.c")
  pump(function() return built end, "clangd", 20000)
  H.view():set_point(assert(buf:find("  \n}", 0)) + 2)
  H.keys("f13")
  H.type("q->")
  pump(function() return (rows() or ""):find("alpha") end, "members", 20000)
  H.eq(labels(), "alpha beta")
  H.type("be")
  H.keys("tab")
  H.ok(H.text():find("q%->beta\n"), H.text())
end

for _, b in ipairs(buffer.list()) do
  if b.path then
    require("undo").mark_saved(b)
    buffer.kill(b)
  end
end
pump(function() return proc.wait(nil, 0) end, "servers to end")
os.execute("rm -rf '" .. root .. "'")
print("test_completion_lsp: ok")
