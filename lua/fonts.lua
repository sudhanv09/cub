-- fonts: named font families, resolved to their four files and registered with core.
--
-- A family is { family = "Noto Sans Mono" } and/or explicit files { regular =, bold =,
-- italic =, bold_italic = }. Styles without a file are the variants fontconfig has for
-- the family (of `family`, or of the family of `regular`); a style with neither is
-- drawn with the regular font, and bold_italic falls back to bold, then italic.
--
-- "mono" is the default family: every view draws with it and its regular font is the
-- main font, whose metrics all layout uses. It comes from the settings font_family,
-- font_path, font_bold and font_italic. The setting fallback_fonts (files tried for
-- glyphs a font lacks; nil: fc-match candidates) applies to every family.
--
-- API
--   fonts.define(name, spec, doc?) -> id
--     Ids are allocated in definition order; redefining keeps the id. Faces use a family
--     by name. Once fonts.apply ran the family loads at once and a failure raises.
--   fonts.id(name) -> id | nil
--   fonts.get(name) -> { name, id, spec, doc } | nil
--   fonts.installed() -> sorted family names fontconfig knows
--   fonts.apply() -> ok, problems
--     Loads every family into core (window mode; config.apply calls it). ok = false:
--     the main font could not be loaded and the previous one stays. problems is nil or
--     a message naming what failed.
local core = require "core"
local vars = require "vars"

local M = {}

local STYLES = {
  { key = "bold", bold = true, italic = false },
  { key = "italic", bold = false, italic = true },
  { key = "bold_italic", bold = true, italic = true },
}
local SPEC_KEYS = { family = true, regular = true, bold = true, italic = true, bold_italic = true }
-- fontconfig aliases: they name no family of their own.
local ALIASES = { monospace = true, mono = true, serif = true, sans = true, ["sans-serif"] = true }

-- name -> { name, id, spec, doc, ids = loaded font ids by style }
local by_name = {
  mono = {
    name = "mono", id = core.ui.FAMILY_DEFAULT, spec = { family = "monospace" },
    doc = "The default family, from the font_family setting.",
  },
}
local by_id = { by_name.mono }
local applied = false
-- Reserve the prose id at module load, so a custom family can never take
-- it: the first M.define allocates #by_id + 1 = 3.
by_name.prose = { name = "prose", id = 2, spec = { family = "sans" },
  doc = "The proportional family for variable-pitch views." }
by_id[2] = by_name.prose
local queries = {} -- fontconfig command -> output, so zooming spawns nothing

local function output(command)
  local p = io.popen(command .. " 2>/dev/null")
  if not p then return "" end
  local out = p:read("*a")
  p:close()
  return out or ""
end

local function query(command)
  local out = queries[command]
  if not out then
    out = output(command)
    queries[command] = out
  end
  return out
end

local function quote(s) return "'" .. s:gsub("'", "'\\''") .. "'" end

local function parse_face(out)
  local file, index, weight, slant, families = out:match("^([^\t]+)\t(%d+)\t([^\t]*)\t([^\t]*)\t(.*)$")
  if not file then return nil end
  index = tonumber(index)
  return {
    path = file, index = index % 65536,
    instance = index >= 65536, -- a named instance of a variable font
    weight = tonumber(weight), slant = tonumber(slant), families = families,
  }
end

local function match_pattern(family, bold, italic)
  return family:gsub("[\\%-:,]", "\\%0") .. ":weight=" .. (bold and "bold" or "regular")
    .. ":slant=" .. (italic and "italic" or "roman") .. ":variable=False"
end

-- The face fc-match picks for a family and style, or nil.
local function match(family, bold, italic)
  local out = query("fc-match -f '%{file}\\t%{index}\\t%{weight}\\t%{slant}\\t%{family}' "
    .. quote(match_pattern(family, bold, italic)))
  return parse_face(out)
end

-- Runs several fc-match queries in parallel inside one shell when none are cached yet.
local function match_many(family, styles)
  local results, pending = {}, {}
  for i = 1, #styles do
    local s = styles[i]
    local cmd = "fc-match -f '%{file}\\t%{index}\\t%{weight}\\t%{slant}\\t%{family}' "
      .. quote(match_pattern(family, s.bold, s.italic))
    local cached = queries[cmd]
    if cached then
      results[s.key] = parse_face(cached)
    else
      pending[#pending + 1] = { key = s.key, cmd = cmd, pat = match_pattern(family, s.bold, s.italic) }
    end
  end
  if #pending == 1 then
    local p = pending[1]
    results[p.key] = parse_face(query(p.cmd))
  elseif #pending > 1 then
    local parts = {}
    for i = 1, #pending do
      local p = pending[i]
      parts[i] = "fc-match -f '" .. p.key .. "\\t%{file}\\t%{index}\\t%{weight}\\t%{slant}\\t%{family}\\n' "
        .. quote(p.pat) .. " &"
    end
    parts[#parts + 1] = "wait"
    local raw = output(table.concat(parts, "\n"))
    local by_key = {}
    for line in raw:gmatch("[^\n]+") do
      local key, rest = line:match("^([^\t]+)\t(.*)$")
      if key then by_key[key] = rest end
    end
    for i = 1, #pending do
      local p = pending[i]
      local rest = by_key[p.key] or ""
      queries[p.cmd] = rest
      results[p.key] = parse_face(rest)
    end
  end
  return results
end

-- The name in the comma-separated list `families` equal to `name`, ignoring case.
local function family_in(families, name)
  name = name:lower()
  for f in families:gmatch("[^,]+") do
    if f:lower() == name then return f end
  end
  return nil
end

-- A variant is real when it is the family's own face of that weight and slant.
-- Synthetic obliques name the regular file; stb cannot draw named instances.
local function check_variant(face, family, style, regular)
  if not face or face.instance or not face.weight or not face.slant then return nil end
  if not family_in(face.families, family) then return nil end
  -- FC_WEIGHT_DEMIBOLD = 180, FC_SLANT_ITALIC = 100.
  if (face.weight >= 180) ~= style.bold or (face.slant >= 100) ~= style.italic then return nil end
  if face.path == regular.path and face.index == regular.index then return nil end
  return face
end

-- Disk cache for resolved font families (skips spawning fc-match on warm starts).
-- Invalidated automatically whenever fontconfig's cache/config/font directories change
-- or a cached font file disappears.
local state_mod, merge_registered

local function font_state()
  if cub_options and cub_options.clean then return nil end
  if not state_mod then state_mod = require "state" end
  if not state_mod.is_enabled() then return nil end
  if not merge_registered then
    merge_registered = true
    state_mod.set_merge("fonts", function(loc, disk)
      if type(disk) ~= "table" or disk.stamp ~= loc.stamp or type(disk.entries) ~= "table" then
        return loc
      end
      if type(loc.entries) ~= "table" then loc.entries = {} end
      for k, v in pairs(disk.entries) do
        if loc.entries[k] == nil then loc.entries[k] = v end
      end
      return loc
    end)
  end
  return state_mod
end

local function fc_stamp()
  local home = os.getenv("HOME")
  local dirs = { "/var/cache/fontconfig", "/etc/fonts/conf.d", "/etc/fonts/fonts.conf" }
  if home and home ~= "" then
    local cache = os.getenv("XDG_CACHE_HOME")
    local cfg = os.getenv("XDG_CONFIG_HOME")
    local data = os.getenv("XDG_DATA_HOME")
    dirs[#dirs + 1] = ((cache and cache ~= "") and cache or (home .. "/.cache")) .. "/fontconfig"
    dirs[#dirs + 1] = ((cfg and cfg ~= "") and cfg or (home .. "/.config")) .. "/fontconfig"
    dirs[#dirs + 1] = ((data and data ~= "") and data or (home .. "/.local/share")) .. "/fonts"
    dirs[#dirs + 1] = home .. "/.fonts"
  end
  local parts = {}
  for i = 1, #dirs do
    local st = core.file.stat(dirs[i])
    parts[i] = st and tostring(st.mtime_ns) or "0"
  end
  return table.concat(parts, ";")
end

local function spec_key(spec)
  return table.concat({
    spec.family or "", spec.regular or "", spec.bold or "", spec.italic or "", spec.bold_italic or "",
  }, "\31")
end

local function cached_resolve(spec)
  local st = font_state()
  if not st then return nil end
  local tbl = st.get("fonts")
  if type(tbl) ~= "table" or type(tbl.entries) ~= "table" then return nil end
  local stamp = fc_stamp()
  if tbl.stamp ~= stamp then return nil end
  local entry = tbl.entries[spec_key(spec)]
  if type(entry) ~= "table" or type(entry.regular) ~= "table" then return nil end
  local out = {}
  for _, k in ipairs { "regular", "bold", "italic", "bold_italic" } do
    local f = entry[k]
    if f ~= nil then
      if type(f) ~= "table" or type(f.path) ~= "string" or type(f.index) ~= "number" then return nil end
      if not core.file.stat(f.path) then return nil end
      out[k] = { path = f.path, index = f.index }
    end
  end
  return out
end

local function save_resolve(spec, files)
  local st = font_state()
  if not st then return end
  local tbl = st.get("fonts")
  local stamp = fc_stamp()
  if tbl.stamp ~= stamp or type(tbl.entries) ~= "table" then
    tbl.stamp = stamp
    tbl.entries = {}
  end
  local entry = {}
  for _, k in ipairs { "regular", "bold", "italic", "bold_italic" } do
    local f = files[k]
    if f then entry[k] = { path = f.path, index = f.index } end
  end
  tbl.entries[spec_key(spec)] = entry
  st.touch("fonts")
end

-- spec -> { regular = { path, index }, bold = ..., ... } | nil, err
local function resolve(spec)
  local cached = cached_resolve(spec)
  if cached then return cached end
  local files, family = {}, nil
  local need_styles = {}
  for _, style in ipairs(STYLES) do
    if spec[style.key] then
      files[style.key] = { path = spec[style.key], index = 0 }
    else
      need_styles[#need_styles + 1] = style
    end
  end
  if spec.regular then
    files.regular = { path = spec.regular, index = 0 }
    if #need_styles > 0 then
      family = query("fc-scan -f '%{family[0]}\\n' " .. quote(spec.regular)):match("^[^\n]+")
    end
  else
    local face = match(spec.family, false, false)
    if not face then return nil, "fc-match found no font for " .. spec.family end
    family = family_in(face.families, spec.family)
    if not family then
      if not ALIASES[spec.family:lower()] then return nil, "no font family named " .. spec.family end
      family = face.families:match("^[^,]+")
    end
    files.regular = face
  end
  if family and #need_styles > 0 then
    local faces = match_many(family, need_styles)
    for i = 1, #need_styles do
      local style = need_styles[i]
      files[style.key] = check_variant(faces[style.key], family, style, files.regular)
    end
  end
  files.bold_italic = files.bold_italic or files.bold or files.italic
  save_resolve(spec, files)
  return files
end

local function free(ids)
  for _, id in pairs(ids) do core.ui.font_free(id) end
end

-- Loads a family and hands it to core; the previous fonts are dropped only once the
-- new ones are in. -> ok, problems (array of messages)
local function register(rec)
  local files, err = resolve(rec.spec)
  if not files then return false, { err } end
  local ids, problems = {}, {}
  local id, load_err = core.ui.font_load(files.regular.path, files.regular.index)
  if not id then return false, { files.regular.path .. ": " .. load_err } end
  ids.regular = id
  for _, style in ipairs(STYLES) do
    local file = files[style.key]
    if file then
      local vid, verr = core.ui.font_load(file.path, file.index)
      if vid then
        ids[style.key] = vid
      elseif rec.spec[style.key] then
        problems[#problems + 1] = file.path .. ": " .. verr
      end
    end
  end
  core.ui.family_set(rec.id, ids)
  if rec.ids then free(rec.ids) end
  rec.ids = ids
  core.ui.family_fallbacks(rec.id, vars.get("fallback_fonts"))
  return true, problems
end

function M.define(name, spec, doc)
  if type(name) ~= "string" or name == "" then error("fonts.define: name must be a non-empty string", 2) end
  if name == "mono" then
    error("fonts.define: mono is set by font_family, font_path, font_bold and font_italic", 2)
  end
  if name == "prose" then
    error("fonts.define: prose is set by prose_font_family", 2)
  end
  if type(spec) ~= "table" then error("fonts.define " .. name .. ": spec must be a table", 2) end
  if doc ~= nil and type(doc) ~= "string" then error("fonts.define " .. name .. ": doc must be a string", 2) end
  for k, v in pairs(spec) do
    if not SPEC_KEYS[k] or type(v) ~= "string" or v == "" then
      error("fonts.define " .. name .. ": bad field " .. tostring(k), 2)
    end
  end
  if not spec.family and not spec.regular then
    error("fonts.define " .. name .. ": spec needs family or regular", 2)
  end
  local rec = by_name[name]
  if not rec then
    local id = #by_id + 1
    if id >= core.ui.MAX_FAMILIES then error("fonts.define " .. name .. ": too many families", 2) end
    rec = { name = name, id = id }
    by_name[name] = rec
    by_id[id] = rec
  end
  rec.spec, rec.doc = spec, doc
  if applied then
    local _, problems = register(rec)
    if #problems > 0 then error("fonts.define " .. name .. ": " .. table.concat(problems, "; "), 2) end
  end
  return rec.id
end

function M.id(name)
  local rec = by_name[name]
  return rec and rec.id
end

function M.get(name)
  local rec = by_name[name]
  return rec and { name = rec.name, id = rec.id, spec = rec.spec, doc = rec.doc }
end

-- Loads the prose family as prose_font_family names it now. -> ok, problems
local function register_prose()
  local rec = by_name.prose
  rec.spec = { family = vars.get("prose_font_family") or "sans" }
  local ok, problems = register(rec)
  -- A family that failed is not tried again until the setting changes or fonts.apply runs.
  rec.failed = not ok and rec.spec.family or nil
  return ok, problems
end

-- The prose family (a proportional one), loaded lazily on first use,
-- named by prose_font_family. nil (the caller falls back to mono) when it cannot load.
function M.prose()
  local rec = by_name.prose
  if rec.ids then return rec end
  if rec.failed == (vars.get("prose_font_family") or "sans") or not register_prose() then return nil end
  return rec
end

function M.installed()
  local names, seen = {}, {}
  for name in output("fc-list -f '%{family[0]}\\n'"):gmatch("[^\n]+") do
    if not seen[name] then
      seen[name] = true
      names[#names + 1] = name
    end
  end
  table.sort(names)
  return names
end

function M.apply()
  applied = true
  by_name.mono.spec = {
    family = vars.get("font_family"), regular = vars.get("font_path"),
    bold = vars.get("font_bold"), italic = vars.get("font_italic"),
  }
  local problems = {}
  local prose = by_name.prose
  for i = 1, #by_id do
    local rec = by_id[i]
    local ok, failed = true, {}
    if rec ~= prose then
      ok, failed = register(rec)
    elseif rec.ids and rec.spec.family == (vars.get("prose_font_family") or "sans") then
      core.ui.family_fallbacks(rec.id, vars.get("fallback_fonts"))
    elseif rec.ids or rec.failed then -- in use: follow the setting
      ok, failed = register_prose()
    end
    for _, message in ipairs(failed) do
      problems[#problems + 1] = i == 1 and message or rec.name .. ": " .. message
    end
    if not ok and i == 1 then return false, table.concat(problems, "; ") end
  end
  return true, problems[1] and table.concat(problems, "; ") or nil
end

return M
