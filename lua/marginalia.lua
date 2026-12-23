-- marginalia: notes beside completion candidates. No UI and no minibuffer here.
--
-- Frozen interface (0.5.1 contract)
--   marginalia.register(category, fn)
--       fn(cand, env) -> array of fields, or nil for no note
--       field: { text = string, face = name?, width = columns?, right = bool? }
--         width pads and cuts the field (right: aligned right); without it the text is as long
--         as it is. Fields are separated by two spaces.
--   marginalia.annotate(source, cand, env) -> { { text, face | nil }, ... } | nil
--       The note as segments whose texts join to one line of at most env.cols display columns,
--       cut on a character boundary with "…". Fields with a width line up between candidates.
--       source.annotate(cand, env), when present, replaces the annotator of source.category.
--       nil when completion_annotations is off, nothing is registered or the annotator failed.
--   env: { full = the input with cand inserted, cols = columns left for the note,
--          buf = the buffer the prompt was opened from }
-- Called for the visible candidates only, on every change of the list.
local core = require "core"
local buffer = require "buffer"
local commands = require "commands"
local dired = require "dired"
local echo = require "echo"
local keymap = require "keymap"
local sources = require "completion_sources"
local vars = require "vars"

vars.define("completion_annotations", {
  default = true,
  type = "boolean",
  doc = "Show notes beside completion candidates.",
})

local M = {}

local annotators = {}
local reported = {}

function M.register(category, fn)
  annotators[category] = fn
  reported[category] = nil
end

---------------------------------------------------------------------------
-- Formatting
---------------------------------------------------------------------------

local ELLIPSIS = "…"

-- One line, with control characters and bad UTF-8 escaped instead of shown raw.
local function one_line(text)
  local s = dired.escape_name(tostring(text))
  if s:find("[%z\1-\31\127]") then
    s = s:gsub("\r", "\\r"):gsub("\t", "\\t")
    if s:find("[%z\1-\8\11-\31\127]") then
      s = s:gsub("[%z\1-\8\11-\31\127]", function(ch)
        return string.format("\\x%02x", ch:byte())
      end)
    end
  end
  return s
end

-- `text` cut to at most `cols` display columns, with "…" when it does not fit.
local function cut(text, cols)
  if cols <= 0 then return "" end
  if core.text.width(text) <= cols then return text end
  if cols == 1 then return ELLIPSIS end
  local n = core.text.fit(text, cols - 1)
  return text:sub(1, n) .. ELLIPSIS
end

local function render_field(field)
  local text = one_line(field.text)
  if field.width ~= nil then
    local width = math.max(0, math.floor(tonumber(field.width) or 0))
    text = cut(text, width)
    local pad = width - core.text.width(text)
    if pad > 0 then
      local spaces = string.rep(" ", pad)
      text = field.right and (spaces .. text) or (text .. spaces)
    end
  end
  return { text = text, face = field.face }
end

local function total_width(segs)
  local total = 0
  for i = 1, #segs do total = total + core.text.width(segs[i].text) end
  return total
end

local function truncate(segs, cols)
  local limit = cols - 1
  local out, used = {}, 0
  for i = 1, #segs do
    local seg = segs[i]
    local w = core.text.width(seg.text)
    if used + w <= limit then
      out[#out + 1] = { text = seg.text, face = seg.face }
      used = used + w
    else
      local room = limit - used
      if room > 0 then
        local n = core.text.fit(seg.text, room)
        if n > 0 then out[#out + 1] = { text = seg.text:sub(1, n), face = seg.face } end
      end
      break
    end
  end
  out[#out + 1] = { text = ELLIPSIS }
  return out
end

local function trim_trailing_blanks(segs)
  for i = #segs, 1, -1 do
    local text = segs[i].text:gsub(" +$", "")
    if text == "" then
      segs[i] = nil
    else
      segs[i].text = text
      break
    end
  end
  return segs
end

---------------------------------------------------------------------------
-- Command notes
---------------------------------------------------------------------------

-- Measured cost of keymap.where_is; once it is worth it, one map per prompt serves every
-- visible command. keymap.gen, modes.gen and the overlay stack change with bindings and prompts.
local where_is_cost
local binding_cache
local SLOW_WHERE_IS = 0.1

local function shortest_first(keys)
  table.sort(keys, function(a, b)
    if #a ~= #b then return #a < #b end
    return a < b
  end)
  return keys
end

local function cached_bindings(buf)
  local modes_mod = package.loaded.modes
  local modes_gen = modes_mod and modes_mod.gen
  local stack = keymap.stack
  local top = stack[#stack]
  local c = binding_cache
  if c and c.buf == buf and c.gen == keymap.gen and c.modes_gen == modes_gen
      and c.stack_len == #stack and c.top == top then
    return c.by_cmd
  end
  local by_cmd = {}
  local bindings = keymap.active_bindings(buf)
  for i = 1, #bindings do
    local b = bindings[i]
    if type(b.cmd) == "string" then
      local keys = by_cmd[b.cmd]
      if not keys then
        keys = {}
        by_cmd[b.cmd] = keys
      end
      keys[#keys + 1] = b.keys
    end
  end
  for _, keys in pairs(by_cmd) do shortest_first(keys) end
  binding_cache = {
    buf = buf, gen = keymap.gen, modes_gen = modes_gen,
    stack_len = #stack, top = top, by_cmd = by_cmd,
  }
  return by_cmd
end

local function command_keys(name, buf)
  if where_is_cost == nil then
    local start = core.sys.now()
    local keys = shortest_first(keymap.where_is(name, buf))
    where_is_cost = core.sys.now() - start
    if where_is_cost > SLOW_WHERE_IS then cached_bindings(buf) end
    return keys
  end
  if where_is_cost > SLOW_WHERE_IS then
    return cached_bindings(buf)[name] or {}
  end
  return shortest_first(keymap.where_is(name, buf))
end

local function first_sentence(doc)
  if type(doc) ~= "string" then return nil end
  local line = doc:match("^%s*([^\r\n]*)")
  if not line or line == "" then return nil end
  line = line:gsub("%s+$", "")
  if line == "" then return nil end
  local sentence = line:match("^(.-[%.%!%?])%s") or line:match("^(.-[%.%!%?])$")
  return sentence or line
end

local function command_annotator(cand, env)
  local name = cand.text
  local fields = {}
  local keys = command_keys(name, env.buf or buffer.current())
  if #keys > 0 then
    local shown = {}
    for i = 1, math.min(2, #keys) do shown[i] = keys[i] end
    fields[#fields + 1] = { text = table.concat(shown, ", "), face = "completion_key" }
  end
  local info = commands.get(name)
  local doc = info and first_sentence(info.doc)
  if doc then fields[#fields + 1] = { text = doc } end
  if #fields == 0 then return nil end
  return fields
end

---------------------------------------------------------------------------
-- Variable notes
---------------------------------------------------------------------------

local SHORT_VALUE_COLS = 24

local function short_value(value)
  local kind = type(value)
  if kind == "string" then
    local inner = string.format("%q", value):sub(2, -2)
    inner = inner:gsub("\\\n", "\\n"):gsub("\n", "\\n")
    if core.text.width(inner) > SHORT_VALUE_COLS then
      local n = core.text.fit(inner, SHORT_VALUE_COLS - 1)
      inner = inner:sub(1, n) .. ELLIPSIS
    end
    return '"' .. inner .. '"'
  elseif kind == "table" then
    if next(value) == nil then return "{}" end
    return "{...}"
  elseif kind == "nil" or kind == "boolean" or kind == "number" then
    return tostring(value)
  end
  return "<" .. kind .. ">"
end

local function variable_annotator(cand, env)
  local info = vars.info(cand.text)
  if not info then return nil end
  local fields = { { text = short_value(vars.get(cand.text, env.buf)) } }
  if type(info.doc) == "string" and info.doc ~= "" then
    fields[#fields + 1] = { text = info.doc }
  end
  return fields
end

---------------------------------------------------------------------------
-- Buffer notes
---------------------------------------------------------------------------

local function home_path(path)
  if not path or path == "" then return nil end
  local home = os.getenv("HOME")
  if home and home ~= "" then
    home = home:gsub("/+$", "")
    if #home > 0 then
      if path == home then return "~" end
      if path:sub(1, #home + 1) == home .. "/" then
        return "~" .. path:sub(#home + 1)
      end
    end
  end
  return path
end

local function buffer_annotator(cand, _)
  local buf = buffer.get(cand.text)
  if not buf then return nil end
  local fields = {}
  local flags = (buf.read_only and "%" or "") .. (buf:is_dirty() and "*" or "")
  if flags ~= "" then fields[#fields + 1] = { text = flags } end
  local size = dired.columns.size({ size = buf:len() }, { options = { size_format = "human" } })
  fields[#fields + 1] = { text = size }
  fields[#fields + 1] = { text = buf.major_mode or "fundamental-mode" }
  local path = home_path(buf.path)
  if path then fields[#fields + 1] = { text = path } end
  return fields
end

---------------------------------------------------------------------------
-- File notes
---------------------------------------------------------------------------

local function file_annotator(_, env)
  local st = core.file.stat(sources.expand(env.full))
  if not st then return nil end
  local fields = {}
  local ctx = { options = {
    size_format = vars.get("dired_size_format"),
    time_format = vars.get("dired_time_format"),
  } }
  if not st.is_dir then
    fields[#fields + 1] = { text = dired.columns.size({ size = st.size }, ctx) }
  end
  fields[#fields + 1] = { text = dired.columns.mtime({ mtime_ns = st.mtime_ns }, ctx) }
  return fields
end

M.register("command", command_annotator)
M.register("variable", variable_annotator)
M.register("buffer", buffer_annotator)
M.register("file", file_annotator)

---------------------------------------------------------------------------
-- Annotation
---------------------------------------------------------------------------

function M.annotate(source, cand, env)
  if not vars.get("completion_annotations") then return nil end
  local category = source.category
  local fn = source.annotate or annotators[category]
  if not fn then return nil end
  local ok, fields = pcall(fn, cand, env)
  if not ok then
    if not reported[category] then
      reported[category] = true
      echo.error("completion annotation " .. tostring(category) .. ": " .. tostring(fields))
    end
    return nil
  end
  if type(fields) ~= "table" or #fields == 0 then return nil end
  local segs = {}
  for i = 1, #fields do
    if i > 1 then segs[#segs + 1] = { text = "  " } end
    segs[#segs + 1] = render_field(fields[i])
  end
  local visible = false
  for i = 1, #segs do
    if segs[i].text:find("%S") then
      visible = true
      break
    end
  end
  if not visible then return nil end
  local cols = env.cols
  if cols <= 0 then return nil end
  if total_width(segs) > cols then
    segs = truncate(segs, cols)
  else
    segs = trim_trailing_blanks(segs)
  end
  if #segs == 0 then return nil end
  return segs
end

return M
