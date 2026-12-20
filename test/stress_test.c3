module cub;
import std;
import std::core::dstring;
import std::os::posix;
import std::io::path;

// Stress tests for TextBuf and file IO. Helpers (Rng, assert_buf_matches,
// check_node, oracle_*) live in rope_test.c3.

// ---------------------------------------------------------------------------
// TextBuf
// ---------------------------------------------------------------------------

// A single line longer than one leaf: col must count from the line start,
// not from the start of the leaf containing byte_pos.
fn void test_stress_col_across_leaves() @test
{
  TextBuf buf;
  defer buf.free();
  String s = "0123456789abcdefXYZ"; // 19 bytes, one line, spans 2 leaves
  buf.append(s);
  for (sz pos = 0; pos <= s.len; pos++)
  {
    LineCol lc = buf.byte_to_line_col(pos);
    assert(lc.line == 0, "line should be 0");
    assert(lc.col == pos, "col %d expected at byte %d, got %d", pos, pos, lc.col);
  }
}

fn void fill_random(Rng* rng, char[] out)
{
  foreach (&c : out)
  {
    ulong r = rng.next() % 32;
    if (r == 0)
    {
      *c = '\n';
    }
    else if (r == 1)
    {
      *c = '\t';
    }
    else
    {
      *c = (char)('a' + (r % 26));
    }
  }
}

// Long random workload with multi-leaf inserts. Checks text, structure,
// line_to_byte, iter_from and slice_alloc against a DString oracle.
// byte_to_line_col is covered separately so its failure doesn't mask others.
fn void test_stress_rope_random_large() @test
{
  TextBuf buf;
  defer buf.free();
  DString oracle = dstring::new(mem);
  defer oracle.free();

  Rng rng = { .state = 0x9E3779B97F4A7C15 };
  char[400] tmp;

  for (int step = 0; step < 60_000; step++)
  {
    sz len   = oracle.len();
    ulong roll = rng.next() % 100;
    // Keep the document between ~0 and ~8KB so full checks stay cheap.
    bool grow = len < 4096 ? roll < 60 : roll < 35;
    if (len == 0 || grow)
    {
      sz n = (sz)(rng.next() % (ulong)tmp.len);
      fill_random(&rng, tmp[:n]);
      sz pos = (sz)(rng.next() % (ulong)(len + 1));
      buf.insert_bytes(pos, tmp[:n]);
      oracle.insert_at(pos, (String)tmp[:n]);
    }
    else
    {
      sz a = (sz)(rng.next() % (ulong)(len + 1));
      sz k = (sz)(rng.next() % 300);
      sz b = a + k > len ? len : a + k;
      buf.delete(a, b);
      if (b > a) oracle.delete(a, b - a);
    }

    String view = oracle.str_view();
    assert(buf.len() == view.len, "len mismatch at step %d", step);

    if (step % 64 == 0) assert_buf_matches(&buf, view);

    sz probe_line = (sz)(rng.next() % (ulong)(buf.line_count() + 1));
    assert(buf.line_to_byte(probe_line) == oracle_line_to_byte(view, probe_line), "line_to_byte mismatch at step %d", step);

    sz a = (sz)(rng.next() % (ulong)(view.len + 1));
    sz b = (sz)(rng.next() % (ulong)(view.len + 1));
    if (a > b) @swap(a, b);
    char[] got = buf.slice_alloc(a, b);
    defer if (got.len > 0) free(got);
    assert((String)got == view[a:b - a], "slice_alloc mismatch at step %d", step);
  }
  assert_buf_matches(&buf, oracle.str_view());
}

fn void test_stress_rope_line_col_random() @test
{
  TextBuf buf;
  defer buf.free();
  DString oracle = dstring::new(mem);
  defer oracle.free();

  Rng rng = { .state = 0x1234_5678_9ABC_DEF1 };
  char[200] tmp;
  for (int i = 0; i < 40; i++)
  {
    sz n = (sz)(rng.next() % (ulong)tmp.len);
    fill_random(&rng, tmp[:n]);
    sz pos = (sz)(rng.next() % (ulong)(oracle.len() + 1));
    buf.insert_bytes(pos, tmp[:n]);
    oracle.insert_at(pos, (String)tmp[:n]);
  }
  String view = oracle.str_view();
  for (sz pos = 0; pos <= view.len; pos++)
  {
    LineCol got = buf.byte_to_line_col(pos);
    LineCol exp = oracle_byte_to_line_col(view, pos);
    assert(got.line == exp.line, "line mismatch at byte %d", pos);
    assert(got.col == exp.col, "col mismatch at byte %d: got %d want %d", pos, got.col, exp.col);
  }
}

// Shapes an editor meets in the wild.
fn void test_stress_degenerate_shapes() @test
{
  // Only newlines.
  {
    TextBuf buf;
    defer buf.free();
    for (int i = 0; i < 10_000; i++) buf.append_char('\n');
    assert(buf.line_count() == 10_001);
    for (sz l = 0; l <= 10_001; l += 97)
    {
      sz want = l <= 10_000 ? l : 10_000;
      assert(buf.line_to_byte(l) == want, "newline-only line_to_byte(%d)", l);
    }
    // Delete them all one by one from the front (worst case for leaf churn).
    while (buf.len() > 0) buf.delete(0, 1);
    assert_buf_matches(&buf, "");
    assert(buf.line_count() == 1);
  }

  // One 200KB line, no newline.
  {
    TextBuf buf;
    defer buf.free();
    DString s = dstring::new(mem);
    defer s.free();
    for (int i = 0; i < 200_000; i++) s.append_char((char)('a' + i % 26));
    buf.append(s.str_view());
    assert(buf.line_count() == 1);
    assert(buf.line_to_byte(1) == 200_000);
    assert_buf_matches(&buf, s.str_view());
  }

  // CRLF: '\r' is a normal byte to the rope; lines are split on '\n' only.
  {
    TextBuf buf;
    defer buf.free();
    buf.append("a\r\nbb\r\nccc\r\n");
    assert(buf.line_count() == 4);
    assert(buf.line_to_byte(1) == 3);
    assert(buf.line_to_byte(2) == 7);
  }
}

// Bulk insert and full-buffer cut at the TextBuf level.
fn void test_stress_large_paste_and_cut() @test
{
  TextBuf text;
  defer text.free();

  char[] big = mem::new_array(char, 1 << 20);
  defer free(big);
  Rng rng = { .state = 42 };
  fill_random(&rng, big);

  text.append("head\ntail\n");
  text.insert_bytes(5, big);
  assert(text.len() == big.len + 10);

  char[] cut = text.slice_alloc(0, text.len());
  defer free(cut);
  text.delete(0, text.len());
  assert(cut.len == big.len + 10);
  assert((String)cut[5:big.len] == (String)big);
  assert(text.len() == 0);
  assert_buf_matches(&text, "");
}

// ---------------------------------------------------------------------------
// IO
// ---------------------------------------------------------------------------

fn void test_stress_save_load_binary_roundtrip() @test
{
  String path = "build/__cub_stress_binary__.bin";
  defer (void)file::delete(path);

  char[] data = mem::new_array(char, 3 << 20);
  defer free(data);
  Rng rng = { .state = 7 };
  foreach (&c : data) *c = (char)rng.next(); // NUL, \r, invalid UTF-8, ...

  TextBuf w;
  defer w.free();
  w.append_bytes(data);
  write_text_atomic(&w, path)!!;

  char[] disk = file::load(mem, path)!!;
  defer free(disk);
  assert(disk.len == data.len, "saved size %d != %d", disk.len, data.len);
  assert((String)disk == (String)data, "saved bytes differ");

  TextBuf r;
  defer r.free();
  r.load_bytes(disk);
  assert(r.len() == data.len);
  assert_buf_matches(&r, (String)data);
}

fn void test_stress_load_empty_file() @test
{
  String path = "build/__cub_stress_empty__.txt";
  defer (void)file::delete(path);
  {
    File f = file::open(path, "wb")!!;
    (void)f.close();
  }
  char[] bytes = file::load(mem, path)!!;
  defer free(bytes);
  TextBuf t;
  defer t.free();
  t.load_bytes(bytes);
  assert(bytes.len == 0);
  assert(t.len() == 0);
  assert(t.line_count() == 1);
  assert(t.next_char_boundary(0) == 0 && t.prev_char_boundary(0) == 0);
  assert_buf_matches(&t, "");
}

fn void test_stress_save_into_missing_directory_fails() @test
{
  TextBuf t;
  defer t.free();
  t.append("x");
  if (catch write_text_atomic(&t, "build/__no_such_dir__/x.txt")) return;
  assert(false, "save into missing directory should fail");
}

fn void test_atomic_save_preserves_mode_and_symlink() @test => @pool()
{
  String target = "build/__cub_atomic_target__.sh";
  String link   = "build/__cub_atomic_link__.sh";
  defer (void)file::delete(link);
  defer (void)file::delete(target);

  TextBuf initial;
  defer initial.free();
  initial.append("#!/bin/sh\necho old\n");
  write_text_atomic(&initial, target)!!;
  assert(posix::chmod(target.zstr_tcopy(), 0o755) == 0);
  assert(posix::symlink("__cub_atomic_target__.sh", link.zstr_tcopy()) == 0);

  // Save through the symlink.
  TextBuf text;
  defer text.free();
  text.append("#!/bin/sh\necho new\n");
  write_text_atomic(&text, link)!!;

  // Symlink must still be a symlink, and executable bits must survive.
  assert(path::is_link(path::tnew(link)!!));
  assert(cub_get_file_mode(target.zstr_tcopy()) == 0o755);

  char[] disk = file::load(mem, target)!!;
  defer free(disk);
  assert((String)disk == "#!/bin/sh\necho new\n");
}

fn void test_parent_dir_of() @test
{
  assert(parent_dir_of("a.txt") == ".");
  assert(parent_dir_of("/a.txt") == "/");
  assert(parent_dir_of("d/a.txt") == "d");
  assert(parent_dir_of("/x/y/a.txt") == "/x/y");
}
