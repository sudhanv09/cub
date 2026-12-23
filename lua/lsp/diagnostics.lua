-- lsp.diagnostics: what the servers find wrong, pushed (publishDiagnostics) or asked
-- for (textDocument/diagnostic) where a server offers that.
--
-- In a buffer they are underlined by severity, counted in the mode line ("E2 W1") and
-- the one on the line of point is shown in the echo area once point has rested
-- cub.config.lsp_diagnostic_delay_ms there, never over a prompt or over a message
-- that came after point got there. Their places follow edits until the server sends
-- new ones; what was computed for an older text is dropped.
--
-- The worst message of a line also stands at its end, its first line only, in a quiet
-- color of its severity (lua/inline.lua, which moves no text): of point's line, or
-- with cub.config.lsp_inline_diagnostics = "all" of every line (false: none). The line
-- being typed on goes without until a short rest (lsp_diagnostic_delay_ms).
--
-- Commands
--   lsp_next_diagnostic          M-g n     to the next one in the buffer (wraps)
--   lsp_previous_diagnostic      M-g p
--   lsp_search_diagnostics       M-g d     pick one with preview; C-u: of the project
--   lsp_diagnostics              C-c l e   *Diagnostics*, a list of the buffer's
--   lsp_project_diagnostics      C-c l S-e   the same for every file of the project that
--                                          has some
-- In *Diagnostics*: enter visits, n / p move, g lists again, q closes.
--
-- API
--   diagnostics.of(buf) -> { d, ... }     by position: { s, e, severity (1 error ... 4
--                                         hint), message, source, code, raw, c }
--   diagnostics.at(buf, s, e) -> raw[]    of client c (third argument) touching [s, e]
local buffer = require "buffer"
local commands = require "commands"
local core = require "core"
local decor = require "decor"
local faces = require "faces"
local echo = require "echo"
local edit = require "edit"
local hooks = require "hooks"
local inline = require "inline"
local json = require "json"
local keymap = require "keymap"
local lsp = require "lsp"
local minibuffer = require "minibuffer"
local modes = require "modes"
local project = require "project"
local text = require "lsp.text"
local timer = require "timer"
local vars = require "vars"
local view = require "view"
local window = require "window"
local xref = require "xref"

local M = {}

local NS = "lsp_diagnostics"
local FACES = { "diagnostic_error", "diagnostic_warning", "diagnostic_info", "diagnostic_hint" }
local TEXT_FACES = {
  "diagnostic_error_text", "diagnostic_warning_text", "diagnostic_info_text", "diagnostic_hint_text",
}
local LIST_FACES = { "error", "warning", "link", "shadow" }
local LETTERS = { "E", "W", "I", "H" }
local NAMES = { "error", "warning", "info", "hint" }
local LIST = "*Diagnostics*"

vars.define("lsp_diagnostic_delay_ms", {
  default = 300,
  type = { integer = { min = 0 } },
  doc = "Rest of point after which the diagnostic of its line is shown in the echo area (0: never).",
})
vars.define("lsp_inline_diagnostics", {
  default = "line",
  type = { enum = { "all", "line", false } },
  buffer_local = true,
  doc = "Diagnostic messages at line ends: \"all\" lines that have one, \"line\": point's line only, false: none.",
})

local store = {} -- path -> { [client] = { push = list, pull = list, result_id = ... } }
-- buf -> its diagnostics by position, the offsets following edits
local shown = setmetatable({}, { __mode = "k" })

---------------------------------------------------------------------------
-- One buffer
---------------------------------------------------------------------------

local function by_position(a, b)
  if a.s ~= b.s then return a.s < b.s end
  return a.severity < b.severity
end

local function place(d, buf)
  local s = text.offset(buf, d.raw.range.start.line, d.raw.range.start.character, d.c_encoding)
  local e = text.offset(buf, d.raw.range["end"].line, d.raw.range["end"].character, d.c_encoding)
  d.s, d.e = s, math.max(s, e)
end

-- The bytes underlined: an empty range takes a character, so that it can be seen.
local function underline(buf, d, len)
  local s, e = math.min(d.s, len), math.min(d.e, len)
  if s == e then
    local _, finish = buf:line_bounds(buf:byte_to_line(s))
    if s < finish then
      e = buf:next_char(s)
    else
      s = buf:prev_char(s)
    end
  end
  return s, e
end

-- buf -> until when the line being typed on keeps its message back
local typing = setmetatable({}, { __mode = "k" })

-- The messages at line ends (lua/inline.lua) buf is to have now: of every line with
-- diagnostics, or of point's line, the worst; not of the line being typed on.
local function line_messages(buf)
  local list, mode = shown[buf], vars.get("lsp_inline_diagnostics", buf)
  if not list or not mode then return {} end
  -- The selected window's, so that it stays while a prompt is open.
  local v = window.current().view
  local len = buf:len()
  local here = v.buf == buf and buf:byte_to_line(v:point())
  if mode == "line" and not here then return {} end
  local quiet = typing[buf] and here
  local worst, order = {}, {}
  for i = 1, #list do
    local d = list[i]
    local line = buf:byte_to_line(math.min(d.s, len))
    if line ~= quiet and (mode == "all" or line == here) then
      if not worst[line] then order[#order + 1] = line end
      if not worst[line] or d.severity < worst[line].severity then worst[line] = d end
    end
  end
  local items = {}
  for i, line in ipairs(order) do
    local d = worst[line]
    items[i] = { pos = math.min(d.s, len), text = d.message:match("^[^\r\n]*"), face = faces.id(TEXT_FACES[d.severity]),
      kind = "end" }
  end
  return items
end

local function show_line_messages(buf)
  local want, have = line_messages(buf), inline.items(buf, NS)
  local same = #want == #have
  for i = 1, #want do
    local a, b = want[i], have[i]
    same = same and a.pos == b.pos and a.text == b.text and a.face == b.face
  end
  -- Setting what is there already would redraw for nothing.
  if not same then inline.set(buf, NS, want) end
end

-- A line's message comes back after point has not edited it for a short while.
local typing_timer

local function typed_long_ago()
  typing_timer = nil
  local now, wait = core.sys.now(), nil
  for buf, till in pairs(typing) do
    if till > now then
      wait = math.min(wait or till - now, till - now)
    else
      typing[buf] = nil
      if buf.alive then show_line_messages(buf) end
    end
  end
  if wait then typing_timer = timer.after(wait, typed_long_ago) end
end

-- The one place that draws a buffer's diagnostics: underlines and line-end messages.
local function decorate(buf)
  show_line_messages(buf)
  local list = shown[buf]
  if not list then
    decor.clear(buf, NS)
    return
  end
  local spans, len = {}, buf:len()
  for i = 1, #list do
    local d = list[i]
    local s, e = underline(buf, d, len)
    if e > s then spans[#spans + 1] = { start = s, finish = e, face = FACES[d.severity], priority = 15 - d.severity } end
  end
  decor.set(buf, NS, spans)
end

local list_timer, rest_dirty
local told_lone = setmetatable({}, { __mode = "k" })

local function render_list() end -- defined with the list, below

local function refresh(buf)
  if text.lone_cr(buf) then
    if store[buf.path] and not told_lone[buf] then
      told_lone[buf] = true
      echo.show("Diagnostics hidden: the buffer has a lone \\r, which servers count as a line end")
    end
    if shown[buf] then
      shown[buf] = nil
      decorate(buf)
      rest_dirty = true
      modes.update_mode_line()
    end
    return
  end
  local per_client = store[buf.path]
  local list = {}
  for c, slot in pairs(per_client or {}) do
    local doc = c.docs[buf]
    if doc and doc.open then
      for _, kind in ipairs { "push", "pull" } do
        for _, d in ipairs(slot[kind] or {}) do
          if not d.s then place(d, buf) end
          list[#list + 1] = d
        end
      end
    end
  end
  table.sort(list, by_position)
  shown[buf] = #list > 0 and list or nil
  decorate(buf)
  rest_dirty = true
  modes.update_mode_line()
end

---------------------------------------------------------------------------
-- What the servers send
---------------------------------------------------------------------------

local function convert(c, items)
  local out = {}
  for i, raw in ipairs(items) do
    local severity = raw.severity
    if type(severity) ~= "number" or not FACES[severity] then severity = 1 end
    out[i] = {
      c = c, c_encoding = c.encoding, raw = raw, severity = severity,
      message = tostring(raw.message),
      source = type(raw.source) == "string" and raw.source or c.name,
      code = (type(raw.code) == "string" or type(raw.code) == "number") and raw.code or nil,
    }
  end
  return out
end

local function changed_list()
  if not list_timer and buffer.get(LIST) then
    list_timer = timer.after(0, function()
      list_timer = nil
      render_list()
    end)
  end
end

local function set(c, path, kind, items)
  local per_client = store[path]
  if not per_client then
    if #items == 0 then return end
    per_client = {}
    store[path] = per_client
  end
  local slot = per_client[c] or {}
  per_client[c] = slot
  slot[kind] = #items > 0 and convert(c, items) or nil
  if not slot.push and not slot.pull and not slot.result_id then
    per_client[c] = nil
    if not next(per_client) then store[path] = nil end
  end
  local buf = buffer.find_by_path(path)
  if buf then refresh(buf) end
  changed_list()
end

local function published(c, params)
  local path = type(params.uri) == "string" and lsp.path(params.uri)
  if not path then return end
  local buf = buffer.find_by_path(path)
  local doc = buf and c.docs[buf]
  if doc and doc.open then
    -- For a text the server no longer has, or that has changed here since it was
    -- sent: what is true of the new one follows.
    local version = params.version
    if type(version) == "number" and version < doc.version or doc.gen ~= buf.gen then return end
    path = buf.path
  end
  set(c, path, "push", params.diagnostics or {})
end

local pulls = setmetatable({}, { __mode = "k" }) -- buf -> { [client] = request id }

local function pull(buf, c)
  if not c:supports("textDocument/diagnostic") then return end
  local doc = c.docs[buf]
  local asked = pulls[buf] or {}
  pulls[buf] = asked
  if asked[c] then c:cancel(asked[c]) end
  local gen, path = buf.gen, buf.path
  local provider = c.capabilities.diagnosticProvider
  local slot = store[path] and store[path][c]
  asked[c] = c:request("textDocument/diagnostic", {
    textDocument = { uri = doc.uri },
    identifier = type(provider) == "table" and provider.identifier or nil,
    previousResultId = slot and slot.result_id,
  }, function(err, report)
    asked[c] = nil
    if err or type(report) ~= "table" or report.kind ~= "full" then return end
    if not buf.alive or buf.gen ~= gen or buf.path ~= path or not c.docs[buf] then return end
    set(c, path, "pull", report.items or {})
    local now = store[path] and store[path][c]
    if report.resultId and report.resultId ~= json.null then
      if not now then
        now = {}
        store[path] = store[path] or {}
        store[path][c] = now
      end
      now.result_id = report.resultId
    end
  end)
end

hooks.add("lsp_notification", function(c, method, params)
  if method == "textDocument/publishDiagnostics" then published(c, params) end
end)

hooks.add("lsp_sync", pull)

hooks.add("lsp_diagnostic_refresh", function(c)
  for buf, doc in pairs(c.docs) do
    if doc.open then pull(buf, c) end
  end
end)

local function forget(c, path)
  local per_client = store[path]
  if not per_client or not per_client[c] then return end
  per_client[c] = nil
  if not next(per_client) then store[path] = nil end
  local buf = buffer.find_by_path(path)
  if buf then refresh(buf) end
  changed_list()
end

hooks.add("lsp_detach", function(buf, c, uri)
  -- The path it was open as: the buffer may have been saved under another name.
  forget(c, lsp.path(uri))
  if not buf.alive then
    shown[buf] = nil
  elseif shown[buf] then
    refresh(buf)
  end
end)

hooks.add("lsp_attach", function(buf)
  if store[buf.path] then refresh(buf) end
end)

hooks.add("lsp_exit", function(c)
  local paths = {}
  for path, per_client in pairs(store) do
    if per_client[c] then paths[#paths + 1] = path end
  end
  for _, path in ipairs(paths) do forget(c, path) end
end)

hooks.add("after_change", function(buf, pos, new_finish, old_len)
  local list = shown[buf]
  if not list then return end
  local delay = vars.get("lsp_diagnostic_delay_ms")
  if delay > 0 and view.current().buf == buf then
    typing[buf] = core.sys.now() + delay
    typing_timer = typing_timer or timer.after(delay, typed_long_ago)
  end
  local n = new_finish - pos
  local finish = pos + old_len
  local touched = false
  for i = 1, #list do
    local d = list[i]
    if d.e >= pos and d.s <= finish then touched = true end
    if old_len > 0 then
      if d.s >= finish then d.s = d.s - old_len elseif d.s > pos then d.s = pos end
      if d.e >= finish then d.e = d.e - old_len elseif d.e > pos then d.e = pos end
    end
    if n > 0 then
      if d.e > pos then d.e = d.e + n end
      if d.s >= pos then d.s = d.s + n end
      if d.e < d.s then d.e = d.s end
    end
  end
  -- decor moved the underlines the edit did not touch, and dropped the rest.
  if touched then decorate(buf) else show_line_messages(buf) end
end)

---------------------------------------------------------------------------
-- The mode line
---------------------------------------------------------------------------

modes.define_segment("lsp_diagnostics", "right", 45, function(v)
  local list = shown[v.buf]
  if not list then return nil end
  local counts = { 0, 0, 0, 0 }
  for i = 1, #list do counts[list[i].severity] = counts[list[i].severity] + 1 end
  local out = {}
  for severity = 1, 4 do
    if counts[severity] > 0 then out[#out + 1] = LETTERS[severity] .. counts[severity] end
  end
  return table.concat(out, " ")
end)

---------------------------------------------------------------------------
-- The echo area
---------------------------------------------------------------------------

local function one_line(s) return (s:gsub("%s*[\r\n]+%s*", " ")) end

local function describe(d)
  local tail = d.source
  if d.code then tail = tail .. " " .. tostring(d.code) end
  return ("%s: %s (%s)"):format(NAMES[d.severity], one_line(d.message), tail)
end

-- The diagnostic for point: the worst one containing it, else the worst on its line.
local function for_point(buf, pos)
  local list = shown[buf]
  if not list then return nil end
  local line = buf:byte_to_line(pos)
  local ls, le = buf:line_bounds(line)
  local best, best_rank
  for i = 1, #list do
    local d = list[i]
    if d.s > le then break end
    if d.e >= ls then
      local rank = d.severity + ((d.s <= pos and pos < math.max(d.e, d.s + 1)) and 0 or 10)
      if not best or rank < best_rank then best, best_rank = d, rank end
    end
  end
  return best
end

local rest_timer, rest_until
local at_view, at_point, at_buf
local message       -- what is in the echo area from here, or nil
local seen_count = 0 -- echo.count at the end of the last event
local arrived_count  -- echo.count when point got where it is

local function ours() return message and echo.last == message end

local function show(d)
  message = describe(d)
  echo.show(message, false, true)
  arrived_count = echo.count
end

local function rested()
  local wait = rest_until - core.sys.now()
  if wait > 0 then
    rest_timer = timer.after(wait, rested)
    return
  end
  rest_timer = nil
  if minibuffer.depth() > 0 or commands.busy() then return end
  -- A message since point got here is something else to read.
  if echo.count ~= arrived_count and echo.last ~= "" then return end
  local v = view.current()
  local d = for_point(v.buf, v:point())
  if d and not (ours() and describe(d) == message) then show(d) end
end

local at_mode -- lsp_inline_diagnostics of the current buffer at the last event

hooks.add("post_event", function()
  local v = view.current()
  local buf = v.buf
  local point = v:point()
  local mode = vars.get("lsp_inline_diagnostics", buf)
  local moved = v ~= at_view or buf ~= at_buf or point ~= at_point
  if moved or rest_dirty or mode ~= at_mode then
    if at_buf and at_buf ~= buf and at_buf.alive and shown[at_buf] then show_line_messages(at_buf) end
    if shown[buf] or mode ~= at_mode then show_line_messages(buf) end
    at_mode = mode
  end
  if moved or rest_dirty then
    -- A message of the command that moved point counts as one that came after.
    if moved then arrived_count = seen_count end
    at_view, at_buf, at_point, rest_dirty = v, buf, point, false
    local d = minibuffer.depth() == 0 and for_point(buf, point)
    if ours() and not (d and describe(d) == message) then
      echo.clear()
      message = nil
    end
    local delay = vars.get("lsp_diagnostic_delay_ms")
    if d and delay > 0 then
      rest_until = core.sys.now() + delay
      if not rest_timer then rest_timer = timer.after(delay, rested) end
    end
  end
  seen_count = echo.count
end)

---------------------------------------------------------------------------
-- Moving
---------------------------------------------------------------------------

function M.of(buf)
  return shown[buf] or {}
end

function M.at(buf, s, e, c)
  local out = json.array {}
  for _, d in ipairs(M.of(buf)) do
    if d.c == c and d.s <= e and d.e >= s then out[#out + 1] = d.raw end
  end
  return out
end

local function move(forward)
  local v = view.current()
  local list = shown[v.buf]
  if not list then
    echo.show("No diagnostics")
    return
  end
  local point, target, wrapped = v:point(), nil, false
  if forward then
    for i = 1, #list do
      if list[i].s > point then
        target = list[i]
        break
      end
    end
  else
    for i = #list, 1, -1 do
      if list[i].s < point then
        target = list[i]
        -- The first (worst) of those at one place.
        while i > 1 and list[i - 1].s == target.s do
          i = i - 1
          target = list[i]
        end
        break
      end
    end
  end
  if not target then
    target, wrapped = forward and list[1] or list[#list], true
  end
  v:set_point(math.min(target.s, v.buf:len()))
  show(target)
  if wrapped then
    message = "Wrapped: " .. message
    echo.show(message, false, true)
    arrived_count = echo.count
  end
  at_view, at_buf, at_point = v, v.buf, v:point()
end

local function times()
  local n = commands.prefix_arg
  return type(n) == "number" and math.max(1, n) or 1
end

commands.define("lsp_next_diagnostic", function()
  for _ = 1, times() do move(true) end
end, "move to the next diagnostic of the buffer")

commands.define("lsp_previous_diagnostic", function()
  for _ = 1, times() do move(false) end
end, "move to the previous diagnostic of the buffer")

---------------------------------------------------------------------------
-- Lists
---------------------------------------------------------------------------

-- Places of the diagnostics of `buf`, or of every file of its project (else of the
-- directory of its server), by file and position.
local function places(buf, whole)
  local out = {}
  local root
  if whole then
    local c = lsp.clients(buf)[1]
    root = project.root(buf) or c and c.root
  end
  local function add(path, d, open)
    local p = { path = path, severity = d.severity, message = d.message, d = d }
    if open then
      local line = open:byte_to_line(math.min(d.s, open:len()))
      p.line, p.column = line, math.min(d.s, open:len()) - open:line_to_byte(line)
      p.buf, p.pos, p.finish = open, d.s, d.e
    else
      local r = d.raw.range
      p.line, p.column, p.character = r.start.line, r.start.character, r.start.character
      p.end_line, p.end_character, p.encoding = r["end"].line, r["end"].character, d.c_encoding
    end
    out[#out + 1] = p
  end
  if not whole then
    for _, d in ipairs(M.of(buf)) do add(buf.path, d, buf) end
  elseif root then
    for path, per_client in pairs(store) do
      if path:sub(1, #root + 1) == root .. "/" then
        local open = buffer.find_by_path(path)
        local skip = open and text.lone_cr(open) or not open and text.lone_cr_file(path)
        if not skip then
          if open and shown[open] then
            for _, d in ipairs(shown[open]) do add(path, d, open) end
          else
            for _, slot in pairs(per_client) do
              for _, kind in ipairs { "push", "pull" } do
                for _, d in ipairs(slot[kind] or {}) do add(path, d, nil) end
              end
            end
          end
        end
      end
    end
  end
  table.sort(out, function(a, b)
    if a.path ~= b.path then return a.path < b.path end
    if a.line ~= b.line then return a.line < b.line end
    return a.column < b.column
  end)
  return out
end

commands.define("lsp_search_diagnostics", function()
  local buf = buffer.current()
  local whole = commands.prefix_arg ~= nil
  local list = places(buf, whole)
  if #list == 0 then
    echo.show("No diagnostics")
    return
  end
  for _, p in ipairs(list) do
    p.text = LETTERS[p.severity] .. " " .. one_line(p.message)
    p.note = (whole and (xref.relative(p.path, buf) .. ":") or "") .. (p.line + 1)
  end
  xref.pick("diagnostic", list)
end, "pick a diagnostic of the buffer (C-u: of the project) from a list, with preview")

local listing -- { buf = the buffer it was made for, whole, rows = places by line }

local map = keymap.new()
modes.define_major("diagnostics-mode", { label = "Diagnostics", keymap = map,
  doc = "A list of what the language servers report. enter visits, n / p move, g lists again, q closes." })

render_list = function()
  local out = buffer.get(LIST)
  if not out or not listing then return end
  local of = listing.buf
  local rows = of.alive and places(of, listing.whole) or {}
  local lines = {}
  for i, p in ipairs(rows) do
    lines[i] = ("%s:%d:%d: %s: %s"):format(xref.relative(p.path, of.alive and of or nil), p.line + 1, p.column + 1,
      NAMES[p.severity], one_line(p.message))
  end
  listing.rows = rows
  local content = #rows > 0 and table.concat(lines, "\n") or "No diagnostics"
  if out:text() == content then return end
  buffer.with_writable(out, function()
    edit.replace(out, 0, out:len(), content, { undo = false, force = true })
  end)
  -- The severity word of each row, in its colour.
  local spans, at = {}, 0
  for i, p in ipairs(rows) do
    local s = lines[i]:find(" " .. NAMES[p.severity] .. ": ", 1, true)
    spans[i] = { start = at + s, finish = at + s + #NAMES[p.severity], face = LIST_FACES[p.severity] }
    at = at + #lines[i] + 1
  end
  decor.set(out, NS, spans)
end

local function open_list(whole)
  local of = buffer.current()
  if of.name == LIST then
    of = listing and listing.buf or of
  end
  listing = { buf = of, whole = whole, rows = {} }
  local out = buffer.get_or_create(LIST, { special = true, read_only = true })
  if out.major_mode ~= "diagnostics-mode" then modes.set_major(out, "diagnostics-mode") end
  render_list()
  window.display_buffer(out, { select = true })
  view.current():set_point(0)
end

commands.define("lsp_diagnostics", function() open_list(false) end,
  "list the diagnostics of this buffer in *Diagnostics*")
commands.define("lsp_project_diagnostics", function() open_list(true) end,
  "list the diagnostics of the project in *Diagnostics*")

commands.define("lsp_diagnostics_visit", function()
  local out = buffer.current()
  local p = listing and listing.rows[out:byte_to_line(view.current():point()) + 1]
  if not p then return end
  local target = p.buf and p.buf.alive and p.buf or buffer.find_by_path(p.path)
  if target then
    window.display_buffer(target, { select = true })
  elseif not require("cmd.files").visit(p.path, true) then
    return
  end
  xref.jump(p)
end, "go to the diagnostic on this line")

commands.define("lsp_diagnostics_refresh", function() render_list() end, "list the diagnostics again")

keymap.bind(map, "enter", "lsp_diagnostics_visit")
keymap.bind(map, "n", "next_line")
keymap.bind(map, "p", "previous_line")
keymap.bind(map, "g", "lsp_diagnostics_refresh")
keymap.bind(map, "q", "quit_window")

return M
