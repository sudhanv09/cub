-- packages: finds and loads packages, features written against the public API.
--
-- A package is a folder NAME with an init.lua that returns
--   { doc = string?, setup = function(pkg, opts) }
-- where pkg is { name, dir } (dir is nil when the package is compiled into cub) and opts is the
-- table given to use(), or an empty one. Its other files are required as "NAME.file".
--
-- Packages are looked up in ~/.config/cub/pkgs, then among those compiled into cub (pkgs/NAME/,
-- modules "pkgs.NAME" and "pkgs.NAME.file" in src/lua_embed.c3), so a user's copy wins.
-- --clean leaves the user's folder out.
--
-- API
--   packages.use(name, opts?) -> pkg   loads a package once; later calls return the same pkg.
--                                      Problems are echoed and return nil, so the rest of
--                                      init.lua still runs, and the next call tries again
--   packages.list() -> names           every package that can be loaded, sorted
--   packages.loaded(name) -> pkg | nil
-- Command: load_package
--
-- require also finds the user's own modules: "foo" is ~/.config/cub/foo.lua. cub's modules
-- come first, so a user file cannot replace one of them.
local commands = require "commands"
local core = require "core"
local echo = require "echo"

local M = {}
local loaded = {}

local home = os.getenv("HOME")
local user_dir = home and not cub_options.clean and home .. "/.config/cub/pkgs/" or nil

if user_dir then
  package.path = user_dir .. "?.lua;" .. home .. "/.config/cub/?.lua;" .. package.path
end
-- Last, so that a file in the user's copy of a package comes before the compiled one.
package.loaders[#package.loaders + 1] = function(name)
  return package.preload["pkgs." .. name] or "\n\tno compiled package file '" .. name .. "'"
end

-- The function that returns the package's table and its folder, or nil and what is wrong.
local function find(name)
  if user_dir then
    local dir = user_dir .. name
    if core.file.stat(dir .. "/init.lua") then
      local chunk, err = loadfile(dir .. "/init.lua")
      return chunk, chunk and dir or err
    end
  end
  local chunk = package.preload["pkgs." .. name]
  if chunk then return chunk end
  return nil, "not found" .. (user_dir and " in " .. user_dir or "")
end

function M.use(name, opts)
  if type(name) ~= "string" or not name:match("^[%w_-]+$") then
    echo.error("package: not a package name: " .. tostring(name))
    return
  end
  if loaded[name] then return loaded[name] end
  local pkg = { name = name }
  local ok, err = pcall(function()
    local chunk, where = find(name)
    if not chunk then error(where, 0) end
    pkg.dir = where
    local spec = chunk("pkgs." .. name)
    if type(spec) ~= "table" or type(spec.setup) ~= "function" then
      error("init.lua must return a table with a setup function", 0)
    end
    spec.setup(pkg, opts or {})
  end)
  if not ok then
    echo.error("package " .. name .. ": " .. tostring(err))
    return
  end
  loaded[name] = pkg
  return pkg
end

function M.loaded(name) return loaded[name] end

function M.list()
  local seen, names = {}, {}
  local function add(name)
    if not seen[name] then
      seen[name] = true
      names[#names + 1] = name
    end
  end
  for _, entry in ipairs(user_dir and core.file.list(user_dir) or {}) do
    local name = entry:gsub("/$", "")
    if name:match("^[%w_-]+$") and core.file.stat(user_dir .. name .. "/init.lua") then add(name) end
  end
  for module in pairs(package.preload) do
    local name = module:match("^pkgs%.([%w_-]+)$")
    if name then add(name) end
  end
  table.sort(names)
  return names
end

commands.define("load_package", function()
  local names = {}
  for _, name in ipairs(M.list()) do
    if not loaded[name] then names[#names + 1] = name end
  end
  if #names == 0 then
    echo.show("No packages left to load")
    return
  end
  local name = require("prompt").read("Load package", {
    source = require("completion_sources").names(function() return names end),
  })
  if name and name ~= "" and M.use(name) then echo.show("Loaded " .. name) end
end, "Load a package for this session; cub.use in init.lua loads it at every start")

return M
