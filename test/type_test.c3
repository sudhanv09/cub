module cub;
import std;

// Typography: control characters, fallback fonts, bold / italic / family faces, line
// spacing and the unfocused cursor. Fonts are synthetic (every mapped codepoint is one
// solid box), so a glyph's height tells which font drew it and nothing depends on the
// installed fonts.

// At 20 px: 10 px cells, 20 px lines, baseline 16 px below the line top. A box of
// `top` font units starts BASELINE - top / 50 px below the line top, x 2..8 px.
const uint BOX_REGULAR  = 600; // top at row 4
const uint BOX_FALLBACK = 300; // top at row 10
const uint BOX_BOLD     = 800; // top at row 0

struct BoxFont
{
  char[4096] bytes;
  usz len;
}

fn void BoxFont.u16(&self, uint v)
{
  self.bytes[self.len++] = (char)(v >> 8);
  self.bytes[self.len++] = (char)v;
}

fn void BoxFont.u32(&self, uint v)
{
  self.u16(v >> 16);
  self.u16(v & 0xFFFF);
}

fn void BoxFont.table(&self, String tag, uint off, uint len)
{
  foreach (c : tag) self.bytes[self.len++] = c;
  self.u32(0);
  self.u32(off);
  self.u32(len);
}

// Writes to `path` a font whose codepoints [first, last] of every range show the box.
fn void write_box_font(String path, uint[<2>][] ranges, uint top)
{
  BoxFont f;
  uint mapped = 0;
  foreach (r : ranges) mapped += r[1] - r[0] + 1;
  uint cmap_len = 4 + 8 + 16 + 12 * mapped;
  uint data = 12 + 16 * 7;
  f.u32(0x00010000);
  f.u16(7); f.u16(0); f.u16(0); f.u16(0);
  f.table("cmap", data, cmap_len);
  uint at = data + cmap_len;
  f.table("head", at, 54); at += 54;
  f.table("hhea", at, 36); at += 36;
  f.table("maxp", at, 6); at += 6;
  f.table("hmtx", at, 6); at += 6;
  f.table("loca", at, 6); at += 6;
  f.table("glyf", at, 36);
  // cmap: Microsoft / UCS-4, format 12 with one group per codepoint, all glyph 1.
  f.u16(0); f.u16(1);
  f.u16(3); f.u16(10); f.u32(12);
  f.u16(12); f.u16(0); f.u32(16 + 12 * mapped); f.u32(0); f.u32(mapped);
  foreach (r : ranges)
  {
    for (uint cp = r[0]; cp <= r[1]; cp++)
    {
      f.u32(cp); f.u32(cp); f.u32(1);
    }
  }
  // head: unitsPerEm at 18, short loca.
  for (int i = 0; i < 9; i++) f.u16(0);
  f.u16(1000);
  for (int i = 0; i < 17; i++) f.u16(0);
  // hhea: ascent 800, descent -200, one long metric.
  f.u32(0x00010000); f.u16(800); f.u16(0xFF38);
  for (int i = 0; i < 13; i++) f.u16(0);
  f.u16(1);
  f.u32(0x00005000); f.u16(2);        // maxp: two glyphs
  f.u16(500); f.u16(100); f.u16(100); // hmtx: advance 500
  f.u16(0); f.u16(0); f.u16(18);      // loca: glyph 0 empty
  // glyf: one contour (100,0) (400,0) (400,top) (100,top), coordinate deltas.
  f.u16(1); f.u16(100); f.u16(0); f.u16(400); f.u16(top);
  f.u16(3); f.u16(0);
  f.u16(0x0101); f.u16(0x0101);
  f.u16(100); f.u16(300); f.u16(0); f.u16(0x10000 - 300);
  f.u16(0); f.u16(0); f.u16(top); f.u16(0);
  f.u16(0);
  write_font_file(path, f.bytes[:f.len]);
}

fn long load_box_font(String path, uint[<2>][] ranges, uint top)
{
  write_box_font(path, ranges, top);
  long id = cub_font_load(path.ptr, path.len, 0);
  assert(id > 0, "synthetic font must load");
  return id;
}

const String MAIN_TTF     = "build/type_test_main.ttf";
const String BOLD_TTF     = "build/type_test_bold.ttf";
const String OTHER_TTF    = "build/type_test_other.ttf";
const String FALLBACK_TTF = "build/type_test_fallback.ttf";
const String GARBAGE_TTF  = "build/type_test_garbage.ttf";

fn void delete_test_fonts()
{
  foreach (p : (String[]){ MAIN_TTF, BOLD_TTF, OTHER_TTF, FALLBACK_TTF, GARBAGE_TTF }) (void)file::delete(p);
}

const uint[<2>][*] ASCII = { { 0x20, 0x7E } };

// Draws glyphs: the headless view switched to a main font without fc-match fallbacks.
fn void use_box_fonts(long main, long bold = 0)
{
  g_ui.r.headless = false;
  g_ui.r.invalidate_metrics();
  CubFamily fonts = { .regular = main, .bold = bold };
  assert(cub_family_set(CUB_FAMILY_DEFAULT, &fonts) == CUB_OK);
  assert(cub_family_set_fallbacks(CUB_FAMILY_DEFAULT, "".ptr, 0) == CUB_OK);
  assert(cub_ui_set_font_size(20.0f) == CUB_OK);
}

// First row of line `row` where column `col` shows `rgb` through its middle, or -1.
fn int glyph_top(int col, int row, uint rgb)
{
  for (int y = 0; y < 20; y++)
  {
    if (pixel_at(T_TEXT_X + col * 10 + 5, T_TEXT_Y + row * 20 + y) == rgb) return y;
  }
  return -1;
}

fn void test_type_control_chars_positions() @test
{
  // a ^L b ^? ^@ ^[ TAB c, then a CRLF line: '\r' keeps no width.
  long buf;
  long view = open_test_view("a\x0cb\x7f\x00\x1b\tc\r\n\x01", &buf);
  defer close_test_view(buf);
  int stop = g_ui.cfg.tab_width * 10;
  int after_tab = (100 / stop + 1) * stop;
  sz[*] bytes = { 0, 1, 2, 3, 4, 5, 6, 7 };
  int[*] xs = { 0, 10, 30, 40, 60, 80, 100, after_tab };
  foreach (i, pos : bytes)
  {
    set_view(view, buf, (long)pos);
    assert(cub_view_point_x(view) == xs[i], "point_x");
    assert(cub_view_pos_at(view, T_TEXT_X + xs[i], T_TEXT_Y + 5) == (long)pos, "pos_at is point_x's inverse");
  }
  // Inside "^L" the nearer boundary wins.
  assert(cub_view_pos_at(view, T_TEXT_X + 19, T_TEXT_Y + 5) == 1);
  assert(cub_view_pos_at(view, T_TEXT_X + 21, T_TEXT_Y + 5) == 2);
  // The second line, "^A".
  assert(cub_view_pos_at(view, T_TEXT_X + 30, T_TEXT_Y + 25) == 11);
}

fn void test_type_control_chars_cells() @test
{
  long buf;
  long view = open_test_view("\x0cab\x0c", &buf);
  defer close_test_view(buf);
  CubUiConfig cfg = test_cub_config();
  cfg.cursor_style = 1; // block
  cfg.highlight_current_line = 0;
  assert(cub_ui_set_config(&cfg) == CUB_OK);

  // Selection covers both cells; the cursor after it sits on the next character.
  set_view(view, buf, 1, 0, 1);
  ui_draw(null);
  assert(cell_color(0, 0) == cfg.selection && cell_color(1, 0) == cfg.selection);
  assert(cell_color(2, 0) == cfg.cursor);
  assert(cell_color(3, 0) != cfg.cursor);

  // On a control character the cursor covers the first of its cells.
  set_view(view, buf, 3);
  ui_draw(null);
  assert(cell_color(4, 0) == cfg.cursor && cell_color(5, 0) != cfg.cursor);

  // A span background covers both cells.
  set_face(10, CUB_FACE_HAS_BG, 0, 0x123456);
  CubSpan[*] spans = { { 3, 4, 10, 1 } };
  set_spans(view, spans[..]);
  set_view(view, buf, 0);
  ui_draw(null);
  assert(cell_color(4, 0) == 0x123456 && cell_color(5, 0) == 0x123456);
}

fn void test_type_prompt_measures_control_chars() @test
{
  long buf;
  long view = open_test_view("x", &buf);
  defer close_test_view(buf);
  String prompt = "p\x0c";
  assert(cub_view_set_prompt(view, prompt.ptr, prompt.len, 0) == CUB_OK);
  set_view(view, buf, 0);
  // The prompt is three cells wide, so the text starts there.
  assert(cub_view_pos_at(view, T_TEXT_X + 30 + 11, T_TEXT_Y + 5) == 1);
  assert(cub_view_pos_at(view, T_TEXT_X + 30 + 1, T_TEXT_Y + 5) == 0);
}

fn void test_type_escape_face_draws_control_chars() @test
{
  defer delete_test_fonts();
  long buf;
  long view = open_test_view("a\x0c", &buf);
  defer close_test_view(buf);
  use_box_fonts(load_box_font(MAIN_TTF, ASCII[..], BOX_REGULAR));
  set_face(CUB_FACE_ESCAPE, CUB_FACE_HAS_FG, 0x00ff00);
  set_view(view, buf, 0);
  ui_draw(null);
  assert(glyph_top(0, 0, test_cub_config().fg) == 4, "plain text");
  assert(glyph_top(1, 0, 0x00ff00) == 4, "'^' in the escape face");
  assert(glyph_top(2, 0, 0x00ff00) == 4, "'L' in the escape face");
}

fn void test_type_fallback_and_miss_caching() @test
{
  defer delete_test_fonts();
  long buf;
  long view = open_test_view("a\u2192\u4e2d", &buf);
  defer close_test_view(buf);
  long main = load_box_font(MAIN_TTF, ASCII[..], BOX_REGULAR);
  use_box_fonts(main);
  uint[<2>][*] arrows = { { 0x2192, 0x2192 } };
  write_box_font(FALLBACK_TTF, arrows[..], BOX_FALLBACK);
  write_font_file(GARBAGE_TTF, (char[])"not a font");
  // A missing file and one stb rejects are skipped on the way to the real fallback.
  String chain = "/nonexistent/font.ttf\0build/type_test_garbage.ttf\0build/type_test_fallback.ttf";
  assert(cub_family_set_fallbacks(CUB_FAMILY_DEFAULT, chain.ptr, chain.len) == CUB_OK);

  set_view(view, buf, 0);
  ui_draw(null);
  uint fg = test_cub_config().fg;
  assert(glyph_top(0, 0, fg) == 4, "main font");
  assert(glyph_top(1, 0, fg) == 10, "fallback glyph, on the shared baseline");
  assert(cub_view_point_x(view) == 0);
  set_view(view, buf, 4);
  assert(cub_view_point_x(view) == 20, "a fallback glyph keeps the main font's cell");

  int main_slot = font_slot(main);
  assert(font_source(CUB_FAMILY_DEFAULT, 0, 0x4e2d) == main_slot, "nothing draws it: the main font's notdef");

  // The miss is remembered: a font that now could draw it is not even asked, at
  // this size or another.
  uint[<2>][*] han = { { 0x4e2d, 0x4e2d } };
  write_box_font(OTHER_TTF, han[..], BOX_FALLBACK);
  int late = font_open(OTHER_TTF, 0)!!;
  g_fonts[late].chains++;
  FontChain* loaded = &g_families[CUB_FAMILY_DEFAULT].chain;
  loaded.slots[loaded.len++] = late;
  assert(font_source(CUB_FAMILY_DEFAULT, 0, 0x4e2d) == main_slot);
  assert(cub_ui_set_font_size(30.0f) == CUB_OK);
  ui_draw(null);
  assert(font_source(CUB_FAMILY_DEFAULT, 0, 0x4e2d) == main_slot);
}

fn void test_type_face_plumbing() @test
{
  defer delete_test_fonts();
  long buf;
  long view = open_test_view("abcd", &buf);
  defer close_test_view(buf);
  long main = load_box_font(MAIN_TTF, ASCII[..], BOX_REGULAR);
  use_box_fonts(main, load_box_font(BOLD_TTF, ASCII[..], BOX_BOLD));
  CubFamily other = { .regular = load_box_font(OTHER_TTF, ASCII[..], BOX_FALLBACK) };
  assert(cub_family_set(2, &other) == CUB_OK);

  CubFace colored = { .fg = 0xff0000, .flags = CUB_FACE_HAS_FG };
  CubFace bold = { .flags = CUB_FACE_BOLD };
  CubFace family = { .family_id = 2 };
  assert(cub_ui_set_face(10, &colored) == CUB_OK);
  assert(cub_ui_set_face(11, &bold) == CUB_OK);
  assert(cub_ui_set_face(12, &family) == CUB_OK);
  CubFace invalid = { .family_id = MAX_FAMILIES };
  assert(cub_ui_set_face(13, &invalid) == CUB_E_INVALID);

  // a: colour under bold; b: family under a colour; c: family, bold (it has none).
  CubSpan[*] spans = {
    { 0, 1, 10, 1 }, { 0, 1, 11, 5 },
    { 1, 2, 12, 1 }, { 1, 2, 10, 5 },
    { 2, 3, 12, 1 }, { 2, 3, 11, 2 },
  };
  set_spans(view, spans[..]);
  set_view(view, buf, 4);
  ui_draw(null);
  assert(glyph_top(0, 0, 0xff0000) == 0, "bold keeps the colour under it");
  assert(glyph_top(1, 0, 0xff0000) == 4 + 6, "the family face survives a colour above it");
  uint fg = test_cub_config().fg;
  assert(glyph_top(2, 0, fg) == 10, "a family without bold draws its regular font");
  assert(glyph_top(3, 0, fg) == 4, "plain text");

  // Freeing a font drops it from its family, which falls back to the regular one.
  assert(cub_font_free(other.regular) == CUB_OK);
  assert(cub_font_free(other.regular) == CUB_E_BAD_HANDLE);
  ui_draw(null);
  assert(glyph_top(1, 0, 0xff0000) == 4);
}

fn void test_type_main_font_change_redraws() @test
{
  defer delete_test_fonts();
  long buf;
  long view = open_test_view("a", &buf);
  defer close_test_view(buf);
  long main = load_box_font(MAIN_TTF, ASCII[..], BOX_REGULAR);
  use_box_fonts(main);
  set_view(view, buf, 1);
  ui_draw(null);
  uint fg = test_cub_config().fg;
  assert(glyph_top(0, 0, fg) == 4);
  assert(cub_font_load(MAIN_TTF.ptr, MAIN_TTF.len, 0) == main, "one font per file");
  assert(cub_font_free(main) == CUB_OK);

  CubFamily next = { .regular = load_box_font(OTHER_TTF, ASCII[..], BOX_BOLD) };
  assert(cub_family_set(CUB_FAMILY_DEFAULT, &next) == CUB_OK);
  ui_draw(null);
  assert(glyph_top(0, 0, fg) == 0, "cached glyphs of the old main font are gone");

  // More sizes than a font keeps glyphs for, then the first again.
  foreach (px : (float[]){ 25.0f, 30.0f, 35.0f, 40.0f, 45.0f, 20.0f })
  {
    assert(cub_ui_set_font_size(px) == CUB_OK);
    ui_draw(null);
  }
  assert(glyph_top(0, 0, fg) == 0);
}

fn void test_type_gamma_correct_blending() @test
{
  defer delete_test_fonts();
  long buf;
  long view = open_test_view("", &buf);
  defer close_test_view(buf);
  use_box_fonts(load_box_font(MAIN_TTF, ASCII[..], BOX_REGULAR));
  Renderer* r = &g_ui.r;
  r.ensure_glyph_cache(25.0f); // the box starts half way into column 2
  uint[2] edge;
  uint[2] inside;
  foreach (i, raw : (bool[]){ false, true })
  {
    r.raw_blend = raw;
    r.clear({ 0, 0, 0, 255 });
    RunFont run = r.run_font(CUB_FAMILY_DEFAULT, 0, 1.0f);
    r.blit_glyph_run('a', 100, 100, { 255, 255, 255 }, NO_CLIP, &run);
    edge[i] = pixel_at(102, 95) & 255;
    inside[i] = pixel_at(105, 95);
  }
  assert(inside[0] == 0xffffff && inside[1] == 0xffffff);
  assert(edge[1] > 100 && edge[1] < 155, "half coverage on sRGB values");
  assert(edge[0] > 175 && edge[0] < 200, "half coverage in linear light is brighter");
}

fn void test_type_line_spacing() @test
{
  long buf;
  long view = open_test_view("a\nb\nc\n", &buf);
  defer close_test_view(buf);
  CubUiConfig cfg = test_cub_config();
  cfg.line_spacing = 6;
  assert(cub_ui_set_config(&cfg) == CUB_OK);
  CubUiMetrics m;
  assert(cub_ui_metrics(&m) == CUB_OK);
  assert(m.line_h == 26 && m.mode_h == 34);
  set_view(view, buf, 0);
  assert(cub_view_pos_at(view, T_TEXT_X, T_TEXT_Y + 25) == 0);
  assert(cub_view_pos_at(view, T_TEXT_X, T_TEXT_Y + 26) == 2);
  cfg.line_spacing = -1;
  assert(cub_ui_set_config(&cfg) == CUB_E_INVALID);
}

fn void test_type_unfocused_cursor_is_hollow() @test
{
  long buf;
  long view = open_test_view("ab", &buf);
  defer close_test_view(buf);
  uint cursor = test_cub_config().cursor;
  set_view(view, buf, 0);
  int left = T_TEXT_X;
  int middle = T_TEXT_X + 5;
  int right = T_TEXT_X + 9;
  int y = T_TEXT_Y + 10;

  ui_set_focus(false);
  ui_draw(null);
  assert(pixel_at(left, y) == cursor && pixel_at(right, y) == cursor);
  assert(pixel_at(middle, T_TEXT_Y) == cursor && pixel_at(middle, T_TEXT_Y + 19) == cursor);
  assert(pixel_at(middle, y) != cursor, "hollow");

  // Focused again: the bar.
  ui_set_focus(true);
  ui_draw(null);
  assert(pixel_at(left, y) == cursor && pixel_at(right, y) != cursor);
}

fn void test_fallback_list_ranges() @test
{
  FcList list;
  // Named instances share a face; a repeated character set shares its ranges.
  list.parse("/a.ttf\t0\taa|en\t20-7e a0 100-17f\n/a.ttf\t65536\ten\t41\n/b.ttc\t2\tzh-cn\t20-7e a0 100-17f\n"
    "/c.ttf\t0\t\t\nbroken line\n/d.otf\t0\tde\t1f600-1f64f\n", "de-de");
  defer list.free();
  assert(list.fonts.len() == 4);
  FcFont a = list.fonts[0];
  FcFont b = list.fonts[1];
  FcFont c = list.fonts[2];
  FcFont d = list.fonts[3];
  assert(list.path(&a) == "/a.ttf" && list.path(&b) == "/b.ttc" && b.face == 2 && list.path(&d) == "/d.otf");
  assert(a.first == b.first && a.count == 3 && b.count == 3);
  assert(!a.lang && !b.lang && d.lang, "a language covers its territories");
  foreach (cp : (CInt[]){ 0x20, 0x41, 0x7E, 0xA0, 0x100, 0x17F }) assert(list.holds(&a, cp) && list.holds(&b, cp));
  foreach (cp : (CInt[]){ 0x1F, 0x7F, 0x9F, 0xA1, 0xFF, 0x180 }) assert(!list.holds(&a, cp));
  assert(!list.holds(&c, 0x41));
  assert(list.holds(&d, 0x1F600) && list.holds(&d, 0x1F64F) && !list.holds(&d, 0x1F650) && !list.holds(&d, 0x41));
}

const String FALLBACK_GATE = "build/type_test_fallback_gate";

// A stand-in for fc-match that answers once FALLBACK_GATE exists.
fn void start_gated_fallbacks()
{
  (void)file::delete(FALLBACK_GATE);
  g_fallback.async = true;
  String[3] command = { "sh", "-c",
    "while [ ! -e build/type_test_fallback_gate ]; do sleep 0.01; done; printf 'build/type_test_fallback.ttf\\t0\\ten\\t2192\\n'" };
  fallback_start(&command);
}

fn void test_fallback_list_arrives_late() @test
{
  defer delete_test_fonts();
  defer (void)file::delete(FALLBACK_GATE);
  long buf;
  long view = open_test_view("a\u2192", &buf);
  defer close_test_view(buf);
  long main = load_box_font(MAIN_TTF, ASCII[..], BOX_REGULAR);
  use_box_fonts(main);
  uint[<2>][*] arrows = { { 0x2192, 0x2192 } };
  write_box_font(FALLBACK_TTF, arrows[..], BOX_FALLBACK);
  assert(cub_family_set_fallbacks(CUB_FAMILY_DEFAULT, null, 0) == CUB_OK);
  start_gated_fallbacks();

  set_view(view, buf, 0);
  ui_draw(null);
  uint fg = test_cub_config().fg;
  assert(glyph_top(1, 0, fg) != 10, "no fallback glyph before the list is here");
  assert(font_source(CUB_FAMILY_DEFAULT, 0, 0x2192) == font_slot(main));
  ulong gen = g_ui.layout_gen;
  ui_take_fallbacks();
  assert(!ui_wants_redraw() && g_ui.layout_gen == gen);

  write_font_file(FALLBACK_GATE, "");
  while (!g_fallback.read.load()) thread::sleep(time::ms(1));
  ui_take_fallbacks();
  assert(ui_wants_redraw() && g_ui.layout_gen != gen);
  ui_draw(null);
  assert(glyph_top(1, 0, fg) == 10, "the replacement was not remembered");
  ui_take_fallbacks();
  assert(!ui_wants_redraw(), "the arrival is reported once");
}

// Closing while the query still runs ends it; a failing or missing one leaves no
// fallback.
fn void test_fallback_list_failures() @test
{
  defer delete_test_fonts();
  defer (void)file::delete(FALLBACK_GATE);
  long main = load_box_font(MAIN_TTF, ASCII[..], BOX_REGULAR);
  CubFamily fonts = { .regular = main };
  assert(cub_family_set(CUB_FAMILY_DEFAULT, &fonts) == CUB_OK);
  start_gated_fallbacks();
  ui_close();
  assert(!g_fallback.started);

  String[2][*] commands = { { "false", "" }, { "/nonexistent/fc-match", "" } };
  foreach (&command : commands)
  {
    main = load_box_font(MAIN_TTF, ASCII[..], BOX_REGULAR);
    fonts.regular = main;
    assert(cub_family_set(CUB_FAMILY_DEFAULT, &fonts) == CUB_OK);
    fallback_start((*command)[0:1]);
    assert(font_source(CUB_FAMILY_DEFAULT, 0, 0x2192) == font_slot(main));
    ui_close();
  }
}
