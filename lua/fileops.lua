-- fileops: higher-level file operations on top of core.file, shared by Dired commands and
-- wdired. Synchronous. Every function returns true or nil, err (a message naming the path).
--
-- Frozen interface (0.4 contract):
--   fileops.move(from, to)          rename; on "xdev" falls back to copy + delete; never
--                                   overwrites ("exists"). Open buffers visiting `from` (or files
--                                   under it when it is a directory) get their path updated.
--   fileops.copy(from, to)          files: core.file.copy; directories: recursive (symlinks copied
--                                   as links, never followed); never overwrites
--   fileops.delete(path, opts?)     files and symlinks: remove; directories: rmdir, or recursive
--                                   when opts.recursive (never follows symlinks); open buffers
--                                   visiting deleted files are left alone but marked modified
--   fileops.mkdir_p(path)           creates missing parents
--   fileops.symlink(target, link)
--   fileops.chmod(path, spec)       spec: number (mode) or string "644" / "u+x,go-w"
--   fileops.touch(path)
--   fileops.exists(path) -> bool    lstat-based (dangling symlinks exist)
local M = {}

return M
