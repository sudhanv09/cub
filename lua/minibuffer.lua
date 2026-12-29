-- minibuffer: prompts read in a real buffer shown in the bottom row; nestable.
--
-- Frozen interface (Phase 2 contract; prompt.lua delegates here, keyboard_quit and isearch
-- depend on it):
--   minibuffer.read(label, opts?) -> text | nil      only inside a command (yields until done)
--     opts: same as prompt.read in 0.2 (initial, complete, on_change(text, state),
--           keys = { [key] = fn(state) }, history label = label) plus
--           on_select(text, state)  called once when the prompt opens and afterwards when
--                             what Enter would take changes (typing, Up/Down, paging, Tab,
--                             history, mouse wheel): text is the selected candidate's
--                             completion.full, or the typed text when the typed text is
--                             selected. Runs after the list and selection are up to date;
--                             errors are reported like those of on_change.
--           exclusive = true  single-key mode: no text editing, unbound keys ignored
--                             (yes/no, query-replace answers)
--           source = src      a completion source (lua/completion.lua); replaces `complete`
--           history = name    key of the history (default: the label), for prompts whose
--                             label names what they act on
--     state: { text (assignable: replaces the input), error (assignable: prompt drawn with
--             the "error" face), label (assignable: display label only; history stays keyed
--             by the read() label), accept(), cancel(), older(), newer() }
--     older() and newer() walk the history of the label (Up/Down and M-p/M-n without a
--     source; M-p/M-n always).
--     The prompt (label .. ": ", minibuffer_prompt or error face) is pushed again after every
--     on_change call and after every opts.keys handler, even when the text did not change.
--   minibuffer.active() -> session | nil              innermost session
--   minibuffer.depth() -> n
--   minibuffer.abort()                                 cancels the innermost session (C-g)
--   minibuffer.choose(cand, result)                    accepts a completion candidate as
--                                                      Enter does (a click in the list)
--   minibuffer.refresh(source?)                        recomputes the candidates of the innermost
--                                                      session (when source is given, only when it
--                                                      is its source) keeping the input and the
--                                                      selection index; used when a source grows
--                                                      in the background and by actions (C-.)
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
-- Completion (opts.source; the list is the panel of lua/completion_list.lua):
--   A session with a source computes completion.matches when it opens and after every
--   change of the text, and shows the candidate list without Tab. `rank` maps candidate
--   text to its position in the history of the label (newest highest), built once per
--   session. The selection follows source.preselect (nil: first candidate once the
--   completed field is not empty, else the typed text; "first": always first; "prompt":
--   always the typed text); after an edit it returns to the preselection. The prompt
--   shows selected/count before its label ("3/120 M-x: ", "-/120" for the typed text,
--   "0/0" when nothing matches); the drawn label changes only, not state.label or history.
--   up / down / C-p / C-n   select (wraps; above the first candidate is the typed text)
--   enter             accepts the selected candidate, else the typed text; a directory is
--                     accepted like any other candidate
--   tab               puts the selected (else first) candidate into the input and keeps
--                     the prompt open; does nothing when the text is already that
--   M-enter           accepts the typed text as it is
--   M-v / C-v, PageUp / PageDown   a page of candidates while the list is shown, else
--                     their ordinary commands
--   M-< / M->         first, last candidate
--   M-p / M-n         history
--   M-backspace / C-backspace   category "file" only: delete back to the previous "/"
--   backspace         category "file" only, right after a "/": deletes that directory too
--                     ("~/" goes to the folder above home); elsewhere its ordinary command
-- Streamed sources (source.start, lua/completion.lua): candidates arrive through sink.add
-- while the prompt stays responsive. The list is updated at most once per event; new
-- candidates are appended (selection and rows above do not move). While the source runs
-- the count in the prompt gets "…" ("-/5…"); sink.done(message) clears it and shows message
-- on the prompt line without the error face. A new query cancels the running job (job.cancel)
-- and starts the new one; the old list stays visible until the first new candidates arrive or
-- the search ends. A change only of the field (after source.boundary) re-filters the items
-- already received and keeps the job running. Closing the session cancels the job.
-- Nothing matching shows no list and no message. A session has at most one list, closed
-- when it ends or another opens. Nested prompts: the inner prompt hides the outer list,
-- and closing it brings the outer list back with its selection. Exclusive prompts have no
-- list. Prompts with opts.complete keep their Tab.
local core = require "core"
local hooks = require "hooks"
local keymap = require "keymap"
local commands = require "commands"
local buffer = require "buffer"
local view = require "view"
local edit = require "edit"
local undo = require "undo"
local echo = require "echo"
local timer = require "timer"
local faces = require "faces"
local completion = require "completion"
local orderless = require "orderless"
local completion_list = require "completion_list"
local vars = require "vars"
local state = require "state"

local M = {}

local sessions = {} -- innermost last
local dispatching = false -- inside cub_dispatch (proc/timer callbacks defer to post_event)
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
  local label = s.label
  if s.source then
    local count = s.result and #s.result.items or 0
    local left
    if count == 0 then
      left = "0"
    elseif s.index == 0 then
      left = "-"
    else
      left = tostring(s.index)
    end
    if s.async_mode and s.running then
      label = left .. "/" .. count .. "… " .. label
    else
      label = left .. "/" .. count .. " " .. label
    end
  end
  core.ui.set_prompt(s.view.id, label .. ": ", face)
  s.drawn_error = s.error
end

-- A message over a prompt lasts until the next key, button press or edit of the input.
local function drop_message()
  if sessions[1] and echo.last ~= "" then echo.clear() end
end

hooks.add("pre_event", function(ev)
  dispatching = true
  local kind = ev.kind
  if kind == core.EV.KEY or kind == core.EV.MOUSE_DOWN then drop_message() end
end)

local function preselect(s, result)
  local count = #result.items
  local p = s.source.preselect
  if p == "prompt" then return 0 end
  if p == "first" then return count > 0 and 1 or 0 end
  if result.field ~= "" and count > 0 then return 1 end
  return 0
end

local flush_async, async_changed, notify_select -- forward

local function show_result(s, result)
  s.result = result
  if #result.items > 0 then
    completion_list.show(s, result)
  else
    completion_list.hide()
  end
end

local function refresh_source(s, text)
  if s.source.start then return async_changed(s, text) end
  local result = completion.matches(s.source, text, s.rank)
  s.result = result
  s.index = preselect(s, result)
  show_result(s, result)
end

local function cancel_filter(s)
  local job = s.async_filter
  if not job then return end
  job.canceled = true
  if job.timer then timer.cancel(job.timer); job.timer = nil end
  s.async_filter = nil
end

local function cancel_async(s)
  cancel_filter(s)
  if s.async_sink then
    s.async_sink.canceled = true
    s.async_sink = nil
  end
  local job = s.async_job
  s.async_job = nil
  s.running = false
  s.async_pending = false
  if job and job.cancel then pcall(job.cancel) end
end

local function make_sink(s)
  local sink = { canceled = false }
  function sink.add(items)
    if sink.canceled or s.done or not items then return end
    local raw = s.async_raw
    for i = 1, #items do raw[#raw + 1] = items[i] end
    if #items > 0 then s.async_got_new = true end
    s.async_pending = true
    if not dispatching then flush_async(s) end
  end
  function sink.reset()
    if sink.canceled or s.done then return end
    s.async_raw = {}
    s.async_reset_pending = true
    s.async_pending = true
  end
  function sink.done(message)
    if sink.canceled or s.done then return end
    s.async_done = true
    s.running = false
    if message and message ~= "" then s.async_message = message end
    s.async_pending = true
    -- May run outside an event (a timer starting a missing program): do not wait
    -- for post_event to show the final state and message.
    flush_async(s)
  end
  return sink
end

flush_async = function(s)
  if s.done or not s.async_pending then return end
  s.async_pending = false
  local text = s.buf:text()
  if s.async_filter then
    local job = s.async_filter
    if job.base_is_raw then
      job.total = #job.base
      job.raw_seen = #s.async_raw
    elseif job.raw_seen < #s.async_raw then
      local raw = s.async_raw
      for i = job.raw_seen + 1, #raw do job.base[#job.base + 1] = raw[i] end
      job.raw_seen = #raw
      job.total = #job.base
    end
    s.async_pending = false
    return
  end
  if s.async_stale then
    if not s.async_got_new and not s.async_done then
      draw(s)
      return
    end
    local result = completion.stream_matches(s.source, text, s.async_raw, s.rank)
    s.result = result
    s.index = preselect(s, result)
    s.async_matched = #s.async_raw
    s.async_input = text
    s.async_stale = false
    s.async_reset_pending = false
    s.async_need_preselect = false
    if #result.items > 0 then completion_list.show(s, result) else completion_list.hide() end
  elseif s.async_reset_pending or s.async_input ~= text then
    local result = completion.stream_matches(s.source, text, s.async_raw, s.rank)
    s.async_matched = #s.async_raw
    s.async_input = text
    s.async_reset_pending = false
    s.result = result
    if s.async_need_preselect and (#result.items > 0 or s.async_done) then
      s.index = preselect(s, result)
      s.async_need_preselect = false
    elseif s.index == nil then
      s.index = preselect(s, result)
    elseif s.index > #result.items then
      s.index = #result.items
    end
    if #result.items > 0 then completion_list.show(s, result) else completion_list.hide() end
  else
    local start = s.async_matched + 1
    local n = #s.async_raw
    if n >= start then
      local slice = {}
      for i = start, n do slice[#slice + 1] = s.async_raw[i] end
      local part = completion.stream_matches(s.source, text, slice, s.rank)
      if #part.items > 0 then
        if not s.result or s.result.style == nil or s.result.style ~= part.style then
          local result = completion.stream_matches(s.source, text, s.async_raw, s.rank)
          s.result = result
          if s.async_need_preselect and (#result.items > 0 or s.async_done) then
            s.index = preselect(s, result)
            s.async_need_preselect = false
          elseif s.index == nil then
            s.index = preselect(s, result)
          elseif s.index > #result.items then
            s.index = #result.items
          end
          s.async_matched = n
          if #result.items > 0 then completion_list.show(s, result) else completion_list.hide() end
        else
          local items = s.result.items
          for _, c in ipairs(part.items) do items[#items + 1] = c end
          s.async_matched = n
          completion_list.show(s, s.result)
        end
      else
        s.async_matched = n
      end
    end
  end
  if s.async_message then
    local msg = s.async_message
    s.async_message = nil
    echo.show(msg)
  end
  if not s.done then
    draw(s)
    notify_select(s)
  end
end

local function start_async(s, text)
  cancel_filter(s)
  if s.async_job then cancel_async(s) end
  s.query_key = s.source.query and s.source.query(text) or text
  s.async_raw = {}
  s.async_matched = 0
  s.async_input = text
  s.async_got_new = false
  s.async_done = false
  s.async_reset_pending = false
  s.async_pending = false
  s.async_message = nil
  s.async_started = true
  s.async_need_preselect = true
  s.async_stale = s.result ~= nil and #s.result.items > 0
  s.running = true
  local sink = make_sink(s)
  s.async_sink = sink
  local ok, job = require("quit").call(s.source.start, text, sink)
  if not ok then
    sink.done(tostring(job))
    job = nil
  end
  if s.async_sink == sink and not s.async_done then
    s.async_job = job
    if not job then s.running = false end
  elseif job and job.cancel then
    pcall(job.cancel)
  end
  flush_async(s)
end

-- Filtering a large candidate list is sliced across timer events so typing never
-- waits for it. A new key cancels the running filter; a narrowing key (the new input
-- extends the old one) filters only the previous matches (the old job's base).
local FILTER_MAX_ITEMS = 128
local FILTER_BUDGET_MS = 1.0

local filter_step

local function start_filter(s, text, old_job, narrowing, style_hint)
  local styles = s.source.styles or { "orderless", "partial" }
  local n = s.source.boundary and s.source.boundary(text) or 0
  local field = text:sub(n + 1)
  local base, base_is_raw, raw_seen
  if narrowing then
    if old_job then
      base, base_is_raw = old_job.base, old_job.base_is_raw
      raw_seen = old_job.raw_seen
    elseif s.result and s.result.items then
      base, base_is_raw = s.result.items, false
      raw_seen = #s.async_raw
    else
      base, base_is_raw = s.async_raw, true
      raw_seen = #s.async_raw
    end
  else
    base, base_is_raw = s.async_raw, true
    raw_seen = #s.async_raw
  end
  if not base_is_raw then
    local raw = s.async_raw
    for i = (raw_seen or 0) + 1, #raw do base[#base + 1] = raw[i] end
    raw_seen = #raw
  end
  cancel_filter(s)
  local out = {}
  local result = {
    input = text, prefix = "", field = field, items = out, source = s.source,
  }
  local job = {
    base = base, base_is_raw = base_is_raw, raw_seen = raw_seen,
    total = #base, index = 0, out = out, result = result,
    text = text, field = field, styles = styles, style_index = 1,
    style = nil, matcher = nil, pass_matcher = nil,
    need_preselect = true, timer = nil, canceled = false, done = false,
  }
  if narrowing and style_hint then
    for i = 1, #styles do
      if styles[i] == style_hint then
        job.style_index = i
        job.style = style_hint
        if style_hint == "orderless" then job.matcher = orderless.compile(field) end
        break
      end
    end
  end
  s.async_input = text
  s.async_pending = false
  s.async_reset_pending = false
  s.async_filter = job
  filter_step(s, job)
end

filter_step = function(s, job)
  if job.canceled or s.done or s.async_filter ~= job then return end
  local started = core.sys.now()
  local count = 0
  while not job.done do
    local style_name = job.styles[job.style_index]
    if not style_name then
      job.done = true
      break
    end
    local style = completion.styles[style_name]
    if not style then
      job.style_index = job.style_index + 1
      job.index = 0
      job.pass_matcher = nil
    else
      local base, out = job.base, job.out
      local i, total = job.index, job.total
      local chosen = job.style == style_name
      local matcher
      if style_name == "orderless" then
        if chosen then matcher = job.matcher
        else
          if not job.pass_matcher then job.pass_matcher = orderless.compile(job.field) end
          matcher = job.pass_matcher
        end
      end
      local field = job.field
      local found = false
      if style_name == "orderless" then
        while i < total do
          i = i + 1; count = count + 1
          local c = base[i]
          if matcher:match(c.match_text or c.text) then out[#out + 1] = c; found = true end
          if count >= FILTER_MAX_ITEMS
              or (count % 16 == 0 and core.sys.now() - started >= FILTER_BUDGET_MS) then
            break
          end
        end
      elseif style_name == "basic" then
        local nf = #field
        while i < total do
          i = i + 1; count = count + 1
          local c = base[i]
          local hay = c.match_text or c.text
          if hay:sub(1, nf) == field then out[#out + 1] = c; found = true end
          if count >= FILTER_MAX_ITEMS
              or (count % 16 == 0 and core.sys.now() - started >= FILTER_BUDGET_MS) then
            break
          end
        end
      elseif style_name == "substring" then
        while i < total do
          i = i + 1; count = count + 1
          local c = base[i]
          local hay = c.match_text or c.text
          if hay:find(field, 1, true) ~= nil then out[#out + 1] = c; found = true end
          if count >= FILTER_MAX_ITEMS
              or (count % 16 == 0 and core.sys.now() - started >= FILTER_BUDGET_MS) then
            break
          end
        end
      elseif style_name == "partial" then
        while i < total do
          i = i + 1; count = count + 1
          local c = base[i]
          if completion.styles.partial(field, c.match_text or c.text) then
            out[#out + 1] = c; found = true
          end
          if count >= FILTER_MAX_ITEMS
              or (count % 16 == 0 and core.sys.now() - started >= FILTER_BUDGET_MS) then
            break
          end
        end
      else
        i = total
      end
      job.index = i
      if found and not job.style then
        job.style = style_name
        job.matcher = style_name == "orderless" and matcher or nil
      end
      if job.index >= job.total then
        if #out == 0 and job.style == nil and job.style_index < #job.styles then
          job.style_index = job.style_index + 1
          job.index = 0
          job.pass_matcher = nil
          job.out = {}
          out = job.out
          job.result.items = out
          if count >= FILTER_MAX_ITEMS
              or core.sys.now() - started >= FILTER_BUDGET_MS then
            break
          end
        else
          job.done = true
          break
        end
      else
        break
      end
    end
  end

  local result = job.result
  result.items = job.out
  result.style = job.style
  result.matcher = job.matcher
  local shown = false
  if #job.out > 0 then
    s.result = result
    if job.need_preselect then
      s.index = preselect(s, result)
      job.need_preselect = false
      if s.index > #job.out then s.index = #job.out end
    elseif s.index == nil then
      s.index = preselect(s, result)
    elseif s.index > #job.out then
      s.index = #job.out
    end
    completion_list.show(s, result)
    shown = true
  elseif job.done then
    s.result = result
    s.index = preselect(s, result)
    job.need_preselect = false
    completion_list.hide()
    shown = true
  end
  if shown and not s.done then
    draw(s)
    notify_select(s)
  end
  if job.done then
    if job.timer then timer.cancel(job.timer); job.timer = nil end
    if s.async_filter == job then s.async_filter = nil end
    s.async_matched = job.base_is_raw and #s.async_raw or job.raw_seen
    s.async_input = job.text
    s.async_need_preselect = #job.out == 0 and not s.async_done
    if s.async_matched < #s.async_raw then
      s.async_pending = true
      flush_async(s)
    else
      s.async_pending = false
    end
  elseif not job.timer then
    job.timer = timer.after(0, function()
      job.timer = nil
      if job.canceled or s.done or s.async_filter ~= job then return end
      filter_step(s, job)
    end)
  end
end

async_changed = function(s, text)
  local qkey = s.source.query and s.source.query(text) or text
  if s.async_started and qkey == s.query_key then
    local prev_text = s.async_input
    s.async_input = text
    if s.async_stale then
      if s.async_got_new then
        s.async_pending = true
        flush_async(s)
      else
        draw(s)
      end
      return
    end
    local old_job = s.async_filter
    local narrowing = prev_text ~= nil and #text > #prev_text
      and text:sub(1, #prev_text) == prev_text
    local style_hint
    if narrowing then
      style_hint = old_job and old_job.style or (s.result and s.result.style)
    end
    start_filter(s, text, old_job, narrowing, style_hint)
    return
  end
  start_async(s, text)
end

local function selected(s)
  return s.source and s.result and s.index > 0 and s.result.items[s.index] or nil
end

-- What Enter would take now: the selected candidate completed, or the typed text.
local function answer_of(s)
  local cand = selected(s)
  return cand and completion.full(s.result, cand) or s.buf:text()
end

notify_select = function(s)
  if not s.on_select or s.done or s.in_select then return end
  local text = answer_of(s)
  local cand = selected(s)
  local id = cand and cand.id
  if s.has_selected and s.selected_text == text and s.selected_id == id then return end
  s.has_selected, s.selected_text, s.selected_id = true, text, id
  s.in_select = true
  local ok, err = require("quit").call(s.on_select, text, s.state, cand)
  s.in_select = false
  if not ok then error(err, 0) end
end

local function changed(s)
  if s.replacing or s.done then return end
  local text = s.buf:text()
  if text == s.notified then return end
  s.notified = text
  drop_message()
  if s.source then refresh_source(s, text) end
  if not s.on_change or s.in_change then
    if not s.in_change then
      draw(s)
      notify_select(s)
    end
    return
  end
  s.in_change = true
  s.error = false
  local ok, err = require("quit").call(s.on_change, text, s.state)
  s.in_change = false
  if not s.done then draw(s) end
  if ok and not s.done then notify_select(s) end
  if not ok then error(err, 0) end
end

hooks.add("after_change", function(buf)
  local s = by_buf[buf]
  if s then changed(s) end
end)

-- Streamed sources update their list at most once per event.
hooks.add("post_event", function()
  for i = 1, #sessions do
    local s = sessions[i]
    if s.async_mode and s.async_pending and not s.done then flush_async(s) end
  end
end)

hooks.add("post_event", function()
  dispatching = false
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

local function teardown(s)
  s.done = true
  cancel_async(s)
  local ok, err = true, nil
  if s.on_done then ok, err = pcall(s.on_done, s.state) end
  completion_list.hide()
  if sessions[#sessions] == s then sessions[#sessions] = nil end
  by_buf[s.buf] = nil
  keymap.pop(s.map)
  local outer = sessions[#sessions]
  if outer then keymap.push(outer.map) end
  local window = require("window")
  window.set_minibuffer(outer and outer.view or nil)
  if outer then
    view.set_current(outer.view)
    if outer.buf.alive then buffer.set_current(outer.buf) end
    if outer.source and outer.result and #outer.result.items > 0 then
      completion_list.show(outer, outer.result)
    end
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
  return ok, err
end

-- Ends session s (and any session opened inside it), restores what it replaced and hands
-- `value` to its suspended command.
function finish(s, value)
  if s.done then return end
  while sessions[#sessions] ~= s do finish(sessions[#sessions], nil) end
  local ok, err = teardown(s)
  commands.resume(s.co, value)
  if not ok then error(err, 0) end
end

-- Accepts value as Enter does: remembers it in the history and ends the session.
-- cand: the candidate it comes from, nil for the typed text.
local function accept_value(s, value, cand)
  remember(s.history_label, s.remember_input and s.buf:text() or value, s.persist_history)
  s.state.choice = cand
  finish(s, value)
end

-- The keys of a session with a completion source.
local function bind_completion(s, bind)
  local source, state = s.source, s.state

  local function listed() return completion_list.owner() == s end

  local function move(delta)
    if listed() then completion_list.move(delta) end
  end
  bind("up", function() move(-1) end)
  bind("down", function() move(1) end)
  bind("C-p", function() move(-1) end)
  bind("C-n", function() move(1) end)

  bind("enter", function()
    accept_value(s, answer_of(s), selected(s))
  end)

  bind("M-enter", function()
    accept_value(s, state.text)
  end)

  bind("tab", function()
    if not listed() or #s.result.items == 0 then return end
    local cand = (s.index > 0 and s.result.items[s.index]) or s.result.items[1]
    local value = completion.full(s.result, cand)
    if value ~= state.text then set_text(s, value) end
  end)

  -- The command the key has below this map.
  local function ordinary(key)
    keymap.pop(s.map)
    local cmd = keymap.lookup(key)
    keymap.push(s.map)
    if cmd and type(cmd) ~= "table" then commands.run(cmd) end
  end

  local function page(dir)
    return function(key)
      if listed() then return completion_list.page(dir) end
      ordinary(key)
    end
  end
  bind("M-v", page(-1))
  bind("C-v", page(1))
  bind("pageup", page(-1))
  bind("pagedown", page(1))

  bind("M-<", function()
    if listed() then completion_list.first() end
  end)
  bind("M->", function()
    if listed() then completion_list.last() end
  end)

  bind("C-.", function()
    require("actions").prompt_actions(s)
  end)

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
    bind("backspace", function(key)
      local head = s.buf:text():sub(1, s.view:point())
      if head:sub(-1) ~= "/" or s.view.mark_active or commands.prefix_arg ~= nil then
        return ordinary(key)
      end
      local home = head == "~/" and os.getenv("HOME")
      if not home then return delete_component() end
      local parent = home:match("^(.*/)[^/]+/?$") or "/"
      undo.boundary(s.buf)
      edit.replace(s.buf, 0, #head, parent)
      s.view:set_point(#parent)
      undo.boundary(s.buf)
    end)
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
    bind("up", state.older)
    bind("M-p", state.older)
    bind("down", state.newer)
    bind("M-n", state.newer)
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
  local outer = sessions[#sessions]
  local prev_buf = buffer.current()
  local s = {
    label = label,
    history_label = opts.history or label,
    buf = buf,
    view = view.new(buf),
    co = co,
    source = not opts.exclusive and opts.source or nil,
    on_change = opts.on_change,
    on_select = opts.on_select,
    on_done = opts.on_done,
    remember_input = opts.remember_input,
    error = false,
    prev_view = view.current(),
    prev_buf = prev_buf,
    origin_buf = outer and outer.origin_buf or prev_buf,
    persist_history = opts.keep_history ~= false and not opts.exclusive,
    async_mode = (not opts.exclusive and opts.source and opts.source.start) and true or false,
    async_raw = {},
    async_filter = nil,
    async_matched = 0,
    async_pending = false,
  }
  local hist = opts.exclusive and {} or history_for(s.history_label, s.persist_history)
  local hist_i, draft
  local function older()
    if #hist == 0 or hist_i == 1 then return end
    if hist_i == nil then
      draft = s.buf:text()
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
  local state = {
    accept = function()
      remember(s.history_label, s.buf:text(), s.persist_history)
      finish(s, s.buf:text())
    end,
    cancel = function() finish(s, nil) end,
    older = older,
    newer = newer,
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
  if s.source then
    s.rank = {}
    for i = 1, #hist do s.rank[hist[i]] = i end
  end
  s.map = build_map(s, opts)
  s.on_selection = function(index)
    s.index = index
    if not s.done then
      draw(s)
      notify_select(s)
    end
  end

  if outer then keymap.pop(outer.map) end
  sessions[depth] = s
  by_buf[buf] = s
  keymap.push(s.map)
  view.set_current(s.view)
  buffer.set_current(buf)
  require("window").set_minibuffer(s.view)
  echo.clear()
  local ok, err = pcall(function()
    if s.source then refresh_source(s, initial) end
    draw(s)
    notify_select(s)
  end)
  if not ok then
    teardown(s)
    error(err, 0)
  end
  return coroutine.yield()
end

 function M.choose(cand, result)
   local s = sessions[#sessions]
   if not s then return end
   accept_value(s, completion.full(result, cand), cand)
 end

 function M.refresh(source)
   local s = sessions[#sessions]
   if not s or s.done or not s.source then return end
   if source ~= nil and s.source ~= source then return end
   local index = s.index
   local result = completion.matches(s.source, s.buf:text(), s.rank)
   s.result = result
   if index > 0 then
     s.index = math.max(0, math.min(index, #result.items))
   else
     s.index = 0
   end
   if #result.items > 0 then
     completion_list.show(s, result)
   else
     completion_list.hide()
   end
   draw(s)
   notify_select(s)
 end

function M.active() return sessions[#sessions] end
function M.depth() return #sessions end

function M.abort()
  local s = sessions[#sessions]
  if s then finish(s, nil) end
end

return M
