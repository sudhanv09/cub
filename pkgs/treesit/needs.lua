-- treesit.needs: what this package expects from cub and `cub.*` does not have yet.
-- The only file here that requires cub's internal modules. All exist, but are private.
--
--   start(opts)              a program in the background (lua/proc.lua)
--   stat(path)               nil when there is no such file
--   available(lang)          a grammar for lang is built in or installed
--   attach(buf)              looks for the grammar of the buffer's mode again
local core = require "core"

return {
  start = require("proc").start,
  stat = core.file.stat,
  available = function(lang) return core.ts.grammar_status(lang) == "ok" end,
  attach = function(buf) require("treesit").apply_mode(buf, buf.major_mode) end,
}
