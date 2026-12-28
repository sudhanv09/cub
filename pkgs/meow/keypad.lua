-- meow.keypad: SPC types key sequences without holding Ctrl or Alt.
--
--   SPC x s      C-x C-s      x, c and h start C-x, C-c and C-h; later keys get C- too,
--   SPC x h      C-x h        unless only the plain key is bound
--   SPC x SPC b  C-x b        SPC: the next key is taken as it is
--   SPC m x      M-x          m: the next key with Alt
--   SPC g f      C-M-f        g: with Ctrl and Alt
--   SPC f                     any other key: the leader keys, else C-c f
--   SPC 3 ...                 a count for the command that follows
-- Backspace takes back a key, Escape and C-g leave.
local S = require "meow.state"

local commands, keymap = cub.commands, cub.keymap

local START = { x = "C-x", c = "C-c", h = "C-h" }
local MODIFIER = { meta = "M-", both = "C-M-", literal = "" }
local HELP_MS = 500

local M = { leader = {} } -- leader: key -> command name or function

local function lookup(keys)
  local ok, node = pcall(keymap.lookup, table.concat(keys, " "))
  return ok and node or nil
end

-- Whether a key with Alt can follow.
local function has_meta(keys)
  if #keys == 0 then return true end
  local node = lookup(keys)
  if type(node) ~= "table" then return false end
  for key in pairs(node.keys) do
    if key:match("^C?%-?M%-") then return true end
  end
  return false
end

local function shown(keys, modifier)
  local text = table.concat(keys, " ")
  if modifier then
    local mod = MODIFIER[modifier] == "" and "SPC " or MODIFIER[modifier]
    return "Keypad: " .. (text == "" and "" or text .. " ") .. mod
  end
  if text == "" then return "Keypad: " end
  return "Keypad: " .. text .. " C-"
end

local function name_of(node)
  if type(node) == "string" then return node end
  return type(node) == "table" and "+keys" or "function"
end

local function show_help(keys, modifier)
  local cells = {}
  if #keys == 0 then
    if modifier then return end
    cells = { { key = "x", cmd = "C-x" }, { key = "c", cmd = "C-c" }, { key = "h", cmd = "C-h" },
      { key = "m", cmd = "M-" }, { key = "g", cmd = "C-M-" }, { key = "0-9", cmd = "count" },
      { key = "/", cmd = "describe_key" }, { key = "?", cmd = "describe_bindings" } }
    for key, command in pairs(M.leader) do
      if command then cells[#cells + 1] = { key = key, cmd = name_of(command) } end
    end
  else
    local node = lookup(keys)
    if type(node) ~= "table" then return end
    local meta = has_meta(keys)
    for key, command in pairs(node.keys) do
      local label
      if modifier == "literal" then
        if not key:match("^[CM]%-") then label = key end
      elseif modifier == "meta" then
        label = key:match("^M%-(.+)$")
      elseif modifier == "both" then
        label = key:match("^C%-M%-(.+)$")
      else
        local ctrl = key:match("^C%-(.+)$")
        if ctrl and not ctrl:match("^M%-") then
          label = ctrl
        elseif meta and key:match("^M%-(.+)$") then
          label = "m " .. key:sub(3)
        elseif meta and key:match("^C%-M%-(.+)$") then
          label = "g " .. key:sub(5)
        elseif not key:match("^[CM]%-") then
          label = node.keys["C-" .. key] and ("SPC " .. key) or key
        else
          label = key
        end
      end
      if label then cells[#cells + 1] = { key = label, cmd = name_of(command) } end
    end
  end
  table.sort(cells, function(a, b) return a.key < b.key end)
  cub.which_key.show_list((shown(keys, modifier):gsub(":? *$", "")), cells, { sticky = true })
end

-- What a key does without MOTION's own keys: SPC j is Dired's j.
local function original(buf, key)
  cub.modes.disable_minor(buf, S.MOTION)
  local node = lookup { key }
  cub.modes.enable_minor(buf, S.MOTION)
  return node
end

function M.run()
  local buf = cub.buffer.current()
  local keys, modifier, arg = {}, nil, commands.prefix_arg
  local timer

  local function finish()
    if timer then cub.timer.cancel(timer) end
    cub.which_key.hide()
    cub.echo.show("")
  end
  local function start(command)
    finish()
    commands.run_after(command, arg)
  end

  while true do
    cub.echo.show(shown(keys, modifier))
    if timer then cub.timer.cancel(timer) end
    timer = cub.timer.after(HELP_MS, function() show_help(keys, modifier) end)
    local key = keymap.read_key()
    if not key or key == "escape" then return finish() end
    cub.which_key.hide()

    if key == "backspace" then
      if modifier then modifier = nil else keys[#keys] = nil end
    elseif modifier then
      keys[#keys + 1] = MODIFIER[modifier] .. key
      modifier = nil
    elseif key == "m" and has_meta(keys) then
      modifier = "meta"
    elseif key == "g" and has_meta(keys) then
      modifier = "both"
    elseif key == "space" and #keys > 0 then
      modifier = "literal"
    elseif #keys > 0 then
      keys[#keys + 1] = "C-" .. key
      -- The plain key counts when nothing is bound with Ctrl.
      if lookup(keys) == nil then
        local plain = { unpack(keys) }
        plain[#plain] = key
        if lookup(plain) ~= nil then keys = plain end
      end
    elseif START[key] then
      keys[1] = START[key]
    elseif key:match("^%d$") then
      arg = (type(arg) == "number" and arg * 10 or 0) + tonumber(key)
    elseif M.leader[key] then
      return start(M.leader[key])
    elseif S.is(buf, S.MOTION) and type(original(buf, key)) ~= "table" and original(buf, key) then
      return start(original(buf, key))
    elseif key == "/" then
      return start("describe_key")
    elseif key == "?" then
      return start("describe_bindings")
    else
      keys = { "C-c", key }
    end

    if #keys > 0 and not modifier then
      local node = lookup(keys)
      if node == nil then
        finish()
        cub.echo.show(table.concat(keys, " ") .. " is undefined")
        keymap.ding()
        return
      elseif type(node) ~= "table" then
        return start(node)
      end
    end
  end
end

return M
