module cub;
import std;

// Visual Row Model (0.4.6) unit, pixel, giant-line, and property tests.

struct RowRng
{
  ulong s;
}

fn ulong RowRng.next(&self)
{
  ulong x = self.s;
  x ^= x << 13;
  x ^= x >> 7;
  x ^= x << 17;
  self.s = x;
  return x;
}

fn void rows_set_state(long view, long buf, long point,
                       long scroll_line = 0, long scroll_row_byte = 0, int scroll_y_px = 0,
                       int scroll_x = 0, int wrap = 0, int fill_column = 0, uint show_whitespace = 0,
                       int tab_width = 0)
{
  CubViewState st = {
    .buf = buf,
    .point = point,
    .mark = 0,
    .scroll_line = scroll_line,
    .scroll_row_byte = scroll_row_byte,
    .scroll_y_px = scroll_y_px,
    .mark_active = 0,
    .scroll_x = scroll_x,
    .wrap = wrap,
    .fill_column = fill_column,
    .show_whitespace = show_whitespace,
    .tab_width = tab_width,
    .reserved = 0,
  };
  assert(cub_view_set(view, &st) == CUB_OK);
}

fn long rows_open_view(String text, long* buf_out, int rect_w = 240, int rect_h = 200, uint flags = CUB_VIEW_ACTIVE)
{
  ui_close();
  ui_open_headless();
  CubUiConfig cfg = test_cub_config();
  assert(cub_ui_set_config(&cfg) == CUB_OK);
  long buf = api_buf_alloc();
  assert(buf > 0);
  if (text.len > 0) api_buf(buf).insert(0, text);
  long view = cub_view_new(buf);
  assert(view > 0);
  set_rect(view, 0, 0, rect_w, rect_h, flags);
  set_views({ view });
  *buf_out = buf;
  return view;
}

fn String rows_gen_random_buf(RowRng* rng, sz max_len)
{
  char[] out = mem::new_array(char, max_len);
  sz n = 0;
  sz target = (sz)(rng.next() % (ulong)(max_len + 1));
  while (n < target)
  {
    ulong pick = rng.next() % 100;
    if (pick < 10)
    {
      out[n++] = '\n';
    }
    else if (pick < 24)
    {
      out[n++] = ' ';
    }
    else if (pick < 30)
    {
      out[n++] = '\t';
    }
    else if (pick < 36)
    {
      // Control characters rendered as "^X"
      uint[*] ctrls = { 0x00, 0x0c, 0x1b, 0x7f };
      out[n++] = (char)ctrls[(sz)(rng.next() % ctrls.len)];
    }
    else if (pick < 48 && target - n >= 4)
    {
      // Multi-byte UTF-8: 2-, 3-, and 4-byte sequences.
      uint[*] cps = { 0x00e9, 0x03b1, 0x2192, 0x4e2d, 0x1f600 };
      char[4] enc;
      sz elen = encode_utf8(cps[(sz)(rng.next() % cps.len)], &enc);
      for (sz i = 0; i < elen; i++) out[n++] = enc[i];
    }
    else
    {
      out[n++] = (char)('a' + (rng.next() % 26));
    }
  }
  return (String)out[:n];
}

// ---------------------------------------------------------------------------
// Property test: pos_at and point_x agree in both directions across random
// buffers, wrap modes/widths, folds, narrowing, tabs, UTF-8, control chars,
// and sub-row scroll_y_px.
// ---------------------------------------------------------------------------
fn void test_rows_property_round_trip() @test
{
  RowRng rng = { 0xC0B046CAFE12345 };
  int[*] widths = { 48, 80, 120, 200, 320 };
  for (int trial = 0; trial < 250; trial++)
  {
    String text = rows_gen_random_buf(&rng, 260);
    defer if (text.len > 0) free(text);

    int w = widths[(sz)(rng.next() % widths.len)];
    int h = 100 + (int)(rng.next() % 140);
    int wrap = (int)(rng.next() % 2);
    int scroll_y = (int)(rng.next() % 20);
    int scroll_x = wrap != 0 ? 0 : (int)(rng.next() % 4) * 20;
    uint flags = CUB_VIEW_ACTIVE | ((rng.next() % 2 == 0) ? CUB_VIEW_SHOW_GUTTER : 0);

    long buf;
    long view = rows_open_view(text, &buf, w, h, flags);
    TextBuf* tb = api_buf(buf);
    UiState* u = ui_state();
    UiView* v = ui_view(view);
    sz len = tb.len();
    sz lines = tb.line_count();

    // Randomly apply narrowing.
    if (len > 0 && rng.next() % 3 == 0)
    {
      sz ns = (sz)(rng.next() % (ulong)(len + 1));
      sz ne = ns + (sz)(rng.next() % (ulong)(len - ns + 1));
      // Keep narrow boundaries on UTF-8 char starts to match editor invariants.
      ns = snap_utf8_start(tb, ns, 0);
      ne = snap_utf8_start(tb, ne, ns);
      assert(cub_view_set_narrow(view, (long)ns, (long)ne) == CUB_OK);
    }

    // Randomly apply folds.
    if (lines >= 3 && rng.next() % 3 == 0)
    {
      CubFoldRange[2] f;
      int fc = 1 + (int)(rng.next() % 2);
      for (int i = 0; i < fc; i++)
      {
        long fs = (long)(rng.next() % (ulong)(lines - 1));
        long fe = fs + 1 + (long)(rng.next() % (ulong)(lines - 1 - (sz)fs));
        f[i] = { fs, fe };
      }
      assert(cub_view_set_folds(view, &f[0], fc) == CUB_OK);
    }

    long sl = lines > 1 ? (long)(rng.next() % (ulong)(lines / 2 + 1)) : 0;
    rows_set_state(view, buf, 0, sl, 0, scroll_y, scroll_x, wrap);

    // Ensure rows are built.
    CubVisibleRange vr;
    assert(cub_view_visible_range(view, &vr) == CUB_OK);
    CubViewRect rect = ui_view_rect(u, v);
    NarrowBounds nb = compute_narrow_bounds(tb, v.narrowed, v.narrow_start, v.narrow_end);
    UiLayout layout = u.r.view_layout(&u.cfg, &rect, nb.line_count, v.prompt);

    for (sz ri = 0; ri < v.rows_len; ri++)
    {
      VisualRow* row = &v.rows[ri];
      assert(row.height == u.r.line_h);
      assert(row.baseline == u.r.ascent_px);
      // Sample y inside the clipped visible portion of the row.
      int y0 = row.y_top > layout.text_y ? row.y_top : layout.text_y;
      int y1 = row.y_top + row.height < layout.text_y1 ? row.y_top + row.height : layout.text_y1;
      if (y0 >= y1) continue;
      int sample_y = y0 + (y1 - y0) / 2;

      // Forward direction: for every character start on the row, point_x -> pos_at == pos.
      CharIter ci = tb.chars_from(row.byte_start);
      uint cp;
      sz cs, cl;
      while (ci.next(&cp, &cs, &cl))
      {
        if (cs >= row.byte_end) break;
        if (cp == '\r' || cp == '\n') continue;
        rows_set_state(view, buf, (long)cs, sl, 0, scroll_y, scroll_x, wrap);
        int px = cub_view_point_x(view);
        int screen_x = layout.text_x - scroll_x + px;
        if (screen_x >= layout.text_x && screen_x < layout.text_max_x)
        {
          long got = cub_view_pos_at(view, screen_x, sample_y);
          assert(got == (long)cs, "pos_at(point_x(pos)) must return pos");
        }
      }

      // Check row end on last row of a logical line.
      if (row.is_last)
      {
        rows_set_state(view, buf, (long)row.byte_end, sl, 0, scroll_y, scroll_x, wrap);
        int px = cub_view_point_x(view);
        int screen_x = layout.text_x - scroll_x + px;
        if (screen_x >= layout.text_x && screen_x < layout.text_max_x)
        {
          long got = cub_view_pos_at(view, screen_x, sample_y);
          assert(got == (long)row.byte_end, "EOL round-trip mismatch");
        }
      }

      // Reverse direction: for sample screen x coordinates inside the text area,
      // pos_at must land inside the row's valid bounds and within narrow bounds.
      for (int sx = layout.text_x; sx < layout.text_max_x; sx += 15)
      {
        long p = cub_view_pos_at(view, sx, sample_y);
        assert(p >= (long)nb.start_byte && p <= (long)nb.end_byte);
        assert(p >= (long)row.byte_start);
        assert(p <= (long)row.byte_end);
        if (!row.is_last) assert(p < (long)row.byte_end || row.byte_start == row.byte_end);
        rows_set_state(view, buf, p, sl, 0, scroll_y, scroll_x, wrap);
        int px = cub_view_point_x(view);
        assert(px >= 0);
        // Clicking at exact landed x returns the exact same position (if visible and non-zero-width).
        int lx = layout.text_x - scroll_x + px;
        if (lx >= layout.text_x && lx < layout.text_max_x && p < (long)row.byte_end)
        {
          if (buf_byte_at(tb, (sz)p) != '\r')
          {
            long p2 = cub_view_pos_at(view, lx, sample_y);
            assert(p2 == p, "pos_at must be idempotent at point_x");
          }
        }
      }
    }

    close_test_view(buf);
  }
}

// ---------------------------------------------------------------------------
// Word wrap boundaries & long-word character splitting
// ---------------------------------------------------------------------------
fn void test_rows_word_wrap_and_long_word() @test
{
  // Headless: char_w = 10, pad_x = 16, usable_w = 100 (10 cols) when rect_w = 132.
  String text = "hello world foo\nabcdefghijklmnop";
  long buf;
  long view = rows_open_view(text, &buf, 132, 200, 0);
  defer close_test_view(buf);
  assert(cub_view_text_width(view) == 100);

  rows_set_state(view, buf, 0, 0, 0, 0, 0, 1);

  CubVisibleRange vr;
  assert(cub_view_visible_range(view, &vr) == CUB_OK);
  // Line 0 ("hello world foo"): wraps after "hello " [0,6), then "world foo" [6,15)
  // Line 1 ("abcdefghijklmnop"): hard-splits into "abcdefghij" [16,26), "klmnop" [26,32)
  assert(vr.row_count == 4);
  UiView* v = ui_view(view);
  assert(v.rows[0].byte_start == 0 && v.rows[0].byte_end == 6 && v.rows[0].is_first && !v.rows[0].is_last);
  assert(v.rows[1].byte_start == 6 && v.rows[1].byte_end == 15 && !v.rows[1].is_first && v.rows[1].is_last);
  assert(v.rows[2].byte_start == 16 && v.rows[2].byte_end == 26 && v.rows[2].is_first && !v.rows[2].is_last);
  assert(v.rows[3].byte_start == 26 && v.rows[3].byte_end == 32 && !v.rows[3].is_first && v.rows[3].is_last);

  // visual_line_bounds stays on the same row for non-last wrapped row.
  long s, e;
  assert(cub_view_visual_line_bounds(view, 2, &s, &e) == CUB_OK);
  assert(s == 0 && e == 5); // byte 5 is ' ', before wrap split at 6
  assert(cub_view_visual_line_bounds(view, 6, &s, &e) == CUB_OK);
  assert(s == 6 && e == 15);
  assert(cub_view_visual_line_bounds(view, 16, &s, &e) == CUB_OK);
  assert(s == 16 && e == 25); // hard-split word stops on last char of row (idempotent C-e / C-a)
  assert(cub_view_visual_line_bounds(view, 25, &s, &e) == CUB_OK);
  assert(s == 16 && e == 25);
  assert(cub_view_visual_line_bounds(view, 28, &s, &e) == CUB_OK);
  assert(s == 26 && e == 32);

  // Tiny rect (usable_w = 0) still advances >= 1 char per row and never infinite-loops.
  set_rect(view, 0, 0, 10, 200, 0);
  rows_set_state(view, buf, 0, 0, 0, 0, 0, 1);
  assert(cub_view_visible_range(view, &vr) == CUB_OK);
  assert(vr.row_count > 1);
  assert(v.rows[0].byte_start == 0 && v.rows[0].byte_end == 1);
}

// ---------------------------------------------------------------------------
// Folds: sorting, merging nested/overlapping, skipping hidden lines, indicator
// ---------------------------------------------------------------------------
fn void test_rows_folds_merge_and_indicator() @test
{
  String text = "L0\nL1\nL2\nL3\nL4\nL5\nL6\n";
  long buf;
  long view = rows_open_view(text, &buf, 200, 200, CUB_VIEW_ACTIVE | CUB_VIEW_SHOW_GUTTER);
  defer close_test_view(buf);

  // Validation errors keep previous folds.
  CubFoldRange[1] bad = { { 3, 3 } };
  assert(cub_view_set_folds(view, &bad[0], 1) == CUB_E_RANGE);
  assert(cub_view_set_folds(view, null, 1) == CUB_E_INVALID);
  assert(cub_view_set_folds(99999, null, 0) == CUB_E_BAD_HANDLE);

  // Unsorted, nested, and overlapping folds merge cleanly:
  // [1, 3], [2, 4] -> [1, 4] (lines 2..4 hidden)
  // [5, 6] stays separate
  CubFoldRange[3] folds = { { 5, 6 }, { 2, 4 }, { 1, 3 } };
  assert(cub_view_set_folds(view, &folds[0], 3) == CUB_OK);

  UiView* v = ui_view(view);
  assert(v.folds.folds.len == 2);
  assert(v.folds.folds[0].start_line == 1 && v.folds.folds[0].end_line == 4);
  assert(v.folds.folds[1].start_line == 5 && v.folds.folds[1].end_line == 6);

  rows_set_state(view, buf, 0);
  CubVisibleRange vr;
  assert(cub_view_visible_range(view, &vr) == CUB_OK);
  // Visible logical lines: 0, 1 (folded -> 4), 5 (folded -> 6), 7 (trailing empty)
  assert(vr.row_count == 4);
  assert(v.rows[0].line == 0 && !v.rows[0].is_folded);
  assert(v.rows[1].line == 1 && v.rows[1].is_folded && v.rows[1].fold_end_line == 4);
  assert(v.rows[2].line == 5 && v.rows[2].is_folded && v.rows[2].fold_end_line == 6);
  assert(v.rows[3].line == 7 && !v.rows[3].is_folded);

  // Fold indicator background drawn right after "L1" when CUB_FACE_FOLD has HAS_BG.
  set_face(CUB_FACE_FOLD, CUB_FACE_HAS_FG | CUB_FACE_HAS_BG, 0x112233, 0x445566);
  ui_draw(null);
  UiLayout layout = ui_view_layout(ui_state(), v, api_buf(buf));
  int fold_x = layout.text_x + 2 * 10 + 5; // after "L1", inside " ..."
  int fold_y = v.rows[1].y_top + 10;
  assert(pixel_at(fold_x, fold_y) == 0x445566);

  // Clear folds restores all 8 lines.
  assert(cub_view_set_folds(view, null, 0) == CUB_OK);
  assert(cub_view_visible_range(view, &vr) == CUB_OK);
  assert(vr.row_count == 8);
}

// ---------------------------------------------------------------------------
// Narrowing: clipping first/last lines, mid-line bounds, mode-line %p/%L
// ---------------------------------------------------------------------------
fn void test_rows_narrowing_and_mode_line() @test
{
  String text = "aa\nbb\ncc\ndd\nee\n";
  long buf;
  long view = rows_open_view(text, &buf, 200, 100, CUB_VIEW_ACTIVE | CUB_VIEW_SHOW_MODE_LINE);
  defer close_test_view(buf);

  // Validation
  assert(cub_view_set_narrow(view, 1, -1) == CUB_E_RANGE);
  assert(cub_view_set_narrow(view, 5, 2) == CUB_E_RANGE);
  assert(cub_view_set_narrow(view, 0, 999) == CUB_E_RANGE);

  // Narrow to "b\ncc\nd" (bytes 4..10)
  assert(cub_view_set_narrow(view, 4, 10) == CUB_OK);
  rows_set_state(view, buf, 4);
  CubVisibleRange vr;
  assert(cub_view_visible_range(view, &vr) == CUB_OK);
  assert(vr.first_line == 1 && vr.last_line == 3);
  assert(vr.first_byte == 4 && vr.last_byte == 10);
  assert(vr.row_count == 3);

  // point_x on first narrowed line measures from byte 4 ("b"), not byte 3 ("bb").
  rows_set_state(view, buf, 5);
  assert(cub_view_point_x(view) == 10);

  // pos_at clamps to [4, 10].
  assert(cub_view_pos_at(view, 0, 0) == 4);
  assert(cub_view_pos_at(view, 500, 500) == 10);

  // Mode-line %L and %p respect narrowing.
  UiView* v = ui_view(view);
  TextBuf* tb = api_buf(buf);
  NarrowBounds nb = compute_narrow_bounds(tb, v.narrowed, v.narrow_start, v.narrow_end);
  char[64] out;
  assert(expand_mode_line(out[..], "%l/%L %p", tb, 6, 4, 1, 2, &nb, &v.folds) == "2/3 Top");
  assert(expand_mode_line(out[..], "%l/%L %p", tb, 6, 4, 2, 2, &nb, &v.folds) == "2/3 Bot");
  assert(expand_mode_line(out[..], "%l/%L %p", tb, 6, 4, 1, 3, &nb, &v.folds) == "2/3 All");

  // Clear narrowing: full buffer is visible again (limited only by viewport height).
  assert(cub_view_set_narrow(view, 0, -1) == CUB_OK);
  assert(cub_view_visible_range(view, &vr) == CUB_OK);
  assert(vr.first_line == 0 && vr.first_byte == 0 && vr.last_line == 2 && vr.last_byte == 8);
  set_rect(view, 0, 0, 200, 200, CUB_VIEW_ACTIVE | CUB_VIEW_SHOW_MODE_LINE);
  assert(cub_view_visible_range(view, &vr) == CUB_OK);
  assert(vr.first_byte == 0 && vr.last_byte == (long)tb.len() && vr.row_count == 6);
}

// ---------------------------------------------------------------------------
// scroll_by_px, scroll_by_rows, ensure_visible, recenter_anchor
// ---------------------------------------------------------------------------
fn void test_rows_scroll_and_recenter() @test
{
  String text;
  @pool()
  {
    DString d;
    for (int i = 0; i < 40; i++) d.appendf("line %02d\n", i);
    text = d.str_view().copy(mem);
  };
  defer free(text);

  long buf;
  // rect_h = 124, pad_y = 12 -> usable_h = 100 -> 5 visible rows (line_h = 20)
  long view = rows_open_view(text, &buf, 200, 124, 0);
  defer close_test_view(buf);
  assert(cub_view_visible_lines(view) == 5);

  rows_set_state(view, buf, 0, 2, 0, 5);
  CubScrollAnchor a;

  // scroll_by_px does NOT mutate v.state
  assert(cub_view_scroll_by_px(view, 25, &a) == CUB_OK);
  assert(a.line == 3 && a.row_byte == 0 && a.y_px == 10);
  assert(ui_view(view).state.scroll_line == 2 && ui_view(view).state.scroll_y_px == 5);

  // scroll_by_px negative crosses upward across rows and clamps at 0.
  assert(cub_view_scroll_by_px(view, -30, &a) == CUB_OK);
  assert(a.line == 0 && a.row_byte == 0 && a.y_px == 15);
  assert(cub_view_scroll_by_px(view, -500, &a) == CUB_OK);
  assert(a.line == 0 && a.row_byte == 0 && a.y_px == 0);

  // scroll_by_rows snaps y_px = 0.
  assert(cub_view_scroll_by_rows(view, 3, &a) == CUB_OK);
  assert(a.line == 5 && a.row_byte == 0 && a.y_px == 0);
  assert(cub_view_scroll_by_rows(view, -100, &a) == CUB_OK);
  assert(a.line == 0 && a.row_byte == 0 && a.y_px == 0);
  assert(cub_view_scroll_by_rows(view, 1000, &a) == CUB_OK);
  assert(a.line == 40 && a.y_px == 0);

  // recenter_anchor: 0=center, 1=top, 2=bottom
  long pos20 = (long)api_buf(buf).line_to_byte(20);
  assert(cub_view_recenter_anchor(view, pos20, 1, &a) == CUB_OK);
  assert(a.line == 20 && a.y_px == 0);
  assert(cub_view_recenter_anchor(view, pos20, 0, &a) == CUB_OK);
  assert(a.line == 18 && a.y_px == 0); // 20 - 5/2
  assert(cub_view_recenter_anchor(view, pos20, 2, &a) == CUB_OK);
  assert(a.line == 16 && a.y_px == 0); // 20 - 4
  assert(cub_view_recenter_anchor(view, pos20, 99, &a) == CUB_E_INVALID);

  // ensure_visible: inside safe band keeps anchor unchanged.
  rows_set_state(view, buf, 0, 10, 0, 0);
  long pos12 = (long)api_buf(buf).line_to_byte(12);
  assert(cub_view_ensure_visible(view, pos12, 1, 0, &a) == CUB_OK);
  assert(a.line == 10 && a.y_px == 0);

  // Conservative minimal step for nearby edge.
  long pos15 = (long)api_buf(buf).line_to_byte(15);
  assert(cub_view_ensure_visible(view, pos15, 1, 2, &a) == CUB_OK);
  assert(a.line == 12 && a.y_px == 0); // 15 lands at row 3 = 5 - 1 - 1

  // Always minimal when conservative >= 10000.
  long pos30 = (long)api_buf(buf).line_to_byte(30);
  assert(cub_view_ensure_visible(view, pos30, 1, 10000, &a) == CUB_OK);
  assert(a.line == 27 && a.y_px == 0);

  // Far jump with conservative == 0 recenters vertically.
  assert(cub_view_ensure_visible(view, pos30, 1, 0, &a) == CUB_OK);
  assert(a.line == 28 && a.y_px == 0); // 30 - 5/2
}

// ---------------------------------------------------------------------------
// visual_move with goal_x preservation across short lines and wrapped rows
// ---------------------------------------------------------------------------
fn void test_rows_visual_move_and_goal_x() @test
{
  String text = "0123456789abcdefghij\nhi\n0123456789";
  long buf;
  long view = rows_open_view(text, &buf, 132, 200, 0); // 10 cols usable
  defer close_test_view(buf);
  rows_set_state(view, buf, 0, 0, 0, 0, 0, 1);

  int out_x = -1;
  // Start at byte 5 (col 5 on row 0: "0123456789")
  long p = cub_view_visual_move(view, 5, 1, -1, &out_x);
  assert(out_x == 50);
  assert(p == 15); // col 5 on row 1: "abcdefghij"

  // Move down to short line "hi" -> clamps to EOL (byte 23), preserves out_x = 50.
  p = cub_view_visual_move(view, p, 1, out_x, &out_x);
  assert(out_x == 50);
  assert(p == 23);

  // Move down again to "0123456789" -> restores col 5 (byte 29).
  p = cub_view_visual_move(view, p, 1, out_x, &out_x);
  assert(out_x == 50);
  assert(p == 29);

  // Move back up by 2 rows -> lands back at byte 15.
  p = cub_view_visual_move(view, p, -2, out_x, &out_x);
  assert(p == 15);
}

// ---------------------------------------------------------------------------
// Fill-column ruler and whitespace indicator pixels
// ---------------------------------------------------------------------------
fn void test_rows_fill_column_and_whitespace_pixels() @test
{
  String text = "\ta b  ";
  long buf;
  long view = rows_open_view(text, &buf, 300, 120, 0);
  defer close_test_view(buf);

  set_face(CUB_FACE_WHITESPACE, CUB_FACE_HAS_FG, 0xaa33cc);
  rows_set_state(view, buf, 0, 0, 0, 0, 0, 0, 8, CUB_WS_TABS | CUB_WS_TRAILING | CUB_WS_SPACES);
  ui_draw(null);

  UiLayout layout = ui_view_layout(ui_state(), ui_view(view), api_buf(buf));
  // Fill-column ruler at col 8 (x = text_x + 80).
  int ruler_x = layout.text_x + 8 * 10;
  assert(pixel_at(ruler_x, layout.text_y + 30) == 0xaa33cc);
  assert(pixel_at(ruler_x + 1, layout.text_y + 30) != 0xaa33cc);

  // Tab indicator (bytes 0..1, tab_width 2 -> 20px wide: cell [text_x, text_x + 20)).
  assert(pixel_at(layout.text_x + 10, layout.text_y + 10) == 0xaa33cc);

  // Space indicator between 'a' and 'b' (col 3 -> x = text_x + 30..40).
  assert(pixel_at(layout.text_x + 34, layout.text_y + 9) == 0xaa33cc);

  // Trailing space indicator after 'b' (col 5 -> x = text_x + 50..60).
  assert(pixel_at(layout.text_x + 54, layout.text_y + 9) == 0xaa33cc);

  // Off when disabled.
  rows_set_state(view, buf, 0, 0, 0, 0, 0, 0, 0, 0);
  ui_draw(null);
  assert(pixel_at(ruler_x, layout.text_y + 30) != 0xaa33cc);
  assert(pixel_at(layout.text_x + 10, layout.text_y + 10) != 0xaa33cc);
}

// ---------------------------------------------------------------------------
// Giant 10 MB single line: bounded wrap + unwrapped scroll_x skipping
// ---------------------------------------------------------------------------
fn void test_rows_giant_line_bounded() @test
{
  const sz BIG = 10 << 20;
  char[] data = mem::new_array(char, BIG);
  defer free(data);
  for (sz i = 0; i < BIG; i++)
  {
    data[i] = (i % 13 == 12) ? ' ' : (char)('a' + (i % 26));
  }

  long buf;
  long view = rows_open_view((String)data, &buf, 800, 600, CUB_VIEW_ACTIVE);
  defer close_test_view(buf);

  // Wrapped at byte 0 and byte 5,000,000
  rows_set_state(view, buf, 0, 0, 0, 0, 0, 1);
  Clock c = clock::now();
  ui_draw(null);
  double wrap0_ms = (double)(long)c.to_now() / 1e6;

  rows_set_state(view, buf, 5_000_000, 0, 5_000_000, 0, 0, 1);
  c = clock::now();
  ui_draw(null);
  int px_mid = cub_view_point_x(view);
  CubScrollAnchor a;
  assert(cub_view_scroll_by_rows(view, -2, &a) == CUB_OK);
  assert(a.row_byte < 5_000_000 && a.row_byte >= 5_000_000 - 1024);
  double wrap_mid_ms = (double)(long)c.to_now() / 1e6;
  assert(px_mid >= 0);

  // Unwrapped scrolled deep to scroll_x = 500000 (warm cache frame).
  rows_set_state(view, buf, 50_000, 0, 0, 0, 500_000, 0);
  ui_draw(null); // prime scroll_x_cache
  c = clock::now();
  ui_draw(null);
  double scrollx_ms = (double)(long)c.to_now() / 1e6;

  // Generous sanity bounds proving O(bounded) work (never scans 10 MB!).
  assert(wrap0_ms < 50.0, "wrap draw at byte 0 should be fast");
  assert(wrap_mid_ms < 50.0, "wrap draw+scroll at byte 5M should be bounded");
  assert(scrollx_ms < 50.0, "unwrapped scroll_x=500000 should be fast");
}

// ---------------------------------------------------------------------------
// Regression: scroll_y_px invalidates row cache and shifts drawn row y
// ---------------------------------------------------------------------------
fn void test_rows_scroll_y_px_invalidates_cache() @test
{
  String text = "line0\nline1\nline2\nline3\nline4\n";
  long buf;
  long view = rows_open_view(text, &buf, 200, 120, 0);
  defer close_test_view(buf);

  UiView* v = ui_view(view);
  rows_set_state(view, buf, 0, 0, 0, 0);
  CubVisibleRange vr;
  assert(cub_view_visible_range(view, &vr) == CUB_OK);
  int y0 = v.rows[0].y_top;

  rows_set_state(view, buf, 0, 0, 0, 7);
  assert(cub_view_visible_range(view, &vr) == CUB_OK);
  assert(v.rows[0].y_top == y0 - 7, "scroll_y_px must invalidate row cache and shift y_top");
  assert(v.row_key.scroll_y_px == 7);

  rows_set_state(view, buf, 0, 0, 0, 0);
  assert(cub_view_visible_range(view, &vr) == CUB_OK);
  assert(v.rows[0].y_top == y0);
}

// ---------------------------------------------------------------------------
// Regression: WrapCache drops checkpoints after edit and invalidates on line_end change (H2)
// ---------------------------------------------------------------------------
fn void test_rows_wrap_cache_edit_and_narrow_invalidation() @test
{
  // Build a wrapped line long enough (> WRAP_CHECKPOINT_STEP) to populate checkpoints.
  char[] data = mem::new_array(char, 3000);
  defer free(data);
  for (sz i = 0; i < data.len; i++) data[i] = (i % 7 == 6) ? ' ' : 'a';

  long buf;
  long view = rows_open_view((String)data, &buf, 132, 200, CUB_VIEW_ACTIVE); // usable_w = 100
  defer close_test_view(buf);

  UiView* v = ui_view(view);
  TextBuf* tb = api_buf(buf);
  rows_set_state(view, buf, 2500, 0, 0, 0, 0, 1);
  CubVisibleRange vr;
  assert(cub_view_visible_range(view, &vr) == CUB_OK);
  long s1, e1;
  assert(cub_view_visual_line_bounds(view, 2500, &s1, &e1) == CUB_OK);
  assert(v.wrap_cache.cp_len > 0, "checkpoints should be populated");
  assert(v.wrap_cache.last_row_valid);

  // Edit near the beginning of the cached wrapped line: checkpoints must be dropped and rows updated.
  tb.insert(0, "ZZZZZ ");
  rows_set_state(view, buf, 2506, 0, 0, 0, 0, 1);
  long s2, e2;
  assert(cub_view_visual_line_bounds(view, 2506, &s2, &e2) == CUB_OK);
  assert(s2 != s1 || e2 != e1, "edit must update wrap breakpoints");
  // Confirm freshly wrapped result matches a view with a cold cache.
  v.wrap_cache.invalidate();
  long s_cold, e_cold;
  assert(cub_view_visual_line_bounds(view, 2506, &s_cold, &e_cold) == CUB_OK);
  assert(s2 == s_cold && e2 == e_cold, "edited WrapCache must match cold wrap");

  // H2: narrowing on an already-drawn wrapped view changes line_end without changing line_start.
  String ntext = "public part | SECRET tail that is narrowed away\nnext\n";
  tb.delete(0, tb.len());
  tb.insert(0, ntext);
  rows_set_state(view, buf, 0, 0, 0, 0, 0, 1);
  ui_draw(null);
  assert(cub_view_visible_range(view, &vr) == CUB_OK);
  assert(vr.last_byte == (long)ntext.len);

  assert(cub_view_set_narrow(view, 0, 11) == CUB_OK);
  ui_draw(null);
  assert(cub_view_visible_range(view, &vr) == CUB_OK);
  assert(vr.first_byte == 0 && vr.last_byte == 11, "narrow must update visible_range immediately");
  long ns, ne;
  assert(cub_view_visual_line_bounds(view, 0, &ns, &ne) == CUB_OK);
  assert(ns == 0 && ne <= 11, "visual_line_bounds must stay within narrowed line_end");

  // Widen restores full line immediately.
  assert(cub_view_set_narrow(view, 0, -1) == CUB_OK);
  ui_draw(null);
  assert(cub_view_visible_range(view, &vr) == CUB_OK);
  assert(vr.last_byte == (long)ntext.len);

  // Cursor drawn at narrowed mid-line end must NOT paint onto the hidden character at nb.end_byte.
  assert(cub_view_set_narrow(view, 0, 11) == CUB_OK);
  rows_set_state(view, buf, 11, 0, 0, 0, 0, 0);
  set_rect(view, 0, 0, 600, 120, CUB_VIEW_ACTIVE);
  ui_draw(null);
  UiLayout layout = ui_view_layout(ui_state(), v, tb);
  int cur_x = layout.text_x + cub_view_point_x(view);
  assert(cur_x == layout.text_x + 110);
  assert(pixel_at(cur_x, layout.text_y + 10) == 0xff0000, "cursor must be drawn at narrowed end byte 11");
  assert(pixel_at(cur_x + 10, layout.text_y + 10) != 0xff0000, "cursor must not be drawn past narrowed end");
}

// ---------------------------------------------------------------------------
// Regression: H3 FoldSet.set fast on 50k sorted and shuffled folds
// ---------------------------------------------------------------------------
fn void test_rows_foldset_sort_perf() @test
{
  const int N = 50_000;
  CubFoldRange[] sorted = mem::new_array(CubFoldRange, N);
  CubFoldRange[] shuf = mem::new_array(CubFoldRange, N);
  defer free(sorted);
  defer free(shuf);
  for (int i = 0; i < N; i++)
  {
    sorted[i] = { (long)i * 4, (long)i * 4 + 2 };
    shuf[i] = sorted[i];
  }
  RowRng rng = { 0x123456789ABCDEF };
  for (int i = N - 1; i > 0; i--)
  {
    int j = (int)(rng.next() % (ulong)(i + 1));
    CubFoldRange tmp = shuf[i];
    shuf[i] = shuf[j];
    shuf[j] = tmp;
  }

  FoldSet fs;
  defer fs.free();

  Clock c = clock::now();
  assert(fs.set(sorted.ptr, N) == CUB_OK);
  double sorted_ms = (double)(long)c.to_now() / 1e6;
  assert(fs.folds.len == N);

  c = clock::now();
  assert(fs.set(shuf.ptr, N) == CUB_OK);
  double shuf_ms = (double)(long)c.to_now() / 1e6;
  assert(fs.folds.len == N);
  assert(fs.folds[0].start_line == 0 && fs.folds[N - 1].start_line == (long)(N - 1) * 4);

  assert(sorted_ms < 50.0, "50k sorted folds must not degrade to quadratic");
  assert(shuf_ms < 100.0, "50k shuffled folds must sort in O(N log N)");
}

// ---------------------------------------------------------------------------
// Regression: M1 canonical wrap breaks independent of query position
// ---------------------------------------------------------------------------
fn void test_rows_canonical_wrap_segments() @test
{
  char[] data = mem::new_array(char, 20_000);
  defer free(data);
  for (sz i = 0; i < data.len; i++) data[i] = 'a';

  long buf;
  long view = rows_open_view((String)data, &buf, 132, 200, 0); // 10 cols
  defer close_test_view(buf);

  long s0, e0;
  rows_set_state(view, buf, 10_000, 0, 0, 0, 0, 1);
  assert(cub_view_visual_line_bounds(view, 10_000, &s0, &e0) == CUB_OK);
  for (long p = s0; p < e0; p++)
  {
    long sp, ep;
    assert(cub_view_visual_line_bounds(view, p, &sp, &ep) == CUB_OK);
    assert(sp == s0 && ep == e0, "row bounds must not depend on query offset");
  }

  // Scroll forward then backward must return to exact starting anchor.
  rows_set_state(view, buf, 10_000, 0, 10_000, 0, 0, 1);
  CubScrollAnchor a0, a1, a2;
  assert(cub_view_scroll_by_rows(view, 0, &a0) == CUB_OK);
  rows_set_state(view, buf, a0.row_byte, a0.line, a0.row_byte, 0, 0, 1);
  assert(cub_view_scroll_by_rows(view, 1, &a1) == CUB_OK);
  assert(a1.row_byte > a0.row_byte, "scroll +1 must advance");
  rows_set_state(view, buf, a1.row_byte, a1.line, a1.row_byte, 0, 0, 1);
  assert(cub_view_scroll_by_rows(view, -1, &a2) == CUB_OK);
  assert(a2.row_byte == a0.row_byte, "scroll -1 must undo scroll +1 exactly");
}

// ---------------------------------------------------------------------------
// Regression: M2 snap_utf8_start & scrolling on invalid UTF-8
// ---------------------------------------------------------------------------
fn void test_rows_invalid_utf8_scroll() @test
{
  char[] data = mem::new_array(char, 2000);
  defer free(data);
  for (sz i = 0; i < data.len; i++) data[i] = 0x80;

  long buf;
  long view = rows_open_view((String)data, &buf, 132, 200, 0);
  defer close_test_view(buf);
  TextBuf* tb = api_buf(buf);

  assert(snap_utf8_start(tb, 72, 0) == 72, "lone 0x80 must not walk backward");
  rows_set_state(view, buf, 0, 0, 0, 0, 0, 1);
  CubScrollAnchor a;
  assert(cub_view_scroll_by_rows(view, 1, &a) == CUB_OK);
  assert(a.row_byte == 10, "scroll +1 on lone 0x80 must advance by 1 row (10 cols)");
  rows_set_state(view, buf, a.row_byte, a.line, a.row_byte, 0, 0, 1);
  CubVisibleRange vr;
  assert(cub_view_visible_range(view, &vr) == CUB_OK);
  assert(vr.first_byte == 10);

  // Valid multi-byte sequence still snaps back to its lead byte.
  tb.insert(0, "\xc3\xa9\x80");
  assert(snap_utf8_start(tb, 0, 0) == 0);
  assert(snap_utf8_start(tb, 1, 0) == 0);
  assert(snap_utf8_start(tb, 2, 0) == 2);
}

// ---------------------------------------------------------------------------
// Regression: M5 1-row / fitting view never stays half-hidden on scroll_by_px
// ---------------------------------------------------------------------------
fn void test_rows_scroll_by_px_clamps_fitting_view() @test
{
  long buf;
  long view = rows_open_view("one line only", &buf, 200, 200, 0);
  defer close_test_view(buf);

  rows_set_state(view, buf, 0, 0, 0, 0);
  CubScrollAnchor a;
  assert(cub_view_scroll_by_px(view, 6, &a) == CUB_OK);
  assert(a.line == 0 && a.row_byte == 0 && a.y_px == 0);
  assert(cub_view_scroll_by_px(view, 15, &a) == CUB_OK);
  assert(a.line == 0 && a.row_byte == 0 && a.y_px == 0);

  // 1-row minibuffer-sized rect.
  set_rect(view, 0, 0, 200, 28, 0);
  rows_set_state(view, buf, 0, 0, 0, 0);
  assert(cub_view_scroll_by_px(view, 5, &a) == CUB_OK);
  assert(a.line == 0 && a.y_px == 0);
}

// ---------------------------------------------------------------------------
// Regression: mode-line %p never says "All" when wrapped rows overflow viewport
// ---------------------------------------------------------------------------
fn void test_rows_mode_line_percent_wrapped() @test
{
  char[] data = mem::new_array(char, 400);
  defer free(data);
  for (sz i = 0; i < data.len; i++) data[i] = 'a';

  long buf;
  long view = rows_open_view((String)data, &buf, 132, 100, CUB_VIEW_ACTIVE | CUB_VIEW_SHOW_MODE_LINE);
  defer close_test_view(buf);
  UiState* u = ui_state();
  UiView* v = ui_view(view);
  TextBuf* tb = api_buf(buf);
  NarrowBounds nb = compute_narrow_bounds(tb, v.narrowed, v.narrow_start, v.narrow_end);
  CubViewRect rect = ui_view_rect(u, v);
  UiConfig vcfg = view_cfg(u, v);
  UiLayout layout = u.r.view_layout(&vcfg, &rect, nb.line_count, v.prompt);
  char[64] out;

  // At top: must say "Top", not "All".
  rows_set_state(view, buf, 0, 0, 0, 0, 0, 1);
  ensure_rows(u, v, tb, &rect, &layout, &nb);
  assert(expand_mode_line(out[..], "%p", tb, 0, 4, 0, layout.visible_lines, &nb, &v.folds,
                          v.rows[:v.rows_len], layout.text_y, layout.text_y1, true, 0, 0) == "Top");

  // In the middle: must say "NN%".
  rows_set_state(view, buf, 200, 0, 200, 0, 0, 1);
  ensure_rows(u, v, tb, &rect, &layout, &nb);
  assert(expand_mode_line(out[..], "%p", tb, 200, 4, 0, layout.visible_lines, &nb, &v.folds,
                          v.rows[:v.rows_len], layout.text_y, layout.text_y1, true, 200, 0) == "50%");

  // At bottom: must say "Bot".
  rows_set_state(view, buf, 390, 0, 390, 0, 0, 1);
  ensure_rows(u, v, tb, &rect, &layout, &nb);
  assert(expand_mode_line(out[..], "%p", tb, 390, 4, 0, layout.visible_lines, &nb, &v.folds,
                          v.rows[:v.rows_len], layout.text_y, layout.text_y1, true, 390, 0) == "Bot");
}

// ---------------------------------------------------------------------------
// Per-view tab_width: two views on the same buffer measure, hit-test, and wrap independently
// ---------------------------------------------------------------------------
fn void test_rows_per_view_tab_width() @test
{
  String text = "\ta\tb\tc";
  long buf;
  long v1 = rows_open_view(text, &buf, 132, 200, CUB_VIEW_ACTIVE); // usable_w = 100 (10 cols)
  defer close_test_view(buf);
  long v2 = cub_view_new(buf);
  assert(v2 > 0);
  set_rect(v2, 0, 0, 132, 200, 0);
  set_views({ v1, v2 });

  // Validation: negative tab_width rejected.
  CubViewState bad = { .buf = buf, .tab_width = -1 };
  assert(cub_view_set(v1, &bad) == CUB_E_INVALID);

  // v1 uses tab_width = 2; v2 uses tab_width = 8.
  rows_set_state(v1, buf, 1, 0, 0, 0, 0, 1, 0, 0, 2);
  rows_set_state(v2, buf, 1, 0, 0, 0, 0, 1, 0, 0, 8);
  assert(cub_view_point_x(v1) == 20);
  assert(cub_view_point_x(v2) == 80);

  // pos_at reflects each view's tab width independently:
  // at x = 30px, v1 (tab_width=2 -> tab [0,20), 'a' [20,30)) is past 'a' (byte 2),
  // while v2 (tab_width=8 -> tab [0,80)) is in the left half of the tab (byte 0).
  UiLayout l1 = ui_view_layout(ui_state(), ui_view(v1), api_buf(buf));
  assert(cub_view_pos_at(v1, l1.text_x + 30, l1.text_y + 10) == 2);
  assert(cub_view_pos_at(v2, l1.text_x + 30, l1.text_y + 10) == 0);

  // Wrapping differs: at 10 cols usable, tab_width=2 fits whole "\ta\tb\tc" on 1 row,
  // while tab_width=8 wraps onto multiple rows.
  CubVisibleRange vr1, vr2;
  assert(cub_view_visible_range(v1, &vr1) == CUB_OK);
  assert(cub_view_visible_range(v2, &vr2) == CUB_OK);
  assert(vr1.row_count == 1, "tab_width=2 fits on 1 row");
  assert(vr2.row_count > 1, "tab_width=8 wraps across multiple rows");

  // Mode-line %c uses view's effective tab_width.
  char[32] out;
  UiState* u = ui_state();
  UiConfig c1 = view_cfg(u, ui_view(v1));
  UiConfig c2 = view_cfg(u, ui_view(v2));
  assert(expand_mode_line(out[..], "%c", api_buf(buf), 1, c1.tab_width, 0, 10) == "3");
  assert(expand_mode_line(out[..], "%c", api_buf(buf), 1, c2.tab_width, 0, 10) == "9");
}

// ---------------------------------------------------------------------------
// Regression (LOW 1): wrap segments backtrack to whitespace so prose never splits words
// ---------------------------------------------------------------------------
fn void test_rows_wrap_segment_word_boundary() @test
{
  String phrase = "alphabet soup ";
  const sz REPS = 1500; // 21,000 bytes -> spans 4096, 8192, 12288, 16384, 20480
  char[] data = mem::new_array(char, phrase.len * REPS);
  defer free(data);
  for (sz r = 0; r < REPS; r++)
  {
    mem::copy(&data[r * phrase.len], phrase.ptr, phrase.len);
  }

  long buf;
  long view = rows_open_view((String)data, &buf, 432, 200, 0); // usable_w = 400 (40 cols)
  defer close_test_view(buf);
  rows_set_state(view, buf, 0, 0, 0, 0, 0, 1);

  long q = 0;
  long rows = 0;
  while (q < (long)data.len)
  {
    long a, ae;
    assert(cub_view_visual_line_bounds(view, q, &a, &ae) == CUB_OK);
    long d = cub_view_visual_move(view, q, 1, 0, null);
    long b, be;
    assert(cub_view_visual_line_bounds(view, d, &b, &be) == CUB_OK);
    if (b == a) break;
    assert(data[(sz)(b - 1)] == ' ', "wrap segment boundary must not split inside a word");
    q = d;
    rows += 1;
  }
  assert(rows > 100);
}

// ---------------------------------------------------------------------------
// Regression (LOW 2): WrapCache.sync invalidates on same-length edits (edits counter)
// ---------------------------------------------------------------------------
fn void test_rows_wrap_cache_same_len_edit_invalidates() @test
{
  // Build a 3000-byte wrapped line so WrapCache populates both checkpoints and last_row_*.
  char[] data = mem::new_array(char, 3000);
  defer free(data);
  for (sz i = 0; i < data.len; i++) data[i] = (i % 7 == 6) ? ' ' : 'a';

  long buf;
  long view = rows_open_view((String)data, &buf, 132, 200, CUB_VIEW_ACTIVE); // usable_w = 100 (10 cols)
  defer close_test_view(buf);

  UiView* v = ui_view(view);
  TextBuf* tb = api_buf(buf);
  rows_set_state(view, buf, 2500, 0, 0, 0, 0, 1);

  long s1, e1;
  assert(cub_view_visual_line_bounds(view, 2500, &s1, &e1) == CUB_OK);
  assert(v.wrap_cache.cp_len > 0, "checkpoints must be populated");
  assert(v.wrap_cache.last_row_valid, "last_row cache must be populated");
  sz orig_len = tb.len();

  // Same-length in-place replacement inside the cached row changes wrap breaks without
  // changing line_start (0) or line_end (orig_len): ONLY tb.edits changes.
  assert(s1 >= 0 && (sz)s1 + 10 <= orig_len);
  tb.delete((sz)s1, (sz)s1 + 10);
  tb.insert((sz)s1, "bbbbbbbbbb");
  assert(tb.len() == orig_len, "line_end must stay identical for this test");

  long s2, e2;
  assert(cub_view_visual_line_bounds(view, 2500, &s2, &e2) == CUB_OK);
  assert(s2 != s1 || e2 != e1, "same-length edit must invalidate WrapCache via edits counter");

  v.wrap_cache.invalidate();
  long s_cold, e_cold;
  assert(cub_view_visual_line_bounds(view, 2500, &s_cold, &e_cold) == CUB_OK);
  assert(s2 == s_cold && e2 == e_cold, "warm WrapCache after same-length edit must match cold wrap");
}

// WrapCache checkpoints must survive row movement when the view has layout spans.
fn void test_rows_wrap_cache_layout_spans() @test
{
  char[] data = mem::new_array(char, 3000);
  defer free(data);
  for (sz i = 0; i < data.len; i++) data[i] = (i % 7 == 6) ? ' ' : 'a';

  long buf;
  long view = rows_open_view((String)data, &buf, 132, 200, CUB_VIEW_ACTIVE);
  defer close_test_view(buf);

  UiView* v = ui_view(view);
  rows_set_state(view, buf, 2500, 0, 0, 0, 0, 1);

  CubSpan[1] spans = { { 0, 3000, 10, 10 } };
  assert(cub_view_set_layout_spans(view, &spans[0], 1) == CUB_OK);
  assert(v.layout_gen != 0, "layout spans must bump the layout generation");

  long s1, e1;
  assert(cub_view_visual_line_bounds(view, 2500, &s1, &e1) == CUB_OK);
  assert(v.wrap_cache.cp_len > 0, "checkpoints must be populated");

  int x;
  long moved = cub_view_visual_move(view, 2500, 1, -1, &x);
  assert(moved > 2500, "must move to the next wrapped row on the same line");
  assert(v.wrap_cache.cp_len > 0, "layout spans must not clear the wrap checkpoints");
}
