module cub;
import std;

struct Buffer
{
  TextBuf text;
  String path;
  bool dirty;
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
}

fn void Buffer.append_char(&self, char c)
{
  self.text.append_char(c);
  self.dirty = true;
}

fn void Buffer.backspace(&self)
{
  sz n = self.text.len();
  if (n == 0) return;
  self.text.delete(n - 1, n);
  self.dirty = true;
}