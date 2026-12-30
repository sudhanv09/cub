-- projectile: cohesive project switching, buffer grouping/isolation, Harpoon-style
-- per-project bookmarks, and named workspace sessions.
--
-- Options (passed to cub.use("projectile", opts)):
--   prefix           string | false  Keymap prefix (default "C-c p"; false skips bindings)
--   group_buffers    boolean         Group global C-x b buffers by project (default true)
--   restore_on_start boolean         Open the most recently used session on startup when no
--                                    files were passed (default false)
--   auto_save        boolean         Save the open session periodically and on exit; leaving
--                                    a session always saves it (default true)
--   switch_action    string          "buffer" (the project's last used buffer, else
--                                    find-file; default), "find_file", or "dired"
--   search_paths     table           Directories (or { path, depth }) for projectile_discover
--   global_buffers   table           Buffer names always included in project buffer list
--                                    (default { "*scratch*", "*Messages*" })
local N = require "projectile.needs"
local Session = require "projectile.session"
local Bookmarks = require "projectile.bookmarks"
local Unsaved = require "projectile.unsaved"

local opts = {
  prefix = "C-c p",
  group_buffers = true,
  restore_on_start = false,
  auto_save = true,
  switch_action = "buffer",
  search_paths = {},
  global_buffers = { "*scratch*", "*Messages*" },
}

local active_root = nil
local global_set = {}

local function rebuild_global_set()
  global_set = {}
  for _, name in ipairs(opts.global_buffers or {}) do
    global_set[name] = true
  end
end

local function project_name(root)
  if not root or root == "" then return "other" end
  local clean = root:gsub("/+$", "")
  return clean:match("([^/]+)$") or clean
end

local function rel_path(root, path)
  if not root or not path then return path or "" end
  local prefix = root:sub(-1) == "/" and root or (root .. "/")
  if path:sub(1, #prefix) == prefix then return path:sub(#prefix + 1) end
  return path
end

-- Project root associated with a buffer (file path, Dired dir, VCS view or explicit tag).
local function buffer_root(buf)
  if not buf or not buf.alive then return nil end
  if buf.path and buf.path ~= "" then
    return N.project.root(buf)
  end
  if buf.dired and buf.dired.dir then
    return N.project.root(buf.dired.dir)
  end
  -- A VCS view shows its whole repository, so it is not a nested project's.
  if buf.vcs_repo then
    return buf.vcs_repo.root
  end
  -- *scratch* and the like belong to no project, whatever they were tagged with.
  if global_set[buf.name] then return nil end
  -- *Compile* and *Grep* are reused: where they last ran says more than an older tag.
  local ran_in = buf._compile and buf._compile.root or buf._grep_state and buf._grep_state.dir
  if ran_in then
    return N.project.root(ran_in)
  end
  if buf.locals and buf.locals.projectile_root then
    return buf.locals.projectile_root
  end
  return nil
end

local function current_root()
  local buf = cub.buffer.current()
  local r = buffer_root(buf)
  if r then
    active_root = r
    return r
  end
  return active_root
end

local function ask_root(always)
  return N.ask_root(not always and current_root() or nil, "Switch project")
end

local function switch_current(target)
  cub.view.current():set_buffer(target)
  cub.buffer.set_current(target)
end

-- ---- Project file, rg, dired, compile

local function find_file_in(root)
  if not root then return end
  local source = N.project.file_source(root)
  local p = N.preview.start()
  local chosen = cub.prompt.read("Find file (" .. project_name(root) .. ")", {
    source = source,
    on_select = function(rel)
      if rel and rel ~= "" then
        p.show_file(root .. "/" .. rel)
      else
        p.reset()
      end
    end,
    on_done = p.finish,
  })
  if not chosen or chosen == "" then return end
  local full = chosen:sub(1, 1) == "/" and chosen or (root .. "/" .. chosen)
  local buf = N.visit(full)
  if buf then
    active_root = root
    N.project.remember(root)
  end
end

local function open_dired(root)
  local buf, err = N.open_dir(root)
  if not buf then
    cub.echo.error(err or ("Cannot open directory: " .. tostring(root)))
    return nil
  end
  active_root = root
  return buf
end

local function rg_in(root)
  if not root then return end
  N.rg(root)
  local buf = cub.buffer.current()
  if buf and buf.special then buf.locals.projectile_root = root end
end

local function compile_in(root)
  if not root then return end
  local cur = cub.buffer.current()
  local cur_root = buffer_root(cur)
  if cur_root ~= root then
    -- Ensure cmd.compile picks `root` as the project root.
    local bufs = N.project.buffers(root)
    if bufs[1] then
      switch_current(bufs[1])
    else
      open_dired(root)
    end
  end
  cub.commands.run("compile")
  local comp = cub.buffer.get("*Compile*")
  if comp and comp.alive then comp.locals.projectile_root = root end
end

-- ---- Buffer lists & project-grouped switching

-- Buffers belonging to `root`, plus optional global allowlist.
local function project_buffers(root, include_global)
  local out = {}
  for _, b in ipairs(cub.buffer.list()) do
    if b.alive and b.name:sub(1, 1) ~= " " then
      local br = buffer_root(b)
      if br == root or (include_global and global_set[b.name]) then
        out[#out + 1] = b
      end
    end
  end
  return out
end

local function switch_project_buffer(root)
  if not root then return end
  local bufs = project_buffers(root, true)
  local names = {}
  for i = 1, #bufs do names[i] = bufs[i].name end
  if #names > 1 and bufs[1] == cub.buffer.current() then
    local first = table.remove(names, 1)
    names[#names + 1] = first
  end
  local p = N.preview.start()
  local own = cub.view.current().buf
  local text = cub.prompt.read("Buffer (" .. project_name(root) .. ")", {
    source = {
      category = "buffer",
      sort = "none",
      preselect = "first",
      candidates = function()
        local cands = {}
        for i = 1, #names do cands[i] = { text = names[i] } end
        return cands
      end,
    },
    on_select = function(name)
      local b = cub.buffer.get(name)
      if b and b ~= own then p.show(b) else p.reset() end
    end,
    on_done = p.finish,
  })
  if not text then return end
  local target = text == "" and (bufs[2] or bufs[1]) or cub.buffer.get(text) or cub.buffer.new(text)
  if target then switch_current(target) end
end

-- Global buffer switcher with buffers grouped and annotated by project.
local function switch_buffer_grouped(other_window)
  local cur_buf = cub.buffer.current()
  local cur_root = current_root()
  local all = cub.buffer.list()

  -- Partition live visible buffers by project root, preserving MRU within each group.
  local groups = {} -- key -> { root = string|nil, label = string, bufs = {} }
  local order = {}  -- array of keys
  local function ensure_group(key, root, label)
    if not groups[key] then
      groups[key] = { root = root, label = label, bufs = {} }
      order[#order + 1] = key
    end
    return groups[key]
  end

  -- Active project group comes first when present.
  if cur_root then
    ensure_group(cur_root, cur_root, project_name(cur_root))
  end

  local other_key = "\0other"
  for _, b in ipairs(all) do
    if b.alive and b.name:sub(1, 1) ~= " " then
      local r = buffer_root(b)
      if r then
        local g = ensure_group(r, r, project_name(r))
        g.bufs[#g.bufs + 1] = b
      else
        local g = groups[other_key] or { root = nil, label = "other", bufs = {} }
        groups[other_key] = g
        g.bufs[#g.bufs + 1] = b
      end
    end
  end
  if groups[other_key] then order[#order + 1] = other_key end

  local ordered = {}
  local meta = {} -- buf.name -> { group_label, is_active, root, buf }
  local max_label = 5
  for _, key in ipairs(order) do
    local g = groups[key]
    if #g.bufs > 0 then
      if #g.label + 2 > max_label then max_label = #g.label + 2 end
      for _, b in ipairs(g.bufs) do
        if b ~= cur_buf then
          ordered[#ordered + 1] = b.name
          meta[b.name] = { label = g.label, active = (g.root ~= nil and g.root == cur_root), root = g.root, buf = b }
        end
      end
    end
  end
  -- Current buffer last (matches standard C-x b so RET switches to the 2nd MRU buffer).
  if cur_buf and cur_buf.alive and cur_buf.name:sub(1, 1) ~= " " then
    local r = buffer_root(cur_buf)
    local label = r and project_name(r) or "other"
    if #label + 2 > max_label then max_label = #label + 2 end
    ordered[#ordered + 1] = cur_buf.name
    meta[cur_buf.name] = { label = label, active = (r ~= nil and r == cur_root), root = r, buf = cur_buf }
  end

  local default_buf = ordered[1] and cub.buffer.get(ordered[1]) or cur_buf
  local p = not other_window and N.preview.start()
  local own = cub.view.current().buf
  local col_w = math.min(max_label, 22)

  local text = cub.prompt.read("switch to buffer", {
    source = {
      category = "buffer",
      sort = "none",
      preselect = "first",
      candidates = function()
        local cands = {}
        for i = 1, #ordered do cands[i] = { text = ordered[i] } end
        return cands
      end,
      annotate = function(cand)
        local m = meta[cand.text]
        if not m then return nil end
        local b = m.buf
        local fields = {
          { text = "[" .. m.label .. "]", face = m.active and "completion_key" or nil, width = col_w },
          { text = b:is_dirty() and "*" or " ", face = b:is_dirty() and "completion_key" or nil },
          { text = b.major_mode or "", width = 14 },
        }
        if b.path and b.path ~= "" then
          fields[#fields + 1] = { text = rel_path(m.root, b.path) }
        elseif b.dired and b.dired.dir then
          fields[#fields + 1] = { text = rel_path(m.root, b.dired.dir) }
        end
        return fields
      end,
    },
    on_select = p and function(name)
      local b = cub.buffer.get(name)
      if b and b ~= own then p.show(b) else p.reset() end
    end or nil,
    on_done = p and p.finish or nil,
  })
  if not text then return end
  local target = text == "" and default_buf or cub.buffer.get(text) or cub.buffer.new(text)
  if target then
    if other_window then
      cub.window.display_buffer(target, { select = true, other = true })
    else
      switch_current(target)
    end
  end
end

-- ---- Project switching & action dispatcher

local function dispatch_action(root)
  cub.echo.show("Project (" .. project_name(root) .. "): [f]ile [g]rep [b]uffer [d]ired [c]ompile")
  local key = cub.keymap.read_key()
  cub.echo.show("")
  if not key or key == "escape" then return end
  if key == "f" then find_file_in(root)
  elseif key == "g" or key == "r" then rg_in(root)
  elseif key == "b" then switch_project_buffer(root)
  elseif key == "d" then open_dired(root)
  elseif key == "c" then compile_in(root)
  end
end

local function switch_project()
  local use_dispatch = cub.commands.prefix_arg ~= nil
  local root = ask_root(true)
  if not root then return end

  active_root = root
  N.project.remember(root)

  if use_dispatch then
    return dispatch_action(root)
  end

  if opts.switch_action == "dired" then
    open_dired(root)
  elseif opts.switch_action == "find_file" then
    find_file_in(root)
  else
    local buf = project_buffers(root, false)[1]
    if buf then switch_current(buf) else find_file_in(root) end
  end
end

-- ---- Project closing, discovery & removal

-- What windows show instead of a closed buffer of `root`.
local function replacement(root)
  for _, b in ipairs(cub.buffer.list()) do
    local r = buffer_root(b)
    if r ~= root and b.name:sub(1, 1) ~= " " and (r or not b.special) then return b end
  end
  return cub.buffer.get("*scratch*") or cub.buffer.new("*scratch*")
end

local function close_project()
  -- For a file of no project the last active one would be a guess: ask.
  local cur = cub.buffer.current()
  local root = ask_root(cur.path ~= nil and not buffer_root(cur))
  if not root then return end
  local bufs, dirty, names = {}, {}, {}
  for _, b in ipairs(project_buffers(root, false)) do
    if not global_set[b.name] then
      bufs[#bufs + 1] = b
      if Unsaved.is(b) then
        dirty[#dirty + 1] = b
        names[#names + 1] = b.path and rel_path(root, b.path) or b.name
      end
    end
  end
  if #bufs == 0 then
    cub.echo.show("No buffers in project " .. project_name(root))
    return
  end

  local kept, failure = {}, nil
  if #dirty > 0 then
    local answer = Unsaved.ask(names, true)
    if not answer then return end
    if answer == "save" then
      for i, b in ipairs(dirty) do
        local why = b.alive and Unsaved.save(b)
        if why then failure = names[i] .. ": " .. why end
      end
    end
    -- Looked at again: a save can wait in the clash view while other files are edited.
    for _, b in ipairs(bufs) do
      if answer ~= "discard" and b.alive and Unsaved.is(b) then
        kept[b] = true
        -- A commit message stays together with its summary.
        if b.vcs_commit then kept[b.vcs_commit.summary] = true end
      end
    end
  end

  local closing, closed, held = {}, 0, 0
  for _, b in ipairs(bufs) do
    if kept[b] then
      held = held + 1
    else
      closing[b] = true
      closed = closed + 1
    end
  end
  local windows = {}
  for _, w in ipairs(cub.window.all()) do
    if closing[w.view.buf] then windows[#windows + 1] = w end
  end
  for _, b in ipairs(bufs) do
    -- A buffer's kill hooks may have killed another one already.
    if closing[b] and b.alive then cub.buffer.kill(b) end
  end
  if #windows > 0 then
    local other = replacement(root)
    for _, w in ipairs(windows) do
      if not w.deleted then cub.window.set_buffer(w, other) end
    end
  end
  if held == 0 and active_root == root then
    active_root = buffer_root(cub.buffer.current())
  end

  local msg = string.format("Closed project %s (%d %s)", project_name(root), closed,
    closed == 1 and "buffer" or "buffers")
  if held > 0 then msg = msg .. ", kept " .. held end
  if failure then
    cub.echo.error(msg .. "; " .. failure)
  else
    cub.echo.show(msg)
  end
end

local function discover_in(dir, depth, found)
  if depth < 0 then return end
  dir = N.realpath(dir) or dir
  local st = N.stat(dir)
  if not st or not st.is_dir then return end
  if N.project.root(dir) == dir then
    -- Asking for a scan picks what it finds.
    if cub.vars.get("project_auto_remember") then N.project.remember(dir) else N.project.add(dir) end
    found[#found + 1] = dir
    -- A folder the user added may hold repositories of its own.
    if N.project.has_marker(dir) then return end
  end
  if depth == 0 then return end
  local entries = N.list_dir(dir) or {}
  for _, entry in ipairs(entries) do
    if entry:sub(-1) == "/" then
      local name = entry:sub(1, -2)
      if name:sub(1, 1) ~= "." then
        discover_in(dir .. "/" .. name, depth - 1, found)
      end
    end
  end
end

local function discover_projects()
  local paths = opts.search_paths or {}
  if #paths == 0 then
    local dir = cub.prompt.read("Discover projects under", { source = cub.sources.files({ dirs_only = true }) })
    if not dir or dir == "" then return end
    paths = { { path = dir, depth = 2 } }
  end
  local found = {}
  for _, spec in ipairs(paths) do
    local p = type(spec) == "table" and spec.path or spec
    local d = type(spec) == "table" and (spec.depth or 2) or 2
    if type(p) == "string" and p ~= "" then
      local expanded = cub.buffer.normalize_path(cub.sources.expand(p))
      discover_in(expanded, d, found)
    end
  end
  cub.echo.show(string.format("Discovered %d project(s)", #found))
end

local function remove_project()
  local known = N.project.list()
  if #known == 0 then
    cub.echo.show("No known projects")
    return
  end
  local root = cub.prompt.read("Remove project", {
    source = cub.sources.names(function() return known end, "none"),
  })
  if not root or root == "" then return end
  N.project.forget(root)
  Bookmarks.forget(root)
  if active_root == root then active_root = nil end
  cub.echo.show("Removed project " .. root)
end

local function add_project()
  local buf = cub.buffer.current()
  local dir = buf.dired and buf.dired.dir
    or buf.path and buf.path:match("^(.*)/")
    or cub.buffer.normalize_path(".")
  local text = cub.prompt.read("Add project", {
    initial = dir:sub(-1) == "/" and dir or (dir .. "/"),
    source = cub.sources.files({ dirs_only = true, preselect = "prompt" }),
  })
  if not text or text == "" then return end
  local root, err = N.project.add(cub.sources.expand(text))
  if not root then
    cub.echo.error(err)
    return
  end
  cub.echo.show("Added project " .. root)
end

-- ---- Commands & setup

-- A session command may have replaced every buffer: the active project follows what is shown.
local function session_command(fn)
  return function()
    fn()
    active_root = buffer_root(cub.buffer.current())
  end
end

local function register_commands()
  cub.command("projectile_switch_project", switch_project,
    "Switch to a project's last used buffer, or find a file in it (C-u for action menu)")
  cub.command("projectile_find_file", function()
    local root = ask_root(false)
    if root then find_file_in(root) end
  end, "Find a file in the current project")
  cub.command("projectile_rg", function()
    local root = ask_root(false)
    if root then rg_in(root) end
  end, "Search the current project with ripgrep")
  cub.command("projectile_switch_buffer", function()
    local root = ask_root(false)
    if root then switch_project_buffer(root) end
  end, "Switch to a buffer in the current project")
  cub.command("projectile_switch_to_buffer_grouped", function()
    switch_buffer_grouped(false)
  end, "Switch to any buffer, grouped and annotated by project")
  cub.command("projectile_compile", function()
    local root = ask_root(false)
    if root then compile_in(root) end
  end, "Run compile in the current project root")
  cub.command("projectile_dired", function()
    local root = ask_root(false)
    if root then open_dired(root) end
  end, "Open Dired at the current project root")
  cub.command("projectile_close_project", close_project,
    "Close every buffer of the current project, asking about unsaved files")
  cub.command("projectile_new_session", session_command(Session.new_session),
    "Start a named session; without one open, the open buffers become part of it")
  cub.command("projectile_open_session", session_command(Session.open_session),
    "Open a saved session, saving and closing the open one first")
  cub.command("projectile_save_session", Session.save_session, "Save the open session now")
  cub.command("projectile_close_session", session_command(Session.close_session),
    "Save the open session, close its buffers and continue without one")
  cub.command("projectile_delete_session", Session.delete_session, "Delete a saved session")
  cub.command("projectile_discover", discover_projects,
    "Scan search_paths for projects and add them to the known-projects list")
  cub.command("projectile_remove_project", remove_project,
    "Remove a project from the known list and delete its bookmarks")
  cub.command("projectile_add_project", add_project,
    "Add a directory to the known projects, with or without a .git, .jj or .hg marker")

  -- Harpoon-style per-project bookmarks
  cub.command("projectile_bookmark_add", function()
    local root = ask_root(false)
    if not root then return end
    local v = cub.view.current()
    local slot, updated = Bookmarks.add(root, v.buf, v:point())
    if not slot then
      cub.echo.error(updated)
      return
    end
    cub.echo.show(string.format("%s project bookmark [%d]: %s",
      updated and "Updated" or "Pinned", slot, rel_path(root, v.buf.path)))
  end, "Pin the current file and location to this project's bookmarks")

  cub.command("projectile_bookmark_jump", function()
    local root = ask_root(false)
    if not root then return end
    local idx = Bookmarks.pick(root, "Project bookmark (" .. project_name(root) .. ")")
    if idx then Bookmarks.jump(root, idx) end
  end, "Jump to a bookmarked location in the current project")

  cub.command("projectile_bookmark_remove", function()
    local root = ask_root(false)
    if not root then return end
    local idx = Bookmarks.pick(root, "Remove bookmark (" .. project_name(root) .. ")")
    if idx then
      local removed = Bookmarks.remove(root, idx)
      if removed then cub.echo.show("Removed bookmark: " .. (removed.rel or removed.path)) end
    end
  end, "Remove a bookmark from the current project")

  for i = 1, 9 do
    cub.command("projectile_bookmark_" .. i, function()
      local root = ask_root(false)
      if root then Bookmarks.jump(root, i) end
    end, "Jump to project bookmark slot " .. i)
  end
end

local function bind_keys()
  if opts.prefix and opts.prefix ~= "" then
    local p = opts.prefix .. " "
    cub.bind(p .. "p", "projectile_switch_project")
    cub.bind(p .. "a", "projectile_add_project")
    cub.bind(p .. "f", "projectile_find_file")
    cub.bind(p .. "g", "projectile_rg")
    cub.bind(p .. "r", "projectile_rg")
    cub.bind(p .. "b", "projectile_switch_buffer")
    cub.bind(p .. "S-b", "projectile_switch_to_buffer_grouped")
    cub.bind(p .. "c", "projectile_compile")
    cub.bind(p .. "d", "projectile_dired")
    cub.bind(p .. "t", "project_open_terminal")
    cub.bind(p .. "k", "projectile_close_project")
    cub.bind(p .. "n", "projectile_new_session")
    cub.bind(p .. "o", "projectile_open_session")
    cub.bind(p .. "s", "projectile_save_session")
    cub.bind(p .. "m", "projectile_bookmark_add")
    cub.bind(p .. "j", "projectile_bookmark_jump")
    cub.bind(p .. "S-m", "projectile_bookmark_remove")
    cub.bind(p .. "S-d", "projectile_discover")
    cub.bind(p .. "S-r", "projectile_remove_project")
    for i = 1, 9 do
      cub.bind(p .. tostring(i), "projectile_bookmark_" .. i)
    end
  end
  if opts.group_buffers then
    cub.bind("C-x b", "projectile_switch_to_buffer_grouped")
  end
end

local function install_hooks()
  cub.hook("buffer_opened", function(buf)
    Session.opened(buf)
    local r = buffer_root(buf)
    if r then
      active_root = r
    elseif active_root and buf and buf.special then
      buf.locals.projectile_root = active_root
    end
  end)

  cub.hook("view_buffer_changed", function(_, buf)
    local r = buffer_root(buf)
    if r then active_root = r end
  end)

  Session.auto_save = opts.auto_save
  N.state.on_save(Session.autosave)
end

local function maybe_restore_on_start()
  if not opts.restore_on_start then return end
  cub.timer.after(0, function()
    -- Only when cub started without explicit files or directories.
    for _, b in ipairs(cub.buffer.list()) do
      if b.alive and (b.dired or (b.path and b.path ~= "")) then return end
    end
    -- In a command, so that reopening a file may ask its questions.
    cub.commands.run(session_command(Session.open_last))
  end)
end

return {
  doc = "Project switching, project-grouped buffers, Harpoon-style bookmarks, and named sessions",
  setup = function(_, user_opts)
    if type(user_opts) == "table" then
      for k, v in pairs(user_opts) do opts[k] = v end
    end
    rebuild_global_set()
    register_commands()
    bind_keys()
    install_hooks()
    Session.import()
    maybe_restore_on_start()
  end,
  -- Exposed for tests and user scripts.
  active = function() return active_root end,
  set_active = function(r) active_root = r end,
  session = Session,
  bookmarks = Bookmarks,
  project_buffers = project_buffers,
  discover = discover_projects,
}
