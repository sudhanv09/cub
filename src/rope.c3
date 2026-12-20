module cub;
import std;

const sz MAX_LEAF_BYTES = 16;
const sz MAX_CHILDREN   = 4;

struct TextSummary
{
  sz bytes;
  sz lines;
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
  union
  {
    char[MAX_LEAF_BYTES] data;
    Node*[MAX_CHILDREN] children;
  }
}

struct TextBuf
{
  Node* root;
}


fn TextSummary summary_of(char[] chars)
{
  TextSummary sum;
  sum.bytes = chars.len;
  foreach (val : chars)
  {
    if (val == '\n')
    {
      sum.lines += 1;
    }
  }
  return sum;
}

fn Node* new_internal()
{
  Node* n = mem::new(Node);
  n.kind = INTERNAL;
  return n;
}

fn Node* new_leaf()
{
  Node* n = mem::new(Node);
  n.kind = LEAF;
  return n;
}

fn void Node.recompute(&self)
{
  if (self.kind == LEAF)
  {
    self.summary = summary_of(self.data[:self.len]);
    return;
  }

  TextSummary sum = {};
  for (sz i = 0; i < self.len; i++)
  {
    sum.bytes += self.children[i].summary.bytes;
    sum.lines += self.children[i].summary.lines;
  }
  self.summary = sum;
}

fn Node* insert_node(Node* node, sz offset, char[] chars)
{
  if (node.kind == LEAF)
  {
    if (node.len + chars.len <= MAX_LEAF_BYTES)
    {
      for (sz i = node.len; i > offset; i--)
      {
        node.data[i + chars.len - 1] = node.data[i - 1];
      }
      mem::copy(&node.data[offset], chars.ptr, chars.len);
      node.len += chars.len;
      node.recompute();
      return null;
    }

    // Leaf overflows: combine into a temp buffer and split in half.
    char[MAX_LEAF_BYTES* 2] tmp;
    sz tail_len = node.len - offset;
    sz total    = node.len + chars.len;

    if (offset > 0) mem::copy(&tmp[0], &node.data[0], offset);
    mem::copy(&tmp[offset], chars.ptr, chars.len);
    if (tail_len > 0) mem::copy(&tmp[offset + chars.len], &node.data[offset], tail_len);

    sz mid       = total / 2;
    sz right_len = total - mid;

    mem::copy(&node.data[0], &tmp[0], mid);
    node.len = mid;
    node.recompute();

    Node* right = new_leaf();
    mem::copy(&right.data[0], &tmp[mid], right_len);
    right.len = right_len;
    right.recompute();
    return right;
  }

  sz i = 0;
  while (i + 1 < node.len && offset >= node.children[i].summary.bytes)
  {
    offset -= node.children[i].summary.bytes;
    i += 1;
  }

  Node* right = insert_node(node.children[i], offset, chars);
  if (right == null)
  {
    node.recompute();
    return null;
  }

  sz insert_idx = i + 1;
  if (node.len < MAX_CHILDREN)
  {
    for (sz j = node.len; j > insert_idx; j--)
    {
      node.children[j] = node.children[j - 1];
    }
    node.children[insert_idx] = right;
    node.len += 1;
    node.recompute();
    return null;
  }

  // Internal node overflows: combine children + right and split in half.
  Node*[MAX_CHILDREN + 1] tmp;
  sz total = node.len + 1;
  for (sz j = 0; j < insert_idx; j++)
  {
    tmp[j] = node.children[j];
  }
  tmp[insert_idx] = right;
  for (sz j = insert_idx; j < node.len; j++)
  {
    tmp[j + 1] = node.children[j];
  }

  sz mid       = total / 2;
  sz right_len = total - mid;

  for (sz j = 0; j < mid; j++)
  {
    node.children[j] = tmp[j];
  }
  node.len = mid;
  node.recompute();

  Node* split_right = new_internal();
  for (sz j = 0; j < right_len; j++)
  {
    split_right.children[j] = tmp[mid + j];
  }
  split_right.len = right_len;
  split_right.recompute();
  return split_right;
}

fn void Node.free_recursive(&self)
{
  if (self.kind == INTERNAL)
  {
    for (sz i = 0; i < self.len; i++)
    {
      self.children[i].free_recursive();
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
    bool found = false;
    for (sz i = 0; i < cur.len; i++)
    {
      Node* child = cur.children[i];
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

  for (sz i = 0; i < cur.len; i++)
  {
    if (cur.data[i] == '\n')
    {
      remaining -= 1;
      if (remaining == 0) return byte_acc + i + 1;
    }
  }
  return self.root.summary.bytes;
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
    sz i = 0;
    while (i + 1 < cur.len && offset >= cur.children[i].summary.bytes)
    {
      offset -= cur.children[i].summary.bytes;
      line_acc += cur.children[i].summary.lines;
      i += 1;
    }
    cur = cur.children[i];
  }

  sz col = 0;
  for (sz i = 0; i < offset; i++)
  {
    if (cur.data[i] == '\n')
    {
      line_acc += 1;
      col = 0;
    }
    else
    {
      col += 1;
    }
  }
  return { .line = line_acc, .col = col };
}

fn void TextBuf.insert_bytes(&self, sz byte_pos, char[] text)
{
  if (text.len == 0) return;
  if (self.root == null) self.root = new_leaf();
  if (byte_pos > self.root.summary.bytes) byte_pos = self.root.summary.bytes;

  sz pos = 0;
  while (pos < text.len)
  {
    sz n = text.len - pos;
    if (n > MAX_LEAF_BYTES) n = MAX_LEAF_BYTES;

    Node* right = insert_node(self.root, byte_pos, text[pos:n]);
    if (right != null)
    {
      Node* new_root = new_internal();
      new_root.children[0] = self.root;
      new_root.children[1] = right;
      new_root.len = 2;
      new_root.recompute();
      self.root = new_root;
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

fn void delete_node(Node* node, sz start, sz end)
{
  if (node.kind == LEAF)
  {
    sz tail_len = node.len - end;
    for (sz i = 0; i < tail_len; i++)
    {
      node.data[start + i] = node.data[end + i];
    }
    node.len -= (end - start);
    node.recompute();
    return;
  }

  sz cursor = 0;
  sz write  = 0;
  for (sz i = 0; i < node.len; i++)
  {
    Node* child    = node.children[i];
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
      node.children[write] = child;
      write += 1;
    }
  }
  node.len = write;
  node.recompute();
}

fn void TextBuf.delete(&self, sz start, sz end)
{
  if (self.root == null) return;
  if (end > self.root.summary.bytes) end = self.root.summary.bytes;
  if (start >= end) return;

  delete_node(self.root, start, end);

  while (self.root.kind == INTERNAL && self.root.len == 1)
  {
    Node* only = self.root.children[0];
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
    if (cur.kind == LEAF)
    {
      it.nodes[it.depth] = cur;
      it.indices[it.depth] = 0;
      it.depth += 1;
      it.first_offset = offset;
      break;
    }

    sz i = 0;
    while (i + 1 < cur.len && offset >= cur.children[i].summary.bytes)
    {
      offset -= cur.children[i].summary.bytes;
      i += 1;
    }
    it.nodes[it.depth] = cur;
    it.indices[it.depth] = i;
    it.depth += 1;
    cur = cur.children[i];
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
      self.depth -= 1;
      sz start = self.first_offset;
      self.first_offset = 0;
      if (start < n.len) return n.data[start:n.len - start];
      continue;
    }

    sz idx = self.indices[top];
    if (idx + 1 < n.len)
    {
      self.indices[top] = idx + 1;
      Node* cur = n.children[idx + 1];
      while (cur != null)
      {
        self.nodes[self.depth] = cur;
        self.indices[self.depth] = 0;
        self.depth += 1;
        if (cur.kind == LEAF) break;
        cur = cur.children[0];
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
  if (needle.len == 0 || self.root == null) return false;
  if (start_pos >= self.root.summary.bytes) return false;
  if (needle.len > self.root.summary.bytes - start_pos) return false;

  @pool()
  {
    sz[] lps  = mem::temp_array(sz, needle.len);
    sz prefix = 0;
    for (sz i = 1; i < needle.len; i++)
    {
      while (prefix > 0 && needle[i] != needle[prefix])
      {
        prefix = lps[prefix - 1];
      }
      if (needle[i] == needle[prefix])
      {
        prefix += 1;
        lps[i] = prefix;
      }
    }

    sz matched   = 0;
    sz byte_pos  = start_pos;
    ChunkIter it = self.iter_from(start_pos);
    while (true)
    {
      char[] chunk = it.next();
      if (chunk.len == 0) break;

      for (sz i = 0; i < chunk.len; i++)
      {
        char ch = chunk[i];
        while (matched > 0 && ch != needle[matched])
        {
          matched = lps[matched - 1];
        }
        if (ch == needle[matched])
        {
          matched += 1;
          if (matched == needle.len)
          {
            *out_pos = byte_pos + 1 - needle.len;
            return true;
          }
        }
        byte_pos += 1;
      }
    }
  };
  return false;
}