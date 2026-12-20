-- Run by lua_test.c3: installs a dispatch function that raises.
function cub_dispatch(ev)
  error("boom from dispatch")
end
