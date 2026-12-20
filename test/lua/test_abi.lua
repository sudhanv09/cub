-- ABI coverage: every function declared in core.lua's ffi.cdef is called here
-- with known arguments, so a cdef that drifts from src/api_*.c3 fails loudly.
local core = require "core"
local ffi = core.ffi
local C = core.C

local function eq(a, b, msg)
  if a ~= b then error((msg or "mismatch") .. ": got " .. tostring(a) .. ", want " .. tostring(b), 2) end
end
local function n(x) return tonumber(x) end

eq(ffi.sizeof("CubEvent"), 80, "CubEvent size")
eq(ffi.sizeof("CubViewState"), 40, "CubViewState size")
eq(ffi.sizeof("CubStat"), 32, "CubStat size")
eq(ffi.sizeof("CubUiConfig"), 22 * 4, "CubUiConfig size")

local tmp = "build/abi_test_tmp"
os.execute("rm -rf " .. tmp .. " && mkdir -p " .. tmp)

local b, view
local text = "alpha\n\tbéta\ngamma"

local checks = {
  cub_buf_new = function()
    b = n(C.cub_buf_new())
    assert(b > 0)
  end,
  cub_buf_insert = function()
    eq(C.cub_buf_insert(b, 0, text, #text), 0)
    eq(C.cub_buf_insert(b, 999, "x", 1), -2, "insert past end")
  end,
  cub_buf_len = function() eq(n(C.cub_buf_len(b)), #text) end,
  cub_buf_line_count = function() eq(n(C.cub_buf_line_count(b)), 3) end,
  cub_buf_line_to_byte = function() eq(n(C.cub_buf_line_to_byte(b, 1)), 6) end,
  cub_buf_byte_to_line = function() eq(n(C.cub_buf_byte_to_line(b, 7)), 1) end,
  cub_buf_char_index = function() eq(n(C.cub_buf_char_index(b, 12)), 11, "é counts once") end,
  cub_buf_char_to_byte = function() eq(n(C.cub_buf_char_to_byte(b, 11)), 12) end,
  cub_buf_next_char = function() eq(n(C.cub_buf_next_char(b, 8)), 10, "step over é") end,
  cub_buf_prev_char = function() eq(n(C.cub_buf_prev_char(b, 10)), 8) end,
  cub_buf_read = function()
    local out = ffi.new("char[8]")
    eq(n(C.cub_buf_read(b, 0, 5, out)), 5)
    eq(ffi.string(out, 5), "alpha")
  end,
  cub_buf_find = function()
    eq(n(C.cub_buf_find(b, "GAMMA", 5, 0, 2)), 13, "case fold")
    eq(n(C.cub_buf_find(b, "a", 1, 13, 1)), 11, "backward: last a before 13")
    eq(n(C.cub_buf_find(b, "zzz", 3, 0, 0)), -4)
  end,
  cub_buf_delete = function()
    eq(C.cub_buf_delete(b, 0, 6), 0)
    eq(n(C.cub_buf_len(b)), #text - 6)
    eq(C.cub_buf_delete(b, 5, 2), -2, "inverted range")
  end,
  cub_file_write = function()
    local p = tmp .. "/f.txt"
    eq(C.cub_file_write(b, p, #p, -1), 0)
    eq(C.cub_file_write(b, p, #p, 0x1000), -7, "mode out of range")
    local q = tmp .. "/private.txt"
    eq(C.cub_file_write(b, q, #q, tonumber("600", 8)), 0)
    eq(bit.band(core.file.stat(q).mode, tonumber("777", 8)), tonumber("600", 8), "mode set")
    os.remove(q)
  end,
  cub_file_load = function()
    local p = tmp .. "/f.txt"
    local b2 = n(C.cub_buf_new())
    eq(C.cub_file_load(b2, p, #p), 0)
    eq(n(C.cub_buf_len(b2)), #text - 6)
    eq(C.cub_file_load(b2, tmp .. "/missing", #tmp + 8), -4)
    eq(C.cub_file_load(b2, tmp, #tmp), -5)
    eq(C.cub_buf_free(b2), 0)
  end,
  cub_file_stat = function()
    local st = ffi.new("CubStat")
    local p = tmp .. "/f.txt"
    eq(C.cub_file_stat(p, #p, st), 0)
    eq(st.exists, 1)
    eq(st.is_dir, 0)
    eq(n(st.size), #text - 6)
    assert(st.mtime_ns > 0)
  end,
  cub_dir_list = function()
    os.execute("mkdir -p " .. tmp .. "/sub")
    eq(n(C.cub_dir_list(tmp, #tmp, nil, 0)), #"f.txt\nsub/", "size query")
    local out = ffi.new("char[64]")
    local len = n(C.cub_dir_list(tmp, #tmp, out, 64))
    eq(ffi.string(out, len), "f.txt\nsub/")
  end,
  cub_file_remove = function()
    local p = tmp .. "/f.txt"
    eq(C.cub_file_remove(p, #p), 0)
    eq(C.cub_file_remove(p, #p), -4)
  end,
  cub_sys_now_ms = function() assert(C.cub_sys_now_ms() > 0) end,
  cub_sys_set_timer = function() C.cub_sys_set_timer(0) end,
  cub_sys_set_title = function() eq(C.cub_sys_set_title("t", 1), 0) end,
  cub_sys_headless = function() eq(C.cub_sys_headless(), 1) end,
  cub_clip_set = function() eq(C.cub_clip_set("clip", 4), 0) end,
  cub_clip_get = function()
    local out = ffi.new("char[8]")
    eq(n(C.cub_clip_get(out, 8)), 4)
    eq(ffi.string(out, 4), "clip")
  end,
  cub_ui_set_font = function()
    eq(C.cub_ui_set_font("/no/such/font.otf", 17, 20), -6)
  end,
  cub_ui_set_config = function()
    core.ui.set_config({ line_numbers = "none", tab_width = 4 })
  end,
  cub_view_new = function()
    view = n(C.cub_view_new(b))
    assert(view > 0)
    eq(n(C.cub_view_new(99999)), -1, "bad buffer")
  end,
  cub_view_set = function()
    local st = ffi.new("CubViewState")
    st.buf = b
    st.point = 7
    eq(C.cub_view_set(view, st), 0)
    st.point = 10 ^ 6
    eq(C.cub_view_set(view, st), -2, "point past end")
    st.point = 7
    eq(C.cub_view_set(view, st), 0)
  end,
  cub_view_visible_lines = function() assert(C.cub_view_visible_lines(view) > 0) end,
  cub_view_text_width = function() assert(C.cub_view_text_width(view) > 0) end,
  cub_view_point_x = function()
    -- Point 7 is just after the tab that starts line 1; tab_width 4, 10 px cells headless.
    eq(C.cub_view_point_x(view), 40)
  end,
  cub_view_pos_at = function()
    local p = n(C.cub_view_pos_at(view, 0, 0))
    assert(p >= 0 and p <= n(C.cub_buf_len(b)))
  end,
  cub_view_set_highlights = function()
    local r = ffi.new("int64_t[2]", { 0, 3 })
    eq(C.cub_view_set_highlights(view, r, 1), 0)
    eq(C.cub_view_set_highlights(view, nil, 0), 0)
  end,
  cub_ui_set_echo = function() eq(C.cub_ui_set_echo("hi", 2, 0), 0) end,
  cub_ui_set_mode_line = function() eq(C.cub_ui_set_mode_line("l", 1, "r", 1), 0) end,
  cub_ui_redraw = function() C.cub_ui_redraw() end,
  cub_buf_free = function()
    eq(C.cub_buf_free(b), 0)
    eq(C.cub_buf_free(b), -1, "double free")
  end,
  cub_sys_quit = function() C.cub_sys_quit() end,
}

-- Run in declaration order; every declared function must have a check.
local order = core.cdef_functions()
local seen = {}
for _, name in ipairs(order) do
  local f = checks[name]
  if not f then error("no ABI check for " .. name) end
  seen[name] = true
end
for name in pairs(checks) do
  if not seen[name] then error("check for undeclared function " .. name) end
end

-- Dependency order differs from declaration order: run the setup first.
local run_order = {
  "cub_buf_new", "cub_buf_insert", "cub_buf_len", "cub_buf_line_count", "cub_buf_line_to_byte",
  "cub_buf_byte_to_line", "cub_buf_char_index", "cub_buf_char_to_byte", "cub_buf_next_char",
  "cub_buf_prev_char", "cub_buf_read", "cub_buf_find",
  "cub_ui_set_font", "cub_ui_set_config", "cub_view_new", "cub_view_set", "cub_view_visible_lines",
  "cub_view_text_width", "cub_view_point_x", "cub_view_pos_at", "cub_view_set_highlights",
  "cub_ui_set_echo", "cub_ui_set_mode_line", "cub_ui_redraw",
  "cub_buf_delete", "cub_file_write", "cub_file_load", "cub_file_stat", "cub_dir_list",
  "cub_file_remove", "cub_sys_now_ms", "cub_sys_set_timer", "cub_sys_set_title", "cub_sys_headless",
  "cub_clip_set", "cub_clip_get", "cub_buf_free", "cub_sys_quit",
}
eq(#run_order, #order, "run order covers every declared function")
for _, name in ipairs(run_order) do checks[name]() end

os.execute("rm -rf " .. tmp)

-- S10: copy_out regrows until the data fits even when it grows between calls
do
  local ffi = core.ffi
  local calls, sizes = 0, { 10000, 30000, 100000, 100000 }
  local s, err = core.copy_out(function(out, cap)
    calls = calls + 1
    local n = sizes[calls]
    ffi.fill(out, math.min(n, cap), 65)
    return n
  end)
  assert(s and #s == 100000 and calls == 4, "copy_out grew: " .. tostring(err) .. " calls=" .. calls)
end
