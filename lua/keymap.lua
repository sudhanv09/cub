-- keymap: key notation, keymap tables and the keymap stack.
--
-- Key notation: modifiers in the order C- (Ctrl), M- (Alt), S- (Shift), s- (Super),
-- then the key name from the ABI ("a", "enter", "f5", "[" ...). Sequences are
-- space-separated: "C-x C-s". Modifier order in a spec does not matter ("S-C-x" is "C-S-x");
-- the normalized form is always C-M-S-s. Valid names: the ABI names (letters a-z, digits,
-- space enter tab backspace delete escape insert left right up down home end pageup pagedown
-- f1..f12) and any single printable ASCII character except space and uppercase letters
-- (punctuation, including shifted ones like "(", so "C-x (" is a valid sequence).
--
-- API
--   keymap.new() -> map
--   keymap.normalize(keys) -> string   canonical spelling of a sequence; raises on invalid notation
--   keymap.bind(map, keys, cmd)        cmd = command name (string) or function; multi-key
--                                       sequences create nested prefix maps (an existing binding
--                                       on the way is replaced by the prefix map); raises on
--                                       invalid notation
--   keymap.unbind(map, keys)           removes the binding, and prefix maps left empty
--   keymap.global                      the default map
--   keymap.push(map) / keymap.pop(map) overlay maps searched before the global map; pop() without
--                                       an argument removes the top map
--   keymap.stack                       the overlay maps, bottom first (read-only for callers)
--     map.text = function(text)        handles TEXT events while this map is on top
--     map.exclusive = true             lookup stops at this map (prompts); a TEXT event that
--                                       reaches an exclusive map without a text handler is dropped
--     map.direct = true                function bindings of this map are called directly with the key
--                                       (errors shown with echo.error) instead of through
--                                       commands.run: no hooks, no undo step (prompts)
--     map.default = function(key)      called for unbound keys of an exclusive map (not for
--                                       printable keys, whose TEXT event arrives anyway)
--   keymap.key_of(ev) -> string|nil    CubEvent* -> "C-S-x" (nil for non-KEY events)
--   keymap.lookup(keys) -> cmd|map|nil looks up a sequence through the stack; a prefix gives its map
--   keymap.pending() -> string|nil     the pending prefix ("C-x") or nil
--   keymap.reset()                     drops the pending prefix and the keystroke de-duplication
--   keymap.handle(ev)                  routes one KEY or TEXT event.
--     * a KEY with a binding runs it via commands.run; a prefix becomes pending and is echoed
--       ("C-x-"); an unbound sequence echoes "<keys> is undefined" and resets; "C-g" with a
--       pending prefix cancels it (echo "Quit")
--     * printable KEYs without Ctrl/Alt/Super (letters, digits, punctuation, "space") are ignored
--       unless a prefix is pending or the first exclusive map binds them: the same keystroke
--       also arrives as TEXT
--     * TEXT with a prefix pending (single printable ASCII char = key name; space is "space",
--       uppercase "A" is "S-a") or bound in the first exclusive map continues the sequence;
--       otherwise the text handler of the topmost map that has one, else the "self_insert"
--       command with the text
--     * the KEY and TEXT events of one keystroke arrive in either order (X11: TEXT first,
--       Wayland: KEY first). When one of them was consumed as a key, the next event of the
--       other kind for the same character is swallowed; any other event drops that expectation
--     * a Shift-held printable KEY that is unbound while a prefix is pending waits for its TEXT
--   keymap.shift_held() -> bool        Shift was held on the KEY event being handled (false for
--                                       TEXT); motion commands use it for shift-selection
local core = require "core"
local commands = require "commands"
local echo = require "echo"
local ffi = core.ffi
local band = bit.band

local M = {}

local MOD_CTRL, MOD_ALT, MOD_SHIFT, MOD_SUPER = core.MOD.CTRL, core.MOD.ALT, core.MOD.SHIFT, core.MOD.SUPER

local NAMED = {}
for _, n in ipairs { "space", "enter", "tab", "backspace", "delete", "escape", "insert", "left",
                     "right", "up", "down", "home", "end", "pageup", "pagedown" } do
  NAMED[n] = true
end
for i = 1, 12 do NAMED["f" .. i] = true end

local MOD_ORDER = { "C", "M", "S", "s" }

local function valid_name(name)
  if NAMED[name] then return true end
  if #name ~= 1 then return false end
  local b = name:byte()
  return b > 32 and b < 127 and not (b >= 65 and b <= 90)
end

-- "S-C-x" -> "C-S-x"; nil, message for an invalid key spec.
local function parse_key(spec)
  local mods, name = {}, spec
  while true do
    local m, rest = name:match("^([CMSs])%-(.+)$")
    if not m then break end
    if mods[m] then return nil, "duplicate modifier '" .. m .. "-' in key '" .. spec .. "'" end
    mods[m] = true
    name = rest
  end
  if not valid_name(name) then return nil, "invalid key name '" .. name .. "' in key '" .. spec .. "'" end
  local out = {}
  for _, m in ipairs(MOD_ORDER) do
    if mods[m] then out[#out + 1] = m .. "-" end
  end
  return table.concat(out) .. name
end

local function parse_seq(keys)
  if type(keys) ~= "string" then error("key sequence must be a string", 3) end
  local seq = {}
  for spec in keys:gmatch("%S+") do
    local k, err = parse_key(spec)
    if not k then error(err, 3) end
    seq[#seq + 1] = k
  end
  if #seq == 0 then error("empty key sequence", 3) end
  return seq
end

function M.normalize(keys) return table.concat(parse_seq(keys), " ") end

function M.new() return { keys = {} } end
M.global = M.new()
M.stack = {}
local stack = M.stack

function M.bind(map, keys, cmd)
  if type(cmd) ~= "string" and type(cmd) ~= "function" then
    error("binding must be a command name or a function", 2)
  end
  local seq = parse_seq(keys)
  local node = map
  for i = 1, #seq - 1 do
    local nxt = node.keys[seq[i]]
    if type(nxt) ~= "table" then
      nxt = M.new()
      node.keys[seq[i]] = nxt
    end
    node = nxt
  end
  node.keys[seq[#seq]] = cmd
end

function M.unbind(map, keys)
  local seq = parse_seq(keys)
  local path = { map }
  local node = map
  for i = 1, #seq - 1 do
    node = node.keys[seq[i]]
    if type(node) ~= "table" then return end
    path[#path + 1] = node
  end
  node.keys[seq[#seq]] = nil
  -- Prune prefix maps that became empty.
  for i = #path, 2, -1 do
    if next(path[i].keys) ~= nil then break end
    path[i - 1].keys[seq[i - 1]] = nil
  end
end

function M.push(map) stack[#stack + 1] = map end

function M.pop(map)
  if map == nil then
    stack[#stack] = nil
    return
  end
  for i = #stack, 1, -1 do
    if stack[i] == map then table.remove(stack, i) return end
  end
end

function M.key_of(ev)
  if ev.kind ~= core.EV.KEY then return nil end
  local mods = ev.mods
  local out = {}
  if band(mods, MOD_CTRL) ~= 0 then out[#out + 1] = "C-" end
  if band(mods, MOD_ALT) ~= 0 then out[#out + 1] = "M-" end
  if band(mods, MOD_SHIFT) ~= 0 then out[#out + 1] = "S-" end
  if band(mods, MOD_SUPER) ~= 0 then out[#out + 1] = "s-" end
  out[#out + 1] = ffi.string(ev.key, ev.key_len)
  return table.concat(out)
end

local function walk(map, seq)
  local node = map
  for i = 1, #seq do
    if type(node) ~= "table" then return nil end
    node = node.keys[seq[i]]
    if node == nil then return nil end
  end
  return node
end

-- Searches the stack top-down, then the global map. Returns the binding (command or prefix
-- map) and the map it was found in, or nil and the exclusive map that stopped the search.
local function find(seq)
  for i = #stack, 1, -1 do
    local m = stack[i]
    local node = walk(m, seq)
    if node ~= nil then return node, m end
    if m.exclusive then return nil, m end
  end
  return walk(M.global, seq), M.global
end

local function first_exclusive()
  for i = #stack, 1, -1 do
    if stack[i].exclusive then return stack[i] end
  end
  return nil
end

local function exclusive_binds(key)
  local m = first_exclusive()
  return m ~= nil and m.keys[key] ~= nil
end

function M.lookup(keys)
  local node = find(parse_seq(keys))
  return node
end

-- Keys typed so far in the current sequence, and the expected twin of the last keystroke that
-- was consumed as a key: { kind = "KEY"|"TEXT", ch = char, any = shifted (TEXT twins only) }.
local pending = {}
local twin = nil

function M.pending()
  if #pending == 0 then return nil end
  return table.concat(pending, " ")
end

function M.reset()
  pending = {}
  twin = nil
end

-- A printable key whose keystroke also produces TEXT (no Ctrl/Alt held).
local function char_of_key(name, mods)
  if band(mods, bit.bor(MOD_CTRL, MOD_ALT)) ~= 0 then return nil end
  if name == "space" then return " " end
  if #name == 1 and valid_name(name) then return name end
  return nil
end

local function key_of_char(ch)
  if ch == " " then return "space" end
  if ch:match("%u") then return "S-" .. ch:lower() end
  return ch
end

local function is_ascii_char(text)
  if #text ~= 1 then return false end
  local b = text:byte()
  return b >= 32 and b < 127
end

local function pending_with(key)
  local seq = { unpack(pending) }
  seq[#seq + 1] = key
  return seq
end

-- Consumes one key of the sequence: continues a prefix, runs a command, or reports it unbound.
local function feed(key)
  local seq = pending_with(key)
  local node, owner = find(seq)
  if type(node) == "table" then
    pending = seq
    echo.show(table.concat(seq, " ") .. "-")
    return
  end
  local was_pending = #pending > 0
  pending = {}
  if node ~= nil then
    if owner.direct and type(node) == "function" then
      local ok, err = pcall(node, key)
      if not ok then echo.error(tostring(err)) end
    else
      commands.run(node)
    end
  elseif not was_pending and owner.exclusive and owner.default then
    owner.default(key)
  else
    echo.show(table.concat(seq, " ") .. " is undefined")
  end
end

local function handle_key(ev, expect)
  local key = M.key_of(ev)
  local name = ffi.string(ev.key, ev.key_len)
  local mods = ev.mods
  local ch = char_of_key(name, mods)

  if ch and expect and expect.kind == "KEY"
      and (expect.ch:lower() == ch:lower() or band(mods, MOD_SHIFT) ~= 0) then
    return
  end

  if key == "C-g" and #pending > 0 then
    pending = {}
    echo.show("Quit")
    return
  end

  if ch and band(mods, MOD_SUPER) == 0 and #pending == 0 and not exclusive_binds(key) then
    return -- plain typing: the TEXT event does the work
  end

  if ch and #pending > 0 and band(mods, MOD_SHIFT) ~= 0 and find(pending_with(key)) == nil then
    return -- shifted symbol: its TEXT event names the character
  end

  feed(key)
  if ch then twin = { kind = "TEXT", ch = ch, any = band(mods, MOD_SHIFT) ~= 0 } end
end

local function handle_text(ev, expect)
  local text = ffi.string(ev.text, ev.text_len)
  local single = is_ascii_char(text)

  if expect and expect.kind == "TEXT" and (text == expect.ch or (expect.any and single)) then
    return
  end

  if #pending > 0 or (single and exclusive_binds(key_of_char(text))) then
    feed(single and key_of_char(text) or text)
    if single then twin = { kind = "KEY", ch = text } end
    return
  end

  for i = #stack, 1, -1 do
    local m = stack[i]
    if m.text then
      m.text(text)
      return
    end
    if m.exclusive then return end
  end
  commands.run("self_insert", text)
end

local last_mods = 0

function M.shift_held() return band(last_mods, MOD_SHIFT) ~= 0 end

function M.handle(ev)
  local expect = twin
  twin = nil
  if ev.kind == core.EV.KEY then
    last_mods = ev.mods
    handle_key(ev, expect)
  elseif ev.kind == core.EV.TEXT then
    last_mods = 0
    handle_text(ev, expect)
  end
end

return M
