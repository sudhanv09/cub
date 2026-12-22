-- minibuffer: prompts read in a real buffer shown in the bottom row; nestable.
--
-- Frozen interface (Phase 2 contract; prompt.lua delegates here, keyboard_quit and isearch
-- depend on it):
--   minibuffer.read(label, opts?) -> text | nil      only inside a command (yields until done)
--     opts: same as prompt.read in 0.2 (initial, complete, on_change(text, state),
--           keys = { [key] = fn(state) }, history label = label) plus
--           exclusive = true  single-key mode: no text editing, unbound keys ignored
--                             (yes/no, query-replace answers)
--           source = src      a completion source (lua/completion.lua); replaces `complete`
--     state: { text (assignable: replaces the input), error (assignable: prompt drawn with
--             the "error" face), label (assignable: display label only; history stays keyed
--             by the read() label), accept(), cancel() }
--     The prompt (label .. ": ", minibuffer_prompt or error face) is pushed again after every
--     on_change call and after every opts.keys handler, even when the text did not change.
--   minibuffer.active() -> session | nil              innermost session
--   minibuffer.depth() -> n
--   minibuffer.abort()                                 cancels the innermost session (C-g)
--   minibuffer.choose(cand, result)                    inserts a completion candidate as
--                                                      M-enter does (a click in the list)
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
-- Histories are kept in memory per label and persisted in the "history" state table
-- (lua/state.lua) when state is enabled; minibuffer_history turns that off. Exclusive
-- prompts and labels whose content should not be kept ("Eval", dynamic query-replace
-- prompts) are never written to disk.
-- Exclusive: only escape / C-g (cancel) and opts.keys; anything else is ignored.
-- on_change(text, state) runs after every change of the input (edits and state.text
-- assignments), with state.error reset to false before each call. The echo line is cleared
-- when a session opens and when it ends. A message echoed during a session shows after the
-- input and is cleared by the next key, button press or edit of the input.
--
-- Completion (opts.source; the list is *Completions*, lua/completion_list.lua):
--   tab             completion.step; when that changes nothing: lists the candidates, or
--                   moves to the next one when they are listed
--   M-down          lists the candidates, or moves to the next one and inserts it
--   M-up / S-tab    the same, backwards
--   M-enter         inserts the highlighted (else first) candidate and accepts; a directory
--                   (ending in "/") keeps the prompt open
--   M-v / C-v       page the list while it is shown, else their ordinary commands
--   space / ?       `words` sources only: completion.word_step / show or hide the list
--   M-backspace / C-backspace   category "file" only: delete back to the previous "/"
-- A shown list follows every edit of the input (hidden when nothing matches) except the
-- moves through it. A session has at most one list, closed when it ends or another opens.
-- "[No match]" and "[Sole completion]" are echoed.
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
local vars = require "vars"
local state = require "state"

local M = {}

local sessions = {} -- innermost last
local by_buf = {}   -- minibuffer buffer -> session
local history = {}
local history_linked = {} -- label -> true when history[label] is the state table's array
local HISTORY_MAX = 100

vars.define("minibuffer_history", {
  default = true,
  type = "boolean",
  doc = "Keep minibuffer prompt histories per label between sessions.",
})

local NON_PERSISTENT_LABELS = { Eval = true }

local function persistable_label(label)
  if not vars.get("minibuffer_history") then return false end
  if NON_PERSISTENT_LABELS[label] then return false end
  if label:match("^Query replace .+ with$") or label:match("^Query replacing ") then
    return false
  end
  return true
end

local function merge_history(local_t, disk_t)
  local labels = {}
  for label in pairs(local_t) do labels[label] = true end
  for label in pairs(disk_t) do labels[label] = true end
  for label in pairs(labels) do
    local l = type(local_t[label]) == "table" and local_t[label] or nil
    local d = type(disk_t[label]) == "table" and disk_t[label] or nil
    local out, seen = {}, {}
    local function append(v)
      if type(v) == "string" and not seen[v] then
        seen[v] = true
        out[#out + 1] = v
      end
    end
    if d then for i = 1, #d do append(d[i]) end end
    if l then for i = 1, #l do append(l[i]) end end
    while #out > HISTORY_MAX do table.remove(out, 1) end
    if l then
      for k in pairs(l) do l[k] = nil end
      for i = 1, #out do l[i] = out[i] end
      local_t[label] = l
    else
      local_t[label] = out
    end
  end
  return local_t
end

state.set_merge("history", merge_history)

-- The history array for label; linked to state when persistent is allowed and state is on.
local function history_for(label, persist)
  local h = history[label]
  if h then return h end
  if persist and state.is_enabled() and persistable_label(label) then
    local data = state.get("history")
    local stored = data[label]
    if type(stored) == "table" then
      h = {}
      local seen = {}
      for i = 1, #stored do
        local v = stored[i]
        if type(v) == "string" and not seen[v] then
          seen[v] = true
          h[#h + 1] = v
        end
      end
      while #h > HISTORY_MAX do table.remove(h, 1) end
      data[label] = h
    else
      h = {}
      data[label] = h
    end
    history_linked[label] = true
  else
    h = {}
  end
  history[label] = h
  return h
end

local function draw(s)
  local face = faces.id(s.error and "error" or "minibuffer_prompt")
  core.ui.set_prompt(s.view.id, s.label .. ": ", face)
  s.drawn_error = s.error
end

-- A message over a prompt lasts until the next key, button press or edit of the input.
local function drop_message()
  if sessions[1] and echo.last ~= "" then echo.clear() end
end

hooks.add("pre_event", function(ev)
  local kind = ev.kind
  if kind == core.EV.KEY or kind == core.EV.MOUSE_DOWN then drop_message() end
end)

local function show_list(s, result)
  s.result, s.navigated = result, nil
  completion_list.show(s, result)
end

local function changed(s)
  if s.replacing or s.done then return end
  local text = s.buf:text()
  if text == s.notified then return end
  s.notified = text
  drop_message()
  -- A move through the list sets `navigated` to the text it inserts: the list stays.
  if text ~= s.navigated then
    s.navigated = nil
    if completion_list.owner() == s then
      local result = completion.matches(s.source, text)
      if #result.items == 0 then completion_list.hide() else show_list(s, result) end
    end
  end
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

local function remember(label, text, persist)
  if text == "" then return end
  local h = history_for(label, persist)
  for i = #h, 1, -1 do
    if h[i] == text then table.remove(h, i) end
  end
  h[#h + 1] = text
  if #h > HISTORY_MAX then table.remove(h, 1) end
  if history_linked[label] then state.touch("history") end
end

local finish

-- Ends session s (and any session opened inside it), restores what it replaced and hands
-- `value` to its suspended command.
function finish(s, value)
  if s.done then return end
  while sessions[#sessions] ~= s do finish(sessions[#sessions], nil) end
  s.done = true
  completion_list.hide()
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

-- Puts the candidate into the input and accepts; a directory keeps the prompt open.
local function insert_candidate(s, result, cand)
  local text = completion.full(result, cand)
  completion_list.hide()
  set_text(s, text)
  if text:sub(-1) ~= "/" then s.state.accept() end
end

-- The keys of a session with a completion source.
local function bind_completion(s, bind)
  local source, state = s.source, s.state

  local function listed() return completion_list.owner() == s end

  local function list_matches()
    local result = completion.matches(source, state.text)
    if #result.items == 0 then echo.show("[No match]") else show_list(s, result) end
  end

  local function move(delta)
    if not listed() then return list_matches() end
    local text = completion.full(s.result, completion_list.move(delta))
    s.navigated = text
    set_text(s, text)
  end

  -- A step left the input alone: says why, or lists the choices. True when already listed.
  local function stuck(result)
    if #result.items == 0 then
      echo.show("[No match]")
    elseif #result.items == 1 then
      echo.show("[Sole completion]")
    elseif listed() then
      return true
    else
      show_list(s, result)
    end
  end

  bind("tab", function()
    local text = state.text
    if listed() and text == s.navigated then return move(1) end
    local completed, result = completion.step(source, text)
    if completed ~= text then
      if #result.items == 1 then completion_list.hide() end
      set_text(s, completed)
    elseif stuck(result) then
      move(1)
    end
  end)

  local function previous() move(-1) end
  bind("M-down", function() move(1) end)
  bind("M-up", previous)
  bind("S-tab", previous)

  bind("M-enter", function()
    local result = listed() and s.result or completion.matches(source, state.text)
    local cand = completion_list.current() or result.items[1]
    if cand then insert_candidate(s, result, cand) end
  end)

  local function page(dir)
    return function(key)
      if listed() then return completion_list.page(dir) end
      -- Otherwise the key keeps the command it has below this map.
      keymap.pop(s.map)
      local cmd = keymap.lookup(key)
      keymap.push(s.map)
      if cmd and type(cmd) ~= "table" then commands.run(cmd) end
    end
  end
  bind("M-v", page(-1))
  bind("C-v", page(1))

  if source.words then
    bind("space", function()
      local text = state.text
      local completed, result = completion.word_step(source, text)
      if completed ~= text then set_text(s, completed) else stuck(result) end
    end)
    bind("?", function()
      if listed() then completion_list.hide() else list_matches() end
    end)
  end

  if source.category == "file" then
    local function delete_component()
      local buf, point = s.buf, s.view:point()
      local head = buf:text():sub(1, point)
      if head:sub(-1) == "/" then head = head:sub(1, -2) end
      local start = (head:match("^.*/()") or 1) - 1
      if start == point then return end
      undo.boundary(buf)
      edit.delete(buf, start, point)
      undo.boundary(buf)
    end
    bind("M-backspace", delete_component)
    bind("C-backspace", delete_component)
  end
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
      if not opts.complete then return end
      local completed = opts.complete(state.text)
      if type(completed) == "string" then set_text(s, completed) end
    end)
    local hist, hist_i, draft = history_for(s.history_label, s.persist_history), nil, nil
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
    if s.source then bind_completion(s, bind) end
  end
  for key, fn in pairs(opts.keys or {}) do
    bind(key, function()
      fn(state)
      if not s.done then draw(s) end
    end)
  end
  return map
end

function M.read(label, opts)
  opts = opts or {}
  local co = commands.running()
  if not co then error("minibuffer: can only be used inside a command", 2) end
  completion_list.hide() -- an outer session's list closes under a nested one
  local depth = #sessions + 1
  local buf = buffer.new(" *Minibuf-" .. depth .. "*", { special = true })
  local s = {
    label = label,
    history_label = label,
    buf = buf,
    view = view.new(buf),
    co = co,
    source = opts.source,
    on_change = opts.on_change,
    error = false,
    prev_view = view.current(),
    prev_buf = buffer.current(),
    persist_history = opts.keep_history ~= false and not opts.exclusive,
  }
  local state = {
    accept = function()
      remember(s.history_label, s.buf:text(), s.persist_history)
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

function M.choose(cand, result)
  local s = sessions[#sessions]
  if s then insert_candidate(s, result, cand) end
end

function M.active() return sessions[#sessions] end
function M.depth() return #sessions end

function M.abort()
  local s = sessions[#sessions]
  if s then finish(s, nil) end
end

return M
