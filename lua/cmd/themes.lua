-- cmd.themes: choosing a color theme.
--
-- Commands
--   load_theme   reads a theme name with completion and applies it at once
local commands = require "commands"
local echo = require "echo"
local prompt = require "prompt"
local sources = require "completion_sources"
local themes = require "themes"
local vars = require "vars"

commands.define("load_theme", function()
  local name = prompt.read("Load theme", { source = sources.names(themes.list) })
  if not name or name == "" then return end
  local ok, err = vars.set("theme", name)
  if ok then
    echo.show("Theme " .. name)
  else
    echo.error("Cannot load theme " .. name .. ": " .. err)
  end
end, "Load a color theme")
