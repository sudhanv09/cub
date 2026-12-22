-- gruber-darker: Gruber Darker theme.
-- Source: https://raw.githubusercontent.com/rexim/gruber-darker-theme/master/gruber-darker-theme.el
-- Author: Alexey Kutepov (rexim), based on Gruber Dark by Jason Blevins.
-- Licence: MIT.
--
-- Missing hues are taken from the nearest upstream role: brown is orange,
-- quartz is cyan, niagara is blue, wisteria is magenta. Extra palette entries
-- keep the upstream names.

local palette = {
  bg = 0x181818,
  fg = 0xe4e4ef,
  bg_dim = 0x282828,       -- bg+1: mode-line background
  bg_line = 0x282828,      -- bg+1: highlight-current-line-face
  bg_selection = 0x484848, -- bg+3: region
  bg_match = 0x565f73,     -- niagara-1: isearch-lazy-highlight
  fg_dim = 0x52494e,       -- bg+4: line-number and shadow
  fg_bar = 0xffffff,       -- white: mode-line foreground
  border = 0x453d41,       -- bg+2: vertical-border, fringe and border
  accent = 0xffdd33,       -- yellow: cursor and line-number-current-line

  red = 0xf43841,
  orange = 0xcc8c3c, -- brown
  yellow = 0xffdd33,
  green = 0x73c936,
  cyan = 0x95a99f,   -- quartz
  blue = 0x96a6c8,   -- niagara
  magenta = 0x9e95c7, -- wisteria

  fg_plus_1 = 0xf4f4ff,
  fg_plus_2 = 0xf5f5f5,
  white = 0xffffff,
  black = 0x000000,
  bg_1 = 0x101010,
  bg_plus_1 = 0x282828,
  bg_plus_2 = 0x453d41,
  bg_plus_3 = 0x484848,
  bg_plus_4 = 0x52494e,
  red_1 = 0xc73c3f,
  red_plus_1 = 0xff4f58,
  brown = 0xcc8c3c,
  quartz = 0x95a99f,
  niagara_2 = 0x303540,
  niagara_1 = 0x565f73,
  niagara = 0x96a6c8,
  wisteria = 0x9e95c7,
}

return {
  ["gruber-darker"] = {
    kind = "dark",
    palette = palette,
    syntax = {
      comment = "brown",
      doc_comment = "green",
      keyword = { fg = "yellow", bold = true },
      string = "green",
      number = "quartz",
      constant = "quartz",
      ["function"] = "niagara",
      builtin = "yellow",
      type = "quartz",
      variable = "fg_plus_1",
    },
    faces = {
      match = { fg = "fg_plus_1", bg = "niagara_1" }, -- isearch-lazy-highlight
      isearch = { fg = "black", bg = "fg_plus_2" },
      show_paren_match = { bg = "bg_plus_4" },
      show_paren_mismatch = { bg = "red_1" },
      link = { fg = "niagara", underline = true },
      dired_directory = { fg = "niagara", bold = true },
      dired_symlink = { fg = "yellow" },
      dired_marked = { fg = "yellow" },
      dired_flagged = { fg = "red" },
      minibuffer_prompt = { fg = "niagara" },
      mode_line_inactive = { fg = "quartz", bg = "bg_plus_1" },
    },
  },
}
