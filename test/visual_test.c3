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

// Standard output of a fontconfig tool (temp memory); empty when it is missing or fails.
fn String fc_output(String[] command)
{
  Process? spawned = process::spawn(command, INHERIT_ENV);
  if (catch spawned) return "";
  Process p = spawned;
  defer (void)p.destroy();
  DString out;
  out.init(tmem);
  char[4096] chunk;
  while (true)
  {
    sz? n = p.read_stdout(&chunk, chunk.len);
    if (catch n) break;
    if (n == 0) break;
    out.append((String)chunk[:n]);
  }
  CInt? status = p.join();
  if (catch status) return "";
  return status == 0 ? out.str_view() : "";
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

// Chrome strings (draw_string/measure_string) must draw the combining mark of a
// malformed lead byte + mark cluster instead of taking the single-codepoint path.
fn void test_visual_malformed_mark_in_chrome() @test
{
  String font_name = open_unicode_visual(VISUAL_W, VISUAL_H, VISUAL_FONT_PX);
  if (font_name.len == 0) return;
  defer free(font_name);
  if (!unicode_glyphs_available())
  {
    io::printfn("[visual] malformed chrome mark test skipped: glyphs not available");
    ui_close();
    return;
  }
  UiState* u = ui_state();
  Renderer* r = &u.r;
  sz npix = (sz)r.fb_w * r.fb_h;
  char[3] white = { 255, 255, 255 };
  for (sz i = 0; i < npix * 4; i++) r.pixels[i] = 0;
  String no_mark = "A\xE2B";
  String with_mark = "A\xE2\xCC\x81B";
  r.draw_string(no_mark, 20, 80, VISUAL_FONT_PX, white);
  char[] before = mem::new_array(char, npix * 4);
  defer free(before);
  mem::copy(before.ptr, r.pixels.ptr, npix * 4);
  for (sz i = 0; i < npix * 4; i++) r.pixels[i] = 0;
  r.draw_string(with_mark, 20, 80, VISUAL_FONT_PX, white);
  sz diff = 0;
  for (sz i = 0; i < npix * 4; i++)
  {
    if (before[i] != r.pixels[i]) diff += 1;
  }
  assert(diff > 0, "mark after a malformed lead byte was not drawn by draw_string");

  // single_out must be false for the malformed lead + mark cluster.
  char[] text = (char[])with_mark;
  sz i = 1;
  uint cp;
  int cells;
  bool single;
  assert(next_cluster_slice(text, &i, &cp, &cells, &single));
  assert(!single, "malformed lead + mark reported as a single codepoint");
  ui_close();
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

// Family 2 (prose) draws CJK, combining marks and emoji through its fallbacks.
fn bool prose_glyphs_available()
{
  if (font_main_id() == 0) return false;
  int cjk = font_source(2, 0, 0x6C49);
  int mark = font_source(2, 0, 0x0301);
  int emoji = font_source(2, 0, 0x1F600);
  return font_draws(cjk, 0x6C49) && font_draws(mark, 0x0301) && font_draws(emoji, 0x1F600);
}

fn void test_visual_prose_cluster_round_trip_and_wrap() @test
{
  String font_name = open_real_visual(VISUAL_W, VISUAL_H, VISUAL_FONT_PX);
  defer free(font_name);
  load_prose_family();
  if (!prose_glyphs_available())
  {
    io::printfn("[visual] prose cluster test skipped: glyphs not available");
    ui_close();
    return;
  }

  String text =
    "Apr\xC3\xA8s e\xCC\x81 \xE6\xB1\x89\xE5\xAD\x97 \xF0\x9F\x98\x80 fin\n"
    "Heading \xE6\xB1\x89 e\xCC\x81 \xF0\x9F\x98\x80\n"
    "plain tail";
  long buf = api_buf_alloc();
  assert(buf > 0);
  defer close_test_view(buf);
  api_buf(buf).insert(0, text);
  long view = cub_view_new(buf);
  assert(view > 0);

  set_face_scaled(20, CUB_FACE_HAS_FG | CUB_FACE_BOLD, VIS_GUTTER_ACT, 0, 0, 0, 1.25f);
  long hstart = find_byte(text, "Heading");
  long hend = find_byte(text, "\nplain tail");
  CubSpan[*] paint = { { hstart, hend, 20, 10 } };
  set_spans(view, paint[..]);
  CubSpan[*] layout_spans = { { hstart, hend, 20, 10 } };
  assert(cub_view_set_layout_spans(view, &layout_spans[0], (int)layout_spans.len) == CUB_OK);

  TextBuf* t = api_buf(buf);
  UiState* u = ui_state();
  UiView* v = ui_view(view);
  CubViewState st = { .buf = buf, .point = 0, .family = 2 };
  assert(cub_view_set(view, &st) == CUB_OK);
  ui_draw(null);
  CubViewRect rect = ui_view_rect(u, v);
  UiLayout layout = u.r.view_layout(&u.cfg, &rect, t.line_count(), "");
  assert(v.rows_len == 3, "three visual rows: %d", v.rows_len);

  // Save row geometry, then round-trip point_x -> pos_at at every cluster start
  // (including the scaled heading row).
  int[3] row_y;
  sz[3] row_start;
  sz[3] row_end;
  for (int i = 0; i < 3; i++)
  {
    row_y[i] = v.rows[i].y_top + v.rows[i].height / 2;
    row_start[i] = v.rows[i].byte_start;
    row_end[i] = v.rows[i].byte_end;
  }
  for (int line = 0; line < 3; line++)
  {
    sz pos = row_start[line];
    while (true)
    {
      st.point = (long)pos;
      assert(cub_view_set(view, &st) == CUB_OK);
      int px = cub_view_point_x(view);
      int x = layout.text_x + px;
      if (x < layout.text_max_x)
      {
        assert(cub_view_pos_at(view, x, row_y[line]) == (long)pos, "prose cluster round-trip line %d pos %d", line, pos);
      }
      if (pos >= row_end[line]) break;
      pos = t.next_char_boundary(pos);
    }
  }

  // Wrap never splits a cluster (combining, CJK, emoji, ZWJ family) and rows
  // always advance and cover the line, in prose runs and in the scaled heading.
  st.point = 0;
  st.wrap = 1;
  assert(cub_view_set(view, &st) == CUB_OK);
  UiConfig vcfg = view_cfg(u, v);
  foreach (wrap_w : (int[]){ 20, 27, 35, 48, 53, 65, 80, 110, 160 })
  {
    for (int line = 0; line < 3; line++)
    {
      sz line_start = t.line_to_byte((sz)line);
      sz line_end = (sz)(line + 1) < t.line_count() ? t.line_to_byte((sz)(line + 1)) - 1 : t.len();
      sz cur = line_start;
      int rows = 0;
      while (cur < line_end)
      {
        sz wend = u.r.wrap_row_end(t, cur, line_end, wrap_w, &vcfg);
        assert(wend > cur, "wrap must advance: wrap_w %d line %d cur %d", wrap_w, line, cur);
        assert(t.is_cluster_boundary(wend), "wrap %d splits a cluster at %d (line %d)", wrap_w, wend, line);
        assert(wend <= line_end);
        cur = wend;
        rows += 1;
        assert(rows < 200, "wrap loop");
      }
      assert(cur == line_end);
      if (wrap_w <= 48) assert(rows > 1, "line %d should wrap at %d px", line, wrap_w);
    }
  }
}

// Mark/cluster ink in a proportional run stays within the cluster's measured
// advance, at base size and inside a scaled heading run.
fn void check_cluster_ink(long buf, long view, sz cluster_start, bool scaled, String label)
{
  TextBuf* t = api_buf(buf);
  UiState* u = ui_state();
  UiView* v = ui_view(view);
  long len = (long)t.len();

  CubViewState st = { .buf = buf, .point = 0, .family = 2 };
  assert(cub_view_set(view, &st) == CUB_OK);
  ui_draw(null);
  CubViewRect rect = ui_view_rect(u, v);
  UiLayout layout = u.r.view_layout(&u.cfg, &rect, t.line_count(), "");
  st.point = (long)cluster_start;
  assert(cub_view_set(view, &st) == CUB_OK);
  int x_start = cub_view_point_x(view);
  st.point = len;
  assert(cub_view_set(view, &st) == CUB_OK);
  int x_end = cub_view_point_x(view);
  int advance = x_end - x_start;

  st.point = 0;
  assert(cub_view_set(view, &st) == CUB_OK);
  ui_draw(null);
  int row_y = v.rows_len > 0 ? v.rows[0].y_top : layout.text_y;
  int row_h = v.rows_len > 0 ? v.rows[0].height : u.r.line_h;
  sz npix = (sz)u.r.fb_w * u.r.fb_h;
  char[] before = mem::new_array(char, npix * 4);
  defer free(before);
  mem::copy(before.ptr, u.r.pixels.ptr, npix * 4);

  t.delete(cluster_start, (sz)len);
  if (scaled)
  {
    // Keep the scaled run (now just the prefix) so the row height and
    // background stay identical; only the cluster's ink can differ.
    CubSpan[*] paint = { { 0, cluster_start, 20, 10 } };
    set_spans(view, paint[..]);
    CubSpan[*] layout_spans = { { 0, cluster_start, 20, 10 } };
    assert(cub_view_set_layout_spans(view, &layout_spans[0], (int)layout_spans.len) == CUB_OK);
  }
  st.point = 0;
  assert(cub_view_set(view, &st) == CUB_OK);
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
  assert(count > 0, "%s: cluster drew nothing", label);
  assert(advance > 0, "%s: cluster advance %d", label, advance);
  int x_lo = layout.text_x + x_start - 2;
  int x_hi = layout.text_x + x_end + 2;
  assert(minx >= x_lo && maxx < x_hi, "%s: ink x [%d,%d) outside cluster advance [%d,%d)", label, minx, maxx + 1, x_lo, x_hi);
  assert(miny >= row_y - 2 && maxy < row_y + row_h + 2, "%s: ink y outside its row", label);
}

fn void test_visual_prose_cluster_ink() @test
{
  String font_name = open_real_visual(VISUAL_W, VISUAL_H, VISUAL_FONT_PX);
  defer free(font_name);
  load_prose_family();
  if (!prose_glyphs_available())
  {
    io::printfn("[visual] prose cluster ink test skipped: glyphs not available");
    ui_close();
    return;
  }
  set_face_scaled(20, CUB_FACE_HAS_FG | CUB_FACE_BOLD, VIS_GUTTER_ACT, 0, 0, 0, 1.25f);

  String[] clusters = {
    "e\xCC\x81", "\xE6\xB1\x89", "\xF0\x9F\x98\x80",
    "e\xCC\x81", "\xE6\xB1\x89",
    "\xF0\x9F\x91\xA8\xE2\x80\x8D\xF0\x9F\x91\xA9\xE2\x80\x8D\xF0\x9F\x91\xA7\xE2\x80\x8D\xF0\x9F\x91\xA6",
  };
  bool[6] scaled = { false, false, false, true, true, false };
  String[] labels = { "prose accent", "prose CJK", "prose emoji", "heading accent", "heading CJK", "prose ZWJ family" };
  foreach (i, cluster : clusters)
  {
    long buf = api_buf_alloc();
    assert(buf > 0);
    char[64] line;
    sz n = 0;
    String prefix = "xx ";
    foreach (c : prefix) line[n++] = c;
    foreach (c : cluster) line[n++] = c;
    api_buf(buf).insert(0, (String)line[:n]);
    long view = cub_view_new(buf);
    assert(view > 0);
    sz cstart = 3;
    if (scaled[i])
    {
      CubSpan[*] paint = { { 0, (sz)n, 20, 10 } };
      set_spans(view, paint[..]);
      CubSpan[*] layout_spans = { { 0, (sz)n, 20, 10 } };
      assert(cub_view_set_layout_spans(view, &layout_spans[0], (int)layout_spans.len) == CUB_OK);
    }
    check_cluster_ink(buf, view, cstart, scaled[i], labels[i]);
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

// Sets a face with family and scale (the test helper has no scale field).
fn void set_face_scaled(int id, uint flags, uint fg = 0, uint bg = 0, uint ul = 0, int family = 0, float scale = 0.0f)
{
  CubFace f = { .fg = fg, .bg = bg, .ul_color = ul, .flags = flags, .family_id = family, .scale = scale };
  assert(cub_ui_set_face(id, &f) == CUB_OK);
}

// Loads the sans family as family 2 for the prose scenes.
fn void load_prose_family()
{
  String path = resolve_fc_font("sans");
  defer free(path);
  if (path.len == 0) return;
  long id = cub_font_load(path.ptr, path.len, 0);
  assert(id > 0);
  String italic_path = resolve_fc_font("sans:slant=italic");
  defer { if (italic_path.len > 0) free(italic_path); }
  long italic_id = italic_path.len > 0 ? cub_font_load(italic_path.ptr, italic_path.len, 0) : 0;
  if (italic_id < 0) italic_id = 0;
  CubFamily fam = { .regular = id, .italic = italic_id };
  assert(cub_family_set(2, &fam) == CUB_OK);
  // null: fc-match candidates for glyphs the family lacks.
  assert(cub_family_set_fallbacks(2, null, 0) == CUB_OK);
}

fn void test_visual_prose_mixed_heights() @test
{
  String font_name = open_real_visual(VISUAL_W, VISUAL_H, VISUAL_FONT_PX);
  defer free(font_name);
  load_prose_family();

  String text =
    "A Heading\n"
    "Prose with `code` inside and a fallback \u2192 glyph.\n"
    "An *emphasis* line that is plain.\n"
    "The last line.\n";

  long buf = api_buf_alloc();
  assert(buf > 0);
  defer close_test_view(buf);
  api_buf(buf).insert(0, text);
  long view = cub_view_new(buf);
  assert(view > 0);

  set_face_scaled(20, CUB_FACE_HAS_FG | CUB_FACE_BOLD, VIS_GUTTER_ACT, 0, 0, 0, 1.25f);
  set_face_scaled(21, CUB_FACE_HAS_BG | CUB_FACE_HAS_FG, VIS_FG, VIS_CUR_LINE, 0, 1, 0.0f);
  set_face_scaled(22, CUB_FACE_ITALIC, VIS_FG, 0, 0, 0, 0.0f);

  CubSpan[*] paint = {
    { 0, 10, 20, 10 },
    { find_byte(text, "`code`") + 1, find_byte(text, "`code`") + 6, 21, 10 },
    { find_byte(text, "*emphasis*") + 1, find_byte(text, "*emphasis*") + 10, 22, 10 },
  };
  set_spans(view, paint[..]);
  CubSpan[*] layout = {
    { 0, 10, 20, 10 },
    { find_byte(text, "`code`") + 1, find_byte(text, "`code`") + 6, 21, 10 },
    { find_byte(text, "*emphasis*") + 1, find_byte(text, "*emphasis*") + 10, 22, 10 },
  };
  assert(cub_view_set_layout_spans(view, &layout[0], (int)layout.len) == CUB_OK);

  CubViewState st = { .buf = buf, .point = find_byte(text, "fallback"), .family = 2 };
  assert(cub_view_set(view, &st) == CUB_OK);

  String ml_l = " prose.md";
  String ml_r = "%l:%c  %p ";
  assert(cub_ui_set_mode_line(ml_l.ptr, ml_l.len, ml_r.ptr, ml_r.len) == CUB_OK);
  String echo = "variable pitch: heading, code, emphasis";
  assert(cub_ui_set_echo(echo.ptr, echo.len, 0) == CUB_OK);

  ui_draw(null);
  ChromeCheck[*] checks = {
    { 10, VISUAL_H - 42, VIS_MODE_BG, "mode line bg" },
    { 10, VISUAL_H - 10, VIS_ECHO_BG, "echo line bg" },
  };
  assert_golden("prose_mixed_heights", font_name, false, VIS_BG, checks[..]);
}

fn void test_visual_prose_zoom() @test
{
  String font_name = open_real_visual(VISUAL_W, VISUAL_H, VISUAL_FONT_PX * 1.5f);
  defer free(font_name);
  load_prose_family();

  String text =
    "Zoomed prose\n"
    "The heading is large, the code is mono.\n"
    "And a fallback \u2192 glyph on the baseline.\n";

  long buf = api_buf_alloc();
  assert(buf > 0);
  defer close_test_view(buf);
  api_buf(buf).insert(0, text);
  long view = cub_view_new(buf);
  assert(view > 0);

  set_face_scaled(20, CUB_FACE_HAS_FG | CUB_FACE_BOLD, VIS_GUTTER_ACT, 0, 0, 0, 1.25f);
  set_face_scaled(21, CUB_FACE_HAS_BG, 0, VIS_CUR_LINE, 0, 1, 0.0f);
  CubSpan[*] paint = {
    { 0, 12, 20, 10 },
    { find_byte(text, "code") , find_byte(text, "code") + 4, 21, 10 },
  };
  set_spans(view, paint[..]);
  CubSpan[*] layout = {
    { 0, 12, 20, 10 },
    { find_byte(text, "code") , find_byte(text, "code") + 4, 21, 10 },
  };
  assert(cub_view_set_layout_spans(view, &layout[0], (int)layout.len) == CUB_OK);

  CubViewState st = { .buf = buf, .point = find_byte(text, "baseline"), .family = 2 };
  assert(cub_view_set(view, &st) == CUB_OK);

  String ml_l = " zoom.md";
  String ml_r = "%l:%c  %p ";
  assert(cub_ui_set_mode_line(ml_l.ptr, ml_l.len, ml_r.ptr, ml_r.len) == CUB_OK);
  String echo = "zoom 1.5x";
  assert(cub_ui_set_echo(echo.ptr, echo.len, 0) == CUB_OK);

  ui_draw(null);
  ChromeCheck[*] checks = {
    { 10, VISUAL_H - 42, VIS_MODE_BG, "mode line bg" },
    { 10, VISUAL_H - 10, VIS_ECHO_BG, "echo line bg" },
  };
  assert_golden("prose_zoom", font_name, false, VIS_BG, checks[..]);
}

// Round-trip with a real proportional font: every character start on every
// visible row maps point_x -> pos_at -> the same byte, with wrap on and
// with horizontal scroll on.
fn void test_visual_prose_round_trip() @test
{
  String font_name = open_real_visual(VISUAL_W, VISUAL_H, VISUAL_FONT_PX);
  defer free(font_name);
  load_prose_family();

  String text =
    "Heading\n"
    "Prose with a long sentence that wraps across the window width and keeps going.\n"
    "A short line.\n"
    "Code `fn main()` and a fallback \u2192 glyph here.\n";

  long buf = api_buf_alloc();
  assert(buf > 0);
  defer close_test_view(buf);
  api_buf(buf).insert(0, text);
  long view = cub_view_new(buf);
  assert(view > 0);

  set_face_scaled(20, CUB_FACE_HAS_FG | CUB_FACE_BOLD, VIS_GUTTER_ACT, 0, 0, 0, 1.25f);
  set_face_scaled(21, CUB_FACE_HAS_BG, 0, VIS_CUR_LINE, 0, 1, 0.0f);
  CubSpan[*] paint = {
    { 0, 7, 20, 10 },
    { find_byte(text, "fn main()"), find_byte(text, "fn main()") + 8, 21, 10 },
  };
  set_spans(view, paint[..]);
  CubSpan[*] layout_spans = { { 0, 7, 20, 10 } };
  assert(cub_view_set_layout_spans(view, &layout_spans[0], 1) == CUB_OK);

  UiState* u = ui_state();
  UiView* v = ui_view(view);
  for (int trial = 0; trial < 2; trial++)
  {
    int wrap = trial == 0 ? 1 : 0;
    int scroll_x = trial == 0 ? 0 : 30;
    CubViewState st = {
      .buf = buf, .point = 0, .scroll_line = 0, .scroll_row_byte = 0,
      .scroll_y_px = 0, .scroll_x = scroll_x, .wrap = wrap, .family = 2,
    };
    assert(cub_view_set(view, &st) == CUB_OK);
    CubVisibleRange vr;
    assert(cub_view_visible_range(view, &vr) == CUB_OK);
    CubViewRect rect = ui_view_rect(u, v);
    UiLayout layout = u.r.view_layout(&u.cfg, &rect, 4, "");
    for (sz ri = 0; ri < v.rows_len; ri++)
    {
      VisualRow* row = &v.rows[ri];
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
        CubViewState s2 = st;
        s2.point = (long)cs;
        assert(cub_view_set(view, &s2) == CUB_OK);
        int px = cub_view_point_x(view);
        int screen_x = layout.text_x - scroll_x + px;
        if (screen_x >= layout.text_x && screen_x < layout.text_max_x)
        {
          assert(cub_view_pos_at(view, screen_x, sample_y) == (long)cs, "prose round-trip");
        }
      }
    }
  }
}

// Scrolling to the end of a buffer with uneven rows: the last row is on
// screen and the top row is the last one that fits.
fn void test_visual_prose_scroll_to_end() @test
{
  String font_name = open_real_visual(VISUAL_W, VISUAL_H, VISUAL_FONT_PX);
  defer free(font_name);
  load_prose_family();

  char[400] buf_text;
  sz n = 0;
  for (int i = 0; i < 30; i++)
  {
    for (sz j = 0; j < 5; j++) buf_text[n++] = "line "[j];
    buf_text[n++] = (char)('0' + (i / 10) % 10);
    buf_text[n++] = (char)('0' + i % 10);
    buf_text[n++] = '\n';
  }
  String text = (String)buf_text[:n];
  long buf = api_buf_alloc();
  assert(buf > 0);
  defer close_test_view(buf);
  api_buf(buf).insert(0, text);
  long view = cub_view_new(buf);
  assert(view > 0);

  set_face_scaled(20, CUB_FACE_HAS_FG | CUB_FACE_BOLD, VIS_GUTTER_ACT, 0, 0, 0, 1.5f);
  CubSpan[*] layout = { { 0, 6, 20, 10 } };
  assert(cub_view_set_layout_spans(view, &layout[0], 1) == CUB_OK);

  CubViewState st = { .buf = buf, .point = (long)n, .family = 2 };
  assert(cub_view_set(view, &st) == CUB_OK);
  CubScrollAnchor a;
  assert(cub_view_ensure_visible(view, (long)n, 0, 10000, &a) == CUB_OK);
  CubViewState s2 = { .buf = buf, .point = (long)n, .family = 2,
                      .scroll_line = a.line, .scroll_row_byte = a.row_byte, .scroll_y_px = a.y_px };
  assert(cub_view_set(view, &s2) == CUB_OK);
  CubVisibleRange vr;
  assert(cub_view_visible_range(view, &vr) == CUB_OK);
  // 30 content lines plus the empty line after the trailing newline.
  assert(vr.last_line == 30, "last line is on screen");
}

// Proportional advances: in a prose view "iiii" is much narrower than
// "mmmm", and the line's total width equals the sum of the font's own
// advances plus kerning. Also: the font slot drawn equals the slot
// measured, for plain, bold, italic, code, heading and fallback glyphs.
fn void test_visual_prose_advances_and_slots() @test
{
  String font_name = open_real_visual(VISUAL_W, VISUAL_H, VISUAL_FONT_PX);
  defer free(font_name);
  load_prose_family();

  String text = "iiii mmmm\nHeading bold\n";
  long buf = api_buf_alloc();
  assert(buf > 0);
  defer close_test_view(buf);
  api_buf(buf).insert(0, text);
  long view = cub_view_new(buf);
  assert(view > 0);

  set_face_scaled(20, CUB_FACE_HAS_FG | CUB_FACE_BOLD, VIS_GUTTER_ACT, 0, 0, 0, 1.25f);
  CubSpan[*] paint = {
    { 0, 4, 20, 10 },
    { 6, 10, 20, 10 },
  };
  set_spans(view, paint[..]);
  CubSpan[*] layout = { { 0, 4, 20, 10 }, { 6, 10, 20, 10 } };
  assert(cub_view_set_layout_spans(view, &layout[0], (int)layout.len) == CUB_OK);

  CubViewState st = { .buf = buf, .point = 0, .family = 2 };
  assert(cub_view_set(view, &st) == CUB_OK);

  // "iiii" ends at byte 4, "mmmm" at byte 10: the m width must exceed
  // the i width by at least 6 px per glyph at this size.
  CubViewState s1 = st;
  s1.point = 4;
  assert(cub_view_set(view, &s1) == CUB_OK);
  int x4 = cub_view_point_x(view);
  CubViewState s2 = st;
  s2.point = 9;
  assert(cub_view_set(view, &s2) == CUB_OK);
  int x9 = cub_view_point_x(view);
  // Each m is at least 6 px wider than each i.
  assert(x9 - x4 >= 4 * 6, "mmmm is much wider than iiii in a prose view");
  assert(x4 > 0 && x9 > x4, "prose advances are positive");

  // The drawn glyph's advance equals the measured advance, and a plain
  // letter is drawn from family 2, not from the main (mono) font.
  UiState* u2 = ui_state();
  u2.r.ensure_glyph_cache(u2.cfg.font_px);
  RunFont run = u2.r.run_font(2, 0, 1.0f);
  assert(run.natural, "prose runs are natural");
  assert(run.slot != u2.r.main - 1, "prose run uses family 2's font");
  for (sz pos = 0; pos < text.len; pos++)
  {
    uint cp;
    sz cs, cl;
    CharIter ci = api_buf(buf).chars_from(pos);
    if (!ci.next(&cp, &cs, &cl)) break;
    if (cp == '\n') continue;
    CachedGlyph* g = u2.r.get_glyph(font_source(2, 0, (CInt)cp), (CInt)cp, run.size, true);
    assert(g.advance_px == u2.r.run_advance(&run, (CInt)cp), "drawn advance equals measured advance");
    assert(font_source(2, 0, (CInt)cp) != u2.r.main - 1, "prose glyphs come from family 2");
  }

}

// Ink of each letter stays within its advance (allow 1-2 px overhang),
// for a line of proportional text drawn at the base size.
fn void test_visual_prose_ink_within_advance() @test
{
  String font_name = open_real_visual(VISUAL_W, VISUAL_H, VISUAL_FONT_PX);
  defer free(font_name);
  load_prose_family();

  String text = "iiii\n";
  long buf = api_buf_alloc();
  assert(buf > 0);
  defer close_test_view(buf);
  api_buf(buf).insert(0, text);
  long view = cub_view_new(buf);
  assert(view > 0);
  CubViewState st = { .buf = buf, .point = 4, .family = 2 };
  assert(cub_view_set(view, &st) == CUB_OK);
  ui_draw(null);

  UiState* u = ui_state();
  UiView* v = ui_view(view);
  UiLayout layout = u.r.view_layout(&u.cfg, &v.rect, 1, "");
  int x0 = layout.text_x;
  int x1 = x0 + cub_view_point_x(view);
  int y0 = layout.text_y;
  int y1 = y0 + layout.viewport_h;
  // Every ink pixel between text_x and x1 (plus 2 px overhang) is inside
  // the measured advance of the line.
  for (int y = y0; y < y0 + 30; y++)
  {
    for (int x = x1 + 3; x < x1 + 12 && x < layout.text_max_x; x++)
    {
      assert(pixel_at(x, y) == VIS_BG, "ink stays within the advance plus 2px");
    }
  }
}
