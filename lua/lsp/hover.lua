-- lsp.hover: documentation in a popup at point, and the signature of the call being
-- typed in the echo area.
--
-- The popup goes under point or above it (lua/popup_place.lua), shows the diagnostics
-- at point above the Markdown documentation (markers taken out, code in the code
-- face), scrolls with C-v / M-v, the page keys and the wheel, and is closed by the
-- next command, a click or escape / C-g.
-- Signature help asks only when a trigger character of the server is typed (and on
-- "," and ")" while one is shown), and never takes over another message.
--
-- Commands
--   lsp_hover                  C-c l h
--   lsp_hover_scroll_down / lsp_hover_scroll_up / lsp_hover_close   (while it is open)
--
-- API
--   hover.state() -> { lines (all, wrapped), top, rows, rect } | nil
--   hover.contains(x, y) -> bool     hover.scroll(rows)
--   hover.render(markdown) -> { { text, spans = { { s, e, face } } }, ... }
local buffer = require "buffer"
local commands = require "commands"
local core = require "core"
local decor = require "decor"
local diagnostics = require "lsp.diagnostics"
local echo = require "echo"
local edit = require "edit"
local faces = require "faces"
local hooks = require "hooks"
local keymap = require "keymap"
local lsp = require "lsp"
local minibuffer = require "minibuffer"
local popup_place = require "popup_place"
local vars = require "vars"
local view = require "view"
local which_key = require "which_key"
local window = require "window"

local M = {}

local MAX_ROWS, MAX_COLS = 15, 80
local NS = "hover"
local VIEW = core.ui.VIEW
local VIEW_FLAGS = VIEW.HIDE_CURSOR + VIEW.OPAQUE

vars.define("lsp_signature_help", {
  default = true,
  type = "boolean",
  buffer_local = true,
  doc = "Show the signature of a call in the echo area while its arguments are typed.",
})

---------------------------------------------------------------------------
-- Markdown
---------------------------------------------------------------------------

-- One line of running text without its markers.
local function inline(line)
  local out, spans, len = {}, {}, 0
  local function add(piece, face)
    if face and piece ~= "" then spans[#spans + 1] = { s = len, e = len + #piece, face = face } end
    out[#out + 1] = piece
    len = len + #piece
  end
  local i, n = 1, #line
  while i <= n do
    local c = line:sub(i, i)
    local stop, piece, face, after
    if c == "\\" and line:find("^\\%p", i) then
      piece, after = line:sub(i + 1, i + 1), i + 2
    elseif c == "`" then
      local ticks = line:match("^`+", i)
      stop = line:find(ticks, i + #ticks, true)
      if stop then
        piece, face, after = line:sub(i + #ticks, stop - 1), "code", stop + #ticks
      end
    elseif c == "*" or c == "_" then
      -- "_" inside a name is no emphasis.
      if c == "*" or i == 1 or not line:sub(i - 1, i - 1):match("[%w_]") then
        local marks = line:match("^%*%*", i) or line:match("^__", i) or c
        if not line:sub(i + #marks, i + #marks):match("^%s?$") then
          stop = line:find(marks, i + #marks + 1, true)
          if stop and not line:sub(stop - 1, stop - 1):match("%s") then
            piece = line:sub(i + #marks, stop - 1):gsub("\\(%p)", "%1"):gsub("`", "")
            face, after = #marks == 2 and "strong" or "emphasis", stop + #marks
          end
        end
      end
    elseif c == "[" then
      local label, finish = line:match("^%[([^%]]*)%]%b()()", i)
      if label then piece, face, after = label:gsub("`", ""), "link", finish end
    elseif c == "<" then
      local url, finish = line:match("^<(%a+://[^>%s]+)>()", i)
      if url then piece, face, after = url, "link", finish end
    end
    if after then
      add(piece, face)
      i = after
    else
      local plain = line:match("^[^\\`*_%[<]+", i) or c
      add(plain)
      i = i + #plain
    end
  end
  return table.concat(out), spans
end

local ENTITIES = { nbsp = " ", lt = "<", gt = ">", amp = "&", quot = '"' }

function M.render(markdown)
  local lines, fence, blank = {}, nil, false
  local function add(text, spans)
    local empty = text == ""
    -- One empty line at most, none first.
    if empty and (blank or #lines == 0) then return end
    blank = empty
    lines[#lines + 1] = { text = text, spans = spans or {} }
  end
  local source = markdown:gsub("\r", ""):gsub("\t", "    "):gsub("%z", "")
  for line in (source .. "\n"):gmatch("([^\n]*)\n") do
    local mark = line:match("^%s*(```+)") or line:match("^%s*(~~~+)")
    if fence then
      if mark and mark:sub(1, #fence) == fence then
        fence = nil
      else
        add(line, line ~= "" and { { s = 0, e = #line, face = "code" } })
      end
    elseif mark then
      fence = mark
    elseif line:match("^%s*[-*_][-*_ ]*$") and #line:gsub("%s", "") >= 3 then
      add("────────", { { s = 0, e = #"────────", face = "shadow" } })
    else
      local title = line:match("^#+%s+(.*)")
      local text, spans = inline((title or line):gsub("&(%a+);", ENTITIES):gsub("%s+$", ""))
      if title and text ~= "" then spans = { { s = 0, e = #text, face = "completion_match" } } end
      add(text, spans)
    end
  end
  while lines[#lines] and lines[#lines].text == "" do lines[#lines] = nil end
  return lines
end

-- Lines no wider than `cols`, cut after a space where there is one.
local function wrap(lines, cols)
  local out = {}
  for _, line in ipairs(lines) do
    local text, from = line.text, 1
    repeat
      local i, width, space = from, 0, nil
      while i <= #text do
        local byte = text:byte(i)
        local n = byte < 0xC0 and 1 or byte < 0xE0 and 2 or byte < 0xF0 and 3 or 4
        local w = core.text.width(text:sub(i, i + n - 1))
        if width + w > cols and i > from then break end
        width = width + w
        if byte == 32 then space = i end
        i = i + n
      end
      local stop, after = i - 1, i
      if i <= #text and space and space > from and text:byte(i) ~= 32 then
        stop, after = space - 1, space + 1
      elseif text:byte(i) == 32 then
        after = i + 1
      end
      local spans = {}
      for _, span in ipairs(line.spans) do
        local s, e = math.max(span.s, from - 1), math.min(span.e, stop)
        if e > s then spans[#spans + 1] = { s = s - from + 1, e = e - from + 1, face = span.face } end
      end
      out[#out + 1] = { text = text:sub(from, stop), spans = spans }
      from = after
    until from > #text
  end
  return out
end

---------------------------------------------------------------------------
-- The popup
---------------------------------------------------------------------------

-- { view, buf, pos, gen, point, source, lines, cols, top, rows, rect }
local popup
local pop_buf, pop_view

local map = keymap.new()
map.name = "lsp-hover"
for key, command in pairs {
  ["C-v"] = "lsp_hover_scroll_down", pagedown = "lsp_hover_scroll_down",
  ["M-v"] = "lsp_hover_scroll_up", pageup = "lsp_hover_scroll_up",
  escape = "lsp_hover_close", ["C-g"] = "lsp_hover_close",
} do
  keymap.bind(map, key, command)
end

local function close()
  if not popup then return end
  popup = nil
  keymap.pop(map)
  window.panel_changed()
end

local function ensure_view()
  if pop_view then return end
  pop_buf = buffer.new(" *hover*", { special = true, read_only = true })
  pop_view = view.new(pop_buf)
  pop_view.wrap = false
  pop_view.fill_column = 0
  pop_view.show_whitespace = 0
  pop_view.family = 0
  pop_view.follow = false
end

local function fill(rows)
  local p = popup
  p.rows = rows
  p.top = math.max(1, math.min(p.top, #p.lines - rows + 1))
  local out, spans, cols, at = {}, {}, 1, 0
  for r = 1, rows do
    local line = p.lines[p.top + r - 1]
    out[r] = line.text
    cols = math.max(cols, core.text.width(line.text))
    for _, span in ipairs(line.spans) do
      spans[#spans + 1] = { start = at + span.s, finish = at + span.e, face = span.face }
    end
    at = at + #line.text + 1
  end
  local text = table.concat(out, "\n")
  if pop_buf:text() ~= text then edit.replace(pop_buf, 0, pop_buf:len(), text, { undo = false, force = true }) end
  decor.set(pop_buf, NS, spans)
  return cols
end

local function sync()
  local p = popup
  if not p then return end
  local m = core.ui.metrics()
  local pad_x, pad_y = core.ui.scale_px(popup_place.PAD_X), core.ui.scale_px(popup_place.PAD_Y)
  local max_cols = math.max(1, math.min(MAX_COLS, math.floor((m.fb_w - 2 * pad_x) / m.char_w)))
  if p.cols ~= max_cols then
    p.cols, p.lines = max_cols, wrap(p.source, max_cols)
  end
  local rect = popup_place.place(p.view.id, p.pos, math.min(MAX_ROWS, #p.lines), fill, max_cols)
  p.rect = rect
  if not rect then
    core.ui.set_rect(pop_view.id, { x = 0, y = 0, w = 0, h = 0, flags = VIEW_FLAGS })
    return
  end
  core.ui.set_style(pop_view.id, faces.id("completion_popup"), pad_x, pad_y)
  core.ui.set_rect(pop_view.id, { x = rect.x, y = rect.y, w = rect.w, h = rect.h, flags = VIEW_FLAGS })
  pop_view:invalidate()
  pop_view:sync()
end

window.add_panel({
  visible = function() return popup ~= nil and not which_key.visible() end,
  place = function(_, ids)
    ensure_view()
    ids[#ids + 1] = pop_view.id
  end,
  sync = sync,
})

local function open(v, pos, source)
  close()
  if #source == 0 then return false end
  popup = { view = v, buf = v.buf, pos = pos, gen = v.buf.gen, point = v:point(), source = source, top = 1 }
  keymap.push(map)
  window.panel_changed()
  return true
end

function M.state()
  local p = popup
  if not p or not p.lines then return nil end
  return { lines = p.lines, top = p.top, rows = p.rows, rect = p.rect }
end

function M.contains(x, y)
  local r = popup and popup.rect
  return r ~= nil and x >= r.x and x < r.x + r.w and y >= r.y and y < r.y + r.h
end

function M.scroll(rows)
  if not popup or not popup.lines then return end
  popup.top = math.max(1, math.min(popup.top + rows, #popup.lines - popup.rows + 1))
end

local function page() return popup and popup.rows and math.max(1, popup.rows - 1) or 1 end

commands.define("lsp_hover_scroll_down", function() M.scroll(page()) end, "scroll the documentation popup down")
commands.define("lsp_hover_scroll_up", function() M.scroll(-page()) end, "scroll the documentation popup up")
commands.define("lsp_hover_close", close, "close the documentation popup")

-- Hover contents in every form LSP has had, as Markdown.
local function markdown_of(contents)
  if type(contents) == "string" then return contents end
  if type(contents) ~= "table" then return "" end
  if type(contents.value) == "string" then
    if contents.language then return "```" .. contents.language .. "\n" .. contents.value .. "\n```" end
    if contents.kind == "plaintext" then return "```\n" .. contents.value .. "\n```" end
    return contents.value
  end
  local parts = {}
  for i, part in ipairs(contents) do parts[i] = markdown_of(part) end
  return table.concat(parts, "\n\n")
end

local function hover_source(buf, pos, markdown)
  local lines = {}
  local found = diagnostics.at_point(buf, pos)
  for _, d in ipairs(found) do
    lines[#lines + 1] = { text = d.text, spans = { { s = 0, e = #d.text, face = d.face } } }
  end
  local docs = M.render(markdown)
  if #found > 0 and #docs > 0 then lines[#lines + 1] = { text = "", spans = {} } end
  for _, line in ipairs(docs) do lines[#lines + 1] = line end
  return lines
end

commands.define("lsp_hover", function()
  local buf, v = buffer.current(), view.current()
  local pos = v:point()
  close()
  local handle = lsp.gather(buf, "textDocument/hover", function(c)
    return lsp.position_params(c, buf, pos)
  end, function(answers, err)
    local parts = {}
    for _, a in ipairs(answers) do
      local part = markdown_of(a.result.contents)
      if part:find("%S") then parts[#parts + 1] = part end
    end
    if view.current() ~= v or minibuffer.depth() > 0 then return end
    if not open(v, pos, hover_source(buf, pos, table.concat(parts, "\n\n---\n\n"))) then
      echo.show(err and ("Language server: " .. tostring(err.message)) or "No documentation here")
    end
  end, { stale = "point" })
  if not handle then
    local source = hover_source(buf, pos, "")
    if not open(v, pos, source) then lsp.unavailable(buf) end
  end
end, "show the documentation and diagnostics of what is at point in a popup")

---------------------------------------------------------------------------
-- Signature help
---------------------------------------------------------------------------

local signature -- { buf, line, message, handle }

local function end_signature()
  if signature and signature.message and echo.last == signature.message then echo.clear() end
  if signature and signature.handle then signature.handle:cancel() end
  signature = nil
end

-- The byte of `s` that the UTF-16 unit `units` starts.
local function byte_of(s, units)
  local i = 1
  while units > 0 and i <= #s do
    local b = s:byte(i)
    local n = b < 0xC0 and 1 or b < 0xE0 and 2 or b < 0xF0 and 3 or 4
    units = units - (n == 4 and 2 or 1)
    i = i + n
  end
  return i
end

-- The signature as one line, the parameter being typed in brackets.
local function format(help)
  local signatures = help.signatures
  if type(signatures) ~= "table" or #signatures == 0 then return nil end
  local at = type(help.activeSignature) == "number" and help.activeSignature or 0
  local s = signatures[at + 1] or signatures[1]
  local label = tostring(s.label)
  local active = type(s.activeParameter) == "number" and s.activeParameter
    or type(help.activeParameter) == "number" and help.activeParameter or 0
  local parameter = type(s.parameters) == "table" and s.parameters[active + 1]
  local from, to
  if parameter and type(parameter.label) == "table" then
    from, to = byte_of(label, parameter.label[1]), byte_of(label, parameter.label[2]) - 1
  elseif parameter and type(parameter.label) == "string" then
    from, to = label:find(parameter.label, (label:find("(", 1, true) or 0) + 1, true)
  end
  if from then label = label:sub(1, from - 1) .. "[" .. label:sub(from, to) .. "]" .. label:sub(to + 1) end
  label = label:gsub("%s*\n%s*", " ")
  if #signatures > 1 then label = label .. ("  (%d of %d)"):format(at + 1, #signatures) end
  return label
end

local function listed(list, ch)
  for _, c in ipairs(type(list) == "table" and list or {}) do
    if c == ch then return true end
  end
  return false
end

-- Is `ch`, just typed, a reason to ask?
local function triggers(buf, ch)
  for _, c in ipairs(lsp.clients(buf)) do
    local provider = c:supports("textDocument/signatureHelp") and c.capabilities.signatureHelpProvider
    if type(provider) == "table" then
      if listed(provider.triggerCharacters, ch) then return true end
      if signature and (ch == "," or ch == ")" or listed(provider.retriggerCharacters, ch)) then return true end
    end
  end
  return false
end

hooks.add("post_command", function(name)
  if popup and name ~= "lsp_hover" and name:sub(1, 10) ~= "lsp_hover_" then close() end
  if name ~= "self_insert" then return end
  local buf, v = buffer.current(), view.current()
  local point = v:point()
  if point == 0 or minibuffer.depth() > 0 or not vars.get("lsp_signature_help", buf) then return end
  local ch = buf:read(buf:prev_char(point), point - buf:prev_char(point))
  if not triggers(buf, ch) then return end
  local previous = signature
  if previous and previous.handle then previous.handle:cancel() end
  local state = { buf = buf, line = buf:byte_to_line(point), message = previous and previous.message }
  signature = state
  local count = echo.count
  state.handle = lsp.gather(buf, "textDocument/signatureHelp", function(c)
    local params = lsp.position_params(c, buf, point)
    params.context = { triggerKind = 2, triggerCharacter = ch, isRetrigger = previous ~= nil }
    return params
  end, function(answers)
    if signature ~= state then return end
    -- A message that came meanwhile stays.
    if echo.count ~= count and echo.last ~= state.message and echo.last ~= "" then return end
    local message
    for _, a in ipairs(answers) do
      message = message or format(a.result)
    end
    if not message then return end_signature() end
    state.message = message
    echo.show(message, false, true)
  end)
end)

hooks.add("post_event", function()
  local p = popup
  if p and (view.current() ~= p.view or p.view.buf ~= p.buf or p.buf.gen ~= p.gen or p.view:point() ~= p.point) then
    close()
  end
  local s = signature
  if s then
    local v = view.current()
    if v.buf ~= s.buf or s.buf:byte_to_line(v:point()) ~= s.line then end_signature() end
  end
end)

hooks.add("pre_event", function(ev)
  if not popup then return end
  local kind = ev.kind
  if kind == core.EV.FOCUS and ev.button == 0 then
    close()
  elseif kind == core.EV.MOUSE_DOWN and not M.contains(ev.x, ev.y) then
    close()
  end
end)

return M
