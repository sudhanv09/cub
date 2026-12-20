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
    .match_bg = T_MATCH,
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
  assert(cub_view_set_highlights(0, null, 0) == CUB_E_BAD_HANDLE);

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
  open_test_view("x", &buf);
  defer close_test_view(buf);

  // open_test_view created view 1.
  for (int i = 1; i < MAX_VIEWS; i++) assert(cub_view_new(buf) == (long)i + 1);
  assert(cub_view_new(buf) == CUB_E_INVALID);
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

fn void test_ui_highlights_draw_under_selection() @test
{
  long buf;
  long view = open_test_view("abcdefgh\n", &buf);
  defer close_test_view(buf);

  // Unsorted, overlapping and empty ranges are normalized: columns 0-2 and 5-6 match.
  long[8] ranges = { 5, 7, 0, 2, 1, 3, 4, 4 };
  assert(cub_view_set_highlights(view, &ranges, 4) == CUB_OK);
  set_view(view, buf, 3, 2, 1); // selection covers columns 2-3
  ui_draw(null);

  assert(cell_color(0, 0) == T_MATCH);
  assert(cell_color(1, 0) == T_MATCH);
  assert(cell_color(2, 0) == T_SEL); // selection wins where both apply
  assert(cell_color(3, 0) == T_BG);
  assert(cell_color(4, 0) == T_BG);
  assert(cell_color(5, 0) == T_MATCH);
  assert(cell_color(6, 0) == T_MATCH);
  assert(cell_color(7, 0) == T_BG);

  assert(cub_view_set_highlights(view, null, 0) == CUB_OK);
  ui_draw(null);
  assert(cell_color(0, 0) == T_BG);
  assert(cell_color(5, 0) == T_BG);
  assert(cell_color(2, 0) == T_SEL);
}

fn void test_ui_highlights_span_tabs_and_scroll() @test
{
  long buf;
  long view = open_test_view("a\tb\nxx\nyy\nmatch", &buf);
  defer close_test_view(buf);

  // The tab (bytes [1,2)) is highlighted across its whole cell, columns 1-1 (10..20 px).
  long[2] tab = { 1, 2 };
  assert(cub_view_set_highlights(view, &tab, 1) == CUB_OK);
  ui_draw(null);
  assert(cell_color(0, 0) == T_BG);
  assert(cell_color(1, 0) == T_MATCH);
  assert(cell_color(2, 0) == T_BG);

  // A match below the scroll position draws on the right row.
  long[2] last = { 10, 15 };
  assert(cub_view_set_highlights(view, &last, 1) == CUB_OK);
  set_view(view, buf, 0, 0, 0, 2);
  ui_draw(null);
  assert(cell_color(0, 0) == T_BG);  // "yy"
  assert(cell_color(0, 1) == T_MATCH); // "match"
  assert(cell_color(4, 1) == T_MATCH);
  assert(cell_color(5, 1) == T_BG);
}

fn void test_ui_highlights_validation() @test
{
  long buf;
  long view = open_test_view("abcdefgh\n", &buf);
  defer close_test_view(buf);

  long[2] good = { 1, 3 };
  assert(cub_view_set_highlights(view, &good, 1) == CUB_OK);

  long[2] reversed = { 5, 2 };
  assert(cub_view_set_highlights(view, &reversed, 1) == CUB_E_RANGE);
  long[2] negative = { -1, 2 };
  assert(cub_view_set_highlights(view, &negative, 1) == CUB_E_RANGE);
  assert(cub_view_set_highlights(view, null, 1) == CUB_E_INVALID);
  assert(cub_view_set_highlights(view, &good, -1) == CUB_E_INVALID);

  // Failed calls keep the previous ranges.
  ui_draw(null);
  assert(cell_color(1, 0) == T_MATCH);

  // Ranges past the end of the buffer are harmless.
  long[2] beyond = { 6, 500 };
  assert(cub_view_set_highlights(view, &beyond, 1) == CUB_OK);
  ui_draw(null);
  assert(cell_color(1, 0) == T_BG);
  assert(cell_color(7, 0) == T_MATCH);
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
  assert(cub_ui_set_font(missing.ptr, missing.len, 18.0f) == CUB_E_FONT);
  assert(g_ui.cfg.font_px == 20.0f);
  assert(!g_ui.r.has_font);

  String text_file = "README.md"; // exists but is not a font
  assert(cub_ui_set_font(text_file.ptr, text_file.len, 18.0f) == CUB_E_FONT);
  assert(cub_ui_set_font(missing.ptr, missing.len, 0.0f) == CUB_E_INVALID);
  assert(cub_ui_set_font(null, 3, 18.0f) == CUB_E_INVALID);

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
