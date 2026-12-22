-- gruvbox: Gruvbox dark and light, hard/normal/soft themes.
-- Sources:
--   https://raw.githubusercontent.com/morhetz/gruvbox/master/colors/gruvbox.vim
--   https://raw.githubusercontent.com/greduan/emacs-theme-gruvbox/master/gruvbox.el
-- Authors: Pavel Pertsev (morhetz); Emacs port by Jason Milkins, Eduardo Lavaque,
-- Lee Machin and Martijn Terpstra.
-- Licence: MIT/X11.
--
-- Only bg0 changes between hard, normal and soft contrast (and the light
-- variants swap the bg/fg and bright/faded roles, as gruvbox.vim does).

local colors = {
  dark0_hard = 0x1d2021,
  dark0 = 0x282828,
  dark0_soft = 0x32302f,
  dark1 = 0x3c3836,
  dark2 = 0x504945,
  dark3 = 0x665c54,
  dark4 = 0x7c6f64,

  gray_245 = 0x928374,
  gray_244 = 0x928374,

  light0_hard = 0xf9f5d7,
  light0 = 0xfbf1c7,
  light0_soft = 0xf2e5bc,
  light1 = 0xebdbb2,
  light2 = 0xd5c4a1,
  light3 = 0xbdae93,
  light4 = 0xa89984,

  bright_red = 0xfb4934,
  bright_green = 0xb8bb26,
  bright_yellow = 0xfabd2f,
  bright_blue = 0x83a598,
  bright_purple = 0xd3869b,
  bright_aqua = 0x8ec07c,
  bright_orange = 0xfe8019,

  neutral_red = 0xcc241d,
  neutral_green = 0x98971a,
  neutral_yellow = 0xd79921,
  neutral_blue = 0x458588,
  neutral_purple = 0xb16286,
  neutral_aqua = 0x689d6a,
  neutral_orange = 0xd65d0e,

  faded_red = 0x9d0006,
  faded_green = 0x79740e,
  faded_yellow = 0xb57614,
  faded_blue = 0x076678,
  faded_purple = 0x8f3f71,
  faded_aqua = 0x427b58,
  faded_orange = 0xaf3a03,

  dark_red = 0x421e1e,
  dark_blue = 0x2b3c44,
  dark_aqua = 0x36473a,
  white = 0xffffff,
  black = 0x000000,
}

local function roles(dark, contrast)
  local p = {}
  if dark then
    if contrast == "hard" then
      p.bg0 = colors.dark0_hard
    elseif contrast == "soft" then
      p.bg0 = colors.dark0_soft
    else
      p.bg0 = colors.dark0
    end
    p.bg1, p.bg2, p.bg3, p.bg4 = colors.dark1, colors.dark2, colors.dark3, colors.dark4
    p.fg0, p.fg1, p.fg2, p.fg3, p.fg4 =
      colors.light0, colors.light1, colors.light2, colors.light3, colors.light4
    p.gray = colors.gray_245
    p.red, p.green, p.yellow = colors.bright_red, colors.bright_green, colors.bright_yellow
    p.blue, p.purple, p.aqua, p.orange =
      colors.bright_blue, colors.bright_purple, colors.bright_aqua, colors.bright_orange
  else
    if contrast == "hard" then
      p.bg0 = colors.light0_hard
    elseif contrast == "soft" then
      p.bg0 = colors.light0_soft
    else
      p.bg0 = colors.light0
    end
    p.bg1, p.bg2, p.bg3, p.bg4 = colors.light1, colors.light2, colors.light3, colors.light4
    p.fg0, p.fg1, p.fg2, p.fg3, p.fg4 =
      colors.dark0, colors.dark1, colors.dark2, colors.dark3, colors.dark4
    p.gray = colors.gray_244
    p.red, p.green, p.yellow = colors.faded_red, colors.faded_green, colors.faded_yellow
    p.blue, p.purple, p.aqua, p.orange =
      colors.faded_blue, colors.faded_purple, colors.faded_aqua, colors.faded_orange
  end
  return p
end

local function theme(kind, p)
  local palette = {
    bg = p.bg0,
    fg = p.fg1,
    bg_dim = p.bg3,       -- mode-line background (Emacs gruvbox dark3)
    bg_line = p.bg1,      -- CursorLine and hl-line
    bg_selection = p.bg2, -- region (Emacs gruvbox dark2)
    bg_match = p.yellow,  -- Search (gruvbox.vim): the other matches
    fg_dim = p.bg4,       -- line-number and shadow (Emacs dark4)
    fg_bar = p.fg2,       -- mode-line foreground (Emacs light2)
    border = p.bg2,       -- vertical-border and window-divider (dark2)
    accent = p.orange,    -- active line number and IncSearch

    red = p.red,
    orange = p.orange,
    yellow = p.yellow,
    green = p.green,
    cyan = p.aqua,
    blue = p.blue,
    magenta = p.purple,

    -- The original palette names.
    dark0_hard = colors.dark0_hard,
    dark0 = colors.dark0,
    dark0_soft = colors.dark0_soft,
    dark1 = colors.dark1,
    dark2 = colors.dark2,
    dark3 = colors.dark3,
    dark4 = colors.dark4,
    gray_245 = colors.gray_245,
    gray_244 = colors.gray_244,
    light0_hard = colors.light0_hard,
    light0 = colors.light0,
    light0_soft = colors.light0_soft,
    light1 = colors.light1,
    light2 = colors.light2,
    light3 = colors.light3,
    light4 = colors.light4,
    bright_red = colors.bright_red,
    bright_green = colors.bright_green,
    bright_yellow = colors.bright_yellow,
    bright_blue = colors.bright_blue,
    bright_purple = colors.bright_purple,
    bright_aqua = colors.bright_aqua,
    bright_orange = colors.bright_orange,
    neutral_red = colors.neutral_red,
    neutral_green = colors.neutral_green,
    neutral_yellow = colors.neutral_yellow,
    neutral_blue = colors.neutral_blue,
    neutral_purple = colors.neutral_purple,
    neutral_aqua = colors.neutral_aqua,
    neutral_orange = colors.neutral_orange,
    faded_red = colors.faded_red,
    faded_green = colors.faded_green,
    faded_yellow = colors.faded_yellow,
    faded_blue = colors.faded_blue,
    faded_purple = colors.faded_purple,
    faded_aqua = colors.faded_aqua,
    faded_orange = colors.faded_orange,
    dark_red = colors.dark_red,
    dark_blue = colors.dark_blue,
    dark_aqua = colors.dark_aqua,
    white = colors.white,
    black = colors.black,

    -- Resolved roles of the current variant.
    bg1 = p.bg1,
    bg2 = p.bg2,
    bg3 = p.bg3,
    bg4 = p.bg4,
    fg0 = p.fg0,
    fg1 = p.fg1,
    fg2 = p.fg2,
    fg3 = p.fg3,
    fg4 = p.fg4,
    gray = p.gray,
    purple = p.purple,
    aqua = p.aqua,
  }

  return {
    kind = kind,
    palette = palette,
    syntax = {
      comment = "gray_245", -- as in gruvbox.vim; the Emacs port's bg4 is hard to read
      doc_comment = "gray_245",
      keyword = "red",
      string = "green",
      escape = "aqua",
      number = "purple",
      constant = "purple",
      ["function"] = "yellow",
      builtin = "orange",
      type = "purple",
      variable = "blue",
      property = "blue",
    },
    faces = {
      match = { fg = "bg", bg = "yellow" }, -- Search; isearch is IncSearch
      isearch = { fg = "bg", bg = "orange" },
      show_paren_match = { fg = "blue", bg = "bg3", bold = true },
      show_paren_mismatch = { fg = "bg3", bg = "red", bold = true },
      link = { fg = "neutral_blue", underline = true },
      dired_directory = { fg = "blue" },
      dired_symlink = { fg = "orange" },
      dired_marked = { fg = "yellow", bg = "bg3" },
      dired_flagged = { fg = "red", bold = true },
      minibuffer_prompt = { fg = "green", bold = true },
      mode_line_inactive = { fg = "fg4", bg = "bg1" },
    },
  }
end

return {
  ["gruvbox-dark-hard"] = theme("dark", roles(true, "hard")),
  ["gruvbox-dark"] = theme("dark", roles(true, "normal")),
  ["gruvbox-dark-soft"] = theme("dark", roles(true, "soft")),
  ["gruvbox-light-hard"] = theme("light", roles(false, "hard")),
  ["gruvbox-light"] = theme("light", roles(false, "normal")),
  ["gruvbox-light-soft"] = theme("light", roles(false, "soft")),
}
