-- themes.index: the built-in theme families, so that listing themes loads none of them.
--
-- { [family] = { theme names } }; the family's file is lua/themes/<family>.lua.
--
-- Family file format (frozen, 0.4.5). User files in ~/.config/cub/themes/<family>.lua have the
-- same format. The file returns { [theme name] = theme }:
--   theme = {
--     kind = "dark" | "light",
--     palette = {            all 0xRRGGBB
--       bg, fg,              text area
--       bg_dim,              mode line, echo line and other bars
--       bg_line,             current line, code blocks
--       bg_selection,        region and rectangle
--       bg_match,            search matches, completion highlight
--       fg_dim,              line numbers, hidden files, inactive mode line
--       fg_bar,              mode line and echo text
--       border,              mode line border, dividers, scrollbar
--       accent,              cursor, prompt, active line number
--       red, orange, yellow, green, cyan, blue, magenta,
--       ...                  further colors of the original palette, under its own names
--     },
--     syntax = { comment = "fg_dim", keyword = { fg = "red", italic = true }, ... },   optional
--     faces = { <face name> = spec, ... },                                             optional
--     colors = { <ui.colors key> = color, ... },                                       optional
--   }
-- A color is a palette name or 0xRRGGBB. A syntax or face value is a color (the foreground) or
-- { fg, bg, bold, italic, underline }. What a theme leaves out is derived from its palette.
--
-- syntax names; each is the face "syntax_<name>", which 0.5 tree-sitter captures map to:
--   comment doc_comment keyword string escape number constant function builtin type variable
--   parameter property operator punctuation module attribute tag label
return {
  ["gruber-darker"] = { "gruber-darker" },
  ["doom-one"] = { "doom-one", "doom-one-light" },
  ["catppuccin"] = {
    "catppuccin-latte",
    "catppuccin-frappe",
    "catppuccin-macchiato",
    "catppuccin-mocha",
  },
  ["gruvbox"] = {
    "gruvbox-dark-hard",
    "gruvbox-dark",
    "gruvbox-dark-soft",
    "gruvbox-light-hard",
    "gruvbox-light",
    "gruvbox-light-soft",
  },
}
