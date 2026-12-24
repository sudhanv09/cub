-- trim_trailing_whitespace = "changed": only lines changed since the commit, or since the
-- file was opened.
local H = dofile("test/lua/helpers.lua")
local core = require "core"
local proc = require "proc"
local commands = require "commands"
local files = require "cmd.files"
local vars = require "vars"
vars.set("trim_trailing_whitespace", "changed")

local dir = os.tmpname()
os.remove(dir)
assert(core.file.mkdir(dir, 448))
local function write(path, text)
  local f = assert(io.open(path, "wb"))
  f:write(text)
  f:close()
end
local function read(path)
  local f = assert(io.open(path, "rb"))
  local text = f:read("*a")
  f:close()
  return text
end
local function open(path) commands.run(function() files.visit(path) end) end
local function save()
  H.keys("C-x C-s")
  assert(proc.wait(nil, 5000))
end

-- Without a repository.
local plain = dir .. "/plain.txt"
write(plain, "old  \nkeep  \nlast  ")
open(plain)
H.view():set_point(0)
H.keys("C-e")
H.type(" x  ")
save()
H.eq(read(plain), "old   x\nkeep  \nlast  ", "only the changed line")
H.keys("C-x u")
H.eq(H.text(), "old   x  \nkeep  \nlast  ", "the trim of a save is one undo step")
require("edit").insert(H.buf(), H.buf():len(), "\nnew  ")
save()
H.eq(read(plain), "old   x\nkeep  \nlast  \nnew", "a line that only gained its newline stays")

-- Narrowed: changed lines outside are trimmed, the others stay.
open(plain)
require("edit").replace(H.buf(), 0, 0, "n  \n")
require("narrow").narrow(H.buf(), 4, H.buf():len())
save()
H.eq(read(plain), "n\nold   x\nkeep  \nlast  \nnew")
require("narrow").widen(H.buf())

-- A new file: every line is new. An empty one is fine.
open(dir .. "/new.txt")
H.type("a  ")
save()
H.eq(read(dir .. "/new.txt"), "a")
open(dir .. "/empty.txt")
save()

if os.execute("command -v git >/dev/null 2>&1") == 0 then
  local repo = dir .. "/repo"
  assert(core.file.mkdir(repo, 448))
  write(repo .. "/f.txt", "committed  \ntwo\n")
  local git = "git -C '" .. repo .. "' -c user.name=t -c user.email=t@t -c commit.gpgsign=false "
  assert(os.execute(git .. "init -q && " .. git .. "add . && " .. git .. "commit -qm one") == 0)
  -- changed before it was opened, and not committed: still changed
  write(repo .. "/f.txt", "committed  \ntwo  \n")
  write(repo .. "/u.txt", "untracked  \n")
  open(repo .. "/f.txt")
  save()
  H.buf().modified = true
  H.type("z")
  save()
  H.eq(read(repo .. "/f.txt"), "zcommitted\ntwo\n", "since the commit")
  open(repo .. "/u.txt")
  H.type("z")
  save()
  H.eq(read(repo .. "/u.txt"), "zuntracked\n")
end

if os.execute("command -v jj >/dev/null 2>&1") == 0 then
  local repo = dir .. "/jj"
  assert(core.file.mkdir(repo, 448))
  local jj = "cd '" .. repo .. "' && jj --config user.name=t --config user.email=t@t "
  assert(os.execute(jj .. "git init >/dev/null 2>&1") == 0)
  write(repo .. "/f.txt", "committed  \ntwo\n")
  assert(os.execute(jj .. "commit -m one >/dev/null 2>&1") == 0)
  write(repo .. "/f.txt", "committed  \ntwo  \n")
  open(repo .. "/f.txt")
  save()
  H.type("z")
  save()
  H.eq(read(repo .. "/f.txt"), "zcommitted\ntwo\n", "since the parent of the working copy")
end
os.execute("rm -rf '" .. dir .. "'")
