-- catppuccin: Catppuccin Latte, Frappe, Macchiato and Mocha themes.
-- Sources:
--   https://raw.githubusercontent.com/catppuccin/palette/main/palette.json
--   https://raw.githubusercontent.com/catppuccin/emacs/main/catppuccin-theme.el
--   https://raw.githubusercontent.com/catppuccin/emacs/main/catppuccin-definitions.el
-- Authors: Catppuccin (palette); nyxkrage, Jeremy Baxter and film42 (Emacs theme).
-- Licence: MIT.
--
-- Upstream has no orange, cyan or magenta: peach maps to orange, teal to cyan
-- and pink to magenta. current and selection are computed as in catppuccin/emacs:
--   latte: darken(base, 5) and darken(base, 12)
--   others: lighten(base, 5) and lighten(base, 17)

local function palette(c, current, selection)
  return {
    bg = c.base,
    fg = c.text,
    bg_dim = c.mantle,
    bg_line = current,
    bg_selection = selection,
    bg_match = c.surface2, -- lazy-highlight, a step up: surface1 is the region's color
    fg_dim = c.overlay0,
    fg_bar = c.text,
    border = c.surface1,
    accent = c.rosewater,

    red = c.red,
    orange = c.peach,
    yellow = c.yellow,
    green = c.green,
    cyan = c.teal,
    blue = c.blue,
    magenta = c.pink,

    rosewater = c.rosewater,
    flamingo = c.flamingo,
    pink = c.pink,
    mauve = c.mauve,
    maroon = c.maroon,
    peach = c.peach,
    teal = c.teal,
    sky = c.sky,
    sapphire = c.sapphire,
    lavender = c.lavender,
    text = c.text,
    subtext1 = c.subtext1,
    subtext0 = c.subtext0,
    overlay2 = c.overlay2,
    overlay1 = c.overlay1,
    overlay0 = c.overlay0,
    surface2 = c.surface2,
    surface1 = c.surface1,
    surface0 = c.surface0,
    base = c.base,
    mantle = c.mantle,
    crust = c.crust,
    current = current,
    selection = selection,
  }
end

local function theme(kind, pal)
  return {
    kind = kind,
    palette = pal,
    syntax = {
      comment = "overlay0",
      doc_comment = "overlay0",
      keyword = "mauve",
      string = "green",
      escape = "pink",
      number = "peach",
      constant = "peach",
      ["function"] = "blue",
      builtin = "red",
      type = "yellow",
      variable = "text",
      operator = "sky",
      punctuation = "overlay2",
      property = "blue",
    },
    faces = {
      match = { fg = "text", bg = "surface2" }, -- the other matches (lazy-highlight)
      isearch = { fg = "mantle", bg = "red", bold = true },
      show_paren_match = { fg = "pink", bold = true },
      show_paren_mismatch = { fg = "bg", bg = "red", bold = true },
      link = { fg = "lavender", underline = true },
      dired_directory = { fg = "blue" },
      dired_symlink = { fg = "pink" },
      dired_marked = { fg = "text", bold = true },
      dired_flagged = { fg = "maroon", bold = true },
      minibuffer_prompt = { fg = "subtext0" },
      mode_line_inactive = { fg = "overlay0", bg = "crust" },
    },
  }
end

local latte = palette({
  rosewater = 0xdc8a78,
  flamingo = 0xdd7878,
  pink = 0xea76cb,
  mauve = 0x8839ef,
  red = 0xd20f39,
  maroon = 0xe64553,
  peach = 0xfe640b,
  yellow = 0xdf8e1d,
  green = 0x40a02b,
  teal = 0x179299,
  sky = 0x04a5e5,
  sapphire = 0x209fb5,
  blue = 0x1e66f5,
  lavender = 0x7287fd,
  text = 0x4c4f69,
  subtext1 = 0x5c5f77,
  subtext0 = 0x6c6f85,
  overlay2 = 0x7c7f93,
  overlay1 = 0x8c8fa1,
  overlay0 = 0x9ca0b0,
  surface2 = 0xacb0be,
  surface1 = 0xbcc0cc,
  surface0 = 0xccd0da,
  base = 0xeff1f5,
  mantle = 0xe6e9ef,
  crust = 0xdce0e8,
}, 0xe3e4e8, 0xd2d4d7)

local frappe = palette({
  rosewater = 0xf2d5cf,
  flamingo = 0xeebebe,
  pink = 0xf4b8e4,
  mauve = 0xca9ee6,
  red = 0xe78284,
  maroon = 0xea999c,
  peach = 0xef9f76,
  yellow = 0xe5c890,
  green = 0xa6d189,
  teal = 0x81c8be,
  sky = 0x99d1db,
  sapphire = 0x85c1dc,
  blue = 0x8caaee,
  lavender = 0xbabbf1,
  text = 0xc6d0f5,
  subtext1 = 0xb5bfe2,
  subtext0 = 0xa5adce,
  overlay2 = 0x949cbb,
  overlay1 = 0x838ba7,
  overlay0 = 0x737994,
  surface2 = 0x626880,
  surface1 = 0x51576d,
  surface0 = 0x414559,
  base = 0x303446,
  mantle = 0x292c3c,
  crust = 0x232634,
}, 0x3b3f50, 0x545766)

local macchiato = palette({
  rosewater = 0xf4dbd6,
  flamingo = 0xf0c6c6,
  pink = 0xf5bde6,
  mauve = 0xc6a0f6,
  red = 0xed8796,
  maroon = 0xee99a0,
  peach = 0xf5a97f,
  yellow = 0xeed49f,
  green = 0xa6da95,
  teal = 0x8bd5ca,
  sky = 0x91d7e3,
  sapphire = 0x7dc4e4,
  blue = 0x8aadf4,
  lavender = 0xb7bdf8,
  text = 0xcad3f5,
  subtext1 = 0xb8c0e0,
  subtext0 = 0xa5adcb,
  overlay2 = 0x939ab7,
  overlay1 = 0x8087a2,
  overlay0 = 0x6e738d,
  surface2 = 0x5b6078,
  surface1 = 0x494d64,
  surface0 = 0x363a4f,
  base = 0x24273a,
  mantle = 0x1e2030,
  crust = 0x181926,
}, 0x2f3244, 0x4a4c5c)

local mocha = palette({
  rosewater = 0xf5e0dc,
  flamingo = 0xf2cdcd,
  pink = 0xf5c2e7,
  mauve = 0xcba6f7,
  red = 0xf38ba8,
  maroon = 0xeba0ac,
  peach = 0xfab387,
  yellow = 0xf9e2af,
  green = 0xa6e3a1,
  teal = 0x94e2d5,
  sky = 0x89dceb,
  sapphire = 0x74c7ec,
  blue = 0x89b4fa,
  lavender = 0xb4befe,
  text = 0xcdd6f4,
  subtext1 = 0xbac2de,
  subtext0 = 0xa6adc8,
  overlay2 = 0x9399b2,
  overlay1 = 0x7f849c,
  overlay0 = 0x6c7086,
  surface2 = 0x585b70,
  surface1 = 0x45475a,
  surface0 = 0x313244,
  base = 0x1e1e2e,
  mantle = 0x181825,
  crust = 0x11111b,
}, 0x2a2a39, 0x454552)

return {
  ["catppuccin-latte"] = theme("light", latte),
  ["catppuccin-frappe"] = theme("dark", frappe),
  ["catppuccin-macchiato"] = theme("dark", macchiato),
  ["catppuccin-mocha"] = theme("dark", mocha),
}
