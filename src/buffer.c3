module cub;
import std;

struct Buffer
{
  TextBuf text;
  String path;
  bool dirty;
  sz point;
  sz preferred_col;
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

  self.text.free();
  if (self.path.len > 0) free(self.path);

  self.text.append_bytes(bytes);
  self.path = path.copy(mem);
  self.dirty = false;
  self.point = 0;
  self.preferred_col = 0;
}

fn void? Buffer.save(&self)
{
  if (self.path.len == 0) return io::FILE_NOT_FOUND~;

  File f = file::open(self.path, "wb")!;
  defer (void)f.close();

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

fn void Buffer.insert_char(&self, char c)
{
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
  if (self.point == 0) return;
  self.text.delete(self.point - 1, self.point);
  self.point -= 1;
  self.dirty = true;
  self.sync_preferred_col();
}

fn void Buffer.delete_forward(&self)
{
  if (self.point >= self.text.len()) return;
  self.text.delete(self.point, self.point + 1);
  self.dirty = true;
  self.sync_preferred_col();
}

fn void Buffer.move_left(&self)
{
  if (self.point == 0) return;
  self.point -= 1;
  self.sync_preferred_col();
}

fn void Buffer.move_right(&self)
{
  if (self.point >= self.text.len()) return;
  self.point += 1;
  self.sync_preferred_col();
}

fn void Buffer.move_line_start(&self)
{
  LineCol lc = self.text.byte_to_line_col(self.point);
  self.point = self.text.line_to_byte(lc.line);
  self.preferred_col = 0;
}

fn void Buffer.move_line_end(&self)
{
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

fn void Buffer.move_up(&self, sz lines = 1)
{
  LineCol lc = self.text.byte_to_line_col(self.point);
  sz target  = lc.line > lines ? lc.line - lines : 0;
  self.move_to_line_col(target, self.preferred_col);
}

fn void Buffer.move_down(&self, sz lines = 1)
{
  LineCol lc  = self.text.byte_to_line_col(self.point);
  sz max_line = self.text.line_count() - 1;
  sz target   = lc.line + lines;
  if (target > max_line) target = max_line;
  self.move_to_line_col(target, self.preferred_col);
}