-- apheleia: runs a formatter in the background, after github.com/radian-software/apheleia.
--
--   cub.use("apheleia", {
--     on_save = true,          -- save first, format, and save again when that changed something
--     idle_ms = false,         -- or a number: also format this long after the last edit
--     formatters = {           -- major mode or file extension -> program and arguments; {file} is
--       ["python-mode"] = { "black", "-q", "-" },       -- the path. false: leave these files alone
--       md = false,
--     },
--   })
--   M-x format_buffer, M-x apheleia_mode (on and off)
--
-- The formatter reads the text from its input and writes the new one to its output. Nothing waits
-- for it: when the text was edited meanwhile, the result is thrown away. Only lines that differ are
-- replaced, as one undo step, and point stays at the same character. On idle, a result that would
-- change the line point is on waits for a later pause, and undoing does not count as an edit.
local N = require "apheleia.needs"

local MAX_BYTES = 2 * 1024 * 1024

local clang = { "clang-format", "--assume-filename={file}" }
local prettier = { "prettier", "--stdin-filepath", "{file}" }
local FORMATTERS = {
  ["c3-mode"] = { "c3fmt", "--stdin", "--stdin-filepath", "{file}", "--stdout" },
  ["c-mode"] = clang, cpp = clang, cc = clang, hpp = clang,
  ["go-mode"] = { "gofmt" },
  ["python-mode"] = { "ruff", "format", "--stdin-filename", "{file}", "-" },
  ["rust-mode"] = { "rustfmt", "--emit", "stdout" },
  ["lua-mode"] = { "stylua", "--stdin-filepath", "{file}", "-" },
  sh = { "shfmt", "-filename", "{file}", "-" },
  js = prettier, jsx = prettier, ts = prettier, tsx = prettier, css = prettier, html = prettier,
}

local M = { enabled = true }
local options = { on_save = true, idle_ms = false }
local own = {}      -- formatters the user gave
local states = setmetatable({}, { __mode = "k" }) -- buf -> { process, timer }
local changing = false -- the edit or save going on is this package's

local function state_of(buf)
  states[buf] = states[buf] or {}
  return states[buf]
end

-- The command line for a buffer, and whether the user asked for this formatter.
local function formatter(buf)
  if not buf.path then return end
  local ext = buf.path:match("%.([^./]+)$")
  local cmd
  for _, from in ipairs { own, FORMATTERS } do
    for _, key in ipairs { ext or "", buf.major_mode or "" } do
      if cmd == nil then cmd = from[key] end
    end
  end
  if not cmd then return end
  local argv = {}
  for i, arg in ipairs(cmd) do argv[i] = (arg:gsub("{file}", function() return buf.path end)) end
  return argv
end

-- ---- putting the result in

local function lines_of(text)
  local out = {}
  for line in text:gmatch("[^\n]*\n?") do
    if line ~= "" then out[#out + 1] = line end
  end
  return out
end

-- Formatters move spaces and lines about, so a place is known by how many other characters come
-- before it. In front of a character it stays in front of that one, else behind the one before.
-- Returns the place in `new`.
local function same_place(old, at, new)
  local _, count = old:sub(1, at):gsub("%S", "")
  local before = old:find("^%S", at + 1) ~= nil
  if before then count = count + 1 end
  local pos = 0
  for _ = 1, count do
    local nxt = new:find("%S", pos + 1)
    if not nxt then return #new end
    pos = nxt
  end
  if before then return pos - 1 end
  -- Spaces before point stay there, as far as there are any.
  local spaces = old:sub(1, at):match("[ \t]*$")
  return pos + math.min(#spaces, #new:match("^[ \t]*", pos + 1))
end

local function views_of(buf)
  local out = {}
  for _, w in ipairs(cub.window.all()) do
    if w.view.buf == buf then out[#out + 1] = w.view end
  end
  return out
end

-- Replaces the lines that differ; false when nothing did, nil when one of them has point and
-- `spare` is set.
local function apply(buf, new, spare)
  local old = buf:text()
  if new == old then return false end
  local hunks, new_lines = N.diff(old, new), lines_of(new)
  local views = views_of(buf)
  local function start_of(line) return line < buf:line_count() and buf:line_to_byte(line) or buf:len() end
  local edits = {}
  for i, h in ipairs(hunks) do
    edits[i] = { start_of(h[1] - 1), start_of(h[1] - 1 + h[2]), table.concat(new_lines, "", h[3], h[3] + h[4] - 1), h }
    if spare then
      for _, v in ipairs(views) do
        local line = buf:byte_to_line(v:point()) + 1
        if line >= h[1] and line < h[1] + math.max(1, h[2]) then return nil end
      end
    end
  end

  cub.undo.boundary(buf)
  local mark = cub.undo.mark(buf)
  changing = true
  for i = #edits, 1, -1 do -- from the end, so that the places before stay right
    local s, e, text = edits[i][1], edits[i][2], edits[i][3]
    local before, points = buf:read(s, e - s), {}
    for _, v in ipairs(views) do
      local p = v:point()
      if p >= s and p < e then points[v] = s + same_place(before, p - s, text) end
    end
    cub.edit.replace(buf, s, e, text)
    for v, p in pairs(points) do v:set_point(p) end
  end
  changing = false
  cub.undo.amalgamate(buf, mark)
  return true
end

-- ---- running

local function stop(st)
  if st.process then st.process:kill() end
  if st.timer then cub.timer.cancel(st.timer) end
  st.process, st.timer = nil, nil
end

-- why: "save", "idle" or "command". Only a command complains when there is no formatter.
local function format(buf, why)
  local argv = formatter(buf)
  local loud = why == "command"
  if not argv then
    if loud then cub.echo.show("No formatter for this buffer") end
    return
  end
  if buf.read_only or buf.binary or buf:len() > MAX_BYTES then return end
  local st = state_of(buf)
  stop(st)
  local gen, out, err = buf.gen, {}, {}
  local process, message
  process, message = N.start {
    cmd = argv,
    cwd = buf.path:match("^(.*)/[^/]*$"),
    stdin = buf:text(),
    on_stdout = function(data) out[#out + 1] = data end,
    on_stderr = function(data) err[#err + 1] = data end,
    on_exit = function(code)
      if st.process ~= process then return end -- another one has taken over
      st.process = nil
      if not buf.alive then return end
      local new = table.concat(out)
      if code ~= 0 or (new == "" and buf:len() > 0) then
        -- On idle a program is often unfinished: no news.
        if why ~= "idle" then
          local first = table.concat(err):match("[^\n]+") or "exit status " .. code
          cub.echo.error(argv[1] .. ": " .. first)
        end
        return
      end
      if buf.gen ~= gen then
        if loud then cub.echo.show("Not formatted: the text changed meanwhile") end
        return
      end
      local changed = apply(buf, new, why == "idle")
      if changed and why == "save" then
        changing = true
        local ok, reason = buf:save()
        changing = false
        if not ok then cub.echo.error("Formatted, but not saved: " .. tostring(reason)) end
      elseif loud then
        cub.echo.show(changed and "Formatted with " .. argv[1] or "Already formatted")
      end
    end,
  }
  st.process = process
  -- A formatter that is not installed matters only to who asked for it.
  if not process and (loud or own[buf.major_mode or ""] or own[buf.path:match("%.([^./]+)$") or ""]) then
    cub.timer.after(0, function() cub.echo.error(message) end) -- after "Saved"
  end
end

local function edited(buf)
  if not M.enabled or changing or not options.idle_ms or not buf.path then return end
  local command = cub.commands.this
  if command == "undo" or command == "redo" then return end
  if not formatter(buf) then return end
  local st = state_of(buf)
  if st.timer then cub.timer.cancel(st.timer) end
  st.timer = cub.timer.after(options.idle_ms, function()
    st.timer = nil
    if buf.alive and M.enabled and not cub.macro.running() then format(buf, "idle") end
  end)
end

function M.busy(buf)
  local st = states[buf]
  return st ~= nil and (st.process ~= nil or st.timer ~= nil)
end

M.doc = "Format code in the background, on save or on idle"

function M.setup(_, opts)
  if opts.on_save == false then options.on_save = false end
  options.idle_ms = opts.idle_ms or false
  for key, cmd in pairs(opts.formatters or {}) do own[key] = cmd end

  cub.command("format_buffer", function() format(cub.buffer.current(), "command") end,
    "Format the buffer with the formatter for its language")
  cub.command("apheleia_mode", function()
    M.enabled = not M.enabled
    cub.echo.show("Formatting " .. (M.enabled and "on" or "off"))
  end, "Turn formatting on save and on idle on or off")
  cub.hook("after_save", function(buf)
    if M.enabled and options.on_save and not changing then format(buf, "save") end
  end)
  cub.hook("after_change", edited)
  cub.hook("buffer_killed", function(buf)
    if states[buf] then stop(states[buf]) end
  end)
end

return M
