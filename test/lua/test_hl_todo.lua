-- hl_todo_mode: TODO and the like, in comments where a grammar knows them.
local H = dofile("test/lua/helpers.lua")
require("bindings").apply("emacs")
local commands = require "commands"
local decor = require "decor"
local modes = require "modes"
local vars = require "vars"
local core = require "core"
local edit = require "edit"

local buf = H.buf()
local function spans() return decor.spans(buf, "hl_todo") end
local function starts()
  local out = {}
  for _, s in ipairs(spans()) do out[#out + 1] = s.start end
  return table.concat(out, " ")
end

local text = "TODO todo TODOS xTODO FIXME\nNOTE: HACK XXX"
H.set_text(text, 0)
H.keys("f1")
H.eq(#spans(), 0, "off by default")
commands.run("hl_todo_mode")
H.eq(starts(), "0 22 28 34 39", "whole words, exact case")
H.type("x")
H.eq(starts(), "23 29 35 40", "follows the text")
H.keys("C-x u")

vars.set("hl_todo_words", { todo = "hl_note" })
H.keys("f1")
H.eq(starts(), "5", "the words are a setting")
vars.set("hl_todo_words", vars.info("hl_todo_words").default)

require("narrow").narrow(buf, 28, buf:len())
H.keys("f1")
H.eq(starts(), "28 34 39", "narrowed: the lines of the part")
require("narrow").widen(buf)
H.view():set_point(0)
H.view().scroll_line = 0
H.keys("f1")

buf.read_only = true
commands.run("hl_todo_mode")
H.eq(#spans(), 0, "off removes them")
commands.run("hl_todo_mode")
H.eq(#spans(), 5, "read-only")
buf.read_only = false
H.set_text("", 0)
H.keys("f1")
H.eq(#spans(), 0, "empty")

do
  modes.set_major(buf, "lua-mode")
  if buf.treesit_lang then
    -- What the screen does between events.
    local function parsed()
      while core.ts.has_pending() do core.ts.step(0) end
      H.keys("f1")
    end
    H.set_text('local TODO = "FIXME" -- NOTE\n--[[ HACK ]]\n', 0)
    parsed()
    H.eq(starts(), "24 34", "only in comments")
    edit.insert(buf, buf:len(), "XXX = 1")
    parsed()
    H.eq(#spans(), 2)
    H.view():set_point(buf:len())
    H.type(" -- XXX")
    parsed()
    H.eq(#spans(), 3, "a comment just typed counts")
  else
    io.stderr:write("no lua grammar: comment test skipped\n")
  end
end
