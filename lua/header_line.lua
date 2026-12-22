-- header_line: one fixed line at the top of every window showing a buffer.
--
-- API
--   header_line.set(buf, source, spans?, opts?)
--       source: the text, or fn(buf) -> text, spans? called on every sync of a window
--       showing buf (return the same string and spans table while nothing changes);
--       nil removes the header line. spans: { start, finish, face } byte ranges of the
--       text, drawn over the header_line face. Control characters show as spaces.
--       opts.hscroll: the line scrolls sideways with the window text (column titles);
--       without it the line stays put.
--   header_line.hscroll(buf) -> bool
--   header_line.has(buf) -> bool
--   header_line.line(buf) -> hbuf | nil     the hidden buffer holding the line, made the first
--                                           time a window asks for it
--   header_line.text(buf) -> string | nil   the text shown
--   header_line.refresh(buf)                reads a function source again (window.sync_all)
--   header_line.fill() -> buf               hidden buffer holding one empty line in the
--                                           header_line face; paints the left margin
--
-- window.lua draws the line with views of its own in a row above the window text and
-- learns of a header appearing or going away through the header_line_changed(buf) hook,
-- which runs before the entry's buffer is killed. A killed buffer loses its header line.
local buffer = require "buffer"
local decor = require "decor"
local edit = require "edit"
local faces = require "faces"
local hooks = require "hooks"

local M = {}

local NS = "header_line"
local NAME = " *header*"

faces.define("header_line", { inherit = "mode_line", extend = true },
  "The fixed line at the top of a window.")

local entries = {} -- buf -> { source, raw, spans, text, hscroll, buf? }
local fill = nil

local function new_line_buffer()
  return buffer.new(NAME, { special = true })
end

local function render(e)
  local text = e.text
  edit.replace(e.buf, 0, e.buf:len(), text .. "\n", { undo = false, force = true })
  local all = { { start = 0, finish = #text + 1, face = "header_line", priority = 0 } }
  for _, s in ipairs(e.spans or {}) do
    local finish = math.min(s.finish, #text)
    if s.start < finish then
      all[#all + 1] = { start = s.start, finish = finish, face = s.face, priority = 1 }
    end
  end
  decor.set(e.buf, NS, all)
end

-- Takes raw (and spans) as the line; a no-op while both are what it has.
local function write(e, raw, spans)
  if raw == e.raw and spans == e.spans then return end
  e.raw, e.spans = raw, spans
  e.text = raw:gsub("%c", " ")
  if e.buf then render(e) end
end

function M.refresh(buf)
  local e = entries[buf]
  if not e or type(e.source) ~= "function" then return end
  local ok, text, spans = pcall(e.source, buf)
  if not ok then
    text, spans = "header line error: " .. tostring(text), nil
  end
  write(e, tostring(text or ""), spans)
end

local function remove(buf)
  local e = entries[buf]
  if not e then return end
  entries[buf] = nil
  hooks.run("header_line_changed", buf)
  if e.buf then buffer.kill(e.buf) end
end

function M.set(buf, source, spans, opts)
  if source == nil then return remove(buf) end
  if type(source) ~= "string" and type(source) ~= "function" then
    error("header_line.set: expected a string, a function or nil", 2)
  end
  local e = entries[buf]
  local added = not e
  if added then
    e = {}
    entries[buf] = e
  end
  e.source, e.hscroll = source, opts ~= nil and opts.hscroll == true
  if type(source) == "string" then
    write(e, source, spans)
  else
    M.refresh(buf)
  end
  if added then hooks.run("header_line_changed", buf) end
end

function M.has(buf) return entries[buf] ~= nil end

function M.line(buf)
  local e = entries[buf]
  if not e then return nil end
  if not e.buf then
    e.buf = new_line_buffer()
    render(e)
  end
  return e.buf
end

function M.hscroll(buf)
  local e = entries[buf]
  return e ~= nil and e.hscroll
end

function M.text(buf)
  local e = entries[buf]
  return e and e.text
end

function M.fill()
  if not fill or not fill.alive then
    fill = new_line_buffer()
    edit.replace(fill, 0, 0, "\n", { undo = false, force = true })
    decor.set(fill, NS, { { start = 0, finish = 1, face = "header_line" } })
  end
  return fill
end

hooks.add("buffer_killed", remove)

return M
