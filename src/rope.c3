module cub;
import std;

const sz MAX_LEAF_BYTES = 1024;
const sz MAX_CHILDREN   = 16;
const sz MIN_CHILDREN   = MAX_CHILDREN / 2;

struct TextSummary
{
  sz bytes;
  sz lines;
  sz chars; // UTF-8 lead (non-continuation) bytes
}

struct LineCol
{
  sz line;
  sz col;
}

enum NodeKind : char
{
  LEAF,
  INTERNAL
}

struct Node
{
  NodeKind kind;
  TextSummary summary;
  sz len;
}

struct LeafNode
{
  inline Node header;
  char[MAX_LEAF_BYTES] data;
}

struct InternalNode
{
  inline Node header;
  Node*[MAX_CHILDREN] children;
}

struct TextBuf
{
  Node* root;
  ulong edits;      // incremented by every mutation
  sz last_edit_pos; // start byte of the most recent mutation (0 for load)
  bool crlf;        // the text's '\n' are "\r\n" in its file
  void* ts;         // optional TsBuf* (src/treesit.c3); null when no tree is attached
  Watch* watches;   // records of edits (cub_watch_*); null when nobody watches
}

// A watcher's record stops at these; past either it is dropped and the whole text is due.
const sz WATCH_MAX_CHANGES = 1024;
const sz WATCH_MAX_BYTES   = 1 << 20; // inserted text

// The edits of one buffer since the last take, in the order made. Each watcher has its own.
struct Watch
{
  Watch* next;
  long id;
  bool utf8;       // characters count UTF-8 bytes, else UTF-16 units
  bool lost;       // the record was dropped
  sz join_at;      // end of the last inserted text, where a single letter extends it; else -1
  List{CubChange} changes;
  List{char} text; // inserted bytes of `changes`
  List{CubChange} taken;
  List{char} taken_text;
}

fn LeafNode* as_leaf(Node* n) @inline => (LeafNode*)n;
fn InternalNode* as_internal(Node* n) @inline => (InternalNode*)n;

fn TextSummary summary_of(char[] chars)
{
  TextSummary sum;
  sum.bytes = chars.len;
  foreach (val : chars)
  {
    if (val == '\n') sum.lines += 1;
    if (!is_utf8_cont(val)) sum.chars += 1;
  }
  return sum;
}

// Per-byte '\n' mask of 8 bytes: bit 7 set exactly in the bytes equal to '\n'.
fn ulong newline_mask(char* p) @inline
{
  ulong w;
  mem::copy(&w, p, 8);
  ulong x = w ^ 0x0A0A0A0A0A0A0A0A;
  return ~(((x & 0x7F7F7F7F7F7F7F7F) + 0x7F7F7F7F7F7F7F7F) | x) & 0x8080808080808080;
}

fn sz count_newlines_slice(char[] chars)
{
  sz count = 0;
  sz i     = 0;
  for (; i + 8 <= chars.len; i += 8) count += (sz)newline_mask(&chars[i]).popcount();
  for (; i < chars.len; i++)
  {
    if (chars[i] == '\n') count += 1;
  }
  return count;
}

fn Node* new_internal()
{
  InternalNode* n = mem::new(InternalNode);
  n.kind = INTERNAL;
  return (Node*)n;
}

fn Node* new_leaf()
{
  LeafNode* n = mem::new(LeafNode);
  n.kind = LEAF;
  return (Node*)n;
}

fn void Node.recompute(&self)
{
  if (self.kind == LEAF)
  {
    LeafNode* leaf = as_leaf(self);
    self.summary = summary_of(leaf.data[:leaf.len]);
    return;
  }

  InternalNode* inner = as_internal(self);
  TextSummary sum     = {};
  for (sz i = 0; i < inner.len; i++)
  {
    sum.bytes += inner.children[i].summary.bytes;
    sum.lines += inner.children[i].summary.lines;
    sum.chars += inner.children[i].summary.chars;
  }
  self.summary = sum;
}

fn Node* insert_node(Node* node, sz offset, char[] chars)
{
  if (node.kind == LEAF)
  {
    LeafNode* leaf = as_leaf(node);
    if (leaf.len + chars.len <= MAX_LEAF_BYTES)
    {
      for (sz i = leaf.len; i > offset; i--)
      {
        leaf.data[i + chars.len - 1] = leaf.data[i - 1];
      }
      mem::copy(&leaf.data[offset], chars.ptr, chars.len);
      leaf.len += chars.len;
      leaf.summary.bytes += chars.len;
      leaf.summary.lines += count_newlines_slice(chars);
      leaf.summary.chars += count_chars_slice(chars);
      return null;
    }

    // Leaf overflows: combine into a temp buffer and split in half.
    char[MAX_LEAF_BYTES* 2] tmp;
    sz tail_len = leaf.len - offset;
    sz total    = leaf.len + chars.len;

    if (offset > 0) mem::copy(&tmp[0], &leaf.data[0], offset);
    mem::copy(&tmp[offset], chars.ptr, chars.len);
    if (tail_len > 0) mem::copy(&tmp[offset + chars.len], &leaf.data[offset], tail_len);

    sz mid       = total / 2;
    sz right_len = total - mid;

    mem::copy(&leaf.data[0], &tmp[0], mid);
    leaf.len = mid;
    node.recompute();

    LeafNode* right = as_leaf(new_leaf());
    mem::copy(&right.data[0], &tmp[mid], right_len);
    right.len = right_len;
    right.header.recompute();
    return (Node*)right;
  }

  InternalNode* inner = as_internal(node);
  sz i                = 0;
  while (i + 1 < inner.len && offset >= inner.children[i].summary.bytes)
  {
    offset -= inner.children[i].summary.bytes;
    i += 1;
  }

  Node* right = insert_node(inner.children[i], offset, chars);
  if (right == null)
  {
    node.recompute();
    return null;
  }

  sz insert_idx = i + 1;
  if (inner.len < MAX_CHILDREN)
  {
    for (sz j = inner.len; j > insert_idx; j--)
    {
      inner.children[j] = inner.children[j - 1];
    }
    inner.children[insert_idx] = right;
    inner.len += 1;
    node.recompute();
    return null;
  }

  // Internal node overflows: combine children + right and split in half.
  Node*[MAX_CHILDREN + 1] tmp;
  sz total = inner.len + 1;
  for (sz j = 0; j < insert_idx; j++)
  {
    tmp[j] = inner.children[j];
  }
  tmp[insert_idx] = right;
  for (sz j = insert_idx; j < inner.len; j++)
  {
    tmp[j + 1] = inner.children[j];
  }

  sz mid       = total / 2;
  sz right_len = total - mid;

  for (sz j = 0; j < mid; j++)
  {
    inner.children[j] = tmp[j];
  }
  inner.len = mid;
  node.recompute();

  InternalNode* split_right = as_internal(new_internal());
  for (sz j = 0; j < right_len; j++)
  {
    split_right.children[j] = tmp[mid + j];
  }
  split_right.len = right_len;
  split_right.header.recompute();
  return (Node*)split_right;
}

fn void Node.free_recursive(&self)
{
  if (self.kind == INTERNAL)
  {
    InternalNode* inner = as_internal(self);
    for (sz i = 0; i < inner.len; i++)
    {
      inner.children[i].free_recursive();
    }
  }
  free(self);
}

fn void TextBuf.free(&self)
{
  if (self.root != null)
  {
    self.root.free_recursive();
    self.root = null;
  }
}

fn void TextBuf.load_bytes(&self, char[] bytes)
{
  self.edits += 1;
  self.last_edit_pos = 0;
  if (self.ts != null) ts_on_reload(self);
  for (Watch* w = self.watches; w != null; w = w.next) w.drop();
  self.free();
  if (bytes.len == 0) return;

  sz leaf_count = (bytes.len + MAX_LEAF_BYTES - 1) / MAX_LEAF_BYTES;
  Node*[] level = mem::new_array(Node*, leaf_count);
  defer free(level);

  for (sz i = 0; i < leaf_count; i++)
  {
    sz start = i * MAX_LEAF_BYTES;
    sz n     = bytes.len - start;
    if (n > MAX_LEAF_BYTES) n = MAX_LEAF_BYTES;

    LeafNode* leaf = as_leaf(new_leaf());
    mem::copy(&leaf.data[0], &bytes[start], n);
    leaf.len = n;
    leaf.summary = summary_of(leaf.data[:n]);
    level[i] = (Node*)leaf;
  }

  sz count = leaf_count;
  while (count > 1)
  {
    sz write = 0;
    sz i     = 0;
    while (i < count)
    {
      sz rem  = count - i;
      sz take = rem > MAX_CHILDREN ? MAX_CHILDREN : rem;
      // Avoid leaving a trailing 1-child internal node.
      if (rem == MAX_CHILDREN + 1) take = MAX_CHILDREN - 1;

      InternalNode* inner = as_internal(new_internal());
      TextSummary sum     = {};
      for (sz j = 0; j < take; j++)
      {
        Node* child = level[i + j];
        inner.children[j] = child;
        sum.bytes += child.summary.bytes;
        sum.lines += child.summary.lines;
        sum.chars += child.summary.chars;
      }
      inner.len = take;
      inner.summary = sum;
      level[write] = (Node*)inner;
      write += 1;
      i += take;
    }
    count = write;
  }

  self.root = level[0];
}

fn sz TextBuf.len(&self)
{
  if (self.root == null) return 0;
  return self.root.summary.bytes;
}

fn sz TextBuf.line_count(&self)
{
  if (self.root == null) return 1;
  return self.root.summary.lines + 1;
}

fn sz TextBuf.line_to_byte(&self, sz target_line)
{
  if (target_line == 0 || self.root == null) return 0;

  Node* cur    = self.root;
  sz remaining = target_line;
  sz byte_acc  = 0;

  while (cur.kind == INTERNAL)
  {
    InternalNode* inner = as_internal(cur);
    bool found          = false;
    for (sz i = 0; i < inner.len; i++)
    {
      Node* child = inner.children[i];
      if (child.summary.lines >= remaining)
      {
        cur = child;
        found = true;
        break;
      }
      remaining -= child.summary.lines;
      byte_acc += child.summary.bytes;
    }
    if (!found) return self.root.summary.bytes;
  }

  LeafNode* leaf = as_leaf(cur);
  sz i           = 0;
  // Skip whole 8-byte words that cannot contain the target newline.
  for (; i + 8 <= leaf.len; i += 8)
  {
    sz c = (sz)newline_mask(&leaf.data[i]).popcount();
    if (c >= remaining) break;
    remaining -= c;
  }
  for (; i < leaf.len; i++)
  {
    if (leaf.data[i] == '\n')
    {
      remaining -= 1;
      if (remaining == 0) return byte_acc + i + 1;
    }
  }
  return self.root.summary.bytes;
}

struct LeafPos
{
  LeafNode* leaf;
  sz offset;
  sz lines_before;
  sz chars_before;
}

fn LeafPos TextBuf.leaf_at_byte(&self, sz byte_pos)
{
  Node* cur   = self.root;
  sz offset   = byte_pos;
  sz lines    = 0;
  sz chars    = 0;
  while (cur.kind == INTERNAL)
  {
    InternalNode* inner = as_internal(cur);
    sz i                = 0;
    while (i + 1 < inner.len && offset >= inner.children[i].summary.bytes)
    {
      offset -= inner.children[i].summary.bytes;
      lines += inner.children[i].summary.lines;
      chars += inner.children[i].summary.chars;
      i += 1;
    }
    cur = inner.children[i];
  }
  return { .leaf = as_leaf(cur), .offset = offset, .lines_before = lines, .chars_before = chars };
}

// Line of byte_pos (0-based): one descent, no column work.
fn sz TextBuf.byte_to_line(&self, sz byte_pos)
{
  if (self.root == null) return 0;
  if (byte_pos > self.root.summary.bytes) byte_pos = self.root.summary.bytes;
  LeafPos lp = self.leaf_at_byte(byte_pos);
  return lp.lines_before + count_newlines_slice(lp.leaf.data[:lp.offset]);
}

fn LineCol TextBuf.byte_to_line_col(&self, sz byte_pos)
{
  if (self.root == null) return {};
  if (byte_pos > self.root.summary.bytes) byte_pos = self.root.summary.bytes;
  LeafPos lp  = self.leaf_at_byte(byte_pos);
  sz line_acc = lp.lines_before + count_newlines_slice(lp.leaf.data[:lp.offset]);
  sz line_start = self.line_to_byte(line_acc);
  return { .line = line_acc, .col = byte_pos - line_start };
}

// Number of characters (UTF-8 lead bytes) before byte_pos.
fn sz TextBuf.char_index(&self, sz byte_pos)
{
  if (self.root == null) return 0;
  if (byte_pos >= self.root.summary.bytes) return self.root.summary.chars;
  LeafPos lp = self.leaf_at_byte(byte_pos);
  return lp.chars_before + count_chars_slice(lp.leaf.data[:lp.offset]);
}

// Byte offset of the lead byte of character char_idx; the text length past the last character.
fn sz TextBuf.char_to_byte(&self, sz char_idx)
{
  if (self.root == null || char_idx >= self.root.summary.chars) return self.len();

  Node* cur    = self.root;
  sz remaining = char_idx;
  sz byte_acc  = 0;
  while (cur.kind == INTERNAL)
  {
    InternalNode* inner = as_internal(cur);
    sz i                = 0;
    while (i + 1 < inner.len && remaining >= inner.children[i].summary.chars)
    {
      remaining -= inner.children[i].summary.chars;
      byte_acc += inner.children[i].summary.bytes;
      i += 1;
    }
    cur = inner.children[i];
  }

  LeafNode* leaf = as_leaf(cur);
  for (sz i = 0; i < leaf.len; i++)
  {
    if (is_utf8_cont(leaf.data[i])) continue;
    if (remaining == 0) return byte_acc + i;
    remaining -= 1;
  }
  unreachable("char summary out of sync with leaf contents");
}

// Copies up to out.len bytes starting at byte_pos; returns how many were copied.
fn sz TextBuf.read(&self, sz byte_pos, char[] out)
{
  sz got       = 0;
  ChunkIter it = self.iter_from(byte_pos);
  while (got < out.len)
  {
    char[] chunk = it.next();
    if (chunk.len == 0) break;
    sz take = out.len - got < chunk.len ? out.len - got : chunk.len;
    mem::copy(&out[got], chunk.ptr, take);
    got += take;
  }
  return got;
}

// Start of the UTF-8 unit containing byte `pos` (pos < len): a position at a unit
// boundary is returned as is; one inside a valid sequence gives its lead byte.
// Malformed bytes are one unit each, so a stray continuation starts its own unit.
fn sz TextBuf.unit_start(&self, sz pos)
{
  sz len = self.len();
  if (pos >= len) return len;
  char[8] win;
  sz lo = pos > 3 ? pos - 3 : 0;
  sz hi = pos + 4 < len ? pos + 4 : len;
  self.read(lo, win[:hi - lo]);
  sz idx = pos - lo;
  if (!is_utf8_cont(win[idx])) return pos;
  for (sz k = 1; k <= 3 && k <= idx; k++)
  {
    char lb = win[idx - k];
    if (is_utf8_cont(lb)) continue;
    sz n = utf8_seq_len(lb);
    if (n > k && idx - k + n <= hi - lo)
    {
      uint cp;
      if (utf8_decode_seq(win[idx - k:n], &cp)) return lo + idx - k;
    }
    return pos;
  }
  return pos;
}

// Decodes the unit starting at `start` (start < len): codepoint and bytes consumed.
fn sz TextBuf.decode_at(&self, sz start, uint* cp)
{
  char[4] buf;
  sz got = self.read(start, buf[..]);
  assert(got > 0);
  sz n = utf8_seq_len(buf[0]);
  if (n > got) n = got;
  sz used;
  *cp = utf8_unit(buf[:n], &used);
  return used;
}

// Start and codepoint of the unit ending at `before` (before > 0, a unit boundary).
fn sz TextBuf.prev_cp(&self, sz before, uint* cp)
{
  char[8] win;
  sz lo = before > 4 ? before - 4 : 0;
  sz got = before - lo;
  self.read(lo, win[:got]);
  sz j = got - 1;
  while (j > 0 && is_utf8_cont(win[j])) j -= 1;
  if (!is_utf8_cont(win[j]))
  {
    sz n = utf8_seq_len(win[j]);
    if (n == got - j)
    {
      uint c;
      if (utf8_decode_seq(win[j:got - j], &c))
      {
        *cp = c;
        return lo + j;
      }
    }
  }
  *cp = REPLACEMENT_CHAR;
  return before - 1;
}

// Whether a cluster boundary falls before the unit at `pos` (a codepoint boundary
// in 0..len). Mirrors GB3..GB13, looking back only into the run the rules need.
fn bool TextBuf.cluster_break_at(&self, sz pos)
{
  uint cur_cp;
  (void)self.decode_at(pos, &cur_cp);
  uint prev_cp;
  sz prev_start = self.prev_cp(pos, &prev_cp);
  if (prev_cp < 0x80 && cur_cp < 0x80) return !(prev_cp == '\r' && cur_cp == '\n');

  ushort pp = gb_props(prev_cp);
  ushort cp = gb_props(cur_cp);
  ushort a = gb_class(pp);
  ushort b = gb_class(cp);
  if (a == GB_CR && b == GB_LF) return false;
  if (a == GB_CONTROL || a == GB_CR || a == GB_LF) return true;
  if (b == GB_CONTROL || b == GB_CR || b == GB_LF) return true;
  if (a == GB_L && (b == GB_L || b == GB_V || b == GB_LV || b == GB_LVT)) return false;
  if ((a == GB_LV || a == GB_V) && (b == GB_V || b == GB_T)) return false;
  if ((a == GB_LVT || a == GB_T) && b == GB_T) return false;
  if (b == GB_EXTEND || b == GB_ZWJ) return false;
  if (b == GB_SPACING_MARK) return false;
  if (a == GB_PREPEND) return false;

  // GB9c: Consonant [Extend|Linker]* Linker [Extend|Linker]* x Consonant
  if (gb_incb(cp) == GB_INCB_CONSONANT)
  {
    ushort ic = gb_incb(pp);
    if (ic == GB_INCB_LINKER || ic == GB_INCB_EXTEND)
    {
      bool saw_linker = ic == GB_INCB_LINKER;
      sz at = prev_start;
      while (at > 0)
      {
        uint q;
        sz qs = self.prev_cp(at, &q);
        ushort qic = gb_incb(gb_props(q));
        if (qic == GB_INCB_LINKER)
        {
          saw_linker = true;
          at = qs;
          continue;
        }
        if (qic == GB_INCB_EXTEND)
        {
          at = qs;
          continue;
        }
        if (qic == GB_INCB_CONSONANT && saw_linker) return false;
        break;
      }
    }
  }

  // GB11: ExtPict Extend* ZWJ x ExtPict
  if (a == GB_ZWJ && gb_ext_pict(cp))
  {
    sz at = prev_start;
    while (at > 0)
    {
      uint q;
      sz qs = self.prev_cp(at, &q);
      ushort qp = gb_props(q);
      if (gb_class(qp) == GB_EXTEND)
      {
        at = qs;
        continue;
      }
      if (gb_ext_pict(qp)) return false;
      break;
    }
  }

  // GB12, GB13: (RI RI)* RI x RI
  if (a == GB_RI && b == GB_RI)
  {
    sz count = 1;
    sz at = prev_start;
    while (at > 0)
    {
      uint q;
      sz qs = self.prev_cp(at, &q);
      if (gb_class(gb_props(q)) != GB_RI) break;
      count += 1;
      at = qs;
    }
    return (count & 1) == 0;
  }
  return true;
}

// Start of the cluster containing byte `pos` (pos itself when it is a boundary).
fn sz TextBuf.cluster_start(&self, sz pos)
{
  sz len = self.len();
  if (pos >= len) return len;
  sz b = self.unit_start(pos);
  while (b > 0 && !self.cluster_break_at(b)) b = self.unit_start(b - 1);
  return b;
}

// Whether `pos` is a grapheme cluster boundary.
fn bool TextBuf.is_cluster_boundary(&self, sz pos)
{
  sz len = self.len();
  if (pos > len) return false;
  if (pos == 0 || pos == len) return true;
  return self.cluster_start(pos) == pos;
}

// Start of the cluster holding the character before `byte_pos`: the previous
// character (`C-b`, Backspace, `C-d` at the end) steps over one cluster.
fn sz TextBuf.prev_char_boundary(&self, sz byte_pos)
{
  if (byte_pos == 0) return 0;
  sz len = self.len();
  if (byte_pos > len) byte_pos = len;
  // ASCII fast path: the byte before is its own cluster unless it is LF of CR LF
  // or it follows a non-ASCII byte (which might be Prepend joining into it).
  char[8] win;
  sz lo = byte_pos > win.len ? byte_pos - win.len : 0;
  self.read(lo, win[:byte_pos - lo]);
  sz last = byte_pos - 1 - lo;
  if (((uint)win[last] & 0x80) == 0)
  {
    if (win[last] == '\n' && last > 0 && win[last - 1] == '\r') return byte_pos - 2;
    if (last == 0 || ((uint)win[last - 1] & 0x80) == 0) return byte_pos - 1;
  }
  return self.cluster_start(byte_pos - 1);
}

// End of the cluster at or containing `byte_pos` (the next character boundary).
fn sz TextBuf.next_char_boundary(&self, sz byte_pos)
{
  sz len = self.len();
  if (byte_pos >= len) return len;
  // ASCII fast path: an ASCII byte followed by ASCII (or at the end) ends its
  // cluster; CR LF is one cluster and every other control stands alone.
  char[4] win;
  sz got = self.read(byte_pos, win[..]);
  if ((win[0] & 0x80) == 0)
  {
    if (win[0] == '\r' && got > 1 && win[1] == '\n') return byte_pos + 2;
    if (got == 1 || (win[1] & 0x80) == 0) return byte_pos + 1;
  }
  sz cs = self.cluster_start(byte_pos);
  ClusterIter it = self.clusters_from(cs);
  Cluster cl;
  if (!it.next(&cl)) return len;
  return cl.start + cl.len;
}

// Number of clusters starting in [start, end).
fn sz TextBuf.cluster_count(&self, sz start, sz end)
{
  sz len = self.len();
  if (start > len) start = len;
  if (end > len) end = len;
  if (end <= start) return 0;
  sz cs = self.cluster_start(start);
  ClusterIter it = self.clusters_from(cs);
  Cluster cl;
  sz count = 0;
  while (it.next(&cl))
  {
    if (cl.start >= end) break;
    if (cl.start >= start) count += 1;
  }
  return count;
}

// Display column (0-based) of `pos` on the line starting at `line_start`: a tab
// advances to the next multiple of tab_width, a cluster takes its cell width
// (0, 1 or 2; C0 controls and DEL take the two cells of "^X"). ASCII runs are
// scanned a byte at a time without touching the Unicode tables.
fn sz TextBuf.display_column(&self, sz line_start, sz pos, sz tab_width)
{
  sz tw = tab_width > 0 ? tab_width : 1;
  if (pos <= line_start) return 0;
  // A position inside a cluster reports the column of the cluster's start.
  pos = self.cluster_start(pos);
  if (pos <= line_start) return 0;
  sz col = 0;
  sz cur = line_start;
  ChunkIter chunks = self.iter_from(line_start);
  char[] c = chunks.next();
  sz i = 0;
  while (cur < pos)
  {
    while (i >= c.len)
    {
      c = chunks.next();
      i = 0;
      if (c.len == 0) return col;
    }
    char b = c[i];
    if (b < 0x80)
    {
      if (b == '\t')
      {
        col += tw - col % tw;
      }
      else if (b != '\r' && b != '\n')
      {
        col += (b < 0x20 || b == 0x7F) ? 2 : 1;
      }
      cur += 1;
      i += 1;
      continue;
    }
    // Non-ASCII: clusters within the chunk are scanned in place; one reaching
    // the chunk end uses the cross-chunk iterator.
    sz adv = 0;
    sz cells = 0;
    if (c.len - i >= 4)
    {
      sz j = i;
      uint cp;
      int n;
      bool single;
      next_cluster_slice(c, &j, &cp, &n, &single);
      // The cluster is trusted only when every codepoint it scanned was complete
      // in this chunk and the codepoint after it is complete too: a truncated
      // lead near the chunk end could continue in the next chunk and join.
      if (j < c.len && c.len - j >= 3 && slice_has_codepoint(c, j))
      {
        adv = j - i;
        cells = (sz)n;
      }
    }
    if (adv == 0)
    {
      ClusterIter ci = self.clusters_from(cur);
      Cluster cl;
      if (!ci.next(&cl)) return col;
      adv = cl.len;
      cells = (sz)cl.cells;
    }
    if (cur + adv > pos) return col;
    col += cells;
    cur += adv;
    if (i + adv <= c.len)
    {
      i += adv;
    }
    else
    {
      chunks = self.iter_from(cur);
      c = chunks.next();
      i = 0;
    }
  }
  return col;
}

// Byte position in `line` at column `col` (0-based): the start of the cluster
// covering that column, or the end of the line when the line is shorter.
fn sz TextBuf.pos_at_column(&self, sz line, sz col, sz tab_width)
{
  sz start = self.line_to_byte(line);
  sz finish = line + 1 < self.line_count() ? self.cluster_start(self.line_to_byte(line + 1) - 1) : self.len();
  sz tw = tab_width > 0 ? tab_width : 1;
  sz at = 0;
  sz pos = start;
  ClusterIter it = self.clusters_from(start);
  Cluster cl;
  while (it.next(&cl))
  {
    if (cl.start >= finish) break;
    // A CRLF cluster whose '\n' lies at finish starts before the line end; never
    // return the byte between '\r' and '\n'.
    if (cl.cp == '\r' && cl.start + cl.len > finish) return cl.start;
    if (cl.cp == '\n' || cl.cp == '\r') continue;
    sz end = cl.start + cl.len;
    if (end > finish) end = finish;
    sz w = cl.cp == '\t' ? tw - at % tw : (sz)cl.cells;
    if (w == 0)
    {
      if (at == col) return cl.start;
      pos = end;
      continue;
    }
    if (at + w > col) return cl.start;
    at += w;
    pos = end;
    if (at >= col) return pos;
  }
  return finish > pos ? finish : pos;
}

fn void TextBuf.insert_bytes(&self, sz byte_pos, char[] text)
{
  if (text.len == 0) return;
  if (self.root == null) self.root = new_leaf();
  if (byte_pos > self.root.summary.bytes) byte_pos = self.root.summary.bytes;
  if (self.ts != null) ts_on_insert(self, byte_pos, text);
  if (self.watches != null) self.record(byte_pos, byte_pos, text);
  self.edits += 1;
  self.last_edit_pos = byte_pos;

  sz pos = 0;
  while (pos < text.len)
  {
    sz n = text.len - pos;
    if (n > MAX_LEAF_BYTES) n = MAX_LEAF_BYTES;

    Node* right = insert_node(self.root, byte_pos, text[pos:n]);
    if (right != null)
    {
      InternalNode* new_root = as_internal(new_internal());
      new_root.children[0] = self.root;
      new_root.children[1] = right;
      new_root.len = 2;
      new_root.header.recompute();
      self.root = (Node*)new_root;
    }
    pos += n;
    byte_pos += n;
  }
}

fn void TextBuf.insert(&self, sz byte_pos, String text)
{
  self.insert_bytes(byte_pos, text);
}

fn void TextBuf.insert_char(&self, sz byte_pos, char c)
{
  char[1] buf = { c };
  self.insert_bytes(byte_pos, buf[:1]);
}

fn void TextBuf.append_bytes(&self, char[] text)
{
  self.insert_bytes(self.len(), text);
}

fn void TextBuf.append(&self, String text)
{
  self.insert_bytes(self.len(), text);
}

fn void TextBuf.append_char(&self, char c)
{
  char[1] buf = { c };
  self.insert_bytes(self.len(), buf[:1]);
}

fn bool try_merge_nodes(Node* left, Node* right)
{
  if (left.kind != right.kind) return false;
  if (left.kind == LEAF)
  {
    LeafNode* a = as_leaf(left);
    LeafNode* b = as_leaf(right);
    if (a.len + b.len > MAX_LEAF_BYTES) return false;
    mem::copy(&a.data[a.len], &b.data[0], b.len);
    a.len += b.len;
    a.summary.bytes += b.summary.bytes;
    a.summary.lines += b.summary.lines;
    a.summary.chars += b.summary.chars;
    return true;
  }

  InternalNode* a = as_internal(left);
  InternalNode* b = as_internal(right);
  if (a.len + b.len > MAX_CHILDREN) return false;
  for (sz i = 0; i < b.len; i++)
  {
    a.children[a.len + i] = b.children[i];
  }
  a.len += b.len;
  a.summary.bytes += b.summary.bytes;
  a.summary.lines += b.summary.lines;
  a.summary.chars += b.summary.chars;
  return true;
}

fn void rebalance_children(InternalNode* inner)
{
  if (inner.len < 2 || inner.children[0].kind != INTERNAL) return;
  sz i = 0;
  while (i < inner.len && inner.len >= 2)
  {
    InternalNode* child = as_internal(inner.children[i]);
    if (child.len >= MIN_CHILDREN)
    {
      i += 1;
      continue;
    }
    sz li = i > 0 ? i - 1 : 0;
    InternalNode* left  = as_internal(inner.children[li]);
    InternalNode* right = as_internal(inner.children[li + 1]);
    bool left_was_one   = left.len == 1;
    bool right_was_one  = right.len == 1;
    sz total = left.len + right.len;
    if (total <= MAX_CHILDREN)
    {
      for (sz k = 0; k < right.len; k++)
      {
        left.children[left.len + k] = right.children[k];
      }
      left.len = total;
      left.header.recompute();
      free(right);
      for (sz k = li + 1; k + 1 < inner.len; k++)
      {
        inner.children[k] = inner.children[k + 1];
      }
      inner.len -= 1;
      if (left_was_one || right_was_one) rebalance_children(left);
      i = li;
    }
    else
    {
      Node*[MAX_CHILDREN * 2] tmp;
      for (sz k = 0; k < left.len; k++) tmp[k] = left.children[k];
      for (sz k = 0; k < right.len; k++) tmp[left.len + k] = right.children[k];
      sz mid = total / 2;
      for (sz k = 0; k < mid; k++) left.children[k] = tmp[k];
      left.len = mid;
      left.header.recompute();
      for (sz k = 0; k < total - mid; k++) right.children[k] = tmp[mid + k];
      right.len = total - mid;
      right.header.recompute();
      if (left_was_one) rebalance_children(left);
      if (right_was_one) rebalance_children(right);
      i = li + 2;
    }
  }
}

fn void delete_node(Node* node, sz start, sz end)
{
  if (node.kind == LEAF)
  {
    LeafNode* leaf   = as_leaf(node);
    sz removed_len   = end - start;
    sz removed_lines = count_newlines_slice(leaf.data[start:removed_len]);
    sz removed_chars = count_chars_slice(leaf.data[start:removed_len]);
    sz tail_len      = leaf.len - end;
    for (sz i = 0; i < tail_len; i++)
    {
      leaf.data[start + i] = leaf.data[end + i];
    }
    leaf.len -= removed_len;
    leaf.summary.bytes -= removed_len;
    leaf.summary.lines -= removed_lines;
    leaf.summary.chars -= removed_chars;
    return;
  }

  InternalNode* inner = as_internal(node);
  sz cursor           = 0;
  sz write            = 0;
  for (sz i = 0; i < inner.len; i++)
  {
    Node* child    = inner.children[i];
    sz child_len   = child.summary.bytes;
    sz child_start = cursor;
    sz child_end   = cursor + child_len;
    cursor = child_end;

    if (child_end > start && child_start < end)
    {
      sz rel_start = start > child_start ? start - child_start : 0;
      sz rel_end   = end < child_end ? end - child_start : child_len;
      delete_node(child, rel_start, rel_end);
    }

    if (child.summary.bytes == 0)
    {
      child.free_recursive();
    }
    else
    {
      inner.children[write] = child;
      write += 1;
    }
  }
  inner.len = write;

  // Merge adjacent sparse siblings so deletes don't leave bloated trees behind.
  sz merged = 0;
  for (sz i = 0; i < inner.len; i++)
  {
    if (merged > 0)
    {
      bool was_one = inner.children[merged - 1].kind == INTERNAL
        && (inner.children[merged - 1].len == 1 || inner.children[i].len == 1);
      if (try_merge_nodes(inner.children[merged - 1], inner.children[i]))
      {
        free(inner.children[i]);
        if (was_one) rebalance_children(as_internal(inner.children[merged - 1]));
        continue;
      }
    }
    inner.children[merged] = inner.children[i];
    merged += 1;
  }
  inner.len = merged;
  rebalance_children(inner);
  node.recompute();
}

fn void TextBuf.delete(&self, sz start, sz end)
{
  if (self.root == null) return;
  if (end > self.root.summary.bytes) end = self.root.summary.bytes;
  if (start >= end) return;
  if (self.ts != null) ts_on_delete(self, start, end);
  if (self.watches != null) self.record(start, end, {});
  self.edits += 1;
  self.last_edit_pos = start;

  delete_node(self.root, start, end);

  while (self.root.kind == INTERNAL && self.root.len == 1)
  {
    Node* only = as_internal(self.root).children[0];
    free(self.root);
    self.root = only;
  }
  if (self.root.kind == INTERNAL && self.root.len == 0)
  {
    free(self.root);
    self.root = new_leaf();
  }
}

const sz MAX_TREE_DEPTH = 32;

struct ChunkIter
{
  Node*[MAX_TREE_DEPTH] nodes;
  sz[MAX_TREE_DEPTH] indices;
  sz depth;
  sz first_offset;
}

fn ChunkIter TextBuf.iter(&self)
{
  return self.iter_from(0);
}

fn ChunkIter TextBuf.iter_from(&self, sz byte_pos)
{
  ChunkIter it = {};
  if (self.root == null || byte_pos >= self.root.summary.bytes) return it;

  Node* cur = self.root;
  sz offset = byte_pos;
  while (cur != null)
  {
    assert(it.depth < MAX_TREE_DEPTH, "tree depth exceeds MAX_TREE_DEPTH");
    if (cur.kind == LEAF)
    {
      it.nodes[it.depth] = cur;
      it.indices[it.depth] = 0;
      it.depth += 1;
      it.first_offset = offset;
      break;
    }

    InternalNode* inner = as_internal(cur);
    sz i                = 0;
    while (i + 1 < inner.len && offset >= inner.children[i].summary.bytes)
    {
      offset -= inner.children[i].summary.bytes;
      i += 1;
    }
    it.nodes[it.depth] = cur;
    it.indices[it.depth] = i;
    it.depth += 1;
    cur = inner.children[i];
  }
  return it;
}

fn char[] ChunkIter.next(&self)
{
  while (self.depth > 0)
  {
    sz top  = self.depth - 1;
    Node* n = self.nodes[top];
    if (n.kind == LEAF)
    {
      LeafNode* leaf = as_leaf(n);
      self.depth -= 1;
      sz start = self.first_offset;
      self.first_offset = 0;
      if (start < leaf.len) return leaf.data[start:leaf.len - start];
      continue;
    }

    InternalNode* inner = as_internal(n);
    sz idx              = self.indices[top];
    if (idx + 1 < inner.len)
    {
      self.indices[top] = idx + 1;
      Node* cur = inner.children[idx + 1];
      while (cur != null)
      {
        assert(self.depth < MAX_TREE_DEPTH, "tree depth exceeds MAX_TREE_DEPTH");
        self.nodes[self.depth] = cur;
        self.indices[self.depth] = 0;
        self.depth += 1;
        if (cur.kind == LEAF) break;
        cur = as_internal(cur).children[0];
      }
    }
    else
    {
      self.depth -= 1;
    }
  }
  return {};
}

fn char[] TextBuf.slice_alloc(&self, sz start, sz end)
{
  if (self.root == null) return {};
  if (end > self.root.summary.bytes) end = self.root.summary.bytes;
  if (start >= end) return {};

  sz total   = end - start;
  char[] out = mem::new_array(char, total);
  (void)self.read(start, out);
  return out;
}

fn bool TextBuf.find(&self, String needle, sz start_pos, sz* out_pos)
{
  return self.find_flags((char[])needle, start_pos, 0, out_pos);
}

fn char ascii_lower(char c) @inline => (c >= 'A' && c <= 'Z') ? c + 32 : c;

// Search with CUB_FIND_* flags. Forward: first match starting at >= from. Backward: last
// match starting at < from. CASE_FOLD folds ASCII letters on both sides. Matches may
// straddle leaf boundaries. Backward searches windows ending at `from` (plus the
// needle's tail) that double in size going left, overlapping by needle.len - 1 so no
// match is split, and stops at the first window with a match: a nearby match costs
// time proportional to its distance from `from`, not to the size of the text.
fn bool TextBuf.find_flags(&self, char[] needle, sz from, int flags, sz* out_pos)
{
  if (needle.len == 0 || self.root == null) return false;
  sz total      = self.root.summary.bytes;
  bool backward = (flags & CUB_FIND_BACKWARD) != 0;
  if (backward)
  {
    if (from == 0) return false;
    sz stop = total; // scan ends before this byte
    if (from < total) stop = from + needle.len - 1 < total ? from + needle.len - 1 : total;
    return self.find_range(needle, 0, stop, flags, out_pos);
  }
  if (from >= total) return false;
  return self.find_range(needle, from, total, flags, out_pos);
}

// Bounded search inside byte range [lo, hi): match [m, m + needle.len) must lie
// entirely inside [lo, hi). Forward returns first match; backward returns last match.
fn bool TextBuf.find_range(&self, char[] needle, sz lo, sz hi, int flags, sz* out_pos)
{
  if (needle.len == 0 || self.root == null) return false;
  sz total = self.root.summary.bytes;
  if (hi > total) hi = total;
  if (lo >= hi || needle.len > hi - lo) return false;

  bool backward = (flags & CUB_FIND_BACKWARD) != 0;
  bool fold     = (flags & CUB_FIND_CASE_FOLD) != 0;
  bool found    = false;

  @pool()
  {
    char[] pat = mem::temp_array(char, needle.len);
    for (sz i = 0; i < needle.len; i++) pat[i] = fold ? ascii_lower(needle[i]) : needle[i];

    sz[] lps  = mem::temp_array(sz, needle.len);
    sz prefix = 0;
    for (sz i = 1; i < pat.len; i++)
    {
      while (prefix > 0 && pat[i] != pat[prefix]) prefix = lps[prefix - 1];
      if (pat[i] == pat[prefix]) prefix += 1;
      lps[i] = prefix;
    }

    if (!backward)
    {
      found = self.scan(pat, lps, fold, lo, hi, false, out_pos);
    }
    else
    {
      sz stop = hi;
      sz size = BACKWARD_WINDOW;
      if (size < 2 * needle.len) size = 2 * needle.len;
      while (true)
      {
        sz win_lo = stop > lo + size ? stop - size : lo;
        if (self.scan(pat, lps, fold, win_lo, stop, true, out_pos))
        {
          found = true;
          break;
        }
        if (win_lo <= lo) break;
        stop = win_lo + needle.len - 1;
        if (stop > hi) stop = hi;
        size *= 2;
      }
    }
  };
  return found;
}

const sz BACKWARD_WINDOW = 64 * 1024;

// KMP over bytes [first, stop) of the text: the first match (or the last one when
// `last`), as its start offset in `out_pos`. `pat` is already case-folded when `fold`.
fn bool TextBuf.scan(&self, char[] pat, sz[] lps, bool fold, sz first, sz stop, bool last, sz* out_pos)
{
  bool found   = false;
  sz matched   = 0;
  sz byte_pos  = first;
  ChunkIter it = self.iter_from(first);
  while (byte_pos < stop)
  {
    char[] chunk = it.next();
    if (chunk.len == 0) break;

    for (sz i = 0; i < chunk.len && byte_pos < stop; i++)
    {
      char ch = fold ? ascii_lower(chunk[i]) : chunk[i];
      while (matched > 0 && ch != pat[matched]) matched = lps[matched - 1];
      if (ch == pat[matched]) matched += 1;
      byte_pos += 1;
      if (matched == pat.len)
      {
        *out_pos = byte_pos - pat.len;
        found = true;
        if (!last) return true;
        matched = lps[matched - 1];
      }
    }
  }
  return found;
}

// ---------------------------------------------------------------------------
// Positions as line and character (LSP). Lines end at '\n'; the "\r\n" of a
// mixed-ending file is one terminator. A character is a UTF-16 unit (2 above
// U+FFFF, 1 per byte of malformed UTF-8) or, with `utf8`, a byte.
// ---------------------------------------------------------------------------

fn bool TextBuf.splits_crlf(&self, sz pos)
{
  if (pos == 0 || pos >= self.len()) return false;
  char[2] win;
  self.read(pos - 1, win[..]);
  return win[0] == '\r' && win[1] == '\n';
}

// Walks units from `from` towards the unit boundary `to`, stopping before the one that
// would take the UTF-16 count past `limit`. Returns the count; `stop` is where it ended.
fn sz TextBuf.utf16_walk(&self, sz from, sz to, sz limit, sz* stop)
{
  char[4096] win;
  sz count = 0;
  sz at    = from;
  while (at < to)
  {
    sz got = self.read(at, win[:to - at < win.len ? to - at : win.len]);
    sz i   = 0;
    while (i < got)
    {
      if (i + 8 <= got && count + 8 <= limit)
      {
        ulong word;
        mem::copy(&word, &win[i], 8);
        if ((word & 0x8080808080808080) == 0)
        {
          i += 8;
          count += 8;
          continue;
        }
      }
      sz used  = 1;
      sz units = 1;
      if (win[i] >= 0x80)
      {
        // A sequence cut off by the window is decoded after the next read.
        if (i + utf8_seq_len(win[i]) > got && at + got < to) break;
        if (utf8_unit(win[i:got - i], &used) > 0xFFFF) units = 2;
      }
      if (count + units > limit)
      {
        *stop = at + i;
        return count;
      }
      count += units;
      i += used;
    }
    at += i;
  }
  *stop = at;
  return count;
}

// Line and character of `pos`, clamped to the text. A position inside a character
// gives its start; one between "\r" and "\n" gives the end of the line.
fn LineCol TextBuf.lsp_position(&self, sz pos, bool utf8)
{
  if (pos > self.len()) pos = self.len();
  pos = self.unit_start(pos);
  if (self.splits_crlf(pos)) pos -= 1;
  sz line  = self.byte_to_line(pos);
  sz start = self.line_to_byte(line);
  sz stop;
  sz col = utf8 ? pos - start : self.utf16_walk(start, pos, pos - start, &stop);
  return { .line = line, .col = col };
}

// The byte position of a line and character: past the end of the line is the line
// end, past the last line the end of the text, inside a character its start.
fn sz TextBuf.lsp_offset(&self, sz line, sz character, bool utf8)
{
  sz lines = self.line_count();
  if (line >= lines) return self.len();
  sz start  = self.line_to_byte(line);
  sz finish = self.len();
  if (line + 1 < lines)
  {
    finish = self.line_to_byte(line + 1) - 1;
    if (self.splits_crlf(finish)) finish -= 1;
  }
  if (utf8) return character >= finish - start ? finish : self.unit_start(start + character);
  sz stop;
  self.utf16_walk(start, finish, character, &stop);
  return stop;
}

// ---------------------------------------------------------------------------
// Record of edits
// ---------------------------------------------------------------------------

fn void Watch.drop(&self)
{
  self.changes.clear();
  self.text.clear();
  self.join_at = -1;
  self.lost = true;
}

fn void Watch.free(&self)
{
  self.changes.free();
  self.text.free();
  self.taken.free();
  self.taken_text.free();
  free(self);
}

fn void TextBuf.watch_add(&self, long id, bool utf8)
{
  Watch* w = mem::new(Watch);
  w.id = id;
  w.utf8 = utf8;
  w.join_at = -1;
  w.changes.init(mem);
  w.text.init(mem);
  w.taken.init(mem);
  w.taken_text.init(mem);
  w.next = self.watches;
  self.watches = w;
}

fn Watch* TextBuf.watch_find(&self, long id)
{
  for (Watch* w = self.watches; w != null; w = w.next)
  {
    if (w.id == id) return w;
  }
  return null;
}

fn bool TextBuf.watch_remove(&self, long id)
{
  for (Watch** link = &self.watches; *link != null; link = &(*link).next)
  {
    Watch* w = *link;
    if (w.id != id) continue;
    *link = w.next;
    w.free();
    return true;
  }
  return false;
}

fn void TextBuf.watches_free(&self)
{
  while (self.watches != null) self.watch_remove(self.watches.id);
}

// Whether a valid UTF-8 sequence of `s` starts before `cut` and ends after it.
fn bool utf8_straddles(char[] s, sz cut)
{
  if (cut >= s.len || !is_utf8_cont(s[cut])) return false;
  for (sz k = 1; k <= 3 && k <= cut; k++)
  {
    sz at = cut - k;
    if (is_utf8_cont(s[at])) continue;
    sz used;
    utf8_unit(s[at:s.len - at], &used);
    return used > k;
  }
  return false;
}

fn bool crlf_straddles(char[] s, sz cut) @inline
{
  return cut > 0 && cut < s.len && s[cut - 1] == '\r' && s[cut] == '\n';
}

// Whether replacing [start, end) with `inserted` can be told in characters: both ends
// are between characters and stay so, so the bytes around them keep their meaning.
// Only malformed UTF-8 or a split/newly-formed "\r\n" fails this.
fn bool TextBuf.change_expressible(&self, sz start, sz end, char[] inserted)
{
  if (self.unit_start(start) != start || self.unit_start(end) != end) return false;
  if (self.splits_crlf(start) || self.splits_crlf(end)) return false;
  // The new text around the change: 3 bytes before, the ends of `inserted`, 3 after.
  char[14] win;
  sz left = start < 3 ? start : 3;
  self.read(start - left, win[:left]);
  sz n = left;
  sz head = inserted.len <= 8 ? inserted.len : 4;
  for (sz i = 0; i < head; i++) win[n++] = inserted[i];
  if (inserted.len > 8)
  {
    for (sz i = inserted.len - 4; i < inserted.len; i++) win[n++] = inserted[i];
  }
  sz seam = n;
  n += self.read(end, win[n:3]);
  return !utf8_straddles(win[:n], left) && !utf8_straddles(win[:n], seam)
      && !crlf_straddles(win[:n], left) && !crlf_straddles(win[:n], seam);
}

fn bool is_one_char(char[] s)
{
  sz used;
  utf8_unit(s, &used);
  return used == s.len;
}

// Adds the change about to be made to every watcher's record.
fn void TextBuf.record(&self, sz start, sz end, char[] inserted)
{
  bool expressible = self.change_expressible(start, end, inserted);
  for (Watch* w = self.watches; w != null; w = w.next)
  {
    if (w.lost) continue;
    if (!expressible || w.text.len() + inserted.len > WATCH_MAX_BYTES)
    {
      w.drop();
      continue;
    }
    // Typing: a letter right after the last insertion extends it.
    if (start == end && (long)start == (long)w.join_at && is_one_char(inserted))
    {
      w.changes.get_ref(w.changes.len() - 1).text_len += (long)inserted.len;
    }
    else
    {
      if (w.changes.len() == WATCH_MAX_CHANGES)
      {
        w.drop();
        continue;
      }
      LineCol from = self.lsp_position(start, w.utf8);
      LineCol to   = end == start ? from : self.lsp_position(end, w.utf8);
      w.changes.push({
        .start_line = (long)from.line,
        .start_char = (long)from.col,
        .end_line = (long)to.line,
        .end_char = (long)to.col,
        .text_off = (long)w.text.len(),
        .text_len = (long)inserted.len,
      });
    }
    w.join_at = inserted.len > 0 ? start + inserted.len : -1;
    if (inserted.len > 0) w.text.push_all(inserted);
  }
}
