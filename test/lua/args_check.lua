-- Run by lua_test.c3 with the arguments "alpha" and "beta" (not a test_*.lua file).
assert(#cub_args == 2, "expected 2 args, got " .. #cub_args)
assert(cub_args[1] == "alpha" and cub_args[2] == "beta")
