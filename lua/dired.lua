-- dired: directory listings as buffers (core; commands live in cmd/dired.lua, wdired in
-- cmd/wdired.lua). No key bindings here.
--
-- Frozen interface (0.4 contract):
--   dired.normalize(dir) -> abs        expands "~", makes absolute (cwd), removes "." / ".." / "//"
--                                      and the trailing "/" (except for "/")
--   dired.join(dir, name) -> path
--   dired.read(dir) -> entries | nil, err
--     entry: { name, path, type ("file"|"dir"|"symlink"|"fifo"|"socket"|"char"|"block"|"other"),
--              mode, nlink, uid, gid, size, mtime_ns, target (symlinks), target_is_dir
--              (symlinks: true|false|nil = dangling), hidden (name starts with ".") }
--   dired.open(dir, opts?) -> buf | nil, err
--                                      reuses the live buffer listing `dir`, else creates one:
--                                      name = basename .. "/" (uniquified by buffer.lua), special,
--                                      read_only, major mode "dired-mode" when defined, buf.dired
--                                      state set; opts.select = name puts saved_point on that line.
--                                      Returns nil and "<dir>: <reason>" when missing/unreadable/
--                                      not a directory (no buffer is created).
--   dired.refresh(buf) -> true | nil, err
--                                      re-reads and re-renders; keeps marks, hidden lines dropped,
--                                      point stays on the same entry name (else same line); on
--                                      error the old listing is kept
--   dired.buffer_for(dir) -> buf|nil
--   dired.entries(buf) -> entries      in display order (after filters and sort)
--   dired.entry_at(buf, pos) -> entry|nil, line
--   dired.line_of(buf, name) -> line|nil
--   dired.name_range(buf, line) -> start, finish   byte range of the (escaped) name on that line
--   dired.marked(buf, char?, opts?) -> entries   entries with mark `char` (default "*"); none marked:
--                                      the entry at point (C/R/D semantics) unless
--                                      opts.fallback == false
--   dired.set_mark(buf, entry, char|nil)   " " / nil unmarks; "*" mark, "D" flag, any char
--   dired.hide(buf, entry)             removes the line until the next refresh (k)
--   dired.set_option(buf, key, value)  buffer-local view option ("sort", "dirs_first",
--                                      "show_hidden", "hide_details", "columns"); re-renders
--   dired.escape_name(name) -> text, editable   "\n" -> "\\n", invalid UTF-8 -> "\\xNN";
--                                      editable = false when anything was escaped
--   Registries (users add their own):
--     dired.columns[name] = fn(entry, ctx) -> text, face|nil   ctx = { buf, now_ns, options }
--       built-ins: mark, mode, nlink, owner, group, size, mtime, name
--     dired.sorters[name] = fn(a, b) -> bool          built-ins: name, time, size, extension
--     dired.filters[name] = fn(entry, options) -> keep   built-in: hidden
--   Hooks: "dired_after_readin"(buf)
--   Vars: dired_columns, dired_hide_details, dired_sort, dired_dirs_first, dired_show_hidden,
--         dired_size_format ("human"|"bytes"), dired_time_format
--   Faces: dired_directory, dired_symlink, dired_broken_symlink, dired_executable, dired_hidden,
--          dired_marked, dired_flagged, dired_header, dired_details
--   Buffer layout: line 0 "  <dir>:", line 1 "  total <n>", then one line per entry:
--          "<mark> <columns separated by one space, padded per column> <name>[ -> <target>]"
--   buf.dired = { dir, options, entries, lines (line -> entry), marks (name -> char), ... }
local core = require "core"
local buffer = require "buffer"
local edit = require "edit"
local decor = require "decor"
local faces = require "faces"
local hooks = require "hooks"
local modes = require "modes"
local vars = require "vars"

local M = {}

---------------------------------------------------------------------------
-- Settings and faces
---------------------------------------------------------------------------

vars.define("dired_columns", {
  default = { "mark", "mode", "nlink", "owner", "group", "size", "mtime", "name" },
  type = "table",
  doc = "Columns shown in Dired listings, in order.",
})
vars.define("dired_hide_details", {
  default = false,
  type = "boolean",
  doc = "Hide the detail columns in Dired listings.",
})
vars.define("dired_sort", {
  default = "name",
  type = "string",
  doc = "Default Dired sort order (a key of dired.sorters).",
})
vars.define("dired_dirs_first", {
  default = true,
  type = "boolean",
  doc = "List directories before files in Dired.",
})
vars.define("dired_show_hidden", {
  default = true,
  type = "boolean",
  doc = "Show dotfiles in Dired listings.",
})
vars.define("dired_size_format", {
  default = "human",
  type = { enum = { "human", "bytes" } },
  doc = "How Dired prints file sizes: human (ls -h style) or bytes.",
})
vars.define("dired_time_format", {
  default = "%Y-%m-%d %H:%M",
  type = "string",
  doc = "strftime format for the Dired mtime column.",
})

faces.define("dired_directory", { fg = 0x78aae6, inherit = "default" },
  "Directories in Dired listings.")
faces.define("dired_symlink", { fg = 0x56b6c2, inherit = "default" },
  "Symbolic links in Dired listings.")
faces.define("dired_broken_symlink", { fg = 0xe67878, inherit = "default" },
  "Dangling symbolic links in Dired listings.")
faces.define("dired_executable", { fg = 0x98c379, inherit = "default" },
  "Executable files in Dired listings.")
faces.define("dired_hidden", { fg = 0x626476, inherit = "default" },
  "Hidden (dotfile) entries in Dired listings.")
faces.define("dired_marked", { fg = 0xebbe64, inherit = "default" },
  "Marked entries in Dired listings.")
faces.define("dired_flagged", { fg = 0xe67878, inherit = "default" },
  "Entries flagged for deletion in Dired listings.")
faces.define("dired_header", { fg = 0xdcd2b4, inherit = "heading" },
  "Directory and total header lines in Dired listings.")
faces.define("dired_details", { inherit = "shadow" },
  "Detail columns (mode, ownership, size, time) in Dired listings.")

---------------------------------------------------------------------------
-- Paths and names
---------------------------------------------------------------------------

local function cwd()
  local p = os.getenv("PWD")
  if p and p ~= "" then return p end
  local f = io.popen("pwd")
  if not f then return "." end
  local s = f:read("*l")
  f:close()
  return s or "."
end

-- Splits `path` into segments, resolving "." and ".."; returns segments for an absolute path.
local function split_abs(path)
  local parts = {}
  for seg in path:gmatch("[^/]+") do
    if seg == ".." then
      if #parts > 0 then parts[#parts] = nil end
    elseif seg ~= "." then
      parts[#parts + 1] = seg
    end
  end
  return parts
end

function M.normalize(dir)
  local path = dir == nil and "" or tostring(dir)
  if path == "~" or path:sub(1, 2) == "~/" then
    local home = os.getenv("HOME") or "~"
    path = home .. path:sub(2)
  end
  if path == "" then path = cwd() end
  if path:sub(1, 1) ~= "/" then
    local base = cwd()
    path = base == "/" and ("/" .. path) or (base .. "/" .. path)
  end
  local parts = split_abs(path)
  if #parts == 0 then return "/" end
  return "/" .. table.concat(parts, "/")
end

function M.join(dir, name)
  if dir == "/" then return "/" .. name end
  local base = dir:gsub("/+$", "")
  return base .. "/" .. name
end

local function is_utf8_cont(b)
  return b ~= nil and b >= 0x80 and b <= 0xBF
end

-- Length of the valid UTF-8 sequence starting at i, or nil when the bytes there are invalid.
local function utf8_seq_len(s, i)
  local b = s:byte(i)
  if b < 0x80 then return 1 end
  if b >= 0xC2 and b <= 0xDF then
    return is_utf8_cont(s:byte(i + 1)) and 2 or nil
  elseif b >= 0xE0 and b <= 0xEF then
    local b2, b3 = s:byte(i + 1), s:byte(i + 2)
    if not is_utf8_cont(b2) or not is_utf8_cont(b3) then return nil end
    if b == 0xE0 and b2 < 0xA0 then return nil end
    if b == 0xED and b2 > 0x9F then return nil end
    return 3
  elseif b >= 0xF0 and b <= 0xF4 then
    local b2, b3, b4 = s:byte(i + 1), s:byte(i + 2), s:byte(i + 3)
    if not is_utf8_cont(b2) or not is_utf8_cont(b3) or not is_utf8_cont(b4) then return nil end
    if b == 0xF0 and b2 < 0x90 then return nil end
    if b == 0xF4 and b2 > 0x8F then return nil end
    return 4
  end
  return nil
end

function M.escape_name(name)
  local s = tostring(name)
  -- Fast path: no newline and no non-ASCII byte means nothing to escape.
  if not s:find("[\n\128-\255]") then return s, true end
  local out = {}
  local editable = true
  local i = 1
  local n = #s
  while i <= n do
    local b = s:byte(i)
    if b == 10 then
      out[#out + 1] = "\\n"
      editable = false
      i = i + 1
    else
      local len = utf8_seq_len(s, i)
      if len then
        out[#out + 1] = s:sub(i, i + len - 1)
        i = i + len
      else
        out[#out + 1] = string.format("\\x%02x", b)
        editable = false
        i = i + 1
      end
    end
  end
  return table.concat(out), editable
end

---------------------------------------------------------------------------
-- Reading directories
---------------------------------------------------------------------------

function M.read(dir)
  local abs = M.normalize(dir)
  local names, err = core.file.list(abs)
  if not names then return nil, err end
  local entries = {}
  local prefix = abs == "/" and "/" or (abs .. "/")
  local lstat = core.file.lstat
  for i = 1, #names do
    local name = names[i]
    if name:byte(#name) == 47 then name = name:sub(1, -2) end
    if name ~= "" then
      local path = prefix .. name
      local entry = lstat(path)
      if entry then
        entry.name = name
        entry.path = path
        entry.hidden = name:byte(1) == 46
        if entry.type == "symlink" then
          entry.target = core.file.readlink(path)
        end
        entries[#entries + 1] = entry
      end
    end
  end
  return entries
end

---------------------------------------------------------------------------
-- Columns, sorters, filters
---------------------------------------------------------------------------

local DETAIL_COLUMNS = {
  mode = true, nlink = true, owner = true, group = true, size = true, mtime = true,
}

local TYPE_CHARS = {
  file = "-", dir = "d", symlink = "l", fifo = "p", socket = "s",
  char = "c", block = "b", other = "?",
}

local function triad(m, rd, wr, ex, special, set_exec, set_nonexec)
  local out = bit.band(m, rd) ~= 0 and "r" or "-"
  out = out .. (bit.band(m, wr) ~= 0 and "w" or "-")
  if bit.band(m, special) ~= 0 then
    out = out .. (bit.band(m, ex) ~= 0 and set_exec or set_nonexec)
  else
    out = out .. (bit.band(m, ex) ~= 0 and "x" or "-")
  end
  return out
end

local mode_cache = {}

local function mode_string(entry)
  local by_type = mode_cache[entry.type]
  if not by_type then
    by_type = {}
    mode_cache[entry.type] = by_type
  end
  local m = entry.mode or 0
  local s = by_type[m]
  if s then return s end
  local ch = TYPE_CHARS[entry.type] or "?"
  s = ch
    .. triad(m, 0x100, 0x080, 0x040, 0x800, "s", "S")
    .. triad(m, 0x020, 0x010, 0x008, 0x400, "s", "S")
    .. triad(m, 0x004, 0x002, 0x001, 0x200, "t", "T")
  by_type[m] = s
  return s
end

local SIZE_UNITS = { "K", "M", "G", "T", "P" }

local function format_size(n, fmt)
  n = tonumber(n) or 0
  if fmt == "bytes" then return tostring(n) end
  if n < 1024 then return tostring(n) end
  local v, i = n / 1024, 1
  while v >= 1024 and i < #SIZE_UNITS do
    v = v / 1024
    i = i + 1
  end
  if v < 9.95 then return string.format("%.1f%s", v, SIZE_UNITS[i]) end
  return string.format("%d%s", math.ceil(v), SIZE_UNITS[i])
end

local mtime_cached_secs, mtime_cached_fmt, mtime_cached_text
local size_cached_n, size_cached_fmt, size_cached_text
local nlink_cache = {}
local function entry_face(entry)
  if entry.type == "symlink" then
    if entry.target_is_dir == nil then return "dired_broken_symlink" end
    return "dired_symlink"
  elseif entry.type == "dir" then
    return "dired_directory"
  elseif entry.type == "file" and (bit.band(entry.mode or 0, 0x49) ~= 0) then
    return "dired_executable"
  elseif entry.hidden then
    return "dired_hidden"
  end
  return nil
end

local function sort_by_name(a, b) return a.name < b.name end

M.columns = {
  mark = function(entry, ctx)
    local state = ctx.buf.dired
    local ch = state and state.marks[entry.name]
    return ch or " "
  end,
  mode = function(entry) return mode_string(entry) end,
  nlink = function(entry)
    local n = entry.nlink or 0
    local s = nlink_cache[n]
    if not s then
      s = tostring(n)
      nlink_cache[n] = s
    end
    return s
  end,
  owner = function(entry) return core.file.user_name(entry.uid or 0) end,
  group = function(entry) return core.file.group_name(entry.gid or 0) end,
  size = function(entry, ctx)
    local n = tonumber(entry.size) or 0
    local fmt = ctx.options.size_format
    if n == size_cached_n and fmt == size_cached_fmt then return size_cached_text end
    local text = format_size(n, fmt)
    size_cached_n, size_cached_fmt, size_cached_text = n, fmt, text
    return text
  end,
  mtime = function(entry, ctx)
    local secs = math.floor(tonumber(entry.mtime_ns) / 1e9)
    local fmt = ctx.options.time_format
    if secs == mtime_cached_secs and fmt == mtime_cached_fmt then
      return mtime_cached_text
    end
    local text = os.date(fmt, secs)
    mtime_cached_secs, mtime_cached_fmt, mtime_cached_text = secs, fmt, text
    return text
  end,
  name = function(entry)
    local text = M.escape_name(entry.name)
    if entry.type == "symlink" and entry.target ~= nil then
      text = text .. " -> " .. M.escape_name(entry.target)
    end
    return text, entry_face(entry)
  end,
}

local builtin_name_column = M.columns.name

local function extension(name)
  return name:match("^.*%.(.+)$") or ""
end

M.sorters = {
  name = sort_by_name,
  time = function(a, b)
    if a.mtime_ns ~= b.mtime_ns then return a.mtime_ns > b.mtime_ns end
    return a.name < b.name
  end,
  size = function(a, b)
    if a.size ~= b.size then return a.size > b.size end
    return a.name < b.name
  end,
  extension = function(a, b)
    local ea, eb = extension(a.name), extension(b.name)
    if ea ~= eb then return ea < eb end
    return a.name < b.name
  end,
}

M.filters = {
  hidden = function(entry, options)
    if options.show_hidden then return true end
    return not entry.hidden
  end,
}

---------------------------------------------------------------------------
-- Rendering
---------------------------------------------------------------------------

local function read_options()
  local cols = vars.get("dired_columns")
  local copy = {}
  if type(cols) == "table" then
    for i = 1, #cols do copy[i] = cols[i] end
  end
  return {
    columns = copy,
    hide_details = vars.get("dired_hide_details"),
    sort = vars.get("dired_sort"),
    dirs_first = vars.get("dired_dirs_first"),
    show_hidden = vars.get("dired_show_hidden"),
    size_format = vars.get("dired_size_format"),
    time_format = vars.get("dired_time_format"),
  }
end

local function is_dir_entry(entry)
  return entry.type == "dir" or (entry.type == "symlink" and entry.target_is_dir == true)
end

local function display_entries(state)
  local out = {}
  local filters = {}
  for _, filter in pairs(M.filters) do filters[#filters + 1] = filter end
  local nfilters = #filters
  local all = state.all
  local hidden = state.hidden
  local options = state.options
  for i = 1, #all do
    local entry = all[i]
    if not hidden[entry.name] then
      local keep = true
      for f = 1, nfilters do
        if not filters[f](entry, options) then
          keep = false
          break
        end
      end
      if keep then out[#out + 1] = entry end
    end
  end
  local sorter = M.sorters[options.sort] or M.sorters.name
  local dirs_first = options.dirs_first
  if sorter == sort_by_name then
    table.sort(out, function(a, b) return a.name < b.name end)
    if dirs_first then
      local dirs, rest = {}, {}
      for i = 1, #out do
        local e = out[i]
        local t = e.type
        if t == "dir" or (t == "symlink" and e.target_is_dir == true) then
          dirs[#dirs + 1] = e
        else
          rest[#rest + 1] = e
        end
      end
      local nd = #dirs
      for i = 1, nd do out[i] = dirs[i] end
      for i = 1, #rest do out[nd + i] = rest[i] end
    end
  else
    local dir_of = {}
    if dirs_first then
      for i = 1, #out do
        local e = out[i]
        local t = e.type
        dir_of[e] = t == "dir" or (t == "symlink" and e.target_is_dir == true)
      end
    end
    table.sort(out, function(a, b)
      if dirs_first then
        local da, db = dir_of[a], dir_of[b]
        if da ~= db then return da end
      end
      return sorter(a, b)
    end)
  end
  return out
end

local function current_view_for(buf)
  local view = package.loaded["view"]
  if not view then return nil end
  local v = view.current()
  if v and v.buf == buf then return v end
  return nil
end

local function point_of(buf)
  local v = current_view_for(buf)
  if v then return v:point() end
  return buf.saved_point or 0
end

local function set_point(buf, pos)
  buf.saved_point = pos
  local v = current_view_for(buf)
  if v then v:set_point(pos) end
end

-- Every view currently showing buf: all window views plus the current view (which may be
-- independent of the window tree, e.g. the minibuffer).
local function views_showing(buf)
  local out = {}
  local seen = {}
  local window = package.loaded["window"]
  if window then
    local ok_list, wins = pcall(window.all)
    if ok_list and wins then
      for _, w in ipairs(wins) do
        local v = w.view or w
        if v and v.buf == buf and not seen[v] then
          seen[v] = true
          out[#out + 1] = v
        end
      end
    end
  end
  local v = current_view_for(buf)
  if v and not seen[v] then
    seen[v] = true
    out[#out + 1] = v
  end
  return out
end

-- Display width in characters: one per UTF-8 lead byte.
local function display_width(s)
  local w = #s
  if s:find("[\128-\255]") then
    w = 0
    for i = 1, #s do
      local b = s:byte(i)
      if b < 0x80 or b >= 0xC0 then w = w + 1 end
    end
  end
  return w
end

local function restore_line(state, old_name, old_line, max_line)
  local target_line = old_name and state.line_by_name[old_name]
  if not target_line then
    target_line = math.min(old_line, max_line)
  end
  return target_line
end

-- Which columns to render for the current options.
local function shown_columns(options)
  local shown = {}
  for _, name in ipairs(options.columns or {}) do
    if not (options.hide_details and DETAIL_COLUMNS[name]) then
      shown[#shown + 1] = name
    end
  end
  return shown
end

local function render(buf)
  local state = buf.dired
  local options = state.options
  local entries = display_entries(state)
  local marks = state.marks

  -- Remember the point of every view (and saved_point) before the text changes: the
  -- whole-buffer replace collapses every view marker to 0.
  local targets = {}
  local function remember(view, pos)
    if pos < 0 then pos = 0 elseif pos > buf:len() then pos = buf:len() end
    local old_line = buf:byte_to_line(pos)
    local old_entry = state.lines and state.lines[old_line]
    targets[#targets + 1] = {
      view = view, old_line = old_line, old_name = old_entry and old_entry.name,
    }
  end
  for _, v in ipairs(views_showing(buf)) do remember(v, v:point()) end
  remember(nil, buf.saved_point or 0)

  local cols = shown_columns(options)
  local ncols = #cols
  local ctx = { buf = buf, now_ns = os.time() * 1e9, options = options }

  local col_fns, col_texts, col_faces, col_widths, col_max = {}, {}, {}, {}, {}
  local mark_ci, name_ci, name_builtin
  for ci = 1, ncols do
    local colname = cols[ci]
    local fn = M.columns[colname]
    if not fn then error("dired: unknown column " .. tostring(colname), 2) end
    col_fns[ci] = fn
    col_texts[ci], col_faces[ci], col_widths[ci], col_max[ci] = {}, {}, {}, 0
    if colname == "mark" then mark_ci = ci end
    if colname == "name" then
      name_ci = ci
      name_builtin = fn == builtin_name_column
    end
  end

  -- Cell values and sizes, one array per column (no per-cell structures).
  local nentries = #entries
  for ci = 1, ncols do
    local fn = col_fns[ci]
    local texts, faces, widths = {}, {}, {}
    local maxw = 0
    for i = 1, nentries do
      local text, face = fn(entries[i], ctx)
      if type(text) ~= "string" then text = tostring(text or "") end
      texts[i] = text
      faces[i] = face
      local w = display_width(text)
      widths[i] = w
      if maxw < w then maxw = w end
    end
    col_texts[ci], col_faces[ci], col_widths[ci], col_max[ci] = texts, faces, widths, maxw
  end

  local lines, spans = {}, {}
  lines[1] = "  " .. state.dir .. ":"
  lines[2] = "  total " .. tostring(#entries)
  local header2_start = #lines[1] + 1
  local offset = header2_start + #lines[2] + 1
  local name_ranges, line_metas, new_lines, new_line_by_name = {}, {}, {}, {}
  local parts = {}
  local pad_cache = {}

  for i = 1, #entries do
    local entry = entries[i]
    local line_index = i + 1 -- line 0 and 1 are headers
    local line_start = offset
    local rel = 0
    local mark = marks[entry.name]
    local mark_face
    if mark then
      mark_face = mark == "D" and "dired_flagged" or "dired_marked"
    end
    local meta = {}
    local detail_span
    for ci = 1, ncols do
      local text = col_texts[ci][i]
      local cell_len = #text
      local pad = 0
      if ci < ncols then pad = col_max[ci] - col_widths[ci][i] end
      local padded
      if pad > 0 then
        local spaces = pad_cache[pad]
        if not spaces then
          spaces = string.rep(" ", pad)
          pad_cache[pad] = spaces
        end
        padded = text .. spaces
      else
        padded = text
      end
      parts[ci] = padded
      local colname = cols[ci]
      local base_face = col_faces[ci][i]
      local face = base_face
      if mark_face and (ci == mark_ci or ci == name_ci) then face = mark_face end
      if not face and DETAIL_COLUMNS[colname] then face = "dired_details" end
      local abs_start = line_start + rel
      if face and cell_len > 0 then
        local finish = abs_start + cell_len
        if face == "dired_details" and detail_span then
          detail_span.finish = finish
        else
          local sp = { start = abs_start, finish = finish, face = face }
          spans[#spans + 1] = sp
          if face == "dired_details" then detail_span = sp else detail_span = nil end
        end
      elseif face and face ~= "dired_details" then
        detail_span = nil
      end
      if ci == mark_ci then
        meta.mark_start, meta.mark_len, meta.mark_face = abs_start, cell_len, base_face
      elseif ci == name_ci then
        meta.name_start, meta.name_len, meta.name_face = abs_start, cell_len, base_face
        local esc_len
        if name_builtin and not (entry.type == "symlink" and entry.target ~= nil) then
          esc_len = cell_len
        else
          local esc = M.escape_name(entry.name)
          esc_len = #esc
        end
        meta[1], meta[2] = abs_start, abs_start + esc_len
        name_ranges[line_index] = meta
      end
      rel = rel + #padded + 1
    end
    local line_text = table.concat(parts, " ")
    lines[line_index + 1] = line_text
    offset = line_start + #line_text + 1
    new_lines[line_index] = entry
    new_line_by_name[entry.name] = line_index
    line_metas[line_index] = meta
  end

  spans[#spans + 1] = { start = 0, finish = #lines[1], face = "dired_header" }
  spans[#spans + 1] = {
    start = header2_start, finish = header2_start + #lines[2], face = "dired_header",
  }

  local narrow = package.loaded.narrow
  if narrow and narrow.widen then narrow.widen(buf) end
  local text = table.concat(lines, "\n")
  buffer.with_writable(buf, function()
    edit.replace(buf, 0, buf:len(), text, { undo = false, force = true })
  end)

  state.entries = entries
  state.lines = new_lines
  state.line_by_name = new_line_by_name
  state.name_ranges = name_ranges
  state.line_meta = line_metas

  decor.set(buf, "dired", spans)

  local max_line = math.max(0, buf:line_count() - 1)
  for _, t in ipairs(targets) do
    local pos = buf:line_to_byte(restore_line(state, t.old_name, t.old_line, max_line))
    if t.view then
      t.view:set_point(pos)
    else
      buf.saved_point = pos
    end
  end
end

local function refresh_with(buf, raw_entries)
  local state = buf.dired
  local marks = state.marks
  if next(marks) then
    local seen = {}
    for i = 1, #raw_entries do seen[raw_entries[i].name] = true end
    for name in pairs(marks) do
      if not seen[name] then marks[name] = nil end
    end
  end
  state.all = raw_entries
  state.hidden = {}
  render(buf)
end

local function error_message(dir, err)
  local reason = tostring(err)
  if err == "is_dir" then reason = "not a directory" end
  return dir .. ": " .. reason
end

---------------------------------------------------------------------------
-- Public buffer API
---------------------------------------------------------------------------

function M.buffer_for(dir)
  local abs = M.normalize(dir)
  for _, buf in ipairs(buffer.list()) do
    if buf.alive and buf.dired and buf.dired.dir == abs then return buf end
  end
  return nil
end

function M.open(dir, opts)
  opts = opts or {}
  local abs = M.normalize(dir)
  local entries, err = M.read(abs)
  if not entries then return nil, error_message(abs, err) end
  local buf = M.buffer_for(abs)
  if buf then
    refresh_with(buf, entries)
  else
    local base = abs == "/" and "/" or (abs:match("([^/]+)$") or "/")
    local name = abs == "/" and "/" or (base .. "/")
    buf = buffer.new(name, { special = true, read_only = true })
    buf.dired = {
      dir = abs,
      options = read_options(),
      all = {},
      entries = {},
      lines = {},
      line_by_name = {},
      name_ranges = {},
      line_meta = {},
      marks = {},
      hidden = {},
    }
    refresh_with(buf, entries)
  end
  if buf.major_mode ~= "dired-mode" and modes.get_major("dired-mode") then
    modes.set_major(buf, "dired-mode")
  end
  if opts.select then
    local line = M.line_of(buf, opts.select)
    if line then set_point(buf, buf:line_to_byte(line)) end
  end
  hooks.run("dired_after_readin", buf)
  return buf
end

function M.refresh(buf)
  local state = buf and buf.dired
  if not state then return nil, "not a dired buffer" end
  local entries, err = M.read(state.dir)
  if not entries then return nil, error_message(state.dir, err) end
  refresh_with(buf, entries)
  hooks.run("dired_after_readin", buf)
  return true
end

function M.entries(buf)
  local state = buf and buf.dired
  return state and state.entries or {}
end

function M.entry_at(buf, pos)
  local state = buf and buf.dired
  if not state then return nil end
  if pos == nil then pos = point_of(buf) end
  if pos < 0 then pos = 0 elseif pos > buf:len() then pos = buf:len() end
  local line = buf:byte_to_line(pos)
  return state.lines[line], line
end

function M.line_of(buf, name)
  local state = buf and buf.dired
  if not state or not state.line_by_name then return nil end
  return state.line_by_name[name]
end

function M.name_range(buf, line)
  local state = buf and buf.dired
  if not state or not state.name_ranges then return nil end
  local r = state.name_ranges[line]
  if not r then return nil end
  return r[1], r[2]
end

local function entry_name(entry)
  if type(entry) == "table" then return entry.name end
  return entry
end

function M.marked(buf, char, opts)
  local state = buf and buf.dired
  if not state then return {} end
  char = char or "*"
  local out = {}
  for _, entry in ipairs(state.entries) do
    if state.marks[entry.name] == char then out[#out + 1] = entry end
  end
  local fallback = not (opts and opts.fallback == false)
  if #out == 0 and fallback then
    local entry = M.entry_at(buf)
    if entry then out[1] = entry end
  end
  return out
end

local function replace_line_span(buf, start, len, face)
  if not start or len <= 0 then return end
  local finish = start + len
  if face then
    decor.replace_range(buf, "dired", start, finish, {
      { start = start, finish = finish, face = face },
    })
  else
    decor.replace_range(buf, "dired", start, finish, {})
  end
end

function M.set_mark(buf, entry, char)
  local state = buf and buf.dired
  if not state then return end
  local name = entry_name(entry)
  if not name then return end
  local mark = char
  if mark == " " then mark = nil end
  local old = state.marks[name]
  if old == mark then return end
  state.marks[name] = mark

  local line = state.line_by_name[name]
  local meta = line and state.line_meta and state.line_meta[line]
  if not meta then return end

  local mark_face
  if mark then
    mark_face = mark == "D" and "dired_flagged" or "dired_marked"
  end
  local mark_base = meta.mark_face
  if meta.mark_start then
    local ctx = { buf = buf, now_ns = os.time() * 1e9, options = state.options }
    local text, face = M.columns.mark(state.lines[line], ctx)
    if type(text) ~= "string" then text = tostring(text or "") end
    if #text ~= meta.mark_len then
      render(buf)
      return
    end
    if face then mark_base = face end
    meta.mark_face = mark_base
    if meta.mark_len > 0 and buf:read(meta.mark_start, meta.mark_len) ~= text then
      buffer.with_writable(buf, function()
        edit.replace(buf, meta.mark_start, meta.mark_start + meta.mark_len, text,
          { undo = false, force = true })
      end)
    end
  end

  replace_line_span(buf, meta.mark_start, meta.mark_len, mark_face or mark_base)
  replace_line_span(buf, meta.name_start, meta.name_len, mark_face or meta.name_face)
end

function M.hide(buf, entry)
  local state = buf and buf.dired
  if not state then return end
  local name = entry_name(entry)
  if not name then return end
  state.hidden[name] = true
  local line = state.line_by_name[name]
  if not line then return end

  -- Views (and saved_point) inside the removed line move to the line that takes its place,
  -- matching a fresh render's line-based restore.
  local views = {}
  for _, v in ipairs(views_showing(buf)) do
    if buf:byte_to_line(v:point()) == line then views[#views + 1] = v end
  end
  local saved = buf.saved_point or 0
  local saved_hit = buf:byte_to_line(saved) == line
  if saved_hit then saved = 0 end

  local line_start = buf:line_to_byte(line)
  local line_text = buf:line_text(line)
  local line_len = #line_text
  local line_count = buf:line_count()
  local dstart, dfinish
  if line == line_count - 1 then
    dstart, dfinish = line_start - 1, line_start + line_len
  else
    dstart, dfinish = line_start, line_start + line_len + 1
  end
  local removed = dfinish - dstart
  buffer.with_writable(buf, function()
    edit.replace(buf, dstart, dfinish, "", { undo = false, force = true })
  end)

  local max_line = line_count - 1
  state.line_by_name[name] = nil
  for l = line, max_line - 1 do
    local e = state.lines[l + 1]
    state.lines[l] = e
    state.line_by_name[e.name] = l
    local nr = state.name_ranges[l + 1]
    if nr then
      nr[1], nr[2] = nr[1] - removed, nr[2] - removed
      state.name_ranges[l] = nr
    else
      state.name_ranges[l] = nil
    end
    local m = state.line_meta[l + 1]
    if m then
      if m.mark_start then m.mark_start = m.mark_start - removed end
      if m.name_start then m.name_start = m.name_start - removed end
      state.line_meta[l] = m
    else
      state.line_meta[l] = nil
    end
  end
  state.lines[max_line], state.name_ranges[max_line], state.line_meta[max_line] = nil, nil, nil
  table.remove(state.entries, line - 1)

  local target_pos = buf:line_to_byte(math.min(line, buf:line_count() - 1))
  for _, v in ipairs(views) do v:set_point(target_pos) end
  if saved_hit then
    buf.saved_point = target_pos
  elseif saved >= dfinish then
    buf.saved_point = saved - removed
  end
end

local SET_OPTION_KEYS = {
  sort = true, dirs_first = true, show_hidden = true, hide_details = true, columns = true,
  size_format = true, time_format = true,
}

function M.set_option(buf, key, value)
  local state = buf and buf.dired
  if not state then error("dired.set_option: not a dired buffer", 2) end
  if not SET_OPTION_KEYS[key] then
    error("dired.set_option: unknown option " .. tostring(key), 2)
  end
  state.options[key] = value
  render(buf)
end

return M
