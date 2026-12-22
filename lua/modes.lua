-- modes: major and minor modes, auto-mode selection, mode keymaps, and mode-line string.
--
-- API
--   modes.define_major(name, spec)
--     spec = { label, keymap?, doc?, init?(buf), cleanup?(buf), auto_mode?, pairs?,
--              indent_open?, indent_close?, comment_start?, comment_end? }
--     auto_mode: optional array of Lua patterns matched against buf.path or buf.name.
--     pairs: opener -> closer map (a quote is its own closer), default vars electric_pairs.
--     indent_open / indent_close: arrays of Lua patterns that open / close one indentation
--     level (default: the brackets ([{ and )]}; empty arrays: no indentation rules).
--     comment_start / comment_end: comment delimiters (no comment_start: no comments).
--     If spec.keymap is omitted, an empty keymap.new() is created automatically.
--     Captures source_file and source_line via debug.getinfo(2, "Sl").
--   modes.define_minor(name, spec)
--     spec = { lighter?, keymap?, doc?, global?, on_enable?(buf), on_disable?(buf) }
--     Captures source_file and source_line via debug.getinfo(2, "Sl").
--   modes.get_major(name) -> spec|nil
--   modes.get_minor(name) -> spec|nil
--   modes.list_majors() -> string[]   sorted major mode names
--   modes.list_minors() -> string[]   sorted minor mode names
--   modes.set_major(buf, name) -> spec
--   modes.enable_minor(buf, name) -> bool
--   modes.disable_minor(buf, name) -> bool
--   modes.toggle_minor(buf, name) -> bool
--   modes.is_minor_enabled(buf, name) -> bool
--   modes.auto_mode(buf) -> name
--   modes.keymaps_for(buf) -> map[]   ordered { minor_maps..., major_map }, highest priority first
--   modes.mode_line(buf) -> string    e.g. "(Fundamental)" or "(Lua RO)"
--   modes.gen  bumped on every mode change; cheap change check for mode lines
local keymap = require "keymap"
local hooks = require "hooks"
local echo = require "echo"

local M = {}
M.gen = 0

local majors = {}
local major_order = {} -- registration order for auto_mode matching
local minors = {}
local global_minors = {}     -- activation order
local global_minor_set = {}  -- name -> true

local function capture_source()
  local info = debug.getinfo(3, "Sl")
  if not info then return nil, nil end
  return info.source and info.source:gsub("^@", "") or nil, info.currentline
end

local function safe_call(label, fn, buf)
  if type(fn) ~= "function" then return end
  local ok, err = pcall(fn, buf)
  if not ok then echo.error(label .. ": " .. tostring(err)) end
end

local function copy_spec(spec)
  local s = {}
  for k, v in pairs(spec) do s[k] = v end
  return s
end

function M.define_major(name, spec)
  if type(name) ~= "string" or name == "" then
    error("modes.define_major: name must be a non-empty string", 2)
  end
  if type(spec) ~= "table" then
    error("modes.define_major: spec must be a table", 2)
  end
  local s = copy_spec(spec)
  s.name = name
  s.label = s.label or name
  s.source_file, s.source_line = capture_source()
  if s.keymap == nil then
    s.keymap = keymap.new()
  end
  if s.keymap.name == nil then
    s.keymap.name = name
  end
  s.keymap.mode_owner = name
  if not majors[name] then
    major_order[#major_order + 1] = name
  end
  majors[name] = s
  M.gen = M.gen + 1
  return s
end

function M.define_minor(name, spec)
  if type(name) ~= "string" or name == "" then
    error("modes.define_minor: name must be a non-empty string", 2)
  end
  if type(spec) ~= "table" then
    error("modes.define_minor: spec must be a table", 2)
  end
  local s = copy_spec(spec)
  s.name = name
  s.source_file, s.source_line = capture_source()
  if s.keymap then
    if s.keymap.name == nil then
      s.keymap.name = name
    end
    s.keymap.mode_owner = name
  end
  minors[name] = s
  M.gen = M.gen + 1
  return s
end

function M.get_major(name) return majors[name] end
function M.get_minor(name) return minors[name] end

function M.list_majors()
  local out = {}
  for name in pairs(majors) do out[#out + 1] = name end
  table.sort(out)
  return out
end

function M.list_minors()
  local out = {}
  for name in pairs(minors) do out[#out + 1] = name end
  table.sort(out)
  return out
end

function M.set_major(buf, name)
  local spec = majors[name]
  if not spec then
    error("unknown major mode: " .. tostring(name), 2)
  end
  if not buf then
    error("modes.set_major: buffer required", 2)
  end
  local prev_name = buf.major_mode
  if prev_name and prev_name ~= name then
    local prev = majors[prev_name]
    if prev and prev.cleanup then
      safe_call("mode cleanup " .. prev_name, prev.cleanup, buf)
    end
  end
  buf.major_mode = name
  M.gen = M.gen + 1
  if spec.init then
    safe_call("mode init " .. name, spec.init, buf)
  end
  hooks.run(name .. "_hook", buf)
  return spec
end

local function find_in_list(list, name)
  if not list then return nil end
  for i = 1, #list do
    if list[i] == name then return i end
  end
  return nil
end

function M.is_minor_enabled(buf, name)
  local spec = minors[name]
  if not spec then return false end
  if spec.global then
    return global_minor_set[name] == true
  end
  if not buf or not buf.minor_modes then return false end
  return find_in_list(buf.minor_modes, name) ~= nil
end

function M.enable_minor(buf, name)
  local spec = minors[name]
  if not spec then
    error("unknown minor mode: " .. tostring(name), 2)
  end
  if spec.global then
    if global_minor_set[name] then return false end
    global_minor_set[name] = true
    global_minors[#global_minors + 1] = name
    M.gen = M.gen + 1
    if spec.on_enable then
      safe_call("minor mode enable " .. name, spec.on_enable, buf)
    end
    return true
  end
  if not buf then
    error("modes.enable_minor: buffer required", 2)
  end
  if not buf.minor_modes then buf.minor_modes = {} end
  if find_in_list(buf.minor_modes, name) then return false end
  buf.minor_modes[#buf.minor_modes + 1] = name
  M.gen = M.gen + 1
  if spec.on_enable then
    safe_call("minor mode enable " .. name, spec.on_enable, buf)
  end
  return true
end

function M.disable_minor(buf, name)
  local spec = minors[name]
  if not spec then
    error("unknown minor mode: " .. tostring(name), 2)
  end
  if spec.global then
    if not global_minor_set[name] then return false end
    global_minor_set[name] = nil
    local idx = find_in_list(global_minors, name)
    if idx then table.remove(global_minors, idx) end
    M.gen = M.gen + 1
    if spec.on_disable then
      safe_call("minor mode disable " .. name, spec.on_disable, buf)
    end
    return true
  end
  if not buf or not buf.minor_modes then return false end
  local idx = find_in_list(buf.minor_modes, name)
  if not idx then return false end
  table.remove(buf.minor_modes, idx)
  M.gen = M.gen + 1
  if spec.on_disable then
    safe_call("minor mode disable " .. name, spec.on_disable, buf)
  end
  return true
end

function M.toggle_minor(buf, name)
  if M.is_minor_enabled(buf, name) then
    M.disable_minor(buf, name)
    return false
  else
    M.enable_minor(buf, name)
    return true
  end
end

function M.auto_mode(buf)
  local target = buf and (buf.path or buf.name)
  local chosen = "fundamental-mode"
  if type(target) == "string" and target ~= "" then
    -- Reverse registration order so later/user-defined modes take precedence.
    for i = #major_order, 1, -1 do
      local name = major_order[i]
      local spec = majors[name]
      if spec and spec.auto_mode then
        for j = 1, #spec.auto_mode do
          if target:match(spec.auto_mode[j]) then
            chosen = name
            break
          end
        end
        if chosen ~= "fundamental-mode" then break end
      end
    end
  end
  M.set_major(buf, chosen)
  return chosen
end

local keymap_cache = setmetatable({}, { __mode = "k" }) -- buf -> { gen = n, maps = map[] }
local EMPTY_MAPS = {}

local function non_empty_map(map)
  return map ~= nil and type(map.keys) == "table" and next(map.keys) ~= nil
end

function M.keymaps_for(buf)
  if not buf then return EMPTY_MAPS end
  local cached = keymap_cache[buf]
  if cached and cached.gen == M.gen then
    return cached.maps
  end
  local maps = {}
  local seen = {}
  -- Buffer-local minor modes, most recently enabled first.
  if buf.minor_modes then
    for i = #buf.minor_modes, 1, -1 do
      local name = buf.minor_modes[i]
      local spec = minors[name]
      if spec and non_empty_map(spec.keymap) and not seen[spec.keymap] then
        seen[spec.keymap] = true
        maps[#maps + 1] = spec.keymap
      end
    end
  end
  -- Global minor modes, most recently enabled first.
  for i = #global_minors, 1, -1 do
    local name = global_minors[i]
    local spec = minors[name]
    if spec and non_empty_map(spec.keymap) and not seen[spec.keymap] then
      seen[spec.keymap] = true
      maps[#maps + 1] = spec.keymap
    end
  end
  -- Major mode map last (lowest among modes, above global).
  if buf.major_mode then
    local spec = majors[buf.major_mode]
    if spec and non_empty_map(spec.keymap) and not seen[spec.keymap] then
      seen[spec.keymap] = true
      maps[#maps + 1] = spec.keymap
    end
  end
  if cached then
    cached.gen = M.gen
    cached.maps = maps
  else
    keymap_cache[buf] = { gen = M.gen, maps = maps }
  end
  return maps
end

function M.mode_line(buf)
  local major = buf and buf.major_mode and majors[buf.major_mode]
  local parts = { major and major.label or "Fundamental" }
  local seen = {}
  local function append_lighter(name)
    if seen[name] then return end
    seen[name] = true
    local spec = minors[name]
    if spec and type(spec.lighter) == "string" and spec.lighter ~= "" then
      local l = spec.lighter
      if l:sub(1, 1) == " " then
        parts[#parts + 1] = l:sub(2)
      else
        parts[#parts + 1] = l
      end
    end
  end
  if buf and buf.minor_modes then
    for i = 1, #buf.minor_modes do
      append_lighter(buf.minor_modes[i])
    end
  end
  for i = 1, #global_minors do
    append_lighter(global_minors[i])
  end
  return "(" .. table.concat(parts, " ") .. ")"
end

-- Built-in starter major modes
M.define_major("fundamental-mode", { label = "Fundamental", doc = "Default major mode with no special behavior." })
M.define_major("text-mode", {
  label = "Text",
  auto_mode = { "%.txt$", "%.md$", "%.org$" },
  pairs = { ["("] = ")", ["["] = "]", ["{"] = "}", ['"'] = '"', ["`"] = "`" },
  indent_open = {},
  indent_close = {},
  doc = "Major mode for editing plain text and markup files.",
})
M.define_major("messages-mode", { label = "Messages", doc = "Major mode for the *Messages* buffer." })
local function keyword(word) return "%f[%w_]" .. word .. "%f[^%w_]" end

M.define_major("lua-mode", {
  label = "Lua",
  auto_mode = { "%.lua$" },
  pairs = { ["("] = ")", ["["] = "]", ["{"] = "}", ['"'] = '"', ["'"] = "'" },
  indent_open = {
    "[%(%[{]", keyword("then"), keyword("do"), keyword("function"), keyword("repeat"),
    keyword("else"),
  },
  indent_close = {
    "[%)%]}]", keyword("end"), keyword("until"), keyword("else"), keyword("elseif"),
  },
  comment_start = "--",
  doc = "Major mode for editing Lua source files.",
})
M.define_major("c3-mode", {
  label = "C3",
  auto_mode = { "%.c3$", "%.c3i$" },
  pairs = { ["("] = ")", ["["] = "]", ["{"] = "}", ['"'] = '"', ["'"] = "'", ["`"] = "`" },
  comment_start = "//",
  doc = "Major mode for editing C3 source files.",
})

hooks.add("buffer_opened", function(buf)
  if buf and not buf.major_mode then
    M.auto_mode(buf)
  end
end)

return M
