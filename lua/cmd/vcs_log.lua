-- cmd.vcs_log: history and commit views of a Git or jj repository.
--
-- Commands
--   vcs_history            history of the repository ("*vcs-history: NAME*")
--   vcs_file_history       history of the current file, following renames in Git
--   vcs_history_next, vcs_history_previous   n / p
--   vcs_history_visit_commit                 RET
--   vcs_history_refresh                      g
--   vcs_history_copy_id                      w
--   vcs_history_toggle_other                 o   show the commit at point in the other window
--                                                while moving
--   vcs_history_filter                       f   text in message or author; empty clears
--   vcs_history_stop                         C-g / escape   stop reading
--   vcs_commit_visit                         RET on a diff line: visit that line of the file
--   vcs_commit_copy_id                       w
--   vcs_commit_stop                          C-g / escape
--   vcs_commit_quit                          q
-- A history view reads a page, renders it as it arrives, and reads more when the view
-- scrolls near its end; C-g or closing the view kills the running program.
local core = require "core"
local commands = require "commands"
local modes = require "modes"
local keymap = require "keymap"
local buffer = require "buffer"
local view = require "view"
local window = require "window"
local prompt = require "prompt"
local echo = require "echo"
local hooks = require "hooks"
local edit = require "edit"
local undo = require "undo"
local decor = require "decor"
local header_line = require "header_line"
local vcs = require "vcs"
local kill = require "cmd.kill"
local files = require "cmd.files"

local M = {}
local histories = {} -- the open history buffers

local PAGE = 100
local FLUSH = 32
local MAX_DIFF_LINES = 5000
local MAX_FILES = 1000

local DIFF_FACES = { added = "diff_added", removed = "diff_removed", hunk = "diff_hunk" }
local REF_FACES = {
  head = "vcs_ref_head",
  ["local"] = "vcs_ref_local",
  remote = "vcs_ref_remote",
  tag = "vcs_ref_tag",
  workspace = "vcs_ref_workspace",
}
local WORD_FACES = {
  modified = "vcs_changed",
  typechange = "vcs_changed",
  ["new file"] = "vcs_added",
  copied = "vcs_added",
  untracked = "vcs_added",
  deleted = "vcs_removed",
  renamed = "diff_hunk",
  conflict = "error",
}
local ESCAPES = { ["\n"] = "\\n", ["\r"] = "\\r", ["\t"] = "\\t" }
local function printable(name)
  return (name:gsub("%c", function(c) return ESCAPES[c] or string.format("\\x%02x", c:byte()) end))
end

-- Helper to accumulate a line's text and relative byte spans: { s, e, face }.
local function line_builder()
  local parts, spans, len = {}, {}, 0
  return {
    add = function(s, face)
      if not s or s == "" then return end
      local start = len
      parts[#parts + 1] = s
      len = len + #s
      if face then spans[#spans + 1] = { start, len, face } end
    end,
    add_path = function(path, orig)
      local function emit_one(p)
        local dir, base = p:match("^(.+/)([^/]+)$")
        if dir then
          parts[#parts + 1] = dir
          spans[#spans + 1] = { len, len + #dir, "shadow" }
          len = len + #dir
          parts[#parts + 1] = base
          len = len + #base
        else
          parts[#parts + 1] = p
          len = len + #p
        end
      end
      if orig then
        emit_one(printable(orig))
        parts[#parts + 1] = " -> "
        spans[#spans + 1] = { len, len + 4, "shadow" }
        len = len + 4
      end
      emit_one(printable(path))
    end,
    finish = function() return table.concat(parts), spans end,
  }
end

local function ref_items_of(c)
  if c.ref_items then return c.ref_items end
  local out = {}
  for _, label in ipairs(c.refs or {}) do
    local kind = "local"
    if label == "@" or label == "HEAD" or label:sub(1, 8) == "HEAD -> " then kind = "head"
    elseif label:sub(1, 5) == "tag: " then kind = "tag"
    elseif label:sub(-1) == "@" then kind = "workspace"
    elseif label:find("@", 1, true) or label:find("/", 1, true) then kind = "remote" end
    out[#out + 1] = { label = label, kind = kind }
  end
  return out
end

local function fresh_name(kind, name)
  local full, n = "*" .. kind .. ": " .. name .. "*", 2
  while buffer.get(full) do
    full, n = "*" .. kind .. ": " .. name .. "<" .. n .. ">*", n + 1
  end
  return full
end

local function windows_showing(buf)
  local out = {}
  for _, w in ipairs(window.all()) do
    if not w.deleted and w.view.buf == buf then out[#out + 1] = w end
  end
  return out
end

local function fill(buf, text)
  buffer.with_writable(buf, function()
    edit.replace(buf, 0, buf:len(), text, { undo = false, force = true })
  end)
  undo.reset(buf)
end

local function stop_job_state(st)
  local job = st.job
  st.job = nil
  if not job or job.finished then return end
  job.cancelled = true
  for p in pairs(job.procs) do p:kill() end
end

local function repo_of_buffer(buf)
  if buf.vcs_repo then return buf.vcs_repo end
  if buf.vcs_history then return buf.vcs_history.repo end
  if buf.vcs_commit_view then return buf.vcs_commit_view.repo end
  local dir
  if buf.dired then dir = buf.dired.dir
  elseif buf.path then dir = buf.path:match("^(.*)/") end
  dir = dir or buffer.normalize_path(".")
  local kind, root = vcs.detect(dir)
  if kind then return vcs.repo(kind, root) end
end

local function repo_for_command()
  local repo = repo_of_buffer(buffer.current())
  if not repo then error("Not in a Git or jj repository", 0) end
  return repo
end

---------------------------------------------------------------------------
-- History view: 2-line jj-log style with Unicode commit graph & lineage
---------------------------------------------------------------------------

local function node_glyph(c)
  if c.current then return "@" end
  if c.conflict then return "×" end
  if c.immutable then return "◆" end
  return "○"
end

local function base_node_face(c)
  if c.current then return "vcs_node_current" end
  if c.conflict then return "error" end
  if c.immutable then return "vcs_node_immutable" end
  return "vcs_graph"
end

local function copy_edges(srcs, target)
  local out = {}
  for i = 1, #srcs do out[i] = { from = srcs[i], to = target } end
  return out
end

local function append_edge(list, from, to)
  list[#list + 1] = { from = from, to = to }
end

-- Computes a 2-row-per-commit Unicode graph with per-cell edge metadata so
-- lineage highlighting lights up only true ancestor/descendant connections.
local function build_graph(commits, linear)
  local rows = {} -- rows[i] = { head_cells, body_cells }
  if linear then
    local n = #commits
    for i = 1, n do
      local c = commits[i]
      local h = { { ch = node_glyph(c), node = c.id, commit = c } }
      local b = {}
      if i < n then
        b[1] = { ch = "│", edges = { { from = c.id, to = commits[i + 1].id } } }
      else
        b[1] = { ch = " " }
      end
      rows[i] = { head = h, body = b }
    end
    return rows
  end

  local lanes = {} -- lanes[k] = { target = id, srcs = { child_id, ... } } or false (vacant)
  local function find_lane(id)
    for k = 1, #lanes do
      if lanes[k] and lanes[k].target == id then return k end
    end
  end
  local function alloc_lane(prefer_after)
    if prefer_after then
      for k = prefer_after + 1, #lanes do
        if not lanes[k] then return k end
      end
    end
    for k = 1, #lanes do
      if not lanes[k] then return k end
    end
    return #lanes + 1
  end
  local function trim_lanes()
    while #lanes > 0 and not lanes[#lanes] do lanes[#lanes] = nil end
  end

  for i = 1, #commits do
    local c = commits[i]
    local col = find_lane(c.id)
    if not col then
      col = alloc_lane(nil)
      lanes[col] = { target = c.id, srcs = {} }
    end
    local n_head = #lanes
    local head_cells = {}
    for k = 1, n_head do
      if k == col then
        head_cells[2 * k - 1] = { ch = node_glyph(c), node = c.id, commit = c }
      elseif lanes[k] then
        head_cells[2 * k - 1] = { ch = "│", edges = copy_edges(lanes[k].srcs, lanes[k].target) }
      else
        head_cells[2 * k - 1] = { ch = " " }
      end
      if k < n_head then head_cells[2 * k] = { ch = " " } end
    end

    -- Build Line 2 (connector row) and advance lanes to c's parents.
    local parents = c.parents or {}
    local body_cells = {}
    local vert = {} -- pos -> true when a vertical rail passes through pos
    local function ensure_cell(pos)
      local cell = body_cells[pos]
      if not cell then
        cell = { ch = " ", edges = {} }
        body_cells[pos] = cell
      end
      return cell
    end
    -- Passing lanes stay vertical.
    for k = 1, #lanes do
      if k ~= col and lanes[k] then
        local pos = 2 * k - 1
        body_cells[pos] = { ch = "│", edges = copy_edges(lanes[k].srcs, lanes[k].target) }
        vert[pos] = true
      end
    end

    local function connect_horiz(a_col, b_col, from_id, to_id, kind)
      -- Draws horizontal connection between a_col (source col) and b_col (target col).
      -- kind: "merge_into" (col closes into existing dest) or "branch_to" (col branches to dest).
      local lo, hi = math.min(a_col, b_col), math.max(a_col, b_col)
      for p = 2 * lo, 2 * hi - 2 do
        local cell = ensure_cell(p)
        append_edge(cell.edges, from_id, to_id)
        if vert[p] then
          cell.ch = "┼"
        elseif cell.ch == " " or cell.ch == "─" then
          cell.ch = "─"
        end
      end
      local pa, pb = 2 * a_col - 1, 2 * b_col - 1
      local ca, cb = ensure_cell(pa), ensure_cell(pb)
      append_edge(ca.edges, from_id, to_id)
      append_edge(cb.edges, from_id, to_id)
      if kind == "merge_into" then
        if b_col < a_col then
          ca.ch = "╯"
          cb.ch = (cb.ch == "┤" or cb.ch == "┼") and "┼" or "├"
        else
          ca.ch = "╰"
          cb.ch = (cb.ch == "├" or cb.ch == "┼") and "┼" or "┤"
        end
      else
        if b_col > a_col then
          ca.ch = (ca.ch == "┤" or ca.ch == "┼") and "┼" or "├"
          cb.ch = vert[pb] and "┤" or "╮"
        else
          ca.ch = (ca.ch == "├" or ca.ch == "┼") and "┼" or "┤"
          cb.ch = vert[pb] and "├" or "╭"
        end
      end
    end

    if #parents == 0 then
      lanes[col] = false
    else
      local p1 = parents[1]
      local dest1 = find_lane(p1)
      if dest1 and dest1 ~= col then
        lanes[dest1].srcs[#lanes[dest1].srcs + 1] = c.id
        lanes[col] = false
        connect_horiz(col, dest1, c.id, p1, "merge_into")
      else
        lanes[col] = { target = p1, srcs = { c.id } }
        local pos = 2 * col - 1
        body_cells[pos] = { ch = "│", edges = { { from = c.id, to = p1 } } }
        vert[pos] = true
      end
      for pi = 2, #parents do
        local pk = parents[pi]
        local dest = find_lane(pk)
        if dest and dest ~= col then
          lanes[dest].srcs[#lanes[dest].srcs + 1] = c.id
          connect_horiz(col, dest, c.id, pk, "branch_to")
        elseif not dest then
          local new_col = alloc_lane(col)
          lanes[new_col] = { target = pk, srcs = { c.id } }
          connect_horiz(col, new_col, c.id, pk, "branch_to")
        end
      end
    end

    local max_len = math.max(#head_cells, 2 * #lanes - 1)
    for k in pairs(body_cells) do if k > max_len then max_len = k end end
    if max_len < 1 then max_len = 1 end
    for p = 1, max_len do
      if not head_cells[p] then head_cells[p] = { ch = " " } end
      if not body_cells[p] then body_cells[p] = { ch = " " } end
    end
    trim_lanes()
    rows[i] = { head = head_cells, body = body_cells }
  end
  return rows
end

-- Computes ancestor and descendant sets of `active_id` over the loaded commits.
local function compute_lineage(commits, active_id)
  if not active_id then return nil, nil end
  local by_id, children = {}, {}
  for i = 1, #commits do
    local c = commits[i]
    by_id[c.id] = c
    for _, pid in ipairs(c.parents or {}) do
      local list = children[pid]
      if not list then list = {}; children[pid] = list end
      list[#list + 1] = c.id
    end
  end
  local anc, desc = {}, {}
  local q, qi = { active_id }, 1
  while qi <= #q do
    local id = q[qi]; qi = qi + 1
    local c = by_id[id]
    if c and c.parents then
      for _, pid in ipairs(c.parents) do
        if not anc[pid] then
          anc[pid] = true
          q[#q + 1] = pid
        end
      end
    end
  end
  q, qi = { active_id }, 1
  while qi <= #q do
    local id = q[qi]; qi = qi + 1
    local kids = children[id]
    if kids then
      for _, cid in ipairs(kids) do
        if not desc[cid] then
          desc[cid] = true
          q[#q + 1] = cid
        end
      end
    end
  end
  return anc, desc
end

local function graph_cell_face(cell, active_id, anc, desc)
  if cell.node then
    if active_id then
      if cell.node == active_id then return "vcs_lineage_active" end
      if desc and desc[cell.node] then return "vcs_lineage_desc" end
      if anc and anc[cell.node] then return "vcs_lineage_anc" end
    end
    return base_node_face(cell.commit)
  end
  if cell.edges and #cell.edges > 0 then
    if active_id then
      local is_desc, is_anc = false, false
      for i = 1, #cell.edges do
        local e = cell.edges[i]
        if desc and desc[e.from] and (e.to == active_id or desc[e.to]) then is_desc = true end
        if anc and (e.from == active_id or anc[e.from]) and anc[e.to] then is_anc = true end
      end
      if is_desc then return "vcs_lineage_desc" end
      if is_anc then return "vcs_lineage_anc" end
    end
    return "vcs_graph"
  end
  return nil
end

local function history_layout(st)
  local lines = {}
  local function add(line) lines[#lines + 1] = line end
  if #st.commits == 0 then
    if st.error then
      for text in (st.error .. "\n"):gmatch("([^\n]*)\n") do
        add { key = "error:" .. #lines, text = text, face = "error" }
      end
    elseif st.loading then
      add { key = "loading", text = "Loading..." }
    elseif st.stopped then
      add { key = "stopped", text = "(stopped)", face = "shadow" }
    elseif st.done then
      add { key = "empty", text = st.filter ~= "" and "(no commits match)" or "(no commits)", face = "shadow" }
    else
      add { key = "loading", text = "Loading..." }
    end
  else
    local linear = (st.path ~= nil) or (st.filter ~= "")
    local graph = build_graph(st.commits, linear)
    for i = 1, #st.commits do
      local c = st.commits[i]
      local g = graph[i]

      -- Line 1: graph + ID + solid ref pills + author + date (+ short commit hash for jj)
      local b1 = line_builder()
      local g1_cells = {}
      local g1_off = 0
      for p = 1, #g.head do
        local cell = g.head[p]
        local ch = cell.ch
        b1.add(ch)
        if cell.node or (cell.edges and #cell.edges > 0) then
          g1_cells[#g1_cells + 1] = { s = g1_off, e = g1_off + #ch, cell = cell }
        end
        g1_off = g1_off + #ch
      end
      b1.add("  ")
      if c.change and c.change ~= "" then
        local pref = c.change_prefix or ""
        if pref ~= "" and c.change:sub(1, #pref) == pref then
          b1.add(pref, "vcs_id")
          b1.add(c.change:sub(#pref + 1), "vcs_id_rest")
        else
          b1.add(c.change, "vcs_id")
        end
      else
        b1.add(c.short, "vcs_id")
      end
      local items = ref_items_of(c)
      local had_pill = false
      if #items > 0 then
        b1.add(" ")
        for ri = 1, #items do
          if ri > 1 then b1.add(" ") end
          local it = items[ri]
          b1.add(" " .. printable(it.label) .. " ", REF_FACES[it.kind] or "vcs_ref_local")
        end
        had_pill = true
      end
      if c.conflict then
        b1.add(" ")
        b1.add(" conflict ", "vcs_conflict")
        had_pill = true
      end
      if c.author and c.author ~= "" then
        b1.add(had_pill and " " or "  ")
        b1.add(printable(c.author), "vcs_author")
      end
      if c.date and c.date ~= "" then
        b1.add("  ")
        b1.add(printable(c.date), "vcs_date")
      end
      if c.change and c.change ~= "" and c.short and c.short ~= "" then
        b1.add("  ")
        b1.add(c.short, "shadow")
      end
      local text1, spans1 = b1.finish()
      add {
        key = "commit:" .. c.id .. ":" .. i, kind = "commit", is_head = true, commit = c,
        text = text1, spans = spans1, graph_cells = g1_cells,
      }

      -- Line 2: graph connector + (empty) + description
      local b2 = line_builder()
      local g2_cells = {}
      local g2_off = 0
      for p = 1, #g.body do
        local cell = g.body[p]
        local ch = cell.ch
        b2.add(ch)
        if cell.node or (cell.edges and #cell.edges > 0) then
          g2_cells[#g2_cells + 1] = { s = g2_off, e = g2_off + #ch, cell = cell }
        end
        g2_off = g2_off + #ch
      end
      b2.add("  ")
      if c.empty then
        b2.add("(empty) ", "vcs_added")
      end
      local subj_start, subj_end
      if c.subject ~= "" then
        subj_start = g2_off + 2 + (c.empty and 8 or 0)
        local subj = printable(c.subject)
        b2.add(subj)
        subj_end = subj_start + #subj
      else
        b2.add("(no description)", "shadow")
      end
      local text2, spans2 = b2.finish()
      add {
        key = "commit-body:" .. c.id .. ":" .. i, kind = "commit", is_head = false, commit = c,
        text = text2, spans = spans2, graph_cells = g2_cells,
        subj_start = subj_start, subj_end = subj_end,
      }
    end
    if st.error then
      add { key = "error", text = st.error, face = "error" }
    elseif st.stopped then
      add { key = "stopped", text = "(stopped)", face = "shadow" }
    end
  end
  return lines
end

local function active_commit_id(buf, st)
  local w = windows_showing(buf)[1]
  local pos = w and w.view:point() or buf.saved_point or 0
  local line = st.lines[buf:byte_to_line(math.min(pos, buf:len())) + 1]
  if line and line.kind == "commit" and line.commit then return line.commit.id end
  if st.commits[1] then return st.commits[1].id end
  return nil
end

local function apply_history_spans(buf, st)
  local lines = st.lines
  local active_id = st.active_id
  local anc, desc
  if active_id and #st.commits > 0 then
    anc, desc = compute_lineage(st.commits, active_id)
  end
  local spans = {}
  local at = 0
  for i = 1, #lines do
    local line = lines[i]
    if line.face and line.text ~= "" then
      spans[#spans + 1] = { start = at, finish = at + #line.text, face = line.face }
    end
    if line.graph_cells then
      for j = 1, #line.graph_cells do
        local gc = line.graph_cells[j]
        local face = graph_cell_face(gc.cell, active_id, anc, desc)
        if face then
          spans[#spans + 1] = { start = at + gc.s, finish = at + gc.e, face = face }
        end
      end
    end
    if line.spans then
      for j = 1, #line.spans do
        local sp = line.spans[j]
        spans[#spans + 1] = { start = at + sp[1], finish = at + sp[2], face = sp[3] }
      end
    end
    if active_id and line.commit and line.commit.id == active_id and line.subj_start and line.subj_end then
      spans[#spans + 1] = { start = at + line.subj_start, finish = at + line.subj_end, face = "strong" }
    end
    at = at + #line.text + 1
  end
  decor.set(buf, "vcs_history", spans)
end

local function update_active_lineage(buf, st, pos)
  if not (buf and buf.alive and st and #st.commits > 0) then return end
  local p = pos or 0
  local line = st.lines[buf:byte_to_line(math.min(p, buf:len())) + 1]
  local cid = line and line.kind == "commit" and line.commit and line.commit.id or nil
  if cid ~= st.active_id then
    st.active_id = cid
    apply_history_spans(buf, st)
  end
end

local function render_history(buf)
  local st = buf.vcs_history
  if not buf.alive then return end
  local lines = history_layout(st)
  local texts = {}
  for i = 1, #lines do texts[i] = lines[i].text end
  local text = table.concat(texts, "\n")
  st.lines = lines
  if text == buf:text() then
    if st.pending_select then
      for i = 1, #lines do
        if lines[i].kind == "commit" and lines[i].is_head and lines[i].commit.id == st.pending_select then
          st.pending_select = nil
          local pos = buf:line_to_byte(i - 1)
          for _, w in ipairs(windows_showing(buf)) do
            w.view:set_point(pos)
            w.view:ensure_visible()
          end
          break
        end
      end
    end
    st.active_id = active_commit_id(buf, st)
    apply_history_spans(buf, st)
    return
  end
  local saved = {}
  for _, w in ipairs(windows_showing(buf)) do
    saved[#saved + 1] = { view = w.view, pos = w.view:point() }
  end
  local saved_point = math.min(buf.saved_point, buf:len())
  fill(buf, text)
  local max = buf:len()
  for _, s in ipairs(saved) do
    s.view:set_point(math.min(s.pos, max))
    s.view:deactivate_mark()
    s.view:ensure_visible()
  end
  buf.saved_point = math.min(saved_point, max)
  if st.pending_select then
    for i = 1, #lines do
      if lines[i].kind == "commit" and lines[i].is_head and lines[i].commit.id == st.pending_select then
        st.pending_select = nil
        local pos = buf:line_to_byte(i - 1)
        for _, w in ipairs(windows_showing(buf)) do
          w.view:set_point(pos)
          w.view:ensure_visible()
        end
        break
      end
    end
  end
  st.active_id = active_commit_id(buf, st)
  apply_history_spans(buf, st)
end

local function history_header(buf)
  local st = buf.vcs_history
  local head = "History (" .. st.repo.kind .. "): " .. printable(st.repo.name)
  if st.path then head = head .. "  " .. printable(st.path) end
  if st.filter ~= "" then head = head .. "  filter: " .. printable(st.filter) end
  return head
end

local function load_page(buf)
  local st = buf.vcs_history
  if not buf.alive or st.loading or st.done then return end
  st.loading = true
  st.stopped = false
  st.error = nil
  st.serial = st.serial + 1
  local serial = st.serial
  local job = vcs.job(st.repo)
  st.job = job
  local emitted, last_render, sentinel = 0, 0, false
  local opts = { path = st.path, skip = #st.commits, limit = PAGE + 1, filter = st.filter }
  st.repo.backend.history(job, opts, function(c)
    if not buf.alive or st.serial ~= serial then return end
    if sentinel then return end
    emitted = emitted + 1
    if emitted > PAGE then
      sentinel = true
      st.has_more = true
      return
    end
    st.commits[#st.commits + 1] = c
    if #st.commits - last_render >= FLUSH then
      last_render = #st.commits
      render_history(buf)
    end
  end, function(message, count)
    if not buf.alive or st.serial ~= serial then return end
    st.job = nil
    st.loading = false
    if message then
      st.error = message
      st.done = true
    else
      st.has_more = sentinel or ((count or 0) > PAGE)
      st.done = not st.has_more
    end
    render_history(buf)
    if st.after_load then
      local fn = st.after_load
      st.after_load = nil
      if buf.alive and not st.error then fn(buf) end
    end
  end)
end

local function commit_at_line(line)
  if line and line.kind == "commit" then return line.commit end
end

local function history_line(buf, st, pos)
  local p = pos or view.current():point()
  return st.lines[buf:byte_to_line(p) + 1]
end

local function reload_history(buf, keep)
  local st = buf.vcs_history
  local selected
  if keep then
    local line = history_line(buf, st)
    selected = line and line.kind == "commit" and line.commit.id or nil
  end
  stop_job_state(st)
  st.serial = st.serial + 1
  st.commits = {}
  st.done = false
  st.has_more = false
  st.loading = false
  st.stopped = false
  st.error = nil
  st.pending_select = selected
  st.after_load = nil
  for _, w in ipairs(windows_showing(buf)) do
    w.view:set_point(0)
  end
  render_history(buf)
  load_page(buf)
end

---------------------------------------------------------------------------
-- Commit view
---------------------------------------------------------------------------

local commit_buffers = {}

local function commit_layout(st)
  local lines = {}
  local function add(line) lines[#lines + 1] = line end
  local d = st.detail
  if not d then
    if st.error then
      for text in (st.error .. "\n"):gmatch("([^\n]*)\n") do
        add { key = "error:" .. #lines, text = text, face = "error" }
      end
    elseif st.stopped then
      add { key = "stopped", text = "(stopped)", face = "shadow" }
    else
      add { key = "loading", text = "Loading..." }
    end
    return lines
  end
  local function add_kv(key, label, value, val_face)
    local b = line_builder()
    b.add(label, "shadow")
    b.add(" ")
    b.add(value, val_face)
    local text, spans = b.finish()
    add { key = key, text = text, spans = spans }
  end
  do
    local b = line_builder()
    b.add("commit ", "shadow")
    b.add(d.id, "vcs_id")
    if d.change then
      b.add("  change ", "shadow")
      b.add(d.change, "vcs_id")
    end
    local items = ref_items_of(d)
    if #items > 0 then
      b.add(" ")
      for ri = 1, #items do
        if ri > 1 then b.add(" ") end
        local it = items[ri]
        b.add(" " .. printable(it.label) .. " ", REF_FACES[it.kind] or "vcs_ref_local")
      end
    end
    if d.conflict then
      b.add(" ")
      b.add(" conflict ", "vcs_conflict")
    end
    local text, spans = b.finish()
    add { key = "head", text = text, spans = spans }
  end
  add_kv("author", "Author:", printable(d.author), "vcs_author")
  add_kv("date", "Date:", printable(d.author_date), "vcs_date")
  if d.committer_differs then
    add_kv("committer", "Committer:", printable(d.committer), "vcs_author")
    add_kv("committer-date", "Commit date:", printable(d.committer_date), "vcs_date")
  end
  if d.root then
    add_kv("parents", "Parents:", "(root)", "shadow")
  else
    local short = {}
    for i = 1, #d.parents do short[i] = d.parents[i]:sub(1, 8) end
    add_kv("parents", "Parents:", table.concat(short, " "), "vcs_id")
  end
  if d.merge then add { key = "merge", text = "Merge: diff is against the first parent", face = "vcs_changed" } end
  if d.empty then add { key = "empty", text = "Empty commit", face = "shadow" } end
  add { key = "blank-message", text = "" }
  local message = (d.message or ""):gsub("\r\n?", "\n"):gsub("\n+$", "")
  local mline = 0
  for text in (message .. "\n"):gmatch("([^\n]*)\n") do
    mline = mline + 1
    if not (mline == 1 and message == "") then
      add { key = "message:" .. mline, text = text, face = mline == 1 and "strong" or nil }
    end
  end
  add { key = "blank-files", text = "" }
  do
    local b = line_builder()
    b.add("Changed files ", "vcs_section")
    b.add("(" .. #d.files .. "):", "shadow")
    local text, spans = b.finish()
    add { key = "files-title", text = text, spans = spans }
  end
  local shown = math.min(#d.files, MAX_FILES)
  for i = 1, shown do
    local f = d.files[i]
    local b = line_builder()
    local word = f.word or "changed"
    b.add("  ")
    b.add(string.format("%-11s", word), WORD_FACES[word] or "vcs_changed")
    b.add_path(f.path, f.orig)
    if f.binary then
      b.add("  (binary)", "shadow")
    else
      b.add("  ")
      b.add("+" .. tostring(f.added or 0), "diff_added")
      b.add(" ")
      b.add("-" .. tostring(f.removed or 0), "diff_removed")
    end
    local text, spans = b.finish()
    add { key = "file:" .. i, kind = "file", path = f.path, text = text, spans = spans }
  end
  if #d.files > shown then
    add { key = "more-files", text = "  " .. (#d.files - shown) .. " more files", face = "shadow" }
  end
  local remaining = MAX_DIFF_LINES
  local cut = false
  for i = 1, #(d.diffs or {}) do
    if remaining <= 0 then cut = true break end
    local entry = d.diffs[i]
    local name = printable(entry.path or "?")
    if entry.orig then name = printable(entry.orig) .. " -> " .. name end
    add { key = "diff-head:" .. i, kind = "diff-head", path = entry.path, text = "--- " .. name, face = "vcs_section" }
    local parsed = vcs.parse_diff(entry.text or "", remaining)
    for j = 1, #parsed do
      local p = parsed[j]
      add {
        key = "diff:" .. i .. ":" .. j, kind = "diff", path = entry.path, line = p.line,
        text = p.text, face = DIFF_FACES[p.kind], dkind = p.kind,
      }
    end
    remaining = remaining - #parsed
  end
  if cut or d.truncated then
    add { key = "cut", text = "(diff cut after " .. MAX_DIFF_LINES .. " lines)", face = "shadow" }
  end
  return lines
end

local function render_commit(buf)
  local st = buf.vcs_commit_view
  if not buf.alive then return end
  local lines = commit_layout(st)
  local texts, spans = {}, {}
  local at = 0
  for i = 1, #lines do
    local line = lines[i]
    texts[i] = line.text
    if line.face and line.text ~= "" then
      spans[#spans + 1] = { start = at, finish = at + #line.text, face = line.face }
    end
    if line.spans then
      for j = 1, #line.spans do
        local sp = line.spans[j]
        spans[#spans + 1] = { start = at + sp[1], finish = at + sp[2], face = sp[3] }
      end
    end
    at = at + #line.text + 1
  end
  local text = table.concat(texts, "\n")
  st.lines = lines
  if text == buf:text() then return end
  local saved = {}
  for _, w in ipairs(windows_showing(buf)) do
    saved[#saved + 1] = { view = w.view, pos = w.view:point() }
  end
  local saved_point = math.min(buf.saved_point, buf:len())
  fill(buf, text)
  decor.set(buf, "vcs_commit", spans)
  local max = buf:len()
  for _, s in ipairs(saved) do
    s.view:set_point(math.min(s.pos, max))
    s.view:deactivate_mark()
    s.view:ensure_visible()
  end
  buf.saved_point = math.min(saved_point, max)
end

local function commit_header(buf)
  local st = buf.vcs_commit_view
  local d = st.detail
  return "Commit (" .. st.repo.kind .. "): " .. ((d and (d.change or d.short)) or st.id or "") .. " - " .. printable(st.repo.name)
end

local function load_commit(buf, id)
  local st = buf.vcs_commit_view
  stop_job_state(st)
  st.serial = st.serial + 1
  local serial = st.serial
  st.id = id
  st.detail = nil
  st.error = nil
  st.stopped = false
  st.loading = true
  st.lines = {}
  for _, w in ipairs(windows_showing(buf)) do w.view:set_point(0) end
  render_commit(buf)
  local job = vcs.job(st.repo)
  st.job = job
  st.repo.backend.commit_detail(job, id, function(detail, message)
    if not buf.alive or st.serial ~= serial then return end
    st.job = nil
    st.loading = false
    if detail then
      st.detail = detail
    else
      st.error = message or "Could not read the commit"
    end
    render_commit(buf)
  end)
end

local function commit_buffer(repo)
  local buf = commit_buffers[repo.root]
  if buf and buf.alive then return buf end
  buf = buffer.new(fresh_name("vcs-commit", repo.name), { special = true, read_only = true })
  buf.vcs_repo = repo
  buf.vcs_commit_view = { repo = repo, serial = 0, lines = {}, loading = false }
  commit_buffers[repo.root] = buf
  modes.set_major(buf, "vcs-commit-mode")
  return buf
end

local function show_commit_in_other(history_buf, st, commit)
  if not commit then return end
  if st.other_shown_id == commit.id then return end
  st.other_shown_id = commit.id
  local target = commit_buffer(st.repo)
  local other
  for _, w in ipairs(window.list()) do
    if not w.deleted and w.view.buf ~= history_buf and w ~= window.current() then
      other = w
      break
    end
  end
  if not other then
    local ok, nw = pcall(window.split, "below", window.current())
    if not ok then ok, nw = pcall(window.split, "right", window.current()) end
    if not ok then return end
    other = nw
  end
  window.set_buffer(other, target)
  load_commit(target, commit.id)
end

---------------------------------------------------------------------------
-- Commands of the history view
---------------------------------------------------------------------------

local function history_command(name, fn, doc)
  commands.define(name, function()
    local buf = buffer.current()
    if not buf.vcs_history then error("Not in a history view", 0) end
    return fn(buf, buf.vcs_history)
  end, doc)
end

local function commit_command(name, fn, doc)
  commands.define(name, function()
    local buf = buffer.current()
    if not buf.vcs_commit_view then error("Not in a commit view", 0) end
    return fn(buf, buf.vcs_commit_view)
  end, doc)
end

local function new_history(repo, path)
  local buf = buffer.new(fresh_name("vcs-history", repo.name), { special = true, read_only = true })
  histories[buf] = true
  buf.vcs_repo = repo
  buf.vcs_history = {
    repo = repo, path = path, filter = "", commits = {}, lines = {},
    loading = false, done = false, has_more = false, serial = 0, show_other = false,
  }
  modes.set_major(buf, "vcs-history-mode")
  render_history(buf)
  return buf
end

local function move_commit(buf, st, step)
  local line = history_line(buf, st)
  local cur_commit = line and line.kind == "commit" and line.commit or nil
  local i = (buf:byte_to_line(view.current():point()) + 1) + step
  local found
  while st.lines[i] do
    local l = st.lines[i]
    if l.kind == "commit" and l.is_head and l.commit ~= cur_commit then found = i break end
    i = i + step
  end
  if found then
    view.current():set_point(buf:line_to_byte(found - 1))
    view.current():ensure_visible()
  elseif step > 0 and st.has_more and not st.loading then
    st.after_load = function(b)
      local v = view.current()
      if v.buf ~= b then return end
      local j = (b:byte_to_line(v:point()) + 1) + 1
      while st.lines[j] do
        local l = st.lines[j]
        if l.kind == "commit" and l.is_head and l.commit ~= cur_commit then
          v:set_point(b:line_to_byte(j - 1))
          v:ensure_visible()
          return
        end
        j = j + 1
      end
    end
    load_page(buf)
  end
  if line and st.show_other then
    local now = history_line(buf, st)
    if now and now.kind == "commit" then show_commit_in_other(buf, st, now.commit) end
  end
end

-- A new history view, loading but not shown (session restore). `path` limits it to a file.
function M.history_view(kind, root, path)
  local buf = new_history(vcs.repo(kind, root), path)
  load_page(buf)
  return buf
end

commands.define("vcs_history", function()
  local repo = repo_for_command()
  local buf = new_history(repo, nil)
  window.display_buffer(buf, { select = true })
  load_page(buf)
end, "Show the commit history of the current repository")

local function current_file_path(buf, repo)
  local path = buf.path
  if not path then return nil end
  local abs = core.file.realpath(path) or buffer.normalize_path(path)
  local prefix = repo.root == "/" and "/" or repo.root .. "/"
  if abs:sub(1, #prefix) ~= prefix then return nil end
  return abs:sub(#prefix + 1)
end

commands.define("vcs_file_history", function()
  local buf = buffer.current()
  local repo = repo_for_command()
  local path = current_file_path(buf, repo)
  if not path then error("Not a file of the repository", 0) end
  local hbuf = new_history(repo, path)
  window.display_buffer(hbuf, { select = true })
  load_page(hbuf)
end, "Show the commit history of the current file")

history_command("vcs_history_next", function(buf, st) move_commit(buf, st, 1) end,
  "Move to the next commit")
history_command("vcs_history_previous", function(buf, st) move_commit(buf, st, -1) end,
  "Move to the previous commit")

function M.open_commit(repo, id)
  local target = commit_buffer(repo)
  window.display_buffer(target, { select = true })
  load_commit(target, id)
end

history_command("vcs_history_visit_commit", function(buf, st)
  local line = history_line(buf, st)
  local c = commit_at_line(line)
  if not c then error("No commit on this line", 0) end
  M.open_commit(st.repo, c.id)
end, "Open the commit at point")

history_command("vcs_history_refresh", function(buf, st)
  reload_history(buf, true)
end, "Read the history again")

history_command("vcs_history_copy_id", function(buf, st)
  local c = commit_at_line(history_line(buf, st))
  if not c then error("No commit on this line", 0) end
  kill.kill(c.id)
  echo.show("Copied commit " .. c.short)
end, "Copy the commit id at point")

history_command("vcs_history_toggle_other", function(buf, st)
  st.show_other = not st.show_other
  st.other_shown_id = nil
  if st.show_other then
    local c = commit_at_line(history_line(buf, st))
    if c then show_commit_in_other(buf, st, c) end
    echo.show("Showing commits in the other window")
  else
    echo.show("No longer showing commits in the other window")
  end
end, "Show the commit at point in the other window while moving")

history_command("vcs_history_filter", function(buf, st)
  local text = prompt.read("Filter log (message or author)", { initial = st.filter })
  if text == nil then return end
  st.filter = text
  reload_history(buf, false)
end, "Filter the history by text in message or author")

history_command("vcs_history_stop", function(buf, st)
  stop_job_state(st)
  st.loading = false
  st.stopped = true
  render_history(buf)
  if buf.vcs_history then
    keymap.clear_prefix()
    commands.clear_prefix_arg()
    view.current():deactivate_mark()
  end
  echo.show("Quit")
end, "Stop reading the history")

commands.define("vcs_history_quit", function()
  window.quit_window()
end, "Quit the history window")

---------------------------------------------------------------------------
-- Commands of the commit view
---------------------------------------------------------------------------

local function commit_line_at(buf, st, pos)
  local p = pos or view.current():point()
  return st.lines[buf:byte_to_line(p) + 1]
end

commit_command("vcs_commit_visit", function(buf, st)
  local line = commit_line_at(buf, st)
  if not (line and line.kind == "diff" and line.path and line.line
      and (line.dkind == "added" or line.dkind == "removed" or line.dkind == "hunk")) then
    error("No diff line on this line", 0)
  end
  local path = (st.repo.root:gsub("/$", "")) .. "/" .. line.path
  if not core.file.stat(path) then
    error(printable(line.path) .. " does not exist in the working tree", 0)
  end
  local target = files.visit(path)
  if target then
    local v = view.current()
    v:set_point(target:line_to_byte(math.min(line.line, target:line_count()) - 1))
    v:ensure_visible()
  end
end, "Visit the file at the line of the diff line at point")

commit_command("vcs_commit_copy_id", function(buf, st)
  local id = st.detail and st.detail.id or st.id
  if not id then error("No commit id yet", 0) end
  kill.kill(id)
  echo.show("Copied commit " .. id:sub(1, 8))
end, "Copy the commit id")

commit_command("vcs_commit_stop", function(buf, st)
  stop_job_state(st)
  st.loading = false
  st.stopped = true
  render_commit(buf)
  keymap.clear_prefix()
  commands.clear_prefix_arg()
  view.current():deactivate_mark()
  echo.show("Quit")
end, "Stop reading the commit")

commands.define("vcs_commit_quit", function()
  window.quit_window()
end, "Quit the commit window")

---------------------------------------------------------------------------
-- Moving, scrolling and closing
---------------------------------------------------------------------------

local function maybe_more(v)
  local buf = v and v.buf
  local st = buf and buf.vcs_history
  if not (st and buf.alive and st.has_more and not st.loading and not st.done and not st.error) then return end
  if not windows_showing(buf)[1] then return end
  local total = buf:line_count()
  local bottom = v.scroll_line + v:visible_lines()
  local at = buf:byte_to_line(v:point()) + 1
  if bottom >= total - 5 or at >= total - 5 then load_page(buf) end
end

local function stop_if_hidden(buf)
  if not buf or not buf.alive then return end
  if windows_showing(buf)[1] then return end
  local st = buf.vcs_history
  if st then
    stop_job_state(st)
    st.loading = false
  end
  local cs = buf.vcs_commit_view
  if cs then
    stop_job_state(cs)
    cs.loading = false
  end
end

hooks.add("view_scrolled", function(v) maybe_more(v) end)
hooks.add("view_set_point", function(v, pos)
  maybe_more(v)
  local buf = v.buf
  local st = buf and buf.vcs_history
  if st then
    update_active_lineage(buf, st, pos)
    if st.show_other then
      local line = st.lines[buf:byte_to_line(pos) + 1]
      if line and line.kind == "commit" then show_commit_in_other(buf, st, line.commit) end
    end
  end
end)
hooks.add("post_command", function()
  if not next(histories) then return end
  local ok, list = pcall(window.list)
  if not ok then return end
  for _, w in ipairs(list) do
    if not w.deleted then maybe_more(w.view) end
  end
end)
hooks.add("window_buffer_hidden", function(buf) stop_if_hidden(buf) end)
hooks.add("buffer_killed", function(buf)
  histories[buf] = nil
  local st = buf.vcs_history
  if st then stop_job_state(st) end
  local cs = buf.vcs_commit_view
  if cs then stop_job_state(cs) end
  local repo = buf.vcs_repo
  if repo and commit_buffers[repo.root] == buf then commit_buffers[repo.root] = nil end
end)

---------------------------------------------------------------------------
-- Modes and keys
---------------------------------------------------------------------------

M.history_map = keymap.new()
for _, b in ipairs {
  { "n", "vcs_history_next" }, { "p", "vcs_history_previous" },
  { "enter", "vcs_history_visit_commit" }, { "g", "vcs_history_refresh" },
  { "w", "vcs_history_copy_id" }, { "o", "vcs_history_toggle_other" },
  { "f", "vcs_history_filter" }, { "q", "vcs_history_quit" },
  { "C-g", "vcs_history_stop" }, { "escape", "vcs_history_stop" },
} do
  keymap.bind(M.history_map, b[1], b[2])
end

modes.define_major("vcs-history-mode", {
  label = "History",
  keymap = M.history_map,
  init = function(buf) header_line.set(buf, history_header) end,
  doc = "Commit history: n/p move, RET opens the commit, g reads again, w copies the id, f filters, o shows commits in the other window, q quits.",
})

M.commit_map = keymap.new()
for _, b in ipairs {
  { "enter", "vcs_commit_visit" }, { "w", "vcs_commit_copy_id" },
  { "q", "vcs_commit_quit" }, { "C-g", "vcs_commit_stop" }, { "escape", "vcs_commit_stop" },
} do
  keymap.bind(M.commit_map, b[1], b[2])
end

modes.define_major("vcs-commit-mode", {
  label = "Commit",
  keymap = M.commit_map,
  init = function(buf) header_line.set(buf, commit_header) end,
  doc = "Commit: RET visits a diff line, w copies the id, q quits.",
})

return M
