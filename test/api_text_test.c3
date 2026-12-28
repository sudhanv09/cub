module cub;
import std;
import std::core::dstring;

extern fn CInt t_mkdir(ZString path, uint mode) @cname("mkdir");
extern fn CInt t_rmdir(ZString path) @cname("rmdir");
extern fn CInt t_chmod(ZString path, uint mode) @cname("chmod");
extern fn CInt t_system(char* cmd) @cname("system");
extern fn CInt t_geteuid() @cname("geteuid");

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

fn long t_find_range(long b, String needle, long lo, long hi, int flags) =>
  cub_buf_find_range(b, needle.ptr, (long)needle.len, lo, hi, flags);

fn void test_api_text_find_range() @test
{
  assert(t_find_range(77, "x", 0, 1, 0) == CUB_E_BAD_HANDLE);
  long b = cub_buf_new();
  defer cub_buf_free(b);
  assert(t_ins(b, 0, "xxNeEdLexxneedlexxneedle") == CUB_OK);
  // 0..1: xx, 2..7: NeEdLe, 8..9: xx, 10..15: needle, 16..17: xx, 18..23: needle

  assert(t_find_range(b, "", 0, 10, 0) == CUB_E_INVALID);
  assert(t_find_range(b, "a", -1, 5, 0) == CUB_E_RANGE);
  assert(t_find_range(b, "a", 5, 4, 0) == CUB_E_RANGE);
  assert(t_find_range(b, "needle", 5, 5, 0) == CUB_E_NOT_FOUND);
  assert(t_find_range(b, "needle", 100, 200, 0) == CUB_E_NOT_FOUND);

  // Match must lie strictly inside [lo, hi): partial overlap at either edge is rejected.
  assert(t_find_range(b, "needle", 2, 8, CUB_FIND_CASE_FOLD) == 2);
  assert(t_find_range(b, "needle", 3, 8, CUB_FIND_CASE_FOLD) == CUB_E_NOT_FOUND);
  assert(t_find_range(b, "needle", 2, 7, CUB_FIND_CASE_FOLD) == CUB_E_NOT_FOUND);
  assert(t_find_range(b, "needle", 2, 16, 0) == 10);
  assert(t_find_range(b, "needle", 2, 15, 0) == CUB_E_NOT_FOUND);

  // Backward returns last match fully inside [lo, hi).
  assert(t_find_range(b, "needle", 0, 24, CUB_FIND_BACKWARD) == 18);
  assert(t_find_range(b, "needle", 0, 23, CUB_FIND_BACKWARD) == 10);
  assert(t_find_range(b, "needle", 0, 15, CUB_FIND_BACKWARD) == CUB_E_NOT_FOUND);
  assert(t_find_range(b, "needle", 0, 15, CUB_FIND_BACKWARD | CUB_FIND_CASE_FOLD) == 2);
  assert(t_find_range(b, "needle", 3, 15, CUB_FIND_BACKWARD | CUB_FIND_CASE_FOLD) == CUB_E_NOT_FOUND);
  assert(t_find_range(b, "needle", 10, 999, CUB_FIND_BACKWARD) == 18, "hi clamps to len");

  // Backward search crossing multiple 64 KiB windows inside a bounded sub-range.
  long big = cub_buf_new();
  defer cub_buf_free(big);
  DString d = dstring::new(mem);
  defer d.free();
  for (int i = 0; i < 150000; i++) d.append_char('.');
  assert(cub_buf_insert(big, 0, d.str_view().ptr, (long)d.len()) == CUB_OK);
  assert(t_ins(big, 1000, "TARGET") == CUB_OK);
  assert(t_ins(big, 140000, "TARGET") == CUB_OK);
  assert(t_find_range(big, "TARGET", 500, 139999, CUB_FIND_BACKWARD) == 1000);
  assert(t_find_range(big, "TARGET", 1001, 139999, CUB_FIND_BACKWARD) == CUB_E_NOT_FOUND);
  assert(t_find_range(big, "TARGET", 500, 140006, CUB_FIND_BACKWARD) == 140000);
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
  String want = "a.txt\0b.txt\0mode.txt\0sub/";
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

fn void test_dir_list_newline_name() @test
{
  String dir = "build/api_text_test_tmp2";
  assert(t_system("rm -rf build/api_text_test_tmp2") == 0);
  assert(t_mkdir("build/api_text_test_tmp2", 0o755) == 0);
  long b = cub_buf_new();
  defer cub_buf_free(b);
  assert(t_ins(b, 0, "x") == CUB_OK);
  String a = "build/api_text_test_tmp2/a";
  String nl = "build/api_text_test_tmp2/new\nline.txt";
  assert(cub_file_write(b, a.ptr, (long)a.len, -1) == CUB_OK);
  assert(cub_file_write(b, nl.ptr, (long)nl.len, -1) == CUB_OK);
  char[128] out;
  String want = "a\0new\nline.txt";
  long n = cub_dir_list(dir.ptr, (long)dir.len, &out, 128);
  assert(n == (long)want.len, "len %d", n);
  assert((String)out[:(sz)n] == want);
  assert(t_system("rm -rf build/api_text_test_tmp2") == 0);
}

fn void test_api_file_operations() @test
{
  assert(t_system("rm -rf build/api_fsops_tmp") == 0);
  assert(t_mkdir("build/api_fsops_tmp", 0o700) == 0);
  defer assert(t_system("rm -rf build/api_fsops_tmp") == 0);

  long b = cub_buf_new();
  defer cub_buf_free(b);
  assert(t_ins(b, 0, "hello world\n") == CUB_OK);

  String f = "build/api_fsops_tmp/f.txt";
  assert(cub_file_write(b, f.ptr, (long)f.len, 0o640) == CUB_OK);

  // lstat: regular file.
  CubLstat st;
  assert(cub_file_lstat(f.ptr, (long)f.len, &st) == CUB_OK);
  assert(st.type == CUB_FT_FILE);
  assert(st.mode == 0o640, "mode %o", st.mode);
  assert(st.nlink == 1);
  assert(st.uid >= 0 && st.gid >= 0);
  assert(st.size == 12);
  assert(st.mtime_ns > 0);
  assert(st.target_is_dir == 0);

  String nope = "build/api_fsops_tmp/nope";
  assert(cub_file_lstat(nope.ptr, (long)nope.len, &st) == CUB_E_NOT_FOUND);
  assert(cub_file_lstat(null, 1, &st) == CUB_E_INVALID);
  assert(cub_file_lstat(f.ptr, (long)f.len, null) == CUB_E_INVALID);
  assert(cub_file_lstat(f.ptr, 0, &st) == CUB_E_INVALID);

  // Directories and symlinks.
  String sub = "build/api_fsops_tmp/sub";
  assert(cub_dir_create(sub.ptr, (long)sub.len, 0o755) == CUB_OK);
  assert(cub_dir_create(sub.ptr, (long)sub.len, 0o755) == CUB_E_EXISTS);
  String bad = "build/api_fsops_tmp/no_parent/x";
  assert(cub_dir_create(bad.ptr, (long)bad.len, 0o755) == CUB_E_NOT_FOUND);
  assert(cub_dir_create(sub.ptr, (long)sub.len, -1) == CUB_E_INVALID);
  assert(cub_file_lstat(sub.ptr, (long)sub.len, &st) == CUB_OK);
  assert(st.type == CUB_FT_DIR && st.target_is_dir == 0);

  String linkdir = "build/api_fsops_tmp/linkdir";
  String linkfile = "build/api_fsops_tmp/linkfile";
  String dangle = "build/api_fsops_tmp/dangle";
  String t_sub = "sub";
  String t_file = "f.txt";
  String t_missing = "missing";
  assert(cub_file_symlink(t_sub.ptr, (long)t_sub.len, linkdir.ptr, (long)linkdir.len) == CUB_OK);
  assert(cub_file_symlink(t_file.ptr, (long)t_file.len, linkfile.ptr, (long)linkfile.len) == CUB_OK);
  assert(cub_file_symlink(t_missing.ptr, (long)t_missing.len, dangle.ptr, (long)dangle.len) == CUB_OK);
  assert(cub_file_symlink(t_sub.ptr, (long)t_sub.len, linkdir.ptr, (long)linkdir.len) == CUB_E_EXISTS);
  assert(cub_file_symlink(t_sub.ptr, (long)t_sub.len, bad.ptr, (long)bad.len) == CUB_E_NOT_FOUND);

  assert(cub_file_lstat(linkdir.ptr, (long)linkdir.len, &st) == CUB_OK);
  assert(st.type == CUB_FT_SYMLINK && st.target_is_dir == 1);
  assert(cub_file_lstat(linkfile.ptr, (long)linkfile.len, &st) == CUB_OK);
  assert(st.type == CUB_FT_SYMLINK && st.target_is_dir == 0);
  assert(cub_file_lstat(dangle.ptr, (long)dangle.len, &st) == CUB_OK);
  assert(st.type == CUB_FT_SYMLINK && st.target_is_dir == -1);

  // readlink: full length, copy only when it fits.
  char[64] lo;
  assert(cub_file_readlink(linkfile.ptr, (long)linkfile.len, &lo, 64) == (long)t_file.len);
  assert((String)lo[:(sz)t_file.len] == t_file);
  char[2] tiny = { 'Z', 'Z' };
  assert(cub_file_readlink(linkfile.ptr, (long)linkfile.len, &tiny, 2) == (long)t_file.len);
  assert(tiny[0] == 'Z' && tiny[1] == 'Z');
  assert(cub_file_readlink(linkfile.ptr, (long)linkfile.len, null, 0) == (long)t_file.len);
  assert(cub_file_readlink(nope.ptr, (long)nope.len, &lo, 64) == CUB_E_NOT_FOUND);
  assert(cub_file_readlink(linkfile.ptr, (long)linkfile.len, &lo, -1) == CUB_E_INVALID);

  // rename: never overwrites.
  String r1 = "build/api_fsops_tmp/r1.txt";
  String r2 = "build/api_fsops_tmp/r2.txt";
  String r3 = "build/api_fsops_tmp/r3.txt";
  assert(cub_file_write(b, r1.ptr, (long)r1.len, 0o600) == CUB_OK);
  assert(cub_file_rename(r1.ptr, (long)r1.len, r2.ptr, (long)r2.len) == CUB_OK);
  assert(cub_file_lstat(r1.ptr, (long)r1.len, &st) == CUB_E_NOT_FOUND);
  assert(cub_file_lstat(r2.ptr, (long)r2.len, &st) == CUB_OK);
  assert(cub_file_write(b, r3.ptr, (long)r3.len, 0o600) == CUB_OK);
  assert(cub_file_rename(r3.ptr, (long)r3.len, r2.ptr, (long)r2.len) == CUB_E_EXISTS);
  assert(cub_file_lstat(r3.ptr, (long)r3.len, &st) == CUB_OK);
  assert(cub_file_rename(nope.ptr, (long)nope.len, r2.ptr, (long)r2.len) == CUB_E_NOT_FOUND);
  assert(cub_file_remove(r2.ptr, (long)r2.len) == CUB_OK);
  assert(cub_file_remove(r3.ptr, (long)r3.len) == CUB_OK);

  // copy: regular files only, keeps mode, never overwrites.
  String cp = "build/api_fsops_tmp/copy.txt";
  assert(cub_file_copy(f.ptr, (long)f.len, cp.ptr, (long)cp.len) == CUB_OK);
  assert(cub_file_lstat(cp.ptr, (long)cp.len, &st) == CUB_OK);
  assert(st.type == CUB_FT_FILE && st.size == 12 && st.mode == 0o640);
  long cb = cub_buf_new();
  defer cub_buf_free(cb);
  assert(cub_file_load(cb, cp.ptr, (long)cp.len) == CUB_OK);
  assert(t_read_all(cb) == "hello world\n");
  assert(cub_file_copy(f.ptr, (long)f.len, cp.ptr, (long)cp.len) == CUB_E_EXISTS);
  assert(cub_file_copy(nope.ptr, (long)nope.len, cp.ptr, (long)cp.len) == CUB_E_NOT_FOUND);
  String cdir = "build/api_fsops_tmp/copy_dir";
  assert(cub_file_copy(sub.ptr, (long)sub.len, cdir.ptr, (long)cdir.len) == CUB_E_INVALID);
  String clink = "build/api_fsops_tmp/copy_link";
  assert(cub_file_copy(linkfile.ptr, (long)linkfile.len, clink.ptr, (long)clink.len) == CUB_E_INVALID);
  assert(cub_file_lstat(cdir.ptr, (long)cdir.len, &st) == CUB_E_NOT_FOUND);
  assert(cub_file_lstat(clink.ptr, (long)clink.len, &st) == CUB_E_NOT_FOUND);

  // rmdir: empty only.
  String empty = "build/api_fsops_tmp/empty";
  assert(cub_dir_create(empty.ptr, (long)empty.len, 0o755) == CUB_OK);
  assert(cub_dir_remove(empty.ptr, (long)empty.len) == CUB_OK);
  assert(cub_dir_remove(empty.ptr, (long)empty.len) == CUB_E_NOT_FOUND);
  String child = "build/api_fsops_tmp/sub/child.txt";
  assert(cub_file_write(b, child.ptr, (long)child.len, 0o600) == CUB_OK);
  assert(cub_dir_remove(sub.ptr, (long)sub.len) == CUB_E_NOT_EMPTY);
  assert(cub_file_remove(child.ptr, (long)child.len) == CUB_OK);
  assert(cub_file_lstat(linkdir.ptr, (long)linkdir.len, &st) == CUB_OK);
  assert(cub_file_lstat(dangle.ptr, (long)dangle.len, &st) == CUB_OK);

  // chmod.
  assert(cub_file_chmod(f.ptr, (long)f.len, 0o600) == CUB_OK);
  assert(cub_file_lstat(f.ptr, (long)f.len, &st) == CUB_OK && st.mode == 0o600);
  assert(cub_file_chmod(f.ptr, (long)f.len, 0x1000) == CUB_E_INVALID);
  assert(cub_file_chmod(nope.ptr, (long)nope.len, 0o600) == CUB_E_NOT_FOUND);

  // touch: create when missing, update when present.
  String tf = "build/api_fsops_tmp/touched.txt";
  assert(cub_file_touch(tf.ptr, (long)tf.len) == CUB_OK);
  assert(cub_file_lstat(tf.ptr, (long)tf.len, &st) == CUB_OK);
  assert(st.type == CUB_FT_FILE && st.size == 0);
  assert(cub_file_touch(tf.ptr, (long)tf.len) == CUB_OK);
  assert(cub_file_touch(f.ptr, (long)f.len) == CUB_OK);
  assert(cub_file_lstat(f.ptr, (long)f.len, &st) == CUB_OK && st.size == 12);
  assert(cub_file_touch(bad.ptr, (long)bad.len) == CUB_E_NOT_FOUND);

  // User and group names: full length, copy only when it fits, unknown -> NOT_FOUND.
  assert(cub_file_lstat(f.ptr, (long)f.len, &st) == CUB_OK);
  char[64] name;
  long nl = cub_user_name(st.uid, &name, 64);
  assert(nl > 0);
  assert(cub_user_name(st.uid, &name, 64) == nl);
  assert(cub_user_name(st.uid, &name, -1) == CUB_E_INVALID);
  assert(cub_user_name(2147483647, &name, 64) == CUB_E_NOT_FOUND);
  long gl = cub_group_name(st.gid, &name, 64);
  assert(gl > 0);
  assert(cub_group_name(st.gid, &name, 64) == gl);
  assert(cub_group_name(st.gid, &name, -1) == CUB_E_INVALID);
  assert(cub_group_name(2147483647, &name, 64) == CUB_E_NOT_FOUND);

  // Permission denied (only meaningful when not root).
  if (t_geteuid() != 0)
  {
    String np = "build/api_fsops_tmp/noperm";
    assert(cub_dir_create(np.ptr, (long)np.len, 0o700) == CUB_OK);
    assert(cub_file_chmod(np.ptr, (long)np.len, 0) == CUB_OK);
    String inside = "build/api_fsops_tmp/noperm/x";
    assert(cub_dir_create(inside.ptr, (long)inside.len, 0o755) == CUB_E_PERM);
    assert(cub_file_lstat(inside.ptr, (long)inside.len, &st) == CUB_E_PERM);
    char[64] lout;
    assert(cub_dir_list(np.ptr, (long)np.len, &lout, 64) == CUB_E_PERM);
    assert(cub_file_chmod(np.ptr, (long)np.len, 0o700) == CUB_OK);
    assert(cub_dir_remove(np.ptr, (long)np.len) == CUB_OK);
  }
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

fn void test_positions_and_watch() @test
{
  long b = cub_buf_new();
  defer cub_buf_free(b);
  assert(t_ins(b, 0, "a\U0001F600\r\nx") == CUB_OK);
  long[2] at;
  assert(cub_buf_position(b, 5, 0, &at[0]) == CUB_OK);
  assert(at[0] == 0 && at[1] == 3);
  assert(cub_buf_offset(b, 0, 2, 0) == 1); // between the surrogates
  assert(cub_buf_offset(b, 0, 99, 0) == 5); // before "\r\n"

  long w = cub_watch_new(b, 0);
  CubChange* changes;
  char* text;
  assert(t_ins(b, 8, "y") == CUB_OK);
  assert(t_ins(b, 9, "z") == CUB_OK);
  assert(cub_buf_delete(b, 0, 7) == CUB_OK);
  assert(cub_watch_take(b, w, &changes, &text) == 2);
  assert(changes[0].start_line == 1 && changes[0].start_char == 1 && changes[0].end_char == 1);
  assert((String)text[changes[0].text_off:changes[0].text_len] == "yz");
  assert(changes[1].start_line == 0 && changes[1].start_char == 0);
  assert(changes[1].end_line == 1 && changes[1].end_char == 0 && changes[1].text_len == 0);
  assert(cub_watch_take(b, w, &changes, &text) == 0);
  assert(cub_buf_delete(b, 0, 1) == CUB_OK);
  assert(cub_watch_take(b, w, &changes, &text) == 1);
  assert(cub_watch_free(b, w) == CUB_OK);
  assert(cub_watch_take(b, w, &changes, &text) == CUB_E_NOT_FOUND);
}

extern fn CInt test_mkfifo(ZString path, uint mode) @cname("mkfifo");

fn void test_embedded_nul_paths_rejected() @test
{
  long b = cub_buf_new();
  defer cub_buf_free(b);

  char[9] bad = { 'f', 'o', 'o', 0, 'b', 'a', 'r', 0, 'x' };
  String ok = "/tmp/cub_nul_test_ok";
  CubStat st;
  CubLstat lst;
  long h;
  char[64] out;

  assert(cub_file_load(b, &bad[0], 7) == CUB_E_INVALID);
  assert(cub_file_write(b, &bad[0], 7, -1) == CUB_E_INVALID);
  assert(cub_file_stat(&bad[0], 7, &st) == CUB_E_INVALID);
  assert(cub_file_remove(&bad[0], 7) == CUB_E_INVALID);
  assert(cub_dir_list(&bad[0], 7, &out[0], out.len) == CUB_E_INVALID);
  assert(cub_file_lstat(&bad[0], 7, &lst) == CUB_E_INVALID);
  assert(cub_file_writable(&bad[0], 7) == CUB_E_INVALID);
  assert(cub_file_hash(&bad[0], 7, &h) == CUB_E_INVALID);
  assert(cub_file_realpath(&bad[0], 7, &out[0], out.len) == CUB_E_INVALID);
  assert(cub_file_readlink(&bad[0], 7, &out[0], out.len) == CUB_E_INVALID);
  assert(cub_file_rename(&bad[0], 7, ok.ptr, (long)ok.len) == CUB_E_INVALID);
  assert(cub_file_rename(ok.ptr, (long)ok.len, &bad[0], 7) == CUB_E_INVALID);
  assert(cub_file_copy(&bad[0], 7, ok.ptr, (long)ok.len) == CUB_E_INVALID);
  assert(cub_file_copy(ok.ptr, (long)ok.len, &bad[0], 7) == CUB_E_INVALID);
  assert(cub_dir_create(&bad[0], 7, 0o755) == CUB_E_INVALID);
  assert(cub_dir_remove(&bad[0], 7) == CUB_E_INVALID);
  assert(cub_file_chmod(&bad[0], 7, 0o644) == CUB_E_INVALID);
  assert(cub_file_symlink(&bad[0], 7, ok.ptr, (long)ok.len) == CUB_E_INVALID);
  assert(cub_file_symlink(ok.ptr, (long)ok.len, &bad[0], 7) == CUB_E_INVALID);
  assert(cub_file_touch(&bad[0], 7) == CUB_E_INVALID);
  assert(cub_image_load(&bad[0], 7, 64, 64) == CUB_E_INVALID);
  assert(cub_ts_attach(b, &bad[0], 7) == CUB_E_INVALID);
  assert(cub_ts_set_extra_path(&bad[0], 7) == CUB_E_INVALID);
  assert(cub_ts_grammar_status(&bad[0], 7, &out[0], out.len) == CUB_E_INVALID);
}

fn void test_file_load_rejects_fifo_and_dev_zero() @test
{
  long b = cub_buf_new();
  defer cub_buf_free(b);

  String fifo = "build/test_cub_load_fifo";
  (void)cub_file_remove(fifo.ptr, (long)fifo.len);
  @pool()
  {
    assert(test_mkfifo(fifo.zstr_tcopy(), 0o600) == 0);
  };
  defer (void)cub_file_remove(fifo.ptr, (long)fifo.len);

  // Must fail immediately with CUB_E_IO instead of blocking forever on open/read.
  assert(cub_file_load(b, fifo.ptr, (long)fifo.len) == CUB_E_IO);

  // /dev/zero is a character device, not a regular file: must fail instead of OOMing.
  String devzero = "/dev/zero";
  assert(cub_file_load(b, devzero.ptr, (long)devzero.len) == CUB_E_IO);
}
