module cub;
import std;

// Inline text (inline.c3): point to pixel and back, wrapping, vertical motion, clicks on
// messages, validation, and golden images.

struct TestInline
{
  sz pos;
  String text;
  int face;
  int kind;
}

fn void set_inline(long view, TestInline[] items)
{
  CubInline[64] raw;
  assert(items.len <= raw.len);
  foreach (i, it : items)
  {
    raw[i] = { .pos = (long)it.pos, .text = it.text.ptr, .len = it.text.len, .face = it.face, .kind = it.kind };
  }
  assert(cub_view_set_inline(view, &raw[0], (int)items.len) == CUB_OK);
}

fn int view_point_x_at(long view, long buf, sz pos, int wrap, int scroll_x = 0, int family = 0)
{
  CubViewState st = { .buf = buf, .point = (long)pos, .wrap = wrap, .scroll_x = scroll_x, .family = family };
  assert(cub_view_set(view, &st) == CUB_OK);
  return cub_view_point_x(view);
}

// Leftmost pixel of the cursor colour in the row, else -1.
fn int cursor_left(UiState* u, VisualRow* row, char[3] color, int from_x, int to_x)
{
  uint want = 0xFF000000 | ((uint)color[0] << 16) | ((uint)color[1] << 8) | (uint)color[2];
  uint* px = (uint*)u.r.pixels.ptr;
  int y1 = row.y_top + row.height;
  if (y1 > u.r.fb_h) y1 = u.r.fb_h;
  for (int x = from_x; x < to_x && x < u.r.fb_w; x++)
  {
    for (int y = row.y_top; y < y1; y++)
    {
      if (px[(sz)y * u.r.fb_w + x] == want) return x;
    }
  }
  return -1;
}

// For every cluster boundary of the buffer: the x core reports for point there, the
// position a click on that x gives, a click anywhere on the inline text before it, and
// (every few positions) where the cursor is drawn.
fn void check_inline_round_trip(long view, long buf, int wrap, int scroll_x, int family)
{
  UiState* u = ui_state();
  UiView* v = ui_view(view);
  TextBuf* text = api_buf(buf);
  sz len = text.len();
  sz n = 0;
  for (sz p = 0; p <= len; p = p < len ? text.next_char_boundary(p) : len + 1)
  {
    if (!text.is_cluster_boundary(p)) continue;
    int x = view_point_x_at(view, buf, p, wrap, scroll_x, family);
    UiConfig vcfg = view_cfg(u, v);
    ViewFrame f = view_frame(u, v, text);
    ensure_rows(u, v, text, &f.rect, &f.layout, &f.nb);
    VisualRow* row;
    int fresh = u.r.point_x_in_rows(v.rows[:v.rows_len], text, p, &vcfg, 0, false, &row);
    assert(row != null, "every position has a row");
    // Cached measurement (unwrapped) and a fresh walk of the row agree.
    assert(x == fresh, "point x at %d: cached %d, fresh %d (wrap %d)", p, x, fresh, wrap);
    int wx = f.layout.text_x + x - scroll_x;
    if (wx < f.layout.text_x || wx >= f.layout.text_max_x) continue;
    long hit = cub_view_pos_at(view, wx, row.y_top + 1);
    assert(hit == (long)p, "click at the x of %d gave %d (x %d, wrap %d)", p, hit, x, wrap);

    if (vcfg.inl != null)
    {
      InlineItem[] at = vcfg.inl.at_items();
      sz end = p < len ? text.next_char_boundary(p) : len + 1;
      while (p < len && !text.is_cluster_boundary(end)) end = text.next_char_boundary(end);
      sz i0 = first_inline_from(at, p);
      sz i1 = first_inline_from(at, end);
      int w = u.r.inline_width(&vcfg, i0, i1);
      if (i1 > i0)
      {
        assert(x >= w, "the inline text before %d lies before it", p);
        if (wrap != 0 && p < len && text.line_to_byte(text.byte_to_line(p)) == row.byte_start)
        {
          assert(x <= f.wrap_w, "the cursor after inline text stays on its row (%d > %d)", x, f.wrap_w);
        }
        for (int dx = 1; dx <= w; dx += 3)
        {
          if (wx - dx < f.layout.text_x) break;
          long on = cub_view_pos_at(view, wx - dx, row.y_top + 1);
          assert(on == (long)p, "click %d px into the inline text before %d gave %d", dx, p, on);
        }
      }
    }

    if (n++ % 5 == 0)
    {
      // The point is already set; draw and find the cursor.
      ui_draw(null);
      int drawn = cursor_left(u, row, vcfg.cursor, f.layout.text_x, f.layout.text_max_x);
      assert(drawn == wx, "cursor of %d drawn at %d, measured %d (wrap %d)", p, drawn, wx, wrap);
    }
  }
}

fn String gen_inline_text(RowRng* rng, char[] out, sz target)
{
  String[] words = { "a", "bb", "word", "x_y", " ", " ", "  ", "\t", "é", "漢字", "e\u0301", "\x01", "(", ")", ", ", "\n" };
  sz n = 0;
  while (n < target)
  {
    String w = words[rng.next() % (ulong)words.len];
    if (n + w.len > out.len) break;
    out[n:w.len] = w[..];
    n += w.len;
  }
  return (String)out[:n];
}

fn sz gen_inline_items(RowRng* rng, TestInline[] out, sz text_len)
{
  String[] texts = { ": int", "x", "漢字 ", "name: ", " a much longer hint that goes on ", "a\nb", "é\u0301" };
  sz count = 0;
  sz pos = 0;
  while (count < out.len)
  {
    pos += (sz)(rng.next() % 14);
    if (pos > text_len) break;
    out[count++] = {
      .pos = pos, .text = texts[rng.next() % (ulong)texts.len], .face = 0,
      .kind = rng.next() % 5 == 0 ? CUB_INLINE_END : CUB_INLINE_AT,
    };
  }
  return count;
}

fn void round_trip_seeds(long view, long buf, int family, ulong seeds)
{
  RowRng rng = { 0x5eed + (ulong)family };
  for (ulong s = 0; s < seeds; s++)
  {
    char[400] chars;
    String content = gen_inline_text(&rng, chars[..], 60 + (sz)(rng.next() % 240));
    TextBuf* text = api_buf(buf);
    if (text.len() > 0) text.delete(0, text.len());
    text.insert(0, content);
    CubViewRect rect = { 0, 0, 180 + (int)(rng.next() % 300), 3000, CUB_VIEW_ACTIVE };
    assert(cub_view_set_rect(view, &rect) == CUB_OK);
    TestInline[40] items;
    sz count = gen_inline_items(&rng, items[..], text.len());

    CubViewState st = { .buf = buf, .family = family };
    assert(cub_view_set(view, &st) == CUB_OK);
    set_inline(view, items[:count]);
    check_inline_round_trip(view, buf, 1, 0, family);
    check_inline_round_trip(view, buf, 0, 0, family);
    check_inline_round_trip(view, buf, 0, 40 + (int)(rng.next() % 200), family);
  }
}

fn void test_inline_round_trip_headless() @test
{
  long buf;
  long view = rows_open_view("", &buf);
  defer close_test_view(buf);
  ui_state().r.alloc_fb(800, 3000)!!;
  round_trip_seeds(view, buf, 0, 12);
}

fn void test_inline_round_trip_fonts() @test
{
  String font_name = open_real_visual(800, 3000, VISUAL_FONT_PX);
  defer free(font_name);
  load_prose_family();
  long buf = api_buf_alloc();
  defer close_test_view(buf);
  long view = cub_view_new(buf);
  assert(view > 0);
  CubViewRect rect = { 0, 0, 400, 3000, CUB_VIEW_ACTIVE };
  assert(cub_view_set_rect(view, &rect) == CUB_OK);
  assert(cub_ui_set_views((long[]){ view }.ptr, 1) == CUB_OK);
  round_trip_seeds(view, buf, 0, 4);
  round_trip_seeds(view, buf, 2, 4);
}

struct SeenAt
{
  int x;
  int y;
}

// Where the core shows position p.
fn SeenAt seen_at(long view, long buf, sz p, int wrap)
{
  UiState* u = ui_state();
  UiView* v = ui_view(view);
  TextBuf* text = api_buf(buf);
  int x = view_point_x_at(view, buf, p, wrap, 0, 0);
  UiConfig vcfg = view_cfg(u, v);
  ViewFrame f = view_frame(u, v, text);
  ensure_rows(u, v, text, &f.rect, &f.layout, &f.nb);
  VisualRow* row;
  int fresh = u.r.point_x_in_rows(v.rows[:v.rows_len], text, p, &vcfg, 0, false, &row);
  assert(row != null && x == fresh, "x of %d: cached %d, fresh %d (wrap %d)", p, x, fresh, wrap);
  if (x > 0)
  {
    long hit = cub_view_pos_at(view, f.layout.text_x + x, row.y_top + 1);
    if (f.layout.text_x + x < f.layout.text_max_x) assert(hit == (long)p, "click at the x of %d gave %d", p, hit);
  }
  return { .x = x, .y = row.y_top };
}

// Hidden text looks as if it were deleted: same x, same rows, clicks on what is seen.
fn void test_inline_hidden_like_deleted() @test
{
  long buf;
  long view = rows_open_view("", &buf);
  defer close_test_view(buf);
  ui_state().r.alloc_fb(800, 3000)!!;
  RowRng rng = { 0x41de };
  for (int round = 0; round < 60; round++)
  {
    char[400] chars;
    String content = gen_inline_text(&rng, chars[..], 40 + (sz)(rng.next() % 260));
    TextBuf* text = api_buf(buf);
    if (text.len() > 0) text.delete(0, text.len());
    text.insert(0, content);
    CubViewRect rect = { 0, 0, 180 + (int)(rng.next() % 300), 3000, CUB_VIEW_ACTIVE };
    assert(cub_view_set_rect(view, &rect) == CUB_OK);
    CubViewState st = { .buf = buf };
    assert(cub_view_set(view, &st) == CUB_OK);

    // Random runs of whole clusters, never a line break.
    bool[400] gone;
    TestInline[200] items;
    sz count = 0;
    char[400] rest;
    sz rest_len = 0;
    bool hiding = false;
    for (sz p = 0; p < text.len();)
    {
      sz next = text.next_char_boundary(p);
      while (next < text.len() && !text.is_cluster_boundary(next)) next = text.next_char_boundary(next);
      if (rng.next() % 5 == 0) hiding = !hiding;
      bool hide = hiding && content[p] != '\n';
      for (sz i = p; i < next; i++)
      {
        gone[i] = hide;
        if (!hide) rest[rest_len++] = content[i];
      }
      if (hide) items[count++] = { .pos = p, .text = content[p..next - 1], .kind = CUB_INLINE_HIDE };
      p = next;
    }
    set_many_inline(view, items[:count]);

    SeenAt[2][400] seen;
    for (int wrap = 0; wrap < 2; wrap++)
    {
      for (sz p = 0; p < text.len(); p++)
      {
        if (!gone[p] && text.is_cluster_boundary(p)) seen[p][wrap] = seen_at(view, buf, p, wrap);
      }
    }
    ui_draw(null);

    sz len = text.len();
    bool[400] starts;
    for (sz p = 0; p < len; p++) starts[p] = text.is_cluster_boundary(p);
    assert(cub_view_set_inline(view, null, 0) == CUB_OK);
    text.delete(0, len);
    text.insert(0, (String)rest[:rest_len]);
    for (int wrap = 0; wrap < 2; wrap++)
    {
      sz q = 0;
      for (sz p = 0; p < len; p++)
      {
        if (gone[p]) continue;
        if (starts[p] && text.is_cluster_boundary(q))
        {
          SeenAt want = seen_at(view, buf, q, wrap);
          SeenAt got = seen[p][wrap];
          assert(got.x == want.x && got.y == want.y, "round %d: %d at (%d, %d), deleted (%d, %d), wrap %d",
            round, p, got.x, got.y, want.x, want.y, wrap);
        }
        q++;
      }
    }
  }
}

fn void set_many_inline(long view, TestInline[] items)
{
  CubInline[200] raw;
  for (sz i = 0; i < items.len; i++)
  {
    TestInline* it = &items[i];
    raw[i] = { .pos = (long)it.pos, .text = it.text.ptr, .len = it.text.len, .face = it.face, .kind = it.kind };
  }
  assert(cub_view_set_inline(view, &raw[0], (int)items.len) == CUB_OK);
}

// A bullet in place of a star, overlapping ranges, and what is refused.
fn void test_inline_hide_items() @test
{
  long buf;
  long view = rows_open_view("** ab\ncd", &buf);
  defer close_test_view(buf);
  int cell = view_point_x_at(view, buf, 7, 0);
  assert(cell > 0);
  set_inline(view, {
    { .pos = 0, .text = " o", .kind = CUB_INLINE_AT },
    { .pos = 0, .text = "**", .kind = CUB_INLINE_HIDE },
  });
  assert(view_point_x_at(view, buf, 3, 0, 0, 0) == 3 * cell, "the bullet takes the stars' width");
  CubInline[2] raw = { { .pos = 0, .len = 4, .kind = CUB_INLINE_HIDE }, { .pos = 2, .len = 5, .kind = CUB_INLINE_HIDE } };
  assert(cub_view_set_inline(view, &raw[0], 2) == CUB_OK);
  assert(ui_view(view).inl.hides.len == 1, "overlapping ranges are one");
  assert(view_point_x_at(view, buf, 5, 0, 0, 0) == 0);
  assert(view_point_x_at(view, buf, 7, 0, 0, 0) == 0, "the line break stays");
  raw[1].len = 7;
  assert(cub_view_set_inline(view, &raw[0], 2) == CUB_E_RANGE);
  raw[1].len = -1;
  assert(cub_view_set_inline(view, &raw[0], 2) == CUB_E_INVALID);
  assert(ui_view(view).inl.hides.len == 1, "a refused set changes nothing");
}

// A long line with inline text: the checkpoint caches must not outlive the items.
fn void test_inline_caches_follow_items() @test
{
  char[] data = mem::new_array(char, 4000);
  defer free(data);
  for (sz i = 0; i < data.len; i++) data[i] = i % 7 == 6 ? ' ' : 'a';

  long buf;
  long view = rows_open_view((String)data, &buf, 300, 200);
  defer close_test_view(buf);
  UiView* v = ui_view(view);
  UiState* u = ui_state();
  TextBuf* text = api_buf(buf);

  TestInline[3] items = { { 100, "AAAA", 0, 0 }, { 1000, "B", 0, 0 }, { 3000, "CC", 0, 0 } };
  sz[5] points = { 3900, 700, 2999, 101, 4000 };
  for (int round = 0; round < 3; round++)
  {
    if (round == 1) items[0].text = "AAAAAAAAAAAA";
    set_inline(view, round == 2 ? items[:0] : items[..]);
    foreach (p : points)
    {
      int x = view_point_x_at(view, buf, p, 0);
      UiConfig vcfg = view_cfg(u, v);
      assert(x == u.r.point_x_in_row(text, 0, p, &vcfg), "round %d: stale x at %d", round, p);
      // Horizontally scrolled to p: the click skips through the cache too.
      int scroll = x - 50;
      view_point_x_at(view, buf, p, 0, scroll);
      ViewFrame f = view_frame(u, v, text);
      assert(cub_view_pos_at(view, f.layout.text_x + 50, f.layout.text_y + 1) == (long)p, "round %d: %d", round, p);
    }
    // Wrapped: the rows follow the items, not an older wrap of the line.
    view_point_x_at(view, buf, 2000, 1);
    long s;
    long e;
    assert(cub_view_visual_line_bounds(view, 2000, &s, &e) == CUB_OK);
    v.wrap_cache.invalidate();
    long s2;
    long e2;
    assert(cub_view_visual_line_bounds(view, 2000, &s2, &e2) == CUB_OK);
    assert(s == s2 && e == e2);
  }
}

fn void expect_row(long view, long pos, long start, long end)
{
  long s;
  long e;
  assert(cub_view_visual_line_bounds(view, pos, &s, &e) == CUB_OK);
  assert(s == start && e == end, "row of %d is [%d, %d], want [%d, %d]", pos, s, e, start, end);
}

// Headless cells are 10 px; a 200 px rect wraps at what the gutter and padding leave.
fn void test_inline_wrap_units() @test
{
  long buf;
  long view = rows_open_view("aaaa bbbb cccc\nnext", &buf, 200, 400);
  defer close_test_view(buf);
  UiView* v = ui_view(view);
  UiState* u = ui_state();
  TextBuf* text = api_buf(buf);
  rows_set_state(view, buf, 0, 0, 0, 0, 0, 1);
  int cols = view_frame(u, v, text).wrap_w / 10;
  assert(cols >= 14 && cols < 19, "the scene needs the first line on one row, not %d columns", cols);
  expect_row(view, 0, 0, 14);

  // Inline text in the line: the word it precedes moves down with it.
  set_inline(view, { { 10, "123456", 0, CUB_INLINE_AT } });
  expect_row(view, 0, 0, 9);
  expect_row(view, 10, 10, 14);
  assert(view_point_x_at(view, buf, 10, 1) == 60, "the cursor is after the inline text at the row's start");

  // At the line's end it takes the last word with it; an END item never wraps.
  set_inline(view, { { 14, "123456", 0, CUB_INLINE_AT }, { 14, " a long message that does not fit", 0, CUB_INLINE_END } });
  expect_row(view, 0, 0, 9);
  expect_row(view, 14, 10, 14);
  assert(view_point_x_at(view, buf, 14, 1) == 100);

  // Wider than any row: cut so that the character it precedes and the cursor stay on it.
  set_inline(view, { { 5, "0123456789012345678901234567890123456789", 0, CUB_INLINE_AT } });
  int x = view_point_x_at(view, buf, 5, 1);
  assert(x == view_frame(u, v, text).wrap_w - 20, "cut to the row, x %d", x);
  expect_row(view, 5, 5, 6);

  set_inline(view, { { 0, "> ", 0, CUB_INLINE_END } });
  expect_row(view, 0, 0, 14);
}

fn void test_inline_vertical_motion_and_clicks() @test
{
  long buf;
  long view = rows_open_view("abcdefgh\nabcdefgh\nabcdefgh", &buf, 400, 200);
  defer close_test_view(buf);
  UiView* v = ui_view(view);
  UiState* u = ui_state();
  TextBuf* text = api_buf(buf);
  rows_set_state(view, buf, 0);
  set_inline(view, { { 11, "XXX", 0, CUB_INLINE_AT }, { 12, "message", 0, CUB_INLINE_END } });

  // From column 6 of line 1, down keeps the visual column: line 2 has 3 columns of hint.
  int goal;
  assert(cub_view_visual_move(view, 6, 1, -1, &goal) == 12, "visual column, not byte column");
  assert(cub_view_visual_move(view, 12, 1, goal, &goal) == 24);
  // Into the hint itself: its pos.
  assert(cub_view_visual_move(view, 3, 1, -1, &goal) == 11);

  // A click on the message after the line goes to the message's pos; beyond it to the end.
  ViewFrame f = view_frame(u, v, text);
  int y = f.layout.text_y + 25;
  int eol = f.layout.text_x + 110; // 8 characters and 3 of hint
  assert(cub_view_pos_at(view, eol + 5, y) == 17, "the gap is the line's end");
  assert(cub_view_pos_at(view, eol + 15, y) == 12);
  assert(cub_view_pos_at(view, eol + 75, y) == 12);
  assert(cub_view_pos_at(view, eol + 85, y) == 17);
}

fn void test_inline_validation_and_buffer_switch() @test
{
  long buf;
  long view = rows_open_view("abc", &buf);
  defer close_test_view(buf);
  rows_set_state(view, buf, 3);
  set_inline(view, { { 0, "12", 0, CUB_INLINE_AT } });
  assert(cub_view_point_x(view) == 50);

  CubInline[2] bad = { { .pos = 2, .text = "x".ptr, .len = 1 }, { .pos = 1, .text = "x".ptr, .len = 1 } };
  assert(cub_view_set_inline(view, &bad[0], 2) == CUB_E_INVALID, "unsorted");
  bad[1].pos = 4;
  assert(cub_view_set_inline(view, &bad[0], 2) == CUB_E_RANGE);
  bad[1] = { .pos = 3, .text = "x".ptr, .len = 1, .face = 999 };
  assert(cub_view_set_inline(view, &bad[0], 2) == CUB_E_INVALID);
  assert(cub_view_point_x(view) == 50, "a rejected call keeps the items");

  // Line breaks and controls are one space each.
  set_inline(view, { { 3, "a\r\nb\x01", 0, CUB_INLINE_AT } });
  assert(cub_view_point_x(view) == 70);

  long other = api_buf_alloc();
  defer api_buf_release(other);
  api_buf(other).insert(0, "abc");
  rows_set_state(view, other, 3);
  rows_set_state(view, buf, 3);
  assert(cub_view_point_x(view) == 30, "another buffer's text has no use for the items");
}

// Folded lines hide their inline text; a narrowed view shows only what is inside.
fn void test_inline_folds_and_narrowing() @test
{
  long buf;
  long view = rows_open_view("one\ntwo\nthree\nfour", &buf, 400, 200);
  defer close_test_view(buf);
  UiView* v = ui_view(view);
  UiState* u = ui_state();
  TextBuf* text = api_buf(buf);
  set_inline(view, { { 3, "AT", 0, 0 }, { 4, "hidden", 0, 0 }, { 8, "BB", 0, 0 }, { 14, "C", 0, 0 } });

  CubFoldRange[1] fold = { { 0, 1 } };
  assert(cub_view_set_folds(view, &fold[0], 1) == CUB_OK);
  assert(view_point_x_at(view, buf, 3, 0) == 50);
  assert(view_point_x_at(view, buf, 8, 0) == 20, "the next visible line");
  ViewFrame f = view_frame(u, v, text);
  assert(cub_view_pos_at(view, f.layout.text_x + 5, f.layout.text_y + 25) == 8);

  assert(cub_view_set_folds(view, null, 0) == CUB_OK);
  assert(cub_view_set_narrow(view, 8, 14) == CUB_OK);
  assert(view_point_x_at(view, buf, 8, 0) == 20);
  assert(view_point_x_at(view, buf, 14, 0) == 10, "inline text at the narrowed end belongs to the next line");
}

fn void test_visual_inline_code() @test
{
  String font_name = open_real_visual(VISUAL_W, VISUAL_H, VISUAL_FONT_PX);
  defer free(font_name);

  String text =
    "fn add(a, b) {\n"
    "\tlet sum = a + b;\n"
    "\treturn sum;\n"
    "}\n"
    "let total = add(1, 2);\n"
    "wide: 漢字 here\n"
    "a line that is long enough to leave the window on its right side, past the edge\n";

  long buf = api_buf_alloc();
  defer close_test_view(buf);
  api_buf(buf).insert(0, text);
  long view = cub_view_new(buf);
  assert(view > 0);

  set_face(30, CUB_FACE_HAS_FG | CUB_FACE_HAS_BG, VIS_GUTTER_ACT, VIS_MODE_BG);
  set_face(31, CUB_FACE_HAS_FG, 0xff5370);
  set_face(32, CUB_FACE_HAS_FG | CUB_FACE_ITALIC, VIS_GUTTER_FG);

  long sum = find_byte(text, "sum =");
  long total = find_byte(text, "total =");
  CubViewState st = { .buf = buf, .point = sum + 3, .mark = find_byte(text, "add(1"), .mark_active = 1 };
  st.point = find_byte(text, "b) {") + 1;
  st.mark = find_byte(text, "let sum") + 7;
  assert(cub_view_set(view, &st) == CUB_OK);

  set_inline(view, {
    { (sz)find_byte(text, ", b)"), ": int", 30, CUB_INLINE_AT },
    { (sz)find_byte(text, ") {"), ": int", 30, CUB_INLINE_AT },
    { (sz)find_byte(text, "{"), "-> int ", 32, CUB_INLINE_AT },
    { (sz)sum + 3, ": int", 30, CUB_INLINE_AT },
    { (sz)find_byte(text, "return"), "unused variable `sum` is never read again", 31, CUB_INLINE_END },
    { (sz)find_byte(text, "}"), "end of add", 32, CUB_INLINE_END },
    { (sz)total + 5, ": i64", 30, CUB_INLINE_AT },
    { (sz)find_byte(text, "1, 2"), "a: ", 30, CUB_INLINE_AT },
    { (sz)find_byte(text, "2)"), "b: ", 30, CUB_INLINE_AT },
    { (sz)find_byte(text, "漢字"), "«", 30, CUB_INLINE_AT },
    { (sz)find_byte(text, " here"), "»", 30, CUB_INLINE_AT },
    { (sz)find_byte(text, "a line"), "never shown: the line leaves the window", 31, CUB_INLINE_END },
  });

  ui_draw(null);
  ChromeCheck[] checks = { { 10, VISUAL_H - 10, VIS_ECHO_BG, "echo line bg" } };
  assert_golden("inline_code", font_name, false, VIS_BG, checks[..]);
}

fn void test_visual_inline_wrap_prose() @test
{
  String font_name = open_real_visual(VISUAL_W, VISUAL_H, VISUAL_FONT_PX);
  defer free(font_name);
  load_prose_family();

  String text =
    "Prose in a proportional view wraps with its hints: each one stays with the word after it and moves down with it.\n"
    "A message at the end of a wrapped line follows its last character.\n"
    "Short.\n"
    "\tafter a tab\n";

  long buf = api_buf_alloc();
  defer close_test_view(buf);
  api_buf(buf).insert(0, text);
  long view = cub_view_new(buf);
  assert(view > 0);
  CubViewRect rect = { 0, 0, 460, VISUAL_H - 30, CUB_VIEW_ACTIVE };
  assert(cub_view_set_rect(view, &rect) == CUB_OK);
  assert(cub_ui_set_views((long[]){ view }.ptr, 1) == CUB_OK);

  set_face(30, CUB_FACE_HAS_FG | CUB_FACE_HAS_BG, VIS_GUTTER_ACT, VIS_MODE_BG);
  set_face(31, CUB_FACE_HAS_FG, 0xff5370);

  CubViewState st = { .buf = buf, .point = find_byte(text, "wraps"), .wrap = 1, .family = 2 };
  assert(cub_view_set(view, &st) == CUB_OK);
  set_inline(view, {
    { (sz)find_byte(text, "wraps"), "(verb) ", 30, CUB_INLINE_AT },
    { (sz)find_byte(text, "stays"), "[a hint in the middle of a sentence] ", 30, CUB_INLINE_AT },
    { (sz)find_byte(text, "A message"), "two\nlines ", 30, CUB_INLINE_AT },
    { (sz)find_byte(text, "A message"), "this message is far too long and is cut with an ellipsis at the edge of the window", 31, CUB_INLINE_END },
    { (sz)find_byte(text, "Short") + 6, " <- an inline hint far too long to fit on any row of this narrow view, however hard it is wrapped", 30, CUB_INLINE_AT },
    { (sz)find_byte(text, "after a"), "T: ", 30, CUB_INLINE_AT },
    { (sz)find_byte(text, "after a"), "done", 31, CUB_INLINE_END },
  });

  ui_draw(null);
  ChromeCheck[] checks = { { 10, VISUAL_H - 10, VIS_ECHO_BG, "echo line bg" } };
  assert_golden("inline_wrap_prose", font_name, false, VIS_BG, checks[..]);
}
