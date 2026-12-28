module cub;
import std;
import std::core::dstring;

struct CheckResult
{
  TextSummary summary;
  sz depth;
}

fn sz count_newlines(char[] s)
{
  sz count = 0;
  foreach (c : s)
  {
    if (c == '\n') count += 1;
  }
  return count;
}

fn DString buf_to_dstring(TextBuf* buf)
{
  DString out  = dstring::new(mem);
  ChunkIter it = buf.iter();
  while (true)
  {
    char[] chunk = it.next();
    if (chunk.len == 0) break;
    out.append((String)chunk);
  }
  return out;
}

fn CheckResult check_node(Node* node, bool is_root)
{
  if (node.kind == LEAF)
  {
    assert(node.len <= MAX_LEAF_BYTES, "leaf exceeds MAX_LEAF_BYTES");
    if (!is_root)
    {
      assert(node.len > 0, "non-root leaf must not be empty");
    }
    TextSummary expected = summary_of(as_leaf(node).data[:node.len]);
    assert(node.summary.bytes == expected.bytes, "leaf byte summary mismatch");
    assert(node.summary.lines == expected.lines, "leaf line summary mismatch");
    assert(node.summary.chars == expected.chars, "leaf char summary mismatch");
    return { .summary = expected, .depth = 1 };
  }

  assert(node.len <= MAX_CHILDREN, "internal node exceeds MAX_CHILDREN");
  assert(node.len > 0, "internal node must not be empty");
  if (is_root)
  {
    assert(node.len > 1, "internal root should collapse when len <= 1");
  }

  TextSummary sum   = {};
  sz expected_depth = 0;
  for (sz i = 0; i < node.len; i++)
  {
    Node* child = as_internal(node).children[i];
    assert(child != null, "internal node has null child");
    assert(child.summary.bytes > 0, "internal node has empty child");

    CheckResult res = check_node(child, false);
    if (i == 0)
    {
      expected_depth = res.depth;
    }
    else
    {
      assert(res.depth == expected_depth, "leaf depth mismatch across siblings");
    }
    sum.bytes += res.summary.bytes;
    sum.lines += res.summary.lines;
    sum.chars += res.summary.chars;
  }

  assert(node.summary.bytes == sum.bytes, "internal byte summary mismatch");
  assert(node.summary.lines == sum.lines, "internal line summary mismatch");
  assert(node.summary.chars == sum.chars, "internal char summary mismatch");
  return { .summary = sum, .depth = expected_depth + 1 };
}

fn void assert_buf_matches(TextBuf* buf, String expected)
{
  if (buf.root != null)
  {
    CheckResult res = check_node(buf.root, true);
    assert(res.summary.bytes == expected.len, "root byte count mismatch");
    assert(res.summary.lines == count_newlines((char[])expected), "root line count mismatch");
  }
  else
  {
    assert(expected.len == 0, "null root should only represent empty text");
  }

  DString got = buf_to_dstring(buf);
  defer got.free();
  assert(got.str_view() == expected, "buffer text mismatch");
}

fn void test_empty_buf() @test
{
  TextBuf buf;
  defer buf.free();

  assert(buf.len() == 0);
  assert_buf_matches(&buf, "");

  buf.delete(0, 10);
  assert_buf_matches(&buf, "");

  buf.append("");
  assert_buf_matches(&buf, "");
}

fn void test_append_single_and_split() @test
{
  TextBuf buf;
  defer buf.free();
  DString oracle = dstring::new(mem);
  defer oracle.free();

  buf.append("hello\nworld");
  oracle.append("hello\nworld");
  assert(buf.root.kind == LEAF);
  assert_buf_matches(&buf, oracle.str_view());

  // Push past MAX_LEAF_BYTES to force a leaf split and root promotion.
  sz extra_len = MAX_LEAF_BYTES;
  char[] extra = mem::new_array(char, extra_len);
  defer free(extra);
  for (sz i = 0; i < extra_len; i++) extra[i] = (char)('0' + (i % 10));

  buf.append((String)extra);
  oracle.append((String)extra);
  assert(buf.root.kind == INTERNAL);
  assert_buf_matches(&buf, oracle.str_view());
}

fn void test_append_large_multiline() @test
{
  TextBuf buf;
  defer buf.free();
  DString oracle = dstring::new(mem);
  defer oracle.free();

  String chunk = "hello\nworld ";
  sz target    = MAX_LEAF_BYTES * MAX_CHILDREN + MAX_LEAF_BYTES;
  while (oracle.len() < target)
  {
    buf.append(chunk);
    oracle.append(chunk);
  }
  assert_buf_matches(&buf, oracle.str_view());

  CheckResult res = check_node(buf.root, true);
  assert(res.depth >= 3, "expected tree to reach depth >= 3");
}

fn void test_delete_edge_cases() @test
{
  TextBuf buf;
  defer buf.free();

  buf.append("abcdef\nghijkl\nmnopqr\nstuvwx");
  assert_buf_matches(&buf, "abcdef\nghijkl\nmnopqr\nstuvwx");

  // No-op deletes
  buf.delete(5, 5);
  buf.delete(10, 4);
  buf.delete(100, 200);
  assert_buf_matches(&buf, "abcdef\nghijkl\nmnopqr\nstuvwx");

  // Delete across leaf boundary (including a newline)
  buf.delete(5, 16);
  assert_buf_matches(&buf, "abcdeopqr\nstuvwx");

  // Clamp end past buffer length
  buf.delete(10, 999);
  assert_buf_matches(&buf, "abcdeopqr\n");

  // Delete one char at a time from the end (Backspace flow)
  while (buf.len() > 0)
  {
    sz n = buf.len();
    buf.delete(n - 1, n);
    check_node(buf.root, true);
  }
  assert_buf_matches(&buf, "");

  // Delete entire multi-level buffer in one call
  for (int i = 0; i < 15; i++)
  {
    buf.append("0123456789\n");
  }
  buf.delete(0, buf.len());
  assert_buf_matches(&buf, "");
}

struct Rng
{
  ulong state;
}

fn ulong Rng.next(&self)
{
  ulong x = self.state;
  x ^= x << 13;
  x ^= x >> 7;
  x ^= x << 17;
  self.state = x;
  return x;
}

fn sz oracle_line_to_byte(String s, sz target_line)
{
  if (target_line == 0) return 0;
  sz seen = 0;
  for (sz i = 0; i < s.len; i++)
  {
    if (s[i] == '\n')
    {
      seen += 1;
      if (seen == target_line) return i + 1;
    }
  }
  return s.len;
}

fn LineCol oracle_byte_to_line_col(String s, sz byte_pos)
{
  if (byte_pos > s.len) byte_pos = s.len;
  sz line = 0;
  sz col  = 0;
  for (sz i = 0; i < byte_pos; i++)
  {
    if (s[i] == '\n')
    {
      line += 1;
      col = 0;
    }
    else
    {
      col += 1;
    }
  }
  return { .line = line, .col = col };
}

fn DString buf_to_dstring_from(TextBuf* buf, sz start)
{
  DString out  = dstring::new(mem);
  ChunkIter it = buf.iter_from(start);
  while (true)
  {
    char[] chunk = it.next();
    if (chunk.len == 0) break;
    out.append((String)chunk);
  }
  return out;
}

fn void test_insert_positions() @test
{
  TextBuf buf;
  defer buf.free();
  DString oracle = dstring::new(mem);
  defer oracle.free();

  buf.insert(0, "world");
  oracle.insert_at(0, "world");
  assert_buf_matches(&buf, oracle.str_view());

  // Prepend
  buf.insert(0, "hello ");
  oracle.insert_at(0, "hello ");
  assert_buf_matches(&buf, oracle.str_view());

  // Insert in middle forcing splits
  buf.insert(6, "big\nshiny\nmultilevel\n");
  oracle.insert_at(6, "big\nshiny\nmultilevel\n");
  assert_buf_matches(&buf, oracle.str_view());

  // Insert past end clamps to len
  buf.insert(999, "!");
  oracle.append("!");
  assert_buf_matches(&buf, oracle.str_view());

  // Verify iter_from across leaf boundaries
  String full = oracle.str_view();
  for (sz pos = 0; pos <= full.len; pos++)
  {
    DString tail = buf_to_dstring_from(&buf, pos);
    defer tail.free();
    assert(tail.str_view() == full[pos..], "iter_from mismatch");
  }
}

fn void test_line_col_queries() @test
{
  TextBuf buf;
  defer buf.free();

  // Empty buffer
  assert(buf.line_count() == 1);
  assert(buf.line_to_byte(0) == 0);
  assert(buf.line_to_byte(5) == 0);
  LineCol lc0 = buf.byte_to_line_col(0);
  assert(lc0.line == 0 && lc0.col == 0);

  String sample = "alpha\nbeta\n\ngamma line that spans several leaves\ndelta\n";
  buf.append(sample);

  sz lines = buf.line_count();
  assert(lines == count_newlines((char[])sample) + 1);

  for (sz line = 0; line <= lines + 1; line++)
  {
    assert(buf.line_to_byte(line) == oracle_line_to_byte(sample, line), "line_to_byte mismatch");
  }

  for (sz pos = 0; pos <= sample.len + 2; pos++)
  {
    LineCol got = buf.byte_to_line_col(pos);
    LineCol exp = oracle_byte_to_line_col(sample, pos);
    assert(got.line == exp.line && got.col == exp.col, "byte_to_line_col mismatch");
  }
}

fn void test_oracle_random_ops() @test
{
  TextBuf buf;
  defer buf.free();
  DString oracle = dstring::new(mem);
  defer oracle.free();

  Rng rng = { .state = 0xC0FFEE123456789A };
  char[40] tmp;

  for (int step = 0; step < 500; step++)
  {
    ulong roll = rng.next() % 100;
    if (oracle.len() == 0 || roll < 60)
    {
      sz n = (sz)(rng.next() % 41);
      for (sz i = 0; i < n; i++)
      {
        ulong c = rng.next() % 28;
        if (c == 26)
        {
          tmp[i] = '\n';
        }
        else if (c == 27)
        {
          tmp[i] = ' ';
        }
        else
        {
          tmp[i] = (char)('a' + c);
        }
      }
      String s = (String)tmp[:n];
      if (roll < 35)
      {
        sz pos = (sz)(rng.next() % (ulong)(oracle.len() + 1));
        buf.insert(pos, s);
        oracle.insert_at(pos, s);
      }
      else
      {
        buf.append(s);
        oracle.append(s);
      }
    }
    else if (roll < 85)
    {
      // Random range delete
      sz a = (sz)(rng.next() % (ulong)(oracle.len() + 1));
      sz b = (sz)(rng.next() % (ulong)(oracle.len() + 1));
      if (a > b)
      {
        sz t = a;
        a = b;
        b = t;
      }
      buf.delete(a, b);
      if (b > a) oracle.delete(a, b - a);
    }
    else
    {
      // Backspace-style delete from end
      sz k = (sz)(rng.next() % 8) + 1;
      if (k > oracle.len()) k = oracle.len();
      sz start = oracle.len() - k;
      buf.delete(start, oracle.len());
      oracle.delete(start, k);
    }

    String view = oracle.str_view();
    assert_buf_matches(&buf, view);

    // Spot-check line/col queries every step
    sz probe_line = (sz)(rng.next() % (ulong)(buf.line_count() + 1));
    assert(buf.line_to_byte(probe_line) == oracle_line_to_byte(view, probe_line), "oracle line_to_byte mismatch");

    sz probe_pos = (sz)(rng.next() % (ulong)(view.len + 1));
    LineCol got  = buf.byte_to_line_col(probe_pos);
    LineCol exp  = oracle_byte_to_line_col(view, probe_pos);
    assert(got.line == exp.line && got.col == exp.col, "oracle byte_to_line_col mismatch");
  }
}

fn void test_find_across_leaves() @test
{
  TextBuf buf;
  defer buf.free();

  buf.append("0123456789abcdefaaaaab_long_needle_spanning_multiple_leaves_end");

  sz pos = 0;
  // Empty needle never matches.
  assert(!buf.find("", 0, &pos));

  // Overlapping KMP prefix across leaf boundary (MAX_LEAF_BYTES = 16).
  assert(buf.find("aaab", 0, &pos));
  assert(pos == 18);

  // Match spanning 3+ leaves.
  assert(buf.find("long_needle_spanning_multiple_leaves", 0, &pos));
  assert(pos == 23);

  // Start offset skips earlier match.
  assert(!buf.find("0123", 1, &pos));
  assert(!buf.find("missing", 0, &pos));

}

fn void test_bulk_load_bytes() @test
{
  TextBuf buf;
  defer buf.free();

  // Empty load
  buf.load_bytes({});
  assert_buf_matches(&buf, "");

  // Exact count forcing the trailing (MAX_CHILDREN + 1) rebalance case.
  sz target   = (MAX_CHILDREN + 1) * MAX_LEAF_BYTES;
  char[] data = mem::new_array(char, target);
  defer free(data);
  for (sz i = 0; i < target; i++)
  {
    data[i] = (i % 13 == 0) ? '\n' : (char)('a' + (i % 26));
  }

  buf.load_bytes(data);
  assert_buf_matches(&buf, (String)data);

  // Also test non-aligned larger load.
  sz big_len = MAX_LEAF_BYTES * MAX_CHILDREN * 3 + 7;
  char[] big = mem::new_array(char, big_len);
  defer free(big);
  for (sz i = 0; i < big_len; i++)
  {
    big[i] = (i % 19 == 0) ? '\n' : (char)('A' + (i % 26));
  }

  buf.load_bytes(big);
  assert_buf_matches(&buf, (String)big);
}

fn sz count_leaves(Node* node)
{
  if (node == null) return 0;
  if (node.kind == LEAF) return 1;
  sz total            = 0;
  InternalNode* inner = as_internal(node);
  for (sz i = 0; i < inner.len; i++) total += count_leaves(inner.children[i]);
  return total;
}

fn void test_delete_merges_sparse_leaves() @test
{
  TextBuf buf;
  defer buf.free();
  DString oracle = dstring::new(mem);
  defer oracle.free();

  sz initial_len = MAX_LEAF_BYTES * MAX_CHILDREN * 2;
  char[] data    = mem::new_array(char, initial_len);
  defer free(data);
  for (sz i = 0; i < initial_len; i++)
  {
    data[i] = (i % 17 == 0) ? '\n' : (char)('a' + (i % 26));
  }

  buf.load_bytes(data);
  oracle.append((String)data);
  sz leaves_before = count_leaves(buf.root);

  // Keep only 1 byte out of every 8 bytes across the entire buffer.
  sz pos = 0;
  while (pos + 8 <= oracle.len())
  {
    buf.delete(pos + 1, pos + 8);
    oracle.delete(pos + 1, 7);
    pos += 1;
  }

  assert_buf_matches(&buf, oracle.str_view());
  sz leaves_after = count_leaves(buf.root);
  assert(leaves_after < leaves_before / 2, "expected sparse deletes to merge leaves");
}
fn void test_edit_tracking() @test
{
  TextBuf buf;
  defer buf.free();
  assert(buf.edits == 0);
  assert(buf.last_edit_pos == 0);

  buf.load_bytes("abc");
  assert(buf.edits == 1 && buf.last_edit_pos == 0);

  buf.insert_bytes(1, "xy");
  assert(buf.edits == 2 && buf.last_edit_pos == 1);

  buf.insert(4, "z");
  assert(buf.edits == 3 && buf.last_edit_pos == 4);

  buf.insert_char(0, '!');
  assert(buf.edits == 4 && buf.last_edit_pos == 0);

  buf.append_bytes("qq");
  assert(buf.edits == 5 && buf.last_edit_pos == 7);

  buf.append("w");
  assert(buf.edits == 6 && buf.last_edit_pos == 9);

  buf.append_char('e');
  assert(buf.edits == 7 && buf.last_edit_pos == 10);

  buf.delete(2, 4);
  assert(buf.edits == 8 && buf.last_edit_pos == 2);

  // No-op edits leave the counters alone.
  buf.delete(2, 2);
  buf.insert_bytes(2, {});
  buf.insert(2, "");
  assert(buf.edits == 8 && buf.last_edit_pos == 2);

  // A load counts as one mutation at position 0, even when it empties the buffer.
  buf.load_bytes("");
  assert(buf.edits == 9 && buf.last_edit_pos == 0);
}

fn sz tree_depth(Node* node)
{
  if (node == null) return 0;
  if (node.kind == LEAF) return 1;
  InternalNode* inner = as_internal(node);
  sz max_d = 0;
  for (sz i = 0; i < inner.len; i++)
  {
    sz d = tree_depth(inner.children[i]);
    if (i > 0) assert(d == max_d, "rope B-tree must keep uniform leaf depth");
    max_d = d;
  }
  return max_d + 1;
}

fn void test_rope_asymmetric_depth_bounded() @test
{
  TextBuf buf;
  defer buf.free();

  char[MAX_LEAF_BYTES] chunk;
  for (sz i = 0; i < chunk.len; i++) chunk[i] = (char)('a' + (i % 26));

  // Seed with enough leaves to create multiple internal levels.
  for (int i = 0; i < 40; i++) buf.append_bytes(chunk[..]);

  // Repeatedly append on the right and delete on the left. Without rebalancing
  // internal nodes during delete_node, depth would grow past MAX_TREE_DEPTH (32).
  for (int i = 0; i < 2000; i++)
  {
    buf.append_bytes(chunk[..]);
    buf.delete(0, chunk.len);
  }
  assert(buf.len() == 40 * MAX_LEAF_BYTES);
  sz d1 = tree_depth(buf.root);
  assert(d1 <= 6, "depth must stay bounded under right-insert / left-delete");

  // Also test the mirror direction: insert on the left, delete on the right.
  for (int i = 0; i < 2000; i++)
  {
    buf.insert_bytes(0, chunk[..]);
    buf.delete(buf.len() - chunk.len, buf.len());
  }
  assert(buf.len() == 40 * MAX_LEAF_BYTES);
  sz d2 = tree_depth(buf.root);
  assert(d2 <= 6, "depth must stay bounded under left-insert / right-delete");

  // Iterating the whole buffer must succeed without hitting MAX_TREE_DEPTH.
  ChunkIter it = buf.iter();
  sz seen = 0;
  while (true)
  {
    char[] c = it.next();
    if (c.len == 0) break;
    seen += c.len;
  }
  assert(seen == buf.len());
}

fn void test_change_expressible_newly_formed_crlf() @test
{
  TextBuf buf;
  defer buf.free();

  // Inserting '\n' right after '\r' forms a new "\r\n" across the left boundary.
  buf.load_bytes("a\r");
  assert(!buf.change_expressible(2, 2, "\nb"));

  // Inserting '\r' right before '\n' forms a new "\r\n" across the right boundary.
  buf.load_bytes("\nb");
  assert(!buf.change_expressible(0, 0, "a\r"));

  // Deleting between '\r' and '\n' joins them into "\r\n".
  buf.load_bytes("a\rx\nb");
  assert(!buf.change_expressible(2, 3, {}));

  // Long insertion (> 8 bytes) forming "\r\n" at either boundary.
  buf.load_bytes("a\r\nb");
  assert(buf.change_expressible(1, 3, "0123456789"));
  buf.load_bytes("a\r");
  assert(!buf.change_expressible(2, 2, "\n1234567890"));
  buf.load_bytes("\nb");
  assert(!buf.change_expressible(0, 0, "1234567890\r"));

  // Plain ASCII edits remain expressible.
  buf.load_bytes("hello\nworld");
  assert(buf.change_expressible(5, 5, " there"));
}
