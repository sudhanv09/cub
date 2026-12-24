-- vcs.patch: unified diffs as data, for staging parts of a file (Git) and for
-- choosing parts for the next commit (jj). Pure: no processes and no files.
--
-- A parsed diff has the same display lines as vcs.parse_diff plus, on every line
-- that came from the diff, `raw` (its 1-based line number in the text), `hunk` and
-- `op` ("+", "-", " ", or nil). A hunk knows whether all its lines were read and
-- whether the displayed selection can be patched.
--
-- Selecting lines: a set of raw line numbers of added and removed lines. In a
-- hunk, stage leaves an unselected added line out and turns an unselected removed
-- line into context; unstage does the other way round. Lines keep their "\ No
-- newline at end of file" marker, so applying either direction to a file gives
-- the same bytes Git would.
local M = {}

local NOTES = { "^Binary files ", "^old mode ", "^new mode ", "^rename ", "^copy " }

local function strip_cr(s) return (s:gsub("\r$", "")) end

local function split_ranges(token)
  local sign, start, count = token:match("^([+-])(%d+),?(%d*)$")
  if not sign then return nil end
  return sign, tonumber(start), count == "" and 1 or tonumber(count)
end

-- Parses the first file diff in `text`, showing at most `max` lines as
-- vcs.parse_diff does.
function M.parse(text, max)
  local lines, notes, hunks = {}, {}, {}
  local meta = {
    lines = lines, hunks = hunks, truncated = false, combined = false, binary = false,
    multi = false, new_mode = nil, deleted_mode = nil, old_mode = nil, mode = nil,
    index_old = nil, index_new = nil,
  }
  local len = #text
  local from, raw_no = 1, 0
  local columns, new_line
  local hunk, last_line, diff_headers = nil, nil, 0
  local stopped = false

  local function display(d, raw_line, raw_index)
    d.raw = raw_index
    if #lines < max then
      lines[#lines + 1] = d
    else
      stopped = true
    end
  end

  local function finish_hunk()
    if hunk then
      hunk.complete = (hunk.old_rem == 0 and hunk.new_rem == 0)
      hunk = nil
    end
  end

  while from <= len and not stopped do
    local nl = text:find("\n", from, true)
    local stop = nl and nl - 1 or len
    local raw_line = text:sub(from, stop)
    local next_from = nl and nl + 1 or len + 1
    raw_no = raw_no + 1
    local shown = strip_cr(raw_line)

    if raw_line:find("^diff ") then
      finish_hunk()
      columns, new_line, last_line = nil, nil, nil
      diff_headers = diff_headers + 1
      if diff_headers > 1 then meta.multi = true end
      local d = shown:match("^diff %-%-git ") and raw_line
      if d then
        local a, b = d:match("^diff %-%-git (.-) (.*)$")
        if a and b and a ~= b then meta.multi = meta.multi end
      end
    elseif raw_line:find("^@@+ ") then
      finish_hunk()
      local ats = raw_line:match("^(@@+) ")
      columns = #ats - 1
      if columns ~= 1 then meta.combined = true end
      new_line = tonumber(raw_line:match("%+(%d+)"))
      local old_token, new_token = raw_line:match("^@@ ([^ ]+) ([^ ]+) @@")
      local old_sign, old_start, old_count = split_ranges(old_token or "")
      local new_sign, new_start, new_count = split_ranges(new_token or "")
      local suffix = raw_line:match("^@@ .- @@(.*)$") or ""
      hunk = {
        index = #hunks + 1, old_start = old_start or 0, old_count = old_count or 0,
        new_start = new_start or 0, new_count = new_count or 0, suffix = suffix,
        lines = {}, old_rem = old_count or 0, new_rem = new_count or 0, complete = false,
      }
      if old_sign ~= "-" or new_sign ~= "+" then meta.combined = true end
      hunks[#hunks + 1] = hunk
      last_line = nil
      local d = { text = shown, kind = "hunk", line = math.max(new_line or 1, 1), hunk = hunk }
      display(d, raw_line, raw_no)
    elseif columns then
      if raw_line:byte(1) == 92 then -- "\ No newline at end of file"
        if last_line then
          last_line.marker = true
          last_line.marker_text = raw_line
        end
        display({
          text = shown, kind = nil, line = math.max(new_line or 1, 1), hunk = hunk,
          marker = true,
        }, raw_line, raw_no)
        last_line = nil
      else
        local prefix = raw_line:sub(1, columns)
        local kind = prefix:find("-", 1, true) and "removed"
          or prefix:find("+", 1, true) and "added" or nil
        local op = columns == 1 and raw_line:sub(1, 1) or nil
        local content = raw_line:sub(columns + 1)
        local line = {
          op = op, content = content, raw = raw_no, kind = kind,
          marker = false, marker_text = nil,
        }
        if hunk then
          hunk.lines[#hunk.lines + 1] = line
          if op == " " or op == "-" then hunk.old_rem = hunk.old_rem - 1 end
          if op == " " or op == "+" then hunk.new_rem = hunk.new_rem - 1 end
        end
        last_line = line
        local d = {
          text = shown, kind = kind, line = math.max(new_line or 1, 1),
          hunk = hunk, op = op, hunk_line = line,
        }
        display(d, raw_line, raw_no)
        if kind ~= "removed" and raw_line:byte(1) ~= 92 then
          new_line = (new_line or 1) + 1
        end
      end
    else
      for i = 1, #NOTES do
        if raw_line:find(NOTES[i]) then
          notes[#notes + 1] = { text = shown, line = 1, raw = raw_no }
          break
        end
      end
      local old_hash, new_hash, mode = raw_line:match("^index ([0-9a-f]+)%.%.([0-9a-f]+) ?([0-7]*)$")
      if old_hash then
        meta.index_old, meta.index_new = old_hash, new_hash
        if mode and mode ~= "" then meta.mode = mode end
      end
      local new_mode = raw_line:match("^new file mode (%d+)$")
      if new_mode then meta.new_mode = new_mode end
      local deleted_mode = raw_line:match("^deleted file mode (%d+)$")
      if deleted_mode then meta.deleted_mode = deleted_mode end
      local old_mode = raw_line:match("^old mode (%d+)$")
      if old_mode then meta.old_mode = old_mode end
      local mode = raw_line:match("^new mode (%d+)$")
      if mode then meta.mode = mode end
      if raw_line:find("^Binary files ") or raw_line == "GIT binary patch" then
        meta.binary = true
      end
    end

    if #lines >= max then
      if next_from <= len then
        -- If the next line is the marker of the hunk's last line, that hunk is
        -- not fully known just from what is shown.
        local nl2 = text:find("\n", next_from, true)
        local nxt = text:sub(next_from, nl2 and nl2 - 1 or len)
        if nxt:byte(1) == 92 then
          local h = #hunks > 0 and hunks[#hunks] or nil
          if h then h.complete = false end
        end
        meta.truncated = true
        lines[#lines + 1] = { text = "(diff cut after " .. max .. " lines)", line = 1 }
      end
      finish_hunk()
      break
    end
    from = next_from
  end
  finish_hunk()

  if #lines == 0 then lines = notes end
  if #lines == 0 then lines = { { text = "(no textual changes)", line = 1 } } end
  meta.lines = lines
  return meta
end

local function quote_path(s)
  local out = { '"' }
  for i = 1, #s do
    local b = s:byte(i)
    local c = string.char(b)
    if c == '"' or c == "\\" then out[#out + 1] = "\\" .. c
    elseif c == "\n" then out[#out + 1] = "\\n"
    elseif c == "\r" then out[#out + 1] = "\\r"
    elseif c == "\t" then out[#out + 1] = "\\t"
    elseif b < 32 or b >= 127 then out[#out + 1] = string.format("\\%03o", b)
    else out[#out + 1] = c
    end
  end
  out[#out + 1] = '"'
  return table.concat(out)
end

M.quote_path = quote_path

-- The transformed lines of one hunk in the direction of application. `stage` builds
-- a patch to apply forward; `unstage` builds the forward patch Git applies with
-- --reverse.
local function transform_hunk(h, selected, direction)
  local out = {}
  local old_count, new_count = 0, 0
  local any = false
  local function put(op, line)
    out[#out + 1] = { op = op, content = line.content, marker = line.marker, marker_text = line.marker_text }
    if op == " " or op == "-" then old_count = old_count + 1 end
    if op == " " or op == "+" then new_count = new_count + 1 end
  end
  for i = 1, #h.lines do
    local line = h.lines[i]
    local op = line.op
    local chosen = selected[line.raw]
    if op == " " then
      put(" ", line)
    elseif op == "+" then
      if chosen then
        any = true
        put("+", line)
      elseif direction == "unstage" then
        put(" ", line)
      end
    elseif op == "-" then
      if chosen then
        any = true
        put("-", line)
      elseif direction == "stage" then
        put(" ", line)
      end
    end
  end
  return out, old_count, new_count, any
end

local function hunk_has_selected(h, selected)
  for i = 1, #h.lines do
    local line = h.lines[i]
    if (line.op == "+" or line.op == "-") and selected[line.raw] then return true end
  end
  return false
end

local function hunk_header(h, old_count, new_count)
  local old_start, new_start = h.old_start, h.new_start
  if old_count > 0 and old_start == 0 then old_start = 1 end
  if new_count > 0 and new_start == 0 then new_start = 1 end
  return string.format("@@ -%d,%d +%d,%d @@%s", old_start, old_count, new_start, new_count, h.suffix or "")
end

-- Builds a patch in the displayed direction from selected added/removed lines.
-- opts: { path, header = "plain"|"new"|"deleted", mode }
function M.build(parsed, selected, direction, opts)
  if parsed.combined then return nil, "Combined diffs (conflicts) cannot be staged by parts" end
  if parsed.multi then return nil, "More than one file in the diff" end
  if parsed.binary then return nil, "Binary files cannot be staged by parts" end
  if not parsed.index_old then return nil, "The diff has no index information" end
  local parts = {}
  local any = false
  for i = 1, #parsed.hunks do
    local h = parsed.hunks[i]
    if hunk_has_selected(h, selected) then
      if not h.complete then
        return nil, "The diff is cut: the selected hunk is not fully shown"
      end
      local lines, old_count, new_count, had = transform_hunk(h, selected, direction)
      if had then
        any = true
        local buf = { hunk_header(h, old_count, new_count) .. "\n" }
        for j = 1, #lines do
          local l = lines[j]
          buf[#buf + 1] = l.op .. l.content .. "\n"
          if l.marker then buf[#buf + 1] = (l.marker_text or "\\ No newline at end of file") .. "\n" end
        end
        parts[#parts + 1] = table.concat(buf)
      end
    end
  end
  if not any then return nil, "No changed lines selected" end

  local path = opts.path
  local a = "a/" .. path
  local b = "b/" .. path
  local header = { "diff --git " .. quote_path(a) .. " " .. quote_path(b) .. "\n" }
  if opts.header == "new" then
    header[#header + 1] = "new file mode " .. (opts.mode or parsed.new_mode or "100644") .. "\n"
    header[#header + 1] = "--- /dev/null\n"
    header[#header + 1] = "+++ " .. quote_path(b) .. "\n"
  elseif opts.header == "deleted" then
    header[#header + 1] = "deleted file mode " .. (opts.mode or parsed.deleted_mode or "100644") .. "\n"
    header[#header + 1] = "--- " .. quote_path(a) .. "\n"
    header[#header + 1] = "+++ /dev/null\n"
  else
    header[#header + 1] = "--- " .. quote_path(a) .. "\n"
    header[#header + 1] = "+++ " .. quote_path(b) .. "\n"
  end
  return table.concat(header) .. table.concat(parts)
end

local function source_lines(text)
  local out = {}
  local from, len = 1, #text
  while from <= len do
    local nl = text:find("\n", from, true)
    if nl then
      out[#out + 1] = {
        raw = text:sub(from, nl), content = text:sub(from, nl - 1), has_nl = true,
      }
      from = nl + 1
    else
      out[#out + 1] = { raw = text:sub(from), content = text:sub(from), has_nl = false }
      break
    end
  end
  return out
end

-- Applies the stage transformation to the old side of `parsed` in `source_text`
-- and returns the new text. Used by jj, where the commit tree is built from the
-- parent's files. Hunks without a selected line are left as they are.
function M.apply_stage(parsed, selected, source_text)
  if parsed.combined then return nil, "Combined diffs cannot be chosen by parts" end
  local src = source_lines(source_text or "")
  local replacements = {}
  for i = 1, #parsed.hunks do
    local h = parsed.hunks[i]
    if hunk_has_selected(h, selected) then
      if not h.complete then
        return nil, "The diff is cut: the selected hunk is not fully shown"
      end
      -- Check the old side against the parent's text.
      for j = 1, #h.lines do
        local line = h.lines[j]
        if line.op == " " or line.op == "-" then
          local no_nl = line.marker and true or false
          local at = nil
          -- positions are counted below
        end
      end
      local old_index = h.old_start
      for j = 1, #h.lines do
        local line = h.lines[j]
        if line.op == " " or line.op == "-" then
          local s = src[old_index]
          local want_nl = not line.marker
          if not s or s.content ~= line.content or s.has_nl ~= want_nl then
            return nil, "The file changed since the diff was shown"
          end
          old_index = old_index + 1
        end
      end
      local lines, old_count, new_count = transform_hunk(h, selected, "stage")
      local out = {}
      for j = 1, #lines do
        local l = lines[j]
        if l.op == " " or l.op == "+" then
          out[#out + 1] = l.content .. (l.marker and "" or "\n")
        end
      end
      local first, last
      if h.old_count > 0 then
        first, last = h.old_start, h.old_start + h.old_count - 1
        if first < 1 or last > #src then return nil, "The file changed since the diff was shown" end
      else
        first, last = h.old_start + 1, h.old_start
      end
      replacements[#replacements + 1] = { first = first, last = last, text = table.concat(out) }
    end
  end
  if #replacements == 0 then return source_text or "" end
  table.sort(replacements, function(a, b) return a.first < b.first end)
  local result, at = {}, 1
  for _, r in ipairs(replacements) do
    while at < r.first do
      result[#result + 1] = src[at].raw
      at = at + 1
    end
    result[#result + 1] = r.text
    at = r.last + 1
  end
  while at <= #src do
    result[#result + 1] = src[at].raw
    at = at + 1
  end
  return table.concat(result)
end

-- All added/removed raw line numbers of complete hunks in `parsed`.
function M.changed_lines(parsed)
  local out = {}
  for i = 1, #parsed.hunks do
    local h = parsed.hunks[i]
    for j = 1, #h.lines do
      local line = h.lines[j]
      if line.op == "+" or line.op == "-" then out[#out + 1] = line.raw end
    end
  end
  return out
end

-- Selected lines of one hunk, as a set of raw line numbers.
function M.hunk_lines(h)
  local out = {}
  for i = 1, #h.lines do
    local line = h.lines[i]
    if line.op == "+" or line.op == "-" then out[line.raw] = true end
  end
  return out
end

return M
