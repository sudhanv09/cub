-- meow.keypad: SPC types key sequences without holding Ctrl or Alt.
--
--   SPC x s      C-x C-s      x, c and h start C-x, C-c and C-h; later keys get C- too,
--   SPC x h      C-x h        unless only the plain key is bound
--   SPC x SPC b  C-x b        SPC: the next key is taken as it is
--   SPC m x      M-x          m: the next key with Alt
--   SPC g f      C-M-f        g: with Ctrl and Alt
--   SPC f                     any other key: the leader keys, else C-c f of the global maps, so
--                             a major mode's C-c keys (SPC c ...) never shadow them
--   SPC 3 ...                 a count for the command that follows
-- Backspace takes back a key, Escape and C-g leave.
local S = require "meow.state"

local commands, keymap = cub.commands, cub.keymap

local START = { x = "C-x", c = "C-c", h = "C-h" }
local MODIFIER = { meta = "M-", both = "C-M-", literal = "" }
local HELP_MS = 500

local M = { leader = {} } -- leader: key -> command name or function

-- What a key sequence runs. A prefix holds the keys of every active map, not only of the first
-- that has it: NORMAL's C-x ) must not hide the rest of C-x. No keys: all of them.
local function lookup(keys)
  local head = table.concat(keys, " ")
  if head ~= "" then
    local ok, node = pcall(keymap.lookup, head)
    if not ok or type(node) ~= "table" then return ok and node or nil end
    head = head .. " "
  end
  local merged = { keys = {} }
  for _, b in ipairs(keymap.active_bindings()) do
    if b.keys:sub(1, #head) == head then
      local node, path = merged, {}
      for key in b.keys:sub(#head + 1):gmatch("%S+") do path[#path + 1] = key end
      for i = 1, #path - 1 do
        node.keys[path[i]] = node.keys[path[i]] or { keys = {} }
        node = node.keys[path[i]]
      end
      node.keys[path[#path]] = b.cmd
    end
  end
  return merged
end

-- The same in the global maps alone, a prefix merged from both.
local function global_lookup(keys)
  local merged
  for _, node in ipairs { keymap.global, keymap.preset } do
    for _, key in ipairs(keys) do
      node = type(node) == "table" and node.keys[key] or nil
    end
    if type(node) == "table" then
      merged = merged or { keys = {} }
      for key, child in pairs(node.keys) do
        if merged.keys[key] == nil then merged.keys[key] = child end
      end
    elseif node and not merged then
      return node
    end
  end
  return merged
end

-- Whether a key with Alt can follow.
local function has_meta(keys, find)
  if #keys == 0 then return true end
  local node = find(keys)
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

local function name_of(node, keys)
  if type(node) == "string" then return node end
  if type(node) ~= "table" then return "function" end
  return "+" .. (cub.which_key.name_of(keys) or "keys")
end

-- Whether SPC means something else by this key than C-c key.
local function reserved(key)
  return START[key] or key == "m" or key == "g" or key == "/" or key == "?"
    or key:match("^%d$") or key:match("^[CM]%-")
end

local function show_help(keys, modifier, find)
  local cells = {}
  if #keys == 0 and not modifier then
    cells = { { key = "x", cmd = "C-x" }, { key = "c", cmd = "C-c" }, { key = "h", cmd = "C-h" },
      { key = "m", cmd = "M-" }, { key = "g", cmd = "C-M-" }, { key = "0-9", cmd = "count" },
      { key = "/", cmd = "describe_key" }, { key = "?", cmd = "describe_bindings" } }
    for key, command in pairs(M.leader) do
      if command then cells[#cells + 1] = { key = key, cmd = name_of(command, "C-c " .. key) } end
    end
    local node = global_lookup { "C-c" }
    for key, command in pairs(node and node.keys or {}) do
      if not reserved(key) and not M.leader[key] then
        cells[#cells + 1] = { key = key, cmd = name_of(command, "C-c " .. key) }
      end
    end
  else
    local node = find(keys)
    if type(node) ~= "table" then return cub.which_key.hide() end
    local meta = has_meta(keys, find)
    local path = #keys > 0 and table.concat(keys, " ") .. " " or ""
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
      if label then cells[#cells + 1] = { key = label, cmd = name_of(command, path .. key) } end
    end
  end
  -- By the letter: "b" (C-x C-b) and "SPC b" (C-x b) side by side.
  table.sort(cells, function(a, b)
    local x, y = a.key:gsub("^SPC ", ""), b.key:gsub("^SPC ", "")
    if x == y then return #a.key < #b.key end
    return x < y
  end)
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
  local find = lookup -- global_lookup under a leader key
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
    -- Once the list is up it follows each key at once.
    if cub.which_key.visible() then
      show_help(keys, modifier, find)
    else
      timer = cub.timer.after(HELP_MS, function() show_help(keys, modifier, find) end)
    end
    local key = keymap.read_key()
    if not key or key == "escape" then return finish() end

    if key == "backspace" then
      if modifier then modifier = nil else keys[#keys] = nil end
      -- C-c alone was not typed after a leader key: back to the start.
      if find == global_lookup and #keys == 1 then keys = {} end
    elseif modifier then
      keys[#keys + 1] = MODIFIER[modifier] .. key
      modifier = nil
    elseif key == "m" and has_meta(keys, find) then
      modifier = "meta"
    elseif key == "g" and has_meta(keys, find) then
      modifier = "both"
    elseif key == "space" and #keys > 0 then
      modifier = "literal"
    elseif #keys > 0 then
      keys[#keys + 1] = "C-" .. key
      -- The plain key counts when nothing is bound with Ctrl.
      if find(keys) == nil then
        local plain = { unpack(keys) }
        plain[#plain] = key
        if find(plain) ~= nil then keys = plain end
      end
    elseif START[key] then
      keys[1], find = START[key], lookup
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
      keys, find = { "C-c", key }, global_lookup
    end

    if #keys > 0 and not modifier then
      local node = find(keys)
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
