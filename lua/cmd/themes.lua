-- cmd.themes: choosing a color theme.
--
-- Commands
--   load_theme   reads a theme name with completion, showing each theme as soon as the input
--                names one (M-down / M-up / TAB move through them); C-g brings back the one
--                before. The user's theme files are reread first. The choice lasts for the
--                session; the theme setting in init.lua keeps it.
local commands = require "commands"
local echo = require "echo"
local prompt = require "prompt"
local sources = require "completion_sources"
local themes = require "themes"
local vars = require "vars"

local told = false -- the hint about init.lua was shown

commands.define("load_theme", function()
  themes.reload()
  local before = themes.current()
  local shown = before
  local names = themes.list()
  local known = {}
  for _, name in ipairs(names) do known[name] = true end

  local name = prompt.read("Load theme", {
    source = sources.names(function() return names end),
    on_change = function(input)
      if input ~= shown and known[input] then
        shown = input
        vars.set("theme", input)
      end
    end,
  })
  local chosen = name and known[name]
  -- Applied again now that the prompt is gone, so that the theme's mistakes show.
  vars.set("theme", chosen and name or before)
  if not chosen then
    if name and name ~= "" then echo.error(themes.missing(name)) end
    return
  end
  if echo.last_error then return end -- what is wrong with the theme
  local hint = told and ""
    or (' for this session; to keep it, put cub.config.theme = "' .. name .. '" in init.lua')
  told = true
  echo.show("Theme " .. name .. hint)
end, "Load a color theme, previewing each one")
