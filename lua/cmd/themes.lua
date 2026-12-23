-- cmd.themes: choosing a color theme.
--
-- Commands
--   load_theme   reads a theme name with completion, previewing the name Enter would take
--                (Up / Down / typing / Tab move through them); C-g brings back the one
--                before. The user's theme files are reread first. The choice lasts for the
--                session; the theme setting in init.lua keeps it.
--   check_theme  lists the faces of the current theme that read below 3:1, dim ones marked,
--                in *Theme Check* (q closes it), or says that all read well
local buffer = require "buffer"
local commands = require "commands"
local echo = require "echo"
local edit = require "edit"
local keymap = require "keymap"
local modes = require "modes"
local prompt = require "prompt"
local sources = require "completion_sources"
local themes = require "themes"
local vars = require "vars"
local view = require "view"
local window = require "window"

local told = false -- the hint about init.lua was shown

commands.define("load_theme", function()
  themes.reread()
  local before = themes.current()
  local shown = before
  local names = themes.list()
  local known = {}
  for _, name in ipairs(names) do known[name] = true end

  local name = prompt.read("Load theme", {
    source = sources.names(function() return names end),
    on_select = function(text)
      if known[text] then
        if text ~= shown then
          shown = text
          vars.set("theme", text)
        end
      elseif shown ~= before then
        shown = before
        vars.set("theme", before)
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

local map = keymap.new()
keymap.bind(map, "q", "quit_list_window")
modes.define_major("theme-check-mode", { label = "Theme Check", keymap = map })

commands.define("check_theme", function()
  local low = themes.check()
  if not low[1] then
    echo.show("Theme " .. themes.current() .. ": every face reads at 3:1 or better")
    return
  end
  local lines = { "Theme " .. themes.current() .. ": faces below 3:1 (dim: meant to be faint)", "" }
  local dim = 0
  for _, entry in ipairs(low) do
    if entry.dim then dim = dim + 1 end
    lines[#lines + 1] = string.format("%-24s %.2f:1   0x%06x on 0x%06x%s",
      entry.face, entry.ratio, entry.fg, entry.bg, entry.dim and "   dim" or "")
  end
  local buf = buffer.get_or_create("*Theme Check*", { special = true, read_only = true })
  if buf.major_mode ~= "theme-check-mode" then modes.set_major(buf, "theme-check-mode") end
  edit.replace(buf, 0, buf:len(), table.concat(lines, "\n"), { undo = false, force = true })
  window.display_buffer(buf, { select = true })
  view.current():set_point(0)
  local what = #low == dim and "only dim faces read below 3:1"
    or string.format("%d faces below 3:1, %d of them dim", #low, dim)
  echo.show("Theme " .. themes.current() .. ": " .. what .. ", listed in *Theme Check* (q closes it)")
end, "List the faces of the current theme that are hard to read")
