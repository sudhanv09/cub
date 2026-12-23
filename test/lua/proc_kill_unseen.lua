-- Run by test/proc_test.c3 with the window's wakes on: a kill that drops output
-- nothing has looked at yet must leave the reader thread asleep.
local ffi = require "ffi"
local proc = require "proc"
ffi.cdef "int usleep(unsigned int usec);"
local p = assert(proc.start { cmd = { "sh", "-c", "trap '' TERM; echo hi; sleep 5" } })
ffi.C.usleep(200000) -- the output arrives; nobody asks for it
p:kill()
local before = os.clock() -- processor time of every thread
ffi.C.usleep(500000)
local used = os.clock() - before
assert(used < 0.2, "the reader thread spins: " .. used .. " s of processor time in 0.5 s")
