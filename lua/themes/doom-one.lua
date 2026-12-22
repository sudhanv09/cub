-- doom-one: Doom One and Doom One Light themes.
-- Sources:
--   https://raw.githubusercontent.com/doomemacs/themes/master/themes/doom-one-theme.el
--   https://raw.githubusercontent.com/doomemacs/themes/master/themes/doom-one-light-theme.el
--   https://raw.githubusercontent.com/doomemacs/themes/master/doom-themes-base.el
-- Authors: Henrik Lissner (doom-one, maintainer), ztlevi (doom-one-light).
-- Licence: MIT.
--
-- Computed colors follow doom-themes:
--   doom-blend(a, b, alpha): each channel = alpha*a + (1-alpha)*b, truncated.
--   doom-darken(c, a) = doom-blend(c, #000000, 1 - a).
--   doom-lighten(c, a) = doom-blend(c, #ffffff, 1 - a).

local dark = {
  bg = 0x282c34,
  fg = 0xbbc2cf,
  bg_dim = 0x1d2026,       -- doom-darken(bg-alt #21242b, 0.1): modeline-bg
  bg_line = 0x21242b,      -- bg-alt: hl-line
  bg_selection = 0x42444a, -- doom-lighten(bg-alt #21242b, 0.15): region
  bg_match = 0x387aa7,     -- doom-darken(highlight #51afef, 0.3): lazy-highlight
  fg_dim = 0x3f444a,       -- base4: line-number
  fg_bar = 0xbbc2cf,       -- fg: modeline-fg
  border = 0x191b20,       -- doom-darken(base1 #1c1f24, 0.1): vertical-bar
  accent = 0x51afef,       -- highlight: cursor, minibuffer-prompt

  red = 0xff6c6b,
  orange = 0xda8548,
  yellow = 0xecbe7b,
  green = 0x98be65,
  cyan = 0x46d9ff,
  blue = 0x51afef,
  magenta = 0xc678dd,

  bg_alt = 0x21242b,
  fg_alt = 0x5b6268,
  base0 = 0x1b2229,
  base1 = 0x1c1f24,
  base2 = 0x202328,
  base3 = 0x23272e,
  base4 = 0x3f444a,
  base5 = 0x5b6268,
  base6 = 0x73797e,
  base7 = 0x9ca0a4,
  base8 = 0xdfdfdf,
  grey = 0x3f444a,
  teal = 0x4db5bd,
  dark_blue = 0x2257a0,
  violet = 0xa9a1e1,
  dark_cyan = 0x5699af,
  highlight = 0x51afef,
  vertical_bar = 0x191b20, -- doom-darken(base1 #1c1f24, 0.1)
  selection = 0x2257a0,
  builtin = 0xc678dd,
  comments = 0x5b6268,
  doc_comments = 0x83898d, -- doom-lighten(base5 #5b6268, 0.25)
  constants = 0xa9a1e1,
  functions = 0xc678dd,
  keywords = 0x51afef,
  methods = 0x46d9ff,
  operators = 0x51afef,
  type = 0xecbe7b,
  strings = 0x98be65,
  variables = 0xdcaeea, -- doom-lighten(magenta #c678dd, 0.4)
  numbers = 0xda8548,
  region = 0x42444a,      -- doom-lighten(bg-alt #21242b, 0.15)
  error = 0xff6c6b,
  warning = 0xecbe7b,
  success = 0x98be65,
  vc_modified = 0xda8548,
  vc_added = 0x98be65,
  vc_deleted = 0xff6c6b,
  modeline_fg = 0xbbc2cf,
  modeline_fg_alt = 0x5b6268,
  modeline_bg = 0x1d2026,            -- doom-darken(bg-alt #21242b, 0.1)
  modeline_bg_alt = 0x1c1e24,        -- doom-darken(bg-alt #21242b, 0.15)
  modeline_bg_inactive = 0x21242b,
  modeline_bg_inactive_alt = 0x1d2026,
  property = 0x7bb6e2,     -- doom-blend(keywords #51afef, fg #bbc2cf, 0.6)
  punctuation = 0xa0bdd7,  -- doom-blend(operators #51afef, fg #bbc2cf, 0.25)
}

local light = {
  bg = 0xfafafa,
  fg = 0x383a42,
  bg_dim = 0xe7e7e7,       -- base1: modeline-bg
  bg_line = 0xf0f0f0,      -- bg-alt: hl-line
  bg_selection = 0xd8d8d8, -- doom-darken(bg-alt #f0f0f0, 0.1): region
  bg_match = 0xc2d3f7,     -- doom-blend(bg #fafafa, highlight #4078f2, 0.7): lazy-highlight
  fg_dim = 0xaaaeb1,       -- doom-lighten(base4 #9ca0a4, 0.15): line-number
  fg_bar = 0x383a42,       -- fg: modeline-fg
  border = 0xc8c8c8,       -- doom-darken(base2 #dfdfdf, 0.1): vertical-bar
  accent = 0x4078f2,       -- highlight: cursor, minibuffer-prompt

  red = 0xe45649,
  orange = 0xda8548,
  yellow = 0x986801,
  green = 0x50a14f,
  cyan = 0x0184bc,
  blue = 0x4078f2,
  magenta = 0xa626a4,

  bg_alt = 0xf0f0f0,
  fg_alt = 0xc6c7c7,
  base0 = 0xf0f0f0,
  base1 = 0xe7e7e7,
  base2 = 0xdfdfdf,
  base3 = 0xc6c7c7,
  base4 = 0x9ca0a4,
  base5 = 0x383a42,
  base6 = 0x202328,
  base7 = 0x1c1f24,
  base8 = 0x1b2229,
  grey = 0x9ca0a4,
  teal = 0x4db5bd,
  dark_blue = 0xa0bcf8,
  violet = 0xb751b6,
  dark_cyan = 0x005478,
  highlight = 0x4078f2,
  vertical_bar = 0xc8c8c8, -- doom-darken(base2 #dfdfdf, 0.1)
  selection = 0xa0bcf8,
  builtin = 0xa626a4,
  comments = 0x9ca0a4,
  doc_comments = 0x84888b, -- doom-darken(base4 #9ca0a4, 0.15)
  constants = 0xb751b6,
  functions = 0xa626a4,
  keywords = 0xe45649,
  methods = 0x0184bc,
  operators = 0x4078f2,
  type = 0x986801,
  strings = 0x50a14f,
  variables = 0x6a1868, -- doom-darken(magenta #a626a4, 0.36)
  numbers = 0xda8548,
  region = 0xd8d8d8,      -- doom-darken(bg-alt #f0f0f0, 0.1)
  error = 0xe45649,
  warning = 0x986801,
  success = 0x50a14f,
  vc_modified = 0xda8548,
  vc_added = 0x50a14f,
  vc_deleted = 0xe45649,
  modeline_fg = 0x383a42,
  modeline_fg_alt = 0xa190a7,      -- doom-blend(violet #b751b6, base4 #9ca0a4, 0.2)
  modeline_bg = 0xe7e7e7,
  modeline_bg_alt = 0xdfdfdf,
  modeline_bg_inactive = 0xe1e1e1, -- doom-darken(bg #fafafa, 0.1)
  modeline_bg_inactive_alt = 0xe4e4e4, -- doom-darken(bg-alt #f0f0f0, 0.05)
  property = 0x9f4a46,    -- doom-blend(keywords #e45649, fg #383a42, 0.6)
  punctuation = 0x3a496e, -- doom-blend(operators #4078f2, fg #383a42, 0.25)
}

local function theme(kind, palette)
  local light_theme = kind == "light"
  local syntax = {
    comment = "comments",
    doc_comment = { fg = "doc_comments", italic = light_theme },
    keyword = "keywords",
    string = "strings",
    escape = { fg = "operators", bold = true },
    number = "numbers",
    constant = "constants",
    ["function"] = "functions",
    builtin = "builtin",
    type = "type",
    variable = "variables",
    operator = "operators",
    property = { fg = "property", bold = true },
    punctuation = "punctuation",
  }
  local faces = {
    -- Upstream's isearch is lazy-highlight in bold; the current match takes `highlight` here
    -- so that it stands out from the others.
    match = { fg = "base8", bg = "bg_match" }, -- lazy-highlight
    isearch = { fg = "base0", bg = "highlight", bold = true },
    show_paren_match = { fg = "red", bg = "base0", bold = true },
    show_paren_mismatch = { fg = "base0", bg = "red", bold = true },
    link = { fg = "highlight", underline = true, bold = true },
    dired_directory = { fg = "builtin" },
    dired_symlink = { fg = "cyan", bold = true },
    dired_marked = { fg = "bg", bg = "magenta", bold = true }, -- inverse-video
    dired_flagged = { fg = "red" },
    minibuffer_prompt = { fg = "highlight" },
    mode_line_inactive = {
      fg = light_theme and "modeline_fg_alt" or "base5",
      bg = light_theme and "modeline_bg_inactive" or "bg_alt",
    },
  }
  return { kind = kind, palette = palette, syntax = syntax, faces = faces }
end

return {
  ["doom-one"] = theme("dark", dark),
  ["doom-one-light"] = theme("light", light),
}
