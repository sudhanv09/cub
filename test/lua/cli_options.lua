-- Run by test/cli_test.c3 in an editor started with options.
local H = dofile("test/lua/helpers.lua")
local buffer = require "buffer"
local commands = require "commands"
local init = require "init"

if cub_options.clean then
  local path, why = init.user_file()
  H.eq(path, nil)
  H.ok(why:find("--clean", 1, true), why)
  commands.run("reload_init")
  H.ok(H.echo():find("--clean", 1, true), "reload_init says why: " .. tostring(H.echo()))
elseif cub_options.init then
  H.eq(cli_init_ran, 1, "ran at startup")
  H.eq(init.user_file(), buffer.normalize_path("test/lua/cli_init.lua"))
  commands.run("reload_init")
  H.eq(cli_init_ran, 2, "reload_init runs the same file")
elseif cub_options.piped == "" then
  H.eq(H.buf().name, "*stdin*")
  H.eq(H.text(), "")
else
  local buf = H.buf()
  H.eq(buf.name, "*stdin*", "the first of the files is shown")
  H.eq(H.text(), "one\ntwo\255\r\n\0three", "the bytes as they came")
  H.eq(H.point(), 6, "+2:3")
  H.ok(not buf:is_dirty(), "counts as unchanged")
  H.eq(buf.path, nil)
  for _, name in ipairs { "-", "--clean", "+5" } do H.ok(buffer.get(name), "a file called " .. name) end
  H.type("x")
  H.ok(buf:is_dirty(), "an edit is asked about on quitting")
  commands.run("undo")
  H.eq(H.text(), "one\ntwo\255\r\n\0three", "undo stops at the piped text")
end
