-- The diff-hl package has to do what cub's own marks do, so it takes the same test:
-- test_vcs_marks.lua, with the package in place of cmd.vcs_marks.
local function file(path)
  local f = assert(io.open(path, "rb"))
  local text = f:read("*a")
  f:close()
  return text
end

package.preload["pkgs.diff-hl.needs"] = assert(loadfile("pkgs/diff-hl/needs.lua"))
local package_table = assert(loadfile("pkgs/diff-hl/init.lua"))()
package.preload["pkgs.diff-hl"] = function() return package_table end
assert(cub.use("diff-hl"), "diff-hl loads")
package_table.enable(false)

local KIND = { diff_hl_added = "added", diff_hl_changed = "changed", diff_hl_removed = "removed" }
diff_hl_marks = {
  busy = package_table.busy,
  marks = function(buf)
    local out = {}
    for line, face in pairs(package_table.marks(buf)) do out[line] = KIND[face] end
    return out
  end,
  ranges = function(buf)
    local out = {}
    for line in pairs(package_table.marks(buf)) do out[#out + 1] = line end
    return out
  end,
}
diff_hl_enable = package_table.enable

local source, n = file("test/lua/test_vcs_marks.lua"), 0
local function swap(from, to)
  local count
  source, count = source:gsub(from, to)
  assert(count > 0, "test_vcs_marks.lua no longer has " .. from)
  n = n + count
end
swap('require "cmd%.vcs_marks"', "diff_hl_marks")
swap('vars%.set%("vcs_marks", (%a+)%)', "diff_hl_enable(%1)")
swap('"vcs_(%a+_change)"', '"diff_hl_%1"')
assert(loadstring(source, "@test_vcs_marks.lua (diff-hl)"))()
