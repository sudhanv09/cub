-- cmd.compile: a shell command run in the project's root, its output in *Compile* as it
-- comes, and the places it names as links.
--
-- Commands
--   compile          C-c c   prompt "Compile command", with the last one of the project
--   recompile                the command of *Compile* again
--   compile_stop             stop the running command (and what it started)
-- In *Compile* (compile-mode): RET / click visit, C-o show and stay, n / p next / previous
-- place, g run again, C-c C-k stop, q close. M-g M-n / M-g M-p work from any buffer
-- (lua/places.lua).
--
-- A place is file:line or file:line:col (gcc, clang, c3c, rustc, go, lua) or Python's
-- File "x", line N, naming a file that exists, from the root or the directory make entered.
local buffer = require "buffer"
local commands = require "commands"
local core = require "core"
local echo = require "echo"
local edit = require "edit"
local hooks = require "hooks"
local keymap = require "keymap"
local modes = require "modes"
local places = require "places"
local proc = require "proc"
local project = require "project"
local prompt = require "prompt"
local state = require "state"
local undo = require "undo"
local view_spans = require "view_spans"
local window = require "window"

local NAME = "*Compile*"
local MAX_LINES = 100000

local layer = view_spans.layer("compile", function(buf, _, first, last, add)
  for line = first, last do
    local e = buf._compile.entries[line]
    if e then
      local ls = buf:line_to_byte(line)
      add(ls + e.from, ls + e.to, "link")
    end
  end
end)

---------------------------------------------------------------------------
-- Places in the output
---------------------------------------------------------------------------

-- The absolute path of `name` if it is a file.
local function file(run, name)
  local path = name
  if path:sub(1, 1) ~= "/" then path = run.dirs[#run.dirs] .. "/" .. path:gsub("^%./", "") end
  local is = run.files[path]
  if is == nil then
    local st = core.file.stat(path)
    is = st ~= nil and not st.is_dir
    run.files[path] = is
  end
  return is and path or nil
end

-- The first place a line of output names: { path, line, col, from, to } (bytes in it).
local function place(run, text)
  local from, name, line, to = text:match('^%s*File ()"([^"]+)", line (%d+)()')
  if from then
    local path = file(run, name)
    return path and { path = path, line = tonumber(line), col = 1, from = from - 1, to = to - 1 }
  end
  for s, found, n, after in text:gmatch("()([^%s:'\"`()%[%]<>|=]+):(%d+)()") do
    local path = file(run, found)
    if path then
      local col, e = text:match("^:(%d+)()", after)
      return { path = path, line = tonumber(n), col = tonumber(col) or 1, from = s - 1,
        to = (e or after) - 1 }
    end
  end
end

local function enter_or_leave(run, text)
  if not text:find("directory", 1, true) then return end
  local verb, dir = text:match("^g?make[^:]*: (%a+) directory [`'](.*)'$")
  if verb == "Entering" then
    run.dirs[#run.dirs + 1] = dir
  elseif verb == "Leaving" and #run.dirs > 1 then
    table.remove(run.dirs)
  end
end

---------------------------------------------------------------------------
-- Running
---------------------------------------------------------------------------

-- Adds text at the end; a point that is at the end stays there.
local function append(buf, text)
  local len = buf:len()
  local following = {}
  for _, w in ipairs(window.list()) do
    local v = w.view
    if v.buf == buf and v:point() == len then following[#following + 1] = v end
  end
  buffer.with_writable(buf, function()
    edit.replace(buf, len, len, text, { undo = false, force = true })
  end)
  undo.reset(buf)
  for _, v in ipairs(following) do v:set_point(buf:len()) end
end

local function output(buf, run, lines)
  local parts, n = {}, 0
  local pos, row = buf:len(), buf:line_count() - 1
  for _, text in ipairs(lines) do
    if row >= MAX_LINES then
      if not run.full then
        run.full = true
        parts[#parts + 1] = "... more output is left out"
      end
      break
    end
    -- Terminal colours, and what a carriage return would have overwritten.
    text = text:gsub("\27%[[%d;?]*%a", ""):match("[^\r]*$")
    enter_or_leave(run, text)
    local found = place(run, text)
    if found then
      run.entries[row] = found
      buf._links[#buf._links + 1] = { start = pos + found.from, finish = pos + found.to }
    end
    n = n + 1
    parts[n] = text
    pos, row = pos + #text + 1, row + 1
  end
  if #parts > 0 then append(buf, table.concat(parts, "\n") .. "\n") end
end

local function stop(buf)
  local run = buf._compile
  if not (run and run.process and run.process.running) then return false end
  run.stopped = true
  run.process:kill()
  return true
end

local function start(cmd, root)
  local buf = buffer.get_or_create(NAME, { special = true, read_only = true })
  buf.special, buf.read_only = true, true
  if buf.major_mode ~= "compile-mode" then modes.set_major(buf, "compile-mode") end
  stop(buf)
  local run = { cmd = cmd, root = root, dirs = { root }, files = {}, entries = {} }
  buf._compile, buf._links, buf._follow = run, {}, "compile_visit"
  buffer.with_writable(buf, function()
    edit.replace(buf, 0, buf:len(), "in " .. root .. "\n$ " .. cmd:gsub("\n", " ") .. "\n\n",
      { undo = false, force = true })
  end)
  undo.reset(buf)
  buf.place_line = nil
  places.used(buf)
  layer:set(buf, run)
  local shown = false
  for _, w in ipairs(window.list()) do shown = shown or w.view.buf == buf end
  if not shown then window.display_buffer(buf, { select = false }) end
  for _, w in ipairs(window.list()) do
    if w.view.buf == buf then w.view:set_point(buf:len()) end
  end
  local process, message = proc.start {
    -- One pipe for both, so messages stay in the order they were written.
    cmd = { "sh", "-c", "exec 2>&1\n" .. cmd },
    cwd = root,
    env = { TERM = "dumb" },
    lines = true,
    on_stdout = function(lines)
      if buf.alive and buf._compile == run then output(buf, run, lines) end
    end,
    on_exit = function(code)
      if not buf.alive or buf._compile ~= run then return end
      local status = run.stopped and "Compilation stopped"
        or code == 0 and "Compilation finished, exit status 0"
        or "Compilation failed, exit status " .. code
      append(buf, "\n" .. status .. "\n")
      echo.show(status)
    end,
  }
  if not process then
    append(buf, message .. "\n")
    return echo.error(message)
  end
  run.process = process
  echo.show("Compiling: " .. cmd)
end

local function root_of(buf)
  if buf._compile then return buf._compile.root end
  local dir = project.root(buf) or buf.path and buf.path:match("^(.*)/") or "."
  return (buffer.normalize_path(dir):gsub("(.)/$", "%1"))
end

commands.define("compile", function()
  local root = root_of(buffer.current())
  local remembered = state.get("compile")
  local cmd = prompt.read("Compile command", { initial = remembered[root] or "" })
  if not cmd or not cmd:find("%S") then return end
  remembered[root] = cmd
  state.touch("compile")
  start(cmd, root)
end, "Run a shell command in the project root and collect the places it names")

commands.define("recompile", function()
  local buf = buffer.get(NAME)
  if not buf or not buf._compile then return commands.run("compile") end
  start(buf._compile.cmd, buf._compile.root)
end, "Run the command of *Compile* again")

commands.define("compile_stop", function()
  local buf = buffer.get(NAME)
  if not buf or not stop(buf) then echo.show("Nothing is compiling") end
end, "Stop the running compile command")

hooks.add("buffer_killed", stop)

local map = places.list("compile", {
  mode = "compile-mode",
  title = "*Compile*",
  article = "a",
  none = "No place on this line",
  entries = function(buf) return buf._compile and buf._compile.entries end,
  locate = function(buf, line)
    local e = buf._compile.entries[line]
    if not core.file.stat(e.path) then return echo.error("No such file: " .. e.path) end
    return {
      path = e.path,
      pos = function(target)
        local row = math.max(0, math.min(e.line, target:line_count()) - 1)
        local ls, le = target:line_bounds(row)
        return target:cluster_start(math.max(ls, math.min(ls + e.col - 1, le)))
      end,
    }
  end,
  rerun = function(buf) start(buf._compile.cmd, buf._compile.root) end,
})
keymap.bind(map, "C-c C-k", "compile_stop")

modes.define_major("compile-mode", {
  label = "Compile",
  keymap = map,
  doc = "Output of a compile command. RET visits the place on the line, n / p move between "
    .. "places, g runs it again, C-c C-k stops it, q closes the window.",
})
