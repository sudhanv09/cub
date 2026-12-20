module cub;
import std;
import std::core::dstring;

extern fn CInt t_mkdir(ZString path, uint mode) @cname("mkdir");
extern fn CInt t_rmdir(ZString path) @cname("rmdir");
extern fn CInt t_chmod(ZString path, uint mode) @cname("chmod");

fn long t_ins(long b, long pos, String s) => cub_buf_insert(b, pos, s.ptr, (long)s.len);
fn long t_find(long b, String needle, long from, int flags) => cub_buf_find(b, needle.ptr, (long)needle.len, from, flags);

fn String t_read_all(long b)
{
  long n = cub_buf_len(b);
  char[] out = mem::temp_array(char, n + 1);
  long got = cub_buf_read(b, 0, n, out.ptr);
  assert(got == n, "read_all short");
  return (String)out[:(sz)n];
}

// Plain byte vector oracle (DString.delete copies overlapping ranges with memcpy).
struct TOracle
{
  char[] data;
  sz len;
}

fn String TOracle.str_view(&self) => (String)self.data[:self.len];

fn void TOracle.insert(&self, sz pos, String s)
{
  if (self.len + s.len > self.data.len)
  {
    char[] grown = mem::new_array(char, (self.len + s.len) * 2);
    mem::copy(grown.ptr, self.data.ptr, self.len);
    if (self.data.len > 0) free(self.data);
    self.data = grown;
  }
  mem::move(&self.data[pos + s.len], &self.data[pos], self.len - pos);
  mem::copy(&self.data[pos], s.ptr, s.len);
  self.len += s.len;
}

fn void TOracle.delete(&self, sz start, sz n)
{
  mem::move(&self.data[start], &self.data[start + n], self.len - start - n);
  self.len -= n;
}

fn void t_expect(long b, TOracle* oracle, String where)
{
  String all = t_read_all(b);
  String want = oracle.str_view();
  assert(all == want, "buffer != oracle (%s)", where);
}

struct TRng
{
  ulong s;
}

fn ulong TRng.next(&self)
{
  self.s ^= self.s << 13;
  self.s ^= self.s >> 7;
  self.s ^= self.s << 17;
  return self.s;
}

fn long TRng.below(&self, long n) => n <= 0 ? 0 : (long)(self.next() % (ulong)n);

fn void test_api_text_bad_handles() @test
{
  assert(cub_buf_free(0) == CUB_E_BAD_HANDLE);
  assert(cub_buf_free(999) == CUB_E_BAD_HANDLE);
  assert(cub_buf_len(-1) == CUB_E_BAD_HANDLE);
  assert(cub_buf_len(1000) == CUB_E_BAD_HANDLE);
  assert(cub_buf_line_count(77) == CUB_E_BAD_HANDLE);
  assert(cub_buf_line_to_byte(77, 0) == CUB_E_BAD_HANDLE);
  assert(cub_buf_byte_to_line(77, 0) == CUB_E_BAD_HANDLE);
  assert(cub_buf_char_index(77, 0) == CUB_E_BAD_HANDLE);
  assert(cub_buf_char_to_byte(77, 0) == CUB_E_BAD_HANDLE);
  assert(cub_buf_next_char(77, 0) == CUB_E_BAD_HANDLE);
  assert(cub_buf_prev_char(77, 0) == CUB_E_BAD_HANDLE);
  assert(t_ins(77, 0, "x") == CUB_E_BAD_HANDLE);
  assert(cub_buf_delete(77, 0, 0) == CUB_E_BAD_HANDLE);
  assert(cub_buf_read(77, 0, 0, null) == CUB_E_BAD_HANDLE);
  assert(t_find(77, "x", 0, 0) == CUB_E_BAD_HANDLE);
  assert(cub_file_load(77, "a".ptr, 1) == CUB_E_BAD_HANDLE);
  assert(cub_file_write(77, "a".ptr, 1, -1) == CUB_E_BAD_HANDLE);

  long b = cub_buf_new();
  assert(b > 0);
  assert(cub_buf_free(b) == CUB_OK);
  assert(cub_buf_free(b) == CUB_E_BAD_HANDLE, "double free");
  assert(cub_buf_len(b) == CUB_E_BAD_HANDLE, "use after free");
}

fn void test_api_text_ranges() @test
{
  long b = cub_buf_new();
  defer cub_buf_free(b);
  assert(t_ins(b, 0, "héllo\nworld") == CUB_OK);
  long len = cub_buf_len(b);
  assert(len == 12);

  assert(t_ins(b, len + 1, "x") == CUB_E_RANGE);
  assert(t_ins(b, -1, "x") == CUB_E_RANGE);
  assert(cub_buf_insert(b, 0, "x".ptr, -1) == CUB_E_RANGE);
  assert(t_ins(b, len, "") == CUB_OK);
  assert(cub_buf_len(b) == len);

  assert(cub_buf_delete(b, -1, 2) == CUB_E_RANGE);
  assert(cub_buf_delete(b, 3, 2) == CUB_E_RANGE);
  assert(cub_buf_delete(b, 0, len + 1) == CUB_E_RANGE);
  assert(cub_buf_delete(b, 2, 2) == CUB_OK);
  assert(cub_buf_len(b) == len);

  char[4] out;
  assert(cub_buf_read(b, len + 1, 1, &out) == CUB_E_RANGE);
  assert(cub_buf_read(b, -1, 1, &out) == CUB_E_RANGE);
  assert(cub_buf_read(b, 0, -1, &out) == CUB_E_RANGE);
  assert(cub_buf_read(b, len, 4, &out) == 0);
  assert(cub_buf_read(b, len - 2, 4, &out) == 2, "read clamps to buffer end");
  assert((String)out[:2] == "ld");
  assert(cub_buf_read(b, 0, 3, &out) == 3);
  assert((String)out[:3] == "h\xc3\xa9");

  assert(cub_buf_line_to_byte(b, -1) == CUB_E_RANGE);
  assert(cub_buf_byte_to_line(b, len + 1) == CUB_E_RANGE);
  assert(cub_buf_byte_to_line(b, -1) == CUB_E_RANGE);
  assert(cub_buf_char_index(b, len + 1) == CUB_E_RANGE);
  assert(cub_buf_char_to_byte(b, 12) == CUB_E_RANGE, "11 chars in 12 bytes");
  assert(cub_buf_char_to_byte(b, -1) == CUB_E_RANGE);
  assert(cub_buf_next_char(b, len + 1) == CUB_E_RANGE);
  assert(cub_buf_prev_char(b, -1) == CUB_E_RANGE);
  assert(t_find(b, "", 0, 0) == CUB_E_INVALID);
  assert(t_find(b, "l", -1, 0) == CUB_E_RANGE);
}

fn void test_api_text_queries() @test
{
  long b = cub_buf_new();
  defer cub_buf_free(b);
  assert(cub_buf_line_count(b) == 1);
  assert(cub_buf_len(b) == 0);
  // bytes: h(0) é(1,2) l(3) \n(4) w(5) ö(6,7) \n(8) end 9
  assert(t_ins(b, 0, "h\u00e9l\nw\u00f6\n") == CUB_OK);
  assert(cub_buf_len(b) == 9);
  assert(cub_buf_line_count(b) == 3);
  assert(cub_buf_line_to_byte(b, 0) == 0);
  assert(cub_buf_line_to_byte(b, 1) == 5);
  assert(cub_buf_line_to_byte(b, 2) == 9);
  assert(cub_buf_line_to_byte(b, 50) == 9, "clamps");
  assert(cub_buf_byte_to_line(b, 4) == 0);
  assert(cub_buf_byte_to_line(b, 5) == 1);
  assert(cub_buf_byte_to_line(b, 9) == 2);
  assert(cub_buf_char_index(b, 0) == 0);
  assert(cub_buf_char_index(b, 3) == 2);
  assert(cub_buf_char_index(b, 9) == 7);
  assert(cub_buf_char_to_byte(b, 2) == 3);
  assert(cub_buf_char_to_byte(b, 7) == 9);
  assert(cub_buf_next_char(b, 1) == 3);
  assert(cub_buf_next_char(b, 9) == 9);
  assert(cub_buf_prev_char(b, 3) == 1);
  assert(cub_buf_prev_char(b, 0) == 0);
  assert(cub_buf_delete(b, 0, 9) == CUB_OK);
  assert(cub_buf_len(b) == 0);
  assert(cub_buf_line_count(b) == 1);
}

fn void test_api_text_random_edits_vs_oracle() @test
{
  @pool()
  {
    long b = cub_buf_new();
    defer cub_buf_free(b);
    TOracle oracle;
    defer if (oracle.data.len > 0) free(oracle.data);
    TRng rng = { 0x9E3779B97F4A7C15 };
    String[] pieces = { "a", "hello world ", "\n", "h\u00e9llo\n", "\u4e2d\u6587", "x\ny\nz", "0123456789abcdef0123456789abcdef", "\u00f6" };

    for (int step = 0; step < 1500; step++)
    {
      long len = (long)oracle.len;
      if (len > 0 && rng.below(10) < 4)
      {
        long s = rng.below(len + 1);
        long e = s + rng.below(len - s + 1 > 300 ? 300 : len - s + 1);
        assert(cub_buf_delete(b, s, e) == CUB_OK);
        if (s < e) oracle.delete(s, e - s);
      }
      else
      {
        // Insert at a character boundary so the oracle stays valid UTF-8.
        long pos = rng.below(len + 1);
        pos = cub_buf_next_char(b, pos);
        if (pos > 0 && rng.below(2) == 0) pos = cub_buf_prev_char(b, pos);
        String p = pieces[(sz)rng.below(8)];
        if (rng.below(8) == 0)
        {
          // A big chunk to force many leaves.
          DString big = dstring::new(mem);
          defer big.free();
          for (int i = 0; i < 700; i++) big.append(p);
          assert(cub_buf_insert(b, pos, big.str_view().ptr, (long)big.len()) == CUB_OK);
          oracle.insert(pos, big.str_view());
        }
        else
        {
          assert(t_ins(b, pos, p) == CUB_OK);
          oracle.insert(pos, p);
        }
      }
      assert(cub_buf_len(b) == (long)oracle.len, "len at step %d", step);
      if (step % 50 == 0)
      {
        t_expect(b, &oracle, "periodic");
        String all = oracle.str_view();
        long lines = 1;
        foreach (c : all) if (c == '\n') lines++;
        assert(cub_buf_line_count(b) == lines, "line count at step %d", step);
        long cc = 0;
        foreach (c : all) if ((c & 0xC0) != 0x80) cc++;
        assert(cub_buf_char_index(b, (long)all.len) == cc);
        assert(cub_buf_char_to_byte(b, cc) == (long)all.len);
        // Partial read with clamping.
        long len2 = (long)all.len;
        if (len2 > 10)
        {
          long rs = rng.below(len2);
          char[64] part;
          long got = cub_buf_read(b, rs, 64, &part);
          long want = len2 - rs < 64 ? len2 - rs : 64;
          assert(got == want);
          assert((String)part[:(sz)got] == all[(sz)rs:(sz)got]);
        }
      }
    }
    t_expect(b, &oracle, "final");
    assert(cub_buf_len(b) > 4096, "test should exercise multi-leaf text");
  };
}

fn void test_api_text_find() @test
{
  long b = cub_buf_new();
  defer cub_buf_free(b);
  // Needle straddles the 1024-byte leaf boundary: starts at 1020.
  DString d = dstring::new(mem);
  defer d.free();
  for (int i = 0; i < 3000; i++) d.append_char('.');
  String text = d.str_view();
  assert(cub_buf_insert(b, 0, text.ptr, (long)text.len) == CUB_OK);
  assert(t_ins(b, 1020, "NeEdLe") == CUB_OK);
  assert(t_ins(b, 2040, "needle") == CUB_OK);
  assert(t_ins(b, 3000, "needle") == CUB_OK);

  assert(t_find(b, "NeEdLe", 0, 0) == 1020, "across leaf boundary");
  assert(t_find(b, "needle", 0, 0) == 2040, "case-sensitive skips NeEdLe");
  assert(t_find(b, "needle", 0, CUB_FIND_CASE_FOLD) == 1020);
  assert(t_find(b, "NEEDLE", 0, CUB_FIND_CASE_FOLD) == 1020);
  assert(t_find(b, "NeEdLe", 1021, CUB_FIND_CASE_FOLD) == 2040, "forward from > match start");
  assert(t_find(b, "needle", 2040, 0) == 2040, "forward is >= from");
  assert(t_find(b, "needle", 2041, 0) == 3000);
  assert(t_find(b, "needle", 3001, 0) == CUB_E_NOT_FOUND);
  assert(t_find(b, "zzz", 0, 0) == CUB_E_NOT_FOUND);
  assert(t_find(b, "needle", 99999, 0) == CUB_E_NOT_FOUND);

  assert(t_find(b, "needle", 99999, CUB_FIND_BACKWARD) == 3000, "backward from past end");
  assert(t_find(b, "needle", 3000, CUB_FIND_BACKWARD) == 2040, "backward is < from");
  assert(t_find(b, "needle", 3001, CUB_FIND_BACKWARD) == 3000);
  assert(t_find(b, "needle", 2040, CUB_FIND_BACKWARD) == CUB_E_NOT_FOUND);
  assert(t_find(b, "needle", 2040, CUB_FIND_BACKWARD | CUB_FIND_CASE_FOLD) == 1020, "backward fold across boundary");
  assert(t_find(b, "needle", 1020, CUB_FIND_BACKWARD | CUB_FIND_CASE_FOLD) == CUB_E_NOT_FOUND);
  assert(t_find(b, "needle", 0, CUB_FIND_BACKWARD) == CUB_E_NOT_FOUND);
  // A match that starts before `from` but ends after it still counts.
  assert(t_find(b, "needle", 1023, CUB_FIND_BACKWARD | CUB_FIND_CASE_FOLD) == 1020);

  // Overlapping matches pick the right one in both directions.
  long c = cub_buf_new();
  defer cub_buf_free(c);
  assert(t_ins(c, 0, "aaaa") == CUB_OK);
  assert(t_find(c, "aa", 1, 0) == 1);
  assert(t_find(c, "aa", 4, CUB_FIND_BACKWARD) == 2);
  assert(t_find(c, "aa", 3, CUB_FIND_BACKWARD) == 2);
  assert(t_find(c, "aa", 2, CUB_FIND_BACKWARD) == 1);
  assert(t_find(c, "aaaaa", 0, 0) == CUB_E_NOT_FOUND);
  // Case folding is ASCII only.
  long u = cub_buf_new();
  defer cub_buf_free(u);
  assert(t_ins(u, 0, "\u00c9x") == CUB_OK);
  assert(t_find(u, "\u00e9", 0, CUB_FIND_CASE_FOLD) == CUB_E_NOT_FOUND);
  assert(t_find(u, "\u00c9X", 0, CUB_FIND_CASE_FOLD) == 0);
}

fn void test_api_files() @test
{
  String dir = "build/api_text_test_tmp";
  String sub = "build/api_text_test_tmp/sub";
  String fa  = "build/api_text_test_tmp/b.txt";
  String fb  = "build/api_text_test_tmp/a.txt";
  String fm  = "build/api_text_test_tmp/mode.txt";
  // Clean any leftovers from an aborted run.
  (void)cub_file_remove(fa.ptr, (long)fa.len);
  (void)cub_file_remove(fb.ptr, (long)fb.len);
  (void)cub_file_remove(fm.ptr, (long)fm.len);
  (void)t_rmdir("build/api_text_test_tmp/sub");
  (void)t_rmdir("build/api_text_test_tmp");
  assert(t_mkdir("build/api_text_test_tmp", 0o755) == 0);
  assert(t_mkdir("build/api_text_test_tmp/sub", 0o755) == 0);

  long b = cub_buf_new();
  defer cub_buf_free(b);

  CubStat st;
  assert(cub_file_stat(fa.ptr, (long)fa.len, &st) == CUB_OK);
  assert(st.exists == 0);

  assert(cub_file_load(b, fa.ptr, (long)fa.len) == CUB_E_NOT_FOUND);
  assert(t_ins(b, 0, "keep me") == CUB_OK);
  assert(cub_file_load(b, fa.ptr, (long)fa.len) == CUB_E_NOT_FOUND);
  assert(cub_file_load(b, sub.ptr, (long)sub.len) == CUB_E_IS_DIR);
  assert(t_read_all(b) == "keep me", "failed load leaves buffer unchanged");

  // Write, stat, reload.
  assert(cub_file_write(b, fa.ptr, (long)fa.len, -1) == CUB_OK);
  assert(cub_file_stat(fa.ptr, (long)fa.len, &st) == CUB_OK);
  assert(st.exists == 1 && st.is_dir == 0 && st.size == 7 && st.mtime_ns > 0);
  assert(cub_file_stat(sub.ptr, (long)sub.len, &st) == CUB_OK);
  assert(st.exists == 1 && st.is_dir == 1);

  assert(t_ins(b, 7, "!\n\u00e9") == CUB_OK);
  assert(cub_file_write(b, fb.ptr, (long)fb.len, -1) == CUB_OK);
  long c = cub_buf_new();
  defer cub_buf_free(c);
  assert(cub_file_load(c, fb.ptr, (long)fb.len) == CUB_OK);
  assert(t_read_all(c) == "keep me!\n\u00e9");
  assert(cub_file_load(c, fa.ptr, (long)fa.len) == CUB_OK);
  assert(t_read_all(c) == "keep me", "load replaces contents");

  // Overwrite preserves mode.
  assert(cub_file_write(b, fm.ptr, (long)fm.len, -1) == CUB_OK);
  assert(t_chmod("build/api_text_test_tmp/mode.txt", 0o600) == 0);
  assert(cub_file_write(c, fm.ptr, (long)fm.len, -1) == CUB_OK);
  assert(cub_file_stat(fm.ptr, (long)fm.len, &st) == CUB_OK);
  assert(st.mode == 0o600, "mode %o", st.mode);
  assert(st.size == 7);

  // Directory listing: sorted by name, dirs suffixed, no . / .. / temp files.
  char[256] out;
  long n = cub_dir_list(dir.ptr, (long)dir.len, &out, 256);
  String want = "a.txt\nb.txt\nmode.txt\nsub/";
  assert(n == (long)want.len, "len %d", n);
  assert((String)out[:(sz)n] == want);
  char[4] small = { 'Z', 'Z', 'Z', 'Z' };
  assert(cub_dir_list(dir.ptr, (long)dir.len, &small, 4) == (long)want.len, "too small cap returns full length");
  assert((String)small[:4] == "ZZZZ", "nothing copied when it does not fit");
  assert(cub_dir_list(sub.ptr, (long)sub.len, &out, 256) == 0, "empty dir");
  assert(cub_dir_list(fa.ptr, (long)fa.len, &out, 256) == CUB_E_IS_DIR, "file is not a directory");
  String nope = "build/api_text_test_tmp/nope";
  assert(cub_dir_list(nope.ptr, (long)nope.len, &out, 256) == CUB_E_NOT_FOUND);

  // Remove.
  assert(cub_file_remove(fa.ptr, (long)fa.len) == CUB_OK);
  assert(cub_file_remove(fa.ptr, (long)fa.len) == CUB_E_NOT_FOUND);
  assert(cub_file_remove(sub.ptr, (long)sub.len) == CUB_E_IS_DIR);
  assert(cub_file_stat(fa.ptr, (long)fa.len, &st) == CUB_OK && st.exists == 0);

  assert(cub_file_remove(fb.ptr, (long)fb.len) == CUB_OK);
  assert(cub_file_remove(fm.ptr, (long)fm.len) == CUB_OK);
  assert(t_rmdir("build/api_text_test_tmp/sub") == 0);
  assert(t_rmdir("build/api_text_test_tmp") == 0);
}

// Backward find searches doubling windows ending at `from`, overlapping by needle.len - 1.
// Needles are placed on and around the window edges (including straddling them) and the
// result must always be the last start before `from`, as a plain scan would give.
fn void test_api_text_find_backward_window_edges() @test
{
  const long LEN = 210_000;
  const long FROM = 200_000;
  const long N = 5; // "ab#Cd"
  // Windows for FROM: [lo1, hi) of 64 KiB, then [lo2, lo1 + N - 1) of 128 KiB, then the rest.
  long hi = FROM + N - 1;
  long lo1 = hi - 64 * 1024;
  long lo2 = lo1 + N - 1 - 128 * 1024;
  assert(lo2 > 0, "the third window must be reached");
  long[] cands = {
    lo1 - 1 - N, lo1 - N, lo1 - N + 1, lo1 - 2, lo1 - 1, lo1, lo1 + 1, // around the first edge
    lo2 - 1, lo2, lo2 + 1, lo2 + N - 1, 0, 3,                           // second edge / start
    FROM - N, FROM - 1, FROM, FROM + 1,                                 // around `from`
  };

  char[] text = mem::new_array(char, LEN);
  defer free(text);
  foreach (fold : (bool[]){ false, true })
  {
    int flags = CUB_FIND_BACKWARD | (fold ? CUB_FIND_CASE_FOLD : 0);
    String placed = fold ? "AB#cD" : "ab#Cd";
    String query = "ab#Cd";
    // Each candidate alone, then every pair of non-overlapping ones.
    for (usz i = 0; i < cands.len; i++)
    {
      for (usz j = i; j < cands.len; j++)
      {
        long p = cands[i];
        long q = cands[j];
        if (i != j && p - q < N && q - p < N) continue;
        mem::set(text.ptr, '.', LEN);
        mem::copy(&text[p], placed.ptr, N);
        mem::copy(&text[q], placed.ptr, N);
        long b = cub_buf_new();
        defer cub_buf_free(b);
        assert(cub_buf_insert(b, 0, text.ptr, LEN) == CUB_OK);

        long last = p > q ? p : q;
        long first = p > q ? q : p;
        long want = last < FROM ? last : (first < FROM ? first : CUB_E_NOT_FOUND);
        assert(t_find(b, query, FROM, flags) == want, "last match before from");
      }
    }
  }
}
