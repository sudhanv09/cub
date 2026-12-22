-- winner: undo and redo of window layout changes (global minor mode winner_mode, on by
-- default), as GNU Emacs winner-mode.
--
-- Commands: winner_undo (C-c left) steps back through earlier layouts, once per repeat;
-- winner_redo (C-c right), right after winner_undo, returns to the layout the undoing
-- started from.
--
-- Each tab has its own history of at most RING layouts. A layout is the split tree with its
-- ratios and buffers; points, scroll and the selected window are saved with it but moving
-- them makes no entry. Changes are looked for after every event, so one command (or one
-- mouse drag) makes at most one entry. Nothing is recorded while a minibuffer is open or
-- *Completions* or which-key is shown, so those leave no trace. Windows of killed buffers
-- are dropped from a layout, and a layout with none left is skipped.
local buffer = require "buffer"
local commands = require "commands"
local completion_list = require "completion_list"
local core = require "core"
local echo = require "echo"
local hooks = require "hooks"
local minibuffer = require "minibuffer"
local modes = require "modes"
local window = require "window"

local M = {}

local RING = 200

-- frame -> { current = snap, ring = { snap... } oldest first, seq = { at, origin } | nil }
local states = setmetatable({}, { __mode = "k" })
local held = false -- the left mouse button is down

local function state_of(frame)
  local s = states[frame]
  if not s then
    s = { ring = {} }
    states[frame] = s
  end
  return s
end

local function push(ring, snap)
  ring[#ring + 1] = snap
  if #ring > RING then table.remove(ring, 1) end
end

local function transient()
  return minibuffer.active() or buffer.get("*Completions*") or buffer.get("*which-key*")
end

-- Notes the layout on screen. Allocates only when it changed.
local function record()
  if held or not modes.is_minor_enabled(nil, "winner_mode") or transient() then return end
  if not window.current() then return end
  local s = state_of(window.frame())
  if not s.current then
    s.current = window.snapshot()
  elseif window.same_layout(s.current) then
    window.update_snapshot(s.current)
  else
    push(s.ring, s.current)
    s.current, s.seq = window.snapshot(), nil
  end
end

local function show(s, snap)
  window.restore(snap)
  s.current = window.snapshot()
end

local function ready()
  if not modes.is_minor_enabled(nil, "winner_mode") then error("winner_mode is disabled", 0) end
  completion_list.hide()
  record()
  return state_of(window.frame())
end

commands.define("winner_undo", function()
  local s = ready()
  if not s.current then return end
  local seq = s.seq
  if not seq then
    push(s.ring, s.current)
    seq = { at = #s.ring, origin = s.current }
  end
  for i = seq.at - 1, 1, -1 do
    local snap = window.prune(s.ring[i])
    if snap and not window.same_layout(snap) then
      show(s, snap)
      seq.at, s.seq = i, seq
      return
    end
  end
  if not s.seq then s.ring[#s.ring] = nil end
  echo.show("No further window layout to undo to")
end, "Go back to an earlier window layout")

commands.define("winner_redo", function()
  local s = ready()
  if not s.seq then error("Previous command was not a winner_undo", 0) end
  local origin = window.prune(s.seq.origin)
  if origin then show(s, origin) end
  s.ring[#s.ring] = nil
  s.seq = nil
end, "Return to the window layout winner_undo started from")

local UNDOING = { winner_undo = true, winner_redo = true, execute_extended_command = true }

-- Any other command ends a run of winner_undo.
hooks.add("pre_command", function(name)
  if UNDOING[name] then return end
  local frame = window.frame()
  if states[frame] then states[frame].seq = nil end
end)

hooks.add("pre_event", function(ev)
  if ev.kind == core.EV.MOUSE_DOWN then
    if ev.button == 1 then held = true end
  elseif ev.kind == core.EV.MOUSE_UP then
    if ev.button == 1 then held = false end
  elseif ev.kind == core.EV.FOCUS then
    if ev.button == 0 then held = false end
  end
end)

hooks.add("post_event", record)

modes.define_minor("winner_mode", {
  global = true,
  doc = "Record window layout changes so winner_undo and winner_redo can step through them.",
  on_disable = function() states = setmetatable({}, { __mode = "k" }) end,
})
modes.enable_minor(nil, "winner_mode")

commands.define("winner_mode", function()
  local on = modes.toggle_minor(buffer.current(), "winner_mode")
  echo.show("winner_mode" .. (on and " enabled" or " disabled"))
end, "Toggle recording of window layouts for winner_undo")

return M
