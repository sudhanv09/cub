-- lsp.text: buffer positions as LSP sees them, and the record of edits a language
-- server needs.
--
-- A position is a 0-based line and character. Characters are UTF-16 units (2 above
-- U+FFFF, 1 per byte of malformed UTF-8), or UTF-8 bytes when `encoding` is "utf-8".
-- Lines end at "\n"; in a file of mixed endings "\r\n" is one terminator.
--
-- A lone "\r" is a line end to servers (ruff, the LSP spec) but not to cub, so a
-- buffer that has one gets no server edits, diagnostics or navigation: their places
-- would be computed against another line layout.
--
--   text.position(buf, pos, encoding?) -> line, character
--       of the byte position, clamped to the text; inside a character: its start
--   text.offset(buf, line, character, encoding?) -> pos
--       past the end of the line: the line end; past the last line: the end of the
--       text; inside a character (between surrogates): its start
--   text.lone_cr(buf) -> bool              whether the buffer text has a lone "\r"
--   text.lone_cr_text(s) -> bool           the same for a string
--   text.lone_cr_file(path) -> bool        the same for a file on disk
--   text.watch(buf, encoding?) -> w        records the buffer's edits, from the C side
--       w:take()   the content changes since the last call (or since watch), in order,
--                  as { range = { start = { line, character }, ["end"] = ... }, text },
--                  each with positions as they were just before it; or nil when only
--                  the full text is right: too many or too large edits (1024, 1 MiB),
--                  the text was loaded anew, an edit split a character (malformed
--                  UTF-8) or a "\r\n", or the buffer was killed. Recording goes on.
--       w:close()  ends it; killing the buffer does too
local core = require "core"
local json = require "json"
local cbuf = core.buf

local M = {}

function M.position(buf, pos, encoding)
  return cbuf.position(buf.id, pos, encoding == "utf-8")
end

function M.offset(buf, line, character, encoding)
  return cbuf.offset(buf.id, line, character, encoding == "utf-8")
end

local lone = setmetatable({}, { __mode = "k" })

function M.lone_cr_text(s)
  return s:find("\r[^\n]") ~= nil or s:sub(-1) == "\r"
end

function M.lone_cr(buf)
  local c = lone[buf]
  if c and c.gen == buf.gen then return c.yes end
  local yes = buf:find("\r", 0) ~= nil and M.lone_cr_text(buf:text()) or false
  lone[buf] = { gen = buf.gen, yes = yes }
  return yes
end

function M.lone_cr_file(path)
  local f = io.open(path, "rb")
  if not f then return false end
  local prev, yes = nil, false
  while not yes do
    local chunk = f:read(65536)
    if not chunk then break end
    if (prev == "\r" and chunk:byte(1) ~= 10) or chunk:find("\r[^\n]") then
      yes = true
      break
    end
    prev = chunk:sub(-1)
  end
  if not yes and prev == "\r" then yes = true end
  f:close()
  return yes
end

local Watch = {}
Watch.__index = Watch

function Watch:take()
  assert(self.id, "lsp.text: watch is closed")
  if not self.buf.alive then return nil end
  local changes = cbuf.watch_take(self.buf.id, self.id)
  return changes and json.array(changes)
end

function Watch:close()
  if self.id and self.buf.alive then cbuf.watch_free(self.buf.id, self.id) end
  self.id = nil
end

function M.watch(buf, encoding)
  return setmetatable({ buf = buf, id = cbuf.watch_new(buf.id, encoding == "utf-8") }, Watch)
end

return M
