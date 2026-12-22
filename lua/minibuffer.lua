-- minibuffer: prompts read in a real buffer shown in the bottom row; nestable.
--
-- Frozen interface (Phase 2 contract; prompt.lua delegates here, keyboard_quit and isearch
-- depend on it):
--   minibuffer.read(label, opts?) -> text | nil      only inside a command (yields until done)
--     opts: same as prompt.read in 0.2 (initial, complete, on_change(text, state),
--           keys = { [key] = fn(state) }, history label = label) plus
--           exclusive = true  single-key mode: no text editing, unbound keys ignored
--                             (yes/no, query-replace answers)
--     state: { text (assignable: replaces the input), error (assignable: prompt drawn with
--             the "error" face), label (assignable: display label only; history stays keyed
--             by the read() label), accept(), cancel() }
--     The prompt (label .. ": ", minibuffer_prompt or error face) is pushed again after every
--     on_change call and after every opts.keys handler, even when the text did not change.
--   minibuffer.active() -> session | nil              innermost session
--   minibuffer.depth() -> n
--   minibuffer.abort()                                 cancels the innermost session (C-g)
--
-- Session: { label, buf, view, state }. Each read creates a hidden special buffer
-- " *Minibuf-N*" and a view on it; while the session is open they are view.current() /
-- buffer.current() (window.current() stays the selected window), and the session's view is
-- the window minibuffer. Both are destroyed when the session ends and the previous current
-- view/buffer (and outer session, when nested) come back.
-- Keys (non-exclusive): ordinary commands of the global and mode maps edit the input (motion,
-- deletion, kill/yank, undo, typing). The session overlay binds, as direct functions (no undo
-- step): enter accept, escape / C-g cancel, tab opts.complete(text) -> new text,
-- up / down / M-p / M-n history of the label (max 100, accepted non-empty input, no
-- duplicates), then opts.keys (which may override these; printable keys fire on their TEXT).
-- Exclusive: only escape / C-g (cancel) and opts.keys; anything else is ignored.
-- on_change(text, state) runs after every change of the input (edits and state.text
-- assignments), with state.error reset to false before each call. The echo line is cleared
-- when a session opens and when it ends.
local core = require "core"
local hooks = require "hooks"
local keymap = require "keymap"
local commands = require "commands"
local buffer = require "buffer"
local view = require "view"
local edit = require "edit"
local undo = require "undo"
local echo = require "echo"
local faces = require "faces"
local completion = require "completion"
local completion_list = require "completion_list"

local M = {}

local sessions = {} -- innermost last
local by_buf = {}   -- minibuffer buffer -> session
local history = {}
local HISTORY_MAX = 100

local function draw(s)
  local face = faces.id(s.error and "error" or "minibuffer_prompt")
  core.ui.set_prompt(s.view.id, s.label .. ": ", face)
  s.drawn_error = s.error
end

local function changed(s)
  if s.replacing or s.done then return end
  local text = s.buf:text()
  if text == s.notified then return end
  s.notified = text
  if not s.on_change or s.in_change then return end
  s.in_change = true
  s.error = false
  local ok, err = pcall(s.on_change, text, s.state)
  s.in_change = false
  if not s.done then draw(s) end
  if not ok then error(err, 0) end
end

hooks.add("after_change", function(buf)
  local s = by_buf[buf]
  if s then changed(s) end
end)

-- Replaces the input with `text` (point at the end) as one undo step of its own.
local function set_text(s, text)
  local buf = s.buf
  if text ~= buf:text() then
    local own_step = not commands.running()
    if own_step then undo.boundary(buf) end
    s.replacing = true
    edit.replace(buf, 0, buf:len(), text)
    s.replacing = false
    if own_step then undo.boundary(buf) end
  end
  s.view:set_point(#text)
  changed(s)
end

local function remember(label, text)
  if text == "" then return end
  local h = history[label]
  if not h then
    h = {}
    history[label] = h
  end
  for i = #h, 1, -1 do
    if h[i] == text then table.remove(h, i) end
  end
  h[#h + 1] = text
  if #h > HISTORY_MAX then table.remove(h, 1) end
end

local finish

-- Ends session s (and any session opened inside it), restores what it replaced and hands
-- `value` to its suspended command.
function finish(s, value)
  if s.done then return end
  while sessions[#sessions] ~= s do finish(sessions[#sessions], nil) end
  s.done = true
  if completion_list.owner() == s then completion_list.hide() end
  sessions[#sessions] = nil
  by_buf[s.buf] = nil
  keymap.pop(s.map)
  local outer = sessions[#sessions]
  if outer then keymap.push(outer.map) end
  local window = require("window")
  window.set_minibuffer(outer and outer.view or nil)
  if outer then
    view.set_current(outer.view)
    if outer.buf.alive then buffer.set_current(outer.buf) end
  else
    local prev_win = nil
    if s.prev_view then
      for _, w in ipairs(window.list()) do
        if w.view == s.prev_view then
          prev_win = w
          break
        end
      end
    end
    if prev_win then
      window.select(prev_win)
    else
      local win = window.current()
      local target = win and win.view or s.prev_view
      view.set_current(target)
      if target and target.buf.alive then buffer.set_current(target.buf) end
    end
  end
  s.view:destroy()
  buffer.kill(s.buf)
  echo.clear()
  commands.resume(s.co, value)
end

-- Key name of a typed single printable ASCII character ("space", "S-a", "x"), else nil.
local function key_of_text(text)
  if #text ~= 1 then return nil end
  local b = text:byte()
  if b == 32 then return "space" end
  if b < 33 or b > 126 then return nil end
  if text:match("%u") then return "S-" .. text:lower() end
  return text
end

local function build_map(s, opts)
  local map = keymap.new()
  map.name = "minibuffer"
  map.direct = true
  local function bind(key, fn) keymap.bind(map, key, fn) end
  local state = s.state
  bind("escape", state.cancel)
  bind("C-g", state.cancel)
  if opts.exclusive then
    map.exclusive = true
    map.default = function() end
  else
    bind("enter", state.accept)
    bind("tab", function()
      if opts.source then
        local completed, result = completion.step(opts.source, state.text)
        if completed ~= state.text then
          set_text(s, completed)
        elseif #result.items > 1 then
          completion_list.show(s, result)
        end
        return
      end
      if not opts.complete then return end
      local completed = opts.complete(state.text)
      if type(completed) == "string" then set_text(s, completed) end
    end)
    local hist, hist_i, draft = history[s.history_label] or {}, nil, nil
    local function older()
      if #hist == 0 or hist_i == 1 then return end
      if hist_i == nil then
        draft = state.text
        hist_i = #hist + 1
      end
      hist_i = hist_i - 1
      set_text(s, hist[hist_i])
    end
    local function newer()
      if hist_i == nil then return end
      hist_i = hist_i + 1
      if hist_i > #hist then
        hist_i = nil
        set_text(s, draft)
      else
        set_text(s, hist[hist_i])
      end
    end
    bind("up", older)
    bind("M-p", older)
    bind("down", newer)
    bind("M-n", newer)
  end
  local printable = false
  for key, fn in pairs(opts.keys or {}) do
    bind(key, function()
      fn(state)
      if not s.done then draw(s) end
    end)
    local name = keymap.normalize(key)
    if #name == 1 or name == "space" or name:match("^S%-.$") then
      printable = true
    end
  end
  if printable and not opts.exclusive then
    -- A non-exclusive map sees printable keys only as TEXT: route bound ones to their binding.
    map.text = function(text)
      local key = key_of_text(text)
      local fn = key and map.keys[key]
      if type(fn) == "function" then
        local ok, err = pcall(fn, key)
        if not ok then echo.error(tostring(err)) end
      else
        commands.run("self_insert", text)
      end
    end
  end
  return map
end

function M.read(label, opts)
  opts = opts or {}
  local co = commands.running()
  if not co then error("minibuffer: can only be used inside a command", 2) end
  local depth = #sessions + 1
  local buf = buffer.new(" *Minibuf-" .. depth .. "*", { special = true })
  local s = {
    label = label,
    history_label = label,
    buf = buf,
    view = view.new(buf),
    co = co,
    on_change = opts.on_change,
    error = false,
    prev_view = view.current(),
    prev_buf = buffer.current(),
  }
  local state = {
    accept = function()
      remember(s.history_label, s.buf:text())
      finish(s, s.buf:text())
    end,
    cancel = function() finish(s, nil) end,
  }
  setmetatable(state, {
    __index = function(_, k)
      if k == "text" then return s.buf:text() end
      if k == "error" then return s.error end
      if k == "label" then return s.label end
    end,
    __newindex = function(t, k, v)
      if k == "text" then
        set_text(s, v)
      elseif k == "error" then
        s.error = v and true or false
        if not s.in_change and s.error ~= s.drawn_error then draw(s) end
      elseif k == "label" then
        s.label = v
        if not s.in_change then draw(s) end
      else
        rawset(t, k, v)
      end
    end,
  })
  s.state = state
  local initial = opts.initial or ""
  edit.insert(buf, 0, initial, { undo = false })
  s.view:set_point(#initial)
  s.notified = initial
  s.map = build_map(s, opts)

  local outer = sessions[#sessions]
  if outer then keymap.pop(outer.map) end
  sessions[depth] = s
  by_buf[buf] = s
  keymap.push(s.map)
  view.set_current(s.view)
  buffer.set_current(buf)
  require("window").set_minibuffer(s.view)
  echo.clear()
  draw(s)
  return coroutine.yield()
end

function M.active() return sessions[#sessions] end
function M.depth() return #sessions end

function M.abort()
  local s = sessions[#sessions]
  if s then finish(s, nil) end
end

return M
