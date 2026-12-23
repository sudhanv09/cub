-- Run by test/proc_test.c3: ends with a program and its child still running,
-- after writing their pids to cub_args[1]; fails when cub_args[2] is "fail".
local proc = require "proc"
local path = cub_args[1]
assert(proc.start { cmd = { "sh", "-c", 'sleep 30 & echo $$ $! > "$1"; wait', "sh", path } })
local pids
for _ = 1, 500 do
  local f = io.open(path, "r")
  pids = f and f:read("*l")
  if f then f:close() end
  if pids then break end
  proc.wait(nil, 5)
end
assert(pids, "the program did not start")
assert(cub_args[2] ~= "fail", "failing on purpose")
