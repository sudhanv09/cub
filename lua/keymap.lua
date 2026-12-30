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
--   keymap.global                      the user override map (survives preset switches)
--   keymap.preset                      the active keybinding preset map (Emacs or CUA)
--   keymap.push(map) / keymap.pop(map) overlay maps searched before the global map; pop() without
--                                       an argument removes the top map
--   keymap.stack                       the overlay maps, bottom first (read-only for callers)
--     map.text = function(text)        handles TEXT events while this map is on top; in a mode's
--                                       keymap, the characters no map binds, instead of
--                                       self_insert
--     map.exclusive = true             lookup stops at this map (prompts); a TEXT event that
--                                       reaches an exclusive map without a text handler is dropped
--     map.direct = true                function bindings of this map are called directly with the key
--                                       (errors shown with echo.error) instead of through
--                                       commands.run: no hooks, no undo step (prompts)
--     map.default = function(key)      called for unbound keys of an exclusive map (not for
--                                       printable keys, whose TEXT event arrives anyway)
--   keymap.key_of(ev) -> string|nil    CubEvent* -> "C-S-x" (nil for non-KEY events); the key
--                                       name comes from C3 already translated for the active
--                                       layout ("M-<", "C-/", "C-x (" on any layout)
--   keymap.lookup(keys) -> cmd|map|nil looks up a sequence through overlay stack, mode maps,
--                                       global (user), then preset; a prefix gives its map
--   keymap.active_bindings(buf?, opts?) -> list  flat list of { keys, cmd, source } respecting
--                                       shadowing; opts.overlays = false leaves overlay maps
--                                       (prompts) out
--   keymap.where_is(cmd, buf?) -> string[] sorted active key sequences bound to cmd
--   keymap.read_key_sequence() -> seq, binding, owner_name
--                                       yields inside a command coroutine to read the next key
--                                       sequence without executing it (reuses KEY/TEXT dedup)
--   keymap.read_key() -> key | nil      like read_key_sequence, but takes exactly one key even
--                                       when it is bound as a prefix; nil when C-g
--   keymap.transient(keys)              keys = { [key] = cmd }: an overlay that stays while its
--                                       keys are pressed; any other key or a mouse press removes
--                                       it and then works normally
--   keymap.repeat_group(keys)           the same shape; after a multi-key sequence ran one of its
--                                       commands, keymap.transient(keys) (variable repeat_mode;
--                                       not while a minibuffer is open)
--   keymap.defer(fn)                    runs fn once the current keymap.handle is done, outside
--                                       any command (keyboard macro replay)
--   keymap.ding()                       signals a failure: sets keymap.dinged (also done for an
--                                       undefined sequence); a keyboard macro stops on it
--   keymap.swallowed                    the event just handled was the twin of a consumed key
--   keymap.lossage() -> list            last 100 handled keys/commands, oldest to newest
--   keymap.last_key() -> string|nil     the newest of them; for a command, the key that ran it
--   keymap.pending() -> string|nil     the pending prefix ("C-x") or nil
--   keymap.clear_prefix()              clears the pending prefix
--   keymap.reset()                     drops the pending prefix, read_key_sequence state, and
--                                       keystroke de-duplication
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
--                                       TEXT and for the Shift that types a symbol, "M->");
--                                       motion commands use it for shift-selection
local core = require "core"
local commands = require "commands"
local echo = require "echo"
local hooks = require "hooks"
local vars = require "vars"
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
M.gen = 0 -- bumped by every bind and unbind
M.global = M.new()
M.preset = M.new()
M.stack = {}
local stack = M.stack

-- Only maps owned by a mode feed keymaps_for's cache; overlays (prompts) do not.
local function bump_modes_if_needed(map)
  if map.mode_owner then
    local modes_mod = package.loaded.modes
    if modes_mod and modes_mod.gen ~= nil then
      modes_mod.gen = modes_mod.gen + 1
    end
  end
end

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
  M.gen = M.gen + 1
  bump_modes_if_needed(map)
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
  M.gen = M.gen + 1
  bump_modes_if_needed(map)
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
  local name = ffi.string(ev.key, ev.key_len)
  if mods == 0 then return name end
  local has_ctrl = band(mods, MOD_CTRL) ~= 0
  local has_alt = band(mods, MOD_ALT) ~= 0
  local has_shift = band(mods, MOD_SHIFT) ~= 0
  local has_super = band(mods, MOD_SUPER) ~= 0
  local out = {}
  if has_ctrl then out[#out + 1] = "C-" end
  if has_alt then out[#out + 1] = "M-" end
  if has_shift then out[#out + 1] = "S-" end
  if has_super then out[#out + 1] = "s-" end
  out[#out + 1] = name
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

local function current_mode_maps(buf)
  local modes_mod = package.loaded.modes
  if not modes_mod or type(modes_mod.keymaps_for) ~= "function" then return nil end
  if buf == nil then
    local buf_mod = package.loaded.buffer
    if not buf_mod or type(buf_mod.current) ~= "function" then return nil end
    buf = buf_mod.current()
  end
  if not buf then return nil end
  return modes_mod.keymaps_for(buf)
end

-- Searches the stack top-down, then buffer's mode maps, then global (user), then preset.
-- Returns the binding (command or prefix map) and the map it was found in,
-- or nil and the exclusive map that stopped the search.
local function find(seq, buf)
  for i = #stack, 1, -1 do
    local m = stack[i]
    local node = walk(m, seq)
    if node ~= nil then return node, m end
    if m.exclusive then return nil, m end
  end
  local mode_maps = current_mode_maps(buf)
  if mode_maps then
    for i = 1, #mode_maps do
      local m = mode_maps[i]
      local node = walk(m, seq)
      if node ~= nil then return node, m end
    end
  end
  local node = walk(M.global, seq)
  if node ~= nil then return node, M.global end
  return walk(M.preset, seq), M.preset
end

local function owner_name(owner)
  if owner == M.global or owner == M.preset then return "global" end
  if owner then return owner.name or "overlay" end
  return nil
end

local function active_layers(buf, overlays)
  local layers = {}
  if overlays then
    for i = #stack, 1, -1 do
      local m = stack[i]
      layers[#layers + 1] = { map = m, source = m.name or "overlay" }
      if m.exclusive then return layers end
    end
  end
  local mode_maps = current_mode_maps(buf)
  if mode_maps then
    for i = 1, #mode_maps do
      local m = mode_maps[i]
      layers[#layers + 1] = { map = m, source = m.name or "mode" }
    end
  end
  layers[#layers + 1] = { map = M.global, source = "global" }
  layers[#layers + 1] = { map = M.preset, source = "global" }
  return layers
end

local function collect_bindings(node, prefix, source, seen_leaf, seen_prefix, out)
  if type(node) ~= "table" or type(node.keys) ~= "table" then return end
  local ks = {}
  for k in pairs(node.keys) do ks[#ks + 1] = k end
  table.sort(ks)
  for i = 1, #ks do
    local k = ks[i]
    local v = node.keys[k]
    local full = prefix == "" and k or (prefix .. " " .. k)
    if type(v) == "table" then
      if not seen_leaf[full] then
        collect_bindings(v, full, source, seen_leaf, seen_prefix, out)
      end
    else
      if not seen_leaf[full] and not seen_prefix[full] then
        seen_leaf[full] = true
        -- Mark all ancestor prefixes as occupied so lower-priority leaves there are shadowed.
        local pos = 1
        while true do
          local sp = full:find(" ", pos, true)
          if not sp then break end
          seen_prefix[full:sub(1, sp - 1)] = true
          pos = sp + 1
        end
        out[#out + 1] = { keys = full, cmd = v, source = source }
      end
    end
  end
end

function M.active_bindings(buf, opts)
  local layers = active_layers(buf, not (opts and opts.overlays == false))
  local seen_leaf = {}
  local seen_prefix = {}
  local out = {}
  for i = 1, #layers do
    collect_bindings(layers[i].map, "", layers[i].source, seen_leaf, seen_prefix, out)
  end
  table.sort(out, function(a, b) return a.keys < b.keys end)
  return out
end

function M.where_is(cmd, buf)
  local bindings = M.active_bindings(buf)
  local out = {}
  for i = 1, #bindings do
    if bindings[i].cmd == cmd then
      out[#out + 1] = bindings[i].keys
    end
  end
  return out
end

-- True when a printable key is explicitly bound in an active overlay or buffer mode map
-- (before any exclusive overlay stops lookup), so KEY/TEXT dispatch it as a binding instead
-- of self_insert.
local function printable_bound(key)
  for i = #stack, 1, -1 do
    local m = stack[i]
    if m.keys[key] ~= nil then return true end
    if m.exclusive then return false end
  end
  local mode_maps = current_mode_maps()
  if mode_maps and #mode_maps > 0 then
    for i = 1, #mode_maps do
      if mode_maps[i].keys[key] ~= nil then return true end
    end
  end
  return false
end

function M.lookup(keys)
  local node = find(parse_seq(keys))
  return node
end

-- Keys typed so far in the current sequence, and the expected twin of the last keystroke that
-- was consumed as a key: { kind = "KEY"|"TEXT", ch = char, any = shifted (TEXT twins only) }.
local pending = {}
local twin = nil
local rks = nil -- active read_key_sequence state: { co = coroutine, seq = {} }

-- Lossage ring buffer (last 100 handled keys/commands, oldest to newest).
local LOSSAGE_MAX = 100
local lossage_buf = {}
local lossage_head = 0
local lossage_count = 0

local function record_lossage(key, cmd)
  lossage_head = (lossage_head % LOSSAGE_MAX) + 1
  local slot = lossage_buf[lossage_head]
  if slot then
    slot.key, slot.cmd = key, cmd
  else
    lossage_buf[lossage_head] = { key = key, cmd = cmd }
  end
  if lossage_count < LOSSAGE_MAX then
    lossage_count = lossage_count + 1
  end
end

function M.last_key()
  local entry = lossage_buf[lossage_head]
  return entry and entry.key
end

function M.lossage()
  local out = {}
  local start = lossage_head - lossage_count + 1
  for i = 0, lossage_count - 1 do
    local idx = ((start + i - 1) % LOSSAGE_MAX) + 1
    local e = lossage_buf[idx]
    out[#out + 1] = { key = e.key, cmd = e.cmd }
  end
  return out
end

function M.pending()
  if #pending == 0 then return nil end
  return table.concat(pending, " ")
end

function M.clear_prefix()
  pending = {}
end

local transient = nil -- the overlay of M.transient while it is on the stack

local function end_transient()
  if transient then
    M.pop(transient)
    transient = nil
  end
end

function M.transient(keys)
  end_transient()
  transient = M.new()
  transient.name = "repeat"
  for key, cmd in pairs(keys) do M.bind(transient, key, cmd) end
  M.push(transient)
end

-- A key outside the transient map removes it before the key is looked up.
local function leave_transient(key)
  if transient and transient.keys[key] == nil then end_transient() end
end

hooks.add("pre_event", function(ev)
  if transient and ev.kind == core.EV.MOUSE_DOWN then end_transient() end
end)

vars.define("repeat_mode", {
  default = true,
  type = "boolean",
  doc = "After a multi-key command such as C-x o or C-x u, its last key alone repeats it.",
})

local repeat_groups = {} -- command name -> the { key = command } map offered after it

function M.repeat_group(keys)
  for _, cmd in pairs(keys) do repeat_groups[cmd] = keys end
end

M.repeat_group { o = "other_window" }
M.repeat_group { u = "undo" }
M.repeat_group { right = "next_buffer", left = "previous_buffer" }
M.repeat_group {
  ["^"] = "enlarge_window",
  ["}"] = "enlarge_window_horizontally",
  ["{"] = "shrink_window_horizontally",
}
M.repeat_group {
  ["+"] = "text_scale_increase", ["="] = "text_scale_increase",
  ["-"] = "text_scale_decrease", ["0"] = "text_scale_reset",
}

local function offer_repeat(cmd)
  local keys = repeat_groups[cmd]
  if not keys or not vars.get("repeat_mode") then return end
  local minibuffer = package.loaded.minibuffer
  if minibuffer and minibuffer.active() then return end
  M.transient(keys)
  if echo.last == "" then
    local names = {}
    for key in pairs(keys) do names[#names + 1] = key end
    table.sort(names)
    echo.show("Repeat with " .. table.concat(names, ", "))
  end
end

local deferred = {}

function M.defer(fn) deferred[#deferred + 1] = fn end

M.dinged = false

function M.ding() M.dinged = true end

M.swallowed = false

function M.reset()
  pending = {}
  twin = nil
  local co = rks and rks.co or nil
  rks = nil
  deferred = {}
  end_transient()
  if co then commands.resume(co, nil, nil, nil) end
end

local function read(single, what)
  local co = commands.running()
  if not co then
    error("keymap." .. what .. ": must be called inside a command", 3)
  end
  end_transient()
  rks = { co = co, seq = {}, single = single }
  return coroutine.yield()
end

function M.read_key_sequence()
  local seq, binding, owner = read(false, "read_key_sequence")
  return seq, binding, owner
end

function M.read_key()
  local key = read(true, "read_key")
  return key
end

local function seq_with(base, key)
  local seq = { unpack(base) }
  seq[#seq + 1] = key
  return seq
end

local function rks_feed(key)
  local seq = rks.seq
  seq[#seq + 1] = key
  local node, owner = find(seq)
  if type(node) == "table" and not rks.single then
    echo.show(table.concat(seq, " ") .. "-")
    return
  end
  local co = rks.co
  local seq_str = table.concat(seq, " ")
  rks = nil
  commands.resume(co, seq_str, node, owner_name(owner))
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

local single_seq = { nil }

local function pending_with(key)
  if #pending == 0 then
    single_seq[1] = key
    return single_seq
  end
  local seq = { unpack(pending) }
  seq[#seq + 1] = key
  return seq
end

-- Consumes one key of the sequence: continues a prefix, runs a command, or reports it unbound.
local function feed(key)
  local was_pending = #pending > 0
  if not was_pending then leave_transient(key) end
  local seq = pending_with(key)
  local node, owner = find(seq)
  if type(node) == "table" then
    pending = seq == single_seq and { key } or seq
    record_lossage(key, nil)
    echo.show(table.concat(pending, " ") .. "-")
    return
  end
  if was_pending then pending = {} end
  if node ~= nil then
    if was_pending then echo.clear() end
    record_lossage(key, node)
    if owner.direct and type(node) == "function" then
      local ok, err = require("quit").call(node, key)
      if not ok then echo.error(tostring(err)) end
    else
      commands.run(node)
      if was_pending then offer_repeat(node) end
    end
  elseif not was_pending and owner.exclusive and owner.default then
    record_lossage(key, nil)
    owner.default(key)
  else
    record_lossage(key, nil)
    echo.show(table.concat(seq, " ") .. " is undefined")
    M.ding()
  end
end

-- keymap.capture(ev, key, char) -> taken: set by lua/terminal.lua, asked about every KEY and TEXT
-- event before the maps are, unless a prompt, a popup or a started key sequence is waiting for it.
-- char: the character a KEY event is going to send as TEXT, too.
M.capture = nil

local function captured(ev, key, ch)
  if not M.capture or rks or #pending > 0 then return false end
  for i = 1, #stack do
    if stack[i] ~= transient then return false end
  end
  if not M.capture(ev, key, ch) then return false end
  end_transient()
  return true
end

local function handle_key(ev, expect)
  local key = M.key_of(ev)
  local name = ffi.string(ev.key, ev.key_len)
  local mods = ev.mods
  local ch = char_of_key(name, mods)

  if ch and expect and expect.kind == "KEY"
      and (expect.ch:lower() == ch:lower() or band(mods, MOD_SHIFT) ~= 0) then
    M.swallowed = true
    return
  end

  if captured(ev, key, ch) then return end

  if rks then
    if key == "C-g" then
      local co = rks.co
      rks = nil
      echo.show("Quit")
      commands.resume(co, nil, nil, nil)
      return
    end
    if ch and band(mods, MOD_SUPER) == 0 and #rks.seq == 0 and not printable_bound(key) then
      return -- plain typing: wait for TEXT
    end
    if ch and #rks.seq > 0 and band(mods, MOD_SHIFT) ~= 0 and find(seq_with(rks.seq, key)) == nil then
      return -- shifted symbol: its TEXT event names the character
    end
    rks_feed(key)
    if ch then twin = { kind = "TEXT", ch = ch, any = band(mods, MOD_SHIFT) ~= 0 } end
    return
  end

  if key == "C-g" and #pending > 0 then
    pending = {}
    if type(commands.clear_prefix_arg) == "function" then
      commands.clear_prefix_arg()
    end
    record_lossage("C-g", nil)
    echo.show("Quit")
    return
  end

  if ch and band(mods, MOD_SUPER) == 0 and #pending == 0 and not printable_bound(key) then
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
    M.swallowed = true
    return
  end

  if captured(ev) then return end

  if rks then
    rks_feed(single and key_of_char(text) or text)
    if single then twin = { kind = "KEY", ch = text } end
    return
  end

  if #pending > 0 or (single and printable_bound(key_of_char(text))) then
    feed(single and key_of_char(text) or text)
    if single then twin = { kind = "KEY", ch = text } end
    return
  end

  end_transient()
  for i = #stack, 1, -1 do
    local m = stack[i]
    if m.text then
      m.text(text)
      return
    end
    if m.exclusive then return end
  end
  for _, m in ipairs(current_mode_maps() or {}) do
    if m.text then
      m.text(text)
      return
    end
  end
  record_lossage(text, "self_insert")
  commands.run("self_insert", text)
end

local last_mods = 0

function M.shift_held() return band(last_mods, MOD_SHIFT) ~= 0 end

-- A deferred job may dispatch events of its own; the keystroke de-duplication of the real
-- input around it is set aside meanwhile.
function M.with_saved_twin(fn)
  local saved_twin, saved_mods = twin, last_mods
  twin = nil
  local ok, err = pcall(fn)
  twin, last_mods = saved_twin, saved_mods
  if not ok then error(err, 0) end
end

local function run_deferred()
  local jobs = deferred
  deferred = {}
  M.with_saved_twin(function()
    for i = 1, #jobs do
      local ok, err = pcall(jobs[i])
      if not ok then echo.error(tostring(err)) end
    end
  end)
end

function M.handle(ev)
  local expect = twin
  twin = nil
  M.swallowed = false
  if ev.kind == core.EV.KEY then
    last_mods = ev.mods
    handle_key(ev, expect)
  elseif ev.kind == core.EV.TEXT then
    last_mods = 0
    handle_text(ev, expect)
  end
  if deferred[1] then run_deferred() end
end

return M
