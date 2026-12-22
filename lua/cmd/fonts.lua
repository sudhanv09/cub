-- cmd.fonts: choosing the font.
--
-- Commands: set_font (completes over the installed families).
local commands = require "commands"
local config = require "config"
local echo = require "echo"
local fonts = require "fonts"
local prompt = require "prompt"
local sources = require "completion_sources"
local vars = require "vars"

local SETTINGS = { "font_family", "font_path", "font_bold", "font_italic" }

commands.define("set_font", function()
  local families = fonts.installed()
  local family = prompt.read("Font family", { source = sources.names(function() return families end) })
  if not family or family == "" then return end
  local previous = {}
  for _, name in ipairs(SETTINGS) do previous[name] = vars.get(name) end
  -- Explicit files would override the chosen family.
  config.font_family = family
  config.font_path, config.font_bold, config.font_italic = nil, nil, nil
  if not config.apply() then
    for _, name in ipairs(SETTINGS) do config[name] = previous[name] end
    return
  end
  echo.show("Font family: " .. family)
end, "Set the font family, completing over the installed families")
