-- window: the window tree (splits) and the minibuffer row; owns layout and per-frame sync.
--
-- Frozen interface (Phase 2 contract; minibuffer.lua and help-mode depend on it):
--   window.init(v)                     makes view v the single root window (main.lua, after init)
--   window.current() -> win            the selected window (never the minibuffer)
--   window.list() -> win[]             leaf windows in tree order (top-left first)
--   window.select(win)                 selects win: view.set_current(win.view) and
--                                      buffer.set_current(win.view.buf), unless a minibuffer is
--                                      active (then only the selection changes)
--   window.split(dir, win?) -> new     dir = "below" | "right"; the new window shows the same
--                                      buffer at the same point/scroll; selection unchanged
--   window.delete(win?)                error "Attempt to delete minibuffer or sole ordinary window"
--                                      for the last window; selects a neighbour when win was selected
--   window.delete_others(win?)
--   window.next(win?) / window.prev(win?) -> win   cyclic in tree order
--   window.set_buffer(win, buf)        win.view:set_buffer(buf) (+ current buffer when selected)
--   window.display_buffer(buf, opts?) -> win
--       a window already showing buf is reused; otherwise with one window it splits
--       (opts.split = "below" default | "right"), with several it uses the next window after the
--       selected one. opts.select = true selects it. Records win.quit_restore so quit_window
--       can undo it.
--   window.quit_window(win?, opts?)    undoes display_buffer: deletes the window it created, or
--                                      shows its previous buffer again; opts.kill kills the buffer
--   window.balance()                   equal sizes along every split
--   window.scroll_other(lines)         scrolls the next window (C-M-v)
--   window.set_minibuffer(v | nil)     shows view v in the bottom row (echo row) or removes it
--   window.layout()                    recomputes rects from core.ui.metrics() and pushes
--                                      set_rect / set_views (called on split/delete/resize/minibuffer)
--   window.sync_all()                  syncs every visible view (windows + minibuffer); main.lua
--                                      calls it after every event
--   win fields: view, parent (split node or nil), quit_restore
local M = {}

local minibuffer_view = nil

function M.set_minibuffer(v)
  minibuffer_view = v
end

function M.minibuffer_view() return minibuffer_view end

return M
