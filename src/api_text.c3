module cub;
import std;
import libc;

// ============================================================================
// cub C ABI: Text and Files (see api_types.c3 for the contract).
// Every entry validates its handle and ranges and returns CUB_* codes; nothing here
// calls Lua and no fault escapes.
// ============================================================================

extern fn CInt cub_fs_stat(ZString path, CInt* is_dir, CInt* mode, long* size, long* mtime_ns, long* id) @cname("cub_fs_stat");
extern fn CInt cub_fs_remove(ZString path) @cname("cub_fs_remove");
extern fn CInt cub_fs_list_dir(ZString path, char** out, long* len) @cname("cub_fs_list_dir");
extern fn CInt cub_fs_lstat(ZString path, CInt* type, CInt* mode, CInt* nlink, CInt* uid, CInt* gid,
  CInt* target_is_dir, long* size, long* mtime_ns) @cname("cub_fs_lstat");
extern fn CInt cub_fs_readlink(ZString path, char* out, long cap, long* len) @cname("cub_fs_readlink");
extern fn CInt cub_fs_rename(ZString from, ZString to) @cname("cub_fs_rename");
extern fn CInt cub_fs_copy(ZString from, ZString to) @cname("cub_fs_copy");
extern fn CInt cub_fs_mkdir(ZString path, CInt mode) @cname("cub_fs_mkdir");
extern fn CInt cub_fs_rmdir(ZString path) @cname("cub_fs_rmdir");
extern fn CInt cub_fs_chmod(ZString path, CInt mode) @cname("cub_fs_chmod");
extern fn CInt cub_fs_symlink(ZString target, ZString link) @cname("cub_fs_symlink");
extern fn CInt cub_fs_touch(ZString path) @cname("cub_fs_touch");
extern fn CInt cub_fs_user_name(CInt uid, char* out, long cap, long* len) @cname("cub_fs_user_name");
extern fn CInt cub_fs_group_name(CInt gid, char* out, long cap, long* len) @cname("cub_fs_group_name");
extern fn CInt cub_fs_writable(ZString path) @cname("cub_fs_writable");
extern fn CInt cub_fs_hash(ZString path, long* hash) @cname("cub_fs_hash");
extern fn CInt cub_fs_realpath(ZString path, char* out, long cap, long* len) @cname("cub_fs_realpath");

// Maps a C helper's portable cub_fs_error_code status to CUB_E_* per the contract.
fn int fs_rc(CInt e)
{
  switch (e)
  {
    case 0: return CUB_OK;
    case 1: return CUB_E_NOT_FOUND;
    case 2: return CUB_E_EXISTS;
    case 3: return CUB_E_NOT_EMPTY;
    case 4: return CUB_E_XDEV;
    case 5: return CUB_E_PERM;
    case 6: return CUB_E_IS_DIR;
    case 7: return CUB_E_IO;
    case 8: return CUB_E_INVALID; // non-regular copy source
    default: return CUB_E_IO;
  }
}

// Borrowed (ptr, len) -> slice. Null with len 0 is the empty slice.
fn char[] api_bytes(char* p, long len) @inline
{
  if (len <= 0 || p == null) return {};
  return p[:(sz)len];
}

// Rejects null, empty, and embedded-NUL path arguments before passing to POSIX C APIs.
fn bool api_path_valid(char* path, long len) @inline
{
  if (path == null || len <= 0) return false;
  return libc::memchr(path, 0, (usz)len) == null;
}

fn long cub_buf_new() @export("cub_buf_new") => @pool()
{
  return api_buf_alloc();
}

fn int cub_buf_free(long buf) @export("cub_buf_free")
{
  return api_buf_release(buf);
}

fn long cub_buf_len(long buf) @export("cub_buf_len")
{
  TextBuf* t = api_buf(buf);
  if (t == null) return CUB_E_BAD_HANDLE;
  return (long)t.len();
}

fn long cub_buf_line_count(long buf) @export("cub_buf_line_count")
{
  TextBuf* t = api_buf(buf);
  if (t == null) return CUB_E_BAD_HANDLE;
  return (long)t.line_count();
}

// Out-of-range lines clamp like TextBuf.line_to_byte (to the text length).
fn long cub_buf_line_to_byte(long buf, long line) @export("cub_buf_line_to_byte")
{
  TextBuf* t = api_buf(buf);
  if (t == null) return CUB_E_BAD_HANDLE;
  if (line < 0) return CUB_E_RANGE;
  return (long)t.line_to_byte((sz)line);
}

fn long cub_buf_byte_to_line(long buf, long pos) @export("cub_buf_byte_to_line")
{
  TextBuf* t = api_buf(buf);
  if (t == null) return CUB_E_BAD_HANDLE;
  if (pos < 0 || pos > (long)t.len()) return CUB_E_RANGE;
  return (long)t.byte_to_line((sz)pos);
}

fn long cub_buf_char_index(long buf, long pos) @export("cub_buf_char_index")
{
  TextBuf* t = api_buf(buf);
  if (t == null) return CUB_E_BAD_HANDLE;
  if (pos < 0 || pos > (long)t.len()) return CUB_E_RANGE;
  return (long)t.char_index((sz)pos);
}

fn long cub_buf_char_to_byte(long buf, long char_idx) @export("cub_buf_char_to_byte")
{
  TextBuf* t = api_buf(buf);
  if (t == null) return CUB_E_BAD_HANDLE;
  sz chars = t.root == null ? 0 : t.root.summary.chars;
  if (char_idx < 0 || char_idx > (long)chars) return CUB_E_RANGE;
  return (long)t.char_to_byte((sz)char_idx);
}

fn long cub_buf_next_char(long buf, long pos) @export("cub_buf_next_char")
{
  TextBuf* t = api_buf(buf);
  if (t == null) return CUB_E_BAD_HANDLE;
  if (pos < 0 || pos > (long)t.len()) return CUB_E_RANGE;
  return (long)t.next_char_boundary((sz)pos);
}

fn long cub_buf_prev_char(long buf, long pos) @export("cub_buf_prev_char")
{
  TextBuf* t = api_buf(buf);
  if (t == null) return CUB_E_BAD_HANDLE;
  if (pos < 0 || pos > (long)t.len()) return CUB_E_RANGE;
  return (long)t.prev_char_boundary((sz)pos);
}

// Display column (0-based) of pos on its line: tabs advance to the next multiple
// of tab_width, clusters take 0, 1 or 2 cells.
fn long cub_buf_column(long buf, long pos, long tab_width) @export("cub_buf_column")
{
  TextBuf* t = api_buf(buf);
  if (t == null) return CUB_E_BAD_HANDLE;
  if (pos < 0 || pos > (long)t.len()) return CUB_E_RANGE;
  if (tab_width < 0) return CUB_E_INVALID;
  LineCol lc = t.byte_to_line_col((sz)pos);
  sz line_start = (sz)pos - lc.col;
  return (long)t.display_column(line_start, (sz)pos, (sz)(tab_width > 0 ? tab_width : 1));
}

// Byte position in line at display column col: the start of the cluster covering
// that column, or the end of the line when the line is shorter.
fn long cub_buf_at_column(long buf, long line, long col, long tab_width) @export("cub_buf_at_column")
{
  TextBuf* t = api_buf(buf);
  if (t == null) return CUB_E_BAD_HANDLE;
  if (line < 0 || line >= (long)t.line_count() || col < 0) return CUB_E_RANGE;
  if (tab_width < 0) return CUB_E_INVALID;
  return (long)t.pos_at_column((sz)line, (sz)col, (sz)(tab_width > 0 ? tab_width : 1));
}

// Start of the grapheme cluster containing pos (pos itself when it is a boundary).
fn long cub_buf_cluster_start(long buf, long pos) @export("cub_buf_cluster_start")
{
  TextBuf* t = api_buf(buf);
  if (t == null) return CUB_E_BAD_HANDLE;
  if (pos < 0 || pos > (long)t.len()) return CUB_E_RANGE;
  return (long)t.cluster_start((sz)pos);
}

// Number of grapheme clusters starting in [start, end).
fn long cub_buf_cluster_count(long buf, long start, long end) @export("cub_buf_cluster_count")
{
  TextBuf* t = api_buf(buf);
  if (t == null) return CUB_E_BAD_HANDLE;
  if (start < 0 || end < start || end > (long)t.len()) return CUB_E_RANGE;
  return (long)t.cluster_count((sz)start, (sz)end);
}

// Display columns of a string from column 0.
fn long cub_text_width(char* s, long len, long tab_width) @export("cub_text_width")
{
  if (!valid_text(s, len)) return CUB_E_INVALID;
  if (tab_width < 0) return CUB_E_INVALID;
  if (len == 0) return 0;
  return (long)text_width_slice(api_bytes(s, len), (sz)(tab_width > 0 ? tab_width : 1));
}

// Byte length of the longest prefix of s whose display width is at most cols.
fn long cub_text_fit(char* s, long len, long cols, long tab_width) @export("cub_text_fit")
{
  if (!valid_text(s, len)) return CUB_E_INVALID;
  if (cols < 0 || tab_width < 0) return CUB_E_RANGE;
  if (len == 0) return 0;
  return (long)text_fit_slice(api_bytes(s, len), (sz)cols, (sz)(tab_width > 0 ? tab_width : 1));
}

// Number of grapheme clusters in a string.
fn long cub_text_clusters(char* s, long len) @export("cub_text_clusters")
{
  if (!valid_text(s, len)) return CUB_E_INVALID;
  if (len == 0) return 0;
  return (long)text_clusters_slice(api_bytes(s, len));
}

fn int cub_buf_insert(long buf, long pos, char* text, long len) @export("cub_buf_insert")
{
  TextBuf* t = api_buf(buf);
  if (t == null) return CUB_E_BAD_HANDLE;
  if (pos < 0 || pos > (long)t.len() || len < 0) return CUB_E_RANGE;
  if (len > 0 && text == null) return CUB_E_INVALID;
  if (len > 0) t.insert_bytes((sz)pos, api_bytes(text, len));
  return CUB_OK;
}

fn int cub_buf_delete(long buf, long start, long end) @export("cub_buf_delete")
{
  TextBuf* t = api_buf(buf);
  if (t == null) return CUB_E_BAD_HANDLE;
  if (start < 0 || start > end || end > (long)t.len()) return CUB_E_RANGE;
  if (start < end) t.delete((sz)start, (sz)end);
  return CUB_OK;
}

// Copies min(len, buflen - start) bytes into out; returns the count.
fn long cub_buf_read(long buf, long start, long len, char* out) @export("cub_buf_read")
{
  TextBuf* t = api_buf(buf);
  if (t == null) return CUB_E_BAD_HANDLE;
  long total = (long)t.len();
  if (start < 0 || start > total || len < 0) return CUB_E_RANGE;
  long n = len < total - start ? len : total - start;
  if (n == 0) return 0;
  if (out == null) return CUB_E_INVALID;
  return (long)t.read((sz)start, out[:(sz)n]);
}

// Returns the match start, CUB_E_NOT_FOUND, or CUB_E_INVALID for an empty needle.
// A backward search with from > len starts from the end of the text.
fn long cub_buf_find(long buf, char* needle, long len, long from, int flags) @export("cub_buf_find")
{
  TextBuf* t = api_buf(buf);
  if (t == null) return CUB_E_BAD_HANDLE;
  if (len <= 0 || needle == null) return CUB_E_INVALID;
  if (from < 0) return CUB_E_RANGE;
  sz out;
  if (!t.find_flags(api_bytes(needle, len), (sz)from, flags, &out)) return CUB_E_NOT_FOUND;
  return (long)out;
}

// Bounded search inside [lo, hi): match [m, m + len) must lie inside [lo, hi).
fn long cub_buf_find_range(long buf, char* needle, long len, long lo, long hi, int flags) @export("cub_buf_find_range")
{
  TextBuf* t = api_buf(buf);
  if (t == null) return CUB_E_BAD_HANDLE;
  if (len <= 0 || needle == null) return CUB_E_INVALID;
  if (lo < 0 || hi < lo) return CUB_E_RANGE;
  sz out;
  if (!t.find_range(api_bytes(needle, len), (sz)lo, (sz)hi, flags, &out)) return CUB_E_NOT_FOUND;
  return (long)out;
}

// ---------------------------------------------------------------------------
// LSP positions and records of edits
// ---------------------------------------------------------------------------

fn int cub_buf_position(long buf, long pos, int utf8, long* out) @export("cub_buf_position")
{
  TextBuf* t = api_buf(buf);
  if (t == null) return CUB_E_BAD_HANDLE;
  if (out == null) return CUB_E_INVALID;
  LineCol lc = t.lsp_position(pos < 0 ? 0 : (sz)pos, utf8 != 0);
  out[0] = (long)lc.line;
  out[1] = (long)lc.col;
  return CUB_OK;
}

fn long cub_buf_offset(long buf, long line, long character, int utf8) @export("cub_buf_offset")
{
  TextBuf* t = api_buf(buf);
  if (t == null) return CUB_E_BAD_HANDLE;
  if (line < 0) return 0;
  return (long)t.lsp_offset((sz)line, character < 0 ? 0 : (sz)character, utf8 != 0);
}

long g_last_watch;

fn long cub_watch_new(long buf, int utf8) @export("cub_watch_new")
{
  TextBuf* t = api_buf(buf);
  if (t == null) return CUB_E_BAD_HANDLE;
  g_last_watch += 1;
  t.watch_add(g_last_watch, utf8 != 0);
  return g_last_watch;
}

fn int cub_watch_free(long buf, long watch) @export("cub_watch_free")
{
  TextBuf* t = api_buf(buf);
  if (t == null) return CUB_E_BAD_HANDLE;
  return t.watch_remove(watch) ? CUB_OK : CUB_E_NOT_FOUND;
}

fn long cub_watch_take(long buf, long watch, CubChange** changes, char** text) @export("cub_watch_take")
{
  TextBuf* t = api_buf(buf);
  if (t == null) return CUB_E_BAD_HANDLE;
  if (changes == null || text == null) return CUB_E_INVALID;
  Watch* w = t.watch_find(watch);
  if (w == null) return CUB_E_NOT_FOUND;
  if (w.lost)
  {
    w.lost = false;
    return CUB_E_RANGE;
  }
  @swap(w.changes, w.taken);
  @swap(w.text, w.taken_text);
  w.changes.clear();
  w.text.clear();
  w.join_at = -1;
  *changes = w.taken.array_view().ptr;
  *text = w.taken_text.array_view().ptr;
  return (long)w.taken.len();
}

// ---------------------------------------------------------------------------
// Files
// ---------------------------------------------------------------------------

fn int cub_file_load(long buf, char* path, long path_len) @export("cub_file_load")
{
  TextBuf* t = api_buf(buf);
  if (t == null) return CUB_E_BAD_HANDLE;
  if (!api_path_valid(path, path_len)) return CUB_E_INVALID;
  CubStat st;
  int stat_rc = cub_file_stat(path, path_len, &st);
  if (stat_rc != CUB_OK) return stat_rc;
  if (!st.exists) return CUB_E_NOT_FOUND;
  if (st.is_dir) return CUB_E_IS_DIR;
  String p = (String)api_bytes(path, path_len);
  int result = CUB_OK;
  @pool()
  {
    CFile cf = cub_fopen_regular(p.zstr_tcopy());
    if (cf == null)
    {
      result = CUB_E_IO;
    }
    else
    {
      defer libc::fclose(cf);
      List{char} data;
      sz init_cap = st.size > 0 && st.size < (1L << 30) ? (sz)st.size : 0;
      data.init(mem, init_cap);
      defer data.free();
      char[16384] chunk;
      bool read_ok = true;
      while (true)
      {
        usz got = libc::fread(&chunk[0], 1, chunk.len, cf);
        if (got > 0) data.push_all(chunk[:got]);
        if (got < chunk.len)
        {
          if (libc::ferror(cf) != 0) read_ok = false;
          break;
        }
      }
      if (read_ok)
      {
        char[] text = data.array_view();
        t.crlf = decode_crlf(&text);
        t.load_bytes(text);
      }
      else
      {
        result = CUB_E_IO;
      }
    }
  };
  return result;
}

// 1 when the buffer's '\n' are written as "\r\n" (cub_file_load sets it), else 0.
fn int cub_buf_crlf(long buf) @export("cub_buf_crlf")
{
  TextBuf* t = api_buf(buf);
  if (t == null) return CUB_E_BAD_HANDLE;
  return t.crlf ? 1 : 0;
}

fn int cub_buf_set_crlf(long buf, int crlf) @export("cub_buf_set_crlf")
{
  TextBuf* t = api_buf(buf);
  if (t == null) return CUB_E_BAD_HANDLE;
  t.crlf = crlf != 0;
  return CUB_OK;
}

// mode >= 0 sets the file mode (0..0o7777); mode < 0 keeps the existing mode (0644 when new).
fn int cub_file_write(long buf, char* path, long path_len, int mode) @export("cub_file_write")
{
  TextBuf* t = api_buf(buf);
  if (t == null) return CUB_E_BAD_HANDLE;
  if (!api_path_valid(path, path_len) || mode > 0o7777) return CUB_E_INVALID;
  if (catch write_text_atomic(t, (String)api_bytes(path, path_len), mode)) return CUB_E_IO;
  return CUB_OK;
}

// A missing path is not an error: out.exists = 0 and CUB_OK.
fn int cub_file_stat(char* path, long path_len, CubStat* out) @export("cub_file_stat")
{
  if (!api_path_valid(path, path_len) || out == null) return CUB_E_INVALID;
  String p = (String)api_bytes(path, path_len);
  int result = CUB_OK;
  *out = {};
  @pool()
  {
    CInt is_dir, mode;
    long size, mtime;
    long[3] id;
    CInt rc = cub_fs_stat(p.zstr_tcopy(), &is_dir, &mode, &size, &mtime, &id[0]);
    if (rc == 0)
    {
      out.exists = 1;
      out.is_dir = is_dir;
      out.mode = mode;
      out.size = size;
      out.mtime_ns = mtime;
      out.ctime_ns = id[0];
      out.dev = id[1];
      out.ino = id[2];
    }
    else if (rc != 1)
    {
      result = CUB_E_IO;
    }
  };
  return result;
}

// Missing -> CUB_E_NOT_FOUND; a directory -> CUB_E_IS_DIR.
fn int cub_file_remove(char* path, long path_len) @export("cub_file_remove")
{
  if (!api_path_valid(path, path_len)) return CUB_E_INVALID;
  String p = (String)api_bytes(path, path_len);
  CInt rc;
  @pool() { rc = cub_fs_remove(p.zstr_tcopy()); };
  switch (rc)
  {
    case 0: return CUB_OK;
    case 1: return CUB_E_NOT_FOUND;
    case 2: return CUB_E_IS_DIR;
    default: return CUB_E_IO;
  }
}

// Entries sorted by name, NUL-separated, directories suffixed '/', no . or .., no
// trailing separator. Returns the full length; copies only when it fits in cap.
// Missing path -> CUB_E_NOT_FOUND; a path that is not a directory -> CUB_E_IS_DIR.
fn long cub_dir_list(char* path, long path_len, char* out, long cap) @export("cub_dir_list")
{
  if (!api_path_valid(path, path_len) || cap < 0) return CUB_E_INVALID;
  String p = (String)api_bytes(path, path_len);
  char* list;
  long len;
  CInt rc;
  @pool() { rc = cub_fs_list_dir(p.zstr_tcopy(), &list, &len); };
  switch (rc)
  {
    case 0: break;
    case 1: return CUB_E_NOT_FOUND;
    case 2: return CUB_E_IS_DIR;
    case 3: return CUB_E_PERM;
    default: return CUB_E_IO;
  }
  if (len <= cap && len > 0 && out != null) mem::copy(out, list, (sz)len);
  libc::free(list);
  return len;
}

// ---------------------------------------------------------------------------
// File operations (0.4). Contract and error mapping in api_types.c3.
// ---------------------------------------------------------------------------

fn int cub_file_lstat(char* path, long len, CubLstat* out) @export("cub_file_lstat")
{
  if (!api_path_valid(path, len) || out == null) return CUB_E_INVALID;
  String p = (String)api_bytes(path, len);
  *out = {};
  CInt type, mode, nlink, uid, gid, target_is_dir, rc;
  long size, mtime_ns;
  @pool()
  {
    rc = cub_fs_lstat(p.zstr_tcopy(), &type, &mode, &nlink, &uid, &gid, &target_is_dir, &size, &mtime_ns);
  };
  if (rc != 0) return fs_rc(rc);
  out.type = type;
  out.mode = mode;
  out.nlink = nlink;
  out.uid = uid;
  out.gid = gid;
  out.target_is_dir = target_is_dir;
  out.size = size;
  out.mtime_ns = mtime_ns;
  return CUB_OK;
}

// 1 when the path is writable (a directory: entries can be created in it), else 0.
fn int cub_file_writable(char* path, long len) @export("cub_file_writable")
{
  if (!api_path_valid(path, len)) return CUB_E_INVALID;
  String p = (String)api_bytes(path, len);
  CInt rc;
  @pool() { rc = cub_fs_writable(p.zstr_tcopy()); };
  return rc;
}

// CUB_E_IO when the path is not a readable regular file.
fn int cub_file_hash(char* path, long len, long* out) @export("cub_file_hash")
{
  if (!api_path_valid(path, len) || out == null) return CUB_E_INVALID;
  String p = (String)api_bytes(path, len);
  CInt rc;
  @pool() { rc = cub_fs_hash(p.zstr_tcopy(), out); };
  return rc == 0 ? CUB_OK : CUB_E_IO;
}

// Full length of the canonical name; copies only when it fits in cap.
fn long cub_file_realpath(char* path, long len, char* out, long cap) @export("cub_file_realpath")
{
  if (!api_path_valid(path, len) || cap < 0) return CUB_E_INVALID;
  String p = (String)api_bytes(path, len);
  CInt rc;
  long n;
  @pool()
  {
    rc = cub_fs_realpath(p.zstr_tcopy(), out, cap, &n);
  };
  if (rc != 0) return fs_rc(rc);
  return n;
}

fn long cub_file_readlink(char* path, long len, char* out, long cap) @export("cub_file_readlink")
{
  if (!api_path_valid(path, len) || cap < 0) return CUB_E_INVALID;
  String p = (String)api_bytes(path, len);
  CInt rc;
  long n;
  @pool()
  {
    rc = cub_fs_readlink(p.zstr_tcopy(), out, cap, &n);
  };
  if (rc != 0) return fs_rc(rc);
  return n;
}

fn int cub_file_rename(char* from, long flen, char* to, long tlen) @export("cub_file_rename")
{
  if (!api_path_valid(from, flen) || !api_path_valid(to, tlen)) return CUB_E_INVALID;
  String a = (String)api_bytes(from, flen);
  String b = (String)api_bytes(to, tlen);
  CInt rc;
  @pool()
  {
    rc = cub_fs_rename(a.zstr_tcopy(), b.zstr_tcopy());
  };
  return fs_rc(rc);
}

fn int cub_file_copy(char* from, long flen, char* to, long tlen) @export("cub_file_copy")
{
  if (!api_path_valid(from, flen) || !api_path_valid(to, tlen)) return CUB_E_INVALID;
  String a = (String)api_bytes(from, flen);
  String b = (String)api_bytes(to, tlen);
  CInt rc;
  @pool()
  {
    rc = cub_fs_copy(a.zstr_tcopy(), b.zstr_tcopy());
  };
  return fs_rc(rc);
}

fn int cub_dir_create(char* path, long len, int mode) @export("cub_dir_create")
{
  if (!api_path_valid(path, len) || mode < 0 || mode > 0o7777) return CUB_E_INVALID;
  String p = (String)api_bytes(path, len);
  CInt rc;
  @pool()
  {
    rc = cub_fs_mkdir(p.zstr_tcopy(), mode);
  };
  return fs_rc(rc);
}

fn int cub_dir_remove(char* path, long len) @export("cub_dir_remove")
{
  if (!api_path_valid(path, len)) return CUB_E_INVALID;
  String p = (String)api_bytes(path, len);
  CInt rc;
  @pool()
  {
    rc = cub_fs_rmdir(p.zstr_tcopy());
  };
  return fs_rc(rc);
}

fn int cub_file_chmod(char* path, long len, int mode) @export("cub_file_chmod")
{
  if (!api_path_valid(path, len) || mode < 0 || mode > 0o7777) return CUB_E_INVALID;
  String p = (String)api_bytes(path, len);
  CInt rc;
  @pool()
  {
    rc = cub_fs_chmod(p.zstr_tcopy(), mode);
  };
  return fs_rc(rc);
}

fn int cub_file_symlink(char* target, long tlen, char* link, long llen) @export("cub_file_symlink")
{
  if (!api_path_valid(target, tlen) || !api_path_valid(link, llen)) return CUB_E_INVALID;
  String a = (String)api_bytes(target, tlen);
  String b = (String)api_bytes(link, llen);
  CInt rc;
  @pool()
  {
    rc = cub_fs_symlink(a.zstr_tcopy(), b.zstr_tcopy());
  };
  return fs_rc(rc);
}

fn int cub_file_touch(char* path, long len) @export("cub_file_touch")
{
  if (!api_path_valid(path, len)) return CUB_E_INVALID;
  String p = (String)api_bytes(path, len);
  CInt rc;
  @pool()
  {
    rc = cub_fs_touch(p.zstr_tcopy());
  };
  return fs_rc(rc);
}

fn long cub_user_name(int uid, char* out, long cap) @export("cub_user_name")
{
  if (cap < 0) return CUB_E_INVALID;
  CInt rc;
  long n;
  rc = cub_fs_user_name(uid, out, cap, &n);
  if (rc != 0) return fs_rc(rc);
  return n;
}

fn long cub_group_name(int gid, char* out, long cap) @export("cub_group_name")
{
  if (cap < 0) return CUB_E_INVALID;
  CInt rc;
  long n;
  rc = cub_fs_group_name(gid, out, cap, &n);
  if (rc != 0) return fs_rc(rc);
  return n;
}
