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

enum EditKind : char
{
  INSERT,
  DELETE,
}

struct EditOp
{
  EditKind kind;
  sz pos;
  char[] bytes;
  sz point_before;
  sz point_after;
  uint group_id;
}

struct EditStack
{
  EditOp[] items;
  sz len;
}

fn void EditStack.push(&self, EditOp op)
{
  if (self.len == self.items.len)
  {
    sz new_cap    = self.items.len == 0 ? 16 : self.items.len * 2;
    EditOp[] next = mem::new_array(EditOp, new_cap);
    if (self.len > 0) mem::copy(next.ptr, self.items.ptr, self.len * EditOp::size);
    if (self.items.len > 0) free(self.items);
    self.items = next;
  }
  self.items[self.len] = op;
  self.len += 1;
}

fn EditOp EditStack.pop(&self)
{
  self.len -= 1;
  return self.items[self.len];
}

fn void EditStack.clear_ops(&self)
{
  for (sz i = 0; i < self.len; i++)
  {
    if (self.items[i].bytes.len > 0) free(self.items[i].bytes);
  }
  self.len = 0;
}

fn void EditStack.free(&self)
{
  self.clear_ops();
  if (self.items.len > 0) free(self.items);
  *self = {};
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

  EditStack undo_stack;
  EditStack redo_stack;
  sz saved_undo_len;
  uint next_group;
  bool break_undo_group;
}

fn void Buffer.free(&self)
{
  self.text.free();
  if (self.path.len > 0) free(self.path);
  self.undo_stack.free();
  self.redo_stack.free();
  *self = {};
}

fn bool is_undo_ws(char c) @inline
{
  return c == ' ' || c == '\n' || c == '\t';
}

fn void Buffer.record_op(&self, EditKind kind, sz pos, char[] bytes, sz point_before, sz point_after, bool join_prev = false)
{
  if (bytes.len == 0) return;

  if (self.redo_stack.len > 0)
  {
    if (self.undo_stack.len < self.saved_undo_len) self.saved_undo_len = sz::max;
    self.redo_stack.clear_ops();
  }

  uint gid = 0;
  if (join_prev && self.undo_stack.len > 0)
  {
    gid = self.undo_stack.items[self.undo_stack.len - 1].group_id;
  }
  else if (!self.break_undo_group && self.undo_stack.len > 0 && kind == INSERT && count_chars_slice(bytes) == 1)
  {
    EditOp prev = self.undo_stack.items[self.undo_stack.len - 1];
    if (prev.kind == INSERT && prev.pos + prev.bytes.len == pos && prev.bytes.len > 0 && bytes[0] != '\n' && is_undo_ws(
      prev.bytes[prev.bytes.len - 1]
    ) == is_undo_ws(bytes[0]))
    {
      gid = prev.group_id;
    }
    else
    {
      self.next_group += 1;
      gid = self.next_group;
    }
  }
  else
  {
    self.next_group += 1;
    gid = self.next_group;
  }
  self.break_undo_group = false;

  char[] owned = mem::new_array(char, bytes.len);
  mem::copy(owned.ptr, bytes.ptr, bytes.len);
  self.undo_stack.push(
    {
      .kind = kind,
      .pos = pos,
      .bytes = owned,
      .point_before = point_before,
      .point_after = point_after,
      .group_id = gid,
    }
  );
}

fn bool Buffer.undo(&self)
{
  if (self.undo_stack.len == 0) return false;

  uint gid = self.undo_stack.items[self.undo_stack.len - 1].group_id;
  while (self.undo_stack.len > 0 && self.undo_stack.items[self.undo_stack.len - 1].group_id == gid)
  {
    EditOp op = self.undo_stack.pop();
    if (op.kind == INSERT)
    {
      self.text.delete(op.pos, op.pos + op.bytes.len);
    }
    else
    {
      self.text.insert_bytes(op.pos, op.bytes);
    }
    self.point = op.point_before;
    self.redo_stack.push(op);
  }

  self.has_mark = false;
  self.break_undo_group = true;
  self.dirty = self.undo_stack.len != self.saved_undo_len;
  self.sync_preferred_col();
  return true;
}

fn bool Buffer.redo(&self)
{
  if (self.redo_stack.len == 0) return false;

  uint gid = self.redo_stack.items[self.redo_stack.len - 1].group_id;
  while (self.redo_stack.len > 0 && self.redo_stack.items[self.redo_stack.len - 1].group_id == gid)
  {
    EditOp op = self.redo_stack.pop();
    if (op.kind == INSERT)
    {
      self.text.insert_bytes(op.pos, op.bytes);
    }
    else
    {
      self.text.delete(op.pos, op.pos + op.bytes.len);
    }
    self.point = op.point_after;
    self.undo_stack.push(op);
  }

  self.has_mark = false;
  self.break_undo_group = true;
  self.dirty = self.undo_stack.len != self.saved_undo_len;
  self.sync_preferred_col();
  return true;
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
  self.undo_stack.clear_ops();
  self.redo_stack.clear_ops();
  self.saved_undo_len = 0;
  self.break_undo_group = true;
}

// Opens path for editing. A path that doesn't exist yet becomes an empty buffer that
// saves there (returns true); any other load error is returned.
fn bool? Buffer.open_file(&self, String path)
{
  if (catch err = self.load_file(path))
  {
    if (err != io::FILE_NOT_FOUND) return err~;
    self.free();
    self.path = path.copy(mem);
    return true;
  }
  return false;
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
  self.saved_undo_len = self.undo_stack.len;
  self.break_undo_group = true;
}

fn void? Buffer.save_as(&self, String new_path)
{
  if (new_path.len == 0) return io::FILE_NOT_FOUND~;
  self.write_to_path(new_path)!;

  String owned = new_path.copy(mem);
  if (self.path.len > 0) free(self.path);
  self.path = owned;
  self.dirty = false;
  self.saved_undo_len = self.undo_stack.len;
  self.break_undo_group = true;
}

// Line of point and its column in characters (not bytes) from the line start.
fn LineCol Buffer.point_line_col(&self)
{
  LineCol lc = self.text.byte_to_line_col(self.point);
  char[256] head;
  if (lc.col <= head.len)
  {
    // Typical lines: one read and a count beats two char_index descents.
    sz got = self.text.read(self.point - lc.col, head[:lc.col]);
    lc.col = count_chars_slice(head[:got]);
  }
  else
  {
    lc.col = self.text.char_index(self.point) - self.text.char_index(self.point - lc.col);
  }
  return lc;
}

fn void Buffer.sync_preferred_col(&self)
{
  self.preferred_col = self.point_line_col().col;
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
  sz point_before = self.point;
  char[] removed  = self.text.slice_alloc(sel.start, sel.end);
  defer if (removed.len > 0) free(removed);

  self.text.delete(sel.start, sel.end);
  self.point = sel.start;
  self.has_mark = false;
  self.dirty = true;
  self.record_op(DELETE, sel.start, removed, point_before, self.point);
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
  bool replaced   = self.delete_selection();
  sz point_before = self.point;
  self.text.insert_bytes(self.point, bytes);
  self.point += bytes.len;
  self.dirty = true;
  self.record_op(INSERT, point_before, bytes, point_before, self.point, join_prev: replaced);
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
  self.break_undo_group = true;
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
  char[1] buf = { c };
  self.insert_bytes(buf[:1]);
}

fn void Buffer.append_char(&self, char c)
{
  self.insert_char(c);
}

fn void Buffer.backspace(&self)
{
  if (self.delete_selection()) return;
  if (self.point == 0) return;
  sz point_before = self.point;
  sz del_pos      = self.text.prev_char_boundary(self.point);
  char[] removed  = self.text.slice_alloc(del_pos, self.point);
  defer if (removed.len > 0) free(removed);

  self.text.delete(del_pos, self.point);
  self.point = del_pos;
  self.dirty = true;
  self.record_op(DELETE, del_pos, removed, point_before, self.point);
  self.sync_preferred_col();
}

fn void Buffer.delete_forward(&self)
{
  if (self.delete_selection()) return;
  if (self.point >= self.text.len()) return;
  sz point_before = self.point;
  sz del_end      = self.text.next_char_boundary(self.point);
  char[] removed  = self.text.slice_alloc(self.point, del_end);
  defer if (removed.len > 0) free(removed);

  self.text.delete(self.point, del_end);
  self.dirty = true;
  self.record_op(DELETE, point_before, removed, point_before, self.point);
  self.sync_preferred_col();
}

fn void Buffer.move_left(&self, bool extend = false)
{
  self.prepare_move(extend);
  if (self.point == 0) return;
  self.point = self.text.prev_char_boundary(self.point);
  self.sync_preferred_col();
}

fn void Buffer.move_right(&self, bool extend = false)
{
  self.prepare_move(extend);
  if (self.point >= self.text.len()) return;
  self.point = self.text.next_char_boundary(self.point);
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

// target_col counts characters, matching preferred_col.
fn void Buffer.move_to_line_col(&self, sz target_line, sz target_col)
{
  sz max_line = self.text.line_count() - 1;
  if (target_line > max_line) target_line = max_line;

  sz line_start = self.text.line_to_byte(target_line);
  if (target_col == 0)
  {
    self.point = line_start;
    return;
  }
  sz line_end   = self.line_end_byte(target_line);
  sz start_char = self.text.char_index(line_start);
  sz max_col    = self.text.char_index(line_end) - start_char;

  self.point = target_col >= max_col ? line_end : self.text.char_to_byte(start_char + target_col);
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