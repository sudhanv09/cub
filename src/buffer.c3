module cub;
import std;
import libc;
import std::os::posix;

extern fn CInt cub_fsync(CInt fd) @cname("fsync");
extern fn CInt cub_mkstemp(char* tmpl) @cname("mkstemp");
extern fn ZString cub_realpath(ZString path, char* resolved) @cname("realpath");
extern fn CInt cub_get_file_mode(ZString path) @cname("cub_get_file_mode");
extern fn CInt cub_fsync_path(ZString path) @cname("cub_fsync_path");

struct Selection
{
  bool active;
  sz start;
  sz end;
}

struct Buffer
{
  TextBuf text;
  String path;
  bool dirty;
  sz point;
  sz preferred_col;
  bool has_mark;
  sz mark;
}

fn void Buffer.free(&self)
{
  self.text.free();
  if (self.path.len > 0) free(self.path);
  *self = {};
}

fn void? Buffer.load_file(&self, String path)
{
  char[] bytes = file::load(mem, path)!;
  defer free(bytes);

  if (self.path.len > 0) free(self.path);
  self.text.load_bytes(bytes);
  self.path = path.copy(mem);
  self.dirty = false;
  self.point = 0;
  self.preferred_col = 0;
  self.has_mark = false;
  self.mark = 0;
}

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

fn void? Buffer.write_to_path(&self, String target_path) => @pool()
{
  // Resolve symlinks so saving updates the target instead of replacing the link.
  ZString target_z = target_path.zstr_tcopy();
  ZString real_z   = target_z;
  char* resolved   = (char*)cub_realpath(target_z, null);
  defer if (resolved != null) libc::free(resolved);

  String real_path = target_path;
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

  posix::Mode_t mode = orig_mode >= 0 ? (posix::Mode_t)orig_mode : 0o644;
  (void)posix::fchmod(fd, mode);

  CFile cf = libc::fdopen(fd, "wb");
  if (cf == null)
  {
    (void)libc::close(fd);
    return io::GENERAL_ERROR~;
  }

  File f = file::from_handle(cf);
  defer if (f.file != null)(void)f.close();

  ChunkIter it = self.text.iter();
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

fn void? Buffer.save(&self)
{
  if (self.path.len == 0) return io::FILE_NOT_FOUND~;
  self.write_to_path(self.path)!;
  self.dirty = false;
}

fn void? Buffer.save_as(&self, String new_path)
{
  if (new_path.len == 0) return io::FILE_NOT_FOUND~;
  self.write_to_path(new_path)!;

  String owned = new_path.copy(mem);
  if (self.path.len > 0) free(self.path);
  self.path = owned;
  self.dirty = false;
}

fn void Buffer.sync_preferred_col(&self)
{
  LineCol lc = self.text.byte_to_line_col(self.point);
  self.preferred_col = lc.col;
}

fn sz Buffer.line_end_byte(&self, sz line)
{
  if (line + 1 < self.text.line_count())
  {
    return self.text.line_to_byte(line + 1) - 1;
  }
  return self.text.len();
}

fn void Buffer.clear_selection(&self)
{
  self.has_mark = false;
}

fn Selection Buffer.selection_range(&self)
{
  if (!self.has_mark || self.mark == self.point) return {};
  if (self.mark < self.point)
  {
    return { .active = true, .start = self.mark, .end = self.point };
  }
  return { .active = true, .start = self.point, .end = self.mark };
}

fn bool Buffer.delete_selection(&self)
{
  Selection sel = self.selection_range();
  if (!sel.active)
  {
    self.has_mark = false;
    return false;
  }
  self.text.delete(sel.start, sel.end);
  self.point = sel.start;
  self.has_mark = false;
  self.dirty = true;
  self.sync_preferred_col();
  return true;
}

fn void Buffer.select_all(&self)
{
  self.mark = 0;
  self.point = self.text.len();
  self.has_mark = self.point > 0;
  self.sync_preferred_col();
}

fn char[] Buffer.copy_selection(&self)
{
  Selection sel = self.selection_range();
  if (!sel.active) return {};
  return self.text.slice_alloc(sel.start, sel.end);
}

fn char[] Buffer.cut_selection(&self)
{
  char[] copied = self.copy_selection();
  if (copied.len > 0) self.delete_selection();
  return copied;
}

fn void Buffer.insert_bytes(&self, char[] bytes)
{
  if (bytes.len == 0) return;
  self.delete_selection();
  self.text.insert_bytes(self.point, bytes);
  self.point += bytes.len;
  self.dirty = true;
  self.sync_preferred_col();
}

fn void Buffer.paste_bytes(&self, char[] bytes)
{
  self.insert_bytes(bytes);
}

fn bool Buffer.find_next(&self, String query, sz from_pos)
{
  if (query.len == 0) return false;
  sz found = 0;
  if (self.text.find(query, from_pos, &found) || (from_pos > 0 && self.text.find(query, 0, &found)))
  {
    self.mark = found;
    self.point = found + query.len;
    self.has_mark = true;
    self.sync_preferred_col();
    return true;
  }
  return false;
}

fn void Buffer.prepare_move(&self, bool extend)
{
  if (extend)
  {
    if (!self.has_mark)
    {
      self.mark = self.point;
      self.has_mark = true;
    }
  }
  else
  {
    self.has_mark = false;
  }
}

fn void Buffer.insert_char(&self, char c)
{
  self.delete_selection();
  self.text.insert_char(self.point, c);
  self.point += 1;
  self.dirty = true;
  self.sync_preferred_col();
}

fn void Buffer.append_char(&self, char c)
{
  self.insert_char(c);
}

fn void Buffer.backspace(&self)
{
  if (self.delete_selection()) return;
  if (self.point == 0) return;
  self.text.delete(self.point - 1, self.point);
  self.point -= 1;
  self.dirty = true;
  self.sync_preferred_col();
}

fn void Buffer.delete_forward(&self)
{
  if (self.delete_selection()) return;
  if (self.point >= self.text.len()) return;
  self.text.delete(self.point, self.point + 1);
  self.dirty = true;
  self.sync_preferred_col();
}

fn void Buffer.move_left(&self, bool extend = false)
{
  self.prepare_move(extend);
  if (self.point == 0) return;
  self.point -= 1;
  self.sync_preferred_col();
}

fn void Buffer.move_right(&self, bool extend = false)
{
  self.prepare_move(extend);
  if (self.point >= self.text.len()) return;
  self.point += 1;
  self.sync_preferred_col();
}

fn void Buffer.move_line_start(&self, bool extend = false)
{
  self.prepare_move(extend);
  LineCol lc = self.text.byte_to_line_col(self.point);
  self.point = self.text.line_to_byte(lc.line);
  self.preferred_col = 0;
}

fn void Buffer.move_line_end(&self, bool extend = false)
{
  self.prepare_move(extend);
  LineCol lc = self.text.byte_to_line_col(self.point);
  self.point = self.line_end_byte(lc.line);
  self.sync_preferred_col();
}

fn void Buffer.move_to_line_col(&self, sz target_line, sz target_col)
{
  sz max_line = self.text.line_count() - 1;
  if (target_line > max_line) target_line = max_line;

  sz line_start = self.text.line_to_byte(target_line);
  sz line_end   = self.line_end_byte(target_line);
  sz max_col    = line_end - line_start;
  sz col        = target_col < max_col ? target_col : max_col;

  self.point = line_start + col;
}

fn void Buffer.move_up(&self, sz lines = 1, bool extend = false)
{
  self.prepare_move(extend);
  LineCol lc = self.text.byte_to_line_col(self.point);
  sz target  = lc.line > lines ? lc.line - lines : 0;
  self.move_to_line_col(target, self.preferred_col);
}

fn void Buffer.move_down(&self, sz lines = 1, bool extend = false)
{
  self.prepare_move(extend);
  LineCol lc  = self.text.byte_to_line_col(self.point);
  sz max_line = self.text.line_count() - 1;
  sz target   = lc.line + lines;
  if (target > max_line) target = max_line;
  self.move_to_line_col(target, self.preferred_col);
}

fn void Buffer.move_buffer_start(&self, bool extend = false)
{
  self.prepare_move(extend);
  self.point = 0;
  self.preferred_col = 0;
}

fn void Buffer.move_buffer_end(&self, bool extend = false)
{
  self.prepare_move(extend);
  self.point = self.text.len();
  self.sync_preferred_col();
}