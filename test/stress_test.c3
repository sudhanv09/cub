module cub;
import std;
import std::core::dstring;

// Stress tests for TextBuf and Buffer. Helpers (Rng, assert_buf_matches,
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

// Bulk paste and full-buffer cut through Buffer.
fn void test_stress_large_paste_and_cut() @test
{
  Buffer buf;
  defer buf.free();

  char[] big = mem::new_array(char, 1 << 20);
  defer free(big);
  Rng rng = { .state = 42 };
  fill_random(&rng, big);

  buf.text.append("head\ntail\n");
  buf.point = 5;
  buf.paste_bytes(big);
  assert(buf.point == 5 + big.len);
  assert(buf.text.len() == big.len + 10);

  buf.select_all();
  char[] cut = buf.cut_selection();
  defer free(cut);
  assert(cut.len == big.len + 10);
  assert((String)cut[5:big.len] == (String)big);
  assert(buf.text.len() == 0);
  assert(buf.point == 0);
  assert_buf_matches(&buf.text, "");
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

  Buffer w;
  defer w.free();
  w.path = path.copy(mem);
  w.text.append_bytes(data);
  w.dirty = true;
  w.save()!!;
  assert(!w.dirty);

  char[] disk = file::load(mem, path)!!;
  defer free(disk);
  assert(disk.len == data.len, "saved size %d != %d", disk.len, data.len);
  assert((String)disk == (String)data, "saved bytes differ");

  Buffer r;
  defer r.free();
  r.load_file(path)!!;
  assert(r.text.len() == data.len);
  assert_buf_matches(&r.text, (String)data);
}

fn void test_stress_load_empty_file() @test
{
  String path = "build/__cub_stress_empty__.txt";
  defer (void)file::delete(path);
  {
    File f = file::open(path, "wb")!!;
    (void)f.close();
  }
  Buffer b;
  defer b.free();
  b.load_file(path)!!;
  assert(b.text.len() == 0);
  assert(b.text.line_count() == 1);
  b.move_down();
  b.move_line_end();
  b.backspace();
  b.delete_forward();
  assert(b.point == 0);
  assert(!b.dirty);
}

fn void test_stress_save_failure_keeps_dirty() @test
{
  Buffer b;
  defer b.free();
  b.path = "build/__no_such_dir__/x.txt".copy(mem);
  b.insert_char('x');
  assert(b.dirty);
  if (catch b.save())
  {
    assert(b.dirty, "failed save must keep the buffer dirty");
    return;
  }
  assert(false, "save into missing directory should fail");
}

// ---------------------------------------------------------------------------
// Buffer command model
// ---------------------------------------------------------------------------

// Reference model of Buffer semantics (byte columns, Emacs-style goal column,
// selection replaced by edits). Deliberately naive: everything is a scan.
struct Model
{
  DString text;
  sz point;
  sz goal;
  bool has_mark;
  sz mark;
  bool dirty;
}

fn sz Model.col(&self, sz pos)
{
  String s = self.text.str_view();
  sz i = pos;
  while (i > 0 && s[i - 1] != '\n') i--;
  return pos - i;
}

fn sz Model.line_of(&self, sz pos)
{
  return oracle_byte_to_line_col(self.text.str_view(), pos).line;
}

fn sz Model.line_count(&self)
{
  return count_newlines((char[])self.text.str_view()) + 1;
}

fn sz Model.line_start(&self, sz line)
{
  return oracle_line_to_byte(self.text.str_view(), line);
}

fn sz Model.line_end(&self, sz line)
{
  if (line + 1 < self.line_count()) return self.line_start(line + 1) - 1;
  return self.text.len();
}

fn Selection Model.sel(&self)
{
  if (!self.has_mark || self.mark == self.point) return {};
  if (self.mark < self.point) return { .active = true, .start = self.mark, .end = self.point };
  return { .active = true, .start = self.point, .end = self.mark };
}

fn bool Model.delete_sel(&self)
{
  Selection s = self.sel();
  self.has_mark = false;
  if (!s.active) return false;
  self.text.delete(s.start, s.end - s.start);
  self.point = s.start;
  self.dirty = true;
  self.goal = self.col(self.point);
  return true;
}

fn void Model.prepare(&self, bool extend)
{
  if (extend)
  {
    if (!self.has_mark)
    {
      self.mark = self.point;
      self.has_mark = true;
    }
  }
  else
  {
    self.has_mark = false;
  }
}

fn void Model.insert(&self, String s)
{
  self.delete_sel();
  self.text.insert_at(self.point, s);
  self.point += s.len;
  self.dirty = true;
  self.goal = self.col(self.point);
}

fn void Model.vertical(&self, sz target)
{
  sz max_line = self.line_count() - 1;
  if (target > max_line) target = max_line;
  sz start = self.line_start(target);
  sz end   = self.line_end(target);
  sz col   = self.goal < end - start ? self.goal : end - start;
  self.point = start + col;
}

fn void test_stress_buffer_model() @test
{
  Buffer buf;
  defer buf.free();
  Model m = { .text = dstring::new(mem) };
  defer m.text.free();
  char[] clip;
  defer if (clip.len > 0) free(clip);

  Rng rng = { .state = 0xDEADBEEFCAFEF00D };

  for (int step = 0; step < 20_000; step++)
  {
    ulong op     = rng.next() % 18;
    bool extend  = rng.next() % 3 == 0;
    if (m.text.len() > 3000 && op <= 2) op = 3;

    switch (op)
    {
      case 0:
        char c = (char)('a' + rng.next() % 26);
        buf.insert_char(c);
        char[1] one = { c };
        m.insert((String)one[:1]);
      case 1:
        buf.insert_char('\n');
        m.insert("\n");
      case 2:
        // a short burst of typing to build long lines
        for (int k = 0; k < 20; k++)
        {
          char c = (char)('A' + rng.next() % 26);
          buf.insert_char(c);
          char[1] one = { c };
          m.insert((String)one[:1]);
        }
      case 3:
        buf.backspace();
        if (!m.delete_sel() && m.point > 0)
        {
          m.text.delete(m.point - 1, 1);
          m.point -= 1;
          m.dirty = true;
          m.goal = m.col(m.point);
        }
      case 4:
        buf.delete_forward();
        if (!m.delete_sel() && m.point < m.text.len())
        {
          m.text.delete(m.point, 1);
          m.dirty = true;
          m.goal = m.col(m.point);
        }
      case 5:
        buf.move_left(extend);
        m.prepare(extend);
        if (m.point > 0)
        {
          m.point -= 1;
          m.goal = m.col(m.point);
        }
      case 6:
        buf.move_right(extend);
        m.prepare(extend);
        if (m.point < m.text.len())
        {
          m.point += 1;
          m.goal = m.col(m.point);
        }
      case 7:
      case 11:
        sz n = op == 7 ? 1 : 7;
        buf.move_up(n, extend);
        m.prepare(extend);
        sz l = m.line_of(m.point);
        m.vertical(l > n ? l - n : 0);
      case 8:
      case 12:
        sz n = op == 8 ? 1 : 7;
        buf.move_down(n, extend);
        m.prepare(extend);
        m.vertical(m.line_of(m.point) + n);
      case 9:
        buf.move_line_start(extend);
        m.prepare(extend);
        m.point = m.line_start(m.line_of(m.point));
        m.goal = 0;
      case 10:
        buf.move_line_end(extend);
        m.prepare(extend);
        m.point = m.line_end(m.line_of(m.point));
        m.goal = m.col(m.point);
      case 13:
        buf.select_all();
        m.mark = 0;
        m.point = m.text.len();
        m.has_mark = m.point > 0;
        m.goal = m.col(m.point);
      case 14:
        char[] got = buf.copy_selection();
        Selection s = m.sel();
        if (s.active)
        {
          assert((String)got == m.text.str_view()[s.start:s.end - s.start], "copy mismatch at step %d", step);
          if (clip.len > 0) free(clip);
          clip = got;
        }
        else
        {
          assert(got.len == 0);
        }
      case 15:
        char[] got = buf.cut_selection();
        Selection s = m.sel();
        if (s.active)
        {
          assert((String)got == m.text.str_view()[s.start:s.end - s.start], "cut mismatch at step %d", step);
          m.delete_sel();
          if (clip.len > 0) free(clip);
          clip = got;
        }
        else
        {
          assert(got.len == 0);
        }
      case 16:
        buf.paste_bytes(clip);
        if (clip.len > 0) m.insert((String)clip);
      case 17:
        buf.clear_selection();
        m.has_mark = false;
    }

    assert(buf.point == m.point, "point %d != model %d after op %d at step %d", buf.point, m.point, op, step);
    assert(buf.preferred_col == m.goal, "goal col %d != model %d after op %d at step %d", buf.preferred_col, m.goal, op, step);
    assert(buf.dirty == m.dirty, "dirty mismatch at step %d", step);
    Selection bs = buf.selection_range();
    Selection ms = m.sel();
    assert(bs.active == ms.active && (!bs.active || (bs.start == ms.start && bs.end == ms.end)), "selection mismatch at step %d", step);
    if (step % 16 == 0) assert_buf_matches(&buf.text, m.text.str_view());
  }
  assert_buf_matches(&buf.text, m.text.str_view());
}
