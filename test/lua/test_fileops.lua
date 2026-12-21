-- fileops module: move/copy/delete/mkdir_p/symlink/chmod/touch/exists.
local H = dofile("test/lua/helpers.lua")
jit.off()
local core = require "core"
local fileops = require "fileops"
local buffer = require "buffer"

local DIR = "build/test_fileops_tmp"
local PWD = assert(os.getenv("PWD"))
os.execute("rm -rf " .. DIR)
assert(os.execute("mkdir -p " .. DIR) == 0 or true)

local function write_file(path, content)
  local f = assert(io.open(path, "wb"))
  f:write(content)
  f:close()
end

local function read_file(path)
  local f = assert(io.open(path, "rb"))
  local s = f:read("*a")
  f:close()
  return s
end

local function lstat(path)
  local st = core.file.lstat(path)
  assert(st, "lstat failed for " .. path)
  return st
end

local function mode(path) return lstat(path).mode end

local ok, err = pcall(function()
  -- exists: lstat-based, dangling symlinks exist.
  H.eq(fileops.exists(DIR .. "/nope"), false, "missing does not exist")
  write_file(DIR .. "/plain.txt", "plain")
  H.eq(fileops.exists(DIR .. "/plain.txt"), true, "file exists")
  H.eq(fileops.exists(DIR), true, "dir exists")
  os.execute("ln -s missing_target " .. DIR .. "/dangle")
  H.eq(fileops.exists(DIR .. "/dangle"), true, "dangling symlink exists")
  H.eq(fileops.exists(DIR .. "/dangle/"), true, "dangling symlink with trailing slash exists")

  -- symlink.
  local r1, e1 = fileops.symlink("plain.txt", DIR .. "/slink")
  H.eq(r1, true, "symlink created")
  H.eq(core.file.readlink(DIR .. "/slink"), "plain.txt", "symlink target")
  local r2, e2 = fileops.symlink("plain.txt", DIR .. "/slink")
  H.eq(r2, nil, "symlink refuses existing")
  H.ok(type(e2) == "string" and e2:find(DIR .. "/slink", 1, true), "error names link path")

  -- mkdir_p.
  local deep = DIR .. "/a/b/c"
  H.eq(fileops.mkdir_p(deep), true, "mkdir_p creates parents")
  H.eq(lstat(deep).type, "dir", "deep dir created")
  H.eq(fileops.mkdir_p(deep), true, "mkdir_p on existing dir")
  local rf, ef = fileops.mkdir_p(DIR .. "/plain.txt")
  H.eq(rf, nil, "mkdir_p on file fails")
  H.ok(type(ef) == "string" and ef:find(DIR .. "/plain.txt", 1, true), "error names path")

  -- copy file: content, mode, no overwrite, missing source.
  write_file(DIR .. "/csrc", "payload")
  H.eq(core.file.chmod(DIR .. "/csrc", tonumber("640", 8)), true, "chmod src")
  H.eq(fileops.copy(DIR .. "/csrc", DIR .. "/cdst"), true, "copy file")
  H.eq(read_file(DIR .. "/cdst"), "payload", "copied content")
  H.eq(mode(DIR .. "/cdst"), tonumber("640", 8), "copied mode")
  local rc, ec = fileops.copy(DIR .. "/csrc", DIR .. "/cdst")
  H.eq(rc, nil, "copy refuses existing")
  H.ok(type(ec) == "string" and ec:find(DIR .. "/cdst", 1, true), "copy error names path")
  local rm, em = fileops.copy(DIR .. "/missing_src", DIR .. "/cdst2")
  H.eq(rm, nil, "copy missing source fails")
  H.ok(type(em) == "string" and em:find(DIR .. "/missing_src", 1, true), "error names source")

  -- copy directory recursively; symlinks copied as links, never followed.
  os.execute("mkdir -p " .. DIR .. "/tree/sub")
  write_file(DIR .. "/tree/file.txt", "one")
  write_file(DIR .. "/tree/sub/file2.txt", "two")
  write_file(DIR .. "/outside.txt", "keep")
  os.execute("ln -s file.txt " .. DIR .. "/tree/link_file")
  os.execute("ln -s sub " .. DIR .. "/tree/link_dir")
  os.execute("ln -s ../outside.txt " .. DIR .. "/tree/link_out")
  H.eq(fileops.copy(DIR .. "/tree", DIR .. "/tree_copy"), true, "copy dir")
  H.eq(read_file(DIR .. "/tree_copy/file.txt"), "one", "file copied")
  H.eq(read_file(DIR .. "/tree_copy/sub/file2.txt"), "two", "nested file copied")
  local lf = lstat(DIR .. "/tree_copy/link_file")
  H.eq(lf.type, "symlink", "file link stays a symlink")
  H.eq(core.file.readlink(DIR .. "/tree_copy/link_file"), "file.txt", "file link target kept")
  local ld = lstat(DIR .. "/tree_copy/link_dir")
  H.eq(ld.type, "symlink", "dir link stays a symlink")
  H.eq(core.file.readlink(DIR .. "/tree_copy/link_dir"), "sub", "dir link target kept")
  H.eq(ld.target_is_dir, true, "dir link target_is_dir")
  H.eq(lstat(DIR .. "/tree_copy/link_out").type, "symlink", "external link stays a symlink")
  local rcd, ecd = fileops.copy(DIR .. "/tree", DIR .. "/tree_copy")
  H.eq(rcd, nil, "copy dir refuses existing target")
  H.ok(type(ecd) == "string" and ecd:find(DIR .. "/tree_copy", 1, true), "dir copy error names path")

  -- copy of a read-only directory succeeds and keeps its mode.
  os.execute("mkdir -p " .. DIR .. "/ro_dir")
  write_file(DIR .. "/ro_dir/file.txt", "ro")
  H.eq(core.file.chmod(DIR .. "/ro_dir", tonumber("555", 8)), true, "chmod ro dir 555")
  H.eq(fileops.copy(DIR .. "/ro_dir", DIR .. "/ro_copy"), true, "copy read-only dir")
  H.eq(read_file(DIR .. "/ro_copy/file.txt"), "ro", "read-only dir child copied")
  H.eq(mode(DIR .. "/ro_copy"), tonumber("555", 8), "read-only dir mode kept")
  H.eq(core.file.chmod(DIR .. "/ro_dir", tonumber("755", 8)), true, "restore ro dir")
  H.eq(core.file.chmod(DIR .. "/ro_copy", tonumber("755", 8)), true, "restore ro copy")
  H.eq(fileops.delete(DIR .. "/ro_copy", { recursive = true }), true, "delete ro copy")
  H.eq(fileops.delete(DIR .. "/ro_dir", { recursive = true }), true, "delete ro dir")

  -- copying a directory into itself or its subtree is rejected.
  local rself, eself = fileops.copy(DIR .. "/tree", DIR .. "/tree/self")
  H.eq(rself, nil, "copy dir into itself fails")
  H.eq(eself, DIR .. "/tree/self: cannot copy a directory into itself", "self copy message")
  local rsub, esub = fileops.copy(DIR .. "/tree", DIR .. "/tree/sub/inner")
  H.eq(rsub, nil, "copy dir into subtree fails")
  H.eq(esub, DIR .. "/tree/sub/inner: cannot copy a directory into itself", "subtree copy message")

  -- Failed recursive copy removes the partially created target (skip as root).
  if os.execute("test \"$(id -u)\" -eq 0") ~= 0 then
    os.execute("mkdir -p " .. DIR .. "/bad_tree/sub")
    write_file(DIR .. "/bad_tree/good.txt", "good")
    write_file(DIR .. "/bad_tree/sub/secret.txt", "secret")
    H.eq(core.file.chmod(DIR .. "/bad_tree/sub/secret.txt", 0), true, "chmod unreadable file")
    local rfail, efail = fileops.copy(DIR .. "/bad_tree", DIR .. "/bad_copy")
    H.eq(rfail, nil, "copy with unreadable file fails")
    H.ok(type(efail) == "string" and efail:find(DIR .. "/bad_tree/sub/secret.txt", 1, true), "failure names unreadable file")
    H.eq(fileops.exists(DIR .. "/bad_copy"), false, "partial copy target cleaned up")
    H.eq(core.file.chmod(DIR .. "/bad_tree/sub/secret.txt", tonumber("644", 8)), true, "restore secret mode")
    H.eq(fileops.delete(DIR .. "/bad_tree", { recursive = true }), true, "delete bad tree")
  end

  -- delete: files, symlinks (target untouched), directories.
  H.eq(fileops.delete(DIR .. "/cdst"), true, "delete file")
  H.eq(fileops.exists(DIR .. "/cdst"), false, "file gone")
  local rd, ed = fileops.delete(DIR .. "/cdst")
  H.eq(rd, nil, "delete missing fails")
  H.ok(type(ed) == "string" and ed:find(DIR .. "/cdst", 1, true), "delete error names path")

  write_file(DIR .. "/victim.txt", "still here")
  os.execute("ln -s victim.txt " .. DIR .. "/vlink")
  H.eq(fileops.delete(DIR .. "/vlink"), true, "delete symlink")
  H.eq(fileops.exists(DIR .. "/vlink"), false, "symlink gone")
  H.eq(fileops.exists(DIR .. "/victim.txt"), true, "symlink target survives")

  -- Trailing slashes are stripped: deleting "link/" removes the link, not its target.
  os.execute("mkdir -p " .. DIR .. "/target_dir")
  write_file(DIR .. "/target_dir/keep.txt", "keep")
  os.execute("ln -s target_dir " .. DIR .. "/link_to_dir")
  H.eq(fileops.delete(DIR .. "/link_to_dir/", { recursive = true }), true, "delete link with trailing slash")
  H.eq(fileops.exists(DIR .. "/link_to_dir"), false, "symlink removed")
  H.eq(read_file(DIR .. "/target_dir/keep.txt"), "keep", "symlink target contents intact")
  H.eq(fileops.exists(DIR .. "/target_dir/"), true, "target dir still exists")

  local rnm, enm = fileops.delete(DIR .. "/tree_copy")
  H.eq(rnm, nil, "non-recursive delete of non-empty dir fails")
  H.ok(type(enm) == "string" and enm:find(DIR .. "/tree_copy", 1, true), "error names dir")

  -- Deleting the copy recursively must remove the links without touching their targets.
  H.eq(fileops.delete(DIR .. "/tree_copy", { recursive = true }), true, "recursive delete")
  H.eq(fileops.exists(DIR .. "/tree_copy"), false, "dir tree gone")
  H.eq(read_file(DIR .. "/outside.txt"), "keep", "external link target untouched")
  H.eq(read_file(DIR .. "/tree/file.txt"), "one", "internal link target untouched")

  os.execute("mkdir -p " .. DIR .. "/empty_dir")
  H.eq(fileops.delete(DIR .. "/empty_dir"), true, "delete empty dir")
  H.eq(fileops.exists(DIR .. "/empty_dir"), false, "empty dir gone")

  -- delete leaves visiting buffers untouched; visiting() finds them.
  write_file(DIR .. "/open.txt", "abc")
  local ob = buffer.new("open.txt", { path = DIR .. "/open.txt" })
  local other = buffer.new("other", { path = DIR .. "/untouched.txt" })
  H.ok(not ob:is_dirty(), "buffer starts clean")
  local vis = fileops.visiting(DIR .. "/open.txt")
  H.eq(#vis, 1, "visiting finds the buffer")
  H.ok(vis[1] == ob, "visiting returns the buffer")
  H.eq(fileops.delete(DIR .. "/open.txt"), true, "delete open file")
  H.ok(not ob:is_dirty(), "deleted buffer left clean")
  H.eq(ob.path, DIR .. "/open.txt", "deleted buffer path unchanged")
  H.eq(ob:text(), "", "text left alone")
  H.eq(#fileops.visiting(DIR .. "/open.txt"), 1, "buffer still visits deleted path")
  local vo = fileops.visiting(DIR .. "/untouched.txt")
  H.eq(#vo, 1, "visiting finds the untouched buffer")
  H.ok(vo[1] == other, "visiting returns unrelated buffer")

  -- visiting(dir) returns buffers whose path is the dir or under it.
  os.execute("mkdir -p " .. DIR .. "/vis/sub")
  local vf = buffer.new("vis_file", { path = DIR .. "/vis/file" })
  local vn = buffer.new("vis_nested", { path = DIR .. "/vis/./sub/../sub/nested" })
  local vd = buffer.new("vis_dir", { path = DIR .. "/vis" })
  local vx = buffer.new("vis_other", { path = DIR .. "/vis_other/file" })
  local list = fileops.visiting(DIR .. "/vis")
  local seen = {}
  for _, b in ipairs(list) do seen[b] = true end
  H.eq(#list, 3, "visiting dir returns buffers under it")
  H.ok(seen[vf] and seen[vn] and seen[vd], "visiting dir includes path and descendants")
  H.ok(not seen[vx], "visiting dir excludes sibling prefix")
  H.eq(#fileops.visiting(DIR .. "/vis/"), 3, "visiting ignores trailing slash")

  os.execute("mkdir -p " .. DIR .. "/del_dir/sub")
  write_file(DIR .. "/del_dir/sub/inner.txt", "x")
  local dbuf = buffer.new("inner.txt", { path = DIR .. "/del_dir/sub/inner.txt" })
  H.ok(not dbuf:is_dirty(), "nested buffer starts clean")
  H.eq(fileops.delete(DIR .. "/del_dir", { recursive = true }), true, "recursive delete open dir")
  H.ok(not dbuf:is_dirty(), "buffer under deleted dir left clean")

  -- move: rename updates open buffer paths, never overwrites.
  write_file(DIR .. "/move_src.txt", "move me")
  local mb = buffer.new("move_src.txt", { path = DIR .. "/move_src.txt" })
  H.eq(fileops.move(DIR .. "/move_src.txt", DIR .. "/move_dst.txt"), true, "move file")
  H.eq(fileops.exists(DIR .. "/move_src.txt"), false, "move source gone")
  H.eq(read_file(DIR .. "/move_dst.txt"), "move me", "move keeps content")
  H.eq(mb.path, PWD .. "/" .. DIR .. "/move_dst.txt", "relative buffer path becomes absolute")

  write_file(DIR .. "/exists.txt", "other")
  local rx, ex = fileops.move(DIR .. "/exists.txt", DIR .. "/move_dst.txt")
  H.eq(rx, nil, "move refuses existing target")
  H.ok(type(ex) == "string" and ex:find(DIR .. "/move_dst.txt", 1, true), "move error names path")
  H.eq(mb.path, PWD .. "/" .. DIR .. "/move_dst.txt", "failed move leaves buffer path")

  os.execute("mkdir -p " .. DIR .. "/mvdir/sub")
  write_file(DIR .. "/mvdir/sub/deep.txt", "deep")
  local db = buffer.new("deep.txt", { path = DIR .. "/mvdir/sub/deep.txt" })
  H.eq(fileops.move(DIR .. "/mvdir", DIR .. "/mvdir2"), true, "move directory")
  H.eq(fileops.exists(DIR .. "/mvdir"), false, "old dir gone")
  H.eq(read_file(DIR .. "/mvdir2/sub/deep.txt"), "deep", "moved dir content")
  H.eq(db.path, PWD .. "/" .. DIR .. "/mvdir2/sub/deep.txt", "buffer under moved dir updated")

  -- chmod: numeric, octal string, symbolic specs.
  write_file(DIR .. "/chmod.txt", "x")
  H.eq(fileops.chmod(DIR .. "/chmod.txt", tonumber("640", 8)), true, "chmod number")
  H.eq(mode(DIR .. "/chmod.txt"), tonumber("640", 8), "numeric mode set")
  H.eq(fileops.chmod(DIR .. "/chmod.txt", "600"), true, "chmod octal string")
  H.eq(mode(DIR .. "/chmod.txt"), tonumber("600", 8), "octal mode set")
  H.eq(fileops.chmod(DIR .. "/chmod.txt", "u+x"), true, "u+x")
  H.eq(mode(DIR .. "/chmod.txt"), tonumber("700", 8), "u+x result")
  H.eq(fileops.chmod(DIR .. "/chmod.txt", "go=rx"), true, "go=rx")
  H.eq(mode(DIR .. "/chmod.txt"), tonumber("755", 8), "go=rx result")
  H.eq(fileops.chmod(DIR .. "/chmod.txt", "u=rw,go=r"), true, "u=rw,go=r")
  H.eq(mode(DIR .. "/chmod.txt"), tonumber("644", 8), "u=rw,go=r result")
  H.eq(fileops.chmod(DIR .. "/chmod.txt", "a-x"), true, "a-x")
  H.eq(mode(DIR .. "/chmod.txt"), tonumber("644", 8), "a-x result")
  H.eq(fileops.chmod(DIR .. "/chmod.txt", "go-w"), true, "go-w")
  H.eq(mode(DIR .. "/chmod.txt"), tonumber("644", 8), "go-w result")
  H.eq(fileops.chmod(DIR .. "/chmod.txt", "u+X"), true, "u+X on plain file")
  H.eq(mode(DIR .. "/chmod.txt"), tonumber("644", 8), "X is a no-op without exec")
  H.eq(fileops.chmod(DIR .. "/chmod.txt", "u=rwx,go-w"), true, "u=rwx,go-w")
  H.eq(mode(DIR .. "/chmod.txt"), tonumber("744", 8), "mixed symbolic result")
  H.eq(fileops.chmod(DIR .. "/chmod.txt", "+X"), true, "+X with exec set")
  H.eq(mode(DIR .. "/chmod.txt"), tonumber("755", 8), "+X applies to all when exec set")
  local rbad, ebad = fileops.chmod(DIR .. "/chmod.txt", "z+x")
  H.eq(rbad, nil, "bad symbolic spec fails")
  H.ok(type(ebad) == "string" and ebad:find(DIR .. "/chmod.txt", 1, true), "error names path")
  local rmiss, emiss = fileops.chmod(DIR .. "/missing_chmod", 420)
  H.eq(rmiss, nil, "chmod missing fails")
  H.ok(type(emiss) == "string" and emiss:find(DIR .. "/missing_chmod", 1, true), "chmod error names path")

  -- chmod X on a directory grants search even without prior execute bits.
  os.execute("mkdir -p " .. DIR .. "/xdir")
  H.eq(core.file.chmod(DIR .. "/xdir", tonumber("600", 8)), true, "chmod dir 600")
  H.eq(fileops.chmod(DIR .. "/xdir", "a+X"), true, "a+X on dir")
  H.eq(mode(DIR .. "/xdir"), tonumber("711", 8), "dir X adds execute")

  -- touch: creates when missing, keeps content when present.
  H.eq(fileops.touch(DIR .. "/touchme"), true, "touch creates")
  H.eq(lstat(DIR .. "/touchme").size, 0, "touched file empty")
  write_file(DIR .. "/touchme", "data")
  H.eq(fileops.touch(DIR .. "/touchme"), true, "touch existing")
  H.eq(read_file(DIR .. "/touchme"), "data", "touch keeps content")
  local rt, et = fileops.touch(DIR .. "/no_dir/touch")
  H.eq(rt, nil, "touch in missing dir fails")
  H.ok(type(et) == "string" and et:find(DIR .. "/no_dir/touch", 1, true), "touch error names path")
end)

os.execute("rm -rf " .. DIR)
if not ok then error(err, 0) end
