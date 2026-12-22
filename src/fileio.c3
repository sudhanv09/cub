module cub;
import std;
import libc;
import std::os::posix;

extern fn CInt cub_fsync(CInt fd) @cname("fsync");
extern fn CInt cub_mkstemp(char* tmpl) @cname("mkstemp");
extern fn ZString cub_realpath(ZString path, char* resolved) @cname("realpath");
extern fn CInt cub_get_file_mode(ZString path) @cname("cub_get_file_mode");
extern fn CInt cub_fsync_path(ZString path) @cname("cub_fsync_path");

// A file is CRLF when it has a line ending and every '\n' follows a '\r'. Those '\r' are
// then removed in place, *bytes is shortened and true is returned; otherwise the bytes are
// untouched. A file whose first line ends in a bare '\n' is decided without reading further.
fn bool decode_crlf(char[]* bytes)
{
  char[] data = *bytes;
  sz from     = 0;
  bool found  = false;
  while (from < data.len)
  {
    char* nl = (char*)libc::memchr(data.ptr + from, '\n', (usz)(data.len - from));
    if (nl == null) break;
    sz at = nl - data.ptr;
    if (at == 0 || data[at - 1] != '\r') return false;
    found = true;
    from  = at + 1;
  }
  if (!found) return false;

  // Move the run before each "\r\n" down over the '\r's dropped so far.
  sz read  = 0;
  sz write = 0;
  while (read < from)
  {
    char* nl = (char*)libc::memchr(data.ptr + read, '\n', (usz)(from - read));
    sz at    = nl - data.ptr;
    sz n     = at - 1 - read;
    libc::memmove(data.ptr + write, data.ptr + read, (usz)n);
    write += n;
    data[write] = '\n';
    write += 1;
    read = at + 1;
  }
  sz tail = data.len - from;
  if (tail > 0) libc::memmove(data.ptr + write, data.ptr + from, (usz)tail);
  *bytes = data[:write + tail];
  return true;
}

fn void? write_all(File* f, char[] data)
{
  sz written = 0;
  while (written < data.len)
  {
    sz n = f.write(data[written:data.len - written])!;
    if (n == 0) return io::INCOMPLETE_WRITE~;
    written += n;
  }
}

// Atomically replaces the file at path with the text: temp file in the same directory,
// fsync, rename, directory fsync. Symlinks are resolved. mode >= 0 sets the file mode;
// mode < 0 keeps the existing file's mode (0644 for a new file). The '\n' of a CRLF text
// are written as "\r\n".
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

    if (text.crlf)
    {
      sz from = 0;
      foreach (i, c : chunk)
      {
        if (c != '\n') continue;
        write_all(&f, chunk[from:i - from])!;
        write_all(&f, "\r\n")!;
        from = i + 1;
      }
      chunk = chunk[from..];
    }
    write_all(&f, chunk)!;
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
