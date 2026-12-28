module cub;
import std;

// Headless metrics: 10 px per character, 20 px lines, 800x600 framebuffer.
// With the default layout: gutter 40, text_x 56, text_y 12, 26 visible lines.

const int T_TEXT_X = 56;
const int T_TEXT_Y = 12;

const uint T_BG      = 0x101820;
const uint T_SEL     = 0x2040c0;
const uint T_MATCH   = 0xc0a020;
const uint T_CUR_ROW = 0x303030;

fn CubUiConfig test_cub_config()
{
  return {
    .pad_x = 16,
    .pad_y = 12,
    .line_numbers = 2,
    .cursor_style = 0,
    .highlight_current_line = 0,
    .show_scrollbar = 1,
    .tab_width = 2,
    .bg = T_BG,
    .fg = 0xf0f0f0,
    .cursor = 0xff0000,
    .selection = T_SEL,
    .current_line_bg = T_CUR_ROW,
    .gutter_fg = 0x606060,
    .gutter_active_fg = 0xa0a0a0,
    .mode_line_bg = 0x202020,
    .mode_line_fg = 0xd0d0d0,
    .mode_line_border = 0x404040,
    .echo_bg = 0x181818,
    .echo_fg = 0xb0b0b0,
    .echo_error_fg = 0xe07070,
    .scrollbar_fg = 0x505050,
  };
}

// Fresh headless UI, one buffer holding `text`, one view on it.
fn long open_test_view(String text, long* buf_out)
{
  ui_close();
  ui_open_headless();
  CubUiConfig cfg = test_cub_config();
  assert(cub_ui_set_config(&cfg) == CUB_OK);

  long buf = api_buf_alloc();
  assert(buf > 0);
  api_buf(buf).insert(0, text);
  long view = cub_view_new(buf);
  assert(view > 0);
  *buf_out = buf;
  return view;
}

fn void close_test_view(long buf)
{
  api_buf_release(buf);
  ui_close();
}

// Makes the font file at `path` the default family's regular font.
fn void set_main_font(String path, float px)
{
  long font = cub_font_load(path.ptr, path.len, 0);
  assert(font > 0);
  CubFamily fonts = { .regular = font };
  assert(cub_family_set(CUB_FAMILY_DEFAULT, &fonts) == CUB_OK);
  assert(cub_ui_set_font_size(px) == CUB_OK);
}

fn void set_view(long view, long buf, long point, long mark = 0, int mark_active = 0, long scroll_line = 0, int scroll_x = 0)
{
  CubViewState st = { .buf = buf, .point = point, .mark = mark, .scroll_line = scroll_line, .mark_active = mark_active, .scroll_x = scroll_x };
  assert(cub_view_set(view, &st) == CUB_OK);
}

// Pixel color as 0xRRGGBB.
fn uint pixel_at(int x, int y)
{
  Renderer* r = &g_ui.r;
  sz i = ((sz)y * r.fb_w + x) * 4;
  return ((uint)r.pixels[i + 2] << 16) | ((uint)r.pixels[i + 1] << 8) | (uint)r.pixels[i];
}

// Color at the middle of column `col` on text line `row` (row 0 = first visible).
fn uint cell_color(int col, int row)
{
  return pixel_at(T_TEXT_X + col * 10 + 5, T_TEXT_Y + row * 20 + 10);
}

fn void test_ui_config_changes_layout() @test
{
  long buf;
  long view = open_test_view("hello\n", &buf);
  defer close_test_view(buf);

  assert(cub_view_text_width(view) == 800 - 4 - 56 - 16);

  CubUiConfig cfg = test_cub_config();
  cfg.line_numbers = 0;
  assert(cub_ui_set_config(&cfg) == CUB_OK);
  assert(cub_view_text_width(view) == 800 - 4 - 16 - 16);

  cfg.show_scrollbar = 0;
  assert(cub_ui_set_config(&cfg) == CUB_OK);
  assert(cub_view_text_width(view) == 800 - 16 - 16);

  cfg.pad_y = 52;
  assert(cub_ui_set_config(&cfg) == CUB_OK);
  assert(cub_view_visible_lines(view) == (600 - 56 - 104) / 20);
}

fn void test_ui_config_rejects_invalid() @test
{
  long buf;
  long view = open_test_view("hello\n", &buf);
  defer close_test_view(buf);

  int width = cub_view_text_width(view);
  CubUiConfig cfg = test_cub_config();
  cfg.tab_width = 0;
  assert(cub_ui_set_config(&cfg) == CUB_E_INVALID);
  cfg = test_cub_config();
  cfg.line_numbers = 3;
  assert(cub_ui_set_config(&cfg) == CUB_E_INVALID);
  cfg = test_cub_config();
  cfg.line_numbers = 0;
  cfg.pad_x = -1;
  assert(cub_ui_set_config(&cfg) == CUB_E_INVALID);
  assert(cub_ui_set_config(null) == CUB_E_INVALID);
  assert(cub_view_text_width(view) == width);
}

fn void test_ui_view_handles() @test
{
  long buf;
  long view = open_test_view("hello\n", &buf);
  defer close_test_view(buf);

  assert(cub_view_new(0) == CUB_E_BAD_HANDLE);
  assert(cub_view_new(MAX_BUFFERS + 1) == CUB_E_BAD_HANDLE);
  long unused = api_buf_alloc();
  api_buf_release(unused);
  assert(cub_view_new(unused) == CUB_E_BAD_HANDLE);

  CubViewState st = { .buf = buf };
  assert(cub_view_set(0, &st) == CUB_E_BAD_HANDLE);
  assert(cub_view_set(view + 5, &st) == CUB_E_BAD_HANDLE);
  assert(cub_view_set(view + 1, &st) == CUB_E_BAD_HANDLE); // not created yet
  assert(cub_view_set(view, null) == CUB_E_INVALID);

  CubViewState bad_buf = { .buf = unused };
  assert(cub_view_set(view, &bad_buf) == CUB_E_BAD_HANDLE);
  CubViewState bad_point = { .buf = buf, .point = 7 };
  assert(cub_view_set(view, &bad_point) == CUB_E_RANGE);
  CubViewState neg_point = { .buf = buf, .point = -1 };
  assert(cub_view_set(view, &neg_point) == CUB_E_RANGE);
  CubViewState bad_mark = { .buf = buf, .mark = 99, .mark_active = 1 };
  assert(cub_view_set(view, &bad_mark) == CUB_E_RANGE);
  CubViewState neg_scroll = { .buf = buf, .scroll_line = -1 };
  assert(cub_view_set(view, &neg_scroll) == CUB_E_RANGE);
  CubViewState ok = { .buf = buf, .point = 6 };
  assert(cub_view_set(view, &ok) == CUB_OK);

  assert(cub_view_visible_lines(0) == CUB_E_BAD_HANDLE);
  assert(cub_view_text_width(99) == CUB_E_BAD_HANDLE);
  assert(cub_view_point_x(view + 1) == CUB_E_BAD_HANDLE);
  assert(cub_view_pos_at(-3, 0, 0) == CUB_E_BAD_HANDLE);

  // A view whose buffer was freed reports a stale handle instead of faulting.
  long gone = api_buf_alloc();
  long orphan = cub_view_new(gone);
  assert(orphan > 0);
  api_buf_release(gone);
  assert(cub_view_point_x(orphan) == CUB_E_BAD_HANDLE);
  assert(cub_view_visible_lines(orphan) == CUB_E_BAD_HANDLE);
  ui_draw(null); // view 1 is still live; the orphan is ignored
}

fn void test_ui_view_table_fills_up() @test
{
  long buf;
  long first = open_test_view("x", &buf);
  defer close_test_view(buf);

  // Every slot hands out a distinct live id.
  long[MAX_VIEWS] ids;
  ids[0] = first;
  for (int i = 1; i < MAX_VIEWS; i++)
  {
    ids[i] = cub_view_new(buf);
    assert(ids[i] > 0);
    for (int j = 0; j < i; j++) assert(ids[j] != ids[i]);
  }
  assert(cub_view_new(buf) == CUB_E_INVALID);
  foreach (id : ids) assert(ui_view(id) != null);
}

fn void test_ui_visible_lines_headless() @test
{
  long buf;
  long view = open_test_view("a\nb\n", &buf);
  defer close_test_view(buf);

  // (600 - 28 mode - 28 echo - 2 * 12 pad) / 20
  assert(cub_view_visible_lines(view) == 26);
}

fn void test_ui_point_x_tab_stops() @test
{
  long buf;
  long view = open_test_view("a\tb\n\tb\nabcde\tb\n", &buf);
  defer close_test_view(buf);

  // tab_width 2 -> stops every 20 px. 'b' sits at the same x with or without a leading 'a'.
  set_view(view, buf, 2);
  assert(cub_view_point_x(view) == 20);
  set_view(view, buf, 5);
  assert(cub_view_point_x(view) == 20);
  set_view(view, buf, 1);
  assert(cub_view_point_x(view) == 10);
  set_view(view, buf, 4); // start of line 2
  assert(cub_view_point_x(view) == 0);

  // tab_width 4 -> stops every 40 px; a tab after 5 chars goes to column 8.
  CubUiConfig cfg = test_cub_config();
  cfg.tab_width = 4;
  assert(cub_ui_set_config(&cfg) == CUB_OK);
  set_view(view, buf, 2);
  assert(cub_view_point_x(view) == 40);
  set_view(view, buf, 5);
  assert(cub_view_point_x(view) == 40);
  set_view(view, buf, 13); // after "abcde\t"
  assert(cub_view_point_x(view) == 80);
  set_view(view, buf, 12); // after "abcde", before the tab
  assert(cub_view_point_x(view) == 50);
}

fn void test_ui_point_x_utf8() @test
{
  long buf;
  long view = open_test_view("h\xC3\xA9llo \xE2\x82\xAC!", &buf);
  defer close_test_view(buf);

  set_view(view, buf, 3); // after "hé"
  assert(cub_view_point_x(view) == 20);
  set_view(view, buf, 10); // after "héllo €"
  assert(cub_view_point_x(view) == 70);
}

// Every character boundary maps back to itself when clicked at its own x.
fn void check_round_trip(long view, long buf, int row)
{
  TextBuf* t = api_buf(buf);
  sz len = t.len();
  sz line_start = t.line_to_byte(row);
  sz pos = line_start;
  while (true)
  {
    set_view(view, buf, pos);
    int x = T_TEXT_X + cub_view_point_x(view);
    assert(cub_view_pos_at(view, x, T_TEXT_Y + row * 20 + 5) == pos);
    char[1] c = { '\n' };
    if (pos < len) t.read(pos, c[0:1]);
    if (c[0] == '\n') break;
    pos = t.next_char_boundary(pos);
  }
}

fn void test_ui_pos_at_round_trip() @test
{
  long buf;
  long view = open_test_view("plain ascii\nh\xC3\xA9llo \xE2\x82\xAC \xF0\x9F\x98\x80x\n\ta\tb\t\tc\nabcde\tb", &buf);
  defer close_test_view(buf);

  for (int row = 0; row < 4; row++) check_round_trip(view, buf, row);

  CubUiConfig cfg = test_cub_config();
  cfg.tab_width = 4;
  assert(cub_ui_set_config(&cfg) == CUB_OK);
  for (int row = 0; row < 4; row++) check_round_trip(view, buf, row);
}

fn void test_ui_pos_at_clusters_round_trip() @test
{
  long buf;
  long view = open_test_view("ab\n\xE6\xB1\x89\xE5\xAD\x97 e\xCC\x81 \xF0\x9F\x98\x80\tx\nend", &buf);
  defer close_test_view(buf);

  CubUiConfig cfg = test_cub_config();
  cfg.tab_width = 4;
  assert(cub_ui_set_config(&cfg) == CUB_OK);

  TextBuf* t = api_buf(buf);
  sz len = t.len();
  for (int row = 0; row < 3; row++)
  {
    sz pos = t.line_to_byte((sz)row);
    while (true)
    {
      set_view(view, buf, pos);
      int x = T_TEXT_X + cub_view_point_x(view);
      assert(cub_view_pos_at(view, x, T_TEXT_Y + row * 20 + 5) == pos, "row %d pos %d x %d", row, pos, x);
      char[1] c = { '\n' };
      if (pos < len) t.read(pos, c[0:1]);
      if (c[0] == '\n' || pos >= len) break;
      pos = t.next_char_boundary(pos);
    }
  }

  // Line 1: 汉字 (two cells each), space, e + combining mark (one cell), space, emoji (two cells), tab, x.
  sz l1 = t.line_to_byte(1);
  set_view(view, buf, l1);
  int x0 = T_TEXT_X + cub_view_point_x(view);
  int y = T_TEXT_Y + 20 + 5;
  assert(cub_view_pos_at(view, x0 + 5, y) == l1, "left half of wide char");
  assert(cub_view_pos_at(view, x0 + 15, y) == l1 + 3, "right half of wide char lands after it");
  sz epos = l1 + 7; // 汉(3) 字(3) space(1)
  assert(cub_view_pos_at(view, x0 + 52, y) == epos, "left half of base with mark");
  assert(cub_view_pos_at(view, x0 + 58, y) == epos + 3, "right half skips base and mark");
  assert(cub_view_pos_at(view, x0 + 65, y) == epos + 4, "right half of the following space");
}

fn void test_ui_pos_at_nearest_boundary() @test
{
  long buf;
  long view = open_test_view("h\xC3\xA9llo", &buf);
  defer close_test_view(buf);

  int y = T_TEXT_Y + 5;
  assert(cub_view_pos_at(view, T_TEXT_X + 4, y) == 0);  // left half of 'h'
  assert(cub_view_pos_at(view, T_TEXT_X + 5, y) == 1);  // right half of 'h'
  assert(cub_view_pos_at(view, T_TEXT_X + 14, y) == 1); // left half of 'é'
  assert(cub_view_pos_at(view, T_TEXT_X + 15, y) == 3); // right half of 'é': after both bytes
}

fn void test_ui_pos_at_edges() @test
{
  long buf;
  long view = open_test_view("one\ntwo\n\tx", &buf);
  defer close_test_view(buf);

  int y1 = T_TEXT_Y + 20 + 5;

  // Left of the text origin and inside the gutter: start of the line.
  assert(cub_view_pos_at(view, 0, y1) == 4);
  assert(cub_view_pos_at(view, 30, y1) == 4);
  assert(cub_view_pos_at(view, T_TEXT_X - 1, y1) == 4);

  // Past the end of a line: the position before its newline.
  assert(cub_view_pos_at(view, 700, T_TEXT_Y + 5) == 3);
  assert(cub_view_pos_at(view, 700, y1) == 7);
  // Past the end of the last line (no trailing newline): end of buffer.
  assert(cub_view_pos_at(view, 700, T_TEXT_Y + 45) == 10);

  // Below the last line, and above the text area.
  assert(cub_view_pos_at(view, T_TEXT_X, 500) == 10);
  assert(cub_view_pos_at(view, 700, 599) == 10);
  assert(cub_view_pos_at(view, T_TEXT_X + 4, 0) == 0);

  // Scrolling: the first visible line is line 1, shifted 20 px horizontally.
  set_view(view, buf, 0, 0, 0, 1, 20);
  assert(cub_view_pos_at(view, T_TEXT_X, T_TEXT_Y + 5) == 6);     // 'o' of "two" sits at x 20 -> index 2
  assert(cub_view_pos_at(view, 700, T_TEXT_Y + 5) == 7);
  assert(cub_view_pos_at(view, 10, T_TEXT_Y + 5) == 4);
}

fn void test_ui_spans_tabs_and_scroll() @test
{
  long buf;
  long view = open_test_view("a\tb\nxx\nyy\nmatch", &buf);
  defer close_test_view(buf);
  set_face(3, CUB_FACE_HAS_BG, 0, T_MATCH);

  // The tab (bytes [1,2)) is painted across its whole cell, columns 1-1 (10..20 px).
  set_spans(view, { { 1, 2, 3, 10 } });
  ui_draw(null);
  assert(cell_color(0, 0) == T_BG);
  assert(cell_color(1, 0) == T_MATCH);
  assert(cell_color(2, 0) == T_BG);

  // A span below the scroll position draws on the right row.
  set_spans(view, { { 10, 15, 3, 10 } });
  set_view(view, buf, 0, 0, 0, 2);
  ui_draw(null);
  assert(cell_color(0, 0) == T_BG);  // "yy"
  assert(cell_color(0, 1) == T_MATCH); // "match"
  assert(cell_color(4, 1) == T_MATCH);
  assert(cell_color(5, 1) == T_BG);
}

fn void test_ui_line_marks_draw_left_of_text() @test
{
  long buf;
  long view = open_test_view("one\ntwo\n", &buf);
  defer close_test_view(buf);
  set_face(3, CUB_FACE_HAS_FG, T_MATCH, 0);

  CubLineMark[1] m = { { .line = 1, .face = 3 } };
  assert(cub_view_set_marks(view, m[..].ptr, 1) == CUB_OK);
  ui_draw(null);
  assert(pixel_at(T_TEXT_X - 3, T_TEXT_Y + 20 + 10) == T_MATCH, "bar left of line 1");
  assert(cell_color(0, 1) == T_BG, "text does not move");
  assert(pixel_at(T_TEXT_X - 3, T_TEXT_Y + 10) == T_BG, "only marked line");

  // Same place when line numbers are off: text starts at pad_x 16.
  CubUiConfig cfg = test_cub_config();
  cfg.line_numbers = 0;
  assert(cub_ui_set_config(&cfg) == CUB_OK);
  ui_draw(null);
  assert(pixel_at(cfg.pad_x - 3, T_TEXT_Y + 20 + 10) == T_MATCH, "bar with no gutter");
  assert(cell_color(0, 1) == T_BG, "text still at pad_x");
  assert(cub_view_set_marks(view, null, 0) == CUB_OK);
  ui_draw(null);
  assert(pixel_at(cfg.pad_x - 3, T_TEXT_Y + 20 + 10) == T_BG, "cleared");
}

fn void test_ui_redraw_flag() @test
{
  long buf;
  long view = open_test_view("abc", &buf);
  defer close_test_view(buf);

  assert(ui_wants_redraw());
  ui_draw(null);
  assert(!ui_wants_redraw());

  cub_ui_redraw();
  assert(ui_wants_redraw());
  ui_draw(null);

  assert(cub_ui_set_echo("saved", 5, 0) == CUB_OK);
  assert(ui_wants_redraw());
  ui_draw(null);

  assert(cub_ui_set_echo(null, 3, 0) == CUB_E_INVALID);
  assert(cub_ui_set_echo("x", -1, 0) == CUB_E_INVALID);
  assert(cub_ui_set_mode_line("l", 1, null, 2) == CUB_E_INVALID);
  assert(!ui_wants_redraw());

  assert(cub_ui_set_mode_line("left", 4, "right", 5) == CUB_OK);
  assert(ui_wants_redraw());
  ui_draw(null);

  set_view(view, buf, 1);
  assert(ui_wants_redraw());
  ui_draw(null);

  ui_mark_resized();
  assert(ui_wants_redraw());

  // Empty strings clear the line.
  assert(cub_ui_set_echo("", 0, 1) == CUB_OK);
  assert(g_ui.echo.len == 0 && g_ui.echo_error);
  ui_draw(null);
}

fn void test_ui_set_font_failure_keeps_drawing() @test
{
  long buf;
  long view = open_test_view("abc\n", &buf);
  defer close_test_view(buf);

  String missing = "/nonexistent/dir/no-such-font.ttf";
  assert(cub_font_load(missing.ptr, missing.len, 0) == CUB_E_FONT);
  assert(font_main_id() == 0);

  assert(cub_ui_set_font_size(0.0f) == CUB_E_INVALID);
  assert(cub_font_load(null, 3, 0) == CUB_E_INVALID);
  assert(g_ui.cfg.font_px == 20.0f);

  set_view(view, buf, 0);
  ui_draw(null);
  assert(pixel_at(T_TEXT_X + 200, T_TEXT_Y + 100) == T_BG);
  assert(cub_view_visible_lines(view) == 26);
  assert(cub_view_point_x(view) == 0);
}

fn void test_ui_draw_clears_between_frames() @test
{
  long buf;
  long view = open_test_view("abcdef", &buf);
  defer close_test_view(buf);

  set_view(view, buf, 4, 1, 1);
  ui_draw(null);
  assert(cell_color(2, 0) == T_SEL);

  set_view(view, buf, 4, 1, 0); // selection off
  ui_draw(null);
  assert(cell_color(2, 0) == T_BG);

  set_view(view, buf, 4, 4, 1); // mark == point is not a selection
  ui_draw(null);
  assert(cell_color(2, 0) == T_BG);
}

// ---------------------------------------------------------------------------
// 0.3: generational handles, metrics, multi-view layout, prompts, faces, spans.
// ---------------------------------------------------------------------------

const uint T_BORDER  = 0x404040;
const uint T_MODE_BG = 0x202020;
const uint T_ECHO_BG = 0x181818;
const uint T_CURSOR  = 0xff0000;
const uint T_FG      = 0xf0f0f0;

fn void set_rect(long view, int x, int y, int w, int h, uint flags)
{
  CubViewRect r = { x, y, w, h, flags };
  assert(cub_view_set_rect(view, &r) == CUB_OK);
}

fn void set_views(long[] ids)
{
  assert(cub_ui_set_views(ids.ptr, (int)ids.len) == CUB_OK);
}

fn void set_face(int id, uint flags, uint fg = 0, uint bg = 0, uint ul = 0)
{
  CubFace f = { .fg = fg, .bg = bg, .ul_color = ul, .flags = flags };
  assert(cub_ui_set_face(id, &f) == CUB_OK);
}

fn void set_spans(long view, CubSpan[] spans)
{
  assert(cub_view_set_spans(view, spans.ptr, (int)spans.len) == CUB_OK);
}

fn void test_ui_generational_handles() @test
{
  long buf;
  long view = open_test_view("abc", &buf);
  defer close_test_view(buf);

  // Buffers: the slot is reused under a new id; the old one stays stale.
  long b2 = api_buf_alloc();
  assert(api_buf_release(b2) == CUB_OK);
  long b3 = api_buf_alloc();
  assert(b3 != b2 && (b3 & 0xFFFF) == (b2 & 0xFFFF));
  assert(api_buf(b2) == null && api_buf(b3) != null);
  assert(api_buf_release(b2) == CUB_E_BAD_HANDLE);
  assert(cub_view_new(b2) == CUB_E_BAD_HANDLE);
  assert(api_buf_release(b3) == CUB_OK);

  // Garbage ids: generation 0, slot 0, slot past the table.
  assert(api_buf(buf & 0xFFFF) == null);
  assert(api_buf(buf & ~0xFFFFL) == null);
  assert(api_buf((1L << 16) | (long)(MAX_BUFFERS + 1)) == null);
  assert(api_buf(buf) != null);

  // Views behave the same.
  long v2 = cub_view_new(buf);
  assert(v2 > 0);
  assert(cub_view_free(v2) == CUB_OK);
  assert(cub_view_free(v2) == CUB_E_BAD_HANDLE);
  long v3 = cub_view_new(buf);
  assert(v3 != v2 && (v3 & 0xFFFF) == (v2 & 0xFFFF));
  CubViewState st = { .buf = buf };
  assert(cub_view_set(v2, &st) == CUB_E_BAD_HANDLE);
  assert(cub_view_visible_lines(v2) == CUB_E_BAD_HANDLE);
  assert(cub_view_set(v3, &st) == CUB_OK);
  assert(cub_view_set(view & 0xFFFF, &st) == CUB_E_BAD_HANDLE);
  assert(cub_view_set((1L << 16) | (long)(MAX_VIEWS + 1), &st) == CUB_E_BAD_HANDLE);
}

fn void test_ui_metrics_headless() @test
{
  long buf;
  open_test_view("abc", &buf);
  defer close_test_view(buf);

  CubUiMetrics m;
  assert(cub_ui_metrics(&m) == CUB_OK);
  assert(m.fb_w == 800 && m.fb_h == 600);
  assert(m.line_h == 20 && m.char_w == 10);
  assert(m.mode_h == 28 && m.echo_h == 28);
  assert(cub_ui_metrics(null) == CUB_E_INVALID);
}

fn void test_ui_default_view_back_compat() @test
{
  long buf;
  long view = open_test_view("abc\n", &buf);
  defer close_test_view(buf);

  // A second view is not drawn: only the first live one fills the window.
  long other = cub_view_new(buf);
  CubViewState sel = { .buf = buf, .point = 3, .mark = 0, .mark_active = 1 };
  assert(cub_view_set(other, &sel) == CUB_OK);
  set_view(view, buf, 0);
  ui_draw(null);
  assert(cell_color(1, 0) == T_BG);
  assert(pixel_at(T_TEXT_X, T_TEXT_Y + 10) == T_CURSOR);
  assert(pixel_at(100, 600 - 56 + 10) == T_MODE_BG);
  assert(pixel_at(100, 600 - 56) == T_BORDER);
  assert(pixel_at(100, 590) == T_ECHO_BG);

  // Freeing the first view promotes the next live one.
  assert(cub_view_free(view) == CUB_OK);
  ui_draw(null);
  assert(cell_color(1, 0) == T_SEL);
}

// Two views side by side on one buffer: 30 lines of 60 'x', everything selected.
fn void open_split(long* buf, long* left, long* right)
{
  @pool()
  {
    DString text;
    for (int i = 0; i < 30; i++)
    {
      for (int k = 0; k < 60; k++) text.append_char('x');
      text.append_char('\n');
    }
    *left = open_test_view(text.str_view(), buf);
  };
  *right = cub_view_new(*buf);
  long len = (long)api_buf(*buf).len();
  CubViewState st = { .buf = *buf, .point = 0, .mark = len, .mark_active = 1 };
  assert(cub_view_set(*left, &st) == CUB_OK);
  assert(cub_view_set(*right, &st) == CUB_OK);
  set_rect(*left, 0, 0, 400, 300, CUB_VIEW_SHOW_MODE_LINE | CUB_VIEW_ACTIVE);
  set_rect(*right, 400, 0, 400, 300, CUB_VIEW_SHOW_MODE_LINE | CUB_VIEW_DIVIDER_LEFT);
  set_views({ *left, *right });
}

fn void test_ui_hide_cursor_flag() @test
{
  long buf;
  long view = open_test_view("abc\n", &buf);
  defer close_test_view(buf);
  set_view(view, buf, 0);
  set_rect(view, 0, 0, 400, 300, CUB_VIEW_SHOW_MODE_LINE | CUB_VIEW_ACTIVE);
  set_views({ view });
  ui_draw(null);
  // No gutter flag on this rect: text starts at pad_x (16), pad_y (12).
  assert(pixel_at(17, 22) == T_CURSOR);

  set_rect(view, 0, 0, 400, 300, CUB_VIEW_SHOW_MODE_LINE | CUB_VIEW_ACTIVE | CUB_VIEW_HIDE_CURSOR);
  ui_draw(null);
  assert(pixel_at(17, 22) == T_BG, "no cursor when hidden");
}

fn void test_ui_opaque_view_flag() @test
{
  long buf;
  long lower = open_test_view("hello\n", &buf);
  long top_buf = api_buf_alloc();
  assert(top_buf > 0);
  long top = cub_view_new(top_buf);
  assert(top > 0);
  CubViewState top_st = { .buf = top_buf };
  assert(cub_view_set(top, &top_st) == CUB_OK);
  set_view(lower, buf, 0, 5, 1);
  set_rect(lower, 0, 0, 800, 300, CUB_VIEW_SHOW_MODE_LINE);
  set_rect(top, 0, 12, 400, 40, 0);
  set_views({ lower, top });
  ui_draw(null);
  assert(pixel_at(17, 15) == T_SEL, "without OPAQUE the lower view shows through");

  set_rect(top, 0, 12, 400, 40, CUB_VIEW_OPAQUE);
  ui_draw(null);
  assert(pixel_at(17, 15) == T_BG, "OPAQUE fills its padding too");
  assert(pixel_at(17, 22) == T_BG, "and its text area");
  api_buf_release(top_buf);
  close_test_view(buf);
}

fn void test_ui_views_clip_to_their_rects() @test
{
  long buf;
  long left;
  long right;
  open_split(&buf, &left, &right);
  defer close_test_view(buf);
  ui_draw(null);

  // Left view: text from x 16, cut at its right edge; the active view draws the cursor.
  assert(pixel_at(17, 22) == T_CURSOR);
  assert(pixel_at(30, 22) == T_SEL);
  assert(pixel_at(399, 22) == T_SEL);
  // Right view: divider, then its own left padding, then its text. No cursor (inactive).
  assert(pixel_at(400, 22) == T_BORDER);
  assert(pixel_at(405, 22) == T_BG);
  assert(pixel_at(417, 22) == T_SEL);
  assert(pixel_at(799, 22) == T_SEL);

  // Text stops at the mode line (300 - 28 = 272); nothing below the rects but the echo line.
  assert(pixel_at(100, 271) == T_SEL);
  assert(pixel_at(100, 272) == T_BORDER);
  assert(pixel_at(100, 280) == T_MODE_BG);
  assert(pixel_at(100, 310) == T_BG);
  assert(pixel_at(500, 310) == T_BG);
  assert(pixel_at(100, 590) == T_ECHO_BG);

  // Layout queries follow the rect: (272 - 24) / 20 lines, 400 - 2 * 16 px wide.
  assert(cub_view_visible_lines(left) == 12);
  assert(cub_view_text_width(left) == 400 - 32);
  assert(cub_view_pos_at(right, 416 + 25, 12 + 20 + 5) == 61 + 3);
  assert(cub_view_pos_at(right, 405, 12 + 5) == 0);
}

fn void test_ui_mode_line_faces() @test
{
  long buf;
  long left;
  long right;
  open_split(&buf, &left, &right);
  defer close_test_view(buf);

  // Unset faces: active uses the config colors, inactive cfg.bg.
  ui_draw(null);
  assert(pixel_at(100, 280) == T_MODE_BG);
  assert(pixel_at(500, 280) == T_BG);
  assert(pixel_at(500, 272) == T_BORDER);

  set_face(CUB_FACE_MODE_LINE, CUB_FACE_HAS_BG, 0, 0x112233);
  set_face(CUB_FACE_MODE_LINE_INACTIVE, CUB_FACE_HAS_BG | CUB_FACE_HAS_FG, 0xffffff, 0x445566);
  ui_draw(null);
  assert(pixel_at(100, 280) == 0x112233);
  assert(pixel_at(500, 280) == 0x445566);

  // Swapping the active flag swaps the faces.
  set_rect(left, 0, 0, 400, 300, CUB_VIEW_SHOW_MODE_LINE);
  set_rect(right, 400, 0, 400, 300, CUB_VIEW_SHOW_MODE_LINE | CUB_VIEW_ACTIVE);
  ui_draw(null);
  assert(pixel_at(100, 280) == 0x445566);
  assert(pixel_at(500, 280) == 0x112233);
  assert(pixel_at(17, 22) == T_SEL);  // no cursor in the now inactive view
  assert(pixel_at(417, 22) == T_CURSOR);

  // Per-view mode line text is stored per view.
  assert(cub_view_set_mode_line(left, "l", 1, "r", 1) == CUB_OK);
  assert(cub_view_set_mode_line(left, null, 1, "r", 1) == CUB_E_INVALID);
  assert(ui_view(left).mode_left == "l" && ui_view(right).mode_left.len == 0);

  // ui_close resets the faces.
  ui_close();
  assert(face_get(CUB_FACE_MODE_LINE) == null);
}

fn void test_ui_divider_top_and_rect_validation() @test
{
  long buf;
  long view = open_test_view("abc\n", &buf);
  defer close_test_view(buf);

  long below = cub_view_new(buf);
  set_rect(view, 0, 0, 800, 300, 0);
  set_rect(below, 0, 300, 800, 272, CUB_VIEW_DIVIDER_TOP);
  set_views({ view, below });
  ui_draw(null);
  assert(pixel_at(100, 299) == T_BG);
  assert(pixel_at(100, 300) == T_BORDER);
  assert(pixel_at(100, 301) == T_BG);
  assert(pixel_at(0, 400) == T_BG); // no left divider

  CubViewRect bad = { 0, 0, -1, 10, 0 };
  assert(cub_view_set_rect(view, &bad) == CUB_E_INVALID);
  assert(cub_view_set_rect(view, null) == CUB_E_INVALID);
  assert(cub_view_set_rect(0, &bad) == CUB_E_BAD_HANDLE);

  // A rect past the framebuffer is clipped at draw time.
  set_rect(below, 700, 500, 400, 400, CUB_VIEW_DIVIDER_TOP | CUB_VIEW_DIVIDER_LEFT | CUB_VIEW_SHOW_MODE_LINE);
  ui_draw(null);
  assert(pixel_at(700, 550) == T_BORDER);
  assert(pixel_at(799, 500) == T_BORDER);
}

fn void test_ui_prompt_shifts_text() @test
{
  long buf;
  long view = open_test_view("hello\nworld\n", &buf);
  defer close_test_view(buf);

  int width = cub_view_text_width(view);
  assert(cub_view_set_prompt(view, "> ", 2, 0) == CUB_OK);
  assert(cub_view_text_width(view) == width - 20);

  // point_x stays relative to the text origin; pos_at takes window pixels.
  set_view(view, buf, 1, 0, 1);
  assert(cub_view_point_x(view) == 10);
  int text_x = T_TEXT_X + 20;
  assert(cub_view_pos_at(view, text_x + 4, T_TEXT_Y + 5) == 0);
  assert(cub_view_pos_at(view, text_x + 5, T_TEXT_Y + 5) == 1);
  assert(cub_view_pos_at(view, T_TEXT_X + 5, T_TEXT_Y + 5) == 0); // on the prompt
  assert(cub_view_pos_at(view, text_x + 15, T_TEXT_Y + 25) == 8);

  ui_draw(null);
  assert(pixel_at(text_x + 5, T_TEXT_Y + 10) == T_SEL); // 'h' selected, shifted
  assert(pixel_at(T_TEXT_X + 5, T_TEXT_Y + 10) == T_BG); // prompt, no face

  // A face with a background paints the prompt cell on the first visible line only,
  // unaffected by horizontal scrolling.
  set_face(5, CUB_FACE_HAS_BG, 0, 0x00ff00);
  assert(cub_view_set_prompt(view, "> ", 2, 5) == CUB_OK);
  set_view(view, buf, 0, 0, 0, 0, 10);
  ui_draw(null);
  assert(pixel_at(T_TEXT_X + 5, T_TEXT_Y + 10) == 0x00ff00);
  assert(pixel_at(T_TEXT_X + 19, T_TEXT_Y + 10) == 0x00ff00);
  assert(pixel_at(T_TEXT_X + 5, T_TEXT_Y + 30) == T_BG);
  // The cursor at column 0 scrolled 10 px left is clipped at the text origin, not drawn over the prompt.
  assert(pixel_at(text_x - 1, T_TEXT_Y + 10) == 0x00ff00);
  assert(pixel_at(text_x, T_TEXT_Y + 10) == T_BG);

  assert(cub_view_set_prompt(view, "x", 1, 256) == CUB_E_INVALID);
  assert(cub_view_set_prompt(view, null, 1, 0) == CUB_E_INVALID);
  assert(cub_view_set_prompt(view, "", 0, 0) == CUB_OK);
  assert(cub_view_text_width(view) == width);
}

fn void test_ui_echo_hidden_under_view() @test
{
  long buf;
  long view = open_test_view("abc\n", &buf);
  defer close_test_view(buf);

  set_rect(view, 0, 0, 800, 572, 0);
  set_views({ view });
  ui_draw(null);
  assert(pixel_at(100, 590) == T_ECHO_BG);

  set_rect(view, 0, 0, 800, 573, 0);
  ui_draw(null);
  assert(pixel_at(100, 590) == T_BG);

  // A zero-size rect covers nothing.
  set_rect(view, 0, 580, 0, 20, 0);
  ui_draw(null);
  assert(pixel_at(100, 590) == T_ECHO_BG);
}

fn void test_ui_set_views_validation() @test
{
  long buf;
  long view = open_test_view("abc\n", &buf);
  defer close_test_view(buf);

  long other = cub_view_new(buf);
  set_view(view, buf, 3, 0, 1);
  set_rect(view, 0, 0, 400, 572, 0);
  set_rect(other, 400, 0, 400, 572, 0);

  long[2] dup = { view, view };
  assert(cub_ui_set_views(&dup, 2) == CUB_E_INVALID);
  long[2] bad = { view, 99 };
  assert(cub_ui_set_views(&bad, 2) == CUB_E_BAD_HANDLE);
  assert(cub_ui_set_views(null, 1) == CUB_E_INVALID);
  assert(cub_ui_set_views(&dup, -1) == CUB_E_INVALID);
  assert(!g_ui.views_set); // failed calls change nothing

  set_views({ other, view });
  ui_draw(null);
  assert(pixel_at(16 + 5, 22) == T_SEL);

  // Count 0: no views at all.
  assert(cub_ui_set_views(null, 0) == CUB_OK);
  ui_draw(null);
  assert(pixel_at(16 + 5, 22) == T_BG);
  assert(pixel_at(100, 590) == T_ECHO_BG);

  // Freeing a listed view drops it from the order.
  set_views({ view, other });
  assert(cub_view_free(view) == CUB_OK);
  assert(g_ui.order_len == 1);
  ui_draw(null);
  assert(pixel_at(16 + 5, 22) == T_BG);
}

// Span painting. Headless mode draws no glyphs, so colors are probed on cell
// backgrounds (fg through INVERSE) and underline rows.

fn void test_ui_spans_bg_priority() @test
{
  long buf;
  long view = open_test_view("abcdefgh\n", &buf);
  defer close_test_view(buf);

  set_face(3, CUB_FACE_HAS_BG, 0, 0xaa0000);
  set_face(4, CUB_FACE_HAS_BG, 0, 0x0000aa);
  set_spans(view, { { 0, 4, 3, 10 }, { 2, 6, 4, 20 }, { 6, 7, 4, 5 }, { 6, 7, 3, 5 } });
  set_view(view, buf, 8);
  ui_draw(null);
  assert(cell_color(0, 0) == 0xaa0000);
  assert(cell_color(1, 0) == 0xaa0000);
  assert(cell_color(2, 0) == 0x0000aa); // higher priority wins
  assert(cell_color(5, 0) == 0x0000aa);
  assert(cell_color(6, 0) == 0xaa0000); // equal priority: the later span wins
  assert(cell_color(7, 0) == T_BG);
}

fn void test_ui_spans_region_priority() @test
{
  long buf;
  long view = open_test_view("abcdefgh\n", &buf);
  defer close_test_view(buf);

  set_face(3, CUB_FACE_HAS_BG, 0, 0xaa0000);
  set_view(view, buf, 6, 0, 1); // columns 0-5 selected

  // At the region's priority the selection wins; above it the span does.
  set_spans(view, { { 0, 2, 3, 100 }, { 2, 4, 3, 150 }, { 6, 8, 3, 10 } });
  ui_draw(null);
  assert(cell_color(0, 0) == T_SEL);
  assert(cell_color(1, 0) == T_SEL);
  assert(cell_color(2, 0) == 0xaa0000);
  assert(cell_color(3, 0) == 0xaa0000);
  assert(cell_color(4, 0) == T_SEL);
  assert(cell_color(6, 0) == 0xaa0000); // outside the selection any priority shows

  // The current-line highlight stays below spans.
  CubUiConfig cfg = test_cub_config();
  cfg.highlight_current_line = 1;
  assert(cub_ui_set_config(&cfg) == CUB_OK);
  set_view(view, buf, 0);
  ui_draw(null);
  assert(cell_color(0, 0) == 0xaa0000);
  assert(cell_color(5, 0) == T_CUR_ROW);
}

fn void test_ui_spans_inverse() @test
{
  long buf;
  long view = open_test_view("abcdefgh\n", &buf);
  defer close_test_view(buf);

  set_face(3, CUB_FACE_INVERSE);
  set_face(4, CUB_FACE_HAS_FG, 0x00aa00);
  set_face(5, CUB_FACE_HAS_BG, 0, 0x0000aa);
  set_spans(view, { { 0, 2, 3, 10 }, { 2, 4, 3, 10 }, { 2, 3, 4, 20 }, { 4, 6, 3, 10 }, { 4, 6, 5, 10 } });
  set_view(view, buf, 8);
  ui_draw(null);
  assert(cell_color(0, 0) == T_FG);     // default fg becomes the bg
  assert(cell_color(2, 0) == 0x00aa00); // composed fg becomes the bg
  assert(cell_color(3, 0) == T_FG);
  assert(cell_color(4, 0) == T_FG);     // bg swaps into the (invisible) glyph color
  assert(cell_color(6, 0) == T_BG);
}

fn void test_ui_spans_underline() @test
{
  long buf;
  long view = open_test_view("abcdefgh\n", &buf);
  defer close_test_view(buf);

  // Headless: ascent 16, so the underline row is 18 px below the line top.
  set_face(3, CUB_FACE_UNDERLINE | CUB_FACE_HAS_UL_COLOR, 0, 0, 0xff00ff);
  set_face(4, CUB_FACE_UNDERLINE | CUB_FACE_HAS_FG, 0x00aa00);
  set_face(5, CUB_FACE_WAVY | CUB_FACE_HAS_UL_COLOR, 0, 0, 0x00ffff);
  set_spans(view, { { 0, 2, 3, 10 }, { 2, 3, 4, 10 }, { 4, 6, 5, 10 } });
  set_view(view, buf, 8);
  ui_draw(null);

  int row = T_TEXT_Y + 18;
  assert(pixel_at(T_TEXT_X + 3, row) == 0xff00ff);
  assert(pixel_at(T_TEXT_X + 15, row) == 0xff00ff);
  assert(pixel_at(T_TEXT_X + 3, row - 1) == T_BG);
  assert(pixel_at(T_TEXT_X + 3, row + 1) == T_BG);
  assert(pixel_at(T_TEXT_X + 25, row) == 0x00aa00); // no ul color: the composed fg
  assert(pixel_at(T_TEXT_X + 35, row) == T_BG);

  // Wavy: one pixel per column across three rows (17..19), period 4.
  for (int x = T_TEXT_X + 40; x < T_TEXT_X + 60; x++)
  {
    int hits = 0;
    for (int y = T_TEXT_Y + 16; y < T_TEXT_Y + 20; y++)
    {
      if (pixel_at(x, y) == 0x00ffff) hits++;
    }
    assert(hits == 1);
    int phase = x & 3;
    assert(pixel_at(x, T_TEXT_Y + 17 + (phase <= 2 ? phase : 4 - phase)) == 0x00ffff);
  }
}

fn void test_ui_spans_extend() @test
{
  long buf;
  long view = open_test_view("ab\ncd\nef\n", &buf);
  defer close_test_view(buf);

  set_face(3, CUB_FACE_HAS_BG | CUB_FACE_EXTEND, 0, 0x0000aa);
  set_face(4, CUB_FACE_HAS_BG, 0, 0xaa0000);
  set_spans(view, { { 0, 3, 3, 10 }, { 3, 6, 4, 10 } });
  set_view(view, buf, 8);
  ui_draw(null);
  assert(cell_color(0, 0) == 0x0000aa);
  assert(cell_color(2, 0) == 0x0000aa);
  assert(pixel_at(795, T_TEXT_Y + 10) == 0x0000aa); // up to the text area's right edge
  assert(pixel_at(797, T_TEXT_Y + 10) == T_BG);     // scrollbar column
  assert(cell_color(0, 1) == 0xaa0000);
  assert(cell_color(3, 1) == T_BG);                 // no EXTEND: nothing past the line
}

fn void test_ui_short_rect_shrinks_vertical_padding() @test
{
  long buf;
  long view = open_test_view("abc", &buf);
  defer close_test_view(buf);

  // The minibuffer row: echo height (line_h + 8), no mode line. pad_y 12 shrinks to 4.
  set_rect(view, 0, 572, 800, 28, CUB_VIEW_ACTIVE);
  set_views({ view });
  set_view(view, buf, 0);
  assert(cub_view_visible_lines(view) == 1);
  ui_draw(null);
  assert(pixel_at(16, 576) == T_CURSOR); // the bar cursor spans the text line 576..596
  assert(pixel_at(16, 595) == T_CURSOR);
  assert(pixel_at(16, 574) != T_CURSOR);
  assert(pixel_at(16, 597) != T_CURSOR);
}

fn void test_ui_tiny_font_clamps_metrics() @test
{
  long buf;
  long view = open_test_view("abc\ndef\nghi\n", &buf);
  defer close_test_view(buf);

  String good = "build/font_test_tiny.ttf";
  defer (void)file::delete(good);
  FontBuilder f;
  f.build();
  write_font_file(good, f.data());

  set_main_font(good, 0.5f);
  g_ui.r.headless = false;

  CubUiMetrics m;
  assert(cub_ui_metrics(&m) == CUB_OK);
  assert(m.line_h >= 1);
  assert(m.char_w >= 1);
  assert(g_ui.r.ascent_px >= 1);
  assert(g_ui.r.line_h >= 1);
  assert(g_ui.r.space_adv_px >= 1);

  set_view(view, buf, 0);
  ui_draw(null);
}

fn void test_ui_close_invalidates_view_handles() @test
{
  long buf;
  long old_view = open_test_view("abc", &buf);
  defer close_test_view(buf);

  ui_close();
  ui_open_headless();
  long new_view = cub_view_new(buf);
  assert(new_view > 0);
  assert(new_view != old_view);
  assert((new_view & 0xFFFF) == (old_view & 0xFFFF));

  CubViewState st = { .buf = buf };
  assert(cub_view_set(old_view, &st) == CUB_E_BAD_HANDLE);
  assert(cub_view_visible_lines(old_view) == CUB_E_BAD_HANDLE);
  assert(cub_view_free(old_view) == CUB_E_BAD_HANDLE);
  assert(cub_view_set(new_view, &st) == CUB_OK);
}

fn void test_ui_extreme_rect_and_mode_line_pos_at() @test
{
  long buf;
  long view;
  @pool()
  {
    DString text;
    for (int i = 0; i < 30; i++) text.append("xx\n");
    view = open_test_view(text.str_view(), &buf);
  };
  defer close_test_view(buf);

  // Mode-line y clamps to the last visible text row instead of advancing past the viewport.
  set_rect(view, 0, 0, 800, 300, CUB_VIEW_SHOW_MODE_LINE);
  set_views({ view });
  // text_y = 12, text_y1 = 300 - 28 = 272 -> clamped cy = 271 -> row (271 - 12) / 20 = 12 -> byte 36.
  assert(cub_view_pos_at(view, 0, 271) == 36);
  assert(cub_view_pos_at(view, 0, 280) == 36);
  assert(cub_view_pos_at(view, 0, 299) == 36);
  assert(cub_view_pos_at(view, int::max, 12) == 2);
  assert(cub_view_pos_at(view, int::min, 12) == 0);

  // Extreme rects must not wrap signed int coordinates.
  set_rect(view, int::max - 10, int::max - 10, 100, 100, CUB_VIEW_SHOW_MODE_LINE | CUB_VIEW_DIVIDER_LEFT | CUB_VIEW_DIVIDER_TOP);
  ui_draw(null);
  assert(pixel_at(100, 590) == T_ECHO_BG);
  assert(cub_view_visible_lines(view) >= 1);
  assert(cub_view_text_width(view) == 0);
  assert(cub_view_pos_at(view, int::max, int::max) >= 0);

  set_rect(view, int::min, int::min, 100, 100, CUB_VIEW_SHOW_MODE_LINE | CUB_VIEW_DIVIDER_LEFT | CUB_VIEW_DIVIDER_TOP);
  ui_draw(null);
  assert(pixel_at(100, 590) == T_ECHO_BG);

  // y + h overflow must still recognize the view covers the echo line.
  set_rect(view, 0, 100, 800, int::max, 0);
  ui_draw(null);
  assert(pixel_at(100, 590) == T_BG);
}

fn int point_x_uncached(long buf, long pos)
{
  TextBuf* t = api_buf(buf);
  return g_ui.r.point_x(t, clamp_sz((sz)pos, 0, t.len()), &g_ui.cfg);
}

fn void check_point_x(long view, long buf, long pos)
{
  set_view(view, buf, pos);
  assert(cub_view_point_x(view) == point_x_uncached(buf, pos));
}

fn void test_ui_point_x_cache() @test
{
  long buf;
  long view = open_test_view("", &buf);
  defer close_test_view(buf);
  TextBuf* t = api_buf(buf);

  // "é" is 2 bytes; tab stops every 20 px (tab_width 2). Point 5 is 'c'.
  String base = "éa\tbcdefgh\nxyz\n";
  t.load_bytes(base);
  set_view(view, buf, 5);
  assert(cub_view_point_x(view) == 50);
  assert(cub_view_point_x(view) == point_x_uncached(buf, 5));

  // Every byte position agrees with a fresh walk (tabs, multibyte, newlines).
  for (long pos = 0; pos <= (long)t.len(); pos++) check_point_x(view, buf, pos);
  check_point_x(view, buf, 5);
  check_point_x(view, buf, 3);  // backward: no reuse
  check_point_x(view, buf, 0);
  check_point_x(view, buf, 11); // other line: no reuse
  check_point_x(view, buf, 13);

  // Typing repeatedly at point.
  set_view(view, buf, 5);
  assert(cub_view_point_x(view) == 50);
  long p = 5;
  for (int i = 0; i < 4; i++)
  {
    t.insert_char((sz)p, 'Z');
    p += 1;
    check_point_x(view, buf, p);
  }

  // Carriage returns have no width and leave the kerning predecessor unchanged.
  t.load_bytes("ab\rcd\r\nef\n");
  for (long pos = 0; pos <= (long)t.len(); pos++) check_point_x(view, buf, pos);
  check_point_x(view, buf, 4);
  check_point_x(view, buf, 6);

  // Insert at the cached position: the single edit is reused (new bytes start there).
  t.load_bytes(base);
  set_view(view, buf, 5);
  assert(cub_view_point_x(view) == 50);
  t.insert_char(5, 'W');
  check_point_x(view, buf, 6);
  assert(cub_view_point_x(view) == 60);

  // Insert before the cached position: bytes before it changed, no stale rx.
  t.load_bytes(base);
  set_view(view, buf, 5);
  assert(cub_view_point_x(view) == 50);
  t.insert(0, "Z");
  check_point_x(view, buf, 6);
  assert(cub_view_point_x(view) == 50);

  // Delete before the cached position.
  t.load_bytes(base);
  set_view(view, buf, 5);
  assert(cub_view_point_x(view) == 50);
  t.delete(3, 4); // removes the tab
  check_point_x(view, buf, 6);
  assert(cub_view_point_x(view) == 50);

  // Two edits since the cache: one before and one after the cached position. The
  // earlier edit invalidates even though last_edit_pos is past the cache.
  t.load_bytes(base);
  set_view(view, buf, 5);
  assert(cub_view_point_x(view) == 50);
  t.delete(3, 4);
  t.insert_char(5, 'Q');
  check_point_x(view, buf, 6);
  assert(cub_view_point_x(view) == 50);

  // Tab width change invalidates cached rx.
  t.load_bytes("\tabc\n");
  set_view(view, buf, 1);
  assert(cub_view_point_x(view) == 20);
  CubUiConfig cfg = test_cub_config();
  cfg.tab_width = 4;
  assert(cub_ui_set_config(&cfg) == CUB_OK);
  check_point_x(view, buf, 1);
  assert(cub_view_point_x(view) == 40);

  // Font change invalidates cached glyph advances.
  t.load_bytes("abcdefgh\n");
  set_view(view, buf, 5);
  assert(cub_view_point_x(view) == 50);
  String good = "build/font_test_point_x.ttf";
  defer (void)file::delete(good);
  FontBuilder f;
  f.build();
  write_font_file(good, f.data());
  set_main_font(good, 20.0f);
  g_ui.r.headless = false;
  check_point_x(view, buf, 5);
  assert(cub_view_point_x(view) == 60);
}

fn void test_mode_line_expand() @test
{
  TextBuf text;
  defer text.free();
  text.load_bytes("é\tx\nsec");

  char[64] out;
  assert(expand_mode_line(out[..], "plain", &text, 0, 1, 0, 9) == "plain");
  assert(expand_mode_line(out[..], "L%l C%c T%L 100%%", &text, 4, 1, 0, 9) == "L1 C4 T2 100%");
  assert(expand_mode_line(out[..], "%l:%c/%L", &text, 8, 1, 0, 9) == "2:4/2");
  assert(expand_mode_line(out[..], "%q % %x", &text, 0, 1, 0, 9) == "%q % %x");
  assert(expand_mode_line(out[..], "%l %q", &text, 0, 1, 0, 9) == "1 %q");
  assert(expand_mode_line(out[..], "%l %c %L %p", null, 0, 1, 0, 9) == "1 1 1 All");

  // %c is the display column: the tab after "é" reaches the next multiple of the tab width.
  assert(expand_mode_line(out[..], "%c", &text, 3, 4, 0, 9) == "5");
  assert(expand_mode_line(out[..], "%c", &text, 4, 4, 0, 9) == "6");

  // Truncation stops on a UTF-8 character boundary.
  char[3] small;
  assert(expand_mode_line(small[..], "%l é", &text, 0, 1, 0, 9) == "1 ");
  char[4] fits;
  assert(expand_mode_line(fits[..], "%l é", &text, 0, 1, 0, 9) == "1 é");
}

fn void test_mode_line_position() @test
{
  TextBuf text;
  defer text.free();
  text.load_bytes("a\nb\nc\nd\ne\nf\ng\nh\ni\nj");

  char[16] out;
  assert(expand_mode_line(out[..], "%p", &text, 0, 1, 0, 10) == "All");
  assert(expand_mode_line(out[..], "%p", &text, 0, 1, 0, 4) == "Top");
  assert(expand_mode_line(out[..], "%p", &text, 0, 1, 3, 4) == "32%"); // 6 of 19 bytes above
  assert(expand_mode_line(out[..], "%p", &text, 0, 1, 6, 4) == "Bot");
  assert(expand_mode_line(out[..], "%p", &text, 0, 1, 99, 4) == "Bot");
}

fn void snapshot_rows(uint* out, int y0, int y1)
{
  Renderer* r = &g_ui.r;
  int i = 0;
  for (int y = y0; y < y1; y++)
  {
    for (int x = 0; x < r.fb_w; x++) out[i++] = pixel_at(x, y);
  }
}

fn void test_ui_mode_line_format_pixels() @test
{
  long buf;
  long view = open_test_view("alpha\nbeta\ngamma\n", &buf);
  defer close_test_view(buf);
  set_rect(view, 0, 0, 800, 300, CUB_VIEW_SHOW_MODE_LINE | CUB_VIEW_ACTIVE);
  set_views({ view });
  set_view(view, buf, 8); // line 2, column 3

  String lt = "L%l C%c T%L 100%%";
  String rt = "R%l:%c/%%";
  assert(cub_view_set_mode_line(view, lt.ptr, (long)lt.len, rt.ptr, (long)rt.len) == CUB_OK);
  ui_draw(null);
  uint[] got  = mem::new_array(uint, 800 * 28);
  defer free(got);
  uint[] want = mem::new_array(uint, 800 * 28);
  defer free(want);
  snapshot_rows(got.ptr, 272, 300);

  String lt_lit = "L2 C3 T4 100%";
  String rt_lit = "R2:3/%";
  assert(cub_view_set_mode_line(view, lt_lit.ptr, (long)lt_lit.len, rt_lit.ptr, (long)rt_lit.len) == CUB_OK);
  ui_draw(null);
  snapshot_rows(want.ptr, 272, 300);

  for (int i = 0; i < 800 * 28; i++) assert(got[i] == want[i]);

  // The legacy global mode line expands the same codes.
  long buf2;
  long view2 = open_test_view("one\ntwo\n", &buf2);
  defer close_test_view(buf2);
  set_view(view2, buf2, 5); // line 2, column 2

  String gl = "G%l,%c/%L %%";
  String gr = "R%l";
  assert(cub_ui_set_mode_line(gl.ptr, (long)gl.len, gr.ptr, (long)gr.len) == CUB_OK);
  ui_draw(null);
  UiLayout lay = g_ui.r.layout(&g_ui.cfg, 3);
  uint[] got2  = mem::new_array(uint, 800 * 32);
  defer free(got2);
  uint[] want2 = mem::new_array(uint, 800 * 32);
  defer free(want2);
  snapshot_rows(got2.ptr, lay.mode_y, lay.mode_y + lay.mode_h);

  String gl_lit = "G2,2/3 %";
  String gr_lit = "R2";
  assert(cub_ui_set_mode_line(gl_lit.ptr, (long)gl_lit.len, gr_lit.ptr, (long)gr_lit.len) == CUB_OK);
  ui_draw(null);
  snapshot_rows(want2.ptr, lay.mode_y, lay.mode_y + lay.mode_h);
  for (int i = 0; i < 800 * lay.mode_h; i++) assert(got2[i] == want2[i]);
}

fn void test_ui_point_x_checkpoints_backspace() @test
{
  @pool()
  {
    DString text;
    for (int i = 0; i < 10000; i++) text.append("a");
    text.append("\n");

    long buf;
    long view = open_test_view(text.str_view(), &buf);
    defer close_test_view(buf);
    TextBuf* t = api_buf(buf);
    PointXCache* c = &ui_view(view).point_x_cache;

    long pos = 10000;
    set_view(view, buf, pos);
    assert(cub_view_point_x(view) == point_x_uncached(buf, pos));
    assert((*c).checkpoints.len > 0);
    assert((*c).cp_len == 39); // boundaries at 256, 512, ..., 9984

    // Backspace repeatedly at the end of the line: each edit drops checkpoints
    // past it and resumes from the last checkpoint before the point.
    for (int i = 0; i < 600; i++)
    {
      long old = pos;
      pos -= 1;
      t.delete((sz)pos, (sz)old);
      set_view(view, buf, pos);
      assert(cub_view_point_x(view) == point_x_uncached(buf, pos));
    }
  };
}

fn void test_ui_point_x_checkpoints_left() @test
{
  @pool()
  {
    DString text;
    for (int i = 0; i < 10000; i++) text.append("a");
    text.append("\n");

    long buf;
    long view = open_test_view(text.str_view(), &buf);
    defer close_test_view(buf);
    PointXCache* c = &ui_view(view).point_x_cache;

    long pos = 10000;
    set_view(view, buf, pos);
    assert(cub_view_point_x(view) == point_x_uncached(buf, pos));
    assert((*c).cp_len == 39);

    for (int i = 0; i < 1000; i++)
    {
      pos -= 1;
      set_view(view, buf, pos);
      assert(cub_view_point_x(view) == point_x_uncached(buf, pos));
    }
    // Moving backward without edits keeps every checkpoint valid.
    assert((*c).cp_len == 39);
  };
}

fn void test_ui_point_x_checkpoint_drop() @test
{
  @pool()
  {
    DString text;
    for (int i = 0; i < 10000; i++) text.append("a");
    text.append("\n");

    long buf;
    long view = open_test_view(text.str_view(), &buf);
    defer close_test_view(buf);
    TextBuf* t = api_buf(buf);
    PointXCache* c = &ui_view(view).point_x_cache;

    set_view(view, buf, 10000);
    assert(cub_view_point_x(view) == point_x_uncached(buf, 10000));
    assert((*c).cp_len == 39);

    // One edit keeps the checkpoints at or before it and drops the rest.
    t.insert_char(5000, 'z');
    set_view(view, buf, 100);
    assert(cub_view_point_x(view) == point_x_uncached(buf, 100));
    assert((*c).cp_len == 19); // 256 .. 4864, kept without passing them again
    set_view(view, buf, 5100);
    assert(cub_view_point_x(view) == point_x_uncached(buf, 5100));
    assert((*c).cp_len == 19);

    set_view(view, buf, 10000);
    assert(cub_view_point_x(view) == point_x_uncached(buf, 10000));
    assert((*c).cp_len == 39);

    // Two edits since the cache key drop every checkpoint.
    t.insert_char(9000, 'y');
    t.insert_char(1000, 'x');
    set_view(view, buf, 100);
    assert(cub_view_point_x(view) == point_x_uncached(buf, 100));
    assert((*c).cp_len == 0);

    // Freeing the view releases its checkpoint store (capacity stays allocated
    // across the edits above until the view releases it).
    assert(cub_view_free(view) == CUB_OK);
    assert(ui_view(view) == null);
  };
}

fn void test_view_switch_clears_spans_folds_narrow() @test
{
  long buf1;
  long view = open_test_view("line1\nline2\nline3\nline4\n", &buf1);
  defer close_test_view(buf1);

  long buf2 = cub_buf_new();
  defer cub_buf_free(buf2);
  String t2 = "other\n";
  assert(cub_buf_insert(buf2, 0, t2.ptr, (long)t2.len) == CUB_OK);

  CubFace face = { .fg = 0xFF0000, .flags = CUB_FACE_HAS_FG | CUB_FACE_BOLD, .scale = 1.5f };
  assert(cub_ui_set_face(1, &face) == CUB_OK);

  CubSpan[1] sp = { { .start = 0, .end = 5, .face = 1, .priority = 10 } };
  assert(cub_view_set_spans(view, &sp[0], 1) == CUB_OK);
  assert(cub_view_set_layout_spans(view, &sp[0], 1) == CUB_OK);

  CubFoldRange[1] fl = { { .start_line = 1, .end_line = 2 } };
  assert(cub_view_set_folds(view, &fl[0], 1) == CUB_OK);
  assert(cub_view_set_narrow(view, 6, 18) == CUB_OK);

  UiView* v = ui_view(view);
  assert(v.syntax_spans.set(&sp[0], 1) == CUB_OK);
  assert(v.syntax_layout_spans.set(&sp[0], 1) == CUB_OK);
  v.syntax_key.valid = true;

  assert(!v.spans.is_empty());
  assert(!v.layout_spans.is_empty());
  assert(!v.syntax_spans.is_empty());
  assert(!v.syntax_layout_spans.is_empty());
  assert(!v.folds.is_empty());
  assert(v.narrowed);

  ulong old_lay_gen = v.layout_gen;
  ulong old_fold_gen = v.folds_gen;
  ulong old_nar_gen = v.narrow_gen;

  // Switching the view to buf2 must clear all buffer-bound decorations and narrowing.
  set_view(view, buf2, 0);
  assert(v.spans.is_empty());
  assert(v.layout_spans.is_empty());
  assert(v.syntax_spans.is_empty());
  assert(v.syntax_layout_spans.is_empty());
  assert(!v.syntax_key.valid);
  assert(v.folds.is_empty());
  assert(!v.narrowed && v.narrow_start == 0 && v.narrow_end == 0);
  assert(v.layout_gen > old_lay_gen);
  assert(v.folds_gen > old_fold_gen);
  assert(v.narrow_gen > old_nar_gen);
}

fn void test_view_scroll_int_min_no_overflow() @test
{
  long buf;
  long view = open_test_view("one\ntwo\nthree\nfour\nfive\n", &buf);
  defer close_test_view(buf);

  CubViewState st = { .buf = buf, .point = 14, .scroll_line = 3, .tab_width = 4 };
  assert(cub_view_set(view, &st) == CUB_OK);

  CubScrollAnchor anchor;
  assert(cub_view_scroll_by_rows(view, int::min, &anchor) == CUB_OK);
  assert(anchor.line == 0 && anchor.row_byte == 0 && anchor.y_px == 0);

  long dst = cub_view_visual_move(view, 14, int::min, -1, null);
  assert(dst >= 0 && dst < 4, "int::min visual move must reach first row");
}

fn void test_ui_set_face_first_time_bumps_layout_gen() @test
{
  long buf;
  long view = open_test_view("abc\n", &buf);
  defer close_test_view(buf);
  (void)view;

  ulong before = ui_state().layout_gen;
  CubFace scaled = { .scale = 1.5f };
  assert(cub_ui_set_face(7, &scaled) == CUB_OK);
  assert(ui_state().layout_gen == before + 1, "first-time scaled face must bump layout_gen");

  ulong after_scaled = ui_state().layout_gen;
  CubFace color_only = { .fg = 0x112233, .flags = CUB_FACE_HAS_FG };
  assert(cub_ui_set_face(8, &color_only) == CUB_OK);
  assert(ui_state().layout_gen == after_scaled, "color-only face need not bump layout_gen");

  CubFace bold = { .flags = CUB_FACE_BOLD };
  assert(cub_ui_set_face(9, &bold) == CUB_OK);
  assert(ui_state().layout_gen == after_scaled + 1, "first-time bold face must bump layout_gen");
}
