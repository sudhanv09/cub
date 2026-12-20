-- keymap: key notation, keymap tables and the keymap stack.
-- SKELETON (wave 2, slice "loop"): replace the implementation, keep the API.
--
-- Key notation: modifiers in the order C- (Ctrl), M- (Alt), S- (Shift), s- (Super),
-- then the key name from the ABI ("a", "enter", "f5", "[" ...). Sequences are
-- space-separated: "C-x C-s".
--
-- API
--   keymap.new() -> map
--   keymap.bind(map, keys, cmd)        cmd = command name (string) or function; multi-key
--                                       sequences create nested prefix maps
--   keymap.unbind(map, keys)
--   keymap.global                      the default map
--   keymap.push(map) / keymap.pop(map) overlay maps searched before the global map
--     map.text = function(text)        handles TEXT events while this map is on top
--     map.exclusive = true             lookup stops at this map (prompts)
--     map.default = function(key)      called for unbound keys of an exclusive map
--   keymap.key_of(ev) -> string|nil    CubEvent* -> "C-S-x" (nil for non-KEY events)
--   keymap.lookup(keys) -> cmd|map|nil looks up a sequence through the stack
--   keymap.handle(ev)                  routes one KEY or TEXT event: prefix state is kept
--                                       between events, "C-g" cancels a pending prefix,
--                                       unbound TEXT runs the "self_insert" command with the text
local core = require "core"
local ffi = core.ffi

local M = {}

function M.new() return {} end
M.global = M.new()

function M.bind(map, keys, cmd) map[keys] = cmd end
function M.unbind(map, keys) map[keys] = nil end
function M.push(map) end
function M.pop(map) end

function M.key_of(ev)
  if ev.kind ~= core.EV.KEY then return nil end
  return ffi.string(ev.key, ev.key_len)
end

function M.lookup(keys) return M.global[keys] end

function M.handle(ev)
  local commands = require "commands"
  if ev.kind == core.EV.TEXT then
    commands.run("self_insert", ffi.string(ev.text, ev.text_len))
    return
  end
  local cmd = M.lookup(M.key_of(ev))
  if cmd then commands.run(cmd) end
end

return M
