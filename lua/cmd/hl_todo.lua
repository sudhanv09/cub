-- cmd.hl_todo: TODO, FIXME and the like stand out, off until asked for.
--
-- Commands
--   hl_todo_mode        highlight the words of the hl_todo_words variable in every buffer
--                       (global minor mode)
--
-- Where a grammar tells what a comment is, only words in comments are highlighted; without
-- one (also Markdown and JSON), whole words anywhere. Words are made of letters, digits and
-- "_", and match in their own case.
-- Var: hl_todo_words (word -> face name). Faces: hl_todo, hl_fixme, hl_note.
local buffer = require "buffer"
local commands = require "commands"
local core = require "core"
local echo = require "echo"
local faces = require "faces"
local hooks = require "hooks"
local modes = require "modes"
local timer = require "timer"
local vars = require "vars"
local view_spans = require "view_spans"
local window = require "window"

faces.define("hl_todo", { fg = 0xe5c07b, bold = true }, "TODO and HACK in hl_todo_mode.")
faces.define("hl_fixme", { fg = 0xe06c75, bold = true }, "FIXME and XXX in hl_todo_mode.")
faces.define("hl_note", { fg = 0x61afef, bold = true }, "NOTE in hl_todo_mode.")

vars.define("hl_todo_words", {
  default = { TODO = "hl_todo", HACK = "hl_todo", FIXME = "hl_fixme", XXX = "hl_fixme",
    NOTE = "hl_note" },
  type = "table",
  doc = "The words hl_todo_mode highlights and the face of each.",
})

local NO_COMMENTS = { markdown = true, markdown_inline = true, json = true }

local RETRY_MS = 30
local waiting

-- Looks again shortly: the parse the screen runs in slices has no event of its own.
local function later()
  waiting = waiting or timer.after(RETRY_MS, function() waiting = nil end)
end

-- data = { words, lang, stale }: what was shown, to notice a change of either; stale when
-- the syntax tree was behind the text
local layer = view_spans.layer("hl_todo", function(buf, data, first, last, add)
  local words, lang = data.words, data.lang
  local grammar = lang and not NO_COMMENTS[lang] and not core.ts.needs_retry(buf.id)
  local behind = grammar and core.ts.has_pending()
  for line = first, last do
    local ls, le = buf:line_bounds(line)
    for at, word in buf:read(ls, le - ls):gmatch("()([%w_]+)") do
      local face = words[word]
      if face then
        local pos = ls + at - 1
        local comment = true
        if grammar then
          if behind then data.stale = true end
          -- No tree yet: nothing rather than every word; none to be had: every word.
          local info = core.ts.node_info(buf.id, pos)
          if info == "" then
            comment = not behind
          else
            comment = info:find("comment[%w_]* %[") ~= nil
          end
        end
        if comment and not add(pos, pos + #word, face) then return end
      end
    end
  end
end)

local MODE = "hl_todo_mode"

local function show()
  -- init.lua may turn the mode on before there is a window: the first event shows it then.
  if not window.current() or not modes.is_minor_enabled(buffer.current(), MODE) then return end
  for _, w in ipairs(window.list()) do
    local buf = w.view.buf
    local words, lang = vars.get("hl_todo_words", buf), buf.treesit_lang
    local data = layer:get(buf)
    if data and data.stale and core.ts.has_pending() then
      later()
    elseif not data or data.stale or data.words ~= words or data.lang ~= lang then
      layer:set(buf, { words = words, lang = lang })
      if layer:get(buf).stale then later() end
    end
  end
end

modes.define_minor(MODE, {
  global = true,
  doc = "Highlight TODO, FIXME, HACK, NOTE and XXX, in comments where a grammar knows them.",
  on_disable = function() layer:clear() end,
})

commands.define(MODE, function()
  local on = modes.toggle_minor(buffer.current(), MODE)
  show()
  echo.show(MODE .. (on and " enabled" or " disabled"))
end, "Toggle highlighting of TODO, FIXME, HACK, NOTE and XXX")

hooks.add("post_event", show)
