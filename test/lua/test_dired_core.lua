-- dired core: paths, read, rendering, columns/sorters/filters, marks, hide, refresh, faces.
jit.off()
local H = dofile("test/lua/helpers.lua")
local dired = require "dired"
local decor = require "decor"
local faces = require "faces"
local buffer = require "buffer"
local window = require "window"
local hooks = require "hooks"

local dir = "build/t_dired_core_" .. tostring(os.time()) .. "_" .. tostring(math.random(100000, 999999))
local function sh(cmd) assert(os.execute(cmd) == 0, "command failed: " .. cmd) end
sh("mkdir -p '" .. dir .. "/sub'")

local function write(path, content, mode)
  local f = assert(io.open(path, "wb"))
  f:write(content)
  f:close()
  if mode then sh(string.format("chmod %o '%s'", mode, path)) end
end

write(dir .. "/alpha.txt", "alpha\n", 420)
write(dir .. "/beta.lua", "beta content\n")
write(dir .. "/zeta.md", "z\n")
write(dir .. "/.hidden", "h\n")
write(dir .. "/run.sh", "#!/bin/sh\n", 493)
write(dir .. "/two\nlines", "newline name\n")
sh("ln -s 'alpha.txt' '" .. dir .. "/link'")
sh("ln -s 'missing' '" .. dir .. "/broken'")

local function entry_named(entries, name)
  for _, e in ipairs(entries) do
    if e.name == name then return e end
  end
  return nil
end

local faces_by_id = {}
for _, rec in ipairs(faces.list()) do faces_by_id[rec.id] = rec.name end
local function span_faces(buf)
  local set = {}
  for _, s in ipairs(decor.spans(buf, "dired")) do
    set[faces_by_id[s.face] or tostring(s.face)] = true
  end
  return set
end

---------------------------------------------------------------------------
-- normalize / join
---------------------------------------------------------------------------
H.eq(dired.normalize("/a/b/../c//./d/"), "/a/c/d", "normalize .., //, ., trailing /")
H.eq(dired.normalize("/"), "/", "normalize root")
H.eq(dired.normalize("/a/../../b"), "/b", "normalize clamps at root")
local home = os.getenv("HOME")
if home and home ~= "" then
  H.eq(dired.normalize("~"), home:gsub("/+$", ""), "normalize ~")
  H.eq(dired.normalize("~/x"), home:gsub("/+$", "") .. "/x", "normalize ~/x")
end
H.eq(dired.join("/a", "b"), "/a/b", "join")
H.eq(dired.join("/", "b"), "/b", "join root")
H.eq(dired.join("/a/", "b"), "/a/b", "join trailing slash")

---------------------------------------------------------------------------
-- escape_name
---------------------------------------------------------------------------
do
  local t, editable = dired.escape_name("plain")
  H.eq(t, "plain"); H.eq(editable, true)
  t, editable = dired.escape_name("a\nb")
  H.eq(t, "a\\nb"); H.eq(editable, false)
  t, editable = dired.escape_name(string.char(0xff) .. "a")
  H.eq(t, "\\xffa"); H.eq(editable, false)
  t, editable = dired.escape_name("h\195\169llo")
  H.eq(t, "h\195\169llo"); H.eq(editable, true)
end

---------------------------------------------------------------------------
-- read fields
---------------------------------------------------------------------------
local norm = dired.normalize(dir)
local entries, err = dired.read(dir)
H.ok(entries ~= nil, "read failed: " .. tostring(err))
H.eq(#entries, 9, "entry count")

local alpha = entry_named(entries, "alpha.txt")
H.ok(alpha, "alpha entry")
H.eq(alpha.type, "file"); H.eq(alpha.mode, 420); H.eq(alpha.size, 6)
H.eq(alpha.hidden, false); H.eq(alpha.path, norm .. "/alpha.txt")
H.ok(alpha.nlink >= 1, "nlink"); H.ok(type(alpha.uid) == "number", "uid")
H.ok(type(alpha.gid) == "number", "gid"); H.ok(alpha.mtime_ns ~= nil, "mtime_ns")
H.eq(alpha.target, nil, "no target for regular file")

local sub = entry_named(entries, "sub")
H.ok(sub, "sub entry"); H.eq(sub.type, "dir"); H.eq(sub.target_is_dir, nil)

local link = entry_named(entries, "link")
H.ok(link, "link entry"); H.eq(link.type, "symlink"); H.eq(link.target, "alpha.txt")
H.eq(link.target_is_dir, false)

local broken = entry_named(entries, "broken")
H.ok(broken, "broken entry"); H.eq(broken.type, "symlink"); H.eq(broken.target, "missing")
H.eq(broken.target_is_dir, nil, "dangling symlink target_is_dir nil")

local hidden = entry_named(entries, ".hidden")
H.ok(hidden, "hidden entry"); H.eq(hidden.hidden, true)

local run = entry_named(entries, "run.sh")
H.ok(run, "executable entry"); H.eq(run.mode, 493)

local nl = entry_named(entries, "two\nlines")
H.ok(nl, "newline name entry"); H.eq(nl.type, "file")
H.eq(entry_named(entries, "two"), nil, "newline name not split")
H.eq(entry_named(entries, "."), nil, "no dot entry")
H.eq(entry_named(entries, ".."), nil, "no dotdot entry")

---------------------------------------------------------------------------
-- open and layout
---------------------------------------------------------------------------
local buf = dired.open(dir)
H.ok(buf ~= nil, "open returned buffer")
H.ok(buf.name:match("^t_dired_core_.*/$"), "buffer name ends with /: " .. buf.name)
H.eq(buf.special, true, "special buffer")
H.eq(buf.read_only, true, "read_only buffer")
H.eq(buf.dired.dir, norm, "state dir normalized")

H.eq(buf:line_text(0), "  " .. norm .. ":", "header line 0")
H.eq(buf:line_text(1), "  total 9", "header line 1")
H.eq(#dired.entries(buf), 9, "all entries displayed")
H.eq(dired.entries(buf)[1].name, "sub", "dirs first")
H.eq(buf.dired.lines[2].name, "sub", "lines map line 2 to first entry")

-- name starts at the same column on every entry line (columns padded).
local first_start
for _, e in ipairs(dired.entries(buf)) do
  local line = dired.line_of(buf, e.name)
  H.ok(line, "line_of " .. e.name)
  local s, f = dired.name_range(buf, line)
  H.ok(s and f, "name_range " .. e.name)
  local escaped = dired.escape_name(e.name)
  H.eq(buf:read(s, f - s), escaped, "name_range covers escaped name")
  local rel = s - buf:line_to_byte(line)
  if first_start == nil then first_start = rel else H.eq(rel, first_start, "aligned name column") end
end

-- newline name is rendered escaped and dired_marked lines still cover name.
local nl_line = dired.line_of(buf, "two\nlines")
H.ok(buf:line_text(nl_line):find("two\\nlines", 1, true), "escaped newline in rendering")
H.ok(buf:line_text(nl_line):find(" -> ", 1, true) == nil, "no target suffix on regular file")
local link_line = dired.line_of(buf, "link")
H.ok(buf:line_text(link_line):find("link -> alpha.txt", 1, true), "symlink target in rendering")

-- entry_at / header
local e_at, line_at = dired.entry_at(buf, dired.name_range(buf, dired.line_of(buf, "alpha.txt")))
H.ok(e_at and e_at.name == "alpha.txt", "entry_at name")
H.eq(line_at, dired.line_of(buf, "alpha.txt"), "entry_at line")
local h_entry, h_line = dired.entry_at(buf, 0)
H.eq(h_entry, nil, "entry_at header nil"); H.eq(h_line, 0, "entry_at header line")

-- faces: default listing spans
local sf = span_faces(buf)
H.ok(sf.dired_header, "dired_header span")
H.ok(sf.dired_directory, "dired_directory span")
H.ok(sf.dired_symlink, "dired_symlink span")
H.ok(sf.dired_broken_symlink, "dired_broken_symlink span")
H.ok(sf.dired_executable, "dired_executable span")
H.ok(sf.dired_hidden, "dired_hidden span")
H.ok(sf.dired_details, "dired_details span")

-- size format
do
  local e4096 = { size = 4096 }
  local e12m = { size = 12 * 1024 * 1024 }
  local ctx = { options = { size_format = "human" } }
  H.eq(dired.columns.size(e4096, ctx), "4.0K", "human 4096")
  H.eq(dired.columns.size(e12m, ctx), "12M", "human 12M")
  ctx.options.size_format = "bytes"
  H.eq(dired.columns.size(e4096, ctx), "4096", "bytes size")
end

-- no undo recorded by renders
H.eq(buf:is_dirty(), false, "render does not dirty buffer")

---------------------------------------------------------------------------
-- buffer reuse, opts.select, buffer_for
---------------------------------------------------------------------------
local same = dired.open(dir .. "//")
H.ok(same == buf, "buffer reused for normalized dir")
H.ok(dired.buffer_for(dir .. "/") == buf, "buffer_for normalized")
H.ok(dired.buffer_for(norm .. "/sub") == nil, "buffer_for missing nil")

local buf2 = dired.open(dir, { select = "beta.lua" })
H.ok(buf2 == buf, "select reuses buffer")
H.eq(buf.saved_point, buf:line_to_byte(dired.line_of(buf, "beta.lua")), "opts.select sets saved_point")

---------------------------------------------------------------------------
-- sorters and dirs_first
---------------------------------------------------------------------------
local a = { name = "b.txt", mtime_ns = 20, size = 5 }
local b = { name = "a.lua", mtime_ns = 10, size = 9 }
H.ok(dired.sorters.name(a, b) == false, "name sorter")
H.ok(dired.sorters.time(a, b) == true, "time sorter newest first")
H.ok(dired.sorters.size(a, b) == false, "size sorter largest first")
H.ok(dired.sorters.extension(a, b) == false, "extension sorter lua < txt")

dired.set_option(buf, "sort", "size")
local non_dirs = {}
for _, e in ipairs(dired.entries(buf)) do
  if e.type ~= "dir" then non_dirs[#non_dirs + 1] = e end
end
for i = 2, #non_dirs do
  H.ok(non_dirs[i - 1].size >= non_dirs[i].size, "size sort order")
end
H.eq(dired.entries(buf)[1].name, "sub", "dirs first with size sort")

dired.set_option(buf, "sort", "extension")
local ext_entries = dired.entries(buf)
H.eq(ext_entries[1].name, "sub", "dirs first with extension sort")
local prev_ext = ""
for i = 2, #ext_entries do
  local ext = ext_entries[i].name:match("^.*%.(.+)$") or ""
  H.ok(prev_ext <= ext, "extension sort order")
  prev_ext = ext
end
dired.set_option(buf, "sort", "name")

dired.set_option(buf, "dirs_first", false)
H.eq(dired.entries(buf)[1].name, ".hidden", "dirs_first false alphabetical")
dired.set_option(buf, "dirs_first", true)
H.eq(dired.entries(buf)[1].name, "sub", "dirs_first restored")

---------------------------------------------------------------------------
-- hidden filter
---------------------------------------------------------------------------
dired.set_option(buf, "show_hidden", false)
H.eq(dired.line_of(buf, ".hidden"), nil, "hidden entry filtered")
H.eq(#dired.entries(buf), 8, "hidden entry count")
dired.set_option(buf, "show_hidden", true)
H.ok(dired.line_of(buf, ".hidden"), "hidden entry shown again")

---------------------------------------------------------------------------
-- hide details
---------------------------------------------------------------------------
dired.set_option(buf, "hide_details", true)
local aline = dired.line_of(buf, "alpha.txt")
local atext = buf:line_text(aline)
H.ok(not atext:find("rw-", 1, true), "details hidden")
H.ok(atext:find("alpha.txt", 1, true), "name still shown")
dired.set_option(buf, "hide_details", false)
H.ok(buf:line_text(dired.line_of(buf, "alpha.txt")):find("rw-", 1, true), "details restored")

---------------------------------------------------------------------------
-- custom column, sorter, filter
---------------------------------------------------------------------------
local ctx_seen
dired.columns.testcol = function(entry, ctx)
  ctx_seen = ctx
  if entry.name == "alpha.txt" then return "YES", "dired_marked" end
  return "no"
end
dired.sorters.reverse = function(x, y) return x.name > y.name end
local filter_opts_seen
dired.filters.nomd = function(entry, options)
  filter_opts_seen = options
  return not entry.name:match("%.md$")
end
dired.set_option(buf, "columns", { "mark", "testcol", "name" })
dired.set_option(buf, "sort", "reverse")
H.ok(ctx_seen and ctx_seen.buf == buf and type(ctx_seen.now_ns) == "number" and ctx_seen.options, "column ctx")
H.ok(filter_opts_seen and filter_opts_seen.show_hidden, "filter options")
H.eq(dired.line_of(buf, "zeta.md"), nil, "custom filter applied")
H.ok(dired.line_of(buf, "alpha.txt") ~= nil, "custom filter keeps others")
local shown = dired.entries(buf)
for i = 2, #shown do
  if shown[i].type ~= "dir" and shown[i - 1].type ~= "dir" then
    H.ok(shown[i - 1].name > shown[i].name, "custom sorter order")
  end
end
H.ok(buf:line_text(dired.line_of(buf, "alpha.txt")):find("YES", 1, true), "custom column text")
H.ok(span_faces(buf).dired_marked, "custom column face span")

dired.columns.testcol = nil
dired.sorters.reverse = nil
dired.filters.nomd = nil
dired.set_option(buf, "columns", { "mark", "mode", "nlink", "owner", "group", "size", "mtime", "name" })
dired.set_option(buf, "sort", "name")
H.ok(dired.line_of(buf, "zeta.md"), "restored columns/filter")

---------------------------------------------------------------------------
-- non-ASCII column padding (display width, not byte length)
---------------------------------------------------------------------------
local function dsp_width(text)
  local n = 0
  for i = 1, #text do
    local b = text:byte(i)
    if b < 0x80 or b >= 0xC0 then n = n + 1 end
  end
  return n
end
dired.columns.accent = function(entry)
  if entry.name == "alpha.txt" then return "\195\169" end
  return "x"
end
dired.set_option(buf, "columns", { "mark", "accent", "name" })
local function name_prefix(name)
  local line = dired.line_of(buf, name)
  local start = dired.name_range(buf, line)
  local line_start = buf:line_to_byte(line)
  return buf:read(line_start, start - line_start)
end
local p_alpha = name_prefix("alpha.txt")
local p_beta = name_prefix("beta.lua")
H.ok(p_alpha:find("\195\169", 1, true), "non-ASCII column rendered")
H.eq(dsp_width(p_alpha), dsp_width(p_beta), "display width aligned with non-ASCII column")
dired.columns.accent = nil
dired.set_option(buf, "columns", { "mark", "mode", "nlink", "owner", "group", "size", "mtime", "name" })

---------------------------------------------------------------------------
-- marks
---------------------------------------------------------------------------
dired.set_mark(buf, alpha, "*")
local marked_entries = dired.marked(buf, "*", { fallback = false })
H.eq(#marked_entries, 1, "one marked")
H.eq(marked_entries[1].name, "alpha.txt", "marked name")
H.eq(buf:line_text(dired.line_of(buf, "alpha.txt")):sub(1, 1), "*", "mark char rendered")
H.ok(span_faces(buf).dired_marked, "dired_marked span")

dired.set_mark(buf, entry_named(dired.entries(buf), "beta.lua"), "D")
H.eq(dired.marked(buf, "D", { fallback = false })[1].name, "beta.lua", "flagged D")
H.eq(buf:line_text(dired.line_of(buf, "beta.lua")):sub(1, 1), "D", "D rendered")
H.ok(span_faces(buf).dired_flagged, "dired_flagged span")
H.eq(#dired.marked(buf, "Z", { fallback = false }), 0, "no Z marks")

dired.set_mark(buf, alpha, nil)
dired.set_mark(buf, entry_named(dired.entries(buf), "beta.lua"), " ")
H.eq(#dired.marked(buf, "*", { fallback = false }), 0, "unmarked")

-- fallback to entry at point
local sub_line = dired.line_of(buf, "sub")
buf.saved_point = buf:line_to_byte(sub_line)
local at_point = dired.marked(buf)
H.eq(#at_point, 1, "fallback one entry")
H.eq(at_point[1].name, "sub", "fallback entry at point")
H.eq(#dired.marked(buf, "*", { fallback = false }), 0, "fallback false empty")

---------------------------------------------------------------------------
-- hide and refresh
---------------------------------------------------------------------------
dired.set_mark(buf, alpha, "*")
dired.hide(buf, alpha)
H.eq(dired.line_of(buf, "alpha.txt"), nil, "hidden line removed")
H.eq(#dired.entries(buf), 8, "entries excludes hidden")

-- point stays on same entry name across refresh
buf.saved_point = buf:line_to_byte(dired.line_of(buf, "beta.lua"))
local ok, rerr = dired.refresh(buf)
H.eq(ok, true, "refresh ok: " .. tostring(rerr))
H.ok(dired.line_of(buf, "alpha.txt"), "hidden line returns after refresh")
H.eq(buf.saved_point, buf:line_to_byte(dired.line_of(buf, "beta.lua")), "point on same entry name")
H.eq(buf.dired.marks["alpha.txt"], "*", "mark kept across refresh")
H.eq(dired.marked(buf, "*", { fallback = false })[1].name, "alpha.txt", "marked after refresh")

-- fallback: same line when point is on header
buf.saved_point = buf:line_to_byte(1)
H.eq(dired.refresh(buf), true, "refresh 2")
H.eq(buf.saved_point, buf:line_to_byte(1), "point stays same line when no entry")

dired.set_mark(buf, alpha, nil)

---------------------------------------------------------------------------
-- after_readin hook
---------------------------------------------------------------------------
local hook_calls = {}
local hook_fn = function(b) hook_calls[#hook_calls + 1] = b end
hooks.add("dired_after_readin", hook_fn)
H.eq(dired.refresh(buf), true, "refresh for hook")
dired.open(dir)
H.ok(#hook_calls >= 2 and hook_calls[#hook_calls] == buf, "after_readin hook called")
hooks.remove("dired_after_readin", hook_fn)

---------------------------------------------------------------------------
-- open errors, refresh errors
---------------------------------------------------------------------------
local missing = norm .. "/does_not_exist"
local bad, oerr = dired.open(missing)
H.eq(bad, nil, "open missing returns nil")
H.ok(oerr ~= nil and oerr:find("not_found", 1, true), "open missing err: " .. tostring(oerr))
H.eq(dired.buffer_for(missing), nil, "no buffer created on error")

local notdir, nderr = dired.open(norm .. "/alpha.txt")
H.eq(notdir, nil, "open file returns nil")
H.ok(nderr ~= nil and nderr:find("not a directory", 1, true), "open file err: " .. tostring(nderr))

local perm_dir = norm .. "/noperm"
sh("mkdir -p '" .. perm_dir .. "'")
sh("chmod 000 '" .. perm_dir .. "'")
local pbuf, perr = dired.open(perm_dir)
H.eq(pbuf, nil, "open unreadable dir returns nil")
H.eq(perr, perm_dir .. ": perm", "open unreadable dir err")
sh("chmod 755 '" .. perm_dir .. "'")

local gone_dir = norm .. "/gone"
sh("mkdir -p '" .. gone_dir .. "'")
local gone_buf = dired.open(gone_dir)
H.ok(gone_buf ~= nil, "open gone_dir")
local gone_text = gone_buf:text()
sh("rmdir '" .. gone_dir .. "'")
local rok, rerr2 = dired.refresh(gone_buf)
H.eq(rok, nil, "refresh error returns nil")
H.ok(rerr2 ~= nil and rerr2:find("not_found", 1, true), "refresh err: " .. tostring(rerr2))
H.eq(gone_buf:text(), gone_text, "old listing kept on error")
buffer.kill(gone_buf)

---------------------------------------------------------------------------
-- two windows on one Dired buffer: refresh keeps each view's point
---------------------------------------------------------------------------
do
  local main_win = window.current()
  local prev_buf = main_win.view.buf
  window.set_buffer(main_win, buf)
  local w2 = window.split("below")
  local v1, v2 = main_win.view, w2.view
  H.ok(v1.buf == buf and v2.buf == buf, "two windows show dired buffer")
  v1:set_point(buf:line_to_byte(dired.line_of(buf, "alpha.txt")))
  v2:set_point(buf:line_to_byte(dired.line_of(buf, "link")))
  buf.saved_point = buf:line_to_byte(dired.line_of(buf, "beta.lua"))
  H.eq(dired.refresh(buf), true, "refresh with two views")
  H.eq(v1:point(), buf:line_to_byte(dired.line_of(buf, "alpha.txt")), "view 1 point kept by name")
  H.eq(v2:point(), buf:line_to_byte(dired.line_of(buf, "link")), "view 2 point kept by name")
  H.eq(buf.saved_point, buf:line_to_byte(dired.line_of(buf, "beta.lua")), "saved_point kept by name")
  window.delete(w2)
  window.set_buffer(main_win, prev_buf)
end

---------------------------------------------------------------------------
-- perf regression: set_mark must touch one line, not re-render the listing
---------------------------------------------------------------------------
do
  local perf_dir = "build/t_dired_perf_" .. tostring(os.time()) .. "_" .. tostring(math.random(100000, 999999))
  sh("mkdir -p '" .. perf_dir .. "'")
  for i = 1, 2000 do
    local f = assert(io.open(string.format("%s/file_%05d.txt", perf_dir, i), "wb"))
    f:close()
  end
  local pbuf = assert(dired.open(perf_dir))
  local target = dired.entries(pbuf)[1000]
  local t0 = os.clock()
  H.eq(dired.refresh(pbuf), true, "perf refresh")
  local refresh_cost = os.clock() - t0
  local niter = 5
  local t1 = os.clock()
  for i = 1, niter do
    dired.set_mark(pbuf, target, (i % 2 == 0) and "*" or " ")
  end
  local mark_cost = (os.clock() - t1) / niter
  H.ok(mark_cost < 0.005, "set_mark must stay under 5 ms: " .. tostring(mark_cost * 1000) .. " ms")
  H.ok(refresh_cost >= mark_cost * 20, string.format(
    "set_mark must be >= 20x cheaper than refresh: mark %.3f ms, refresh %.3f ms",
    mark_cost * 1000, refresh_cost * 1000))
  buffer.kill(pbuf)
  sh("rm -rf '" .. perf_dir .. "'")
end

---------------------------------------------------------------------------
-- cleanup
---------------------------------------------------------------------------
buffer.kill(buf)
sh("rm -rf '" .. dir .. "'")
