module cub;
import std;

// Lua modules compiled into the executable. `name` is the require() name: the
// path under lua/ without ".lua", with '/' replaced by '.'. Adding a module is
// one line: its name and $embed of its file ($embed paths are relative to this file).
struct LuaModule
{
  String name;
  char[] source;
}

const LuaModule[*] LUA_MODULES = {
  { "main", $embed("../lua/main.lua") },
  { "core", $embed("../lua/core.lua") },
};
