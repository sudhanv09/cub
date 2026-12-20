module cub;
import std;
import libc;
import std::os::posix;

extern fn CInt cub_fsync(CInt fd) @cname("fsync");
extern fn CInt cub_mkstemp(char* tmpl) @cname("mkstemp");
extern fn ZString cub_realpath(ZString path, char* resolved) @cname("realpath");
extern fn CInt cub_get_file_mode(ZString path) @cname("cub_get_file_mode");
extern fn CInt cub_fsync_path(ZString path) @cname("cub_fsync_path");

// Atomically replaces the file at path with the text: temp file in the same directory,
// fsync, rename, directory fsync. Symlinks are resolved. mode >= 0 sets the file mode;
// mode < 0 keeps the existing file's mode (0644 for a new file).
fn void? write_text_atomic(TextBuf* text, String path, int mode = -1) => @pool()
{
  // Resolve symlinks so saving updates the target instead of replacing the link.
  ZString target_z = path.zstr_tcopy();
  ZString real_z   = target_z;
  char* resolved   = (char*)cub_realpath(target_z, null);
  defer if (resolved != null) libc::free(resolved);

  String real_path = path;
  if (resolved != null)
  {
    real_z = (ZString)resolved;
    real_path = real_z.str_view();
  }

  CInt orig_mode = cub_get_file_mode(real_z);
  String dir     = parent_dir_of(real_path);
  String tmpl_s  = dir == "/" ? "/.cub_tmp_XXXXXX" : string::tformat("%s/.cub_tmp_XXXXXX", dir);

  char[] tmpl_buf = mem::temp_array(char, tmpl_s.len + 1);
  mem::copy(tmpl_buf.ptr, tmpl_s.ptr, tmpl_s.len);
  tmpl_buf[tmpl_s.len] = 0;

  CInt fd = cub_mkstemp(tmpl_buf.ptr);
  if (fd < 0) return io::FILE_NOT_FOUND~;

  bool moved = false;
  defer if (!moved)(void)libc::remove((ZString)tmpl_buf.ptr);

  posix::Mode_t new_mode = mode >= 0 ? (posix::Mode_t)mode : orig_mode >= 0 ? (posix::Mode_t)orig_mode : 0o644;
  (void)posix::fchmod(fd, new_mode);

  CFile cf = libc::fdopen(fd, "wb");
  if (cf == null)
  {
    (void)libc::close(fd);
    return io::GENERAL_ERROR~;
  }

  File f = file::from_handle(cf);
  defer if (f.file != null)(void)f.close();

  ChunkIter it = text.iter();
  while (true)
  {
    char[] chunk = it.next();
    if (chunk.len == 0) break;

    sz written = 0;
    while (written < chunk.len)
    {
      sz n = f.write(chunk[written:chunk.len - written])!;
      if (n == 0) return io::INCOMPLETE_WRITE~;
      written += n;
    }
  }

  if (libc::fflush(f.file) != 0) return io::INCOMPLETE_WRITE~;
  if (cub_fsync(libc::fileno(f.file)) != 0) return io::INCOMPLETE_WRITE~;
  f.close()!;

  if (libc::rename((ZString)tmpl_buf.ptr, real_z) != 0) return io::GENERAL_ERROR~;
  moved = true;

  // Best-effort sync of parent directory so the rename survives power loss.
  (void)cub_fsync_path(dir.zstr_tcopy());
}

// Directory part of path ("/" for root-level files, "." when there is no slash).
fn String parent_dir_of(String path)
{
  for (sz i = path.len; i > 0; i--)
  {
    if (path[i - 1] == '/')
    {
      if (i == 1) return "/";
      return path[:i - 1];
    }
  }
  return ".";
}
