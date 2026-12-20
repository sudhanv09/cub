module cub;
import std;

const sz MAX_LEAF_BYTES = 16;
const sz MAX_CHILDREN   = 4;

struct TextSummary
{
  sz bytes;
  sz lines;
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
  foreach (idx, val : chars)
  {
    if (val == '\n')
    {
      sum.lines += 1;
    }
  }
  return sum;
}

fn Node* append_node(Node* node, char[] chars)
{
  if (node.kind == LEAF)
  {
    if (node.len + chars.len <= MAX_LEAF_BYTES)
    {
      mem::copy(&node.data[node.len], chars.ptr, chars.len);
      node.len += chars.len;
      node.recompute();
      return null;
    }

    // Leaf overflows: combine into a temp buffer and split in half.
    char[MAX_LEAF_BYTES* 2] tmp;
    sz total = node.len + chars.len;
    mem::copy(&tmp[0], &node.data[0], node.len);
    mem::copy(&tmp[node.len], chars.ptr, chars.len);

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

  // INTERNAL: always recurse down the rightmost child.
  Node* right = append_node(node.children[node.len - 1], chars);
  if (right == null)
  {
    node.recompute();
    return null;
  }

  if (node.len < MAX_CHILDREN)
  {
    node.children[node.len] = right;
    node.len += 1;
    node.recompute();
    return null;
  }

  // Internal node overflows: combine children + right and split in half.
  Node*[MAX_CHILDREN + 1] tmp;
  sz total = node.len + 1;
  for (sz i = 0; i < node.len; i++)
  {
    tmp[i] = node.children[i];
  }
  tmp[node.len] = right;

  sz mid       = total / 2;
  sz right_len = total - mid;

  for (sz i = 0; i < mid; i++)
  {
    node.children[i] = tmp[i];
  }
  node.len = mid;
  node.recompute();

  Node* split_right = new_internal();
  for (sz i = 0; i < right_len; i++)
  {
    split_right.children[i] = tmp[mid + i];
  }
  split_right.len = right_len;
  split_right.recompute();
  return split_right;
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

fn void TextBuf.append_bytes(&self, char[] text)
{
  if (text.len == 0) return;
  if (self.root == null) self.root = new_leaf();

  sz pos = 0;
  while (pos < text.len)
  {
    sz n = text.len - pos;
    if (n > MAX_LEAF_BYTES) n = MAX_LEAF_BYTES;

    Node* right = append_node(self.root, text[pos:n]);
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
  }
}

fn void TextBuf.append(&self, String text)
{
  self.append_bytes(text);
}

fn void TextBuf.append_char(&self, char c)
{
  char[1] buf = { c };
  self.append_bytes(buf[:1]);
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
}

fn ChunkIter TextBuf.iter(&self)
{
  ChunkIter it = {};
  Node* cur    = self.root;
  while (cur != null)
  {
    it.nodes[it.depth] = cur;
    it.indices[it.depth] = 0;
    it.depth += 1;
    if (cur.kind == LEAF) break;
    cur = cur.children[0];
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
      if (n.len > 0) return n.data[:n.len];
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