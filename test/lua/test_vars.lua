local H = dofile("test/lua/helpers.lua")
local vars = require "vars"
local buffer = require "buffer"
local config = require "config"

-- define, info, source location
local calls = {}
vars.define("test_num", {
  default = 10,
  type = { number = { min = 0, max = 100 } },
  doc = "a test number",
  on_change = function(v, old) calls[#calls + 1] = tostring(old) .. "->" .. tostring(v) end,
})

local info = vars.info("test_num")
H.ok(info ~= nil, "info exists")
H.eq(info.name, "test_num")
H.eq(info.value, 10)
H.eq(info.default, 10)
H.eq(info.doc, "a test number")
H.eq(info.buffer_local, false)
H.ok(type(info.source_file) == "string" and info.source_file:find("test_vars.lua", 1, true), "source_file: " .. tostring(info.source_file))
H.ok(type(info.source_line) == "number" and info.source_line > 0, "source_line")

-- set valid & invalid (invalid leaves previous intact)
H.eq(vars.set("test_num", 25.5), true)
H.eq(vars.get("test_num"), 25.5)
H.eq(calls[#calls], "10->25.5")

local ok, err = vars.set("test_num", 150)
H.eq(ok, nil, "above max rejected")
H.ok(err ~= nil, "error returned")
H.eq(vars.get("test_num"), 25.5, "previous value kept")

ok, err = vars.set("test_num", -1)
H.eq(ok, nil, "below min rejected")
H.eq(vars.get("test_num"), 25.5)

ok, err = vars.set("test_num", "bad")
H.eq(ok, nil, "wrong type rejected")
H.eq(vars.get("test_num"), 25.5)

-- reset
H.eq(vars.reset("test_num"), true)
H.eq(vars.get("test_num"), 10)
H.eq(calls[#calls], "25.5->10")

-- boolean, integer, string, function, color, table, enum, nullable
vars.define("t_bool", { default = true, type = "boolean" })
H.eq(vars.set("t_bool", false), true)
H.eq(vars.set("t_bool", 1), nil)

vars.define("t_int", { default = 4, type = { integer = { min = 1, max = 10 } } })
H.eq(vars.set("t_int", 3.5), nil, "float rejected for integer")
H.eq(vars.set("t_int", 0), nil, "below min rejected for integer")
H.eq(vars.set("t_int", 11), nil, "above max rejected for integer")
H.eq(vars.set("t_int", 7), true)

vars.define("t_str", { default = "hi", type = "string" })
H.eq(vars.set("t_str", 42), nil)
H.eq(vars.set("t_str", "bye"), true)

vars.define("t_fn", { default = function() end, type = "function" })
H.eq(vars.set("t_fn", "nope"), nil)

vars.define("t_color", { default = 0x112233, type = "color" })
H.eq(vars.set("t_color", 0xFFFFFFFF), true)
H.eq(vars.set("t_color", -1), nil)
H.eq(vars.set("t_color", 0x100000000), nil)
H.eq(vars.set("t_color", 1.5), nil)

vars.define("t_table", { default = { a = 1 }, type = "table" })
H.eq(vars.set("t_table", "nope"), nil)
H.eq(vars.set("t_table", { b = 2 }), true)

vars.define("t_enum", { default = "a", type = { enum = { "a", "b", "c" } } })
H.eq(vars.set("t_enum", "b"), true)
H.eq(vars.set("t_enum", "d"), nil)

vars.define("t_nullable", { default = nil, type = { nullable = "string" } })
H.eq(vars.get("t_nullable"), nil)
H.eq(vars.set("t_nullable", "ok"), true)
H.eq(vars.set("t_nullable", nil), true)
H.eq(vars.set("t_nullable", 123), nil)

-- buffer_local
vars.define("t_local", { default = 2, type = { integer = { min = 1 } }, buffer_local = true })
local b1 = buffer.current()
local b2 = buffer.new("other")
H.eq(vars.get("t_local", b1), 2)
H.eq(vars.get("t_local", b2), 2)
H.eq(vars.set_local(b2, "t_local", 8), true)
H.eq(vars.get("t_local", b1), 2, "b1 unaffected")
H.eq(vars.get("t_local", b2), 8, "b2 has local")
H.eq(vars.set_local(b2, "t_local", 0), nil, "local validation enforced")
H.eq(vars.get("t_local", b2), 8, "b2 local preserved")

-- list is sorted
local list = vars.list()
H.ok(#list > 10, "list populated")
for i = 2, #list do
  H.ok(list[i - 1] < list[i], "list sorted: " .. list[i - 1] .. " < " .. list[i])
end

-- validate_all resets invalid values
vars.set_raw("t_int", "bad")
local errs = vars.validate_all()
H.eq(#errs, 1, "one validation error")
H.ok(errs[1]:find("t_int", 1, true), errs[1])
H.eq(vars.get("t_int"), 4, "reset to default")

-- config proxy allows float font_px > 0 and rejects <= 0
config.font_px = 18.5
config.apply()
H.eq(config.font_px, 18.5, "float font_px allowed")
config.font_px = 0
config.apply()
H.eq(config.font_px, 20, "font_px 0 reset to default")
config.font_px = -5
config.apply()
H.eq(config.font_px, 20, "negative font_px reset to default")
H.eq(config.keys, "cua", "Phase 1 default keys is cua")
