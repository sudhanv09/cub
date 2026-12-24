module cub;
import std;

// Inline text of one view: text drawn between the buffer's characters (type hints) or
// after a line's last character (messages). It is not in the buffer, so positions,
// selection, copying, search and columns know nothing of it.
//
// An AT item is drawn before the cluster at its pos and pushes the rest of the line right;
// the cursor and hit testing of that pos are at the character, after the inline text.
// Items at the end of a line are drawn after its last character. An END item follows the
// line that holds its pos, behind a gap; it takes no part in any measurement.
//
// A HIDE item is a range of the buffer that is not drawn and takes no width: clusters that
// start in it. An AT item inside shows in its place (a bullet for a "*"). Line breaks are
// never hidden. A position in it has the x of its start.
//
// An IMAGE item is a picture (image.c3) below the last row of the line that holds its pos;
// its height is part of that row's. A fold header shows none.
//
// A HANG item indents the rows of a wrapped line after its first one (AT text at the start of
// the line indents that). At most half a row, so that text always fits.
//
// render.c3 measures and draws; LineIter steps over the AT items, so drawing, cursor x,
// hit testing and wrapping agree.

struct InlineItem
{
  sz pos; // cluster start when set
  sz off; // text in InlineSet.text
  sz len;
  int face;
}

struct HideRange
{
  sz start;
  sz end;
}

struct ImageItem
{
  sz pos;
  int id;
}

struct HangItem
{
  sz start; // the line
  sz end;
  int cells;
}

struct InlineSet
{
  InlineItem[] items; // AT items [0, n_at), then END items; each part sorted by pos
  HideRange[] hides;  // sorted, neither touching nor overlapping
  ImageItem[] images; // sorted by pos
  HangItem[] hangs;   // sorted by start
  char[] text;
  sz n_at;
  ulong rev; // 0 when empty, else never the same for two contents (part of MeasureKey)
}

ulong g_inline_rev;

fn void InlineSet.free(&self)
{
  if (self.items.len > 0) free(self.items);
  if (self.hides.len > 0) free(self.hides);
  if (self.images.len > 0) free(self.images);
  if (self.hangs.len > 0) free(self.hangs);
  if (self.text.len > 0) free(self.text);
  *self = {};
}

fn InlineItem[] InlineSet.at_items(&self) @inline => self.items[:self.n_at];
fn InlineItem[] InlineSet.end_items(&self) @inline => self.items[self.n_at..];
fn String InlineSet.text_of(&self, InlineItem* item) @inline => (String)self.text[item.off:item.len];

// Index of the first item at or after pos.
fn sz first_inline_from(InlineItem[] items, sz pos)
{
  sz lo = 0;
  sz hi = items.len;
  while (lo < hi)
  {
    sz mid = lo + (hi - lo) / 2;
    if (items[mid].pos < pos)
    {
      lo = mid + 1;
    }
    else
    {
      hi = mid;
    }
  }
  return lo;
}

// The indentation in cells of a row that starts at pos: none when pos starts its line.
fn int InlineSet.hang_at(&self, sz pos)
{
  sz lo = 0;
  sz hi = self.hangs.len;
  while (lo < hi)
  {
    sz mid = lo + (hi - lo) / 2;
    if (self.hangs[mid].start < pos)
    {
      lo = mid + 1;
    }
    else
    {
      hi = mid;
    }
  }
  return lo > 0 && pos <= self.hangs[lo - 1].end ? self.hangs[lo - 1].cells : 0;
}

// Space above and below each picture.
fn int image_gap() @inline => scale_px(4, g_display_scale);

// The height the pictures of the line [from, to] take below it.
fn int InlineSet.below(&self, sz from, sz to)
{
  int height = 0;
  foreach (&item : self.images)
  {
    if (item.pos < from) continue;
    if (item.pos > to) break;
    Image* image = image_ready(item.id);
    if (image != null) height += image.h + 2 * image_gap();
  }
  return height;
}

// Index of the first hidden range that ends after pos.
fn sz first_hide_from(HideRange[] hides, sz pos)
{
  sz lo = 0;
  sz hi = hides.len;
  while (lo < hi)
  {
    sz mid = lo + (hi - lo) / 2;
    if (hides[mid].end <= pos)
    {
      lo = mid + 1;
    }
    else
    {
      hi = mid;
    }
  }
  return lo;
}

// Copies s to out with line breaks and control characters as one space each (CR LF is one
// break). Returns the bytes written, at most s.len.
fn sz copy_inline_text(String s, char[] out)
{
  sz n = 0;
  sz i = 0;
  while (i < s.len)
  {
    sz used;
    uint cp = utf8_unit((char[])s[i..], &used);
    if (cp == '\r' && i + 1 < s.len && s[i + 1] == '\n')
    {
      i += 1;
      continue;
    }
    if (cp < 0x20 || (cp >= 0x7F && cp <= 0x9F) || cp == 0x2028 || cp == 0x2029)
    {
      out[n++] = ' ';
    }
    else
    {
      for (sz k = 0; k < used; k++) out[n++] = s[i + k];
    }
    i += used;
  }
  return n;
}

// Replaces the set with copies of `items` (sorted by pos) for the text of `buf`. On error
// the previous set is kept. Empty texts are dropped.
fn int InlineSet.set(&self, TextBuf* buf, CubInline* items, int count)
{
  if (count < 0 || (count > 0 && items == null)) return CUB_E_INVALID;
  sz len = buf.len();
  sz n_at = 0;
  sz n = 0;
  sz n_hide = 0;
  sz n_image = 0;
  sz n_hang = 0;
  sz bytes = 0;
  long prev = 0;
  long hidden_to = -1;
  for (int i = 0; i < count; i++)
  {
    CubInline* c = &items[i];
    if (c.pos < 0 || c.pos > (long)len) return CUB_E_RANGE;
    if (c.pos < prev) return CUB_E_INVALID;
    prev = c.pos;
    if (c.kind == CUB_INLINE_IMAGE)
    {
      n_image++;
      continue;
    }
    if (c.kind == CUB_INLINE_HANG)
    {
      if (c.len < 0 || c.face < 0) return CUB_E_INVALID;
      if (c.len > (long)len - c.pos) return CUB_E_RANGE;
      n_hang++;
      continue;
    }
    if (c.kind == CUB_INLINE_HIDE)
    {
      if (c.len < 0) return CUB_E_INVALID;
      if (c.len > (long)len - c.pos) return CUB_E_RANGE;
      if (c.len == 0) continue;
      if (c.pos > hidden_to) n_hide++;
      if (c.pos + c.len > hidden_to) hidden_to = c.pos + c.len;
      continue;
    }
    if (c.face < 0 || c.face >= MAX_FACES || (c.kind != CUB_INLINE_AT && c.kind != CUB_INLINE_END)
      || !valid_text(c.text, c.len))
    {
      return CUB_E_INVALID;
    }
    if (c.len == 0) continue;
    n++;
    bytes += (sz)c.len;
    if (c.kind == CUB_INLINE_AT) n_at++;
  }

  self.free();
  if (n == 0 && n_hide == 0 && n_image == 0 && n_hang == 0) return CUB_OK;
  if (n > 0)
  {
    self.items = mem::new_array(InlineItem, n);
    self.text = mem::new_array(char, bytes);
  }
  if (n_hide > 0) self.hides = mem::new_array(HideRange, n_hide);
  if (n_image > 0) self.images = mem::new_array(ImageItem, n_image);
  if (n_hang > 0) self.hangs = mem::new_array(HangItem, n_hang);
  self.n_at = n_at;
  sz at = 0;
  sz end = n_at;
  sz off = 0;
  sz hide = 0;
  sz image = 0;
  sz hang = 0;
  for (int i = 0; i < count; i++)
  {
    CubInline* c = &items[i];
    if (c.kind == CUB_INLINE_IMAGE)
    {
      self.images[image++] = { .pos = (sz)c.pos, .id = c.face };
      continue;
    }
    if (c.kind == CUB_INLINE_HANG)
    {
      self.hangs[hang++] = { .start = (sz)c.pos, .end = (sz)(c.pos + c.len), .cells = c.face };
      continue;
    }
    if (c.len == 0) continue;
    if (c.kind == CUB_INLINE_HIDE)
    {
      sz from = (sz)c.pos;
      sz to = (sz)(c.pos + c.len);
      if (hide > 0 && from <= self.hides[hide - 1].end)
      {
        if (to > self.hides[hide - 1].end) self.hides[hide - 1].end = to;
      }
      else
      {
        self.hides[hide++] = { .start = from, .end = to };
      }
      continue;
    }
    sz written = copy_inline_text((String)c.text[:c.len], self.text[off..]);
    sz slot = c.kind == CUB_INLINE_AT ? at++ : end++;
    self.items[slot] = { .pos = buf.cluster_start((sz)c.pos), .off = off, .len = written, .face = c.face };
    off += written;
  }
  self.rev = ++g_inline_rev;
  return CUB_OK;
}
