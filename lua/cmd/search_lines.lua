-- cmd.search_lines: pick a line from a list that filters while typing (Consult), with preview.
--
-- Commands
--   search_lines       M-s l     lines of this buffer, from the current line on, then from the top
--   search_lines_all   M-s S-l   the same, followed by the lines of every other open buffer
-- Words match in any order (lua/orderless.lua). Moving through the list shows each line in the
-- window; Enter goes there and leaves the mark at the old point, C-g changes nothing.
-- Blank lines are left out; a narrowed buffer offers only its visible part.
local buffer = require "buffer"
local commands = require "commands"
local echo = require "echo"
local narrow = require "narrow"
local orderless = require "orderless"
local preview = require "preview"
local prompt = require "prompt"
local view = require "view"

-- Appends the non-blank lines of buf. Tabs become spaces, so byte offsets stay the same.
local function add_lines(out, buf)
  local lo, hi = narrow.bounds(buf)
  local text = buf:read(lo, hi - lo)
  local line, start, len = buf:byte_to_line(lo), 1, #text
  local first = 0 -- the next byte that is no space, searched once per run of blank lines
  while start <= len do
    local stop = text:find("\n", start, true) or len + 1
    if start > first then first = text:find("%S", start) end
    if not first then break end
    if first < stop then
      local n = #out + 1
      out[n] = {
        text = text:sub(start, stop - 1):gsub("[\t\r]", " "), id = n,
        buf = buf, line = line, pos = lo + start - 1, indent = first - start,
      }
    end
    start, line = stop + 1, line + 1
  end
end

-- The lines from `line` on come first.
local function rotate(items, line)
  local n, first = #items, 1
  while first <= n and items[first].line < line do first = first + 1 end
  if first == 1 or first > n then return items end
  local out = {}
  for i = 1, n do
    local item = items[(first + i - 2) % n + 1]
    item.id = i
    out[i] = item
  end
  return out
end

local function search(label, all)
  local v = view.current()
  local own = v.buf
  local items = {}
  add_lines(items, own)
  items = rotate(items, own:byte_to_line(v:point()))
  if all then
    for _, buf in ipairs(buffer.list()) do
      if buf ~= own and buf.alive and not buf.special then add_lines(items, buf) end
    end
  end
  if #items == 0 then
    echo.show("No lines to search")
    return
  end

  local p = preview.start()
  local state
  -- Where Enter goes: the first match in the line, else its first character.
  local function target(cand, spans)
    return cand.pos + (spans[1] and spans[1][1] or cand.indent)
  end
  local function matches(cand, input) return orderless.compile(input):spans(cand.text) end

  local input
  local answer = prompt.read(label, {
    source = {
      category = "line",
      sort = "source",
      styles = { "orderless" },
      preselect = "first",
      candidates = function() return items end,
      annotate = function(cand)
        local where = tostring(cand.line + 1)
        if all then where = cand.buf.name .. ":" .. where end
        return { { text = where, face = "completion_annotation" } }
      end,
    },
    remember_input = true,
    on_select = function(_, st, cand)
      state = st
      if not cand then
        p.reset()
        return
      end
      local found = matches(cand, st.text)
      local spans = {
        { start = cand.pos, finish = cand.pos + #cand.text, face = "completions_highlight", priority = 1 },
      }
      for i, m in ipairs(found) do
        spans[i + 1] = { start = cand.pos + m[1], finish = cand.pos + m[2], face = "isearch", priority = 2 }
      end
      p.show(cand.buf, target(cand, found), spans)
    end,
    on_done = function(st)
      input = st.text
      p.finish()
    end,
  })
  if answer == nil then return end
  local cand = state.choice
  if not cand then
    echo.error("No line selected")
    return
  end
  p.go(cand.buf, target(cand, matches(cand, input)))
end

commands.define("search_lines", function() search("search lines", false) end,
  "Pick a line of this buffer from a list, with preview")
commands.define("search_lines_all", function() search("search all lines", true) end,
  "Pick a line of any open buffer from a list, with preview")
