-- Packages: finding, loading and failing, each in a fresh cub with its own HOME.
local H = dofile("test/lua/helpers.lua")

local home = "build/test_packages_tmp"
local pkgs = home .. "/.config/cub/pkgs"
os.execute("rm -rf " .. home .. " && mkdir -p " .. pkgs .. "/good " .. pkgs .. "/broken " .. pkgs
  .. "/syntax " .. pkgs .. "/empty " .. pkgs .. "/shipped " .. pkgs .. "/no_init")

local function write(path, text)
  local f = assert(io.open(path, "wb"))
  f:write(text)
  f:close()
end

local function run(script, name)
  write(home .. "/check.lua", [[
local H = dofile("test/lua/helpers.lua")
local packages = require "packages"
]] .. script)
  local status = os.execute("HOME=\"$PWD/" .. home .. "\" ./build/cub --batch " .. home .. "/check.lua")
  H.eq(status, 0, name)
end

write(pkgs .. "/good/init.lua", [[
local words = require "good.words"
return {
  setup = function(pkg, opts)
    setups = (setups or 0) + 1
    good_pkg, good_opts = pkg, opts
    cub.command("good_hello", function() said = words.hello .. (opts.who or "") end, "Say hello")
  end,
}
]])
write(pkgs .. "/good/words.lua", [[return { hello = "hello " }]])
write(pkgs .. "/broken/init.lua", [[return { setup = function() if not repaired then error("oops") end end }]])
write(pkgs .. "/syntax/init.lua", [[return {]])
write(pkgs .. "/empty/init.lua", "")
write(pkgs .. "/shipped/init.lua", [[return { setup = function() from = "user" .. require "shipped.part" end }]])
write(home .. "/.config/cub/my_keys.lua", [[return "mine"]])
write(home .. "/.config/cub/init.lua", [[
own = require "my_keys"
broken_result = cub.use("broken")
cub.use("good", { who = "you" })
after = true
]])

run([[
cub.load_init()
H.eq(own, "mine", "require finds a file next to init.lua")
H.eq(broken_result, nil, "a failing package returns nil")
H.ok(after, "and init.lua goes on after it")
H.eq(good_pkg.name, "good", "pkg.name")
H.ok(good_pkg.dir:find("/pkgs/good$"), "pkg.dir")
cub.commands.run("good_hello")
H.eq(said, "hello you", "options and the package's own file")

H.eq(cub.use("good"), good_pkg, "using it again returns the same package")
cub.commands.run("reload_init")
H.eq(setups, 1, "setup runs once")

H.eq(packages.loaded("broken"), nil, "a failed package is not loaded")
repaired = true
H.ok(cub.use("broken"), "and can be tried again")

H.eq(cub.use("syntax"), nil, "syntax error")
H.eq(cub.use("empty"), nil, "nothing returned")
H.eq(cub.use("missing"), nil, "not found")
H.eq(cub.use("../good"), nil, "a path is not a name")
H.eq(cub.use(nil), nil, "no name")

package.preload["pkgs.shipped"] = function() return { setup = function() from = "cub" end } end
package.preload["pkgs.shipped.part"] = function() return " with cub's part" end
package.preload["pkgs.other"] = function() return { setup = function(pkg) other = pkg end } end
H.eq(table.concat(packages.list(), " "), "ace-window apheleia avy broken diff-hl empty good indent-outline meow other projectile shipped syntax treesit", "list")
cub.use("shipped")
H.eq(from, "user with cub's part", "the user's copy wins; files it lacks come from cub")
cub.use("other")
H.eq(other.dir, nil, "a compiled package has no folder")
]], "user packages")

-- --batch takes no other option, so the script sets --clean itself and starts the module again.
run([[
cub_options.clean = true
package.path = "./?.lua"
package.loaded.packages = nil
packages = require "packages"
package.preload["pkgs.good"] = function() return { setup = function() from = "cub" end } end
H.eq(table.concat(packages.list(), " "), "ace-window apheleia avy diff-hl good indent-outline meow projectile treesit", "--clean lists only compiled packages")
packages.use("good")
H.eq(from, "cub", "--clean skips the user's copy")
H.ok(not pcall(require, "my_keys"), "and the user's modules")
]], "--clean")

os.execute("rm -rf " .. home)
