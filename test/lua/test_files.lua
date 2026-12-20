-- cmd.files: save, save as, quit.
jit.off()
local H = dofile("test/lua/helpers.lua")
local core = require "core"
local echo = require "echo"
local prompt = require "prompt"

local dir = "build/test_files_tmp"
os.execute("rm -rf " .. dir .. " && mkdir -p " .. dir)

local function slurp(path)
  local f = io.open(path, "rb")
  if not f then return nil end
  local s = f:read("*a")
  f:close()
  return s
end

-- Edits through commands (independent of the typing commands).
local function append(text)
  require("commands").run(function()
    local b = H.buf()
    require("edit").insert(b, b:len(), text)
  end)
end

local quits = 0
local real_quit = core.sys.quit
core.sys.quit = function() quits = quits + 1 end

-- save_as through the prompt for a buffer without a path.
local buf = H.buf()
append("hello")
H.ok(buf:is_dirty(), "dirty after typing")
H.keys("C-s")
H.ok(prompt.active(), "C-s without a path opens save-as")
H.eq(echo.last, "save as: ")
local p1 = dir .. "/a.txt"
H.type(p1)
H.keys("enter")
H.eq(echo.last, "Saved " .. p1)
H.eq(echo.last_error, false)
H.eq(slurp(p1), "hello")
H.ok(not buf:is_dirty(), "clean after save")
H.eq(buf.path, p1)

-- plain save writes to the same path.
append(" world")
H.ok(buf:is_dirty())
H.keys("C-s")
H.ok(not prompt.active(), "no prompt when the buffer has a path")
H.eq(slurp(p1), "hello world")
H.ok(not buf:is_dirty())

-- save as: initial text is the current path; Escape and empty answer cancel.
H.keys("C-S-s")
H.eq(echo.last, "save as: " .. p1)
H.keys("escape")
H.eq(echo.last, "Save cancelled")
H.keys("C-S-s")
for _ = 1, #p1 do H.keys("backspace") end
H.keys("enter")
H.eq(echo.last, "Save cancelled")
H.eq(buf.path, p1)

-- save as to a new path.
H.keys("C-S-s")
for _ = 1, #p1 do H.keys("backspace") end
local p2 = dir .. "/b.txt"
H.type(p2)
H.keys("enter")
H.eq(slurp(p2), "hello world")
H.eq(buf.path, p2)

-- failure: missing directory keeps the buffer dirty and the path.
append("!")
H.keys("C-S-s")
for _ = 1, #p2 do H.keys("backspace") end
H.type(dir .. "/missing/c.txt")
H.keys("enter")
H.ok(echo.last:find("^Save failed: "), "failure message: " .. echo.last)
H.eq(echo.last_error, true)
H.ok(buf:is_dirty(), "still dirty after failed save")
H.eq(buf.path, p2)

-- quit: dirty buffer needs two consecutive quits.
H.eq(quits, 0)
H.keys("C-q")
H.eq(quits, 0)
H.eq(echo.last, "Unsaved changes! Press Ctrl+Q again to quit")
H.eq(echo.last_error, true)
H.keys("C-q")
H.eq(quits, 1)

-- another command in between cancels.
append("y")
H.keys("C-q")
H.eq(quits, 1)
append("x")
H.keys("C-q")
H.eq(quits, 1)
H.keys("C-q")
H.eq(quits, 2)

-- Escape never quits.
append("w")
H.keys("escape")
H.eq(quits, 2)

-- window close behaves like C-q.
local function close()
  local ev = core.ffi.new("CubEvent")
  ev.kind = core.EV.CLOSE
  H.dispatch(ev)
end
append("z")
close()
H.eq(quits, 2)
H.eq(echo.last, "Unsaved changes! Press Ctrl+Q again to quit")
close()
H.eq(quits, 3)

-- clean buffer quits at once.
H.keys("C-s")
H.ok(not buf:is_dirty())
H.keys("C-q")
H.eq(quits, 4)
close()
H.eq(quits, 5)

core.sys.quit = real_quit
os.execute("rm -rf " .. dir)
