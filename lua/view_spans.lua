-- view_spans: highlights computed for the visible lines only (hi-lock, the symbol
-- highlight, TODO words, merge conflicts), so the size of a buffer does not matter.
--
-- API
--   view_spans.layer(ns, scan) -> layer        decor namespace `ns`
--       scan(buf, data, first, last, add)      adds the spans of lines first..last (0-based);
--                                              add(start, finish, face) is false when the
--                                              buffer has enough of them
--   layer:set(buf, data)      shows the layer in buf; call it again when data changed
--   layer:get(buf) -> data | nil
--   layer:remove(buf)
--   layer:clear()             from every buffer
--
-- After every event a layer is redrawn only where the text, the lines in view or the data
-- changed; a buffer in no window has no spans.
local decor = require "decor"
local hooks = require "hooks"
local window = require "window"

local M = {}

local MAX_SPANS = 2000

local layers = {}

local Layer = {}
Layer.__index = Layer

-- The lines of `buf` in view: merged { first, last } ranges and a string naming them.
local function visible(buf)
  local ranges, parts = {}, {}
  local line_count = buf:line_count()
  -- No windows yet while files named on the command line are opened.
  for _, w in ipairs(window.current() and window.list() or {}) do
    local v = w.view
    if v.buf == buf then
      local vis = math.max(v:visible_lines(), 1)
      local first = math.max(0, v.scroll_line)
      if v.follow then
        local line = buf:byte_to_line(math.min(v:point(), buf:len()))
        if line < first then
          first = line
        elseif line > first + vis - 1 then
          first = line - vis + 1
        end
      end
      -- and the row partly in view below the whole ones
      local last = math.min(first + vis, line_count - 1)
      parts[#parts + 1] = string.format("%s:%d:%d", tostring(v.id), first, last)
      if last >= first then ranges[#ranges + 1] = { first, last } end
    end
  end
  table.sort(ranges, function(a, b) return a[1] < b[1] end)
  local merged = {}
  for _, r in ipairs(ranges) do
    local last = merged[#merged]
    if last and r[1] <= last[2] + 1 then
      if r[2] > last[2] then last[2] = r[2] end
    else
      merged[#merged + 1] = r
    end
  end
  return merged, table.concat(parts, "|")
end

local function refresh(layer, buf, st)
  local ranges, where = visible(buf)
  if st.gen == buf.gen and st.where == where then return end
  st.gen, st.where = buf.gen, where
  local spans, n = {}, 0
  local function add(start, finish, face)
    if n >= MAX_SPANS then return false end
    n = n + 1
    spans[n] = { start = start, finish = finish, face = face }
    return true
  end
  for _, r in ipairs(ranges) do
    layer.scan(buf, st.data, r[1], r[2], add)
  end
  if n > 0 then
    decor.set(buf, layer.ns, spans)
  else
    decor.clear(buf, layer.ns)
  end
end

function Layer:set(buf, data)
  local st = { data = data }
  self.states[buf] = st
  refresh(self, buf, st)
end

function Layer:get(buf)
  local st = self.states[buf]
  return st and st.data
end

function Layer:remove(buf)
  if self.states[buf] then
    self.states[buf] = nil
    decor.clear(buf, self.ns)
  end
end

function Layer:clear()
  for buf in pairs(self.states) do
    if buf.alive then self:remove(buf) end
  end
end

function M.layer(ns, scan)
  local layer = setmetatable({ ns = ns, scan = scan,
    states = setmetatable({}, { __mode = "k" }) }, Layer)
  layers[#layers + 1] = layer
  return layer
end

hooks.add("post_event", function()
  for _, layer in ipairs(layers) do
    for buf, st in pairs(layer.states) do
      if buf.alive then refresh(layer, buf, st) else layer.states[buf] = nil end
    end
  end
end)

hooks.add("buffer_killed", function(buf)
  for _, layer in ipairs(layers) do layer.states[buf] = nil end
end)

return M
