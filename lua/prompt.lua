-- prompt: minibuffer-style prompts on the echo line, implemented with coroutines.
--
-- API
--   prompt.read(label, opts) -> text|nil   only inside a command (it yields until answered;
--                                          raises outside a command)
--     opts.initial                 starting text
--     opts.complete(text) -> text  Tab completion (nil or the same text changes nothing)
--     opts.on_change(text, state)  after every edit of the text (incremental search); it may set
--                                  state.error = true to show the prompt in the error color
--                                  (reset to false before each call)
--     opts.keys = { [key] = function(state) }   extra bindings (key notation, may override the
--                                  defaults); state = { text, error, accept(), cancel() }. Assigning
--                                  state.text edits the text (on_change runs).
--     Enter accepts, Escape / C-g cancel (nil), Backspace deletes one UTF-8 character,
--     Up / Down cycle through the history of this label. Accepted non-empty text is added to it.
--     Shows "label: text" on the echo line; the echo is cleared when the prompt ends.
--     Unbound keys are ignored while the prompt is open.
--   prompt.yes_no(label) -> bool          single answer y / n (either case) via TEXT; Escape and
--                                          C-g answer false; other keys are ignored
--   prompt.active() -> bool               a prompt is open
local keymap = require "keymap"
local commands = require "commands"
local echo = require "echo"

local M = {}

local open_prompts = {}
local history = {}
local HISTORY_MAX = 100

local function drop_last_char(text)
  local i = #text
  if i == 0 then return text end
  while i > 1 and text:byte(i) >= 0x80 and text:byte(i) < 0xC0 do i = i - 1 end
  return text:sub(1, i - 1)
end

local function show(p)
  echo.show(p.label .. ": " .. p.text, p.error)
end

-- Pops the prompt's map, clears the echo and hands `value` to the suspended command.
local function finish(p, value)
  if p.done then return end
  p.done = true
  keymap.pop(p.map)
  for i = #open_prompts, 1, -1 do
    if open_prompts[i] == p then table.remove(open_prompts, i) end
  end
  echo.clear()
  commands.resume(p.co, value)
end

-- Creates the prompt state; the map is only activated by activate(), once fully built.
local function open(label, map)
  local co = commands.running()
  if not co then error("prompt: can only be used inside a command", 3) end
  map.exclusive = true
  map.direct = true
  map.default = function() end
  return { label = label, text = "", co = co, map = map }
end

local function activate(p)
  open_prompts[#open_prompts + 1] = p
  keymap.push(p.map)
end

local function set_text(p, text)
  if text == p.text then return end
  p.text = text
  p.error = false
  if p.on_change then p.on_change(text, p) end
  show(p)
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

function M.read(label, opts)
  opts = opts or {}
  local map = keymap.new()
  local p = open(label, map)
  p.text = opts.initial or ""
  p.on_change = opts.on_change
  p.accept = function()
    remember(label, p.text)
    finish(p, p.text)
  end
  p.cancel = function() finish(p, nil) end

  local hist, hist_i, draft = history[label] or {}, nil, nil

  map.text = function(text) set_text(p, p.text .. text) end
  keymap.bind(map, "enter", p.accept)
  keymap.bind(map, "escape", p.cancel)
  keymap.bind(map, "C-g", p.cancel)
  keymap.bind(map, "backspace", function() set_text(p, drop_last_char(p.text)) end)
  keymap.bind(map, "tab", function()
    if not opts.complete then return end
    local completed = opts.complete(p.text)
    if type(completed) == "string" then set_text(p, completed) end
  end)
  keymap.bind(map, "up", function()
    if #hist == 0 or hist_i == 1 then return end
    if hist_i == nil then
      draft = p.text
      hist_i = #hist + 1
    end
    hist_i = hist_i - 1
    set_text(p, hist[hist_i])
  end)
  keymap.bind(map, "down", function()
    if hist_i == nil then return end
    hist_i = hist_i + 1
    if hist_i > #hist then
      hist_i = nil
      set_text(p, draft)
    else
      set_text(p, hist[hist_i])
    end
  end)
  for key, fn in pairs(opts.keys or {}) do
    keymap.bind(map, key, function()
      local before = p.text
      fn(p)
      if p.done then return end
      if p.text ~= before then
        p.error = false
        if p.on_change then p.on_change(p.text, p) end
        show(p)
      end
    end)
  end

  activate(p)
  show(p)
  return coroutine.yield()
end

function M.yes_no(label)
  local map = keymap.new()
  local p = open(label, map)
  map.text = function(text)
    local c = text:lower()
    if c == "y" then finish(p, true) elseif c == "n" then finish(p, false) end
  end
  keymap.bind(map, "escape", function() finish(p, false) end)
  keymap.bind(map, "C-g", function() finish(p, false) end)
  activate(p)
  echo.show(label .. " (y/n)")
  return coroutine.yield()
end

function M.active() return #open_prompts > 0 end

return M
