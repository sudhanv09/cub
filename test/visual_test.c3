module cub;
import std;

// Headless visual regression harness with binary PPM (P6) golden images.
//
// Renders offscreen into g_ui.r.pixels (BGRA8) with a real monospace font from
// fontconfig (fallback: NotoSansMono-Regular.ttf) or with deterministic synthetic
// box fonts (strict = true).
//
// Update goldens:
//   CUB_UPDATE_GOLDEN=1 c3c test

const int VISUAL_W = 640;
const int VISUAL_H = 400;
const float VISUAL_FONT_PX = 18.0f;

const int GOLDEN_CHANNEL_TOL = 12;
const double GOLDEN_MAX_DIFF_PCT = 0.005; // 0.5%
const double GOLDEN_MAX_MAE = 0.5;

const String GOLDEN_DIR = "test/golden";
const String FALLBACK_MONO_TTF = "/usr/share/fonts/google-noto/NotoSansMono-Regular.ttf";

const String VIS_SYNTH_MAIN_TTF     = "build/visual_synth_main.ttf";
const String VIS_SYNTH_BOLD_TTF     = "build/visual_synth_bold.ttf";
const String VIS_SYNTH_FALLBACK_TTF = "build/visual_synth_fallback.ttf";

struct PpmImage
{
  int w;
  int h;
  char[] rgb; // w * h * 3 bytes, row-major
  String font;
}

fn void PpmImage.free(&self)
{
  if (self.rgb.len > 0) free(self.rgb);
  if (self.font.len > 0) free(self.font);
  *self = {};
}

struct GoldenStats
{
  sz total_pixels;
  sz diff_pixels;
  double diff_ratio;
  int max_delta;
  double mae;
  bool passed;
}

struct ChromeCheck
{
  int x;
  int y;
  uint rgb;
  String label;
}

fn String path_basename(String path)
{
  sz slash = 0;
  bool found = false;
  for (sz i = 0; i < path.len; i++)
  {
    if (path[i] == '/')
    {
      slash = i + 1;
      found = true;
    }
  }
  return found ? path[slash..] : path;
}

fn String resolve_fc_font(String pattern)
{
  @pool()
  {
    String out = fc_output((String[]){ "fc-match", "-f", "%{file}", pattern });
    out = out.trim();
    if (out.len > 0 && file::exists(out)) return out.copy(mem);
  };
  return "";
}

fn String resolve_mono_font()
{
  String found = resolve_fc_font("monospace");
  if (found.len > 0) return found;
  if (file::exists(FALLBACK_MONO_TTF)) return FALLBACK_MONO_TTF.copy(mem);
  unreachable("no monospace font found (fc-match failed and fallback missing)");
}

fn bool should_update_golden()
{
  @pool()
  {
    String? val = env::tget_var("CUB_UPDATE_GOLDEN");
    if (try val) return val == "1";
  };
  return false;
}

fn void ensure_dir_for(String path)
{
  @pool()
  {
    (void)path::mkdir(path, true);
  };
}

// Captures the current BGRA8 framebuffer into a tightly packed RGB24 image.
fn PpmImage capture_framebuffer()
{
  Renderer* r = &g_ui.r;
  int w = r.fb_w;
  int h = r.fb_h;
  char[] rgb = mem::new_array(char, (sz)w * h * 3);
  sz pixels = (sz)w * h;
  for (sz i = 0; i < pixels; i++)
  {
    sz src = i * 4;
    sz dst = i * 3;
    rgb[dst + 0] = r.pixels[src + 2]; // R
    rgb[dst + 1] = r.pixels[src + 1]; // G
    rgb[dst + 2] = r.pixels[src + 0]; // B
  }
  return { .w = w, .h = h, .rgb = rgb };
}

// Serialises an RGB24 image to binary PPM (P6) with a `# font=<basename>` header comment.
fn void save_ppm(String path, PpmImage* img, String font_name)
{
  sz header_cap = 128 + font_name.len;
  char[] buf = mem::new_array(char, header_cap + img.rgb.len);
  defer free(buf);

  sz n = 0;
  @pool()
  {
    String header = string::tformat("P6\n# font=%s\n%d %d\n255\n", font_name, img.w, img.h);
    assert(header.len <= header_cap, "PPM header buffer too small");
    mem::copy(buf.ptr, header.ptr, header.len);
    n = header.len;
  };
  mem::copy(buf.ptr + n, img.rgb.ptr, img.rgb.len);
  n += img.rgb.len;

  if (catch err = file::save(path, buf[:n]))
  {
    io::printfn("[visual] failed to save PPM %s: %s", path, err);
    unreachable("cannot write PPM file");
  }
}

fn bool ppm_is_ws(char c) @inline => c == ' ' || c == '\t' || c == '\r' || c == '\n';

fn void ppm_skip_ws_and_comments(char[] data, sz* pos, String* font_out)
{
  while (*pos < data.len)
  {
    while (*pos < data.len && ppm_is_ws(data[*pos])) (*pos)++;
    if (*pos >= data.len || data[*pos] != '#') break;
    (*pos)++;
    sz start = *pos;
    while (*pos < data.len && data[*pos] != '\n') (*pos)++;
    String comment = ((String)data[start:(*pos - start)]).trim();
    if (comment.starts_with("font="))
    {
      if (font_out.len > 0) free(*font_out);
      *font_out = comment[5..].trim().copy(mem);
    }
    if (*pos < data.len && data[*pos] == '\n') (*pos)++;
  }
}

fn bool ppm_read_int(char[] data, sz* pos, int* out, String* font_out)
{
  ppm_skip_ws_and_comments(data, pos, font_out);
  if (*pos >= data.len || data[*pos] < '0' || data[*pos] > '9') return false;
  long v = 0;
  while (*pos < data.len && data[*pos] >= '0' && data[*pos] <= '9')
  {
    v = v * 10 + (long)(data[*pos] - '0');
    if (v > 65536) return false;
    (*pos)++;
  }
  *out = (int)v;
  return true;
}

// Loads a binary PPM (P6) file. Returns false on missing/corrupt files.
fn bool load_ppm(String path, PpmImage* out)
{
  char[]? loaded = file::load(mem, path);
  if (catch loaded) return false;
  char[] data = loaded;
  defer free(data);

  if (data.len < 3 || data[0] != 'P' || data[1] != '6') return false;
  sz pos = 2;
  String font = "";
  int w = 0;
  int h = 0;
  int maxval = 0;
  if (!ppm_read_int(data, &pos, &w, &font) || !ppm_read_int(data, &pos, &h, &font) || !ppm_read_int(data, &pos, &maxval, &font))
  {
    if (font.len > 0) free(font);
    return false;
  }
  if (w <= 0 || h <= 0 || maxval != 255 || pos >= data.len || !ppm_is_ws(data[pos]))
  {
    if (font.len > 0) free(font);
    return false;
  }
  pos++; // single whitespace byte after maxval
  sz need = (sz)w * h * 3;
  if (data.len - pos < need)
  {
    if (font.len > 0) free(font);
    return false;
  }
  char[] rgb = mem::new_array(char, need);
  mem::copy(rgb.ptr, data.ptr + pos, need);
  *out = { .w = w, .h = h, .rgb = rgb, .font = font };
  return true;
}

fn int abs_int(int v) @inline => v < 0 ? -v : v;

// Compares `actual` against `expected` and optionally fills `diff_out` (same dims as actual)
// highlighting differing pixels in bright magenta (0xFF00FF).
fn GoldenStats compare_ppm(PpmImage* expected, PpmImage* actual, bool strict, PpmImage* diff_out = null)
{
  assert(expected.w == actual.w && expected.h == actual.h, "image dimensions must match");
  int tol = strict ? 0 : GOLDEN_CHANNEL_TOL;
  sz total = (sz)actual.w * actual.h;
  sz diff_pixels = 0;
  int max_delta = 0;
  long abs_sum = 0;

  char[] diff_rgb = {};
  if (diff_out != null)
  {
    diff_rgb = mem::new_array(char, total * 3);
  }

  for (sz i = 0; i < total; i++)
  {
    sz o = i * 3;
    int er = (int)expected.rgb[o + 0];
    int eg = (int)expected.rgb[o + 1];
    int eb = (int)expected.rgb[o + 2];
    int ar = (int)actual.rgb[o + 0];
    int ag = (int)actual.rgb[o + 1];
    int ab = (int)actual.rgb[o + 2];

    int dr = abs_int(ar - er);
    int dg = abs_int(ag - eg);
    int db = abs_int(ab - eb);
    int pmax = dr;
    if (dg > pmax) pmax = dg;
    if (db > pmax) pmax = db;
    if (pmax > max_delta) max_delta = pmax;
    abs_sum += (long)(dr + dg + db);

    bool differs = dr > tol || dg > tol || db > tol;
    if (differs) diff_pixels++;

    if (diff_out != null)
    {
      if (differs)
      {
        diff_rgb[o + 0] = 0xFF;
        diff_rgb[o + 1] = 0x00;
        diff_rgb[o + 2] = 0xFF;
      }
      else
      {
        // Dim unchanged pixels so magenta diffs stand out clearly.
        diff_rgb[o + 0] = (char)(ar / 3);
        diff_rgb[o + 1] = (char)(ag / 3);
        diff_rgb[o + 2] = (char)(ab / 3);
      }
    }
  }

  if (diff_out != null)
  {
    *diff_out = { .w = actual.w, .h = actual.h, .rgb = diff_rgb };
  }

  double ratio = total > 0 ? (double)diff_pixels / (double)total : 0.0;
  double mae = total > 0 ? (double)abs_sum / ((double)total * 3.0) : 0.0;
  bool passed = strict ? (diff_pixels == 0) : (ratio <= GOLDEN_MAX_DIFF_PCT && mae < GOLDEN_MAX_MAE);

  return {
    .total_pixels = total,
    .diff_pixels = diff_pixels,
    .diff_ratio = ratio,
    .max_delta = max_delta,
    .mae = mae,
    .passed = passed,
  };
}

fn uint ppm_pixel_rgb(PpmImage* img, int x, int y)
{
  sz o = ((sz)y * img.w + x) * 3;
  return ((uint)img.rgb[o] << 16) | ((uint)img.rgb[o + 1] << 8) | (uint)img.rgb[o + 2];
}

fn void check_fallback_chrome(String name, PpmImage* actual, uint bg_rgb, ChromeCheck[] checks)
{
  sz total = (sz)actual.w * actual.h;
  sz non_bg = 0;
  for (sz i = 0; i < total; i++)
  {
    sz o = i * 3;
    uint px = ((uint)actual.rgb[o] << 16) | ((uint)actual.rgb[o + 1] << 8) | (uint)actual.rgb[o + 2];
    if (px != bg_rgb) non_bg++;
  }
  assert(non_bg > 0, "rendered image must not be empty");
  foreach (c : checks)
  {
    if (c.x < 0 || c.x >= actual.w || c.y < 0 || c.y >= actual.h) continue;
    uint got = ppm_pixel_rgb(actual, c.x, c.y);
    if (got != c.rgb)
    {
      io::printfn("[visual] %s: chrome check '%s' at (%d,%d) expected 0x%06x got 0x%06x", name, c.label, c.x, c.y, c.rgb, got);
      unreachable("chrome layout color mismatch under font fallback");
    }
  }
}

fn void assert_golden(String name, String font_name, bool strict, uint bg_rgb = 0, ChromeCheck[] checks = {})
{
  PpmImage actual = capture_framebuffer();
  defer actual.free();

  @pool()
  {
    String golden_path = string::tformat("%s/%s.ppm", GOLDEN_DIR, name);

    if (should_update_golden())
    {
      ensure_dir_for(GOLDEN_DIR);
      save_ppm(golden_path, &actual, font_name);
      io::printfn("[visual] updated golden %s (font=%s, %dx%d)", golden_path, font_name, actual.w, actual.h);
      return;
    }

    PpmImage expected;
    if (!load_ppm(golden_path, &expected))
    {
      io::printfn("[visual] missing or invalid golden: %s (run with CUB_UPDATE_GOLDEN=1)", golden_path);
      unreachable("golden image missing or unreadable");
    }
    defer expected.free();

    if (expected.w != actual.w || expected.h != actual.h)
    {
      io::printfn("[visual] %s: dimension mismatch (golden=%dx%d, actual=%dx%d)", name, expected.w, expected.h, actual.w, actual.h);
      ensure_dir_for("build");
      save_ppm(string::tformat("build/golden_actual_%s.ppm", name), &actual, font_name);
      unreachable("golden image dimension mismatch");
    }

    if (!strict && expected.font.len > 0 && expected.font != font_name)
    {
      io::printfn("[visual] %s: font mismatch (golden=%s, installed=%s); verifying non-empty + chrome colors",
        name, expected.font, font_name);
      check_fallback_chrome(name, &actual, bg_rgb, checks);
      return;
    }

    PpmImage diff;
    GoldenStats stats = compare_ppm(&expected, &actual, strict, &diff);
    defer diff.free();

    if (!stats.passed)
    {
      ensure_dir_for("build");
      String actual_path = string::tformat("build/golden_actual_%s.ppm", name);
      String diff_path = string::tformat("build/golden_diff_%s.ppm", name);
      save_ppm(actual_path, &actual, font_name);
      save_ppm(diff_path, &diff, font_name);
      io::printfn("[visual] %s FAILED: diff_pixels=%d pct=%.4f%% max_delta=%d mae=%.4f (actual=%s diff=%s)",
        name, stats.diff_pixels, stats.diff_ratio * 100.0, stats.max_delta, stats.mae, actual_path, diff_path);
      unreachable("golden image comparison failed");
    }
  };
}

// ---------------------------------------------------------------------------
// Theme and scene setup helpers.
// ---------------------------------------------------------------------------

const uint VIS_BG         = 0x1e1e26;
const uint VIS_FG         = 0xe6e6ee;
const uint VIS_CURSOR     = 0xebbc64;
const uint VIS_SEL        = 0x314062;
const uint VIS_CUR_LINE   = 0x282834;
const uint VIS_GUTTER_FG  = 0x5c5e70;
const uint VIS_GUTTER_ACT = 0xdcd2b4;
const uint VIS_MODE_BG    = 0x2a2a38;
const uint VIS_MODE_FG    = 0xd7dae4;
const uint VIS_MODE_INACT = 0x22222d;
const uint VIS_MODE_BDR   = 0x3e4052;
const uint VIS_ECHO_BG    = 0x181820;
const uint VIS_ECHO_FG    = 0xb9bcc8;
const uint VIS_ECHO_ERR   = 0xe67878;
const uint VIS_SCROLL_FG  = 0x4e5268;

fn CubUiConfig visual_config()
{
  return {
    .pad_x = 12,
    .pad_y = 8,
    .line_numbers = 1, // absolute
    .cursor_style = 0, // bar
    .highlight_current_line = 1,
    .show_scrollbar = 1,
    .tab_width = 4,
    .line_spacing = 2,
    .gamma_correct = 1,
    .bg = VIS_BG,
    .fg = VIS_FG,
    .cursor = VIS_CURSOR,
    .selection = VIS_SEL,
    .current_line_bg = VIS_CUR_LINE,
    .gutter_fg = VIS_GUTTER_FG,
    .gutter_active_fg = VIS_GUTTER_ACT,
    .mode_line_bg = VIS_MODE_BG,
    .mode_line_fg = VIS_MODE_FG,
    .mode_line_border = VIS_MODE_BDR,
    .echo_bg = VIS_ECHO_BG,
    .echo_fg = VIS_ECHO_FG,
    .echo_error_fg = VIS_ECHO_ERR,
    .scrollbar_fg = VIS_SCROLL_FG,
  };
}

// Opens a 640x400 offscreen UI using the system monospace font (returns basename to free).
// `fallbacks` is a NUL-separated list of fallback font files for the default family.
fn String open_real_visual(int w, int h, float font_px, String fallbacks = "")
{
  ui_close();
  ui_open_headless();
  g_ui.r.headless = false;
  g_ui.r.alloc_fb(w, h)!!;
  g_ui.r.invalidate_metrics();

  CubUiConfig cfg = visual_config();
  assert(cub_ui_set_config(&cfg) == CUB_OK);

  String reg_path = resolve_mono_font();
  defer free(reg_path);
  String bold_path = resolve_fc_font("monospace:weight=bold");
  defer { if (bold_path.len > 0) free(bold_path); }
  String italic_path = resolve_fc_font("monospace:slant=italic");
  defer { if (italic_path.len > 0) free(italic_path); }
  String bi_path = resolve_fc_font("monospace:weight=bold:slant=italic");
  defer { if (bi_path.len > 0) free(bi_path); }

  long reg_id = cub_font_load(reg_path.ptr, reg_path.len, 0);
  assert(reg_id > 0, "regular monospace font must load");
  long bold_id = bold_path.len > 0 ? cub_font_load(bold_path.ptr, bold_path.len, 0) : 0;
  long italic_id = italic_path.len > 0 ? cub_font_load(italic_path.ptr, italic_path.len, 0) : 0;
  long bi_id = bi_path.len > 0 ? cub_font_load(bi_path.ptr, bi_path.len, 0) : 0;
  if (bold_id < 0) bold_id = 0;
  if (italic_id < 0) italic_id = 0;
  if (bi_id < 0) bi_id = 0;

  CubFamily fam = {
    .regular = reg_id,
    .bold = bold_id,
    .italic = italic_id,
    .bold_italic = bi_id,
  };
  assert(cub_family_set(CUB_FAMILY_DEFAULT, &fam) == CUB_OK);
  assert(cub_family_set_fallbacks(CUB_FAMILY_DEFAULT, fallbacks.ptr, fallbacks.len) == CUB_OK);
  assert(cub_ui_set_font_size(font_px) == CUB_OK);

  return path_basename(reg_path).copy(mem);
}

// Helper to find the first byte offset of `needle` in `text`.
fn long find_byte(String text, String needle)
{
  sz? idx = text.index_of(needle);
  if (try idx) return (long)idx;
  unreachable("scene snippet needle not found");
}

// ---------------------------------------------------------------------------
// Visual regression tests.
// ---------------------------------------------------------------------------

fn void test_visual_comparator() @test
{
  int w = 20;
  int h = 20;
  sz total = (sz)w * h;
  char[] base = mem::new_array(char, total * 3);
  defer free(base);
  for (sz i = 0; i < total; i++)
  {
    base[i * 3 + 0] = 30;
    base[i * 3 + 1] = 40;
    base[i * 3 + 2] = 50;
  }
  PpmImage expected = { .w = w, .h = h, .rgb = base };

  // 1. Exact match passes both strict and tolerant modes.
  GoldenStats exact = compare_ppm(&expected, &expected, true);
  assert(exact.passed && exact.diff_pixels == 0 && exact.max_delta == 0 && exact.mae == 0.0);
  GoldenStats exact_tol = compare_ppm(&expected, &expected, false);
  assert(exact_tol.passed && exact_tol.diff_pixels == 0);

  // 2. Small per-channel jitter (<= 12) on a subset keeps diff_pixels == 0 and MAE < 0.5 -> pass.
  char[] jitter = mem::new_array(char, total * 3);
  defer free(jitter);
  mem::copy(jitter.ptr, base.ptr, total * 3);
  for (sz i = 0; i < 16; i++) // 4% of pixels, +10 on each channel -> MAE = 0.40 < 0.5
  {
    jitter[i * 3 + 0] += 10;
    jitter[i * 3 + 1] += 8;
    jitter[i * 3 + 2] += 12;
  }
  PpmImage jitter_img = { .w = w, .h = h, .rgb = jitter };
  GoldenStats j_tol = compare_ppm(&expected, &jitter_img, false);
  assert(j_tol.passed, "jitter <= 12 with MAE < 0.5 must pass tolerant comparison");
  assert(j_tol.diff_pixels == 0 && j_tol.max_delta == 12 && j_tol.mae < GOLDEN_MAX_MAE);
  GoldenStats j_strict = compare_ppm(&expected, &jitter_img, true);
  assert(!j_strict.passed && j_strict.diff_pixels == 16, "strict mode must reject jitter");

  // 3. Up to 0.5% edge diffs (2 of 400 px = 0.5%) with low MAE passes tolerant mode.
  char[] edge = mem::new_array(char, total * 3);
  defer free(edge);
  mem::copy(edge.ptr, base.ptr, total * 3);
  edge[0] += 25;
  edge[3] += 25;
  PpmImage edge_img = { .w = w, .h = h, .rgb = edge };
  GoldenStats e_tol = compare_ppm(&expected, &edge_img, false);
  assert(e_tol.passed && e_tol.diff_pixels == 2, "0.5% edge diff must pass tolerant comparison");

  // 4. Real color/layout shift (> 0.5% differing pixels) fails and writes diff PPM in magenta.
  char[] shift = mem::new_array(char, total * 3);
  defer free(shift);
  mem::copy(shift.ptr, base.ptr, total * 3);
  for (sz i = 0; i < 10; i++) // 2.5% of pixels shifted significantly
  {
    shift[i * 3 + 0] = 200;
    shift[i * 3 + 1] = 20;
    shift[i * 3 + 2] = 20;
  }
  PpmImage shift_img = { .w = w, .h = h, .rgb = shift };
  PpmImage diff;
  GoldenStats s_tol = compare_ppm(&expected, &shift_img, false, &diff);
  defer diff.free();
  assert(!s_tol.passed && s_tol.diff_pixels == 10 && s_tol.max_delta == 170);

  ensure_dir_for("build");
  String tmp_actual = "build/golden_actual_unit_cmp.ppm";
  String tmp_diff = "build/golden_diff_unit_cmp.ppm";
  defer { (void)file::delete(tmp_actual); (void)file::delete(tmp_diff); }
  save_ppm(tmp_actual, &shift_img, "unit");
  save_ppm(tmp_diff, &diff, "unit");

  PpmImage reloaded;
  assert(load_ppm(tmp_diff, &reloaded), "diff PPM must load back");
  defer reloaded.free();
  assert(reloaded.font == "unit" && reloaded.w == w && reloaded.h == h);
  assert(ppm_pixel_rgb(&reloaded, 0, 0) == 0xFF00FF, "differing pixel must be bright magenta");
  assert(ppm_pixel_rgb(&reloaded, 19, 19) != 0xFF00FF, "unchanged pixel must not be magenta");
}

fn void test_visual_baseline_code() @test
{
  String font_name = open_real_visual(VISUAL_W, VISUAL_H, VISUAL_FONT_PX);
  defer free(font_name);

  String code =
    "// Visual baseline: syntax, selection, tabs, control char\n"
    "fn int compute(int count, int limit)\n"
    "{\n"
    "\tint total = 0;\n"
    "\tfor (int i = 0; i < count; i++)\n"
    "\t{\n"
    "\t\tif (i >= limit) break;\n"
    "\t\ttotal += i * 2; // weighted sum\n"
    "\t}\n"
    "\tString tag = \"ok\\n\";\x0c\n"
    "\treturn total;\n"
    "}\n";

  long buf = api_buf_alloc();
  assert(buf > 0);
  defer close_test_view(buf);
  api_buf(buf).insert(0, code);
  long view = cub_view_new(buf);
  assert(view > 0);

  // Faces: keyword (bold fg), comment (italic fg), string (fg), match (bg),
  // underline link, wavy diagnostic, escape (^L).
  const int F_KEYWORD = 10;
  const int F_COMMENT = 11;
  const int F_STRING  = 12;
  const int F_MATCH   = 13;
  const int F_UNDER   = 14;
  const int F_WAVY    = 15;

  set_face(F_KEYWORD, CUB_FACE_HAS_FG | CUB_FACE_BOLD, 0xc792ea);
  set_face(F_COMMENT, CUB_FACE_HAS_FG | CUB_FACE_ITALIC, 0x6f7b94);
  set_face(F_STRING,  CUB_FACE_HAS_FG, 0xc3e88d);
  set_face(F_MATCH,   CUB_FACE_HAS_BG, 0, 0x4f4320);
  set_face(F_UNDER,   CUB_FACE_HAS_FG | CUB_FACE_UNDERLINE, 0x82aaff);
  set_face(F_WAVY,    CUB_FACE_WAVY | CUB_FACE_HAS_UL_COLOR, 0, 0, 0xff5370);
  set_face(CUB_FACE_ESCAPE, CUB_FACE_HAS_FG | CUB_FACE_HAS_BG, 0xffcb6b, 0x3a2f22);

  // Helper for byte span covering exact `needle` starting from `from`.
  CubSpan[*] spans = {
    { 0, find_byte(code, "\nfn"), F_COMMENT, 10 },
    { find_byte(code, "fn"), find_byte(code, "fn") + 2, F_KEYWORD, 10 },
    { find_byte(code, "compute"), find_byte(code, "compute") + 7, F_UNDER, 10 },
    { find_byte(code, "int total"), find_byte(code, "int total") + 3, F_KEYWORD, 10 },
    { find_byte(code, "for ("), find_byte(code, "for (") + 3, F_KEYWORD, 10 },
    { find_byte(code, "break"), find_byte(code, "break") + 5, F_KEYWORD, 10 },
    { find_byte(code, "count"), find_byte(code, "count") + 5, F_MATCH, 10 },
    { find_byte(code, "// weighted sum"), find_byte(code, "\n\t}\n\tString"), F_COMMENT, 10 },
    { find_byte(code, "\"ok\\n\""), find_byte(code, "\"ok\\n\"") + 6, F_STRING, 10 },
    { find_byte(code, "return"), find_byte(code, "return") + 6, F_KEYWORD, 10 },
    { find_byte(code, "limit"), find_byte(code, "limit") + 5, F_WAVY, 20 },
  };
  set_spans(view, spans[..]);

  // Cursor inside "total += i * 2", selection covering "total += i".
  long sel_start = find_byte(code, "total += ");
  long point = find_byte(code, " * 2;");
  set_view(view, buf, point, sel_start, 1);

  String ml_left = " main.c3  [UTF-8]";
  String ml_right = "%l:%c  %p ";
  assert(cub_ui_set_mode_line(ml_left.ptr, ml_left.len, ml_right.ptr, ml_right.len) == CUB_OK);
  String echo = "Saved main.c3 (12 lines)";
  assert(cub_ui_set_echo(echo.ptr, echo.len, 0) == CUB_OK);

  ui_draw(null);

  CubUiMetrics m;
  assert(cub_ui_metrics(&m) == CUB_OK);
  ChromeCheck[*] checks = {
    { 5, 5, VIS_BG, "top-left bg" },
    { m.fb_w - 6, m.fb_h - m.echo_h - 10, VIS_MODE_BG, "mode line bg" },
    { 10, m.fb_h - m.echo_h - m.mode_h, VIS_MODE_BDR, "mode line top border" },
    { m.fb_w - 6, m.fb_h - 10, VIS_ECHO_BG, "echo line bg" },
  };
  assert_golden("baseline_code", font_name, false, VIS_BG, checks[..]);
}

fn void test_visual_baseline_splits() @test
{
  String font_name = open_real_visual(VISUAL_W, VISUAL_H, VISUAL_FONT_PX);
  defer free(font_name);

  String left_text =
    "alpha = 1\n"
    "beta = 2\n"
    "gamma = 3\n"
    "delta = 4\n"
    "epsilon = 5\n"
    "zeta = 6\n"
    "eta = 7\n"
    "theta = 8\n";

  String right_text =
    "line 01\nline 02\nline 03\nline 04\nline 05\n"
    "line 06\nline 07\nline 08\nline 09\nline 10\n"
    "line 11\nline 12\nline 13\nline 14\nline 15\n"
    "line 16\nline 17\nline 18\nline 19\nline 20\n"
    "line 21\nline 22\nline 23\nline 24\nline 25\n";

  long buf_l = api_buf_alloc();
  long buf_r = api_buf_alloc();
  long buf_m = api_buf_alloc();
  assert(buf_l > 0 && buf_r > 0 && buf_m > 0);
  defer { api_buf_release(buf_m); api_buf_release(buf_r); close_test_view(buf_l); }

  api_buf(buf_l).insert(0, left_text);
  api_buf(buf_r).insert(0, right_text);
  api_buf(buf_m).insert(0, "src/render.c3");

  long v_left = cub_view_new(buf_l);
  long v_right = cub_view_new(buf_r);
  long v_mini = cub_view_new(buf_m);
  assert(v_left > 0 && v_right > 0 && v_mini > 0);

  set_face(CUB_FACE_MODE_LINE, CUB_FACE_HAS_BG | CUB_FACE_HAS_FG, VIS_MODE_FG, VIS_MODE_BG);
  set_face(CUB_FACE_MODE_LINE_INACTIVE, CUB_FACE_HAS_BG | CUB_FACE_HAS_FG, VIS_GUTTER_FG, VIS_MODE_INACT);
  const int F_PROMPT = 20;
  set_face(F_PROMPT, CUB_FACE_HAS_FG | CUB_FACE_BOLD, 0x82aaff);

  CubUiMetrics m;
  assert(cub_ui_metrics(&m) == CUB_OK);
  int split_h = VISUAL_H - m.echo_h;
  int half_w = VISUAL_W / 2;

  set_rect(v_left, 0, 0, half_w, split_h,
    CUB_VIEW_SHOW_GUTTER | CUB_VIEW_SHOW_SCROLLBAR | CUB_VIEW_SHOW_MODE_LINE | CUB_VIEW_HIGHLIGHT_LINE | CUB_VIEW_ACTIVE);
  set_rect(v_right, half_w, 0, VISUAL_W - half_w, split_h,
    CUB_VIEW_SHOW_GUTTER | CUB_VIEW_SHOW_SCROLLBAR | CUB_VIEW_SHOW_MODE_LINE | CUB_VIEW_DIVIDER_LEFT);
  set_rect(v_mini, 0, split_h, VISUAL_W, m.echo_h, 0);
  set_views({ v_left, v_right, v_mini });

  set_view(v_left, buf_l, find_byte(left_text, "gamma"));
  set_view(v_right, buf_r, find_byte(right_text, "line 09"), 0, 0, 5, 0);
  set_view(v_mini, buf_m, 13);

  String l_ml = " left.c3";
  String l_mr = "%l:%c ";
  String r_ml = " log.txt";
  String r_mr = "%p ";
  assert(cub_view_set_mode_line(v_left, l_ml.ptr, l_ml.len, l_mr.ptr, l_mr.len) == CUB_OK);
  assert(cub_view_set_mode_line(v_right, r_ml.ptr, r_ml.len, r_mr.ptr, r_mr.len) == CUB_OK);

  String prompt = "Find file: ";
  assert(cub_view_set_prompt(v_mini, prompt.ptr, prompt.len, F_PROMPT) == CUB_OK);

  ui_draw(null);

  ChromeCheck[*] checks = {
    { half_w, 20, VIS_MODE_BDR, "vertical split divider" },
    { 10, split_h - 10, VIS_MODE_BG, "active mode line bg" },
    { half_w + 10, split_h - 10, VIS_MODE_INACT, "inactive mode line bg" },
    { 5, VISUAL_H - 5, VIS_BG, "minibuffer bg" },
  };
  assert_golden("baseline_splits", font_name, false, VIS_BG, checks[..]);
}

fn void test_visual_baseline_synthetic() @test
{
  defer
  {
    foreach (p : (String[]){ VIS_SYNTH_MAIN_TTF, VIS_SYNTH_BOLD_TTF, VIS_SYNTH_FALLBACK_TTF }) (void)file::delete(p);
  };

  ui_close();
  ui_open_headless();
  g_ui.r.headless = false;
  g_ui.r.alloc_fb(VISUAL_W, VISUAL_H)!!;
  g_ui.r.invalidate_metrics();

  CubUiConfig cfg = visual_config();
  assert(cub_ui_set_config(&cfg) == CUB_OK);

  long main_id = load_box_font(VIS_SYNTH_MAIN_TTF, ASCII[..], BOX_REGULAR);
  long bold_id = load_box_font(VIS_SYNTH_BOLD_TTF, ASCII[..], BOX_BOLD);
  uint[<2>][*] arrows = { { 0x2192, 0x2192 } };
  write_box_font(VIS_SYNTH_FALLBACK_TTF, arrows[..], BOX_FALLBACK);

  CubFamily fam = { .regular = main_id, .bold = bold_id };
  assert(cub_family_set(CUB_FAMILY_DEFAULT, &fam) == CUB_OK);
  assert(cub_family_set_fallbacks(CUB_FAMILY_DEFAULT, VIS_SYNTH_FALLBACK_TTF.ptr, VIS_SYNTH_FALLBACK_TTF.len) == CUB_OK);
  assert(cub_ui_set_font_size(VISUAL_FONT_PX) == CUB_OK);

  String text =
    "plain bold under\n"
    "sel\t\x0c \u2192 wavy\n"
    "active line cursor\n"
    "last line\n";

  long buf = api_buf_alloc();
  assert(buf > 0);
  defer close_test_view(buf);
  api_buf(buf).insert(0, text);
  long view = cub_view_new(buf);
  assert(view > 0);

  set_face(10, CUB_FACE_HAS_FG | CUB_FACE_BOLD, 0xffcb6b);
  set_face(11, CUB_FACE_HAS_FG | CUB_FACE_UNDERLINE, 0x82aaff);
  set_face(12, CUB_FACE_HAS_BG, 0, 0x2c4a3e);
  set_face(13, CUB_FACE_WAVY | CUB_FACE_HAS_UL_COLOR, 0, 0, 0xff5370);
  set_face(CUB_FACE_ESCAPE, CUB_FACE_HAS_FG, 0xf07178);

  CubSpan[*] spans = {
    { find_byte(text, "bold"), find_byte(text, "bold") + 4, 10, 10 },
    { find_byte(text, "under"), find_byte(text, "under") + 5, 11, 10 },
    { find_byte(text, "wavy"), find_byte(text, "wavy") + 4, 13, 10 },
    { find_byte(text, "last"), find_byte(text, "last") + 4, 12, 10 },
  };
  set_spans(view, spans[..]);

  set_view(view, buf, find_byte(text, "cursor"), find_byte(text, "active "), 1);

  String ml_l = " synth";
  String ml_r = "%l:%c ";
  assert(cub_ui_set_mode_line(ml_l.ptr, ml_l.len, ml_r.ptr, ml_r.len) == CUB_OK);
  String echo = "synthetic ok";
  assert(cub_ui_set_echo(echo.ptr, echo.len, 0) == CUB_OK);

  ui_draw(null);
  assert_golden("baseline_synthetic", "synthetic", true);
}

fn void test_visual_wrap_and_smooth_scroll() @test
{
  String font_name = open_real_visual(VISUAL_W, VISUAL_H, VISUAL_FONT_PX);
  defer free(font_name);

  String text =
    "# Visual Line Wrap & Smooth Scroll\n"
    "This is a deliberately long paragraph that should wrap cleanly at word boundaries across multiple visual rows without repeating gutter line numbers on continuation rows.\n"
    "UnbreakableToken_ABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789_0123456789_0123456789 splits cleanly.\n"
    "Final short line with selection.\n";

  long buf = api_buf_alloc();
  assert(buf > 0);
  defer close_test_view(buf);
  api_buf(buf).insert(0, text);
  long view = cub_view_new(buf);
  assert(view > 0);

  set_face(10, CUB_FACE_HAS_FG | CUB_FACE_BOLD, 0x82aaff);
  CubSpan[*] spans = { { 0, 34, 10, 10 } };
  set_spans(view, spans[..]);

  CubViewState st = {
    .buf = buf,
    .point = find_byte(text, "across"),
    .mark = find_byte(text, "deliberately"),
    .mark_active = 1,
    .scroll_line = 0,
    .scroll_row_byte = 0,
    .scroll_y_px = 9,
    .wrap = 1,
  };
  assert(cub_view_set(view, &st) == CUB_OK);

  String ml_l = " notes.md";
  String ml_r = "Ln %l, Col %c   %p   (Text Wrap) ";
  assert(cub_ui_set_mode_line(ml_l.ptr, ml_l.len, ml_r.ptr, ml_r.len) == CUB_OK);
  String echo = "visual_line_mode + scroll_y_px=9";
  assert(cub_ui_set_echo(echo.ptr, echo.len, 0) == CUB_OK);

  ui_draw(null);
  ChromeCheck[*] checks = {
    { 10, VISUAL_H - 42, VIS_MODE_BG, "mode line bg" },
    { 10, VISUAL_H - 10, VIS_ECHO_BG, "echo line bg" },
  };
  assert_golden("wrap_smooth", font_name, false, VIS_BG, checks[..]);
}

fn void test_visual_folds_and_narrow() @test
{
  String font_name = open_real_visual(VISUAL_W, VISUAL_H, VISUAL_FONT_PX);
  defer free(font_name);

  String fold_text =
    "fn alpha() {\n"
    "  int hidden_1 = 1;\n"
    "  int hidden_2 = 2;\n"
    "}\n"
    "fn beta() {\n"
    "  return 42;\n"
    "}\n"
    "fn gamma() {\n"
    "  int g1 = 10;\n"
    "  int g2 = 20;\n"
    "  return g1 + g2;\n"
    "}\n"
    "fn delta() {}\n";

  String narrow_text =
    "BEFORE 1\n"
    "BEFORE 2\n"
    "NARROW START\n"
    "inside line A\n"
    "inside line B\n"
    "NARROW END\n"
    "AFTER 1\n"
    "AFTER 2\n";

  long buf_l = api_buf_alloc();
  long buf_r = api_buf_alloc();
  assert(buf_l > 0 && buf_r > 0);
  defer { api_buf_release(buf_r); close_test_view(buf_l); }

  api_buf(buf_l).insert(0, fold_text);
  api_buf(buf_r).insert(0, narrow_text);

  long v_l = cub_view_new(buf_l);
  long v_r = cub_view_new(buf_r);
  assert(v_l > 0 && v_r > 0);

  set_face(CUB_FACE_MODE_LINE, CUB_FACE_HAS_BG | CUB_FACE_HAS_FG, VIS_MODE_FG, VIS_MODE_BG);
  set_face(CUB_FACE_MODE_LINE_INACTIVE, CUB_FACE_HAS_BG | CUB_FACE_HAS_FG, VIS_GUTTER_FG, VIS_MODE_INACT);
  set_face(CUB_FACE_FOLD, CUB_FACE_HAS_FG | CUB_FACE_HAS_BG, 0xc3e88d, 0x262834);

  CubUiMetrics m;
  assert(cub_ui_metrics(&m) == CUB_OK);
  int split_h = VISUAL_H - m.echo_h;
  int half_w = VISUAL_W / 2;

  set_rect(v_l, 0, 0, half_w, split_h,
    CUB_VIEW_SHOW_GUTTER | CUB_VIEW_SHOW_SCROLLBAR | CUB_VIEW_SHOW_MODE_LINE | CUB_VIEW_HIGHLIGHT_LINE | CUB_VIEW_ACTIVE);
  set_rect(v_r, half_w, 0, VISUAL_W - half_w, split_h,
    CUB_VIEW_SHOW_GUTTER | CUB_VIEW_SHOW_SCROLLBAR | CUB_VIEW_SHOW_MODE_LINE | CUB_VIEW_DIVIDER_LEFT);
  set_views({ v_l, v_r });

  CubFoldRange[*] folds = { { 0, 3 }, { 7, 11 } };
  assert(cub_view_set_folds(v_l, &folds[0], 2) == CUB_OK);

  long n_start = find_byte(narrow_text, "NARROW START");
  long n_end = find_byte(narrow_text, "AFTER 1") - 1;
  assert(cub_view_set_narrow(v_r, n_start, n_end) == CUB_OK);

  set_view(v_l, buf_l, find_byte(fold_text, "fn beta"));
  set_view(v_r, buf_r, find_byte(narrow_text, "inside line A"), 0, 0, 2, 0);

  String l_ml = " folds.c3";
  String l_mr = "%l:%c %L ";
  String r_ml = " narrow.txt";
  String r_mr = "Narrow %L ";
  assert(cub_view_set_mode_line(v_l, l_ml.ptr, l_ml.len, l_mr.ptr, l_mr.len) == CUB_OK);
  assert(cub_view_set_mode_line(v_r, r_ml.ptr, r_ml.len, r_mr.ptr, r_mr.len) == CUB_OK);

  ui_draw(null);
  ChromeCheck[*] checks = {
    { half_w, 20, VIS_MODE_BDR, "vertical split divider" },
    { 10, split_h - 10, VIS_MODE_BG, "active mode line bg" },
    { half_w + 10, split_h - 10, VIS_MODE_INACT, "inactive mode line bg" },
  };
  assert_golden("folds_narrow", font_name, false, VIS_BG, checks[..]);
}

// Font trusted for the CJK golden: DroidSansFallbackFull is a plain TTF with Han
// glyphs; the test is skipped when it is not installed or a sample glyph is absent.
const String VIS_UNICODE_CJK_TTF = "/usr/share/fonts/google-droid-sans-fonts/DroidSansFallbackFull.ttf";

fn String open_unicode_visual(int w, int h, float font_px)
{
  if (!file::exists(VIS_UNICODE_CJK_TTF)) return "";
  char[512] fb;
  sz n = VIS_UNICODE_CJK_TTF.len;
  mem::copy(&fb[0], VIS_UNICODE_CJK_TTF.ptr, n);
  fb[n] = 0;
  return open_real_visual(w, h, font_px, (String)fb[:n + 1]);
}

fn bool unicode_glyphs_available()
{
  if (font_main_id() == 0) return false;
  int cjk = font_source(CUB_FAMILY_DEFAULT, 0, 0x6C49);
  int mark = font_source(CUB_FAMILY_DEFAULT, 0, 0x0301);
  return font_draws(cjk, 0x6C49) && font_draws(cjk, 0x5B57) && font_draws(mark, 0x0301);
}

fn void test_visual_unicode_cjk() @test
{
  String font_name = open_unicode_visual(VISUAL_W, VISUAL_H, VISUAL_FONT_PX);
  if (font_name.len == 0) return;
  defer free(font_name);
  if (!unicode_glyphs_available())
  {
    io::printfn("[visual] unicode_cjk skipped: CJK/combining glyphs not available");
    ui_close();
    return;
  }

  String text =
    "ASCII 汉字 mixed 123\n"
    "汉字 ASCII\n"
    "\t汉字\tASCII\n"
    "a汉b字c\n"
    "宽字符：汉字与 ASCII 并排 0123\n";

  long buf = api_buf_alloc();
  assert(buf > 0);
  defer close_test_view(buf);
  api_buf(buf).insert(0, text);
  long view = cub_view_new(buf);
  assert(view > 0);

  // Select "汉字" (four cells in six bytes); point after 字 so %c is 11.
  long sel_start = find_byte(text, "汉字 mixed");
  long point = sel_start + 6;
  set_view(view, buf, point, sel_start, 1);

  String ml_left = " unicode.c3  [UTF-8]";
  String ml_right = "Ln %l, Col %c   %p ";
  assert(cub_ui_set_mode_line(ml_left.ptr, ml_left.len, ml_right.ptr, ml_right.len) == CUB_OK);
  String echo = "Unicode CJK next to ASCII";
  assert(cub_ui_set_echo(echo.ptr, echo.len, 0) == CUB_OK);
  ui_draw(null);

  ChromeCheck[*] checks = {
    { 10, VISUAL_H - 42, VIS_MODE_BG, "mode line bg" },
    { 10, VISUAL_H - 10, VIS_ECHO_BG, "echo line bg" },
  };
  assert_golden("unicode_cjk", font_name, false, VIS_BG, checks[..]);
}

fn void test_visual_unicode_combining() @test
{
  String font_name = open_unicode_visual(VISUAL_W, VISUAL_H, VISUAL_FONT_PX);
  if (font_name.len == 0) return;
  defer free(font_name);
  if (!unicode_glyphs_available())
  {
    io::printfn("[visual] unicode_combining skipped: combining marks not available");
    ui_close();
    return;
  }

  String text =
    "e\xCC\x81 a\xCC\x88 o\xCC\x82 u\xCC\x88\n"
    "Cafe\xCC\x81 na\xC3\xAFve\n"
    "x\xCC\x81y\xCC\x82z\xCC\x83\n"
    "ASCII e\xCC\x81 next\n";

  long buf = api_buf_alloc();
  assert(buf > 0);
  defer close_test_view(buf);
  api_buf(buf).insert(0, text);
  long view = cub_view_new(buf);
  assert(view > 0);

  // Selection covers "e\u0301 a\u0308" (three cells in seven bytes); cursor stays
  // on the first cluster so its width (one cell for base and mark) is visible.
  set_view(view, buf, 0, 7, 1);

  String ml_left = " combining.txt  [UTF-8]";
  String ml_right = "Ln %l, Col %c   %p ";
  assert(cub_ui_set_mode_line(ml_left.ptr, ml_left.len, ml_right.ptr, ml_right.len) == CUB_OK);
  String echo = "Unicode combining marks over their base";
  assert(cub_ui_set_echo(echo.ptr, echo.len, 0) == CUB_OK);
  ui_draw(null);

  ChromeCheck[*] checks = {
    { 10, VISUAL_H - 42, VIS_MODE_BG, "mode line bg" },
    { 10, VISUAL_H - 10, VIS_ECHO_BG, "echo line bg" },
  };
  assert_golden("unicode_combining", font_name, false, VIS_BG, checks[..]);
}

// Renders `buf` with and without the mark at [mark_pos, mark_pos + mark_len) and
// checks that every differing pixel (the mark's ink) lies inside the base's cells
// on its row, and that the mark does draw something.
fn void check_mark_ink_cells(long buf, long view, sz mark_pos, sz mark_len, int line, int cell_start, int cells, String label)
{
  TextBuf* t = api_buf(buf);
  UiState* u = ui_state();
  CubViewRect rect = u.r.default_rect(&u.cfg);
  UiLayout layout = u.r.view_layout(&u.cfg, &rect, t.line_count(), "");
  int cellw = u.r.cell_adv_px;
  int x_lo = layout.text_x + cell_start * cellw;
  int x_hi = x_lo + cells * cellw;
  int y_lo = layout.text_y + line * u.r.line_h;
  int y_hi = y_lo + u.r.line_h;

  set_view(view, buf, 0);
  ui_draw(null);
  sz npix = (sz)u.r.fb_w * u.r.fb_h;
  char[] before = mem::new_array(char, npix * 4);
  defer free(before);
  mem::copy(before.ptr, u.r.pixels.ptr, npix * 4);

  t.delete(mark_pos, mark_pos + mark_len);
  set_view(view, buf, 0);
  ui_draw(null);

  sz count = 0;
  int minx = u.r.fb_w;
  int maxx = -1;
  int miny = u.r.fb_h;
  int maxy = -1;
  for (int y = 0; y < u.r.fb_h; y++)
  {
    for (int x = 0; x < u.r.fb_w; x++)
    {
      sz o = ((sz)y * u.r.fb_w + x) * 4;
      if (before[o] != u.r.pixels[o] || before[o + 1] != u.r.pixels[o + 1]
        || before[o + 2] != u.r.pixels[o + 2] || before[o + 3] != u.r.pixels[o + 3])
      {
        count += 1;
        if (x < minx) minx = x;
        if (x > maxx) maxx = x;
        if (y < miny) miny = y;
        if (y > maxy) maxy = y;
      }
    }
  }
  assert(count > 0, "%s: the mark drew nothing", label);
  assert(minx >= x_lo && maxx < x_hi, "%s: mark ink x [%d,%d) outside base cells [%d,%d)", label, minx, maxx + 1, x_lo, x_hi);
  assert(miny >= y_lo && maxy < y_hi, "%s: mark ink y [%d,%d) outside its row [%d,%d)", label, miny, maxy + 1, y_lo, y_hi);
}

fn void test_visual_unicode_combining_cells() @test
{
  String font_name = open_unicode_visual(VISUAL_W, VISUAL_H, VISUAL_FONT_PX);
  if (font_name.len == 0) return;
  defer free(font_name);
  if (!unicode_glyphs_available())
  {
    io::printfn("[visual] unicode_combining_cells skipped: glyphs not available");
    ui_close();
    return;
  }

  String[] texts = { "e\xCC\x81xx", "xe\xCC\x81x", "x\xE6\xB1\x89\xCC\x81x" };
  sz[] marks = { 1, 2, 4 };
  int[] cell_starts = { 0, 1, 1 };
  int[] cells = { 1, 1, 2 };
  String[] labels = { "base first column", "base in the middle", "CJK base" };
  foreach (i, text : texts)
  {
    long buf = api_buf_alloc();
    assert(buf > 0);
    api_buf(buf).insert(0, text);
    long view = cub_view_new(buf);
    assert(view > 0);
    check_mark_ink_cells(buf, view, marks[i], 2, 0, cell_starts[i], cells[i], labels[i]);
    assert(cub_view_free(view) == CUB_OK);
    api_buf_release(buf);
  }
  ui_close();
}

fn void test_visual_ruler_and_whitespace() @test
{
  String font_name = open_real_visual(VISUAL_W, VISUAL_H, VISUAL_FONT_PX);
  defer free(font_name);

  String text =
    "fn main() {\n"
    "\tint x = 1;   \n"
    "\t\treturn x + 2;  \n"
    "  spaced words and a line crossing col 32 here\n"
    "}\n";

  long buf = api_buf_alloc();
  assert(buf > 0);
  defer close_test_view(buf);
  api_buf(buf).insert(0, text);
  long view = cub_view_new(buf);
  assert(view > 0);

  set_face(CUB_FACE_WHITESPACE, CUB_FACE_HAS_FG, 0x5c6370);

  CubViewState st = {
    .buf = buf,
    .point = find_byte(text, "return"),
    .fill_column = 32,
    .show_whitespace = CUB_WS_TABS | CUB_WS_TRAILING | CUB_WS_SPACES,
  };
  assert(cub_view_set(view, &st) == CUB_OK);

  String ml_l = " ws.c3";
  String ml_r = "Ln %l, Col %c   (C3 WS) ";
  assert(cub_ui_set_mode_line(ml_l.ptr, ml_l.len, ml_r.ptr, ml_r.len) == CUB_OK);
  String echo = "fill_column=32 whitespace=tabs+trailing+spaces";
  assert(cub_ui_set_echo(echo.ptr, echo.len, 0) == CUB_OK);

  ui_draw(null);
  ChromeCheck[*] checks = {
    { 10, VISUAL_H - 42, VIS_MODE_BG, "mode line bg" },
    { 10, VISUAL_H - 10, VIS_ECHO_BG, "echo line bg" },
  };
  assert_golden("ruler_whitespace", font_name, false, VIS_BG, checks[..]);
}
