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
--     A call from cub's own modules sets the face's default, any other call (init.lua, a
--     hook, M-:) the user's spec, which wins over every theme.
--   faces.reset(name)                   drops the user's spec: the face is the theme's again
--   faces.resolve(name, theme_specs?) -> { fg, bg, bold, italic, underline } | nil
--                                       the face as drawn: through inherit, then the default
--                                       face, inverse applied. theme_specs stands in for the
--                                       current theme's specs
--   faces.id(name) -> id | nil
--   faces.get(name) -> { name, id, spec, doc, source_file, source_line, theme } | nil
--     spec is the one in effect: the user's, else the theme's, else the default. The source
--     is where it was set; theme names the theme when the theme's spec is in effect.
--   faces.list() -> array of faces.get records, sorted by name
--   faces.set_theme(theme, specs, file, line)
--                                       replaces the theme's specs ({ [face] = spec }, unknown
--                                       faces ignored) and re-pushes every face (lua/themes.lua)
--
-- Built-in faces are defined at load, in this order so mode_line = 1, mode_line_inactive = 2,
-- escape = 3, fold = 4 and whitespace = 5 match the ids C3 draws with: mode_line,
-- mode_line_inactive, escape, fold, whitespace, default, minibuffer_prompt, match, isearch,
-- link, heading, error, warning, code, shadow, completions_highlight, hi_lock_1..4, then
-- syntax_<name> for tree-sitter captures. Their looks come from the current theme (lua/themes.lua).
local core = require "core"
local fonts = require "fonts"
local vars = require "vars"

local FACE = core.ui.FACE
local MAX_ID = core.ui.MAX_FACES - 1

local M = {}

-- name -> record { name, id, doc, base, base_file, base_line, theme, user, user_doc,
-- user_file, user_line }: base, theme and user are specs
local by_name = {}
local by_id = {}   -- id -> record
local gen = 0      -- bumped on every define/reset/set_theme; decor's memo key
M.gen = function() return gen end
local theme_name, theme_file, theme_line
local face_out = { fg = 0, bg = 0, ul_color = 0, flags = 0, family_id = 0 }

local SPEC_KEYS = {
  fg = "color", bg = "color", ul_color = "color", underline = "underline",
  inverse = "boolean", extend = "boolean", bold = "boolean", italic = "boolean",
  pill = "boolean", family = "string", inherit = "string", scale = "number",
}

-- The spec in effect.
local function spec_of(rec)
  return rec.user or rec.theme or rec.base or {}
end

local MAX_DEPTH = 16 -- a theme's inherit may close a cycle with the user's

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
    elseif kind == "scale" then
      if type(v) ~= "number" or v <= 0 or v > 16 or v ~= v then
        bad = "must be a number in (0, 16]"
      end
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
    local p, depth = parent, 0
    while p ~= nil do
      if p == name or depth == MAX_DEPTH then
        error("faces.define " .. name .. ": inherit cycle through " .. parent, 3)
      end
      local rec = by_name[p]
      if rec == nil then error("faces.define " .. name .. ": unknown inherit face " .. p, 3) end
      p, depth = spec_of(rec).inherit, depth + 1
    end
  end
end

-- Attribute lookup through the inherit chain: the nearest spec setting it wins.
local function attr(spec, key)
  local depth = 0
  while spec ~= nil and depth <= MAX_DEPTH do
    local v = spec[key]
    if v ~= nil then return v end
    local parent = spec.inherit
    spec, depth = parent and spec_of(by_name[parent]), depth + 1
  end
  return nil
end

local function push(rec)
  local spec = spec_of(rec)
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
  if attr(spec, "pill") then flags = flags + FACE.PILL end
  local family = attr(spec, "family")
  face_out.fg, face_out.bg, face_out.ul_color, face_out.flags = fg or 0, bg or 0, ul or 0, flags
  if family == "prose" then fonts.prose() end -- loaded on first use
  face_out.family_id = family and fonts.id(family) or 0
  face_out.scale = attr(spec, "scale") or 0
  core.ui.set_face(rec.id, face_out)
end

-- Re-pushes every face whose inherit chain passes through `name`.
local function push_heirs(name)
  for id = 1, #by_id do
    local rec = by_id[id]
    local p, depth = spec_of(rec).inherit, 0
    while p ~= nil and depth <= MAX_DEPTH do
      if p == name then push(rec); break end
      p, depth = spec_of(by_name[p]).inherit, depth + 1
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
  local file = info.source:gsub("^@", "")
  if info.source:sub(1, 5) == "@lua/" then -- the chunk names of cub's modules
    rec.base, rec.doc, rec.base_file, rec.base_line = spec, doc, file, info.currentline
  else
    rec.user, rec.user_doc, rec.user_file, rec.user_line = spec, doc, file, info.currentline
  end
  push(rec)
  push_heirs(name)
  gen = gen + 1
  return rec.id
end

function M.resolve(name, theme_specs)
  if not by_name[name] then return nil end
  local function spec_in(rec)
    if not theme_specs then return spec_of(rec) end
    return rec.user or theme_specs[rec.name] or rec.base or {}
  end
  local function look(rec, key)
    local spec, depth = spec_in(rec), 0
    while spec and depth <= MAX_DEPTH do
      if spec[key] ~= nil then return spec[key] end
      local parent = spec.inherit and by_name[spec.inherit]
      spec, depth = parent and spec_in(parent), depth + 1
    end
  end
  local rec, default = by_name[name], by_name.default
  local function color(key)
    return look(rec, key) or look(default, key)
      or theme_specs and theme_specs.default[key] or vars.get("ui.colors." .. key)
  end
  local fg, bg = color("fg"), color("bg")
  if look(rec, "inverse") then fg, bg = bg, fg end
  return {
    fg = fg, bg = bg, bold = look(rec, "bold") == true, italic = look(rec, "italic") == true,
    underline = look(rec, "underline") or false,
  }
end

function M.reset(name)
  local rec = by_name[name]
  if not rec then error("faces.reset: unknown face " .. tostring(name), 2) end
  rec.user, rec.user_doc, rec.user_file, rec.user_line = nil, nil, nil, nil
  push(rec)
  push_heirs(name)
  gen = gen + 1
end

function M.set_theme(theme, specs, file, line)
  theme_name, theme_file, theme_line = theme, file, line
  for id = 1, #by_id do by_id[id].theme = specs[by_id[id].name] end
  for id = 1, #by_id do push(by_id[id]) end
  gen = gen + 1
end

function M.id(name)
  local rec = by_name[name]
  return rec and rec.id
end

local function copy(rec)
  local out = { name = rec.name, id = rec.id, spec = spec_of(rec), doc = rec.user_doc or rec.doc }
  if rec.user then
    out.source_file, out.source_line = rec.user_file, rec.user_line
  elseif rec.theme then
    out.source_file, out.source_line, out.theme = theme_file, theme_line, theme_name
  else
    out.source_file, out.source_line = rec.base_file, rec.base_line
  end
  return out
end

function M.get(name)
  local rec = by_name[name]
  return rec and copy(rec)
end

function M.get_by_id(id)
  local rec = by_id[id]
  return rec and copy(rec)
end

function M.list()
  local out = {}
  for i = 1, #by_id do out[i] = copy(by_id[i]) end
  table.sort(out, function(a, b) return a.name < b.name end)
  return out
end

-- The defaults under every theme.
local d = core.ui.default_config.colors
M.define("mode_line", { fg = d.mode_line_fg, bg = d.mode_line_bg },
  "Mode line of the selected window.")
M.define("mode_line_inactive", { fg = d.gutter_fg, bg = d.current_line_bg },
  "Mode line of the other windows.")
M.define("escape", { fg = 0x56b6c2 }, "Control characters, shown as ^X.")
M.define("fold", { fg = d.gutter_fg, bg = d.current_line_bg }, "Fold ellipsis indicators.")
M.define("whitespace", { fg = d.gutter_fg }, "Whitespace indicators and fill-column ruler.")
M.define("default", { fg = d.fg, bg = d.bg }, "Plain text colors.")
M.define("minibuffer_prompt", { fg = d.cursor }, "Prompt text in front of minibuffer input.")
M.define("match", { bg = d.match_bg }, "Search matches other than the current one.")
M.define("isearch", { fg = d.bg, bg = d.cursor }, "Current incremental search match.")
M.define("link", { fg = 0x78aae6, underline = true }, "Followable references, e.g. in *Help*.")
M.define("heading", { fg = d.gutter_active_fg, underline = true, bold = true, scale = 1.25 },
  "Section headings, e.g. in *Help*.")
M.define("error", { fg = d.echo_error_fg }, "Error messages.")
M.define("warning", { fg = 0xe6b450 }, "Warnings.")
M.define("code", { bg = d.current_line_bg, family = "mono" }, "Inline code and key names in documentation.")
M.define("emphasis", { italic = true }, "Emphasised text, e.g. a term in *Help*.")
M.define("shadow", { fg = d.gutter_fg }, "Dimmed, less important text.")
M.define("completion_popup", { bg = d.current_line_bg },
  "Background of the completion popup at the cursor.")
M.define("completions_highlight", { bg = d.match_bg }, "Selected candidate of a prompt.")
M.define("completion_match", { fg = d.cursor, bold = true }, "The part of a candidate that matches the input.")
M.define("completion_annotation", { fg = d.gutter_fg }, "Notes beside candidates.")
M.define("completion_key", { fg = d.cursor }, "Key bindings in the notes beside candidates.")
M.define("hi_lock_1", { bg = 0x3a4a1f }, "First rotating hi-lock highlight colour.")
M.define("hi_lock_2", { bg = 0x1f3a4a }, "Second rotating hi-lock highlight colour.")
M.define("hi_lock_3", { bg = 0x4a1f3a }, "Third rotating hi-lock highlight colour.")
M.define("hi_lock_4", { bg = 0x4a3a1f }, "Fourth rotating hi-lock highlight colour.")

-- One face per syntax name of the theme format (lua/themes/index.lua).
for _, face in ipairs {
  { "comment", "Comments." },
  { "doc_comment", "Documentation comments." },
  { "keyword", "Keywords." },
  { "string", "String literals." },
  { "escape", "Escape sequences in strings." },
  { "number", "Numbers." },
  { "constant", "Named constants and booleans." },
  { "function", "Function names." },
  { "builtin", "Built-in functions and values." },
  { "type", "Type names." },
  { "variable", "Variables." },
  { "parameter", "Function parameters." },
  { "property", "Fields and properties." },
  { "operator", "Operators." },
  { "punctuation", "Brackets and delimiters." },
  { "module", "Module and namespace names." },
  { "attribute", "Attributes and annotations." },
  { "tag", "Markup tags." },
  { "label", "Labels." },
} do
  M.define("syntax_" .. face[1], {}, face[2])
end

M.define("strong", { bold = true }, "Strongly emphasised text.")
M.define("diff_added", { fg = 0x98c379, inherit = "default" }, "Added lines of a diff.")
M.define("diff_removed", { fg = 0xe67878, inherit = "default" }, "Removed lines of a diff.")
M.define("diff_hunk", { fg = 0x56b6c2, inherit = "default" }, "Hunk headers of a diff.")
M.define("vcs_added", { fg = 0x98c379, inherit = "default" }, "Added line beside the text.")
M.define("vcs_changed", { fg = 0xe6b450, inherit = "default" }, "Changed line beside the text.")
M.define("vcs_removed", { fg = 0xe67878, inherit = "default" }, "Line whose old text was removed.")
M.define("vcs_id", { fg = 0xc678dd, bold = true }, "Commit or unique change-ID prefix in VCS views.")
M.define("vcs_id_rest", { inherit = "shadow" }, "Remainder of a jj change ID after its unique prefix.")
M.define("vcs_ref_head", { fg = 0x111111, bg = 0x98c379, bold = true, pill = true }, "Current branch / HEAD / @ pill in VCS views.")
M.define("vcs_ref_local", { fg = 0x111111, bg = 0xc678dd, bold = true, pill = true }, "Local branch or bookmark pill in VCS views.")
M.define("vcs_ref_remote", { fg = 0xffffff, bg = 0x3b5f7a, bold = true, pill = true }, "Remote branch or bookmark pill in VCS views.")
M.define("vcs_ref_tag", { fg = 0x111111, bg = 0xe6b450, bold = true, pill = true }, "Tag pill in VCS views.")
M.define("vcs_ref_workspace", { fg = 0x111111, bg = 0x56b6c2, bold = true, pill = true }, "Other jj workspace pill in VCS views.")
M.define("vcs_conflict", { fg = 0xffffff, bg = 0xe05252, bold = true, pill = true }, "Conflict badge pill in VCS views.")
M.define("vcs_author", { fg = 0x61afef }, "Commit author in VCS views.")
M.define("vcs_date", { inherit = "shadow" }, "Commit date in VCS views.")
M.define("vcs_graph", { inherit = "shadow" }, "Inactive commit graph rails and nodes.")
M.define("vcs_node_current", { fg = 0x98c379, bold = true }, "Current working copy / HEAD node in the commit graph.")
M.define("vcs_node_immutable", { fg = 0x56b6c2, bold = true }, "Immutable commit node in the commit graph.")
M.define("vcs_lineage_active", { fg = 0x98c379, bold = true }, "Selected commit node in the commit graph.")
M.define("vcs_lineage_desc", { fg = 0x56b6c2, bold = true }, "Descendant branch rails and nodes of the selected commit.")
M.define("vcs_lineage_anc", { fg = 0xe6b450, bold = true }, "Ancestor branch rails and nodes of the selected commit.")
M.define("vcs_blame_recent", { fg = 0x98c379, inherit = "default" }, "Blame: a line changed within the last month.")
M.define("vcs_blame_mid", { fg = 0xe6b450, inherit = "default" }, "Blame: a line changed within the last year.")
M.define("vcs_blame_old", { fg = 0x61afef, inherit = "default" }, "Blame: an older line.")
M.define("vcs_blame_uncommitted", { fg = 0xe67878, inherit = "default" }, "Blame: a line that is not committed.")

M.define("diagnostic_error", { underline = "wavy", ul_color = 0xf06c75 }, "Text a language server finds an error in.")
M.define("diagnostic_warning", { underline = "wavy", ul_color = 0xe6b450 }, "Text a language server warns about.")
M.define("diagnostic_info", { underline = "wavy", ul_color = 0x61afef }, "Text a language server has information about.")
M.define("diagnostic_hint", { underline = true, ul_color = 0x56b6c2 }, "Text a language server has a hint about.")
M.define("diagnostic_error_text", { fg = 0xb45a62 }, "An error's message at the end of its line.")
M.define("diagnostic_warning_text", { fg = 0xa8864a }, "A warning's message at the end of its line.")
M.define("diagnostic_info_text", { fg = 0x4f86b4 }, "An information's message at the end of its line.")
M.define("diagnostic_hint_text", { fg = 0x478a94 }, "A hint's message at the end of its line.")

-- Org-mode faces.  Headings differ by level; the rest name the construct so a theme can
-- style Org without touching syntax faces.
M.define("org_heading_1", { inherit = "syntax_keyword", bold = true }, "Org heading level 1.")
M.define("org_heading_2", { inherit = "syntax_function", bold = true }, "Org heading level 2.")
M.define("org_heading_3", { inherit = "syntax_type", bold = true }, "Org heading level 3.")
M.define("org_heading_4", { inherit = "syntax_string", bold = true }, "Org heading level 4.")
M.define("org_heading_5", { inherit = "syntax_constant", bold = true }, "Org heading level 5.")
M.define("org_heading_6", { inherit = "syntax_variable", bold = true }, "Org heading level 6.")
M.define("org_italic", { inherit = "emphasis", italic = true }, "Org italic (/text/).")
M.define("org_underline", { underline = true }, "Org underlined (_text_).")
-- The renderer has no strike-through attribute; a muted colour marks +strike+ instead.
M.define("org_strike", { inherit = "shadow" }, "Org struck-through (+text+), muted.")
M.define("org_strong", { inherit = "strong" }, "Org strongly emphasised text.")
M.define("org_code", { inherit = "code" }, "Org verbatim and code text.")
M.define("org_link", { inherit = "link" }, "Org links.")
M.define("org_keyword", { inherit = "syntax_keyword" }, "Org keywords.")
M.define("org_todo_keyword", { inherit = "syntax_keyword", bold = true }, "Org TODO/DONE heading keywords.")
M.define("org_tag", { inherit = "shadow" }, "Org heading tags, muted.")
M.define("org_cookie", { inherit = "syntax_constant", bold = true }, "Org statistics and counter cookies.")
M.define("org_block_marker", { inherit = "shadow" }, "Org #+begin_/#+end_ block lines, muted.")
M.define("org_block_body", { inherit = "code" }, "Org source/example block body: default text on the code background.")
M.define("org_drawer", { inherit = "syntax_label" }, "Org drawers.")
M.define("org_comment", { inherit = "syntax_comment" }, "Org comments.")
M.define("org_checkbox", { inherit = "syntax_constant" }, "Org checkboxes.")
M.define("org_bullet", { inherit = "syntax_constant" }, "Bullets shown for the signs of lists.")
M.define("org_scheduled", { inherit = "syntax_constant" }, "Org SCHEDULED and DEADLINE timestamps.")
M.define("org_done_heading", { inherit = "shadow", italic = true }, "Org heading marked DONE.")

return M
