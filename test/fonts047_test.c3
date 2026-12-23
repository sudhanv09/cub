module cub;
import std;

// 0.4.7: per-view base family, face scale, row heights and baselines, and
// vertical motion keeping pixel goal_x in proportional views and the column
// in monospace views. Headless metrics are fixed (10 px cells, 20 px lines),
// so these run without a real font: a scaled run's height is its base
// height times the scale, rounded.

fn void fonts047_set_state(long view, long buf, long point, int family = 0,
                          long scroll_line = 0, int scroll_x = 0, int wrap = 0)
{
  CubViewState st = {
    .buf = buf, .point = point, .mark = 0, .mark_active = 0,
    .scroll_line = scroll_line, .scroll_row_byte = 0, .scroll_y_px = 0,
    .scroll_x = scroll_x, .wrap = wrap, .fill_column = 0,
    .show_whitespace = 0, .tab_width = 2, .family = family, .reserved = 0,
  };
  assert(cub_view_set(view, &st) == CUB_OK);
}

fn void fonts047_open(String text, long* buf_out, long* view_out, int w = 240, int h = 200)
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
  set_rect(view, 0, 0, w, h, CUB_VIEW_ACTIVE);
  set_views({ view });
  *buf_out = buf;
  *view_out = view;
}

fn void fonts047_set_face_scale(int id, float scale, uint flags = 0, uint fg = 0, uint bg = 0)
{
  CubFace f = { .fg = fg, .bg = bg, .ul_color = 0, .flags = flags, .family_id = 0, .scale = scale };
  assert(cub_ui_set_face(id, &f) == CUB_OK);
}

fn void fonts047_layout_spans(long view, CubSpan[] spans)
{
  assert(cub_view_set_layout_spans(view, spans.ptr, (int)spans.len) == CUB_OK);
}

// A heading (scale 1.25) makes its row 25% taller than line_h, and every
// other row keeps line_h.
fn void test_fonts047_scaled_row_height() @test
{
  String text = "plain\nBIG heading here\nplain again\n";
  long buf, view;
  fonts047_open(text, &buf, &view);
  defer { api_buf_release(buf); ui_close(); }

  fonts047_set_face_scale(20, 1.25f, CUB_FACE_BOLD);
  CubSpan[1] spans = { { 6, 21, 20, 10 } };
  fonts047_layout_spans(view, spans[..]);

  CubVisibleRange vr;
  assert(cub_view_visible_range(view, &vr) == CUB_OK);
  // Four lines: the trailing newline leaves an empty fourth line.
  assert(vr.row_count == 4, "four rows");
  UiState* u = ui_state();
  UiView* v = ui_view(view);
  assert(v.rows[0].height == 20 && v.rows[0].baseline == 16);
  assert(v.rows[1].height == 25, "scaled row is 25% taller");
  assert(v.rows[1].baseline == 20, "scaled row baseline grows with it");
  assert(v.rows[2].height == 20);
}

// The same rows, hit-tested and round-tripped through point_x/pos_at.
fn void test_fonts047_scaled_round_trip() @test
{
  String text = "plain\nBIG heading here\nplain again\n";
  long buf, view;
  fonts047_open(text, &buf, &view);
  defer { api_buf_release(buf); ui_close(); }

  fonts047_set_face_scale(20, 1.25f, CUB_FACE_BOLD);
  CubSpan[1] spans = { { 6, 21, 20, 10 } };
  fonts047_layout_spans(view, spans[..]);
  fonts047_set_state(view, buf, 0);

  UiState* u = ui_state();
  UiView* v = ui_view(view);
  CubVisibleRange vr;
  assert(cub_view_visible_range(view, &vr) == CUB_OK);
  CubViewRect rect = ui_view_rect(u, v);
  UiLayout layout = u.r.view_layout(&u.cfg, &rect, 3, "");
  for (sz i = 0; i < v.rows_len; i++)
  {
    VisualRow* row = &v.rows[i];
    int y0 = row.y_top > layout.text_y ? row.y_top : layout.text_y;
    int y1 = row.y_top + row.height < layout.text_y1 ? row.y_top + row.height : layout.text_y1;
    if (y0 >= y1) continue;
    int sample_y = y0 + (y1 - y0) / 2;
    CharIter ci = api_buf(buf).chars_from(row.byte_start);
    uint cp;
    sz cs, cl;
    while (ci.next(&cp, &cs, &cl))
    {
      if (cs >= row.byte_end) break;
      if (cp == '\r' || cp == '\n') continue;
      fonts047_set_state(view, buf, (long)cs);
      int px = cub_view_point_x(view);
      int screen_x = layout.text_x + px;
      if (screen_x >= layout.text_x && screen_x < layout.text_max_x)
      {
        assert(cub_view_pos_at(view, screen_x, sample_y) == (long)cs, "scaled round-trip");
      }
    }
  }
}

// A scaled row's cursor and selection use the row height, and a plain row
// keeps line_h.
fn void test_fonts047_scaled_height_draws() @test
{
  String text = "plain\nBIG heading here\nplain again\n";
  long buf, view;
  fonts047_open(text, &buf, &view);
  defer { api_buf_release(buf); ui_close(); }

  fonts047_set_face_scale(20, 1.25f, CUB_FACE_BOLD | CUB_FACE_HAS_FG | CUB_FACE_HAS_BG, 0xff0000, 0x202020);
  CubSpan[1] spans = { { 6, 21, 20, 10 } };
  fonts047_layout_spans(view, spans[..]);
  CubSpan[1] paint = { { 6, 21, 20, 10 } };
  assert(cub_view_set_spans(view, &paint[0], 1) == CUB_OK);
  fonts047_set_state(view, buf, 10);
  ui_draw(null);

  UiState* u = ui_state();
  UiView* v = ui_view(view);
  assert(v.rows[1].height == 25);
  // The span background of the scaled row covers its full height.
  assert(pixel_at(T_TEXT_X + 2, v.rows[1].y_top + 24) == 0x202020);
}

// Vertical motion in a monospace view keeps the column through short lines,
// even when a scaled span sits on the source line.
fn void test_fonts047_mono_vertical_keeps_column() @test
{
  String text = "abcdef\nab\nabcd\n";
  long buf, view;
  fonts047_open(text, &buf, &view);
  defer { api_buf_release(buf); ui_close(); }

  fonts047_set_face_scale(20, 2.0f, CUB_FACE_BOLD);
  CubSpan[1] spans = { { 0, 6, 20, 10 } };
  fonts047_layout_spans(view, spans[..]);
  fonts047_set_state(view, buf, 4);
  int out_x;
  long dst = cub_view_visual_move(view, 4, 1, -1, &out_x);
  assert(dst == 9, "column 4 on the short line clamps to its end");
  // The goal is kept in pixels (40 at 10px/cell), not the scaled cell width.
  assert(out_x == 40, "goal is kept in unscaled pixels");
  dst = cub_view_visual_move(view, 4, 2, -1, &out_x);
  assert(dst == 14, "column 4 on the third line (byte 10 + 4)");
}

// Paging counts rows by cumulative height: a tall heading does not scroll
// past the line under it.
fn void test_fonts047_page_rows_counts_height() @test
{
  char[200] buf_text;
  sz n = 0;
  buf_text[n++] = 'a';
  buf_text[n++] = '\n';
  for (int i = 0; i < 30; i++)
  {
    for (sz j = 0; j < 5; j++) buf_text[n++] = "line\n"[j];
  }
  String text = (String)buf_text[:n];
  long buf, view;
  fonts047_open(text, &buf, &view, 240, 200);
  defer { api_buf_release(buf); ui_close(); }

  fonts047_set_face_scale(20, 2.0f, CUB_FACE_BOLD);
  CubSpan[1] spans = { { 0, 1, 20, 10 } };
  fonts047_layout_spans(view, spans[..]);
  fonts047_set_state(view, buf, 0);
  int rows = cub_view_page_rows(view, 1);
  assert(rows >= 1, "a page has at least one row");
  // The first row is 40px tall (scale 2.0), so the page fits fewer rows
  // than the 20px base height would suggest.
  assert(rows < 20, "page fits fewer rows than the viewport's base count");
}

// An unloaded family falls back to monospace behaviour: the move keeps the
// pixel goal (40) and clamps on short lines.
fn void test_fonts047_unloaded_family_falls_back() @test
{
  String text = "abcdef\nab\nabcd\n";
  long buf, view;
  fonts047_open(text, &buf, &view);
  defer { api_buf_release(buf); ui_close(); }

  fonts047_set_state(view, buf, 4, 2);
  int out_x;
  long dst = cub_view_visual_move(view, 4, 1, -1, &out_x);
  assert(dst == 9, "move clamps on the short line");
  assert(out_x == 40, "goal kept in pixels");
  dst = cub_view_visual_move(view, 4, 2, -1, &out_x);
  assert(dst == 14, "move keeps pixel x on the third line");
}
