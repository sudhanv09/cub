-- vars: defcustom-style variable registry backing cub.config.
--
-- API
--   vars.define(name, spec)        spec = { default, type, doc, buffer_local, on_change, on_reset,
--                                  validate }
--                                  captures source_file and source_line from the caller.
--   vars.get(name, buf?)           returns buffer-local value if buffer_local and set on buf
--                                  (default buffer.current()), else global value.
--   vars.set(name, val)            validates; returns true or (nil, err). Leaves previous value
--                                  intact on failure. Calls on_change(val, old) if provided.
--   vars.set_raw(name, val)        stores val without validation (used by config proxy so
--                                  config.apply() can report and reset invalid user assignments).
--   vars.set_local(buf, name, val) validates and stores in buf.locals[name].
--   vars.reset(name)               restores default value (calling on_reset, else on_change).
--   vars.list()                    sorted array of variable names.
--   vars.info(name)                { name, value, default, type, doc, buffer_local,
--                                    source_file, source_line } or nil.
--   vars.validate_all()            validates current values, resets invalid ones to defaults,
--                                  and returns an array of error strings.
local M = {}

local registry = {}
local buffer_mod

local function get_buffer_mod()
  if not buffer_mod then
    local ok, mod = pcall(require, "buffer")
    if ok then buffer_mod = mod end
  end
  return buffer_mod
end

local function deep_copy(t)
  if type(t) ~= "table" then return t end
  local c = {}
  for k, v in pairs(t) do c[k] = deep_copy(v) end
  return c
end

local function is_finite_number(v)
  return type(v) == "number" and v == v and v ~= math.huge and v ~= -math.huge
end

local function is_integer(v)
  return is_finite_number(v) and v == math.floor(v)
end

local function check_type(val, spec)
  if spec == nil then return true end
  if type(spec) == "string" then
    if spec == "boolean" then
      return type(val) == "boolean", "expected boolean"
    elseif spec == "integer" then
      return is_integer(val), "expected integer"
    elseif spec == "number" then
      return is_finite_number(val), "expected number"
    elseif spec == "string" then
      return type(val) == "string", "expected string"
    elseif spec == "function" then
      return type(val) == "function", "expected function"
    elseif spec == "color" then
      return is_integer(val) and val >= 0 and val <= 0xFFFFFFFF, "expected color (0..0xFFFFFFFF)"
    elseif spec == "table" then
      return type(val) == "table", "expected table"
    else
      return false, "unknown type " .. spec
    end
  elseif type(spec) == "table" then
    if spec.nullable ~= nil then
      if val == nil then return true end
      return check_type(val, spec.nullable)
    elseif spec.enum ~= nil then
      for i = 1, #spec.enum do
        if val == spec.enum[i] then return true end
      end
      return false, "not a valid enum value"
    elseif spec.integer ~= nil then
      if not is_integer(val) then return false, "expected integer" end
      local b = spec.integer
      if b.min ~= nil and val < b.min then return false, "must be >= " .. tostring(b.min) end
      if b.max ~= nil and val > b.max then return false, "must be <= " .. tostring(b.max) end
      return true
    elseif spec.number ~= nil then
      if not is_finite_number(val) then return false, "expected number" end
      local b = spec.number
      if b.min ~= nil and val < b.min then return false, "must be >= " .. tostring(b.min) end
      if b.max ~= nil and val > b.max then return false, "must be <= " .. tostring(b.max) end
      return true
    end
  end
  return false, "invalid type spec"
end

local function validate_entry(entry, val)
  local ok, err = check_type(val, entry.type)
  if not ok then return nil, err end
  if entry.validate then
    local vok, verr = entry.validate(val)
    if not vok then return nil, verr or "validation failed" end
  end
  return true
end

function M.define(name, spec)
  if type(name) ~= "string" then
    error("vars.define: name must be a string", 2)
  end
  spec = spec or {}
  local dbg = debug.getinfo(2, "Sl")
  local default = deep_copy(spec.default)
  registry[name] = {
    name = name,
    default = default,
    value = deep_copy(default),
    type = spec.type,
    doc = spec.doc,
    buffer_local = spec.buffer_local and true or false,
    on_change = spec.on_change,
    on_reset = spec.on_reset,
    validate = spec.validate,
    source_file = dbg and dbg.source and dbg.source:gsub("^@", "") or nil,
    source_line = dbg and dbg.currentline or nil,
  }
end

function M.get(name, buf)
  local entry = registry[name]
  if not entry then return nil end
  if entry.buffer_local then
    local target = buf
    if target == nil then
      local bm = get_buffer_mod()
      if bm and bm.current then target = bm.current() end
    end
    if target and target.locals and target.locals[name] ~= nil then
      return target.locals[name]
    end
  end
  return entry.value
end

function M.set(name, val)
  local entry = registry[name]
  if not entry then return nil, "unknown variable: " .. tostring(name) end
  local ok, err = validate_entry(entry, val)
  if not ok then return nil, err end
  local old = entry.value
  entry.value = val
  if entry.on_change then entry.on_change(val, old) end
  return true
end

function M.set_raw(name, val)
  local entry = registry[name]
  if not entry then return nil, "unknown variable: " .. tostring(name) end
  entry.value = val
  return true
end

function M.set_local(buf, name, val)
  local entry = registry[name]
  if not entry then return nil, "unknown variable: " .. tostring(name) end
  if type(buf) ~= "table" then return nil, "invalid buffer" end
  local ok, err = validate_entry(entry, val)
  if not ok then return nil, err end
  if not buf.locals then buf.locals = {} end
  buf.locals[name] = val
  return true
end

function M.reset(name)
  local entry = registry[name]
  if not entry then return nil, "unknown variable: " .. tostring(name) end
  local old = entry.value
  entry.value = deep_copy(entry.default)
  if entry.on_reset then
    entry.on_reset()
  elseif entry.on_change then
    entry.on_change(entry.value, old)
  end
  return true
end

function M.list()
  local names = {}
  for name in pairs(registry) do names[#names + 1] = name end
  table.sort(names)
  return names
end

function M.exists(name)
  return registry[name] ~= nil
end

function M.info(name)
  local e = registry[name]
  if not e then return nil end
  return {
    name = e.name,
    value = e.value,
    default = e.default,
    type = e.type,
    doc = e.doc,
    buffer_local = e.buffer_local,
    source_file = e.source_file,
    source_line = e.source_line,
  }
end

function M.validate_all()
  local bad = {}
  local names = M.list()
  for i = 1, #names do
    local name = names[i]
    local entry = registry[name]
    local ok = validate_entry(entry, entry.value)
    if not ok then
      bad[#bad + 1] = name .. " = " .. tostring(entry.value) .. " is invalid"
      entry.value = deep_copy(entry.default)
    end
  end
  return bad
end

return M
