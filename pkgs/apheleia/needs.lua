-- apheleia.needs: what this package expects from cub and `cub.*` does not have yet.
-- The only file here that requires cub's internal modules. Both exist, but are private.
--
--   start(opts) -> process | nil, message   a program in the background: lua/proc.lua
--   diff(old, new) -> hunks                 { old_line, old_count, new_line, new_count }, 1-based
return {
  start = require("proc").start,
  diff = require("diff").lines,
}
