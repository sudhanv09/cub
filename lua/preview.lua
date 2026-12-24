-- preview: shows other places in the selected window while a prompt is open.
--
-- API
--   preview.start() -> p         for the selected window; does nothing when the current view is
--                                not a window's (a prompt opened from a prompt)
--   p.show(buf, pos?, spans?)    shows buf with point at pos, in the middle when it would be off
--                                screen or under the candidate list; without pos where the window
--                                last showed buf. spans: decorations { start, finish, face, priority? }
--   p.show_file(path, pos?, spans?, name?) -> bool
--                                shows a file that no buffer visits, loaded into a hidden buffer
--                                pos and spans may be functions(buf) (computed after loading)
--                                that is not in buffer.list(), runs no buffer_opened hooks (so
--                                recent files and saved places are untouched) and is killed on
--                                p.finish() / p.stop(). Files above 2 MB, binary files (a NUL in
--                                the first 8 KB) and unreadable files are not shown. spans may
--                                be a function(buf) to compute them from the loaded buffer.
--   p.reset()                    shows the window's own view again
--   p.finish()                   reset, and remembers where the preview was scrolled to. Has to run
--                                before the prompt closes: pass it as opts.on_done
--   p.settle()                   after the jump: scrolls the window as the preview was
--   p.go(buf, pos)               after finish: goes to pos in buf, leaving the mark at the old point
--
-- The preview is a view of its own that takes the window's place, so point, mark, folds, scroll
-- and the order of the buffers are never touched and need no restoring. It ends for the rest of
-- the prompt when the window layout changes.
local buffer = require "buffer"
local core = require "core"
local completion_list = require "completion_list"
local decor = require "decor"
local fold = require "fold"
local hooks = require "hooks"
local view = require "view"
local window = require "window"

local M = {}

local NS = "preview"
-- Preview highlights must win over document faces (syntax, Org headings, ...); their own
-- relative priorities are kept above this base.
local PREVIEW_PRIORITY = 100
local open -- the preview on screen

local function above_document_spans(spans)
  local out = {}
  for i = 1, #(spans or {}) do
    local src = spans[i]
    local copy = {}
    for k, v in pairs(src) do copy[k] = v end
    copy.priority = PREVIEW_PRIORITY + (src.priority or 0)
    out[i] = copy
  end
  return out
end

local MAX_FILE_BYTES = 2 * 1024 * 1024

hooks.add("windows_will_change", function()
  if open then open.stop() end
end)

-- Text lines of win that the candidate list leaves visible.
local function free_lines(win, v)
  local lines = v:visible_lines()
  local list, rect = completion_list.rect(), win.rect
  if list and rect then
    local covered = rect.y + rect.h - list.y
    if covered > 0 then lines = lines - math.ceil(covered / core.ui.metrics().line_h) end
  end
  return math.max(1, lines)
end

local function open_view(own, buf)
  local v = view.new(buf)
  hooks.run("view_buffer_changed", v, buf, nil)
  if buf == own.buf then
    for _, r in ipairs(fold.ranges(own)) do fold.close(v, r[1], r[2]) end
    v:set_point(own:point())
    v:set_anchor({ line = own.scroll_line, row_byte = own.scroll_row_byte, y_px = own.scroll_y_px })
    v.scroll_x, v.follow = own.scroll_x, own.follow
    return v
  end
  v:set_point(buf.saved_point or 0)
  local kept = own._scroll[buf]
  if kept then
    v:set_anchor({ line = math.min(kept.line, buf:line_count() - 1), row_byte = kept.row_byte, y_px = kept.y_px })
    v.scroll_x, v.follow = kept.x, kept.follow
  end
  return v
end

function M.start()
  local win = window.current()
  local own = win and win.view
  local active = own ~= nil and own == view.current()
  local shown, scrolled
  local file_buf, file_path
  local p = {}

  local function drop_file()
    if not file_buf then return end
    if shown and shown.buf == file_buf then p.reset() end
    local b = file_buf
    file_buf, file_path = nil, nil
    if b.alive then buffer.kill(b) end
  end

  function p.reset()
    if not shown then return end
    open = nil
    win.view = own
    window.select(win)
    shown:destroy()
    shown = nil
    own:invalidate()
  end

  function p.stop()
    active = false
    p.reset()
    drop_file()
  end

  function p.show(buf, pos, spans)
    if not active then return end
    if shown and shown.buf ~= buf then p.reset() end
    if not shown then
      shown = open_view(own, buf)
      open = p
      win.view = shown
      window.select(win)
    end
    if pos then
      shown:set_point(pos)
      local line, lines = buf:byte_to_line(pos), free_lines(win, own)
      if line < shown.scroll_line or line >= shown.scroll_line + lines then
        shown:set_anchor({ line = math.max(0, line - math.floor(lines / 2)) })
      end
    end
    decor.set(shown, NS, above_document_spans(spans), { priority = PREVIEW_PRIORITY })
  end

  function p.show_file(path, pos, spans, name)
    if not active then return false end
    local st = core.file.stat(path)
    if not st or st.is_dir or st.size > MAX_FILE_BYTES then
      drop_file()
      return false
    end
    local hb = file_buf
    if file_path ~= path or not hb or not hb.alive then
      drop_file()
      hb = buffer.new(name or path, { hidden = true, special = true, read_only = true })
      local ok = core.file.load(hb.id, path)
      if not ok then
        buffer.kill(hb)
        return false
      end
      local len = core.buf.len(hb.id)
      local head = len > 0 and core.buf.read(hb.id, 0, math.min(len, 8192)) or ""
      if head:find("\0", 1, true) then
        buffer.kill(hb)
        return false
      end
      hb.gen = (hb.gen or 0) + 1
      hb.binary = false
      hb.path = path
      hb.read_only = true
      file_buf, file_path = hb, path
    end
    if type(pos) == "function" then pos = pos(hb) end
    if type(spans) == "function" then spans = spans(hb) end
    p.show(hb, pos, spans)
    return true
  end

  function p.finish()
    if shown and shown.buf ~= file_buf then
      scrolled = {
        buf = shown.buf, line = shown.scroll_line, row_byte = shown.scroll_row_byte,
        y_px = shown.scroll_y_px, x = shown.scroll_x,
      }
    else
      scrolled = nil
    end
    p.reset()
    drop_file()
  end

  function p.settle()
    local v = view.current()
    if scrolled and scrolled.buf == v.buf then
      v:set_anchor(scrolled)
      v.scroll_x = scrolled.x
    end
  end

  function p.go(buf, pos)
    local v = view.current()
    if v.buf ~= buf then
      v:set_buffer(buf)
      buffer.set_current(buf)
    end
    v:set_mark(v:point())
    v:deactivate_mark()
    v:set_point(pos)
    p.settle()
  end

  return p
end

return M
