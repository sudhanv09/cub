-- cmd.eval: live Lua evaluation, result formatting and init reloading.
--
-- Commands (bound in keymap presets, not here)
--   eval_expression  M-:      prompt for Lua code and evaluate it
--   eval_last_sexp   C-x C-e  evaluate the active region, or the current line up to point
--   eval_region               evaluate the active region
--   eval_buffer               evaluate the whole current buffer
--   reload_init               re-run ~/.config/cub/init.lua through init.load_user and
--                             re-apply config
-- Code is tried as `return <code>` first, then as statements; the first return value(s) are
-- formatted on one line on the echo line and written in full to *Messages*. Zero return
-- values are shown as nil. Evaluation uses the normal global environment (`cub`, `require`,
-- ... are visible). Errors are caught and echoed as "eval:<line>: <message>" (the chunk name
-- is eval); the command itself still finishes normally.
-- reload_init installs no hooks of its own, so running it repeatedly does not duplicate
-- hooks added by cub. Hooks that the user's init file adds with cub.hook are appended on
-- every run (hooks.add never replaces an existing hook), so they pile up unless the init
-- file guards them itself.
-- M.format_value(value) is the human-readable value formatter shared with cmd.help.
local commands = require "commands"
local buffer = require "buffer"
local view = require "view"
local prompt = require "prompt"
local echo = require "echo"

local M = {}

local CHUNK = "=eval"

local function format_value(val, seen)
  local t = type(val)
  if t == "string" then
    return (string.format("%q", val):gsub("\\\n", "\\n"):gsub("\n", "\\n"))
  elseif t == "nil" or t == "boolean" or t == "number" then
    return tostring(val)
  elseif t == "table" then
    seen = seen or {}
    if seen[val] then return "{...}" end
    seen[val] = true
    local parts = {}
    local n = #val
    for i = 1, n do
      parts[#parts + 1] = format_value(val[i], seen)
    end
    for k, v in pairs(val) do
      if not (type(k) == "number" and k >= 1 and k <= n and k == math.floor(k)) then
        parts[#parts + 1] = tostring(k) .. " = " .. format_value(v, seen)
      end
    end
    seen[val] = nil
    return "{ " .. table.concat(parts, ", ") .. " }"
  else
    return "<" .. t .. ">"
  end
end

M.format_value = format_value

local function pack(...)
  return { n = select("#", ...), ... }
end

-- Compiles code as an expression first, then as a statement list.
local function compile(code)
  local fn, err = loadstring("return " .. code, CHUNK)
  if fn then return fn end
  local fn2, err2 = loadstring(code, CHUNK)
  if fn2 then return fn2 end
  return nil, err2 or err
end

-- Runs the compiled chunk; returns the packed results or nil, error message.
local function eval_code(code)
  local fn, cerr = compile(code)
  if not fn then return nil, cerr end
  local out
  local ok, err = xpcall(function() out = pack(fn()) end, function(e)
    local msg = type(e) == "string" and e or tostring(e)
    if msg:match("^eval:%d+:") then return msg end
    local tb = debug.traceback("", 2)
    local line = tb:match("eval:(%d+):")
    if line then return "eval:" .. line .. ": " .. msg end
    return msg
  end)
  if not ok then return nil, err end
  return out
end

local function format_results(results)
  if results.n == 0 then return "nil" end
  local parts = {}
  for i = 1, results.n do parts[i] = format_value(results[i]) end
  return table.concat(parts, ", ")
end

local function run(code)
  local results, err = eval_code(code)
  if not results then
    echo.error(err)
    return nil
  end
  local text = format_results(results)
  echo.show(text)
  return results
end

local function active_selection()
  local v = view.current()
  local s, e = v:selection()
  if not s then return nil end
  local buf = v.buf
  return buf:read(s, e - s)
end

local function line_before_point()
  local buf, v = buffer.current(), view.current()
  local pos = v:point()
  local start = buf:line_to_byte(buf:byte_to_line(pos))
  return buf:read(start, pos - start)
end

commands.define("eval_expression", function()
  local code = prompt.read("Eval")
  if code == nil then return end
  run(code)
end, "Prompt for a Lua expression and evaluate it")

commands.define("eval_last_sexp", function()
  local code = active_selection()
  if code == nil then code = line_before_point() end
  run(code)
end, "Evaluate the active region, or the Lua code before point on the current line")

commands.define("eval_region", function()
  local code = active_selection()
  if code == nil then
    echo.error("No active region")
    return
  end
  run(code)
end, "Evaluate the active region as Lua code")

commands.define("eval_buffer", function()
  local buf = buffer.current()
  local narrow = package.loaded.narrow
  if narrow and narrow.active and narrow.active(buf) then
    local lo, hi = narrow.bounds(buf)
    run(buf:read(lo, hi - lo))
  else
    run(buf:text())
  end
end, "Evaluate the whole current buffer (or narrowed region) as Lua code")

commands.define("reload_init", function()
  local init = require "init"
  local home = os.getenv("HOME")
  if home then
    init.load_user(home .. "/.config/cub/init.lua")
  else
    echo.error("reload_init: HOME is not set")
  end
  local config = require "config"
  local ok, err = pcall(config.apply)
  if not ok then echo.error("config: " .. tostring(err)) end
  require("themes").reread()
end, "Reload the user init file and theme files and re-apply configuration")

return M
