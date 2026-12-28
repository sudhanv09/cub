module cub;
import std;
import std::core::dstring;

fn sz oracle_char_index(String s, sz pos)
{
  return count_chars_slice((char[])s[:pos]);
}

// Random text over 1-4 byte characters with edits on character boundaries; checks the
// char summary, char_index/char_to_byte and both boundary walks against a plain string.
fn void test_utf8_rope_char_queries_random() @test
{
  String[] alphabet = { "a", "z", "\n", "é", "€", "😀" };
  TextBuf buf;
  defer buf.free();
  DString oracle = dstring::new(mem);
  defer oracle.free();
  Rng rng = { .state = 0x5EED_0F_C4A5 };

  for (int step = 0; step < 400; step++)
  {
    String view = oracle.str_view();
    sz chars    = count_chars_slice((char[])view);
    if (chars == 0 || rng.next() % 100 < 70)
    {
      // Insert a run of characters at a random character boundary. The run lives on the
      // stack: std DString.insert_at mis-detects a heap source allocated right after the
      // destination buffer as overlapping (its range check uses start + len).
      sz at = buf.char_to_byte((sz)(rng.next() % (ulong)(chars + 1)));
      char[480] run;
      sz run_len = 0;
      sz k       = (sz)(rng.next() % 120) + 1;
      for (sz i = 0; i < k; i++)
      {
        String ch = alphabet[rng.next() % (ulong)alphabet.len];
        mem::copy(&run[run_len], ch.ptr, ch.len);
        run_len += ch.len;
      }
      buf.insert(at, (String)run[:run_len]);
      oracle.insert_at(at, (String)run[:run_len]);
    }
    else
    {
      sz c0 = (sz)(rng.next() % (ulong)chars);
      sz c1 = c0 + (sz)(rng.next() % 60) + 1;
      sz a  = buf.char_to_byte(c0);
      sz b  = buf.char_to_byte(c1);
      buf.delete(a, b);
      oracle.delete(a, b - a);
    }
  }

  String s = oracle.str_view();
  assert(s.len > 4 * MAX_LEAF_BYTES, "text should span several leaves");
  assert_buf_matches(&buf, s);

  sz ci = 0;
  for (sz pos = 0; pos <= s.len; pos++)
  {
    assert(buf.char_index(pos) == ci, "char_index(%d)", pos);
    if (pos < s.len && !is_utf8_cont(s[pos]))
    {
      assert(buf.char_to_byte(ci) == pos, "char_to_byte(%d)", ci);
      ci += 1;
    }
  }
  assert(buf.char_to_byte(ci) == s.len);

  // Walk forward and back over the whole text: every stop is a lead byte, and the walks agree.
  sz pos   = 0;
  sz steps = 0;
  while (pos < s.len)
  {
    sz next = buf.next_char_boundary(pos);
    assert(next > pos && (next == s.len || !is_utf8_cont(s[next])), "bad forward stop at %d", next);
    assert(buf.prev_char_boundary(next) == pos, "prev(next(%d)) != %d", pos, pos);
    pos = next;
    steps += 1;
  }
  assert(steps == ci, "forward walk took %d steps for %d chars", steps, ci);
}

fn void test_utf8_char_split_across_leaves() @test
{
  // 1023 ASCII bytes put é's two bytes in different leaves.
  char[] bytes = mem::new_array(char, MAX_LEAF_BYTES + 2);
  defer free(bytes);
  foreach (&c : bytes) *c = 'a';
  bytes[MAX_LEAF_BYTES - 1] = 0xC3;
  bytes[MAX_LEAF_BYTES]     = 0xA9;

  TextBuf text;
  defer text.free();
  text.load_bytes(bytes);

  CharIter it = text.chars_from(MAX_LEAF_BYTES - 2);
  uint cp;
  sz start;
  sz n;
  assert(it.next(&cp, &start, &n) && cp == 'a');
  assert(it.next(&cp, &start, &n));
  assert(cp == 0xE9 && start == MAX_LEAF_BYTES - 1 && n == 2, "cp=%x start=%d n=%d", cp, start, n);
  assert(it.next(&cp, &start, &n) && cp == 'a' && start == MAX_LEAF_BYTES + 1);
  assert(!it.next(&cp, &start, &n));

  // Deleting back one character from after the é removes both of its bytes.
  sz cut = text.prev_char_boundary(MAX_LEAF_BYTES + 1);
  assert(cut == MAX_LEAF_BYTES - 1);
  text.delete(cut, MAX_LEAF_BYTES + 1);
  assert(text.len() == MAX_LEAF_BYTES, "both bytes of é must go");
  char[] left = text.slice_alloc(0, text.len());
  defer free(left);
  foreach (c : left) assert(c == 'a', "only the two bytes of é may be removed");
  check_node(text.root, true);
}

fn void test_utf8_malformed_bytes_stay_navigable() @test
{
  TextBuf text;
  defer text.free();
  // Stray continuation, truncated 3-byte sequence, invalid lead, then a valid é.
  char[] bad = { 'a', 0x80, 'b', 0xE2, 0x82, 'c', 0xFF, 0xC3, 0xA9 };
  text.append_bytes(bad);

  // Invalid bytes are one unit each: a, 80, b, E2, 82, c, FF, é.
  sz pos   = 0;
  sz steps = 0;
  while (pos < bad.len)
  {
    sz next = text.next_char_boundary(pos);
    assert(next > pos);
    pos = next;
    steps += 1;
  }
  assert(steps == 8, "got %d units", steps);

  // Backward stepping agrees, each byte of an invalid sequence is its own unit.
  sz back = bad.len;
  while (back > 0)
  {
    sz prev = text.prev_char_boundary(back);
    assert(prev < back);
    back = prev;
  }
  assert(text.next_char_boundary(3) == 4, "truncated 3-byte E2 is one byte");
  assert(text.prev_char_boundary(5) == 4, "stray continuation 82 is one byte");

  // Rendering decode never stalls and consumes every byte exactly once.
  CharIter it = text.chars_from(0);
  uint cp;
  sz start;
  sz n;
  sz total = 0;
  while (it.next(&cp, &start, &n))
  {
    assert(start == total);
    total += n;
  }
  assert(total == bad.len);

  // Deleting everything one character at a time ends empty and never underflows.
  sz end = text.len();
  while (end > 0)
  {
    sz prev = text.prev_char_boundary(end);
    assert(prev < end);
    text.delete(prev, end);
    end = prev;
  }
  assert(text.len() == 0);

  // A run of stray continuation bytes longer than the boundary fast-path window.
  char[] run = { 'x', 0x80, 0x80, 0x80, 0x80, 0x80, 0x80, 0x80, 0x80, 0x80, 0x80, 'y' };
  text.append_bytes(run);
  assert(text.next_char_boundary(0) == 1);
  assert(text.next_char_boundary(5) == 6, "from inside the run, the next byte is a unit");
  assert(text.prev_char_boundary(11) == 10);
  assert(text.prev_char_boundary(12) == 11);
  assert(text.next_char_boundary(11) == 12);
}

fn void test_utf8_truncate_len_respects_boundaries() @test
{
  // 4 x 4-byte emoji = 16 bytes; truncating to 15 must back off to 12.
  String emojis = "\U0001F600\U0001F600\U0001F600\U0001F600";
  assert(emojis.len == 16);
  assert(utf8_truncate_len(emojis.ptr, (int)emojis.len, 15) == 12);

  // 5 x 3-byte chars = 15 bytes + 1 ASCII = 16 bytes; 15 is an exact boundary.
  String three = "\u2603\u2603\u2603\u2603\u2603x";
  assert(three.len == 16);
  assert(utf8_truncate_len(three.ptr, (int)three.len, 15) == 15);

  // 14 ASCII + 2-byte char = 16 bytes; truncating to 15 must back off to 14.
  String two = "0123456789abcd\u00E9";
  assert(two.len == 16);
  assert(utf8_truncate_len(two.ptr, (int)two.len, 15) == 14);

  // platform_compose_apply_utf8 must also truncate on a valid UTF-8 boundary.
  CubKeyResult res;
  assert(platform_compose_apply_utf8(0, emojis.ptr, (int)emojis.len, &res));
  assert(res.text_len == 12);
}

