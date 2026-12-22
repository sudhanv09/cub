-- completion_sources: the built-in completion sources (contract: lua/completion.lua).
--
-- Frozen interface (0.4.2 contract)
--   sources.commands() / sources.variables() / sources.buffers() -> source
--   sources.names(fn) -> source           fn() -> array of strings (Dired "j")
--   sources.files(opts?) -> source        opts.dirs_only: directories only
--   sources.substitute(input) -> string   what a typed file name means: text before the last "//"
--                                         or "/~/" (also a final "/~") is dropped:
--                                         "/a//etc" -> "/etc", "/a/~/x" -> "~/x". "~" is kept.
--   sources.expand(input) -> string       substitute, then a leading "~" or "~/" -> $HOME.
--                                         Callers apply it to the accepted text of a file prompt.
local M = {}

return M
