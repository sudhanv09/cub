module cub;
import std;
import std::core::dstring;

fn String buf_text(Buffer* b) => (String)b.text.slice_alloc(0, b.text.len());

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

  Buffer b;
  defer b.free();
  b.text.load_bytes(bytes);

  CharIter it = b.text.chars_from(MAX_LEAF_BYTES - 2);
  uint cp;
  sz start;
  sz n;
  assert(it.next(&cp, &start, &n) && cp == 'a');
  assert(it.next(&cp, &start, &n));
  assert(cp == 0xE9 && start == MAX_LEAF_BYTES - 1 && n == 2, "cp=%x start=%d n=%d", cp, start, n);
  assert(it.next(&cp, &start, &n) && cp == 'a' && start == MAX_LEAF_BYTES + 1);
  assert(!it.next(&cp, &start, &n));

  b.point = MAX_LEAF_BYTES + 1;
  b.backspace();
  assert(b.text.len() == MAX_LEAF_BYTES, "backspace must remove both bytes of é");
  char[] left = b.text.slice_alloc(0, b.text.len());
  defer free(left);
  foreach (c : left) assert(c == 'a', "only the two bytes of é may be removed");
  check_node(b.text.root, true);
}

fn void test_utf8_buffer_editing() @test
{
  Buffer b;
  defer b.free();
  b.insert_bytes("aé€😀b"); // 1 + 2 + 3 + 4 + 1 bytes

  sz[] back = { 10, 6, 3, 1, 0 };
  b.point = 11;
  foreach (want : back)
  {
    b.move_left();
    assert(b.point == want, "move_left stopped at %d, want %d", b.point, want);
  }
  sz[] fwd = { 1, 3, 6, 10, 11 };
  foreach (want : fwd)
  {
    b.move_right();
    assert(b.point == want, "move_right stopped at %d, want %d", b.point, want);
  }

  b.point = 10; // before 'b'
  b.backspace(); // removes 😀
  String t1 = buf_text(&b);
  defer free(t1);
  assert(t1 == "aé€b");
  assert(b.point == 6);

  b.point = 1;
  b.delete_forward(); // removes é
  String t2 = buf_text(&b);
  defer free(t2);
  assert(t2 == "a€b");

  // Shift-selecting one character covers all of its bytes.
  b.point = 1;
  b.move_right(true);
  char[] sel = b.copy_selection();
  defer free(sel);
  assert((String)sel == "€");

  b.undo();
  b.undo();
  String t3 = buf_text(&b);
  defer free(t3);
  assert(t3 == "aé€😀b", "undo should restore whole characters");
}

fn void test_utf8_typing_groups_for_undo() @test
{
  Buffer b;
  defer b.free();
  foreach (s : (String[]){ "h", "é", "l", "l", "ö" }) b.insert_bytes(s);
  b.undo();
  assert(b.text.len() == 0, "a typed word with multibyte letters is one undo step");
}

fn void test_utf8_columns_are_characters() @test
{
  Buffer b;
  defer b.free();
  b.text.append("héllo wörld\nabcdefghijkl\n😀😀😀😀😀😀😀");

  // Line starts: 0, 14 ("héllo wörld\n" is 12 chars / 14 bytes), 27.
  b.point = 3; // after "hé"
  b.sync_preferred_col();
  assert(b.point_line_col().col == 2, "col counts characters");
  b.move_down();
  assert(b.point == 14 + 2, "down keeps the character column");
  b.move_down();
  assert(b.point == 27 + 2 * 4, "lands after two emoji");
  assert(b.point_line_col().col == 2);
  b.move_line_end();
  assert(b.point_line_col().col == 7);
  b.move_up();
  assert(b.point == 14 + 7);
  b.move_up();
  assert(b.point == 8, "col 7 on line 0 is after 'w', past the 2-byte é");
}

fn void test_utf8_malformed_bytes_stay_navigable() @test
{
  Buffer b;
  defer b.free();
  // Stray continuation, truncated 3-byte sequence, invalid lead, then a valid é.
  char[] bad = { 'a', 0x80, 'b', 0xE2, 0x82, 'c', 0xFF, 0xC3, 0xA9 };
  b.text.append_bytes(bad);

  sz pos   = 0;
  sz steps = 0;
  while (pos < bad.len)
  {
    sz next = b.text.next_char_boundary(pos);
    assert(next > pos);
    pos = next;
    steps += 1;
  }
  assert(steps == count_chars_slice(bad));

  // Rendering decode never stalls and consumes every byte exactly once.
  CharIter it = b.text.chars_from(0);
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

  // Deleting everything one Backspace at a time ends empty and never underflows.
  b.point = b.text.len();
  while (b.point > 0) b.backspace();
  assert(b.text.len() == 0);

  // A run of stray continuation bytes longer than the boundary fast-path window.
  char[] run = { 'x', 0x80, 0x80, 0x80, 0x80, 0x80, 0x80, 0x80, 0x80, 0x80, 0x80, 'y' };
  b.text.append_bytes(run);
  assert(b.text.next_char_boundary(0) == 11);
  assert(b.text.prev_char_boundary(11) == 0);
  assert(b.text.prev_char_boundary(12) == 11);
  assert(b.text.next_char_boundary(5) == 11, "from inside the run, the next lead is 'y'");
}

fn void test_utf8_prompt_backspace() @test
{
  assert(utf8_last_char_start("") == 0);
  assert(utf8_last_char_start("ab") == 1);
  assert(utf8_last_char_start("aé") == 1);
  assert(utf8_last_char_start("a😀") == 1);
}

fn void test_open_missing_file_starts_new_buffer() @test
{
  String path = "build/__cub_new_file__.txt";
  (void)file::delete(path);
  defer (void)file::delete(path);

  Buffer b;
  defer b.free();
  bool is_new = b.open_file(path)!!;
  assert(is_new);
  assert(b.path == path);
  assert(b.text.len() == 0 && !b.dirty);

  b.insert_bytes("hello\n");
  b.save()!!;
  char[] disk = file::load(mem, path)!!;
  defer free(disk);
  assert((String)disk == "hello\n");

  Buffer again;
  defer again.free();
  assert(!again.open_file(path)!!, "existing file is not new");

  Buffer dir;
  defer dir.free();
  if (catch dir.open_file("build")) return;
  assert(false, "opening a directory must fail");
}
