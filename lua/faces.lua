-- faces: named text styles mapped to C3 face ids (spans reference faces by id).
--
-- API
--   faces.define(name, spec, doc?) -> id
--     spec: { fg = 0xRRGGBB, bg = 0xRRGGBB, ul_color = 0xRRGGBB, underline = true | "wavy",
--             inverse = bool, extend = bool, bold = bool, italic = bool,
--             family = "a fonts family", inherit = "other_face" }
--     Every field is optional. inherit takes the parent's attributes and lets the spec
--     override them (false clears an inherited underline/inverse/extend/bold/italic); the
--     parent must already be defined. extend paints bg to the right edge on a span's last
--     line. family draws the text with that family's glyphs, on the default font's cells.
--     Redefining a name keeps its id and re-pushes it and every face inheriting from it.
--     Ids are allocated from 1 in definition order; at most 255 faces.
--   faces.id(name) -> id | nil
--   faces.get(name) -> { name, id, spec, doc, source_file, source_line } | nil
--   faces.list() -> array of faces.get records, sorted by name
--
-- Built-in faces (defined at load, in this order so mode_line = 1,
-- mode_line_inactive = 2 and escape = 3 match the ids C3 draws with):
--   mode_line, mode_line_inactive, escape, default, minibuffer_prompt, match, isearch,
--   link, heading, error, warning, code, shadow, completions_highlight
local core = require "core"
local fonts = require "fonts"

local FACE = core.ui.FACE
local MAX_ID = core.ui.MAX_FACES - 1

local M = {}

local by_name = {} -- name -> record { name, id, spec, doc, source_file, source_line }
local by_id = {}   -- id -> record
local face_out = { fg = 0, bg = 0, ul_color = 0, flags = 0, family_id = 0 }

local SPEC_KEYS = {
  fg = "color", bg = "color", ul_color = "color", underline = "underline",
  inverse = "boolean", extend = "boolean", bold = "boolean", italic = "boolean",
  family = "string", inherit = "string",
}

local function check_spec(name, spec)
  if type(spec) ~= "table" then error("faces.define " .. name .. ": spec must be a table", 3) end
  for k, v in pairs(spec) do
    local kind = SPEC_KEYS[k]
    local bad
    if kind == nil then
      bad = "unknown field"
    elseif kind == "color" then
      if type(v) ~= "number" or v % 1 ~= 0 or v < 0 or v > 0xFFFFFF then
        bad = "must be an integer color 0..0xFFFFFF"
      end
    elseif kind == "underline" then
      if type(v) ~= "boolean" and v ~= "wavy" then bad = 'must be a boolean or "wavy"' end
    elseif type(v) ~= kind then
      bad = "must be a " .. kind
    elseif k == "family" and not fonts.id(v) then
      bad = "is not a defined font family"
    end
    if bad then
      error(string.format("faces.define %s: %s %s", name, tostring(k), bad), 3)
    end
  end
  local parent = spec.inherit
  if parent ~= nil then
    -- Walking the parent chain also rejects cycles created by a redefinition.
    local p = parent
    while p ~= nil do
      if p == name then error("faces.define " .. name .. ": inherit cycle through " .. parent, 3) end
      local rec = by_name[p]
      if rec == nil then error("faces.define " .. name .. ": unknown inherit face " .. p, 3) end
      p = rec.spec.inherit
    end
  end
end

-- Attribute lookup through the inherit chain: the nearest spec setting it wins.
local function attr(spec, key)
  while spec ~= nil do
    local v = spec[key]
    if v ~= nil then return v end
    local parent = spec.inherit
    spec = parent and by_name[parent].spec
  end
  return nil
end

local function push(rec)
  local spec = rec.spec
  local flags = 0
  local fg, bg, ul = attr(spec, "fg"), attr(spec, "bg"), attr(spec, "ul_color")
  if fg then flags = flags + FACE.HAS_FG end
  if bg then flags = flags + FACE.HAS_BG end
  if ul then flags = flags + FACE.HAS_UL_COLOR end
  local underline = attr(spec, "underline")
  if underline == "wavy" then
    flags = flags + FACE.WAVY
  elseif underline then
    flags = flags + FACE.UNDERLINE
  end
  if attr(spec, "inverse") then flags = flags + FACE.INVERSE end
  if attr(spec, "extend") then flags = flags + FACE.EXTEND end
  if attr(spec, "bold") then flags = flags + FACE.BOLD end
  if attr(spec, "italic") then flags = flags + FACE.ITALIC end
  local family = attr(spec, "family")
  face_out.fg, face_out.bg, face_out.ul_color, face_out.flags = fg or 0, bg or 0, ul or 0, flags
  face_out.family_id = family and fonts.id(family) or 0
  core.ui.set_face(rec.id, face_out)
end

-- Re-pushes every face whose inherit chain passes through `name`.
local function push_heirs(name)
  for id = 1, #by_id do
    local rec = by_id[id]
    local p = rec.spec.inherit
    while p ~= nil do
      if p == name then push(rec); break end
      p = by_name[p].spec.inherit
    end
  end
end

function M.define(name, spec, doc)
  if type(name) ~= "string" or name == "" then error("faces.define: name must be a non-empty string", 2) end
  if doc ~= nil and type(doc) ~= "string" then error("faces.define " .. name .. ": doc must be a string", 2) end
  check_spec(name, spec)
  local info = debug.getinfo(2, "Sl")
  local rec = by_name[name]
  if rec == nil then
    local id = #by_id + 1
    if id > MAX_ID then error("faces.define " .. name .. ": too many faces (max " .. MAX_ID .. ")", 2) end
    rec = { name = name, id = id }
    by_name[name] = rec
    by_id[id] = rec
  end
  rec.spec, rec.doc = spec, doc
  rec.source_file = info.source:gsub("^@", "")
  rec.source_line = info.currentline
  push(rec)
  push_heirs(name)
  return rec.id
end

function M.id(name)
  local rec = by_name[name]
  return rec and rec.id
end

local function copy(rec)
  return {
    name = rec.name, id = rec.id, spec = rec.spec, doc = rec.doc,
    source_file = rec.source_file, source_line = rec.source_line,
  }
end

function M.get(name)
  local rec = by_name[name]
  return rec and copy(rec)
end

function M.list()
  local out = {}
  for i = 1, #by_id do out[i] = copy(by_id[i]) end
  table.sort(out, function(a, b) return a.name < b.name end)
  return out
end

-- Built-ins, colored from the given theme (missing fields fall back to default_config).
function M.apply_theme(colors)
  local d = core.ui.default_config.colors
  local c = colors or {}
  local function col(k) return c[k] or d[k] end
  M.define("mode_line", { fg = col("mode_line_fg"), bg = col("mode_line_bg") },
    "Mode line of the selected window.")
  M.define("mode_line_inactive", { fg = col("gutter_fg"), bg = col("current_line_bg") },
    "Mode line of the other windows.")
  if by_name["escape"] == nil then
    M.define("escape", { fg = 0x56b6c2 },
      "Control characters, shown as ^X.")
  end
  M.define("default", { fg = col("fg"), bg = col("bg") },
    "Plain text colors.")
  M.define("minibuffer_prompt", { fg = col("cursor") },
    "Prompt text in front of minibuffer input.")
  M.define("match", { bg = col("match_bg") },
    "Search matches other than the current one.")
  M.define("isearch", { fg = col("bg"), bg = col("cursor") },
    "Current incremental search match.")
  if by_name["link"] == nil then
    M.define("link", { fg = 0x78aae6, underline = true },
      "Followable references, e.g. in *Help*.")
  end
  M.define("heading", { fg = col("gutter_active_fg"), underline = true, bold = true },
    "Section headings, e.g. in *Help*.")
  M.define("error", { fg = col("echo_error_fg") },
    "Error messages.")
  if by_name["warning"] == nil then
    M.define("warning", { fg = 0xe6b450 },
      "Warnings.")
  end
  M.define("code", { bg = col("current_line_bg") },
    "Inline code and key names in documentation.")
  M.define("shadow", { fg = col("gutter_fg") },
    "Dimmed, less important text.")
  M.define("completions_highlight", { bg = col("match_bg") },
    "Highlighted candidate in *Completions*.")
  M.define("hi_lock_1", { bg = 0x3a4a1f }, "First rotating hi-lock highlight colour.")
  M.define("hi_lock_2", { bg = 0x1f3a4a }, "Second rotating hi-lock highlight colour.")
  M.define("hi_lock_3", { bg = 0x4a1f3a }, "Third rotating hi-lock highlight colour.")
  M.define("hi_lock_4", { bg = 0x4a3a1f }, "Fourth rotating hi-lock highlight colour.")
end

M.apply_theme(core.ui.default_config.colors)

return M
