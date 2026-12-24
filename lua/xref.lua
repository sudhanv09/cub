-- xref: going to places and back, and picking one from a list with preview.
--
-- A place is { path | buf, pos, finish? } in bytes, or { path | buf, line, character,
-- end_line?, end_character?, encoding? } as language servers give it (lsp/text.lua).
--
-- API
--   xref.push()                 remembers point on the selected window's jump stack
--   xref.back() -> bool         returns to the newest place on it (M-,, before the mark ring)
--   xref.forward() -> bool      after back(): returns to where that left from (C-M-,), until a
--                               new jump
--   xref.jump(place) -> bool    push, then shows the place in the selected window with point
--                               there. Only inside a command (the file may be large)
--   xref.pick(label, places, opts?)
--       a prompt over `places` with the window showing the selected one; Enter jumps.
--       Each place also has text (the row) and note (beside it). Only inside a command.
--       opts.source is the completion source to use, its missing fields filled in (places
--       may then be nil, source.candidates returning them; refresh it as it grows).
--   xref.line(path, line, cache) -> text   a line of an open buffer, else of the file,
--                               read once per `cache` table
--   xref.relative(path, from) -> path as seen from the project of `from`
local buffer = require "buffer"
local commands = require "commands"
local core = require "core"
local edit = require "edit"
local modes = require "modes"
local preview = require "preview"
local prompt = require "prompt"
local project = require "project"
local text = require "lsp.text"
local vars = require "vars"
local view = require "view"
local window = require "window"

local M = {}

local MAX_STACK = 100
-- window -> { { buf, path, mark } }: the places left, and those gone back from.
local stacks = setmetatable({}, { __mode = "k" })
local ahead = setmetatable({}, { __mode = "k" })

local function stack(of)
  of = of or stacks
  local win = window.current()
  local s = of[win]
  if not s then
    s = {}
    of[win] = s
  end
  return s
end

local function show(buf)
  local v = view.current()
  if v.buf ~= buf then
    v:set_buffer(buf)
    buffer.set_current(buf)
  end
  return v
end

local function goto_pos(v, pos)
  v:set_point(pos)
  v:deactivate_mark()
  local line = v.buf:byte_to_line(pos)
  if line < v.scroll_line or line >= v.scroll_line + v:visible_lines() then
    v:set_anchor({ line = math.max(0, line - math.floor(v:visible_lines() / 2)) })
  end
end

local function remember(s)
  local v = view.current()
  s[#s + 1] = { buf = v.buf, path = v.buf.path, mark = edit.marker(v.buf, v:point()) }
  if #s > MAX_STACK then edit.release(table.remove(s, 1).mark) end
end

function M.push()
  remember(stack())
  local s = stack(ahead)
  while s[1] do edit.release(table.remove(s).mark) end
end

-- Goes to the newest place of `from` that still exists, remembering point on `onto`.
local function travel(from, onto)
  while from[1] do
    local at = table.remove(from)
    local pos = at.mark.pos
    edit.release(at.mark)
    if at.buf.alive then
      remember(onto)
      goto_pos(show(at.buf), pos)
      return true
    end
    if at.path and core.file.stat(at.path) then
      remember(onto)
      local buf = require("cmd.files").visit(at.path)
      if buf then
        goto_pos(view.current(), math.min(pos, buf:len()))
        return true
      end
      edit.release(table.remove(onto).mark)
    end
  end
  return false
end

function M.back() return travel(stack(), stack(ahead)) end
function M.forward() return travel(stack(ahead), stack()) end

-- place -> the range [pos, finish) of it in buf.
local function range(place, buf)
  if place.pos then
    local len = buf:len()
    local pos = math.min(place.pos, len)
    return pos, math.min(place.finish or pos, len)
  end
  local pos = text.offset(buf, place.line, place.character, place.encoding)
  local finish = place.end_line and text.offset(buf, place.end_line, place.end_character, place.encoding)
  return pos, math.max(pos, finish or pos)
end

function M.jump(place)
  local buf = place.buf and place.buf.alive and place.buf or buffer.find_by_path(place.path)
  M.push()
  if buf then
    show(buf)
  elseif not require("cmd.files").visit(place.path) then
    edit.release(table.remove(stack()).mark)
    return false
  end
  local v = view.current()
  goto_pos(v, (range(place, v.buf)))
  return true
end

function M.relative(path, from)
  local root = from and project.root(from)
  if root and path:sub(1, #root + 1) == root .. "/" then return path:sub(#root + 2) end
  return path
end

function M.line(path, line, cache)
  local buf = buffer.find_by_path(path)
  if buf then
    if line >= buf:line_count() then return "" end
    return buf:line_text(line)
  end
  local lines = cache[path]
  if not lines then
    lines = {}
    local st = core.file.stat(path)
    local f = st and not st.is_dir and not buffer.large_file(path) and io.open(path, "rb")
    if f then
      for l in f:lines() do lines[#lines + 1] = l end
      f:close()
    end
    cache[path] = lines
  end
  return lines[line + 1] or ""
end

-- A buffer to show a file that is not open, gone when the list closes. It is no visit of
-- the file: language servers are not told, and nothing is recorded about it.
local function temporary(temps, path)
  local buf = temps[path]
  if buf then return buf end
  if buffer.large_file(path) then return nil end
  buf = buffer.new(" " .. (path:match("[^/]*$") or path), { read_only = true })
  vars.set_local(buf, "lsp", false)
  if not buf:load(path) then
    buffer.kill(buf)
    return nil
  end
  modes.auto_mode(buf)
  temps[path] = buf
  return buf
end

function M.pick(label, places, opts)
  local temps = {}
  local items = {}
  for i, place in ipairs(places or {}) do
    place.id = i
    items[i] = place
  end
  local source = opts and opts.source or {}
  for k, v in pairs {
    category = "place",
    sort = "source",
    styles = { "orderless" },
    preselect = "first",
    candidates = function() return items end,
    annotate = function(cand)
      if cand.note and cand.note ~= "" then return { { text = cand.note, face = "completion_annotation" } } end
    end,
  } do
    if source[k] == nil then source[k] = v end
  end

  local p = preview.start()
  local state
  local answer = prompt.read(label, {
    source = source,
    on_select = function(_, st, cand)
      state = st
      -- The temporary buffer of a file may have been found under its path meanwhile.
      local buf = cand and (cand.buf and cand.buf.alive and cand.buf or temps[cand.path]
        or buffer.find_by_path(cand.path) or temporary(temps, cand.path))
      if not buf then
        p.reset()
        return
      end
      local pos, finish = range(cand, buf)
      local spans = {}
      if finish > pos then spans[1] = { start = pos, finish = finish, face = "isearch" } end
      p.show(buf, pos, spans)
    end,
    on_done = function() p.finish() end,
  })
  for _, buf in pairs(temps) do
    buf.path = nil
    buffer.kill(buf)
  end
  local choice = answer and state and state.choice
  if choice then M.jump(choice) end
end

return M
