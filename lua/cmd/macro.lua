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
local basic = require "cmd.basic"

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
  if recording or replaying > 0 then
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

local function replay_once(events)
  for i = 1, #events do
    local ev = events[i]
    -- A search fails for good once the next key is not more of the query.
    if not is_typing(ev) and failing_search() then return false end
    echo.last_error, keymap.dinged = false, false
    local quit = keymap.key_of(ev) == "C-g"
    cub_dispatch(ev)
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
local function run(events, count)
  if count < 0 then return true end
  if active[events] then
    aborted = true
    echo.error("Keyboard macro calls itself")
    return false
  end
  active[events] = true
  replaying = replaying + 1
  local depth = minibuffer.depth()
  local max = count == 0 and vars.get("kbd_macro_max_repeat") or count
  local done, ok = 0, true
  while ok and done < max do
    local before = count == 0 and snapshot()
    local outermost = replaying == 1
    if outermost then marks = {} end
    ok = replay_once(events)
    if outermost then
      for buf, mark in pairs(marks) do
        if buf.alive then undo.amalgamate(buf, mark) end
      end
      marks = nil
    end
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
  if replaying == 0 then aborted = false end
  return ok
end

local function queue(events, count, after)
  keymap.defer(function()
    if run(events, count) and after then after() end
  end)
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
  local win, depth = window.current(), minibuffer.depth()
  local origin = edit.marker(buf, view.current():point())
  local limit = edit.marker(buf, finish)
  -- Advances past text inserted at it, so inserted lines are not visited.
  local upcoming = edit.marker(buf, first, true)
  local function show()
    if not win.deleted then window.select(win) end
    if view.current().buf ~= buf then window.set_buffer(window.current(), buf) end
  end
  while buf.alive and upcoming.pos < limit.pos do
    show()
    local line = buf:byte_to_line(upcoming.pos)
    if upcoming.pos > buf:line_to_byte(line) then line = line + 1 end -- joined to the one before
    if line >= buf:line_count() or buf:line_to_byte(line) >= limit.pos then break end
    local pos = buf:line_to_byte(line)
    upcoming.pos = line + 1 < buf:line_count() and buf:line_to_byte(line + 1) or buf:len()
    view.current():deactivate_mark()
    view.current():set_point(pos)
    if not run(events, 1) then return end
    if minibuffer.depth() > depth then return end
  end
  if buf.alive then
    show()
    view.current():set_point(origin.pos)
  end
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
