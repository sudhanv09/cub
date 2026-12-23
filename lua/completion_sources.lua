-- completion_sources: the built-in completion sources (contract: lua/completion.lua).
--
-- Frozen interface (0.4.2 contract, 0.5.1 additions)
--   sources.commands() / sources.variables() / sources.buffers() -> source
--   sources.names(fn) -> source           fn() -> array of strings (Dired "j")
--   sources.files(opts?) -> source        opts.dirs_only: directories only
--                                         opts.preselect: passed through as source.preselect
--                                         sort "alpha"; styles { "basic", "partial", "orderless" };
--                                         lists each directory and checks each symlink for being
--                                         a directory at most once per source (per prompt).
--   sources.buffers()                     sort "none", preselect "first": most recently used
--                                         first (order of buffer.list()), the current buffer last.
--   sources.substitute(input) -> string   what a typed file name means: text before the last "//"
--                                         or "/~/" (also a final "/~") is dropped:
--                                         "/a//etc" -> "/etc", "/a/~/x" -> "~/x". "~" is kept.
--   sources.expand(input) -> string       substitute, then a leading "~" or "~/" -> $HOME.
--                                         Callers apply it to the accepted text of a file prompt.
local core = require "core"
local vars = require "vars"
local commands = require "commands"
local buffer = require "buffer"

local M = {}

local function from_names(names, prefix)
  local out = {}
  for i = 1, #names do
    out[i] = { text = names[i], prefix = prefix }
  end
  return out
end

function M.commands()
  return {
    category = "command",
    words = true,
    candidates = function()
      return from_names(commands.list())
    end,
  }
end

function M.variables()
  return {
    category = "variable",
    words = true,
    candidates = function()
      return from_names(vars.list())
    end,
  }
end

local function live_buffer_names()
  local current = buffer.current()
  local names, current_name = {}, nil
  for _, b in ipairs(buffer.list()) do
    local name = b.name
    if name:sub(1, 1) ~= " " and name ~= "*Completions*" then
      if b == current then
        current_name = name
      else
        names[#names + 1] = name
      end
    end
  end
  if current_name then
    names[#names + 1] = current_name
  elseif current and #names > 0 then
    -- buffer.current() is a hidden minibuffer while a prompt is open; the MRU list then
    -- starts with the buffer the prompt was opened from, which belongs last.
    local first = table.remove(names, 1)
    names[#names + 1] = first
  end
  return names
end

function M.buffers()
  return {
    category = "buffer",
    sort = "none",
    preselect = "first",
    styles = { "basic", "partial", "substring" },
    candidates = function()
      return from_names(live_buffer_names())
    end,
  }
end

function M.names(fn)
  return {
    category = "name",
    candidates = function()
      return from_names(fn())
    end,
  }
end

---------------------------------------------------------------------------
-- File names
---------------------------------------------------------------------------

-- Index of the first byte after the last path reset ("//", "/~/" or a final "/~").
local function last_reset(input)
  local keep
  local i = 1
  while true do
    local s = input:find("//", i, true)
    if not s then break end
    if not keep or s + 1 > keep then keep = s + 1 end
    i = s + 1
  end
  i = 1
  while true do
    local s = input:find("/~/", i, true)
    if not s then break end
    if not keep or s + 1 > keep then keep = s + 1 end
    i = s + 1
  end
  if #input >= 2 and input:sub(-2) == "/~" then
    if not keep or #input > keep then keep = #input end
  end
  return keep
end

function M.substitute(input)
  local keep = last_reset(input)
  if keep then return input:sub(keep) end
  return input
end

function M.expand(input)
  local path = M.substitute(input)
  if path == "~" or path:sub(1, 2) == "~/" then
    local home = os.getenv("HOME") or "~"
    if home ~= "~" then
      path = home .. path:sub(2)
    end
  end
  return path
end

local function split_dir(path)
  local dir = path:match("^(.*)/")
  if dir then return dir .. "/", path:sub(#dir + 2) end
  return "", path
end

local function join_path(base, name)
  if base == "" then return name end
  if base:sub(-1) == "/" then return base .. name end
  return base .. "/" .. name
end

local function has_ignored_extension(name, ignored)
  for i = 1, #ignored do
    local ext = ignored[i]
    if ext ~= "" and #name >= #ext and name:sub(-#ext) == ext then
      return true
    end
  end
  return false
end

-- Lists fs_dir as candidates for `field`, keeping only entries accepted by match.
-- display_prefix replaces the input prefix of every returned candidate.
local function list_dir_candidates(fs_dir, field, match, dirs_only, display_prefix, list_dir, is_dir)
  local names = list_dir(fs_dir)
  if not names then return nil end
  local ignored = vars.get("completion_ignored_extensions") or {}
  local out = {}
  for i = 1, #names do
    local entry = names[i]
    local is_directory = entry:sub(-1) == "/"
    local text, keep = entry, false
    if is_directory then
      keep = match(field, text)
    else
      local matched = match(field, entry)
      if matched or match(field, entry .. "/") then
        if is_dir(join_path(fs_dir, entry)) then
          text = entry .. "/"
          is_directory = true
          keep = true
        else
          keep = matched
        end
      end
    end
    if keep and (not dirs_only or is_directory) then
      local low = not is_directory and has_ignored_extension(entry, ignored)
      out[#out + 1] = { text = text, prefix = display_prefix, low = low or nil }
    end
  end
  return out
end

local function join_display(base, name)
  if base == "" then return name end
  return join_path(base, name)
end

-- Walks a directory part that does not exist: existing components are kept as typed,
-- missing ones are matched against subdirectory names with the partial style. The last
-- component (the field) uses match, whatever style is being tried.
local function walk_candidates(dir_display, field, match, dirs_only, list_dir, is_dir)
  local partial = require("completion").styles.partial
  local absolute = dir_display:sub(1, 1) == "/"
  local rest = absolute and dir_display:sub(2) or dir_display
  if rest:sub(-1) == "/" then rest = rest:sub(1, -2) end
  local comps = {}
  for comp in rest:gmatch("[^/]+") do comps[#comps + 1] = comp end
  local states = { { display = absolute and "/" or "", fs = absolute and "/" or "." } }
  for i = 1, #comps do
    local comp = comps[i]
    local next_states = {}
    for j = 1, #states do
      local st = states[j]
      if comp == "." or comp == ".." then
        next_states[#next_states + 1] = {
          display = join_display(st.display, comp),
          fs = join_path(st.fs, comp),
        }
      else
        local path = join_path(st.fs, comp)
        if is_dir(path) then
          next_states[#next_states + 1] = {
            display = join_display(st.display, comp),
            fs = path,
          }
        else
          local names = list_dir(st.fs)
          if names then
            for k = 1, #names do
              local entry = names[k]
              if entry:sub(-1) == "/" then
                local name = entry:sub(1, -2)
                if partial(comp, name) then
                  next_states[#next_states + 1] = {
                    display = join_display(st.display, name),
                    fs = join_path(st.fs, name),
                  }
                end
              end
            end
          end
        end
      end
    end
    states = next_states
    if #states == 0 then return {} end
  end
  local out = {}
  for i = 1, #states do
    local st = states[i]
    local prefix = st.display == "/" and "/" or (st.display .. "/")
    local cands = list_dir_candidates(st.fs, field, match, dirs_only, prefix, list_dir, is_dir)
    if cands then
      for k = 1, #cands do out[#out + 1] = cands[k] end
    end
  end
  return out
end

local function file_boundary(input)
  local sub = M.substitute(input)
  local _, field = split_dir(sub)
  return #input - #field
end

function M.files(opts)
  opts = opts or {}
  local dirs_only = opts.dirs_only and true or false
  local list_cache, stat_cache = {}, {}
  local function list_dir(path)
    local v = list_cache[path]
    if not v then
      local names, err = core.file.list(path)
      v = { names = names, err = err }
      list_cache[path] = v
    end
    return v.names, v.err
  end
  local function is_dir(path)
    local v = stat_cache[path]
    if v == nil then
      local st = core.file.stat(path)
      v = st ~= nil and st.is_dir
      stat_cache[path] = v
    end
    return v
  end
  local function candidates(raw_prefix, field, match)
    local sub = M.substitute(raw_prefix .. field)
    local dir, base = split_dir(sub)
    if base == "~" and dir == "" then
      return { { text = "~/", prefix = "" } }
    end
    local fs_dir = dir == "" and "." or M.expand(dir)
    local names, err = list_dir(fs_dir)
    if names then
      return list_dir_candidates(fs_dir, field, match, dirs_only, dir, list_dir, is_dir)
    end
    if err == "not_found" and dir ~= "" and dir ~= "~/" then
      return walk_candidates(dir, field, match, dirs_only, list_dir, is_dir)
    end
    return {}
  end
  return {
    category = "file",
    sort = "alpha",
    preselect = opts.preselect,
    styles = { "basic", "partial", "orderless" },
    boundary = file_boundary,
    candidates = candidates,
  }
end

return M
