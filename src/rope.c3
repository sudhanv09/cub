module cub;
import std;

const sz MAX_LEAF_BYTES = 1024;
const sz MAX_CHILDREN   = 16;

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

// Line of byte_pos (0-based): one descent, no column work.
fn sz TextBuf.byte_to_line(&self, sz byte_pos)
{
  if (self.root == null) return 0;
  if (byte_pos > self.root.summary.bytes) byte_pos = self.root.summary.bytes;

  Node* cur   = self.root;
  sz line_acc = 0;
  sz offset   = byte_pos;
  while (cur.kind == INTERNAL)
  {
    InternalNode* inner = as_internal(cur);
    sz i                = 0;
    while (i + 1 < inner.len && offset >= inner.children[i].summary.bytes)
    {
      offset -= inner.children[i].summary.bytes;
      line_acc += inner.children[i].summary.lines;
      i += 1;
    }
    cur = inner.children[i];
  }
  return line_acc + count_newlines_slice(as_leaf(cur).data[:offset]);
}

fn LineCol TextBuf.byte_to_line_col(&self, sz byte_pos)
{
  if (self.root == null) return {};
  if (byte_pos > self.root.summary.bytes) byte_pos = self.root.summary.bytes;

  Node* cur   = self.root;
  sz line_acc = 0;
  sz offset   = byte_pos;

  while (cur.kind == INTERNAL)
  {
    InternalNode* inner = as_internal(cur);
    sz i                = 0;
    while (i + 1 < inner.len && offset >= inner.children[i].summary.bytes)
    {
      offset -= inner.children[i].summary.bytes;
      line_acc += inner.children[i].summary.lines;
      i += 1;
    }
    cur = inner.children[i];
  }

  line_acc += count_newlines_slice(as_leaf(cur).data[:offset]);

  sz line_start = self.line_to_byte(line_acc);
  return { .line = line_acc, .col = byte_pos - line_start };
}

// Number of characters (UTF-8 lead bytes) before byte_pos.
fn sz TextBuf.char_index(&self, sz byte_pos)
{
  if (self.root == null) return 0;
  if (byte_pos >= self.root.summary.bytes) return self.root.summary.chars;

  Node* cur = self.root;
  sz offset = byte_pos;
  sz acc    = 0;
  while (cur.kind == INTERNAL)
  {
    InternalNode* inner = as_internal(cur);
    sz i                = 0;
    while (i + 1 < inner.len && offset >= inner.children[i].summary.bytes)
    {
      offset -= inner.children[i].summary.bytes;
      acc += inner.children[i].summary.chars;
      i += 1;
    }
    cur = inner.children[i];
  }
  return acc + count_chars_slice(as_leaf(cur).data[:offset]);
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

// Start of the next lead byte after byte_pos (or the text length). Stray continuation
// bytes stay attached to the character before them, so a valid sequence is never split.
fn sz TextBuf.next_char_boundary(&self, sz byte_pos)
{
  sz len = self.len();
  if (byte_pos >= len) return len;

  // Fast path: a valid character is at most 4 bytes, so the next lead is almost always close.
  char[8] window;
  sz got = self.read(byte_pos, window[..]);
  for (sz i = 1; i < got; i++)
  {
    if (!is_utf8_cont(window[i])) return byte_pos + i;
  }
  if (byte_pos + got >= len) return len;

  sz ci   = self.char_index(byte_pos);
  sz lead = self.char_to_byte(ci);
  if (lead > byte_pos) return lead;
  return self.char_to_byte(ci + 1);
}

// Start of the last lead byte before byte_pos (0 if there is none).
fn sz TextBuf.prev_char_boundary(&self, sz byte_pos)
{
  if (byte_pos == 0) return 0;
  sz len = self.len();
  if (byte_pos > len) byte_pos = len;

  char[8] window;
  sz lo = byte_pos > window.len ? byte_pos - window.len : 0;
  self.read(lo, window[:byte_pos - lo]);
  for (sz i = byte_pos; i > lo; i--)
  {
    if (!is_utf8_cont(window[i - 1 - lo])) return i - 1;
  }
  if (lo == 0) return 0;

  sz ci = self.char_index(byte_pos);
  return ci == 0 ? 0 : self.char_to_byte(ci - 1);
}

fn void TextBuf.insert_bytes(&self, sz byte_pos, char[] text)
{
  if (text.len == 0) return;
  if (self.root == null) self.root = new_leaf();
  if (byte_pos > self.root.summary.bytes) byte_pos = self.root.summary.bytes;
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
    if (merged > 0 && try_merge_nodes(inner.children[merged - 1], inner.children[i]))
    {
      free(inner.children[i]);
    }
    else
    {
      inner.children[merged] = inner.children[i];
      merged += 1;
    }
  }
  inner.len = merged;
  node.recompute();
}

fn void TextBuf.delete(&self, sz start, sz end)
{
  if (self.root == null) return;
  if (end > self.root.summary.bytes) end = self.root.summary.bytes;
  if (start >= end) return;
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
  sz written = 0;

  ChunkIter it = self.iter_from(start);
  while (written < total)
  {
    char[] chunk = it.next();
    if (chunk.len == 0) break;

    sz take = total - written;
    if (take > chunk.len) take = chunk.len;
    mem::copy(&out[written], chunk.ptr, take);
    written += take;
  }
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
  if (needle.len == 0 || self.root == null || from < 0) return false;
  sz total      = self.root.summary.bytes;
  bool backward = (flags & CUB_FIND_BACKWARD) != 0;
  bool fold     = (flags & CUB_FIND_CASE_FOLD) != 0;

  if (backward)
  {
    if (from == 0) return false;
  }
  else if (from >= total)
  {
    return false;
  }
  sz stop = total; // scan ends before this byte
  if (backward && from < total) stop = from + needle.len - 1 < total ? from + needle.len - 1 : total;
  if (needle.len > stop - (backward ? 0 : from)) return false;

  bool found = false;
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
      found = self.scan(pat, lps, fold, from, stop, false, out_pos);
    }
    else
    {
      sz size = BACKWARD_WINDOW;
      if (size < 2 * needle.len) size = 2 * needle.len;
      while (true)
      {
        sz lo = stop > size ? stop - size : 0;
        if (self.scan(pat, lps, fold, lo, stop, true, out_pos))
        {
          found = true;
          break;
        }
        if (lo == 0) break;
        stop = lo + needle.len - 1; // overlap: a match may straddle `lo`
        size *= 2;
      }
    }
  };
  return found;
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
