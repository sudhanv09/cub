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
eq(ffi.sizeof("CubViewState"), 80, "CubViewState size")
eq(ffi.sizeof("CubFoldRange"), 16, "CubFoldRange size")
eq(ffi.sizeof("CubScrollAnchor"), 24, "CubScrollAnchor size")
eq(ffi.sizeof("CubVisibleRange"), 40, "CubVisibleRange size")
eq(ffi.sizeof("CubLstat"), 40, "CubLstat size")
eq(ffi.sizeof("CubStat"), 56, "CubStat size")
eq(ffi.sizeof("CubUiConfig"), 23 * 4, "CubUiConfig size")
eq(ffi.sizeof("CubChange"), 48, "CubChange size")
eq(ffi.sizeof("CubUiMetrics"), 24, "CubUiMetrics size")
eq(ffi.sizeof("CubViewRect"), 20, "CubViewRect size")
eq(ffi.sizeof("CubFace"), 24, "CubFace size")
eq(ffi.sizeof("CubFamily"), 32, "CubFamily size")
eq(ffi.sizeof("CubSpan"), 24, "CubSpan size")
eq(ffi.sizeof("CubInline"), 32, "CubInline size")
eq(ffi.sizeof("CubLineMark"), 16, "CubLineMark size")
eq(ffi.sizeof("CubTermInfo"), 40, "CubTermInfo size")
eq(ffi.sizeof("CubTermText"), 56, "CubTermText size")
eq(ffi.offsetof("CubLineMark", "line"), 0)
eq(ffi.offsetof("CubLineMark", "face"), 8)
eq(ffi.offsetof("CubInline", "text"), 8)
eq(ffi.offsetof("CubInline", "len"), 16)
eq(ffi.offsetof("CubInline", "face"), 24)
eq(ffi.offsetof("CubInline", "kind"), 28)
eq(ffi.sizeof("CubWindowInfo"), 28, "CubWindowInfo size")
eq(ffi.sizeof("CubKeyResult"), 48, "CubKeyResult size")

local tmp = "build/abi_test_tmp"
local proc_h
os.execute("rm -rf " .. tmp .. " && mkdir -p " .. tmp)

local b, view, watch
local term, term_buf, term_view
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
  cub_buf_column = function()
    eq(n(C.cub_buf_column(b, 8, 4)), 5, "tab to 4, then b")
    eq(n(C.cub_buf_column(b, 8, 2)), 3, "width 2 tab")
  end,
  cub_buf_at_column = function()
    eq(n(C.cub_buf_at_column(b, 1, 4, 4)), 7)
    eq(n(C.cub_buf_at_column(b, 1, 9, 4)), 12, "past the line end")
  end,
  cub_buf_cluster_count = function() eq(n(C.cub_buf_cluster_count(b, 6, 12)), 5) end,
  cub_buf_cluster_start = function() eq(n(C.cub_buf_cluster_start(b, 9)), 8) end,
  cub_text_width = function()
    eq(n(C.cub_text_width("a\tb", 3, 4)), 5)
    eq(n(C.cub_text_width("\230\177\137\229\173\151", 6, 4)), 4, "CJK two cells each")
    eq(n(C.cub_text_width("e\204\129x", 4, 4)), 2, "combining mark takes no cell")
  end,
  cub_text_fit = function()
    eq(n(C.cub_text_fit("a\tb", 3, 4, 4)), 2, "a and the tab to column 4 fit")
    eq(n(C.cub_text_fit("a\tb", 3, 3, 4)), 1, "tab would exceed 3")
    eq(n(C.cub_text_fit("\230\177\137\229\173\151a", 7, 4, 4)), 6)
    eq(n(C.cub_text_fit("\230\177\137\229\173\151a", 7, 3, 4)), 3, "never splits a wide char")
  end,
  cub_text_clusters = function()
    eq(n(C.cub_text_clusters("e\204\129x", 4)), 2)
    eq(n(C.cub_text_clusters("\240\159\145\168\226\128\141\240\159\145\169\226\128\141\240\159\145\167\226\128\141\240\159\145\166", 25)), 1, "ZWJ family")
    eq(n(C.cub_text_clusters("", 0)), 0)
  end,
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
  cub_buf_find_range = function()
    eq(n(C.cub_buf_find_range(b, "GAMMA", 5, 0, 18, 2)), 13, "range case fold")
    eq(n(C.cub_buf_find_range(b, "GAMMA", 5, 0, 17, 2)), -4, "range excludes match crossing hi")
    eq(n(C.cub_buf_find_range(b, "a", 1, 5, 13, 1)), 11, "range backward")
    eq(n(C.cub_buf_find_range(b, "alpha", 5, 1, 10, 0)), -4, "range excludes match before lo")
  end,
  cub_buf_delete = function()
    eq(C.cub_buf_delete(b, 0, 6), 0)
    eq(n(C.cub_buf_len(b)), #text - 6)
    eq(C.cub_buf_delete(b, 5, 2), -2, "inverted range")
  end,
  cub_buf_crlf = function()
    eq(C.cub_buf_crlf(b), 0)
    eq(C.cub_buf_crlf(99999), -1)
  end,
  cub_buf_set_crlf = function()
    local c = C.cub_buf_new()
    eq(C.cub_buf_set_crlf(c, 1), 0)
    eq(C.cub_buf_crlf(c), 1)
    eq(C.cub_buf_set_crlf(99999, 1), -1)
    eq(C.cub_buf_free(c), 0)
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
    assert(st.ctime_ns > 0 and st.ino > 0)
  end,
  cub_dir_list = function()
    os.execute("mkdir -p " .. tmp .. "/sub")
    eq(n(C.cub_dir_list(tmp, #tmp, nil, 0)), #"f.txt\0sub/", "size query")
    local out = ffi.new("char[64]")
    local len = n(C.cub_dir_list(tmp, #tmp, out, 64))
    eq(ffi.string(out, len), "f.txt\0sub/")
  end,
  cub_file_lstat = function()
    local st = ffi.new("CubLstat")
    local p = tmp .. "/lstat_file"
    local f = assert(io.open(p, "wb"))
    f:write("abc")
    f:close()
    eq(C.cub_file_lstat(p, #p, st), 0)
    eq(st.type, 1)
    eq(n(st.size), 3)
    assert(st.mode > 0 and st.nlink >= 1)
    assert(st.mtime_ns > 0)
    eq(st.target_is_dir, 0)
    os.remove(p)
    local missing = tmp .. "/nope_lstat"
    eq(C.cub_file_lstat(missing, #missing, st), -4)
    local dir = tmp .. "/lstat_dir"
    os.execute("mkdir -p " .. dir)
    local l1 = tmp .. "/lstat_link"
    local l2 = tmp .. "/lstat_dangle"
    os.remove(l1)
    os.remove(l2)
    eq(C.cub_file_symlink("lstat_dir", 9, l1, #l1), 0)
    local t2 = tmp .. "/no_such_target"
    eq(C.cub_file_symlink(t2, #t2, l2, #l2), 0)
    eq(C.cub_file_lstat(l1, #l1, st), 0)
    eq(st.type, 3)
    eq(st.target_is_dir, 1)
    eq(C.cub_file_lstat(l2, #l2, st), 0)
    eq(st.type, 3)
    eq(st.target_is_dir, -1)
  end,
  cub_file_readlink = function()
    local dir = "lstat_dir"
    local l1 = tmp .. "/lstat_link"
    local out = ffi.new("char[128]")
    eq(n(C.cub_file_readlink(l1, #l1, out, 128)), #dir)
    eq(ffi.string(out, #dir), dir)
    local small = ffi.new("char[4]")
    ffi.fill(small, 4, 90)
    eq(n(C.cub_file_readlink(l1, #l1, small, 4)), #dir)
    eq(small[0], 90)
    local missing = tmp .. "/nope_link"
    eq(n(C.cub_file_readlink(missing, #missing, out, 128)), -4)
  end,
  cub_file_rename = function()
    local src = tmp .. "/ren_src"
    local dst = tmp .. "/ren_dst"
    local f = assert(io.open(src, "wb"))
    f:write("r")
    f:close()
    os.remove(dst)
    eq(C.cub_file_rename(src, #src, dst, #dst), 0)
    eq(C.cub_file_rename(src, #src, dst, #dst), -4)
    local other = tmp .. "/ren_other"
    local g = assert(io.open(other, "wb"))
    g:write("o")
    g:close()
    eq(C.cub_file_rename(other, #other, dst, #dst), -8)
    os.remove(other)
    os.remove(dst)
  end,
  cub_file_copy = function()
    local src = tmp .. "/cp_src"
    local dst = tmp .. "/cp_dst"
    local f = assert(io.open(src, "wb"))
    f:write("copy me")
    f:close()
    os.execute("chmod 600 " .. src)
    os.remove(dst)
    eq(C.cub_file_copy(src, #src, dst, #dst), 0)
    local st = core.file.stat(dst)
    eq(bit.band(st.mode, tonumber("777", 8)), tonumber("600", 8), "mode kept")
    local g = assert(io.open(dst, "rb"))
    eq(g:read("*a"), "copy me")
    g:close()
    eq(C.cub_file_copy(src, #src, dst, #dst), -8)
    local missing = tmp .. "/cp_missing"
    eq(C.cub_file_copy(missing, #missing, dst, #dst), -4)
    eq(C.cub_file_copy(tmp, #tmp, tmp .. "/cp_dir", #(tmp .. "/cp_dir")), -7)
    os.remove(src)
    os.remove(dst)
  end,
  cub_dir_create = function()
    local d = tmp .. "/newdir"
    os.execute("rmdir " .. d .. " 2>/dev/null")
    eq(C.cub_dir_create(d, #d, tonumber("755", 8)), 0)
    eq(C.cub_dir_create(d, #d, tonumber("755", 8)), -8)
    local nested = tmp .. "/newdir/a/b"
    eq(C.cub_dir_create(nested, #nested, tonumber("755", 8)), -4)
    eq(C.cub_dir_create(d, #d, -1), -7)
    eq(C.cub_dir_remove(d, #d), 0)
  end,
  cub_dir_remove = function()
    local d = tmp .. "/rmdir_me"
    os.execute("rm -rf " .. d)
    eq(C.cub_dir_create(d, #d, tonumber("755", 8)), 0)
    eq(C.cub_dir_remove(d, #d), 0)
    eq(C.cub_dir_remove(d, #d), -4)
    eq(C.cub_dir_create(d, #d, tonumber("755", 8)), 0)
    local f = assert(io.open(d .. "/x", "wb"))
    f:close()
    eq(C.cub_dir_remove(d, #d), -9)
    os.remove(d .. "/x")
    eq(C.cub_dir_remove(d, #d), 0)
  end,
  cub_file_chmod = function()
    local p = tmp .. "/chmod_me"
    local f = assert(io.open(p, "wb"))
    f:close()
    eq(C.cub_file_chmod(p, #p, tonumber("640", 8)), 0)
    eq(core.file.stat(p).mode, tonumber("640", 8))
    eq(C.cub_file_chmod(p, #p, -1), -7)
    local missing = tmp .. "/chmod_missing"
    eq(C.cub_file_chmod(missing, #missing, tonumber("600", 8)), -4)
    os.remove(p)
  end,
  cub_file_symlink = function()
    local link = tmp .. "/sym_abi"
    os.remove(link)
    eq(C.cub_file_symlink("target_xyz", 10, link, #link), 0)
    eq(C.cub_file_symlink("target_xyz", 10, link, #link), -8)
    local missing = tmp .. "/no_dir/sym"
    eq(C.cub_file_symlink("t", 1, missing, #missing), -4)
    os.remove(link)
  end,
  cub_file_touch = function()
    local p = tmp .. "/touched"
    os.remove(p)
    eq(C.cub_file_touch(p, #p), 0)
    local st = core.file.lstat(p)
    eq(st.type, "file")
    eq(st.size, 0)
    eq(C.cub_file_touch(p, #p), 0)
    local missing = tmp .. "/no_dir/touched"
    eq(C.cub_file_touch(missing, #missing), -4)
    os.remove(p)
  end,
  cub_user_name = function()
    local st = core.file.lstat(tmp .. "/lstat_dir")
    local out = ffi.new("char[64]")
    local len = n(C.cub_user_name(st.uid, out, 64))
    assert(len >= 1 and #ffi.string(out, len) == len)
    local small = ffi.new("char[2]")
    eq(n(C.cub_user_name(st.uid, small, 2)), len)
    eq(n(C.cub_user_name(2147483647, out, 64)), -4)
  end,
  cub_group_name = function()
    local st = core.file.lstat(tmp .. "/lstat_dir")
    local out = ffi.new("char[64]")
    local len = n(C.cub_group_name(st.gid, out, 64))
    assert(len >= 1 and #ffi.string(out, len) == len)
    local small = ffi.new("char[2]")
    eq(n(C.cub_group_name(st.gid, small, 2)), len)
    eq(n(C.cub_group_name(2147483647, out, 64)), -4)
  end,
  cub_file_hash = function()
    local p = tmp .. "/hash_file"
    local function hash(text)
      local f = assert(io.open(p, "wb"))
      f:write(text)
      f:close()
      local out = ffi.new("int64_t[1]")
      eq(C.cub_file_hash(p, #p, out), 0)
      return out[0]
    end
    local long = string.rep("x", 70000)
    assert(hash("abc") == hash("abc"))
    assert(hash("abc") ~= hash("abd"))
    assert(hash("abc") ~= hash("abc\0"))
    assert(hash(long .. "a") ~= hash(long .. "b"))
    assert(C.cub_file_hash(tmp, #tmp, ffi.new("int64_t[1]")) ~= 0)
  end,
  cub_file_writable = function()
    local missing = tmp .. "/no-such-file"
    eq(C.cub_file_writable(tmp, #tmp), 1)
    eq(C.cub_file_writable(missing, #missing), 0)
  end,
  cub_file_realpath = function()
    local out = ffi.new("char[4096]")
    local name = tmp .. "/./no-such-file"
    local len = tonumber(C.cub_file_realpath(name, #name, out, 4096))
    assert(ffi.string(out, len):match("/abi_test_tmp/no%-such%-file$"))
    eq(tonumber(C.cub_file_realpath(name, #name, out, 1)), len, "too small a buffer")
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
  cub_lua_source = function()
    local size = ffi.new("int64_t[1]")
    local data = C.cub_lua_source("core", 4, size)
    eq(ffi.string(data, 7), "-- core")
    eq(n(size[0]) > 1000, true)
    eq(C.cub_lua_source("no.such", 7, size) == nil, true)
  end,
  cub_clip_set = function() eq(C.cub_clip_set("clip", 4), 0) end,
  cub_clip_get = function()
    local out = ffi.new("char[8]")
    eq(n(C.cub_clip_get(out, 8)), 4)
    eq(ffi.string(out, 4), "clip")
  end,
  cub_primary_set = function() eq(C.cub_primary_set("prim", 4), 0) end,
  cub_primary_get = function()
    local out = ffi.new("char[8]")
    eq(n(C.cub_primary_get(out, 8)), 4)
    eq(ffi.string(out, 4), "prim")
    eq(n(C.cub_clip_get(out, 8)), 4)
    eq(ffi.string(out, 4), "clip", "the clipboard is separate")
  end,
  cub_sys_set_pointer = function()
    eq(C.cub_sys_set_pointer(core.POINTER.RESIZE_V), 0)
    eq(C.cub_sys_set_pointer(99), -7)
  end,
  cub_buf_position = function()
    local out = ffi.new("int64_t[2]")
    eq(C.cub_buf_position(b, 10, 0, out), 0)
    eq(n(out[0]), 1)
    eq(n(out[1]), 3, "tab, b, é")
    eq(C.cub_buf_position(b, 10, 1, out), 0)
    eq(n(out[1]), 4, "bytes")
    eq(C.cub_buf_position(b, 10, 0, nil), -7)
    eq(C.cub_buf_position(99999, 0, 0, out), -1)
  end,
  cub_buf_offset = function()
    eq(n(C.cub_buf_offset(b, 1, 3, 0)), 10)
    eq(n(C.cub_buf_offset(b, 1, 3, 1)), 8, "inside é")
    eq(n(C.cub_buf_offset(b, 9, 0, 0)), #text)
    eq(n(C.cub_buf_offset(99999, 0, 0, 0)), -1)
  end,
  cub_watch_new = function()
    watch = n(C.cub_watch_new(b, 0))
    assert(watch > 0)
    eq(n(C.cub_watch_new(99999, 0)), -1)
  end,
  cub_watch_take = function()
    local changes, out = ffi.new("CubChange*[1]"), ffi.new("char*[1]")
    eq(C.cub_buf_insert(b, 10, "zz", 2), 0)
    eq(n(C.cub_watch_take(b, watch, changes, out)), 1)
    local c = changes[0][0]
    eq(n(c.start_line), 1)
    eq(n(c.start_char), 3)
    eq(n(c.end_line), 1)
    eq(n(c.end_char), 3)
    eq(ffi.string(out[0] + c.text_off, c.text_len), "zz")
    eq(C.cub_buf_delete(b, 10, 12), 0)
    eq(n(C.cub_watch_take(b, watch, nil, out)), -7)
    eq(n(C.cub_watch_take(b, watch + 100, changes, out)), -4)
    eq(n(C.cub_watch_take(b, watch, changes, out)), 1)
    eq(n(changes[0][0].end_char), 5)
  end,
  cub_watch_free = function()
    eq(C.cub_watch_free(b, watch), 0)
    eq(C.cub_watch_free(b, watch), -4)
  end,
  cub_view_scrollbar = function()
    local out = ffi.new("int[6]")
    eq(C.cub_view_scrollbar(view, out), 0, "three lines fit")
    eq(C.cub_view_scrollbar(view, nil), -7)
    eq(C.cub_view_scrollbar(99999, out), -1)
  end,
  cub_font_load = function()
    eq(n(C.cub_font_load("/no/such/font.otf", 17, 0)), -6)
    eq(n(C.cub_font_load(nil, 5, 0)), -7)
  end,
  cub_font_free = function() eq(C.cub_font_free(99999), -1) end,
  cub_family_set = function()
    local f = ffi.new("CubFamily")
    eq(C.cub_family_set(1, f), -7, "a regular font is required")
    f.regular = 99999
    eq(C.cub_family_set(1, f), -1, "stale font")
    eq(C.cub_family_set(0, f), -7, "family 0 means the default")
    eq(C.cub_family_set(32, f), -7)
  end,
  cub_family_set_fallbacks = function()
    eq(C.cub_family_set_fallbacks(1, "/no/such/font.ttf", 17), 0, "files are loaded on demand")
    eq(C.cub_family_set_fallbacks(1, nil, 0), 0)
    eq(C.cub_family_set_fallbacks(32, nil, 0), -7)
  end,
  cub_ui_set_font_size = function()
    eq(C.cub_ui_set_font_size(20), 0)
    eq(C.cub_ui_set_font_size(0), -7)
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
    st.tab_width = -1
    eq(C.cub_view_set(view, st), -7, "negative tab_width")
    st.tab_width = 8
    eq(C.cub_view_set(view, st), 0, "per-view tab_width override")
    st.tab_width = 0
    eq(C.cub_view_set(view, st), 0)
    st.point = 10 ^ 6
    eq(C.cub_view_set(view, st), -2, "point past end")
    st.point = 7
    st.tab_width = -1
    eq(C.cub_view_set(view, st), -7, "negative tab_width")
    st.tab_width = 8
    eq(C.cub_view_set(view, st), 0, "per-view tab_width override")
    st.tab_width = 0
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
  cub_ui_set_echo = function() eq(C.cub_ui_set_echo("hi", 2, 0), 0) end,
  cub_ui_set_mode_line = function() eq(C.cub_ui_set_mode_line("l", 1, "r", 1), 0) end,
  cub_ui_redraw = function() C.cub_ui_redraw() end,
  cub_ui_metrics = function()
    local m = ffi.new("CubUiMetrics")
    eq(C.cub_ui_metrics(m), 0)
    eq(m.line_h, 20, "headless line_h")
    eq(m.char_w, 10, "headless char_w")
    eq(m.mode_h, 28, "mode_h = line_h + 8")
    eq(m.echo_h, 28, "echo_h = line_h + 8")
    assert(m.fb_w > 0 and m.fb_h > 0)
    eq(C.cub_ui_metrics(nil), -7)
  end,
  cub_view_set_rect = function()
    local r = ffi.new("CubViewRect", { 0, 0, 400, 300, core.ui.VIEW.SHOW_MODE_LINE + core.ui.VIEW.ACTIVE })
    eq(C.cub_view_set_rect(view, r), 0)
    r.w = -1
    eq(C.cub_view_set_rect(view, r), -7, "negative width")
    eq(C.cub_view_set_rect(view, nil), -7)
    eq(C.cub_view_set_rect(99999, r), -1, "bad view")
  end,
  cub_view_pos_rect = function()
    local v = C.cub_view_new(b)
    local r = ffi.new("CubViewRect", { 10, 20, 400, 300, 0 })
    eq(C.cub_view_set_rect(v, r), 0)
    local out = ffi.new("CubPointRect")
    eq(C.cub_view_pos_rect(v, 1, out), 1)
    eq(n(C.cub_view_pos_at(v, out.x, out.y)), 1, "the inverse of pos_at")
    eq(out.h, 20, "row height")
    eq(C.cub_view_pos_rect(v, -1, out), -7)
    eq(C.cub_view_pos_rect(v, n(C.cub_buf_len(b)) + 1, out), -7)
    eq(C.cub_view_pos_rect(v, 0, nil), -7)
    eq(C.cub_view_pos_rect(99999, 0, out), -1)
    r.h = 0
    eq(C.cub_view_set_rect(v, r), 0)
    eq(C.cub_view_pos_rect(v, 0, out), 0, "not on screen")
    eq(C.cub_view_free(v), 0)
  end,
  cub_view_set_style = function()
    local v = C.cub_view_new(b)
    local r = ffi.new("CubViewRect", { 10, 20, 400, 300, 0 })
    eq(C.cub_view_set_rect(v, r), 0)
    eq(C.cub_view_set_style(v, 3, 5, 1), 0)
    local out = ffi.new("CubPointRect")
    eq(C.cub_view_pos_rect(v, 0, out), 1)
    eq(out.x, 15, "its own horizontal padding")
    eq(out.y, 21, "its own vertical padding")
    eq(C.cub_view_set_style(v, 256, 0, 0), -7, "face out of range")
    eq(C.cub_view_set_style(v, 0, -1, 0), -7)
    eq(C.cub_view_set_style(99999, 0, 0, 0), -1)
    eq(C.cub_view_free(v), 0)
  end,
  cub_view_set_mode_line = function()
    eq(C.cub_view_set_mode_line(view, "l", 1, "r", 1), 0)
    eq(C.cub_view_set_mode_line(view, nil, 1, "r", 1), -7)
    eq(C.cub_view_set_mode_line(99999, "l", 1, "r", 1), -1)
  end,
  cub_view_set_prompt = function()
    -- Before cub_ui_set_views the view is laid out full-window; the prompt still shifts it.
    local w = C.cub_view_text_width(view)
    eq(C.cub_view_set_prompt(view, "> ", 2, 0), 0)
    eq(C.cub_view_text_width(view), w - 20, "prompt narrows the text area")
    eq(C.cub_view_point_x(view), 40, "point_x stays relative to the text origin")
    eq(C.cub_view_set_prompt(view, "", 0, 0), 0)
    eq(C.cub_view_text_width(view), w, "empty prompt removes it")
    eq(C.cub_view_set_prompt(view, "x", 1, 256), -7, "face out of range")
  end,
  cub_ui_set_views = function()
    local ids = ffi.new("int64_t[2]", { view, view })
    eq(C.cub_ui_set_views(ids, 2), -7, "duplicate")
    eq(C.cub_ui_set_views(ids, 1), 0)
    -- The 400x300 rect with a mode line: (300 - 28 - 2 * 12) / 20 lines.
    eq(C.cub_view_visible_lines(view), 12)
    ids[1] = 99999
    eq(C.cub_ui_set_views(ids, 2), -1, "bad view")
    eq(C.cub_ui_set_views(nil, 1), -7)
    eq(C.cub_ui_set_views(nil, 0), 0, "no views")
  end,
  cub_ui_set_face = function()
    local f = ffi.new("CubFace", { 0xff0000, 0, 0, core.ui.FACE.HAS_FG })
    eq(C.cub_ui_set_face(3, f), 0)
    eq(C.cub_ui_set_face(0, f), -7, "face 0 is reserved")
    eq(C.cub_ui_set_face(256, f), -7)
    eq(C.cub_ui_set_face(3, nil), -7)
    f.family_id = 32
    eq(C.cub_ui_set_face(3, f), -7, "family out of range")
  end,
  cub_view_set_spans = function()
    local s = ffi.new("CubSpan[2]", { { 0, 3, 3, 10 }, { 1, 2, 3, 20 } })
    eq(C.cub_view_set_spans(view, s, 2), 0)
    eq(C.cub_view_set_spans(view, s, -1), -7)
    eq(C.cub_view_set_spans(view, nil, 0), 0)
    eq(C.cub_view_set_spans(99999, s, 2), -1)
  end,
  cub_view_set_inline = function()
    local a = ffi.new("CubInline[2]", { { 0, ": T", 3, 3, 0 }, { 3, "note", 4, 3, 1 } })
    eq(C.cub_view_set_inline(view, a, 2), 0)
    eq(C.cub_view_set_inline(view, a, -1), -7)
    eq(C.cub_view_set_inline(view, nil, 1), -7)
    a[0].pos = 4 -- not sorted
    eq(C.cub_view_set_inline(view, a, 2), -7)
    a[0].pos, a[1].pos = 0, 100000
    eq(C.cub_view_set_inline(view, a, 2), -2)
    a[1].pos, a[1].kind = 3, 5
    eq(C.cub_view_set_inline(view, a, 2), -7)
    a[1].len, a[1].face, a[1].kind = 1, 4, core.ui.INLINE_HANG
    eq(C.cub_view_set_inline(view, a, 2), 0)
    a[1].face = -1
    eq(C.cub_view_set_inline(view, a, 2), -7, "a negative indentation")
    a[1].face, a[1].len = 4, 1000000
    eq(C.cub_view_set_inline(view, a, 2), -2, "past the end")
    a[1].len, a[1].face = 4, 3
    a[1].text, a[1].len, a[1].kind = nil, 1, core.ui.INLINE_HIDE
    eq(C.cub_view_set_inline(view, a, 2), 0)
    a[1].face, a[1].kind = 12345, core.ui.INLINE_IMAGE
    eq(C.cub_view_set_inline(view, a, 2), 0, "a freed picture shows nothing")
    eq(C.cub_view_set_inline(99999, a, 1), -1)
    eq(C.cub_view_set_inline(view, nil, 0), 0)
  end,
  cub_image_load = function()
    eq(C.cub_image_load(nil, 1, 10, 10), -7)
    eq(C.cub_image_load("x", 1, 0, 10), -7)
  end,
  cub_image_info = function()
    local path = "test/data/small.png"
    local id = C.cub_image_load(path, #path, 100, 2)
    assert(id > 0)
    local w, h = ffi.new("int[1]"), ffi.new("int[1]")
    local rc
    repeat rc = C.cub_image_info(id, w, h) until rc ~= 0
    eq(rc, 1)
    eq(w[0] .. "x" .. h[0], "3x2", "shrunk to fit")
    eq(C.cub_image_free(id), 0)
    eq(C.cub_image_info(id, w, h), -1)
    id = C.cub_image_load("/no/such.png", 12, 10, 10)
    repeat rc = C.cub_image_info(id, nil, nil) until rc ~= 0
    eq(rc, -3)
    eq(C.cub_image_free(id), 0)
  end,
  cub_image_free = function()
    eq(C.cub_image_free(0), -1)
    eq(C.cub_image_free(12345), -1)
  end,
  cub_view_set_marks = function()
    local m = ffi.new("CubLineMark[2]", { { 1, 3, 0 }, { 4, 3, 0 } })
    eq(C.cub_view_set_marks(view, m, 2), 0)
    eq(C.cub_view_set_marks(view, nil, 0), 0)
    eq(C.cub_view_set_marks(view, m, -1), -7)
    eq(C.cub_view_set_marks(view, nil, 1), -7)
    m[0].line = 5 -- not sorted
    eq(C.cub_view_set_marks(view, m, 2), -7)
    m[0].line = -1
    eq(C.cub_view_set_marks(view, m, 2), -7)
    m[0].line = 1
    m[0].face = core.ui.MAX_FACES
    eq(C.cub_view_set_marks(view, m, 2), -7)
    eq(C.cub_view_set_marks(99999, m, 1), -1)
  end,
  cub_view_set_folds = function()
    local f = ffi.new("CubFoldRange[1]", { { 0, 1 } })
    eq(C.cub_view_set_folds(view, f, 1), 0)
    eq(C.cub_view_set_folds(view, f, -1), -7)
    eq(C.cub_view_set_folds(view, nil, 0), 0)
    eq(C.cub_view_set_folds(99999, f, 1), -1)
  end,
  cub_view_set_narrow = function()
    eq(C.cub_view_set_narrow(view, 0, n(C.cub_buf_len(b))), 0)
    eq(C.cub_view_set_narrow(view, 0, -1), 0)
    eq(C.cub_view_set_narrow(view, 1, -1), -2)
    eq(C.cub_view_set_narrow(99999, 0, -1), -1)
  end,
  cub_view_scroll_by_px = function()
    local a = ffi.new("CubScrollAnchor")
    eq(C.cub_view_scroll_by_px(view, 10, a), 0)
    assert(a.line >= 0 and a.y_px >= 0)
    eq(C.cub_view_scroll_by_px(view, 0, nil), -7)
    eq(C.cub_view_scroll_by_px(99999, 0, a), -1)
  end,
  cub_view_scroll_by_rows = function()
    local a = ffi.new("CubScrollAnchor")
    eq(C.cub_view_scroll_by_rows(view, 1, a), 0)
    eq(a.y_px, 0)
    eq(C.cub_view_scroll_by_rows(view, 0, nil), -7)
    eq(C.cub_view_scroll_by_rows(99999, 0, a), -1)
  end,
  cub_view_ensure_visible = function()
    local a = ffi.new("CubScrollAnchor")
    eq(C.cub_view_ensure_visible(view, 0, 1, 0, a), 0)
    eq(C.cub_view_ensure_visible(view, 0, 1, 0, nil), -7)
    eq(C.cub_view_ensure_visible(99999, 0, 1, 0, a), -1)
  end,
  cub_view_recenter_anchor = function()
    local a = ffi.new("CubScrollAnchor")
    eq(C.cub_view_recenter_anchor(view, 0, 0, a), 0)
    eq(C.cub_view_recenter_anchor(view, 0, 99, a), -7)
    eq(C.cub_view_recenter_anchor(99999, 0, 0, a), -1)
  end,
  cub_view_visual_move = function()
    local ox = ffi.new("int[1]")
    local dst = n(C.cub_view_visual_move(view, 0, 1, -1, ox))
    assert(dst >= 0)
    eq(n(C.cub_view_visual_move(99999, 0, 1, -1, ox)), -1)
  end,
  cub_view_visual_line_bounds = function()
    local s = ffi.new("int64_t[1]")
    local e = ffi.new("int64_t[1]")
    eq(C.cub_view_visual_line_bounds(view, 0, s, e), 0)
    assert(n(s[0]) <= n(e[0]))
    eq(C.cub_view_visual_line_bounds(99999, 0, s, e), -1)
  end,
  cub_view_set_layout_spans = function()
    local s = ffi.new("CubSpan[1]", { { 0, 3, 3, 10 } })
    eq(C.cub_view_set_layout_spans(view, s, 1), 0)
    eq(C.cub_view_set_layout_spans(view, nil, 0), 0)
    eq(C.cub_view_set_layout_spans(view, s, -1), -7)
    eq(C.cub_view_set_layout_spans(99999, s, 1), -1)
  end,
  cub_view_page_rows = function()
    assert(C.cub_view_page_rows(view, 1) >= 1)
    assert(C.cub_view_page_rows(view, -1) >= 1)
    eq(C.cub_view_page_rows(view, 0), -7)
    eq(C.cub_view_page_rows(99999, 1), -1)
  end,
  cub_view_visible_range = function()
    local vr = ffi.new("CubVisibleRange")
    eq(C.cub_view_visible_range(view, vr), 0)
    assert(vr.row_count >= 1)
    eq(C.cub_view_visible_range(view, nil), -7)
    eq(C.cub_view_visible_range(99999, vr), -1)
  end,
  cub_view_free = function()
    local v2 = n(C.cub_view_new(b))
    assert(v2 > 0 and v2 ~= view)
    eq(C.cub_view_free(v2), 0)
    eq(C.cub_view_free(v2), -1, "double free")
    local v3 = n(C.cub_view_new(b))
    assert(v3 ~= v2, "a reused slot gets a new id")
    eq(C.cub_view_visible_lines(v2), -1, "stale id")
    eq(C.cub_view_free(v3), 0)
  end,
  cub_buf_free = function()
    eq(C.cub_buf_free(b), 0)
    eq(C.cub_buf_free(b), -1, "double free")
  end,
  cub_sys_quit = function() C.cub_sys_quit() end,
  cub_proc_start = function()
    local err = ffi.new("char[256]")
    local args = "cat\0"
    proc_h = C.cub_proc_start(args, #args, "A=1\0", 4, nil, 1, err, 256)
    assert(n(proc_h) > 0, ffi.string(err))
    eq(n(C.cub_proc_start("x", 1, "", 0, nil, 0, err, 256)), -7, "args must be NUL-terminated")
    args = "cub-no-such-program\0"
    eq(n(C.cub_proc_start(args, #args, "", 0, nil, 0, err, 256)), -3)
    assert(ffi.string(err):find("cub-no-such-program", 1, true), ffi.string(err))
  end,
  cub_proc_pid = function()
    assert(C.cub_proc_pid(proc_h) > 0)
    eq(C.cub_proc_pid(0), -1)
  end,
  cub_proc_write = function()
    eq(C.cub_proc_write(proc_h, "hi", 2), 0)
    eq(C.cub_proc_write(0, "hi", 2), -1)
    eq(C.cub_proc_write(proc_h, nil, 2), -7)
  end,
  cub_proc_pending = function()
    eq(C.cub_proc_pending(0), -1)
    assert(n(C.cub_proc_pending(proc_h)) >= 0)
  end,
  cub_proc_close_stdin = function()
    eq(C.cub_proc_close_stdin(proc_h), 0)
    eq(C.cub_proc_close_stdin(0), -1)
  end,
  cub_proc_now = function() assert(C.cub_proc_now() > 0) end,
  cub_proc_wait = function() eq(C.cub_proc_wait(5000), 1) end,
  cub_proc_next = function()
    local ev, out = ffi.new("CubProcEvent"), ffi.new("char[16]")
    eq(C.cub_proc_next(ev, out, 16), 1)
    eq(ev.kind, 1)
    eq(ffi.string(out, n(ev.len)), "hi")
    eq(C.cub_proc_wait(5000), 1)
    eq(C.cub_proc_next(ev, out, 16), 1)
    eq(ev.kind, 3)
    eq(ev.code, 0)
    eq(ev.signal, 0)
    eq(C.cub_proc_next(ev, out, 16), 0)
    eq(C.cub_proc_next(nil, out, 16), -7)
  end,
  cub_proc_kill = function()
    eq(C.cub_proc_kill(proc_h), -1, "the handle ended with its exit")
  end,
  -- A terminal whose program waits; what it "writes" comes from cub_term_print.
  cub_term_open = function()
    local err, p = ffi.new("char[256]"), ffi.new("int64_t[1]")
    local args = "cat\0"
    term = C.cub_term_open(args, #args, "", 0, nil, 20, 5, 100, p, err, 256)
    assert(n(term) > 0 and n(p[0]) > 0, ffi.string(err))
    eq(n(C.cub_term_open(args, #args, "", 0, nil, 0, 5, 100, p, err, 256)), -7)
    eq(n(C.cub_term_open(args, #args, "", 0, nil, 20, 5, 100, nil, err, 256)), -7)
    args = "cub-no-such-program\0"
    eq(n(C.cub_term_open(args, #args, "", 0, nil, 20, 5, 100, p, err, 256)), -3)
    term_buf = C.cub_buf_new()
    term_view = C.cub_view_new(term_buf)
  end,
  cub_term_print = function()
    local s = "\27]2;title\7\7one two\r\n" .. ("x"):rep(25)
    eq(C.cub_term_print(term, s, #s), 0)
    eq(C.cub_term_print(term, nil, 2), -7)
    eq(C.cub_term_print(0, s, #s), -1)
  end,
  cub_term_news = function()
    eq(C.cub_term_news(term), 3, "bell and title")
    eq(C.cub_term_news(term), 0, "taken")
    eq(C.cub_term_news(0), -1)
  end,
  cub_term_string = function()
    local out = ffi.new("const char*[1]")
    eq(n(C.cub_term_string(term, 2, out)), 5)
    eq(ffi.string(out[0], 5), "title")
    eq(n(C.cub_term_string(term, 1, out)), -7)
    eq(n(C.cub_term_string(term, 2, nil)), -7)
    eq(n(C.cub_term_string(0, 2, out)), -1)
  end,
  cub_term_text = function()
    local t = ffi.new("CubTermText")
    eq(C.cub_term_text(term, 0, t), 0)
    eq(ffi.string(t.text, n(t.len)), "one two\n" .. ("x"):rep(20) .. "\n" .. ("x"):rep(5))
    eq(n(t.dropped), 0)
    eq(n(t.kept), 0)
    eq(n(t.top), 0)
    eq(n(t.cursor_row), 2)
    eq(n(t.cursor_col), 5)
    eq(C.cub_term_text(term, 1, nil), -7)
    eq(C.cub_term_text(0, 0, t), -1)
  end,
  cub_term_row_wrapped = function()
    eq(C.cub_term_row_wrapped(term, 0), 0)
    eq(C.cub_term_row_wrapped(term, 1), 1)
    eq(C.cub_term_row_wrapped(term, 99), 0)
    eq(C.cub_term_row_wrapped(term, -1), 0)
    eq(C.cub_term_row_wrapped(0, 0), 0)
  end,
  cub_term_resize = function()
    eq(C.cub_term_resize(term, 30, 4), 0)
    eq(C.cub_term_resize(term, 0, 4), -7)
    eq(C.cub_term_resize(0, 30, 4), -1)
  end,
  cub_term_info = function()
    local i = ffi.new("CubTermInfo")
    eq(C.cub_term_info(term, i), 0)
    eq(i.cols, 30)
    eq(i.rows, 4)
    eq(i.alt + i.mouse + i.held, 0)
    eq(C.cub_term_info(term, nil), -7)
    eq(C.cub_term_info(0, i), -1)
  end,
  cub_term_colors = function()
    eq(C.cub_term_colors(term, 0xffffff, 0, 0xff0000, nil), 0)
    eq(C.cub_term_colors(term, 0xffffff, 0, 0xff0000, ffi.new("unsigned int[16]")), 0)
    eq(C.cub_term_colors(0, 0, 0, 0, nil), -1)
  end,
  cub_term_scroll = function()
    eq(C.cub_term_scroll(term, 0), 0)
    eq(C.cub_term_scroll(term, 1000000), 0)
    eq(C.cub_term_scroll(term, -1), 0)
    eq(C.cub_term_scroll(0, 0), -1)
  end,
  cub_term_busy = function()
    eq(C.cub_term_busy(term), 0)
    eq(C.cub_term_busy(0), 0)
  end,
  cub_term_key = function()
    eq(C.cub_term_key(term, "up", 2, 0), 1)
    eq(C.cub_term_key(term, "f12", 3, 0), 1)
    eq(C.cub_term_key(term, "nokey", 5, 0), 0)
    eq(C.cub_term_key(term, "foo", 3, 0), 0)
    eq(C.cub_term_key(term, "", 0, 0), -7)
    eq(C.cub_term_key(0, "up", 2, 0), -1)
  end,
  cub_term_type = function()
    eq(C.cub_term_type(term, "a", 1), 0)
    eq(C.cub_term_type(term, "", 0), 0)
    eq(C.cub_term_type(term, nil, 1), -7)
    eq(C.cub_term_type(0, "a", 1), -1)
  end,
  cub_term_paste = function()
    eq(C.cub_term_paste(term, "a b", 3), 0)
    eq(C.cub_term_paste(term, nil, 1), -7)
    eq(C.cub_term_paste(0, "a", 1), -1)
  end,
  cub_term_mouse = function()
    eq(C.cub_term_mouse(term, term_view, 0, 1, 0, 5, 5, 1), 0)
    eq(C.cub_term_mouse(term, term_view, 0, 6, 0, 5, 5, 1), -7)
    eq(C.cub_term_mouse(term, term_view, 3, 1, 0, 5, 5, 1), -7)
    eq(C.cub_term_mouse(term, 0, 0, 1, 0, 5, 5, 1), -1)
  end,
  cub_term_focus = function()
    eq(C.cub_term_focus(term, 1), 0)
    eq(C.cub_term_focus(0, 1), -1)
  end,
  cub_view_grid = function()
    local cols, rows = ffi.new("int[1]"), ffi.new("int[1]")
    eq(C.cub_view_grid(term_view, cols, rows), 0)
    eq(C.cub_view_grid(term_view, nil, rows), -7)
    eq(C.cub_view_grid(0, cols, rows), -1)
  end,
  cub_view_set_term = function()
    eq(C.cub_view_set_term(term_view, term, 1), 0)
    eq(C.cub_view_set_term(term_view, term, 3), -7)
    eq(C.cub_view_set_term(term_view, 0, 1), -1)
    eq(C.cub_view_set_term(0, term, 1), -1)
  end,
  cub_term_free = function()
    eq(C.cub_term_free(term), 0)
    eq(C.cub_term_free(term), -1, "double free")
    C.cub_ui_redraw() -- the view still names it
    eq(C.cub_view_free(term_view), 0)
    eq(C.cub_buf_free(term_buf), 0)
  end,
  cub_sys_display_scale = function()
    assert(math.abs(C.cub_sys_display_scale() - 1.0) < 1e-6, "headless scale is 1")
  end,
  cub_sys_window_info = function()
    local w = ffi.new("CubWindowInfo")
    eq(C.cub_sys_window_info(w), -7, "no window in batch")
    eq(C.cub_sys_window_info(nil), -7)
  end,
  cub_sys_window_resize = function()
    eq(C.cub_sys_window_resize(800, 600), 0)
    eq(C.cub_sys_window_resize(0, 600), -7)
    eq(C.cub_sys_window_resize(800, -1), -7)
  end,
  cub_sys_window_set_state = function()
    eq(C.cub_sys_window_set_state(core.WIN.MAXIMIZED), 0)
    eq(C.cub_sys_window_set_state(99), -7)
    eq(C.cub_sys_window_set_state(core.WIN.NORMAL), 0)
  end,
  cub_sys_drop_put = function()
    eq(C.cub_sys_drop_put(nil, 4), -7)
    eq(C.cub_sys_drop_put("", 0), 0, "empty list stores nothing")
    local uri = "file:///tmp/abi%20drop.txt\r\n"
    eq(C.cub_sys_drop_put(uri, #uri), 0)
  end,
  cub_sys_drop_get = function()
    local out = ffi.new("char[32]")
    eq(n(C.cub_sys_drop_get(nil, 0)), 18, "pending drop size")
    eq(n(C.cub_sys_drop_get(out, 8)), 18, "short buffer keeps the drop")
    eq(n(C.cub_sys_drop_get(out, 32)), 18)
    eq(ffi.string(out, 18), "/tmp/abi drop.txt\0")
    eq(n(C.cub_sys_drop_get(out, 32)), 0, "consumed")
    eq(n(C.cub_sys_drop_get(nil, 4)), -7)
  end,
  cub_uri_list_parse = function()
    local src = "file:///tmp/a%20b\r\n# c\nfile:///tmp/\195\188.txt\nhttp://x/\n"
    local len = n(C.cub_uri_list_parse(src, #src, nil, 0))
    local out = ffi.new("char[?]", len)
    eq(n(C.cub_uri_list_parse(src, #src, out, len)), len)
    eq(ffi.string(out, len), "/tmp/a b\0/tmp/\195\188.txt\0")
    eq(n(C.cub_uri_list_parse(nil, 4, nil, 0)), -7)
  end,
  cub_key_translate = function()
    local res = ffi.new("CubKeyResult")
    eq(C.cub_key_translate(0x61, 0x61, 0, 0, 0, res), 1)
    eq(res.key_len, 1)
    eq(res.emit_key, 1)
    eq(ffi.string(res.key, 1), "a")
    eq(ffi.string(res.text, res.text_len), "a")
    eq(C.cub_key_translate(0x61, 0x61, 0, 0, 0, nil), -7)
  end,
  cub_display_scale_from_wayland = function()
    assert(math.abs(C.cub_display_scale_from_wayland(180) - 1.5) < 1e-6)
  end,
  cub_display_scale_from_xft = function()
    local s = "Xft.dpi: 144"
    assert(math.abs(C.cub_display_scale_from_xft(s, #s) - 1.5) < 1e-6)
  end,
  cub_scale_px = function()
    eq(C.cub_scale_px(16, 1.5), 24)
    eq(C.cub_scale_px(10, 1.25), 13)
  end,
  cub_scale_coord = function()
    eq(C.cub_scale_coord(10, 1.5), 15)
  end,
  cub_ts_attach = function()
    eq(C.cub_ts_attach(0, "lua", 3), -1)
    eq(C.cub_ts_attach(b, nil, 0), -7)
    eq(C.cub_ts_attach(b, "no_such_lang_abi", 16), -4)
  end,
  cub_ts_detach = function()
    eq(C.cub_ts_detach(0), -1)
    eq(C.cub_ts_detach(b), 0)
  end,
  cub_ts_set_extra_path = function()
    eq(C.cub_ts_set_extra_path("", 0), 0)
    eq(C.cub_ts_set_extra_path(nil, -1), -7)
  end,
  cub_ts_set_max_bytes = function()
    C.cub_ts_set_max_bytes(2 * 1024 * 1024)
  end,
  cub_ts_set_budget_us = function()
    C.cub_ts_set_budget_us(4000, 2000000)
  end,
  cub_ts_set_face_id = function()
    eq(C.cub_ts_set_face_id("keyword", 7, 1), 0)
    eq(C.cub_ts_set_face_id("unknown_cap", 11, 1), -7)
  end,
  cub_ts_has_pending = function()
    eq(C.cub_ts_has_pending(), 0)
  end,
  cub_ts_step = function()
    eq(C.cub_ts_step(4000), 0)
  end,
  cub_ts_parse_now = function()
    eq(C.cub_ts_parse_now(0), -1)
    eq(C.cub_ts_parse_now(b), -4)
  end,
  cub_ts_retry = function()
    eq(C.cub_ts_retry(0), -1)
    eq(C.cub_ts_retry(b), 0)
  end,
  cub_ts_needs_retry = function()
    eq(C.cub_ts_needs_retry(0), -1)
    eq(C.cub_ts_needs_retry(b), 0)
  end,
  cub_ts_take_message = function()
    eq(n(C.cub_ts_take_message(0, nil, 0)), 0)
    eq(n(C.cub_ts_take_message(b, nil, 0)), 0)
  end,
  cub_ts_sexp = function()
    eq(n(C.cub_ts_sexp(0, nil, 0)), -1)
    eq(n(C.cub_ts_sexp(b, nil, 0)), 0)
  end,
  cub_ts_verify_fresh = function()
    eq(C.cub_ts_verify_fresh(0), -1)
    eq(C.cub_ts_verify_fresh(b), -4)
  end,
  cub_ts_grammar_status = function()
    local out = ffi.new("char[32]")
    local len = n(C.cub_ts_grammar_status("no_such_lang_abi", 16, out, 32))
    eq(ffi.string(out, len), "missing")
  end,
  cub_ts_status_info = function()
    local out = ffi.new("char[256]")
    assert(n(C.cub_ts_status_info(b, out, 256)) > 0)
  end,
  cub_ts_node_info = function()
    eq(n(C.cub_ts_node_info(0, 0, nil, 0)), -1)
    eq(n(C.cub_ts_node_info(b, 0, nil, 0)), 0)
  end,
  cub_ts_node_motion = function()
    local out = ffi.new("int64_t[1]")
    eq(C.cub_ts_node_motion(0, 0, 0, out), -1)
    eq(C.cub_ts_node_motion(b, 0, 0, out), 0)
  end,
  cub_ts_node_expand = function()
    local s, e = ffi.new("int64_t[1]"), ffi.new("int64_t[1]")
    eq(C.cub_ts_node_expand(0, 0, 0, s, e), -1)
    eq(C.cub_ts_node_expand(b, 0, 0, s, e), 0)
  end,
  cub_ts_fold_ranges = function()
    eq(C.cub_ts_fold_ranges(0, nil, nil, 0), -1)
    eq(C.cub_ts_fold_ranges(b, nil, nil, 0), 0)
  end,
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
  "cub_buf_prev_char", "cub_buf_column", "cub_buf_at_column", "cub_buf_cluster_start", "cub_buf_cluster_count",
  "cub_text_width", "cub_text_fit", "cub_text_clusters", "cub_buf_read", "cub_buf_find", "cub_buf_find_range",
  "cub_buf_position", "cub_buf_offset", "cub_watch_new", "cub_watch_take", "cub_watch_free",
  "cub_font_load", "cub_font_free", "cub_family_set", "cub_family_set_fallbacks", "cub_ui_set_font_size",
  "cub_ui_set_config", "cub_view_new", "cub_view_set", "cub_view_visible_lines",
  "cub_view_text_width", "cub_view_point_x", "cub_view_pos_at",
  "cub_ui_set_echo", "cub_ui_set_mode_line", "cub_ui_redraw",
  "cub_ui_metrics", "cub_view_set_rect", "cub_view_set_mode_line", "cub_view_set_prompt",
  "cub_ui_set_views", "cub_view_scrollbar", "cub_ui_set_face", "cub_view_pos_rect", "cub_view_set_style", "cub_view_set_spans",
  "cub_view_set_folds", "cub_view_set_narrow", "cub_view_scroll_by_px", "cub_view_set_marks",
  "cub_view_scroll_by_rows", "cub_view_ensure_visible", "cub_view_recenter_anchor",
  "cub_view_visual_move", "cub_view_visual_line_bounds", "cub_view_visible_range",
  "cub_view_set_layout_spans", "cub_view_set_inline", "cub_view_page_rows",
  "cub_image_load", "cub_image_info", "cub_image_free",
  "cub_view_free",
  "cub_buf_delete", "cub_buf_crlf", "cub_buf_set_crlf", "cub_file_write", "cub_file_load", "cub_file_stat", "cub_dir_list",
  "cub_file_writable", "cub_file_realpath", "cub_file_hash",
  "cub_file_remove", "cub_file_lstat", "cub_file_readlink", "cub_file_rename", "cub_file_copy",
  "cub_dir_create", "cub_dir_remove", "cub_file_chmod", "cub_file_symlink", "cub_file_touch",
  "cub_user_name", "cub_group_name",
  "cub_sys_now_ms", "cub_sys_set_timer", "cub_sys_set_title", "cub_sys_headless", "cub_lua_source",
  "cub_clip_set", "cub_clip_get", "cub_primary_set", "cub_primary_get", "cub_sys_set_pointer",
  "cub_sys_display_scale", "cub_sys_window_info", "cub_sys_window_resize", "cub_sys_window_set_state",
  "cub_sys_drop_put", "cub_sys_drop_get", "cub_uri_list_parse", "cub_key_translate",
  "cub_display_scale_from_wayland", "cub_display_scale_from_xft", "cub_scale_px", "cub_scale_coord",
  "cub_ts_attach", "cub_ts_detach", "cub_ts_set_extra_path", "cub_ts_set_max_bytes",
  "cub_ts_set_budget_us", "cub_ts_set_face_id", "cub_ts_has_pending", "cub_ts_step",
  "cub_ts_parse_now", "cub_ts_retry", "cub_ts_needs_retry", "cub_ts_take_message",
  "cub_ts_sexp", "cub_ts_verify_fresh", "cub_ts_grammar_status", "cub_ts_status_info",
  "cub_ts_node_info", "cub_ts_node_motion", "cub_ts_node_expand", "cub_ts_fold_ranges",
  "cub_buf_free", "cub_sys_quit",
  "cub_proc_start", "cub_proc_pid", "cub_proc_write", "cub_proc_pending", "cub_proc_close_stdin", "cub_proc_now",
  "cub_proc_wait", "cub_proc_next", "cub_proc_kill",
  "cub_term_open", "cub_term_print", "cub_term_news", "cub_term_string", "cub_term_text", "cub_term_row_wrapped",
  "cub_term_resize", "cub_term_info", "cub_term_colors", "cub_term_scroll", "cub_term_busy", "cub_term_key",
  "cub_term_type", "cub_term_paste", "cub_term_mouse", "cub_term_focus", "cub_view_grid", "cub_view_set_term",
  "cub_term_free",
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
