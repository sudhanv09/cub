-- cmd.macro: keyboard macros.
--
-- While a definition is open, the pre_event hook copies every KEY and TEXT event of real
-- input. Replay sends the copies through cub_dispatch, so prompts, isearch and completion
-- work inside a macro. It runs after the event that asked for it (keymap.defer), outside any
-- command, and pumps no platform events, so timers cannot fire inside it.
--
-- Commands
--   start_kbd_macro            C-x (   starts a definition; C-u N sets the counter to N
--   end_kbd_macro              C-x )   ends it, without the keys that ran the command;
--                                      C-u N runs it N-1 more times (0: until an error)
--   call_last_kbd_macro        C-x e   C-u N repeats it, C-u 0 until an error; after C-x e,
--                                      "e" runs it again
--   start_macro_or_insert_counter  F3  starts a definition; while defining or replaying,
--                                      inserts the counter and adds the prefix (default 1)
--   end_or_call_macro          F4      ends the definition, else calls the last macro
--   name_last_kbd_macro        C-x C-k n  makes the last macro a command
--   apply_macro_to_region_lines C-x C-k r runs it once on each line that starts in the region,
--                                      point at the start of the line
--
-- A replay stops all its repetitions at the first error, failing search, undefined key,
-- motion or deletion that cannot move past the buffer's edge, or C-g; prompts it opened are
-- cancelled. Until an error also stops after a repetition that changes nothing, and after
-- kbd_macro_max_repeat repetitions (C-g cannot reach a running replay). A definition is
-- cancelled by C-g or an error. Running the macro while defining it is an error. Each
-- repetition is one undo step per buffer.
--
-- API (cub.macro)
--   macro.start()            starts a definition with the next key; false when one is open or a
--                            macro runs
--   macro.stop() -> events   ends it, without the keys of the running command; nil when there is
--                            none or it is empty. The last macro is left as it was
--   macro.play(events, opts) runs them after the running command:
--     opts.count             repetitions (default 1)
--     opts.before(i)         called before repetition i, as part of its undo step: puts point
--                            where it runs; false ends the replay
--     opts.done(ok)          called once at the end; ok is false when it failed or was cancelled
--   macro.last() -> events   the last macro defined with F3 or C-x (, or nil
--   macro.recording(), macro.running() -> bool
local core = require "core"
local buffer = require "buffer"
local commands = require "commands"
local echo = require "echo"
local edit = require "edit"
local hooks = require "hooks"
local keymap = require "keymap"
local minibuffer = require "minibuffer"
local modes = require "modes"
local prompt = require "prompt"
local undo = require "undo"
local vars = require "vars"
local view = require "view"
local window = require "window"
local timer = require "timer"
local basic = require "cmd.basic"
local proc = require "proc"

local M = {
  SLICE_MS = 10,
  SLICE_REPS = 256,
}

local ffi = core.ffi
local EV = core.EV
local EVENT_SIZE = ffi.sizeof("CubEvent")

vars.define("kbd_macro_max_repeat", {
  default = 100000,
  type = { integer = { min = 1 } },
  doc = "Most repetitions of a keyboard macro run \"until an error\" (C-u 0).",
})

local recording = nil   -- events of the definition in progress
local seq_start = 0     -- events recorded before the key sequence being typed
local cmd_start = 0     -- events recorded before the command being typed (M-x included)
local last = nil        -- events of the last macro
local counter = 0
local replaying = 0     -- depth of nested replays
local active = {}       -- events -> true while they are being replayed
local aborted = false   -- a replay failed; stops the replays around it
local marks = nil       -- buf -> undo mark, while an outermost repetition runs
local running_job = nil -- active sliced outermost macro job (interruptible by C-g)
local queued_events = {} -- user input held while running_job is paused between slices
local in_region_step = false

function M.recording() return recording ~= nil end

function M.running()
  return running_job ~= nil or replaying > 0
end

local function drain_queue()
  if #queued_events == 0 then return end
  local pending = queued_events
  queued_events = {}
  for i = 1, #pending do
    cub_dispatch(pending[i])
  end
end

local function cancel_running_job()
  local j = running_job
  if not j then return false end
  running_job = nil
  queued_events = {}
  if j.timer_h then timer.cancel(j.timer_h) end
  -- A job left during a proc.run is dropped in the middle of a repetition.
  for buf, mark in pairs(marks or {}) do
    if buf.alive then undo.amalgamate(buf, mark) end
  end
  marks, in_region_step, active = nil, false, {}
  if j.origin then edit.release(j.origin) end
  if j.limit then edit.release(j.limit) end
  if j.upcoming then edit.release(j.upcoming) end
  while minibuffer.depth() > j.depth do minibuffer.abort() end
  keymap.clear_prefix()
  commands.clear_prefix_arg()
  aborted = false
  if j.finished then j.finished(false) end
  return true
end

-- Called by cub_dispatch before routing: while a sliced macro job is active,
-- only C-g (cancels & drops held input), CLOSE (cancels & lets quit ask),
-- RESIZE, FOCUS, TIMER and PROC go through. All other input (keys, text, mouse,
-- scroll, drop) is held in order and replayed when the macro finishes.
function M.intercept(ev)
  if not running_job or replaying > 0 then return false end
  local kind = ev.kind
  if kind == EV.TIMER or kind == EV.PROC or kind == EV.RESIZE or kind == EV.FOCUS then
    return false
  end
  if kind == EV.CLOSE then
    cancel_running_job()
    return false
  end
  if kind == EV.KEY and keymap.key_of(ev) == "C-g" then
    cancel_running_job()
    return false
  end
  local copy = ffi.new("CubEvent")
  ffi.copy(copy, ev, EVENT_SIZE)
  queued_events[#queued_events + 1] = copy
  return true
end

local watching = false  -- the event being dispatched is recorded
local quit_key = false  -- ... and is C-g
local skip_twin = false -- the next event may be the twin of a key that is not in the macro
local twin_due = false

---------------------------------------------------------------------------
-- Recording
---------------------------------------------------------------------------

local function set_recording(events)
  recording = events
  modes.update_mode_line()
end

hooks.add("pre_event", function(ev)
  if not recording or replaying > 0 then return end
  local kind = ev.kind
  if kind ~= EV.KEY and kind ~= EV.TEXT then return end
  if not keymap.pending() and commands.prefix_arg == nil then
    seq_start = #recording
    if not commands.busy() then cmd_start = #recording end
  end
  local copy = ffi.new("CubEvent")
  ffi.copy(copy, ev, EVENT_SIZE)
  recording[#recording + 1] = copy
  watching, quit_key = true, keymap.key_of(ev) == "C-g"
  twin_due, skip_twin = skip_twin, false
  echo.last_error, keymap.dinged = false, false
end)

hooks.add("post_event", function()
  if not watching or replaying > 0 then return end
  watching = false
  if not recording then return end
  if twin_due and keymap.swallowed then recording[#recording] = nil end
  twin_due = false
  if quit_key or echo.last_error or keymap.dinged then
    local message = echo.last
    set_recording(nil)
    echo.show(message == "" and "Keyboard macro definition cancelled"
      or message .. " (keyboard macro definition cancelled)", echo.last_error)
  end
end)

local function start(count)
  if recording or replaying > 0 or running_job then
    echo.error("Already defining or running a kbd macro")
    return
  end
  seq_start, cmd_start, counter, skip_twin = 0, 0, count, true
  set_recording({})
  echo.show("Defining kbd macro...")
end

-- Removes the keys of the command that is running from the definition.
local function cut_command_keys()
  local keep = commands.last == "execute_extended_command" and cmd_start or seq_start
  for i = #recording, keep + 1, -1 do recording[i] = nil end
  skip_twin = true
end

-- Ends the definition; true when it made a macro.
local function stop()
  if not recording then
    echo.error("Not defining kbd macro")
    return false
  end
  cut_command_keys()
  local events = recording
  set_recording(nil)
  if not events[1] then
    echo.show("Ignore empty macro")
    return false
  end
  last = events
  echo.show("Keyboard macro defined")
  return true
end

function M.start()
  if recording or replaying > 0 or running_job then return false end
  seq_start, cmd_start, counter, skip_twin = 0, 0, 0, true
  set_recording({})
  return true
end

function M.stop()
  if not recording then return nil end
  cut_command_keys()
  local events = recording
  set_recording(nil)
  return events[1] and events or nil
end

function M.last() return last end

-- Running a macro while defining one that would contain the run is refused; the definition
-- stays open.
local function refuse()
  cut_command_keys()
  watching = false
  echo.error("Cannot run the last macro while defining a macro")
end

---------------------------------------------------------------------------
-- Replay
---------------------------------------------------------------------------

local CTRL_ALT = core.MOD.CTRL + core.MOD.ALT

local function is_typing(ev)
  if ev.kind == EV.TEXT then return true end
  return bit.band(ev.mods, CTRL_ALT) == 0
    and (ev.key_len == 1 or ffi.string(ev.key, ev.key_len) == "space")
end

local function failing_search()
  local s = minibuffer.active()
  return s ~= nil and s.state.error == true
end

-- A replayed command waiting in proc.run takes no keys: the replay leaves until it
-- has gone on. Meanwhile it counts as not replaying, so real input is held.
local function await_runs()
  while proc.busy() do
    local depth = replaying
    replaying = 0
    coroutine.yield()
    replaying = depth
  end
end

-- Runs one slice of job `j`, in a coroutine of its own unless it is part of an
-- enclosing slice, so that await_runs can leave it.
local function drive(j, slice)
  if replaying > 0 or in_region_step then return slice() end
  local co = coroutine.create(slice)
  local function resume()
    local ok, err = coroutine.resume(co)
    if not ok then error(err, 0) end
    if coroutine.status(co) == "suspended" then
      running_job = j
      proc.when_idle(function()
        if running_job ~= j then return end -- cancelled
        running_job = nil
        resume()
      end)
    end
  end
  resume()
  return true
end

local function replay_once(events)
  for i = 1, #events do
    await_runs()
    local ev = events[i]
    -- A search fails for good once the next key is not more of the query.
    if not is_typing(ev) and failing_search() then return false end
    echo.last_error, keymap.dinged = false, false
    local quit = keymap.key_of(ev) == "C-g"
    cub_dispatch(ev)
    await_runs()
    if aborted or quit or echo.last_error or keymap.dinged then return false end
  end
  return not failing_search()
end

local function snapshot()
  local buf, v = buffer.current(), view.current()
  return { buf, buf.gen or 0, v:point(), v:raw_mark(), v.mark_active, window.current(), minibuffer.depth() }
end

local function unchanged(before)
  local after = snapshot()
  for i = 1, 7 do
    if before[i] ~= after[i] then return false end
  end
  return true
end

hooks.add("before_change", function(buf)
  if marks and not marks[buf] then marks[buf] = undo.mark(buf) end
end)

-- Runs `events` count times (0: until an error). False when it failed.
-- Outermost replays yield between repetitions after SLICE_MS / SLICE_REPS so
-- C-g can cancel long or C-u 0 macros while keeping every completed repetition
-- amalgamated as a clean undo step.
local function run(events, count, after, before_each, finished)
  local function prepare(i)
    if not before_each then return true end
    local ok, go = pcall(before_each, i)
    if ok then return go ~= false end
    echo.error(tostring(go))
    return false, true
  end
  if count < 0 then
    if after then after() end
    return true
  end
  if active[events] then
    aborted = true
    echo.error("Keyboard macro calls itself")
    return false
  end
  if replaying > 0 then
    -- Nested macro inside an outer repetition: run synchronously as part of that step.
    active[events] = true
    replaying = replaying + 1
    local depth = minibuffer.depth()
    local max = count == 0 and vars.get("kbd_macro_max_repeat") or count
    local done, ok = 0, true
    while ok and done < max do
      local before = count == 0 and snapshot()
      local go, failed = prepare(done + 1)
      if not go then
        ok = not failed
        break
      end
      ok = replay_once(events)
      done = done + 1
      if before and ok and unchanged(before) then break end
    end
    if not ok then
      aborted = true
      local message, is_error = echo.last, echo.last_error
      while minibuffer.depth() > depth do minibuffer.abort() end
      keymap.clear_prefix()
      commands.clear_prefix_arg()
      echo.show(message == "" and "Keyboard macro terminated" or message, is_error)
    elseif count == 0 and done == max then
      echo.show("Keyboard macro stopped after " .. done .. " repetitions")
    end
    active[events] = nil
    replaying = replaying - 1
    if ok and after then after() end
    if finished then finished(ok) end
    return ok
  end

  if running_job then
    echo.error("Already defining or running a kbd macro")
    return false
  end

  local j = {
    events = events,
    count = count,
    max = count == 0 and vars.get("kbd_macro_max_repeat") or count,
    done = 0,
    depth = minibuffer.depth(),
    after = after,
    finished = finished,
    timer_h = nil,
  }
  active[events] = true

  local function finish_job(ok)
    if running_job == j then running_job = nil end
    if j.timer_h then
      timer.cancel(j.timer_h)
      j.timer_h = nil
    end
    if not ok then
      aborted = true
      local message, is_error = echo.last, echo.last_error
      while minibuffer.depth() > j.depth do minibuffer.abort() end
      keymap.clear_prefix()
      commands.clear_prefix_arg()
      echo.show(message == "" and "Keyboard macro terminated" or message, is_error)
    elseif j.count == 0 and j.done == j.max then
      echo.show("Keyboard macro stopped after " .. j.done .. " repetitions")
    end
    active[events] = nil
    aborted = false
    if ok and j.after then j.after() end
    if finished then finished(ok) end
    if not in_region_step then drain_queue() end
  end

  local function step_job()
    j.timer_h = nil
    local t0 = core.sys.now()
    local slice_reps = 0
    local ok = true
    local hit_unchanged = false
    keymap.with_saved_twin(function()
      replaying = replaying + 1
      local rok, rerr = pcall(function()
        while ok and j.done < j.max do
          local before = j.count == 0 and snapshot()
          marks = {}
          local go, failed = prepare(j.done + 1)
          if go then
            ok = replay_once(events)
          else
            ok, hit_unchanged = not failed, true
          end
          for buf, mark in pairs(marks) do
            if buf.alive then undo.amalgamate(buf, mark) end
          end
          marks = nil
          j.done = j.done + 1
          slice_reps = slice_reps + 1
          if hit_unchanged then break end
          if before and ok and unchanged(before) then
            hit_unchanged = true
            break
          end
          if ok and j.done < j.max and (slice_reps >= M.SLICE_REPS or (core.sys.now() - t0) >= M.SLICE_MS) then
            break
          end
        end
      end)
      marks = nil
      replaying = replaying - 1
      if not rok then error(rerr, 0) end
    end)

    if not ok or hit_unchanged or j.done >= j.max then
      finish_job(ok)
      return ok
    end

    running_job = j
    j.timer_h = timer.after(1, function()
      if running_job == j then drive(j, step_job) end
    end)
    return true
  end

  return drive(j, step_job)
end

local function queue(events, count, after)
  keymap.defer(function()
    run(events, count, after)
  end)
end

function M.play(events, opts)
  opts = opts or {}
  keymap.defer(function() run(events, opts.count or 1, nil, opts.before, opts.done) end)
end

-- Commands that do nothing at the edge of a buffer, where Emacs signals an error.
local function line_of_point()
  local v = view.current()
  return v.buf:byte_to_line(v:point())
end
local function point_of() return view.current():point() end
local function gen_of() return buffer.current().gen end

local EDGE = {
  next_line = line_of_point, previous_line = line_of_point,
  forward_char = point_of, backward_char = point_of,
  delete_forward = gen_of, delete_backward = gen_of, kill_line = gen_of,
}
local edge_before

hooks.add("pre_command", function(name)
  if replaying == 0 then return end
  local measure = EDGE[name]
  if measure then edge_before = measure() end
end)

hooks.add("post_command", function(name)
  if name == "keyboard_quit" then
    keymap.ding()
  elseif replaying > 0 then
    local measure = EDGE[name]
    if measure and measure() == edge_before then keymap.ding() end
  end
end)

---------------------------------------------------------------------------
-- Commands
---------------------------------------------------------------------------

local function have_macro()
  if last then return true end
  echo.error("No kbd macro has been defined")
  return false
end

local function call_last()
  if recording then return refuse() end
  if not have_macro() then return end
  local after
  if keymap.last_key() == "e" then
    after = function() keymap.transient { e = "call_last_kbd_macro" } end
  end
  queue(last, commands.numeric_prefix(1), after)
end

local function end_definition()
  local count = commands.prefix_arg ~= nil and commands.numeric_prefix()
  if stop() and count then
    if count == 0 then queue(last, 0) elseif count > 1 then queue(last, count - 1) end
  end
end

local function initial_counter()
  return commands.prefix_arg ~= nil and commands.numeric_prefix() or 0
end

commands.define("start_kbd_macro", function() start(initial_counter()) end,
  "Start defining a keyboard macro; a numeric prefix sets the macro counter")

commands.define("end_kbd_macro", end_definition,
  "Finish defining a keyboard macro; C-u N runs it N-1 more times, 0 until an error")

commands.define("call_last_kbd_macro", call_last,
  "Run the last keyboard macro; C-u N repeats it, C-u 0 until an error")

commands.define("start_macro_or_insert_counter", function()
  if recording or replaying > 0 then
    local step = commands.numeric_prefix(1)
    basic.insert_text(tostring(counter))
    counter = counter + step
  else
    start(initial_counter())
  end
end, "Start defining a keyboard macro, or insert the macro counter while defining one")

commands.define("end_or_call_macro", function()
  if recording then end_definition() else call_last() end
end, "Finish defining a keyboard macro, or run the last one")

local named = {}

commands.define("name_last_kbd_macro", function()
  if not have_macro() then return end
  local events = last
  local name = prompt.read("Name for last kbd macro")
  if not name or name == "" then return end
  if name:find("%s") then
    echo.error("A command name cannot contain spaces")
  elseif commands.get(name) and not named[name] then
    echo.error("Command " .. name .. " is already defined")
  else
    named[name] = true
    commands.define(name, function() queue(events, commands.numeric_prefix(1)) end, "Keyboard macro")
    echo.show("Macro named " .. name)
  end
end, "Make the last keyboard macro a command")

local function apply_to_lines(events, buf, first, finish)
  if running_job then
    echo.error("Already defining or running a kbd macro")
    return
  end
  local j = {
    events = events,
    buf = buf,
    win = window.current(),
    depth = minibuffer.depth(),
    origin = edit.marker(buf, view.current():point()),
    limit = edit.marker(buf, finish),
    -- Advances past text inserted at it, so inserted lines are not visited.
    upcoming = edit.marker(buf, first, true),
    timer_h = nil,
  }
  local function show()
    if not j.win.deleted then window.select(j.win) end
    if view.current().buf ~= buf then window.set_buffer(window.current(), buf) end
  end
  local function release_markers()
    if j.origin then edit.release(j.origin); j.origin = nil end
    if j.limit then edit.release(j.limit); j.limit = nil end
    if j.upcoming then edit.release(j.upcoming); j.upcoming = nil end
  end
  local function step_region()
    j.timer_h = nil
    local t0 = core.sys.now()
    local slice_reps = 0
    local stopped = false
    in_region_step = true
    local ok_step, err_step = pcall(keymap.with_saved_twin, function()
      while buf.alive and j.upcoming.pos < j.limit.pos do
        show()
        local line = buf:byte_to_line(j.upcoming.pos)
        if j.upcoming.pos > buf:line_to_byte(line) then line = line + 1 end -- joined to the one before
        if line >= buf:line_count() or buf:line_to_byte(line) >= j.limit.pos then break end
        local pos = buf:line_to_byte(line)
        j.upcoming.pos = line + 1 < buf:line_count() and buf:line_to_byte(line + 1) or buf:len()
        view.current():deactivate_mark()
        view.current():set_point(pos)
        -- Run one repetition synchronously (keeps running_job free for this single step).
        if running_job == j then running_job = nil end
        local ok = run(events, 1)
        if not ok or minibuffer.depth() > j.depth then
          stopped = true
          break
        end
        slice_reps = slice_reps + 1
        if buf.alive and j.upcoming.pos < j.limit.pos
            and (slice_reps >= M.SLICE_REPS or (core.sys.now() - t0) >= M.SLICE_MS) then
          running_job = j
          j.timer_h = timer.after(1, function()
            if running_job == j then drive(j, step_region) end
          end)
          break
        end
      end
    end)
    in_region_step = false
    if not ok_step then
      if running_job == j then running_job = nil end
      release_markers()
      error(err_step, 0)
    end
    if running_job == j then return end
    if stopped then
      release_markers()
      drain_queue()
      return
    end
    if buf.alive then
      show()
      view.current():set_point(j.origin.pos)
    end
    release_markers()
    drain_queue()
  end
  drive(j, step_region)
end

commands.define("apply_macro_to_region_lines", function()
  if recording then return refuse() end
  if not have_macro() then return end
  local buf, v = buffer.current(), view.current()
  if not v.mark_active and not buf._mark_ever_set then
    echo.error("The mark is not set now")
    return
  end
  local from, to = v:raw_mark(), v:point()
  if from > to then from, to = to, from end
  local line = buf:byte_to_line(from)
  local first = buf:line_to_byte(line)
  if first < from then
    first = line + 1 < buf:line_count() and buf:line_to_byte(line + 1) or buf:len()
  end
  v:deactivate_mark()
  local events = last
  keymap.defer(function() apply_to_lines(events, buf, first, to) end)
end, "Run the last keyboard macro on each line of the region")

modes.define_segment("macro", "right", 80, function()
  if recording then return "Def" end
end)

return M
