module cub;
import std;

// Fixed metrics used when no glyphs are drawn (headless mode).
const int HEADLESS_CHAR_W = 10;
const int HEADLESS_LINE_H = 20;

// Glyph blending in linear light: sRGB byte -> 12-bit linear intensity and back.
const uint LINEAR_MAX = 4095;
ushort[256] g_to_linear;
char[LINEAR_MAX + 1] g_to_srgb;

fn void init_gamma_tables() @init
{
  for (uint i = 0; i < 256; i++)
  {
    double s = (double)i / 255.0;
    double l = s <= 0.04045 ? s / 12.92 : math::pow((s + 0.055) / 1.055, 2.4);
    g_to_linear[i] = (ushort)(l * (double)LINEAR_MAX + 0.5);
  }
  for (uint i = 0; i <= LINEAR_MAX; i++)
  {
    double l = (double)i / (double)LINEAR_MAX;
    double s = l <= 0.0031308 ? l * 12.92 : 1.055 * math::pow(l, 1.0 / 2.4) - 0.055;
    g_to_srgb[i] = (char)(s * 255.0 + 0.5);
  }
}

// Glyph edges meet few different colors underneath, so blends are memoised per
// foreground: almost every edge pixel is one table lookup. Pixels are BGRA words
// with alpha 255, so a zeroed tag matches none.
struct BlendMemo
{
  ulong key;       // foreground word and blend mode
  uint[256] under; // by coverage: the pixel underneath the cached result
  uint[256] over;
}

BlendMemo[8] g_blend_memo;

fn BlendMemo* blend_memo(uint fg, bool raw)
{
  ulong key = (ulong)fg | (raw ? (ulong)1 << 32 : 0);
  BlendMemo* memo = &g_blend_memo[(fg ^ (fg >> 7) ^ (fg >> 17)) & 7];
  if (memo.key != key)
  {
    memo.key = key;
    memo.under = {};
  }
  return memo;
}

// `fg` over `under` with coverage `alpha`, on linear light unless `raw`.
fn uint blend_pixel(uint fg, uint under, uint alpha, bool raw)
{
  uint inv = 255 - alpha;
  uint result = 0xFF000000;
  for (uint shift = 0; shift < 24; shift += 8)
  {
    uint f = (fg >> shift) & 255;
    uint u = (under >> shift) & 255;
    uint c = raw ? (f * alpha + u * inv) / 255 : (uint)g_to_srgb[((uint)g_to_linear[f] * alpha + (uint)g_to_linear[u] * inv) / 255];
    result |= c << shift;
  }
  return result;
}

// C0 controls other than tab, newline and '\r', and DEL, are shown as "^X".
fn bool is_control(uint cp) @inline => (cp < 0x20 && cp != '\t' && cp != '\n' && cp != '\r') || cp == 0x7F;

// The X of "^X": '@'..'_' for 0x00..0x1F, '?' for DEL.
fn CInt control_letter(uint cp) @inline => (CInt)(cp ^ 0x40);

// BGRA8 software renderer. Draws into an owned framebuffer; `surf` is the optional
// window surface over it. Metrics and the cells of the layout come from the main
// font (the default family's regular one). Without it (or in headless mode) text
// takes fixed metrics and no glyphs are drawn, only backgrounds.
struct Renderer
{
  int fb_w;
  int fb_h;
  char[] pixels;
  GfxSurface* surf;

  bool headless;
  bool unfocused;   // the window lacks focus: the cursor is drawn hollow
  bool raw_blend;   // blend glyphs on sRGB values (ui.gamma_correct off)
  int line_spacing; // extra pixels below every line, part of line_h

  float cached_px; // 0 = metrics invalid
  long main_id;    // the main font the metrics come from; 0 = none
  int main;        // its slot + 1; 0 = none
  float scale;
  float display_scale; // physical pixels per logical pixel of the framebuffer
  int logical_w;       // window size in logical units the framebuffer was made for
  int logical_h;
  float em_px;     // em size of the main font, matched by other fonts
  int ascent_px;
  int line_h;
  int space_adv_px;
  // Base metrics of the main font at the cached pixel size, kept untruncated
  // so a scaled run scales them exactly. The int fields above are their
  // truncations, for the chrome (mode line, gutter, prompt) and the fast path.
  CInt base_ascent;
  CInt base_descent;
  CInt base_line_gap;
  CInt base_space_adv;
  CInt base_space_lsb;
  int cell_adv_px; // one display cell at base size: the main font's advance for '0'
}

// Replaces the framebuffer. With a window, also creates the blit surface over it.
// On failure the current framebuffer and surface are kept.
fn void? Renderer.alloc_fb(&self, int w, int h, GfxWindow* win = null)
{
  char[] pixels = alloc::new_array_try(mem, char, (sz)w * h * 4)!;
  GfxSurface* surf = null;
  if (win != null)
  {
    GfxSurface*? s = gfx::create_surface(pixels.ptr, w, h, BGRA8, win);
    if (catch err = s)
    {
      free(pixels);
      return err~;
    }
    surf = s;
  }
  self.free_fb();
  self.surf = surf;
  self.pixels = pixels;
  self.fb_w = w;
  self.fb_h = h;
}

fn void Renderer.free_fb(&self)
{
  if (self.surf != null) self.surf.destroy();
  if (self.pixels.len > 0) free(self.pixels);
  self.surf = null;
  self.pixels = {};
  self.fb_w = 0;
  self.fb_h = 0;
}

fn void Renderer.free(&self)
{
  self.free_fb();
  *self = {};
}

fn void Renderer.set_line_spacing(&self, int spacing)
{
  // Invalid metrics (cached_px 0) recompute line_h anyway.
  self.line_h += spacing - self.line_spacing;
  self.line_spacing = spacing;
}

// Syncs the framebuffer with the window's logical size and display_scale. Returns true
// when the framebuffer size or the scale changed (Lua gets a RESIZE event).
fn bool Renderer.sync_size(&self, GfxWindow* win)
{
  GfxPoint cur = win.get_size();
  if (cur.x <= 0 || cur.y <= 0) return false;
  float ds = g_display_scale;
  // Wayland surface coordinates are logical and the buffer is physical; X11 window
  // pixels are already device pixels (Xft.dpi only scales text and pixel constants).
  int tw = on_wayland() ? scale_px(cur.x, ds) : cur.x;
  int th = on_wayland() ? scale_px(cur.y, ds) : cur.y;
  bool scale_changed = ds != self.display_scale;
  bool fb_changed = tw != self.fb_w || th != self.fb_h;
  bool logical_changed = cur.x != self.logical_w || cur.y != self.logical_h;
  if (!scale_changed && !fb_changed && !logical_changed) return false;
  if (fb_changed)
  {
    // On failure keep drawing into the old framebuffer; the size check retries next frame.
    if (catch self.alloc_fb(tw, th, win)) return false;
  }
  self.display_scale = ds;
  self.logical_w = cur.x;
  self.logical_h = cur.y;
  platform_surface_sized(win);
  return fb_changed || scale_changed;
}

fn bool Renderer.use_font(&self) @inline => self.main != 0 && !self.headless;

fn void Renderer.invalidate_metrics(&self)
{
  self.cached_px = 0.0f;
}

// Recomputes metrics when the pixel size or the main font changed.
fn void Renderer.ensure_glyph_cache(&self, float pixel_size)
{
  long main = font_main_id();
  if (self.cached_px == pixel_size && self.main_id == main) return;

  self.cached_px = pixel_size;
  self.main_id = main;
  self.main = main == 0 ? 0 : font_slot(main) + 1;

  if (self.headless)
  {
    self.scale = 0.0f;
    self.line_h = HEADLESS_LINE_H + self.line_spacing;
    self.ascent_px = HEADLESS_LINE_H * 4 / 5;
    self.space_adv_px = HEADLESS_CHAR_W;
    self.base_ascent = HEADLESS_LINE_H * 4 / 5;
    self.base_descent = HEADLESS_LINE_H / 5;
    self.base_line_gap = 0;
    self.base_space_adv = HEADLESS_CHAR_W;
    self.base_space_lsb = 0;
    self.cell_adv_px = HEADLESS_CHAR_W;
    return;
  }
  if (self.main == 0)
  {
    self.scale = 0.0f;
    int h = pixel_size >= 1.0f ? (int)pixel_size : 1;
    self.line_h = h + self.line_spacing;
    self.ascent_px = h * 4 / 5;
    self.space_adv_px = pixel_size >= 2.0f ? (int)(pixel_size / 2.0f) : 1;
    self.base_ascent = h * 4 / 5;
    self.base_descent = h / 5;
    self.base_line_gap = 0;
    self.base_space_adv = self.space_adv_px;
    self.base_space_lsb = 0;
    self.cell_adv_px = self.space_adv_px;
    return;
  }

  StbttFontInfo* info = &g_fonts[self.main - 1].font.info;
  self.scale = stbtt_scale_for_pixel_height(info, pixel_size);
  self.em_px = self.scale / stbtt_scale_for_mapping_em_to_pixels(info, 1.0f);

  CInt ascent, descent, line_gap;
  stbtt_get_font_vmetrics(info, &ascent, &descent, &line_gap);
  self.base_ascent = ascent;
  self.base_descent = descent;
  self.base_line_gap = line_gap;
  self.ascent_px = (int)((float)ascent * self.scale);
  int font_h = (int)((float)(ascent - descent + line_gap) * self.scale);

  CInt space_adv, space_lsb;
  stbtt_get_codepoint_hmetrics(info, ' ', &space_adv, &space_lsb);
  self.base_space_adv = space_adv;
  self.base_space_lsb = space_lsb;
  self.space_adv_px = (int)((float)space_adv * self.scale);
  CInt cell_adv, cell_lsb;
  stbtt_get_codepoint_hmetrics(info, '0', &cell_adv, &cell_lsb);
  self.cell_adv_px = (int)((float)cell_adv * self.scale);
  if (self.ascent_px < 1) self.ascent_px = 1;
  if (font_h < 1) font_h = 1;
  self.line_h = font_h + self.line_spacing;
  if (self.space_adv_px < 1) self.space_adv_px = 1;
  if (self.cell_adv_px < 1) self.cell_adv_px = 1;
}

fn CInt clamp_cp(CInt cp) @inline => cp < 0 || cp > (CInt)MAX_CODEPOINT ? (CInt)REPLACEMENT_CHAR : cp;

// The cached glyph of cp from the font in `slot` at `size` pixels (the base size
// times the run's scale). The advance is the main font's cell, rounded to the
// nearest pixel, unless `natural`, where it is the font's own advance at `size`.
// Any other font is rasterised at the main font's em size times the size ratio,
// narrowed into the cell when wider and centred when narrower, on the shared
// baseline.
fn CachedGlyph* Renderer.get_glyph(&self, int slot, CInt cp, float size, bool natural)
{
  CachedGlyph* g = g_fonts[slot].glyph(size, cp, natural);
  if (g.loaded) return g;

  StbttFontInfo* info = &g_fonts[slot].font.info;
  // The main font's scale at `size` pixels: exactly self.scale at the base
  // size, so base-size cells and glyph boxes are bit-identical to before.
  // Cell advances always come from the main font at this scale; other
  // fonts rasterise at the main font's em size, scaled by the run's ratio.
  float ratio = self.cached_px > 0.0f ? size / self.cached_px : 1.0f;
  float main_scale = self.scale * ratio;
  float scale_y = slot == self.main - 1 ? main_scale
    : stbtt_scale_for_mapping_em_to_pixels(info, self.em_px * ratio);
  int cells = cp >= 0 ? gb_width(gb_props((uint)cp)) : 1;
  int target;
  CInt advance, lsb;
  if (natural)
  {
    stbtt_get_codepoint_hmetrics(info, cp, &advance, &lsb);
    target = (int)((float)advance * scale_y + 0.5f);
  }
  else
  {
    stbtt_get_codepoint_hmetrics(&g_fonts[self.main - 1].font.info, cp, &advance, &lsb);
    // Base-size cells truncate, as they always did; scaled advances round,
    // so a scaled run is not cramped by truncation.
    float roundf = size != self.cached_px ? 0.5f : 0.0f;
    target = (int)((float)advance * main_scale + roundf);
    if (cells == 2)
    {
      CInt c0, l0;
      stbtt_get_codepoint_hmetrics(&g_fonts[self.main - 1].font.info, '0', &c0, &l0);
      target = 2 * (int)((float)c0 * main_scale + roundf);
    }
    else if (cells == 0)
    {
      target = 0;
    }
    else if (target <= 0)
    {
      CInt c0, l0;
      stbtt_get_codepoint_hmetrics(&g_fonts[self.main - 1].font.info, '0', &c0, &l0);
      target = (int)((float)c0 * main_scale + roundf);
    }
  }
  g.advance_px = target;
  g.loaded = true;
  float scale_x = scale_y;
  int shift = 0;
  // Zero-width marks keep the font's own shape at its own origin; a nonzero
  // cell target may narrow or centre a glyph into its cells.
  if (!natural && cells != 0 && (slot != self.main - 1 || cells != 1))
  {
    CInt own, own_lsb;
    stbtt_get_codepoint_hmetrics(info, cp, &own, &own_lsb);
    int width = (int)((float)own * scale_y);
    if (width > target + 1 && target > 0 && own > 0)
    {
      scale_x = (float)target / (float)own;
    }
    else if (width < target - 1)
    {
      shift = (target - width) / 2;
    }
  }

  CInt x0, y0, x1, y1;
  stbtt_get_codepoint_bitmap_box(info, cp, scale_x, scale_y, &x0, &y0, &x1, &y1);

  int bw = x1 - x0;
  int bh = y1 - y0;
  g.x0 = x0 + shift;
  g.y0 = y0;
  g.w = bw;
  g.h = bh;

  if (bw > 0 && bh > 0)
  {
    g.bitmap = mem::new_array(char, (sz)bw * bh);
    stbtt_make_codepoint_bitmap(info, g.bitmap.ptr, bw, bh, bw, scale_x, scale_y, cp);
  }
  return g;
}

// The font that draws a run: family + style, at base size times scale.
// `natural` is false for the main font's cell (default family, or any family
// in a monospace view); a natural run takes its own advances.
struct RunFont
{
  int family;   // 0 = default family
  uint style;   // FONT_BOLD | FONT_ITALIC
  float scale;  // 1.0 = base size
  int slot;     // resolved font slot, or -1
  float size;   // cached_px * scale
  float scale_px; // the size's stb scale, for kerning
  bool natural;
  bool headless; // no fonts: fixed advances
  int ascent;    // pixels at this size
  int height;    // line height at this size, before line_spacing
}

// The ascent, descent and line gap of a font in font units (descent is
// negative), scaled by `scale_px`. The one place run metrics come from:
// every branch of run_font goes through it, so a sign cannot differ
// between copies.
fn void scaled_vmetrics(StbttFontInfo* info, float scale_px, int* ascent, int* height)
{
  CInt a, d, gap;
  stbtt_get_font_vmetrics(info, &a, &d, &gap);
  *ascent = (int)((float)a * scale_px);
  *height = (int)((float)(a - d + gap) * scale_px);
}

// Metrics of a run's font at its scaled size, or the base font's when the
// family is not loaded (headless). Ascent and height are the font's own;
// the ascent is the baseline, the height the line height before line_spacing.
fn RunFont Renderer.run_font(&self, int family, uint style, float scale)
{
  float size = self.cached_px * scale;
  if (!self.use_font())
  {
    // Headless / no font: the fixed metrics, scaled by the run's scale.
    // At scale 1.0 this is exactly ascent_px / line_h.
    if (scale == 1.0f)
    {
      return {
        .family = family, .style = style, .scale = scale, .slot = -1,
        .size = size, .scale_px = 0.0f, .natural = false, .headless = true,
        .ascent = self.ascent_px, .height = self.line_h,
      };
    }
    int h = self.cached_px > 0.0f ? (int)((float)self.line_h * scale) : self.line_h;
    if (h < 1) h = 1;
    return {
      .family = family, .style = style, .scale = scale, .slot = -1,
      .size = size, .scale_px = 0.0f, .natural = false, .headless = true,
      .ascent = (int)((float)self.ascent_px * scale) + ((int)((float)self.ascent_px * scale) < 1 ? 1 : 0),
      .height = h,
    };
  }
  if (family == CUB_FAMILY_DEFAULT || family <= 0 || family >= MAX_FAMILIES || g_families[family].fonts[0] == 0)
  {
    if (scale == 1.0f)
    {
      return {
        .family = family, .style = style, .scale = scale, .slot = self.main - 1,
        .size = size, .scale_px = self.scale, .natural = false, .headless = false,
        .ascent = self.ascent_px, .height = self.line_h,
      };
    }
    int ascent, height;
    scaled_vmetrics(&g_fonts[self.main - 1].font.info, self.scale * scale, &ascent, &height);
    if (ascent < 1) ascent = 1;
    if (height < 1) height = 1;
    return {
      .family = family, .style = style, .scale = scale, .slot = self.main - 1,
      .size = size, .scale_px = self.scale * scale, .natural = false, .headless = false,
      .ascent = ascent,
      .height = height + self.line_spacing,
    };
  }
  int slot = font_source(family, style, 32);
  StbttFontInfo* info = &g_fonts[slot].font.info;
  float scale_px = stbtt_scale_for_mapping_em_to_pixels(info, self.em_px * scale);
  int ascent, height;
  scaled_vmetrics(info, scale_px, &ascent, &height);
  if (ascent < 1) ascent = 1;
  if (height < 1) height = 1;
  return {
    .family = family, .style = style, .scale = scale, .slot = slot,
    .size = size, .scale_px = scale_px, .natural = true, .headless = false,
    .ascent = ascent,
    .height = height + self.line_spacing,
  };
}

// Metrics of the view's base family at the base size: the row height for a
// row with no layout span. In a monospace view that is line_h and ascent_px.
fn void Renderer.base_metrics(&self, int family, int* ascent, int* height)
{
  if (self.use_font() && family != CUB_FAMILY_DEFAULT && g_families[family].fonts[0] != 0)
  {
    RunFont run = self.run_font(family, 0, 1.0f);
    *ascent = run.ascent;
    *height = run.height;
    return;
  }
  *ascent = self.ascent_px;
  *height = self.line_h;
}

// The height and baseline of one visual row [start, end): the tallest run's
// height (line_spacing once) and the greatest run ascent. A row with no
// layout span is the base family at scale 1.0, without scanning characters.
// With layout spans the walk is bounded by the span boundaries in the row.
fn void Renderer.row_height(&self, TextBuf* text, sz start, sz end, UiConfig* cfg, int* ascent, int* height)
{
  if (cfg.layout_spans == null)
  {
    self.base_metrics(cfg.family, ascent, height);
    return;
  }
  SpanCursor sc @noinit;
  sc.init(cfg.layout_spans, (long)start);
  int max_ascent = 0;
  int max_height = 0;
  RunFont base = self.run_font(cfg.family, 0, 1.0f);
  sz pos = start;
  while (pos < end)
  {
    Composed* c = sc.at((long)pos);
    RunFont run = self.run_for(c, cfg.family);
    if (run.ascent > max_ascent) max_ascent = run.ascent;
    if (run.height > max_height) max_height = run.height;
    pos = clamp_sz((long)sc.next_boundary, (long)pos + 1, (long)end);
  }
  // The newline the row covers is part of the last run's height.
  if (max_ascent == 0 || max_height == 0)
  {
    max_ascent = base.ascent;
    max_height = base.height;
  }
  *ascent = max_ascent;
  *height = max_height;
}

// The font of a composed layout run: its scale (1.0 when unset) and its
// family, resolved against the view's base family. A monospace view always
// measures with the default family, so a `code` span inside prose keeps the
// main font's cells. A `family` of the default family is the main font's cell
// in every view.
fn RunFont Renderer.run_for(&self, Composed* c, int base_family)
{
  float scale = c.scale > 0.0f ? c.scale : 1.0f;
  int family = c.family != 0 ? c.family : base_family;
  RunFont run = self.run_font(family, c.style, scale);
  if (!self.is_proportional(base_family) && c.family != 0)
  {
    // Monospace view: the face's family draws the glyph, but advances stay
    // on the main font's cell. Mark the run as a cell run whose drawing
    // font is the face's family.
    run.natural = false;
    run.family = c.family;
  }
  return run;
}

// Whether a view's base family is proportional (loaded and not the default).
fn bool Renderer.is_proportional(&self, int base_family)
{
  return base_family != 0 && base_family != CUB_FAMILY_DEFAULT
    && base_family < MAX_FAMILIES && g_families[base_family].fonts[0] != 0;
}

// The advance of cp in a run's font, in pixels.
fn int Renderer.run_advance(&self, RunFont* run, CInt cp)
{
  if (run.natural) return self.natural_advance(font_source(run.family, run.style, cp), cp, run.size);
  return self.cell_advance(cp, run.size);
}

// The main font's advance of cp at the current run's size, in pixels. In a
// monospace view the run is the main font's cell; in a proportional view a
// default-family run takes the main font's cell too, so both measure the same.
fn int Renderer.cell_advance(&self, CInt cp, float size)
{
  if (!self.use_font()) return (int)((float)self.space_adv_px * size / self.cached_px + 0.5f);
  return self.get_glyph(self.main - 1, clamp_cp(cp), size, false).advance_px;
}

// The font's own advance of cp at the current run's size, in pixels.
fn int Renderer.natural_advance(&self, int slot, CInt cp, float size)
{
  if (!self.use_font()) return (int)((float)self.space_adv_px * size / self.cached_px + 0.5f);
  return self.get_glyph(slot, clamp_cp(cp), size, true).advance_px;
}

// Horizontal advance of one codepoint (the fixed cell width without glyphs).
fn int Renderer.advance(&self, CInt cp)
{
  return self.use_font() ? self.get_glyph(self.main - 1, clamp_cp(cp), self.cached_px, false).advance_px : self.space_adv_px;
}

// Width of the two cells "^X" of a control character, in the run's font.
fn int Renderer.control_width_in(&self, RunFont* run, uint cp)
{
  if (run != null && run.natural)
  {
    return self.natural_advance(font_source(run.family, run.style, '^'), '^', run.size)
      + self.natural_advance(font_source(run.family, run.style, control_letter(cp)), control_letter(cp), run.size);
  }
  float size = run != null ? run.size : self.cached_px;
  return self.cell_advance('^', size) + self.cell_advance(control_letter(cp), size);
}

fn int Renderer.kern(&self, CInt prev, CInt cp)
{
  if (prev < 0 || !self.use_font()) return 0;
  return (int)((float)stbtt_get_codepoint_kern_advance(&g_fonts[self.main - 1].font.info, prev, cp) * self.scale);
}

// Kerning of cp after prev, inside one run. Kerning only applies within a
// family and a size, and is clamped to half the previous glyph's advance, so a
// click in the gap can never round-trip to the wrong character.
fn int Renderer.kern_run(&self, RunFont* run, CInt prev, CInt cp)
{
  if (prev < 0 || !self.use_font()) return 0;
  int slot = run.natural ? font_source(run.family, run.style, cp) : run.slot;
  int kern = (int)((float)stbtt_get_codepoint_kern_advance(&g_fonts[slot].font.info, prev, cp) * run.scale_px);
  if (kern < 0)
  {
    int prev_adv = run.natural ? self.natural_advance(font_source(run.family, run.style, prev), prev, run.size)
                               : self.cell_advance(prev, run.size);
    if (kern < -prev_adv / 2) kern = -prev_adv / 2;
  }
  return kern;
}

// Layout of the 0.2 full-window view.
fn UiLayout Renderer.layout(&self, UiConfig* cfg, sz total_lines)
{
  self.ensure_glyph_cache(cfg.font_px);
  return compute_ui_layout(cfg, self.fb_w, self.fb_h, self.line_h, self.advance('0'), total_lines);
}

fn CubViewRect Renderer.default_rect(&self, UiConfig* cfg)
{
  self.ensure_glyph_cache(cfg.font_px);
  return default_view_rect(self.fb_w, self.fb_h, self.line_h);
}

// Layout of a view inside `rect`; a non-empty prompt shifts the text origin by its width.
fn UiLayout Renderer.view_layout(&self, UiConfig* cfg, CubViewRect* rect, sz total_lines, String prompt)
{
  int prompt_w = prompt.len > 0 ? self.measure_string(prompt, cfg.font_px) : 0;
  self.ensure_glyph_cache(cfg.font_px);
  return compute_view_layout(cfg, rect, self.fb_h, self.line_h, self.advance('0'), total_lines, prompt_w);
}

// Width in pixels of one tab stop interval.
fn int Renderer.tab_stop(&self, UiConfig* cfg)
{
  int stop = self.space_adv_px * (cfg.tab_width > 0 ? cfg.tab_width : 1);
  return stop > 0 ? stop : 1;
}

// Walks grapheme clusters measuring their pixels from the line origin; each cluster
// belongs to the run at its first byte (a run boundary inside a cluster takes effect
// at the next cluster). Tabs run to the next stop measured from the line origin;
// '\r' and '\n' have no width; other control characters take the two cells of "^X".
// A cell run takes its display cells times the cell width at the run's size; a
// natural (proportional) run takes the base glyph's own advance, marks add nothing,
// and kerning applies only between single-codepoint clusters. draw_view, point_x
// and pos_in_line all step with it, so drawing, cursor x and hit testing agree.
struct LineIter
{
  Renderer* r;
  UiConfig* cfg;
  ClusterIter chars;
  int tab_stop;
  CInt prev;
  uint cp;         // first codepoint of the current cluster
  bool single_cp;  // the cluster is one codepoint
  sz start;        // its first byte
  sz n;            // its length in bytes
  int cell_x;      // start of its cell
  int rx;          // end of its cell
  RunFont run;     // font of the current run
  bool has_run;    // the layout spans exist: pick the run per cluster
  SpanCursor sc;   // layout span walk, only when has_run
  sz run_start;    // first byte of the current run
  int cell_w;      // one display cell in self.run (cell runs)
  int base_w;      // advance of the cluster's base in the measured run
  bool fast_ascii; // monospace cell run with no layout spans
  // Inline text (cfg.inl): the items before a cluster widen the line before its cell.
  sz inl_pos;      // pos of the next item, sz::max when there is none
  sz inl_i;        // its index
  sz inl_at;       // start of the last cluster that had items: those are
  sz inl_first;    // [inl_first, inl_i) and take [cell_x - inl_w, cell_x)
  int inl_w;
  sz hide_pos;     // start of the current or next hidden range, sz::max when there is none
  sz hide_i;       // its index
  bool hidden;     // the current cluster is hidden: no width, nothing to draw
}

fn void LineIter.seek_inline(&self, sz pos)
{
  InlineSet* s = self.cfg.inl;
  self.inl_at = sz::max;
  self.inl_pos = sz::max;
  self.hide_pos = sz::max;
  if (s == null) return;
  self.hide_i = first_hide_from(s.hides, pos);
  if (self.hide_i < s.hides.len) self.hide_pos = s.hides[self.hide_i].start;
  self.inl_i = first_inline_from(s.at_items(), pos);
  if (self.inl_i < s.n_at) self.inl_pos = s.items[self.inl_i].pos;
}

// Widens the line by the items before the cluster [start, end).
fn void LineIter.take_inline(&self, sz start, sz end)
{
  InlineSet* s = self.cfg.inl;
  sz i = self.inl_i;
  while (i < s.n_at && s.items[i].pos < end) i++;
  self.inl_w = self.r.inline_width(self.cfg, self.inl_i, i);
  self.inl_first = self.inl_i;
  self.inl_at = start;
  self.inl_i = i;
  self.inl_pos = i < s.n_at ? s.items[i].pos : sz::max;
  self.rx += self.inl_w;
  self.prev = -1;
}

// Whether the cluster at `start`, at or after hide_pos, is hidden; moves on to the range
// that ends after it.
fn bool LineIter.take_hide(&self, sz start)
{
  HideRange[] hides = self.cfg.inl.hides;
  while (self.hide_i < hides.len && hides[self.hide_i].end <= start) self.hide_i++;
  self.hide_pos = self.hide_i < hides.len ? hides[self.hide_i].start : sz::max;
  return start >= self.hide_pos;
}

// x of the position after the text's last character, once next() has returned false.
fn int LineIter.end_x(&self)
{
  InlineSet* s = self.cfg.inl;
  return s == null ? self.rx : self.rx + self.r.inline_width(self.cfg, self.inl_i, s.n_at);
}

// Sets the walk's current run and the cell width it uses in cell (monospace) runs.
fn void LineIter.use_run(&self, RunFont run)
{
  self.run = run;
  self.cell_w = run.natural ? 0 : self.r.cell_advance('0', run.size);
  self.fast_ascii = !run.natural && !self.has_run;
}

// Where a row that starts at `pos` begins, from the left edge of the text.
fn int Renderer.hang_px(&self, UiConfig* cfg, sz pos)
{
  if (cfg.inl == null || cfg.inl.hangs.len == 0) return 0;
  long px = (long)cfg.inl.hang_at(pos) * (long)self.space_adv_px;
  return (int)min(px, (long)cfg.inline_max / 2);
}

// Starts at `pos`, which must begin a line or a row of a wrapped one.
fn void LineIter.init(&self, Renderer* r, TextBuf* text, sz pos, UiConfig* cfg)
{
  r.ensure_glyph_cache(cfg.font_px);
  *self = { .r = r, .cfg = cfg, .tab_stop = r.tab_stop(cfg) };
  self.has_run = cfg.layout_spans != null;
  self.use_run(r.run_font(cfg.family, 0, 1.0f));
  self.restart(text, pos);
}

// Continues at the line starting at `pos`.
fn void LineIter.restart(&self, TextBuf* text, sz pos)
{
  self.chars = text.clusters_from(pos);
  self.new_line();
  self.seek_inline(pos);
  self.rx = self.r.hang_px(self.cfg, pos);
  if (self.has_run)
  {
    self.sc.init(self.cfg.layout_spans, (long)pos);
    self.run_start = pos;
  }
}

// Starts mid-line at `pos`, continuing with the accumulated rx and kerning
// predecessor of a previous walk that stopped there. The predecessor is
// resumed only when the run at `pos` is the same run as at the checkpoint:
// otherwise `prev` is -1.
fn void LineIter.init_at(&self, Renderer* r, TextBuf* text, sz pos, int rx, CInt prev, UiConfig* cfg)
{
  r.ensure_glyph_cache(cfg.font_px);
  *self = { .r = r, .cfg = cfg, .tab_stop = r.tab_stop(cfg), .prev = prev, .rx = rx };
  self.has_run = cfg.layout_spans != null;
  self.use_run(r.run_font(cfg.family, 0, 1.0f));
  self.chars = text.clusters_from(pos);
  self.seek_inline(pos);
  if (self.has_run)
  {
    self.sc.init(cfg.layout_spans, (long)pos);
    self.run_start = pos;
    // Resolve the run at the resume position, so a checkpoint inside a
    // scaled/bold run keeps its kerning predecessor instead of dropping it.
    self.use_run(r.run_for(self.sc.at((long)pos), cfg.family));
  }
}

// The next character starts a new line (call after a '\n').
fn void LineIter.new_line(&self) @inline
{
  self.rx = 0;
  self.prev = -1;
}

fn bool LineIter.next(&self)
{
  // Fast path for runs of printable ASCII in a monospace view with no layout
  // spans: both bytes already in the chunk means this character is a whole
  // cluster, so skip the cluster machinery, peek and run bookkeeping.
  CharIter* ch = &self.chars.chars;
  if (self.fast_ascii && !self.chars.has_pending && ch.back_len == 0 && ch.idx + 1 < ch.chunk.len)
  {
    uint b = (uint)ch.chunk[ch.idx] & 0xFF;
    uint nb = (uint)ch.chunk[ch.idx + 1] & 0xFF;
    if (b >= 0x20 && b <= 0x7E && nb < 0x80 && ch.pos < self.inl_pos && ch.pos < self.hide_pos)
    {
      self.hidden = false;
      sz at = ch.pos;
      ch.idx += 1;
      ch.pos = at + 1;
      self.cp = b;
      self.single_cp = true;
      self.start = at;
      self.n = 1;
      self.rx += self.r.kern(self.prev, (CInt)b);
      self.cell_x = self.rx;
      self.rx += self.cell_w;
      self.base_w = self.cell_w;
      self.prev = (CInt)b;
      return true;
    }
  }
  Cluster cl;
  if (!self.chars.next(&cl)) return false;
  uint cp = cl.cp;
  self.cp = cp;
  self.single_cp = cl.single_cp;
  self.start = cl.start;
  self.n = cl.len;
  if (self.inl_pos < cl.start + cl.len) self.take_inline(cl.start, cl.start + cl.len);
  self.hidden = false;
  if (cp == '\r' || cp == '\n')
  {
    self.cell_x = self.rx;
    return true;
  }
  if (cl.start >= self.hide_pos && self.take_hide(cl.start))
  {
    self.hidden = true;
    self.cell_x = self.rx;
    self.base_w = 0;
    self.prev = -1;
    return true;
  }
  if (cp == '\t')
  {
    self.cell_x = self.rx;
    self.rx = (self.rx / self.tab_stop + 1) * self.tab_stop;
    self.prev = -1;
    return true;
  }
  if (self.has_run)
  {
    Composed* c = self.sc.at((long)self.start);
    RunFont run = self.r.run_for(c, self.cfg.family);
    if (run.family != self.run.family || run.style != self.run.style || run.scale != self.run.scale)
    {
      self.use_run(run);
      self.prev = -1;
    }
  }
  if (is_control(cp))
  {
    self.cell_x = self.rx;
    self.base_w = self.r.control_width_in(&self.run, cp);
    self.rx += self.base_w;
    self.prev = -1;
    return true;
  }
  if (self.run.natural)
  {
    // Proportional run: the base glyph's own advance; marks add nothing and
    // kerning applies only between single-codepoint clusters.
    int adv = self.r.run_advance(&self.run, (CInt)cp);
    if (cl.single_cp && self.prev >= 0) self.rx += self.r.kern_run(&self.run, self.prev, (CInt)cp);
    self.cell_x = self.rx;
    self.rx += adv;
    self.base_w = adv;
    self.prev = cl.single_cp ? (CInt)cp : -1;
    return true;
  }
  // Cell run: display cells times the cell width at the run's size.
  self.cell_x = self.rx;
  if (cl.single_cp && cl.cells == 1)
  {
    self.rx += self.r.kern_run(&self.run, self.prev, (CInt)cp);
    self.cell_x = self.rx;
    self.rx += self.cell_w;
    self.base_w = self.cell_w;
    self.prev = (CInt)cp;
    return true;
  }
  self.rx += cl.cells * self.cell_w;
  self.base_w = gb_width(cl.props) * self.cell_w;
  self.prev = -1;
  return true;
}

// Pixel x of byte position `point` measured from the start of its line.
fn int Renderer.point_x(&self, TextBuf* text, sz point, UiConfig* cfg)
{
  LineCol lc = text.byte_to_line_col(point);
  return self.point_x_in_row(text, point - lc.col, point, cfg);
}

const sz POINT_X_CHECKPOINT_STEP = 256;
const sz POINT_X_CHECKPOINT_INIT_CAP = 8;

struct PointXCheckpoint
{
  sz pos;
  int rx;
  CInt prev;
}

// Everything that changes how a byte range measures: text edits, global
// layout generation (font size, family, face changes), the view's
// layout-spans revision, base family, tab width, wrap width and font
// size. Every measuring cache (PointXCache, WrapCache, RowCacheKey)
// validates against this key, so the next attribute cannot be forgotten.
struct MeasureKey
{
  TextBuf* text;
  ulong edits;
  ulong layout_gen;
  ulong layout_rev;
  ulong inline_rev;
  int inline_max;
  int family;
  int tab_width;
  int wrap_w;
  float font_px;
}

// Equal in everything but the edit counter.
fn bool MeasureKey.same_layout(&self, MeasureKey* o) @inline
{
  return self.text == o.text && self.layout_gen == o.layout_gen
    && self.layout_rev == o.layout_rev && self.inline_rev == o.inline_rev
    && self.inline_max == o.inline_max && self.family == o.family
    && self.tab_width == o.tab_width && self.wrap_w == o.wrap_w && self.font_px == o.font_px;
}

fn bool MeasureKey.eq(&self, MeasureKey* o) @inline => self.edits == o.edits && self.same_layout(o);

fn MeasureKey make_measure_key(TextBuf* text, ulong layout_gen, ulong layout_rev, UiConfig* cfg, int wrap_w = 0)
{
  return {
    .text = text, .edits = text.edits, .layout_gen = layout_gen, .layout_rev = layout_rev,
    .inline_rev = cfg.inl != null ? cfg.inl.rev : 0, .inline_max = cfg.inl != null ? cfg.inline_max : 0,
    .family = cfg.family, .tab_width = cfg.tab_width, .wrap_w = wrap_w, .font_px = cfg.font_px,
  };
}

// Walk state cached at byte `pos` on the line `cps_line_start`: the next
// character starts at `pos`, with rx and kerning predecessor `prev`. Checkpoints
// record the same state every 256 bytes of a long line so backward moves and
// edits at the point can resume near the point instead of at the line start.
struct PointXCache
{
  sz pos;
  int rx;
  CInt prev;
  PointXCheckpoint[] checkpoints; // len is capacity; cp_len entries are used
  sz cp_len;
  MeasureKey cps_key;
  sz cps_line_start;
}

// Frees the checkpoint store (UiView.release / ui_close).
fn void PointXCache.free_store(&self)
{
  if (self.checkpoints.len > 0) free(self.checkpoints);
  *self = {};
}

// Drops all cached walk state but keeps the allocated checkpoint store.
fn void PointXCache.invalidate(&self)
{
  PointXCheckpoint[] store = self.checkpoints;
  *self = {};
  self.checkpoints = store;
}

fn void PointXCache.push(&self, sz pos, int rx, CInt prev)
{
  if (self.cp_len >= self.checkpoints.len)
  {
    sz new_cap = self.checkpoints.len == 0 ? POINT_X_CHECKPOINT_INIT_CAP : self.checkpoints.len * 2;
    PointXCheckpoint[] grown = mem::new_array(PointXCheckpoint, new_cap);
    for (sz i = 0; i < self.cp_len; i++) grown[i] = self.checkpoints[i];
    if (self.checkpoints.len > 0) free(self.checkpoints);
    self.checkpoints = grown;
  }
  self.checkpoints[self.cp_len] = { .pos = pos, .rx = rx, .prev = prev };
  self.cp_len += 1;
}

// Validates the cached state for `key` on the line at `line_start`. After one edit what lies
// before the edit stays, except where the edit joined the cluster at a stored position (a
// combining mark, ZWJ or regional indicator inserted next to it); any other change drops
// everything. Returns whether `pos` is still good.
fn bool PointXCache.sync(&self, MeasureKey key, sz line_start)
{
  TextBuf* text = key.text;
  bool same = key.same_layout(&self.cps_key) && self.cps_line_start == line_start;
  bool edited = same && self.cps_key.edits != key.edits;
  if (edited && !(self.cps_key.edits < key.edits && key.edits - self.cps_key.edits == 1)) same = false;
  if (!same)
  {
    self.cp_len = 0;
  }
  else if (edited)
  {
    while (self.cp_len > 0 && self.checkpoints[self.cp_len - 1].pos > text.last_edit_pos) self.cp_len -= 1;
    while (self.cp_len > 0 && !text.is_cluster_boundary(self.checkpoints[self.cp_len - 1].pos)) self.cp_len -= 1;
    same = text.last_edit_pos >= self.pos && text.is_cluster_boundary(self.pos);
  }
  self.cps_key = key;
  self.cps_line_start = line_start;
  return same;
}

// Incremental point_x. Resumes from the cached walk state when it is usable, else
// from the last valid checkpoint at or before `point`, else from the line start.
// Checkpoints stay valid for the same text, layout and line; after one edit only
// the prefix up to the edit remains, and any other change drops them. Always stores
// the new walk state and records missing checkpoints passed on the way.
fn int Renderer.point_x_cached(&self, TextBuf* text, sz point, UiConfig* cfg, ulong layout_gen, ulong layout_rev, PointXCache* cache)
{
  LineCol lc    = text.byte_to_line_col(point);
  sz line_start = point - lc.col;

  bool reuse = cache.sync(make_measure_key(text, layout_gen, layout_rev, cfg), line_start) && point >= cache.pos;
  LineIter it;

  sz resume_pos;
  if (reuse)
  {
    it.init_at(self, text, cache.pos, cache.rx, cache.prev, cfg);
    resume_pos = cache.pos;
  }
  else
  {
    sz lo = 0;
    sz hi = cache.cp_len;
    while (lo < hi)
    {
      sz mid = lo + (hi - lo) / 2;
      if (cache.checkpoints[mid].pos <= point)
      {
        lo = mid + 1;
      }
      else
      {
        hi = mid;
      }
    }
    if (lo > 0)
    {
      PointXCheckpoint cp = cache.checkpoints[lo - 1];
      it.init_at(self, text, cp.pos, cp.rx, cp.prev, cfg);
      resume_pos = cp.pos;
    }
    else
    {
      it.init(self, text, line_start, cfg);
      resume_pos = line_start;
    }
  }

  sz next_threshold = line_start + POINT_X_CHECKPOINT_STEP;
  sz last_cp_pos = cache.cp_len > 0 ? cache.checkpoints[cache.cp_len - 1].pos : line_start;
  while (next_threshold <= resume_pos || next_threshold <= last_cp_pos)
  {
    next_threshold += POINT_X_CHECKPOINT_STEP;
  }

  sz pos = resume_pos;
  while (true)
  {
    int rx_before    = it.rx;
    CInt prev_before = it.prev;
    if (!it.next()) break;
    if (it.start >= next_threshold)
    {
      cache.push(it.start, rx_before, prev_before);
      while (next_threshold <= it.start) next_threshold += POINT_X_CHECKPOINT_STEP;
    }
    if (it.start >= point || point < it.start + it.n)
    {
      cache.pos = it.start;
      cache.rx = rx_before;
      cache.prev = prev_before;
      return it.cell_x;
    }
    pos = it.start + it.n;
  }

  cache.pos = pos;
  cache.rx = it.rx;
  cache.prev = it.prev;
  return it.end_x();
}

// The x of `pos` for a caller other than the cursor: walks on from the nearest state at or
// before pos that `cache` holds for the line at `line_start` and leaves the cache as it is, so
// that the cursor's own walk still resumes. The cache has to be current for that line
// (point_x_cached for a later position of it).
fn int Renderer.point_x_peek(&self, TextBuf* text, sz pos, sz line_start, UiConfig* cfg, PointXCache* cache)
{
  sz lo = 0;
  sz hi = cache.cp_len;
  while (lo < hi)
  {
    sz mid = lo + (hi - lo) / 2;
    if (cache.checkpoints[mid].pos <= pos)
    {
      lo = mid + 1;
    }
    else
    {
      hi = mid;
    }
  }
  PointXCheckpoint from = { .pos = line_start, .rx = 0, .prev = 0 };
  if (lo > 0) from = cache.checkpoints[lo - 1];
  if (cache.pos <= pos && cache.pos > from.pos) from = { .pos = cache.pos, .rx = cache.rx, .prev = cache.prev };

  LineIter it;
  if (from.pos == line_start)
  {
    it.init(self, text, line_start, cfg);
  }
  else
  {
    it.init_at(self, text, from.pos, from.rx, from.prev, cfg);
  }
  while (it.next())
  {
    if (it.start >= pos || pos < it.start + it.n) return it.cell_x;
  }
  return it.rx;
}

const Clip NO_CLIP = { int::min, int::min, int::max, int::max };

fn Clip Renderer.bound(&self, Clip clip) @inline => clip.meet({ 0, 0, self.fb_w, self.fb_h });

// Needs a font (use_font). Draws cp in `run`'s font at its scaled size, on
// the shared row baseline. A natural run takes its own advance.
fn void Renderer.blit_glyph_run(&self, CInt cp, int cursor_x, int baseline, char[3] fg_rgb, Clip clip = NO_CLIP, RunFont* run)
{
  cp = clamp_cp(cp);
  int slot = font_source(run.family, run.style, cp);
  CachedGlyph* g = self.get_glyph(slot, cp, run.size, run.natural);
  if (g.w <= 0 || g.h <= 0) return;

  int gx0 = cursor_x + g.x0;
  int gy0 = baseline + g.y0;
  uint fg  = 0xFF000000 | ((uint)fg_rgb[0] << 16) | ((uint)fg_rgb[1] << 8) | (uint)fg_rgb[2];
  bool raw = self.raw_blend;
  if (font_slants(run.family, run.style, slot))
  {
    self.blit_slanted(g, gx0, gy0, baseline - (int)(run.size * 0.25f), fg, clip);
    return;
  }

  Clip c = self.bound(clip).meet({ gx0, gy0, gx0 + g.w, gy0 + g.h });
  BlendMemo* memo = blend_memo(fg, raw);
  int width       = c.x1 - c.x0;

  for (int dy = c.y0; dy < c.y1; dy++)
  {
    char* cover = g.bitmap.ptr + ((dy - gy0) * g.w + c.x0 - gx0);
    uint* out   = (uint*)self.pixels.ptr + ((sz)dy * self.fb_w + c.x0);
    for (int dx = 0; dx < width; dx++)
    {
      uint alpha = cover[dx];
      if (alpha == 0) continue;
      if (alpha == 255)
      {
        out[dx] = fg;
        continue;
      }
      uint under = out[dx];
      if (memo.under[alpha] != under)
      {
        memo.under[alpha] = under;
        memo.over[alpha] = blend_pixel(fg, under, alpha, raw);
      }
      out[dx] = memo.over[alpha];
    }
  }
}

// Lines and blocks that go on in the row above (1) or below (2): the bits for cp.
fn int box_reach(uint cp)
{
  switch (cp)
  {
    case 0x2502..0x2503:
    case 0x251C..0x252B:
    case 0x253C..0x254B:
    case 0x2551:
    case 0x255E..0x2563:
    case 0x256A..0x256C:
    case 0x257D:
    case 0x257F:
    case 0x2588..0x2590:
    case 0x2595:
    case 0x2599..0x259C:
    case 0x259E..0x259F:
      return 3;
    case 0x250C..0x2513:
    case 0x252C..0x2533:
    case 0x2552..0x2557:
    case 0x2564..0x2566:
    case 0x256D..0x256E:
    case 0x2577:
    case 0x257B:
    case 0x2581..0x2587:
    case 0x2596..0x2597:
      return 2;
    case 0x2514..0x251B:
    case 0x2534..0x253B:
    case 0x2558..0x255D:
    case 0x2567..0x2569:
    case 0x256F..0x2570:
    case 0x2575:
    case 0x2579:
    case 0x2580:
    case 0x2594:
    case 0x2598:
    case 0x259D:
      return 1;
  }
  return 0;
}

// After the glyph of a line or block: carries its ends on to the edges of the row, which a font
// leaves free, so that the lines of a terminal's rows meet.
fn void Renderer.stretch_box(&self, uint cp, int cursor_x, int baseline, int y_top, int row_h, char[3] fg_rgb, Clip clip, RunFont* run)
{
  int reach = box_reach(cp);
  if (reach == 0) return;
  CachedGlyph* g = self.get_glyph(font_source(run.family, run.style, (CInt)cp), (CInt)cp, run.size, run.natural);
  if (g.w <= 0 || g.h <= 2) return;
  int gx0 = cursor_x + g.x0;
  int gy0 = baseline + g.y0;
  uint fg = 0xFF000000 | ((uint)fg_rgb[0] << 16) | ((uint)fg_rgb[1] << 8) | (uint)fg_rgb[2];
  Clip c = self.bound(clip).meet({ gx0, y_top, gx0 + g.w, y_top + row_h });
  for (int y = c.y0; y < c.y1; y++)
  {
    // The outermost rows of the glyph may be half covered: those next to them are the line.
    int from;
    if (y <= gy0 && (reach & 1) != 0)
    {
      from = 1;
    }
    else if (y >= gy0 + g.h - 1 && (reach & 2) != 0)
    {
      from = g.h - 2;
    }
    else
    {
      continue;
    }
    char* cover = g.bitmap.ptr + from * g.w;
    uint* out = (uint*)self.pixels.ptr + (sz)y * self.fb_w;
    for (int x = c.x0; x < c.x1; x++)
    {
      uint alpha = cover[x - gx0];
      if (alpha != 0) out[x] = blend_pixel(fg, out[x], alpha, self.raw_blend);
    }
  }
}

// Draws a glyph leaning right by a fifth of the height over `pivot`, the row that stays in
// place. Each row moves by a fraction of a pixel, spread over two.
fn void Renderer.blit_slanted(&self, CachedGlyph* g, int gx0, int gy0, int pivot, uint fg, Clip clip)
{
  Clip c = self.bound(clip);
  for (int row = 0; row < g.h; row++)
  {
    int y = gy0 + row;
    if (y < c.y0 || y >= c.y1) continue;
    int shift = (pivot - y) * 51; // in 1/256 pixel
    int whole = shift >> 8;
    uint part = (uint)(shift & 255);
    char* cover = g.bitmap.ptr + row * g.w;
    uint* out = (uint*)self.pixels.ptr + (sz)y * self.fb_w;
    for (int i = 0; i <= g.w; i++)
    {
      int x = gx0 + whole + i;
      if (x < c.x0 || x >= c.x1) continue;
      uint here = i < g.w ? cover[i] : 0;
      uint left = i > 0 ? cover[i - 1] : 0;
      uint alpha = (here * (256 - part) + left * part + 128) >> 8;
      if (alpha != 0) out[x] = blend_pixel(fg, out[x], alpha, self.raw_blend);
    }
  }
}

fn void Renderer.clear(&self, char[4] rgba)
{
  if (self.fb_w <= 0 || self.fb_h <= 0) return;

  sz row_bytes = (sz)self.fb_w * 4;
  for (int x = 0; x < self.fb_w; x++)
  {
    sz idx = (sz)x * 4;
    self.pixels[idx + 0] = rgba[2];
    self.pixels[idx + 1] = rgba[1];
    self.pixels[idx + 2] = rgba[0];
    self.pixels[idx + 3] = rgba[3];
  }
  for (int y = 1; y < self.fb_h; y++)
  {
    mem::copy(&self.pixels[(sz)y * row_bytes], &self.pixels[0], row_bytes);
  }
}

// Codepoints that draw nothing of their own: joiners, variation selectors,
// emoji modifiers, invisible format characters.
fn bool cluster_cp_noglyph(uint cp, ushort props) @inline
{
  if (gb_class(props) == GB_ZWJ) return true;
  if (cp >= 0x1F3FB && cp <= 0x1F3FF) return true; // emoji skin-tone modifiers
  if (cp < 0xA0) return false; // controls are handled by the caller; ASCII draws
  return is_invisible((CInt)cp);
}

// Draws one codepoint of a cluster: pieces that take cells draw at `x` in the
// run's font; combining marks (which take no cell) draw over the base glyph whose
// advance in that run is `base_w` at `base_x`. A mark whose ink lies left of the
// origin expects the pen after the base; one designed around its own origin is
// centred over the base.
fn void Renderer.draw_cluster_piece(&self, uint cp, ushort props, int cells, int x, int base_x, int base_w, int baseline,
  char[3] fg, Clip clip, RunFont* run)
{
  if (cluster_cp_noglyph(cp, props)) return;
  if (cells > 0)
  {
    self.blit_glyph_run((CInt)cp, x, baseline, fg, clip, run);
    return;
  }
  if (gb_class(props) == GB_EXTEND)
  {
    CInt c = clamp_cp((CInt)cp);
    int slot = font_source(run.family, run.style, c);
    CachedGlyph* g = self.get_glyph(slot, c, run.size, run.natural);
    if (g.w <= 0 || g.h <= 0) return;
    int bw = base_w > 0 ? base_w : (run.natural ? self.run_advance(run, ' ') : self.cell_advance(' ', run.size));
    int mx;
    if (g.x0 + g.w / 2 < 0)
    {
      mx = base_x + bw;
    }
    else
    {
      mx = base_x + (bw - g.w) / 2 - g.x0;
    }
    self.blit_glyph_run(c, mx, baseline, fg, clip, run);
  }
}

fn int Renderer.measure_string(&self, String text, float pixel_size)
{
  self.ensure_glyph_cache(pixel_size);
  RunFont run = self.run_font(CUB_FAMILY_DEFAULT, 0, 1.0f);
  int w        =  0;
  CInt prev_cp = -1;
  sz i         =  0;
  while (i < text.len)
  {
    sz start = i;
    uint cp;
    int cells;
    bool single;
    next_cluster_slice(text, &i, &cp, &cells, &single);
    if (is_control(cp))
    {
      w += self.control_width_in(&run, (uint)cp);
      prev_cp = -1;
      continue;
    }
    if (cp == '\t')
    {
      w += self.cell_advance(' ', run.size);
      prev_cp = -1;
      continue;
    }
    int cell_w = run.natural ? 0 : self.cell_advance('0', run.size);
    if (run.natural)
    {
      int adv = self.run_advance(&run, (CInt)cp);
      if (single)
      {
        w += self.kern_run(&run, prev_cp, (CInt)cp) + adv;
        prev_cp = (CInt)cp;
      }
      else
      {
        w += adv;
        prev_cp = -1;
      }
      continue;
    }
    if (cells == 1 && single)
    {
      w += self.kern_run(&run, prev_cp, (CInt)cp) + cell_w;
      prev_cp = (CInt)cp;
      continue;
    }
    w += cells * cell_w;
    prev_cp = -1;
  }
  return w;
}

fn void Renderer.draw_rect(&self, int x, int y, int w, int h, char[3] rgb, Clip clip = NO_CLIP)
{
  Clip c = self.bound(clip).meet({ x, y, clamp_int((long)x + (long)w), clamp_int((long)y + (long)h) });
  for (int py = c.y0; py < c.y1; py++)
  {
    for (int px = c.x0; px < c.x1; px++)
    {
      sz idx = ((sz)py * self.fb_w + px) * 4;
      self.pixels[idx + 0] = rgb[2];
      self.pixels[idx + 1] = rgb[1];
      self.pixels[idx + 2] = rgb[0];
      self.pixels[idx + 3] = 255;
    }
  }
}

// Draws one cell's slice of a rounded pill background (CUB_FACE_PILL).
// Vertical inset separates stacked lines; left/right ends get anti-aliased rounded caps.
fn void Renderer.draw_pill_cell(&self, int x, int y, int w, int h, char[3] rgb,
  bool round_left, bool round_right, Clip clip)
{
  if (w <= 0 || h <= 0) return;
  int pad_y = scale_px(1, g_display_scale);
  if (h <= 2 * pad_y + 2) pad_y = 0;
  int py0 = y + pad_y;
  int ph = h - 2 * pad_y;
  int r = min(scale_px(5, g_display_scale), ph / 2);
  if (round_left && round_right)
  {
    if (r > w / 2) r = w / 2;
  }
  else if (round_left || round_right)
  {
    if (r > w) r = w;
  }
  if (r <= 1 || (!round_left && !round_right))
  {
    self.draw_rect(x, py0, w, ph, rgb, clip);
    return;
  }
  Clip c = self.bound(clip).meet({ x, py0, clamp_int((long)x + (long)w), clamp_int((long)py0 + (long)ph) });
  float rf = (float)r;
  float top_cy = (float)py0 + rf;
  float bot_cy = (float)(py0 + ph) - rf;
  float left_cx = (float)x + rf;
  float right_cx = (float)(x + w) - rf;
  for (int py = c.y0; py < c.y1; py++)
  {
    float fy = (float)py + 0.5f;
    bool in_top = fy < top_cy;
    bool in_bot = fy > bot_cy;
    float dy = in_top ? (top_cy - fy) : (in_bot ? (fy - bot_cy) : 0.0f);
    for (int px = c.x0; px < c.x1; px++)
    {
      float fx = (float)px + 0.5f;
      int alpha = 255;
      if (in_top || in_bot)
      {
        bool in_l = round_left && fx < left_cx;
        bool in_r = round_right && fx > right_cx;
        if (in_l || in_r)
        {
          float dx = in_l ? (left_cx - fx) : (fx - right_cx);
          float dist = math::sqrt(dx * dx + dy * dy);
          float cov = rf + 0.5f - dist;
          if (cov <= 0.0f) continue;
          if (cov < 1.0f) alpha = (int)(cov * 255.0f + 0.5f);
        }
      }
      sz idx = ((sz)py * self.fb_w + px) * 4;
      if (alpha >= 255)
      {
        self.pixels[idx + 0] = rgb[2];
        self.pixels[idx + 1] = rgb[1];
        self.pixels[idx + 2] = rgb[0];
        self.pixels[idx + 3] = 255;
      }
      else
      {
        int inv = 255 - alpha;
        self.pixels[idx + 0] = (char)((rgb[2] * alpha + self.pixels[idx + 0] * inv + 127) / 255);
        self.pixels[idx + 1] = (char)((rgb[1] * alpha + self.pixels[idx + 1] * inv + 127) / 255);
        self.pixels[idx + 2] = (char)((rgb[0] * alpha + self.pixels[idx + 2] * inv + 127) / 255);
        self.pixels[idx + 3] = 255;
      }
    }
  }
}

// Draws text on one line; does nothing without a font. Used for gutter, prompt, mode line, echo.
// Control characters are "^X" in the escape face's foreground.
fn void Renderer.draw_string(&self, String text, int x, int y, float pixel_size, char[3] fg_rgb, Clip clip = NO_CLIP,
  int family = 0, uint style = 0)
{
  self.ensure_glyph_cache(pixel_size);
  if (!self.use_font()) return;

  int baseline =  y + self.ascent_px;
  int cursor_x =  x;
  CInt prev_cp = -1;
  sz i         =  0;
  RunFont run = self.run_font(family, style, 1.0f);

  while (i < text.len)
  {
    sz start = i;
    uint cp;
    int cells;
    bool single;
    next_cluster_slice(text, &i, &cp, &cells, &single);
    if (is_control(cp))
    {
      Face* esc = face_get(CUB_FACE_ESCAPE);
      char[3] fg = esc != null && (esc.flags & CUB_FACE_HAS_FG) != 0 ? rgb_of(esc.fg) : fg_rgb;
      self.blit_glyph_run('^', cursor_x, baseline, fg, clip, &run);
      cursor_x += self.run_advance(&run, '^');
      CInt letter = control_letter((uint)cp);
      self.blit_glyph_run(letter, cursor_x, baseline, fg, clip, &run);
      cursor_x += self.run_advance(&run, letter);
      prev_cp = -1;
      continue;
    }
    if (cp == '\t')
    {
      cursor_x += self.cell_advance(' ', run.size);
      prev_cp = -1;
      continue;
    }
    int cell_w = run.natural ? 0 : self.cell_advance('0', run.size);
    int adv = run.natural ? self.run_advance(&run, (CInt)cp) : cells * cell_w;
    if (single && cells > 0)
    {
      if (prev_cp >= 0) cursor_x += self.kern_run(&run, prev_cp, (CInt)cp);
      self.blit_glyph_run((CInt)cp, cursor_x, baseline, fg_rgb, clip, &run);
      cursor_x += adv;
      prev_cp = (CInt)cp;
      continue;
    }
    if (single)
    {
      self.draw_cluster_piece(cp, gb_props(cp), 0, cursor_x, cursor_x, 0, baseline, fg_rgb, clip, &run);
      prev_cp = -1;
      continue;
    }
    prev_cp = -1;
    int base_x = cursor_x;
    int base_w = run.natural ? adv : gb_width(gb_props(cp)) * cell_w;
    int off    = 0;
    GraphemeState gs = {};
    sz j = start;
    while (j < i)
    {
      sz u;
      uint c = utf8_unit(text[j..], &u);
      ushort p = gb_props(c);
      int take = gs.has_prev ? cluster_join_cells(gs.prev, p, gs.ext) : gb_width(p);
      self.draw_cluster_piece(c, p, take, base_x + off, base_x, base_w, baseline, fg_rgb, clip, &run);
      if (!run.natural) off += take * cell_w;
      gs.consume(p);
      j += u;
    }
    cursor_x = base_x + adv;
  }
}

fn void Renderer.draw_gutter_number(&self, sz line_idx, sz cur_line, int y_top, UiConfig* cfg, UiLayout* layout)
{
  if (layout.gutter_w <= 0 || !self.use_font()) return;

  sz display_num = line_idx + 1;
  if (cfg.line_numbers == RELATIVE && line_idx != cur_line)
  {
    display_num = line_idx > cur_line ? line_idx - cur_line : cur_line - line_idx;
  }

  @pool()
  {
    String label = string::tformat("%d", display_num);
    int w        = self.measure_string(label, cfg.font_px);
    int gx       = layout.x0 + layout.gutter_w - self.space_adv_px - w;
    char[3] col  = line_idx == cur_line ? cfg.gutter_active_fg : cfg.gutter_fg;
    self.draw_string(label, gx, y_top, cfg.font_px, col, layout.clip_gutter);
  };
}

// One line-high rect clipped to the text area, `h` tall.
fn void Renderer.draw_text_rect_h(&self, int x, int y, int w, int h, char[3] rgb, UiLayout* layout)
{
  self.draw_rect(x, y, w, h, rgb, layout.clip_text);
}

// A block or bar, or a hollow box for either style while the window lacks focus.
// `run` is the font of the character under the cursor (its own height when
// given, else the row's); `baseline` is the row baseline.
fn void Renderer.draw_cursor(&self, int x, int y_top, int cell_w, UiConfig* cfg, UiLayout* layout, int h, int baseline, int min_cell_w, int run_ascent = -1)
{
  int edge = scale_px(1, g_display_scale);
  int bar = scale_px(2, g_display_scale);
  int cell = cell_w > bar ? cell_w : min_cell_w;
  int box_h = h > 0 ? h : self.line_h;
  // Place the box on the shared baseline: its top is the run's ascent
  // above the baseline, clamped into the row.
  int cy = run_ascent >= 0 ? baseline - run_ascent : y_top;
  int row_bottom = baseline + (h > 0 ? h : self.line_h) - (run_ascent >= 0 ? run_ascent : 0);
  if (cy < y_top) cy = y_top;
  if (cy + box_h > row_bottom) cy = row_bottom - box_h;
  if (cy < y_top) cy = y_top;
  if (self.unfocused)
  {
    self.draw_rect(x, cy, cell, edge, cfg.cursor, layout.clip_text);
    self.draw_rect(x, cy + box_h - edge, cell, edge, cfg.cursor, layout.clip_text);
    self.draw_text_rect_h(x, cy, edge, box_h, cfg.cursor, layout);
    self.draw_text_rect_h(x + cell - edge, cy, edge, box_h, cfg.cursor, layout);
    return;
  }
  self.draw_text_rect_h(x, cy, cfg.cursor_style == BLOCK ? cell : bar, box_h, cfg.cursor, layout);
}

fn void Renderer.draw_strike(&self, int x, int w, int baseline, char[3] rgb, Clip clip)
{
  self.draw_rect(x, baseline - self.ascent_px * 3 / 10, w, scale_px(1, g_display_scale), rgb, clip);
}

// Underline under one cell, kept inside the row. In logical pixels: LINE is a
// 1 px row 2 px below the row baseline; WAVY a zigzag of 2 px amplitude and 4 px
// period, phased on window x so adjacent cells join up.
fn void Renderer.draw_underline(&self, UlStyle style, int x, int w, int y_top, char[3] rgb, UiLayout* layout, int h, int baseline)
{
  int last = y_top + h - 1;
  int u = scale_px(1, g_display_scale);
  if (style == LINE)
  {
    int y = baseline + scale_px(2, g_display_scale);
    int low = last - u + 1;
    self.draw_rect(x, y < low ? y : low, w, u, rgb, layout.clip_text);
    return;
  }
  int top = baseline + u;
  if (top > last - 3 * u + 1) top = last - 3 * u + 1;
  if (top < y_top) top = y_top;
  int end = x + w;
  for (int px = x; px < end;)
  {
    int phase = (px / u) & 3;
    int next = (px / u + 1) * u;
    if (next > end) next = end;
    self.draw_rect(px, top + (phase <= 2 ? phase : 4 - phase) * u, next - px, u, rgb, layout.clip_text);
    px = next;
  }
}

// ============================================================================
// Visual Row Model (0.4.6): folds, narrowing, bounded wrap, scroll_x skipping
// ============================================================================

const sz WRAP_SEG_BYTES       = 4096;
const sz WRAP_SEG_HIDDEN_MAX  = 65536;
const sz WRAP_SEG_BACKTRACK   = 256;
const sz WRAP_CHECKPOINT_STEP = 1024;

// Single source of truth for viewport drawing, hit-testing, cursor/selection,
// gutter, visual motion, and scrolling. `height` and `baseline` are per-row
// (equal to line_h / ascent_px in 0.4.6, ready for per-face scale in 0.4.7).
struct VisualRow
{
  sz line;
  sz byte_start;
  sz byte_end;      // exclusive of '\n' on last row; wrap split byte on non-last row
  int y_top;        // window pixel y (may be < layout.text_y when scroll_y_px > 0)
  int height;       // with `below`
  int below;        // of it, the pictures under the text
  int baseline;
  bool is_first;
  bool is_last;
  bool is_folded;
  bool has_newline;
  sz fold_end_line;
}

struct NarrowBounds
{
  sz start_byte;
  sz end_byte;
  sz start_line;
  sz end_line;
  sz line_count;
}

fn NarrowBounds compute_narrow_bounds(TextBuf* text, bool narrowed, long narrow_start, long narrow_end)
{
  sz len = text.len();
  if (!narrowed)
  {
    sz lines = text.line_count();
    return {
      .start_byte = 0,
      .end_byte = len,
      .start_line = 0,
      .end_line = lines > 0 ? lines - 1 : 0,
      .line_count = lines > 0 ? lines : 1,
    };
  }
  sz s = clamp_sz(narrow_start, 0, len);
  sz e = clamp_sz(narrow_end, s, len);
  sz sl = text.byte_to_line(s);
  sz el = text.byte_to_line(e);
  return {
    .start_byte = s,
    .end_byte = e,
    .start_line = sl,
    .end_line = el,
    .line_count = el - sl + 1,
  };
}

fn sz vis_line_start(TextBuf* text, NarrowBounds* nb, sz line) @inline
{
  if (line == nb.start_line) return nb.start_byte;
  return text.line_to_byte(line);
}

fn sz vis_line_end(TextBuf* text, NarrowBounds* nb, sz line) @inline
{
  if (line >= nb.end_line) return nb.end_byte;
  sz next = text.line_to_byte(line + 1);
  return text.cluster_start(next > 0 ? next - 1 : 0);
}

fn bool vis_line_has_nl(NarrowBounds* nb, sz line) @inline => line < nb.end_line;

// Sorted, coalesced fold ranges [start_line, end_line] with prefix sums of hidden lines.
struct FoldSet
{
  CubFoldRange[] folds;
  sz[] prefix_hidden; // prefix_hidden[i] = total hidden lines in folds[0..i]
}

fn void FoldSet.free(&self)
{
  if (self.folds.len > 0) free(self.folds);
  if (self.prefix_hidden.len > 0) free(self.prefix_hidden);
  *self = {};
}

fn bool FoldSet.is_empty(&self) @inline => self.folds.len == 0;

fn bool fold_range_less(CubFoldRange a, CubFoldRange b) @inline
{
  return a.start_line < b.start_line || (a.start_line == b.start_line && a.end_line < b.end_line);
}

// In-place heapsort: guaranteed O(N log N) worst case on sorted, reversed, or adversarial inputs.
fn void fold_sift_down(CubFoldRange[] arr, sz root, sz end)
{
  while (true)
  {
    sz child = root * 2 + 1;
    if (child >= end) return;
    if (child + 1 < end && fold_range_less(arr[child], arr[child + 1])) child += 1;
    if (!fold_range_less(arr[root], arr[child])) return;
    CubFoldRange swap = arr[root];
    arr[root] = arr[child];
    arr[child] = swap;
    root = child;
  }
}

fn void fold_heapsort(CubFoldRange[] arr)
{
  if (arr.len < 2) return;
  for (sz i = arr.len / 2; i > 0; i--)
  {
    fold_sift_down(arr, i - 1, arr.len);
  }
  for (sz end = arr.len; end > 1; end--)
  {
    CubFoldRange swap = arr[0];
    arr[0] = arr[end - 1];
    arr[end - 1] = swap;
    fold_sift_down(arr, 0, end - 1);
  }
}

fn int FoldSet.set(&self, CubFoldRange* input, int count)
{
  if (count < 0 || (count > 0 && input == null)) return CUB_E_INVALID;
  bool already_sorted = true;
  for (int i = 0; i < count; i++)
  {
    if (input[i].start_line < 0 || input[i].end_line <= input[i].start_line) return CUB_E_RANGE;
    if (i > 0 && fold_range_less(input[i], input[i - 1])) already_sorted = false;
  }
  if (count == 0)
  {
    self.free();
    return CUB_OK;
  }

  CubFoldRange[] tmp = mem::new_array(CubFoldRange, (sz)count);
  mem::copy(tmp.ptr, input, (sz)count * CubFoldRange::size);
  if (!already_sorted) fold_heapsort(tmp);

  // Coalesce overlapping/nested folds: next.start_line <= cur.end_line merges into cur.
  sz m = 0;
  for (sz i = 0; i < tmp.len; i++)
  {
    if (m > 0 && tmp[i].start_line <= tmp[m - 1].end_line)
    {
      if (tmp[i].end_line > tmp[m - 1].end_line) tmp[m - 1].end_line = tmp[i].end_line;
    }
    else
    {
      tmp[m++] = tmp[i];
    }
  }

  CubFoldRange[] out = mem::new_array(CubFoldRange, m);
  sz[] prefix = mem::new_array(sz, m);
  sz acc = 0;
  for (sz i = 0; i < m; i++)
  {
    out[i] = tmp[i];
    acc += (sz)(out[i].end_line - out[i].start_line);
    prefix[i] = acc;
  }
  free(tmp);

  self.free();
  self.folds = out;
  self.prefix_hidden = prefix;
  return CUB_OK;
}

// Index of the last fold with start_line <= line, or -1 if none.
fn long FoldSet.find_le(&self, long line)
{
  if (self.folds.len == 0) return -1;
  sz lo = 0;
  sz hi = self.folds.len;
  while (lo < hi)
  {
    sz mid = lo + (hi - lo) / 2;
    if (self.folds[mid].start_line <= line)
    {
      lo = mid + 1;
    }
    else
    {
      hi = mid;
    }
  }
  return (long)lo - 1;
}

// If `line` is a fold header within [min_line, max_line] with at least one hidden line
// inside [min_line, max_line], returns the effective fold end_line (clamped to max_line).
// Otherwise returns -1.
fn long FoldSet.fold_end_for_line(&self, long line, long min_line, long max_line)
{
  if (self.folds.len == 0 || line < min_line || line >= max_line) return -1;
  long idx = self.find_le(line);
  if (idx < 0) return -1;
  CubFoldRange f = self.folds[(sz)idx];
  if (f.start_line != line) return -1;
  long end = f.end_line < max_line ? f.end_line : max_line;
  return end > line ? end : -1;
}

// If `line` is hidden inside a fold whose start_line >= min_line, returns that fold's
// start_line. Otherwise returns `line`.
fn long FoldSet.visible_header(&self, long line, long min_line)
{
  if (self.folds.len == 0 || line <= min_line) return line;
  long idx = self.find_le(line);
  if (idx < 0) return line;
  CubFoldRange f = self.folds[(sz)idx];
  if (f.start_line >= min_line && line > f.start_line && line <= f.end_line) return f.start_line;
  return line;
}

// Next visible line after `line` within [min_line, max_line]; returns max_line + 1 if past end.
fn long FoldSet.next_visible_line(&self, long line, long min_line, long max_line)
{
  if (line < min_line) return min_line;
  if (line >= max_line) return max_line + 1;
  if (self.folds.len == 0) return line + 1;
  long idx = self.find_le(line);
  if (idx >= 0)
  {
    CubFoldRange f = self.folds[(sz)idx];
    if (f.start_line >= min_line && line >= f.start_line && line <= f.end_line)
    {
      return f.end_line + 1;
    }
  }
  return line + 1;
}

// Previous visible line before `line` within [min_line, max_line]; returns -1 if before min_line.
fn long FoldSet.prev_visible_line(&self, long line, long min_line, long max_line)
{
  if (line <= min_line) return -1;
  long prev = line > max_line ? max_line : line - 1;
  if (prev < min_line) return -1;
  return self.visible_header(prev, min_line);
}

// Number of lines strictly hidden inside [lo, hi] (only folds with start_line >= min_line).
fn sz FoldSet.hidden_count_in(&self, long lo, long hi, long min_line)
{
  if (self.folds.len == 0 || hi <= lo) return 0;
  long first = self.find_le(min_line);
  sz start_i = first >= 0 ? (sz)first : 0;
  if (start_i < self.folds.len && self.folds[start_i].start_line < min_line) start_i += 1;
  long last_idx = self.find_le(hi);
  if (last_idx < (long)start_i) return 0;
  sz end_i = (sz)last_idx;

  // Fast path: interior folds count directly via prefix sums.
  sz total = 0;
  if (end_i > start_i)
  {
    sz inner_end = end_i - 1;
    if (self.folds[start_i].start_line >= lo)
    {
      total += self.prefix_hidden[inner_end] - (start_i > 0 ? self.prefix_hidden[start_i - 1] : 0);
    }
    else
    {
      // Boundary fold at start_i may partially overlap lo.
      CubFoldRange f0 = self.folds[start_i];
      long hs = f0.start_line + 1 > lo ? f0.start_line + 1 : lo;
      long he = f0.end_line < hi ? f0.end_line : hi;
      if (he >= hs) total += (sz)(he - hs + 1);
      if (inner_end > start_i)
      {
        total += self.prefix_hidden[inner_end] - self.prefix_hidden[start_i];
      }
    }
    // Check last fold (may extend past hi).
    CubFoldRange fl = self.folds[end_i];
    long hs = fl.start_line + 1 > lo ? fl.start_line + 1 : lo;
    long he = fl.end_line < hi ? fl.end_line : hi;
    if (he >= hs) total += (sz)(he - hs + 1);
  }
  else
  {
    CubFoldRange f = self.folds[start_i];
    long hs = f.start_line + 1 > lo ? f.start_line + 1 : lo;
    long he = f.end_line < hi ? f.end_line : hi;
    if (he >= hs) total += (sz)(he - hs + 1);
  }
  return total;
}

// Per-view wrap checkpoint cache for the active wrapped line so repeated queries,
// cursor moves, and scrolling on a 10 MB wrapped line stay O(bounded).
struct WrapCache
{
  MeasureKey key;
  sz line_start;
  sz line_end;
  sz[] row_starts;
  sz cp_len;
  sz last_row_start;
  sz last_row_end;
  bool last_row_valid;
}

fn void WrapCache.free_store(&self)
{
  if (self.row_starts.len > 0) free(self.row_starts);
  *self = {};
}

fn void WrapCache.invalidate(&self)
{
  sz[] store = self.row_starts;
  *self = {};
  self.row_starts = store;
}

fn void WrapCache.sync(&self, MeasureKey key, sz line_start, sz line_end)
{
  if (!key.eq(&self.key) || self.line_start != line_start || self.line_end != line_end)
  {
    self.cp_len = 0;
    self.last_row_valid = false;
  }
  self.key = key;
  self.line_start = line_start;
  self.line_end = line_end;
}

fn void WrapCache.push(&self, sz row_start)
{
  if (self.cp_len > 0 && row_start <= self.row_starts[self.cp_len - 1]) return;
  if (self.cp_len >= self.row_starts.len)
  {
    sz new_cap = self.row_starts.len == 0 ? 16 : self.row_starts.len * 2;
    sz[] grown = mem::new_array(sz, new_cap);
    for (sz i = 0; i < self.cp_len; i++) grown[i] = self.row_starts[i];
    if (self.row_starts.len > 0) free(self.row_starts);
    self.row_starts = grown;
  }
  self.row_starts[self.cp_len++] = row_start;
}

// Largest checkpoint in [min_pos, pos] (or strictly < pos when strict == true); returns false if none.
fn bool WrapCache.checkpoint_before(&self, sz min_pos, sz pos, bool strict, sz* out)
{
  if (self.cp_len == 0) return false;
  sz lo = 0;
  sz hi = self.cp_len;
  while (lo < hi)
  {
    sz mid = lo + (hi - lo) / 2;
    bool ok = strict ? (self.row_starts[mid] < pos) : (self.row_starts[mid] <= pos);
    if (ok)
    {
      lo = mid + 1;
    }
    else
    {
      hi = mid;
    }
  }
  if (lo == 0 || self.row_starts[lo - 1] < min_pos) return false;
  *out = self.row_starts[lo - 1];
  return true;
}

fn sz clamp_sz(long v, sz lo, sz hi)
{
  if (v < lo) return lo;
  if (v > hi) return hi;
  return (sz)v;
}

// Reads a single byte from TextBuf.
fn char buf_byte_at(TextBuf* text, sz pos)
{
  ChunkIter it = text.iter_from(pos);
  char[] ch = it.next();
  return ch.len > 0 ? ch[0] : 0;
}

// Snaps `pos` backward to the start of the grapheme cluster containing it (within >= lo).
// A position inside a cluster that starts before lo is returned as is.
fn sz snap_utf8_start(TextBuf* text, sz pos, sz lo)
{
  if (pos <= lo) return lo;
  if (pos >= text.len()) return pos;
  sz cs = text.cluster_start(pos);
  return cs >= lo ? cs : pos;
}

// Deterministic canonical wrap segment boundary k for [line_start, line_end].
// Lines <= WRAP_SEG_BYTES form a single segment [line_start, line_end).
// Backtracks up to WRAP_SEG_BACKTRACK bytes to land after whitespace so prose
// does not split words at segment boundaries.
fn sz wrap_seg_bound(TextBuf* text, sz line_start, sz line_end, sz k)
{
  if (k == 0) return line_start;
  sz line_len = line_end - line_start;
  if (k > line_len / WRAP_SEG_BYTES) return line_end;
  sz raw = line_start + k * WRAP_SEG_BYTES;
  if (raw >= line_end) return line_end;
  sz snapped = snap_utf8_start(text, raw, line_start);
  sz scan_start = snapped > line_start + WRAP_SEG_BACKTRACK ? snapped - WRAP_SEG_BACKTRACK : line_start;
  if (snapped > scan_start)
  {
    sz n = snapped - scan_start;
    char[WRAP_SEG_BACKTRACK] buf;
    text.read(scan_start, buf[:n]);
    for (sz i = n; i > 0; i--)
    {
      char c = buf[i - 1];
      if (c == ' ' || c == '\t') return scan_start + i;
    }
  }
  return snapped;
}

// Whether a segment may end at `pos`: not inside hidden text, which would leave an empty row.
// Longer hidden text is still cut, to keep the walk over one segment short.
fn bool wrap_seg_ends_at(UiConfig* cfg, sz pos)
{
  if (cfg.inl == null) return true;
  HideRange[] hides = cfg.inl.hides;
  sz i = first_hide_from(hides, pos);
  return i >= hides.len || hides[i].start >= pos || hides[i].end - hides[i].start > WRAP_SEG_HIDDEN_MAX;
}

// Returns the canonical segment [seg_start, seg_end) containing `pos` inside [line_start, line_end].
// Segment boundaries depend ONLY on (line_start, line_end, text, hidden text), never on the query position.
fn void wrap_segment_for(TextBuf* text, sz line_start, sz line_end, sz pos, UiConfig* cfg, sz* seg_start, sz* seg_end)
{
  if (line_end - line_start <= WRAP_SEG_BYTES)
  {
    *seg_start = line_start;
    *seg_end = line_end;
    return;
  }
  pos = clamp_sz((long)pos, line_start, line_end);
  sz k = (pos - line_start) / WRAP_SEG_BYTES;
  sz s = wrap_seg_bound(text, line_start, line_end, k);
  while (k > 0 && !wrap_seg_ends_at(cfg, s)) s = wrap_seg_bound(text, line_start, line_end, --k);
  sz next = k + 1;
  sz e = wrap_seg_bound(text, line_start, line_end, next);
  while (e < line_end)
  {
    if (wrap_seg_ends_at(cfg, e))
    {
      if (pos < e) break;
      k = next;
      s = e;
    }
    e = wrap_seg_bound(text, line_start, line_end, ++next);
  }
  if (s == line_end && k > 0)
  {
    e = s;
    do
    {
      s = wrap_seg_bound(text, line_start, line_end, --k);
    }
    while (k > 0 && (s == line_end || !wrap_seg_ends_at(cfg, s)));
  }
  *seg_start = s;
  *seg_end = e;
}

// Start byte of the last cluster strictly before `row_end`, clamped to >= row_start.
fn sz prev_char_in_row(TextBuf* text, sz row_start, sz row_end)
{
  if (row_end <= row_start) return row_start;
  sz p = text.prev_char_boundary(row_end);
  return p < row_start ? row_start : p;
}

fn int Renderer.wrap_width(&self, UiLayout* layout)
{
  int min_w = self.space_adv_px > 1 ? self.space_adv_px : 1;
  return layout.usable_w > min_w ? layout.usable_w : min_w;
}

// The end of the hidden text right after `end`, where the walk stands: it stays on the row
// of the text before it, or a line's hidden tail would get an empty row of its own.
fn sz LineIter.through_hidden(&self, sz end, sz line_end)
{
  while (end < line_end && end >= self.hide_pos && self.next() && self.hidden && self.inl_at != self.start)
  {
    end = self.start + self.n;
  }
  return end < line_end ? end : line_end;
}

// Computes the end byte offset of one visual row starting at `row_start` (<= line_end).
// Breaks after whitespace when a word overflows `wrap_w`; splits long words at cluster
// boundaries (a wide character or combining sequence is never split); always advances
// at least 1 cluster when row_start < line_end.
// `line_ends` says line_end ends the line (not a segment of a long one): the inline text
// there goes with the last character, and moves down with its word when it does not fit.
fn sz Renderer.wrap_row_end(&self, TextBuf* text, sz row_start, sz line_end, int wrap_w, UiConfig* cfg, bool line_ends = true)
{
  if (row_start >= line_end) return line_end;
  int tail = cfg.inl != null && line_ends ? self.inline_width_at(cfg, line_end) : 0;
  LineIter it;
  it.init(self, text, row_start, cfg);
  bool has_break = false;
  sz last_break = row_start;
  while (it.next())
  {
    if (it.start >= line_end) break;
    if (it.cp == '\n') return it.start;
    if (it.cp == '\r') continue;
    sz char_end = it.start + it.n;
    if (char_end > line_end) char_end = line_end;
    bool is_ws = (it.cp == ' ' || it.cp == '\t') && !it.hidden;
    int right = char_end >= line_end ? it.rx + tail : it.rx;
    if (right > wrap_w)
    {
      if (it.start == row_start) return it.through_hidden(char_end, line_end); // always advance >= 1 cluster
      // Break after overflowing whitespace, unless inline text is what does not fit.
      if (is_ws && (cfg.inl == null || (it.cell_x <= wrap_w && (tail == 0 || char_end < line_end))))
      {
        return tail == 0 ? it.through_hidden(char_end, line_end) : char_end;
      }
      if (has_break && last_break > row_start) return last_break;
      return it.start;                            // hard split before the overflowed cluster
    }
    if (is_ws)
    {
      has_break = true;
      last_break = char_end;
    }
    if (char_end >= line_end) return line_end;
  }
  return line_end;
}

// Finds the canonical visual row [out_start, out_end) containing `pos` inside [line_start, line_end].
// Always wraps inside the canonical segment [seg_start, seg_end), so row breaks depend only on
// (line_start, line_end, wrap_w, layout_gen, tab_width) and work stays bounded to <= WRAP_SEG_BYTES.
fn void Renderer.find_wrap_row_containing(&self, TextBuf* text, sz line_start, sz line_end, sz pos,
                                          int wrap_w, UiConfig* cfg, ulong layout_gen, ulong layout_rev,
                                          WrapCache* cache, sz* out_start, sz* out_end)
{
  pos = clamp_sz((long)pos, line_start, line_end);
  if (line_start >= line_end)
  {
    *out_start = line_start;
    *out_end = line_end;
    return;
  }

  if (cache != null)
  {
    cache.sync(make_measure_key(text, layout_gen, layout_rev, cfg, wrap_w), line_start, line_end);
    if (cache.last_row_valid
      && pos >= cache.last_row_start
      && (pos < cache.last_row_end || (cache.last_row_end == line_end && pos == line_end)))
    {
      *out_start = cache.last_row_start;
      *out_end = cache.last_row_end;
      return;
    }
  }

  sz seg_start, seg_end;
  wrap_segment_for(text, line_start, line_end, pos, cfg, &seg_start, &seg_end);

  sz cur = seg_start;
  sz cp;
  if (cache != null && cache.checkpoint_before(seg_start, pos, false, &cp))
  {
    cur = cp;
  }

  sz next_cp = cur + WRAP_CHECKPOINT_STEP;
  while (true)
  {
    sz row_end = self.wrap_row_end(text, cur, seg_end, wrap_w, cfg, seg_end == line_end);
    if (cache != null && cur >= next_cp)
    {
      cache.push(cur);
      while (next_cp <= cur) next_cp += WRAP_CHECKPOINT_STEP;
    }
    if (row_end > pos || row_end >= seg_end)
    {
      *out_start = cur;
      *out_end = row_end;
      if (cache != null)
      {
        cache.last_row_start = cur;
        cache.last_row_end = row_end;
        cache.last_row_valid = true;
      }
      return;
    }
    cur = row_end;
  }
}

// Finds the start byte of the canonical visual row immediately preceding `cur_row_start` on the same line.
// Always wraps inside the canonical segment containing `cur_row_start - 1`.
fn sz Renderer.wrap_prev_row_start(&self, TextBuf* text, sz line_start, sz line_end, sz cur_row_start,
                                    int wrap_w, UiConfig* cfg, ulong layout_gen, ulong layout_rev, WrapCache* cache)
{
  if (cur_row_start <= line_start) return line_start;
  sz os, oe;
  self.find_wrap_row_containing(text, line_start, line_end, cur_row_start - 1, wrap_w, cfg,
    layout_gen, layout_rev, cache, &os, &oe);
  return os;
}

// Skips off-left text on an unwrapped line using PointXCache checkpoints (binary search by rx).
// Returns the byte offset of the first character whose rx > target_x (or line_end).
fn sz Renderer.skip_to_scroll_x(&self, TextBuf* text, sz line_start, sz line_end, int target_x,
                                UiConfig* cfg, ulong layout_gen, ulong layout_rev, PointXCache* cache,
                                int* out_rx, CInt* out_prev)
{
  if (target_x <= 0 || line_start >= line_end)
  {
    *out_rx = 0;
    *out_prev = -1;
    return line_start;
  }

  bool use_cache = cache != null && (line_end - line_start > 512);
  LineIter it;
  sz resume_pos = line_start;

  if (use_cache)
  {
    cache.sync(make_measure_key(text, layout_gen, layout_rev, cfg), line_start);

    // Binary search checkpoints by rx <= target_x.
    sz lo = 0;
    sz hi = cache.cp_len;
    while (lo < hi)
    {
      sz mid = lo + (hi - lo) / 2;
      if (cache.checkpoints[mid].rx <= target_x)
      {
        lo = mid + 1;
      }
      else
      {
        hi = mid;
      }
    }
    if (lo > 0)
    {
      PointXCheckpoint cp = cache.checkpoints[lo - 1];
      it.init_at(self, text, cp.pos, cp.rx, cp.prev, cfg);
      resume_pos = cp.pos;
    }
    else
    {
      it.init(self, text, line_start, cfg);
      resume_pos = line_start;
    }
  }
  else
  {
    it.init(self, text, line_start, cfg);
  }

  sz next_threshold = line_start + POINT_X_CHECKPOINT_STEP;
  if (use_cache)
  {
    sz last_cp_pos = cache.cp_len > 0 ? cache.checkpoints[cache.cp_len - 1].pos : line_start;
    while (next_threshold <= resume_pos || next_threshold <= last_cp_pos)
    {
      next_threshold += POINT_X_CHECKPOINT_STEP;
    }
  }

  while (true)
  {
    int rx_before = it.rx;
    CInt prev_before = it.prev;
    if (!it.next()) break;
    if (it.start >= line_end)
    {
      *out_rx = rx_before;
      *out_prev = prev_before;
      return line_end;
    }
    if (use_cache && it.start >= next_threshold)
    {
      cache.push(it.start, rx_before, prev_before);
      while (next_threshold <= it.start) next_threshold += POINT_X_CHECKPOINT_STEP;
    }
    if (it.rx > target_x)
    {
      *out_rx = rx_before;
      *out_prev = prev_before;
      return it.start;
    }
  }
  *out_rx = it.rx;
  *out_prev = it.prev;
  return line_end;
}

// Pixel x of `pos` measured from `row_start`.
fn int Renderer.point_x_in_row(&self, TextBuf* text, sz row_start, sz pos, UiConfig* cfg)
{
  if (pos <= row_start && cfg.inl == null) return 0;
  LineIter it;
  it.init(self, text, row_start, cfg);
  while (it.next())
  {
    if (it.start >= pos) return it.cell_x;
    if (pos < it.start + it.n) return it.cell_x;
  }
  return it.end_x();
}

// The visual row `point` is drawn in, null when none of `rows` has it.
fn VisualRow* row_of(VisualRow[] rows, TextBuf* text, sz point, bool include_folded)
{
  sz line = include_folded ? text.byte_to_line(point) : 0;
  for (sz ri = 0; ri < rows.len; ri++)
  {
    VisualRow* r = &rows[ri];
    bool on_row;
    if (include_folded && r.is_folded)
    {
      on_row = line == r.line && point >= r.byte_start && point <= r.byte_end;
    }
    else
    {
      on_row = point >= r.byte_start && (point < r.byte_end || (r.is_last && point == r.byte_end));
    }
    if (on_row) return r;
  }
  return null;
}

// Pixel x of `point` in the visual row containing it, offset by line_x; sets out_row.
fn int Renderer.point_x_in_rows(&self, VisualRow[] rows, TextBuf* text, sz point, UiConfig* cfg,
                                int line_x, bool include_folded, VisualRow** out_row)
{
  VisualRow* r = row_of(rows, text, point, include_folded);
  if (out_row != null) *out_row = r;
  return r == null ? 0 : line_x + self.point_x_in_row(text, r.byte_start, point, cfg);
}

// Byte position nearest to x (pixels from row_start) within [row_start, row_end].
// On a non-last wrapped row, clamps to prev_char_in_row so the position stays on that row.
fn sz Renderer.pos_in_row(&self, TextBuf* text, sz row_start, sz row_end, bool is_last, long x, UiConfig* cfg,
                          ulong layout_gen = 0, ulong layout_rev = 0, PointXCache* scroll_x_cache = null, bool skip_left = false)
{
  if (row_start >= row_end) return row_start;
  if (x <= 0) return row_start;

  LineIter it;
  sz pos = row_start;
  if (skip_left && scroll_x_cache != null && x > 512 && (row_end - row_start > 512))
  {
    int rx0;
    CInt prev0;
    sz start = self.skip_to_scroll_x(text, row_start, row_end, (int)x, cfg, layout_gen, layout_rev, scroll_x_cache, &rx0, &prev0);
    pos = start;
    it.init_at(self, text, start, rx0, prev0, cfg);
  }
  else
  {
    it.init(self, text, row_start, cfg);
  }

  while (it.next())
  {
    if (it.start >= row_end || it.cp == '\n') break;
    if (it.cp == '\r') continue;
    if ((x - (long)it.cell_x) * 2 < (long)(it.rx - it.cell_x)) return it.start;
    pos = it.start + it.n;
    if (pos >= row_end) break;
  }
  if (!is_last) return prev_char_in_row(text, row_start, row_end);
  return row_end;
}

// Finds start of trailing whitespace (spaces/tabs) ending at `row_end`, scanning at most
// `max_scan` bytes backward from `row_end`. Returns `row_end` if none.
fn sz find_trailing_ws_start(TextBuf* text, sz row_start, sz row_end)
{
  if (row_end <= row_start) return row_end;
  const sz MAX_SCAN = 1024;
  sz scan_start = row_end - row_start > MAX_SCAN ? row_end - MAX_SCAN : row_start;
  sz last_non_ws = scan_start;
  bool saw_non_ws = false;
  ChunkIter it = text.iter_from(scan_start);
  sz cur = scan_start;
  while (cur < row_end)
  {
    char[] ch = it.next();
    if (ch.len == 0) break;
    sz n = ch.len;
    if (cur + n > row_end) n = row_end - cur;
    for (sz i = 0; i < n; i++)
    {
      char b = ch[i];
      if (b != ' ' && b != '\t')
      {
        last_non_ws = cur + i + 1;
        saw_non_ws = true;
      }
    }
    cur += n;
  }
  if (!saw_non_ws) return scan_start;
  return last_non_ws;
}

// The scrollbar thumb of a view showing `rows`, from logical unfolded lines within the
// narrowed range (O(1), independent of wrapping). False when there is none: all is on screen.
fn bool scrollbar_thumb(VisualRow[] rows, NarrowBounds* nb, FoldSet* folds, UiLayout* layout, int* thumb_y, int* thumb_h)
{
  if (layout.scrollbar_w <= 0 || layout.viewport_h <= 0 || rows.len == 0) return false;
  bool at_top;
  bool at_bot;
  rows_reach(rows, nb.start_line, nb.start_byte, nb.end_line, nb.end_byte, folds, layout.text_y, layout.text_y1,
             &at_top, &at_bot);
  if (at_top && at_bot) return false;

  sz hidden = folds != null ? folds.hidden_count_in((long)nb.start_line, (long)nb.end_line, (long)nb.start_line) : 0;
  sz vis_total = nb.line_count > hidden ? nb.line_count - hidden : 1;
  sz page = layout.visible_lines;
  if (vis_total <= page)
  {
    // Tall or wrapped rows overflow: the page is the lines that end on screen.
    sz shown = 0;
    foreach (&row : rows)
    {
      if (row.is_last && row.y_top >= layout.text_y && row.y_top + row.height <= layout.text_y1) shown++;
    }
    page = shown < 1 ? 1 : (shown >= vis_total && vis_total > 1 ? vis_total - 1 : shown);
  }

  sz top_line = rows[0].line;
  sz hidden_above = folds != null ? folds.hidden_count_in((long)nb.start_line, (long)top_line, (long)nb.start_line) : 0;
  sz rel_top = top_line >= nb.start_line ? (top_line - nb.start_line) : 0;
  if (rel_top >= hidden_above) { rel_top -= hidden_above; } else { rel_top = 0; }

  int h = (int)((sz)layout.viewport_h * page / vis_total);
  int min_h = scale_px(20, g_display_scale);
  if (h < min_h) h = min_h;
  if (h > layout.viewport_h) h = layout.viewport_h;

  // Short rows show more than a page of lines, so the ends come from the rows.
  sz max_scroll = vis_total - page;
  sz scrolled = at_top ? 0 : (at_bot || rel_top > max_scroll ? max_scroll : rel_top);
  int travel = layout.viewport_h - h;
  *thumb_h = h;
  *thumb_y = layout.y0 + (at_bot && !at_top ? travel : (max_scroll > 0 ? (int)((sz)travel * scrolled / max_scroll) : 0));
  return true;
}

const String FOLD_MARKER = " ..."; // after a fold header's text

// ---------------------------------------------------------------------------
// Inline text (inline.c3): the run it is measured and drawn in, widths, drawing.
// ---------------------------------------------------------------------------

// The view's base font with the face's family and style. The face's scale is not applied:
// inline text never changes a row's height. Needs the glyph cache of cfg.font_px.
fn RunFont Renderer.inline_run(&self, Composed* c, UiConfig* cfg, int face)
{
  *c = {};
  c.overlay(face_get(face));
  c.scale = 0.0f;
  return self.run_for(c, cfg.family);
}

// Walks an inline text by codepoint with the cells and advances drawing uses.
struct InlineWalk
{
  Renderer* r;
  RunFont* run;
  String text;
  sz i;
  GraphemeState gs;
  uint cp;
  ushort props;
  int cells;
  int adv;
  int cell_w;
}

fn InlineWalk Renderer.inline_walk(&self, String text, RunFont* run)
{
  return { .r = self, .run = run, .text = text, .cell_w = run.natural ? 0 : self.cell_advance('0', run.size) };
}

fn bool InlineWalk.next(&self)
{
  if (self.i >= self.text.len) return false;
  sz used;
  self.cp = utf8_unit((char[])self.text[self.i..], &used);
  self.i += used;
  self.props = gb_props(self.cp);
  self.cells = self.gs.has_prev ? cluster_join_cells(self.gs.prev, self.props, self.gs.ext) : gb_width(self.props);
  self.gs.consume(self.props);
  if (self.cells == 0)
  {
    self.adv = 0;
  }
  else
  {
    self.adv = self.run.natural ? self.r.run_advance(self.run, (CInt)self.cp) : self.cells * self.cell_w;
  }
  return true;
}

// The width of text in run, or some width >= stop when it is at least that wide.
fn int Renderer.inline_text_width(&self, String text, RunFont* run, int stop)
{
  InlineWalk w = self.inline_walk(text, run);
  int width = 0;
  while (width < stop && w.next()) width += w.adv;
  return width;
}

// The width the AT items [i0, i1), all before one character, take: at most cfg.inline_max.
fn int Renderer.inline_width(&self, UiConfig* cfg, sz i0, sz i1)
{
  int width = 0;
  for (sz i = i0; i < i1 && width < cfg.inline_max; i++)
  {
    InlineItem* item = &cfg.inl.items[i];
    Composed c @noinit;
    RunFont run = self.inline_run(&c, cfg, item.face);
    width += self.inline_text_width(cfg.inl.text_of(item), &run, cfg.inline_max - width);
  }
  return width < cfg.inline_max ? width : cfg.inline_max;
}

// The width of the AT items at exactly pos (the end of a line).
fn int Renderer.inline_width_at(&self, UiConfig* cfg, sz pos)
{
  InlineItem[] at = cfg.inl.at_items();
  return self.inline_width(cfg, first_inline_from(at, pos), first_inline_from(at, pos + 1));
}

// Draws one inline text from x, cut with an ellipsis where it does not end by `limit`.
// Returns the x after what it takes.
fn int Renderer.draw_inline(&self, UiConfig* cfg, UiLayout* layout, InlineItem* item, int x, int limit,
                            int y_top, int row_h, int baseline)
{
  Composed c @noinit;
  RunFont run = self.inline_run(&c, cfg, item.face);
  String text = cfg.inl.text_of(item);
  int room = limit - x;
  if (room <= 0) return x;
  int width = self.inline_text_width(text, &run, room + 1);
  bool cut = width > room;
  if (cut) width = room;

  char[3] bg = c.has_bg ? c.bg : (char[3]){ cfg.bg[0], cfg.bg[1], cfg.bg[2] };
  char[3] fg = c.has_fg ? c.fg : cfg.fg;
  bool has_bg = c.has_bg;
  if (c.inverse)
  {
    char[3] swap = fg;
    fg = bg;
    bg = swap;
    has_bg = true;
  }
  if (has_bg)
  {
    if (c.bg_pill && !c.inverse)
    {
      self.draw_pill_cell(x, y_top, width, row_h, bg, true, true, layout.clip_text);
    }
    else
    {
      self.draw_text_rect_h(x, y_top, width, row_h, bg, layout);
    }
  }
  if (c.underline != NONE)
  {
    self.draw_underline(c.underline, x, width, y_top, c.has_ul_color ? c.ul_color : fg, layout, row_h, baseline);
  }
  if (!self.use_font() || x >= layout.clip_text.x1 || x + width <= layout.clip_text.x0) return x + width;

  const uint ELLIPSIS = 0x2026;
  int ell_w = cut ? self.run_advance(&run, (CInt)ELLIPSIS) : 0;
  InlineWalk w = self.inline_walk(text, &run);
  int pen = x;
  int base_x = x;
  int base_w = 0;
  while (pen < layout.clip_text.x1 && w.next())
  {
    // Cut before the cluster that would leave no room for the ellipsis.
    if (cut && w.cells > 0 && pen + w.adv + ell_w > x + width)
    {
      if (pen + ell_w <= x + width) self.blit_glyph_run((CInt)ELLIPSIS, pen, baseline, fg, layout.clip_text, &run);
      break;
    }
    if (w.cells > 0)
    {
      base_x = pen;
      base_w = w.adv;
    }
    self.draw_cluster_piece(w.cp, w.props, w.cells, pen, base_x, base_w, baseline, fg, layout.clip_text, &run);
    pen += w.adv;
  }
  return x + width;
}

// Draws the AT items [i0, i1) before one character into [x, x + width).
fn void Renderer.draw_inline_group(&self, UiConfig* cfg, UiLayout* layout, sz i0, sz i1, int x, int width,
                                   int y_top, int row_h, int baseline)
{
  int limit = x + width;
  for (sz i = i0; i < i1; i++)
  {
    x = self.draw_inline(cfg, layout, &cfg.inl.items[i], x, limit, y_top, row_h, baseline);
  }
}

// The END items of the line [line_start, line_end] after x, where its text ends on screen:
// each behind a gap, none past the text area. Returns the pos of the item covering hit_x,
// else -1. Drawing and clicks share it.
fn long Renderer.walk_end_items(&self, UiConfig* cfg, UiLayout* layout, sz line_start, sz line_end, int x, int hit_x,
                                bool draw, int y_top = 0, int row_h = 0, int baseline = 0)
{
  InlineItem[] items = cfg.inl.end_items();
  for (sz i = first_inline_from(items, line_start); i < items.len && items[i].pos <= line_end; i++)
  {
    x += self.space_adv_px;
    int room = layout.text_max_x - x;
    if (room <= 0) break;
    int right;
    if (draw)
    {
      right = self.draw_inline(cfg, layout, &items[i], x, layout.text_max_x, y_top, row_h, baseline);
    }
    else
    {
      Composed c @noinit;
      RunFont run = self.inline_run(&c, cfg, items[i].face);
      int width = self.inline_text_width(cfg.inl.text_of(&items[i]), &run, room);
      right = x + (width < room ? width : room);
    }
    if (hit_x >= x && hit_x < right) return (long)items[i].pos;
    x = right;
  }
  return -1;
}

// Draws the visible rows of a view inside its layout. Single source of truth:
// iterates the cached VisualRow[] slice directly.
fn void Renderer.draw_view(&self, VisualRow[] rows, CubViewState* st, TextBuf* text, SpanSet* spans,
                           NarrowBounds* nb, FoldSet* folds, UiConfig* cfg, UiLayout* layout,
                           ulong layout_gen, ulong layout_rev, PointXCache* scroll_x_cache,
                           SpanSet* syntax_spans = null, CubLineMark[] marks = {})
{
  self.ensure_glyph_cache(cfg.font_px);

  UiConfig view_cfg @noinit;
  if (st.cursor_style != 0)
  {
    view_cfg = *cfg;
    view_cfg.cursor_style = st.cursor_style == 2 ? BLOCK : BAR;
    cfg = &view_cfg;
  }

  sz len         = text.len();
  sz point       = clamp_sz(st.point, nb.start_byte, nb.end_byte);
  sz cur_line    = text.byte_to_line(point);
  bool wrapped   = st.wrap != 0;
  int scroll_x   = wrapped ? 0 : (st.scroll_x < 0 ? 0 : st.scroll_x);
  bool cursor_on = layout.active && (layout.flags & CUB_VIEW_HIDE_CURSOR) == 0;
  uint show_ws   = st.show_whitespace;

  bool sel_active = st.mark_active != 0 && st.mark != st.point;
  sz mark         = clamp_sz(st.mark, 0, len);
  sz sel_start    = clamp_sz(st.point, 0, len);
  sz sel_end      = mark;
  if (sel_end < sel_start)
  {
    sz tmp = sel_start;
    sel_start = sel_end;
    sel_end = tmp;
  }

  int line_origin  = layout.text_x - scroll_x;
  bool glyphs      = self.use_font();
  char[3] plain_bg = { cfg.bg[0], cfg.bg[1], cfg.bg[2] };

  Face* ws_face     = (show_ws != 0 || st.fill_column > 0) ? face_get(CUB_FACE_WHITESPACE) : null;
  char[3] ws_fg     = ws_face != null && (ws_face.flags & CUB_FACE_HAS_FG) != 0 ? rgb_of(ws_face.fg) : cfg.gutter_fg;
  char[3] ruler_col = ws_face != null && (ws_face.flags & CUB_FACE_HAS_FG) != 0 ? rgb_of(ws_face.fg) : cfg.mode_line_border;

  // Fill-column 1px vertical ruler (behind text, clipped to clip_text).
  if (st.fill_column > 0)
  {
    int char_w = self.cell_adv_px;
    if (char_w < 1) char_w = 1;
    long rx = (long)line_origin + (long)st.fill_column * (long)char_w;
    if (rx >= layout.clip_text.x0 && rx < layout.clip_text.x1)
    {
      self.draw_rect((int)rx, layout.y0, scale_px(1, g_display_scale), clamp_int((long)layout.text_y1 - (long)layout.y0), ruler_col, layout.clip_text);
    }
  }

  bool has_spans = !spans.is_empty();
  bool has_syntax = syntax_spans != null && !syntax_spans.is_empty();
  SpanCursor sc @noinit;
  SpanCursor syn_sc @noinit;
  if (has_spans && rows.len > 0) sc.init(spans, (long)rows[0].byte_start);
  if (has_syntax && rows.len > 0) syn_sc.init(syntax_spans, (long)rows[0].byte_start);

  bool cursor_drawn = false;
  sz mark_i = 0;

  foreach (&row : rows)
  {
    int y_top = row.y_top;
    int row_h = row.height - row.below;
    int row_baseline = y_top + row.baseline;

    while (mark_i < marks.len && marks[mark_i].line < row.line) mark_i++;
    if (row.is_first && mark_i < marks.len && marks[mark_i].line == row.line)
    {
      Face* mf = face_get(marks[mark_i].face);
      char[3] col = mf != null && (mf.flags & CUB_FACE_HAS_FG) != 0 ? rgb_of(mf.fg) : cfg.gutter_fg;
      int bw = scale_px(3, g_display_scale);
      int bx = layout.text_x - bw - scale_px(1, g_display_scale);
      if (bx < layout.clip_line.x0) bx = layout.clip_line.x0;
      if (bx + bw > layout.clip_line.x1) bw = layout.clip_line.x1 - bx;
      if (bw > 0) self.draw_rect(bx, y_top, bw, row.height, col, layout.clip_line);
    }

    // Current-line highlight covers every visual row of cur_line.
    if (layout.highlight_line && row.line == cur_line)
    {
      int hx = layout.x0 + layout.gutter_w;
      self.draw_rect(hx, y_top, clamp_int((long)layout.text_max_x - (long)hx), row.height, cfg.current_line_bg, layout.clip_line);
    }
    // Gutter line number only on the first visual row of a logical line.
    if (row.is_first)
    {
      self.draw_gutter_number(row.line, cur_line, row_baseline - self.ascent_px, cfg, layout);
    }

    sz row_start = row.byte_start;
    sz row_end   = row.byte_end;
    bool trailing_ws = (show_ws & CUB_WS_TRAILING) != 0 && row.is_last;
    sz trail_start = trailing_ws ? find_trailing_ws_start(text, row_start, row_end) : row_end;

    LineIter it;
    sz iter_start = row_start;
    if (!wrapped && scroll_x > 0 && row_end > row_start)
    {
      int rx0;
      CInt prev0;
      iter_start = self.skip_to_scroll_x(text, row_start, row_end, scroll_x, cfg, layout_gen, layout_rev, scroll_x_cache, &rx0, &prev0);
      it.init_at(self, text, iter_start, rx0, prev0, cfg);
    }
    else
    {
      it.init(self, text, row_start, cfg);
    }

    if (has_spans && iter_start > row_start) sc.init(spans, (long)iter_start);
    if (has_syntax && iter_start > row_start) syn_sc.init(syntax_spans, (long)iter_start);

    // Track rx of the last character strictly before row_end: it.next() advances
    // it.rx before the `start >= row_end` break, which would push eol_x past a
    // narrowed end (or fold/wrap boundary) by one character width.
    int row_rx = it.rx;

    while (it.next())
    {
      sz start = it.start;
      if (start >= row_end) break;
      uint cp = it.cp;
      if (cp == '\r' || cp == '\n') continue;
      row_rx = it.rx;

      bool is_cursor = cursor_on && point >= start && point < start + it.n;
      bool selected  = sel_active && start >= sel_start && start < sel_end;

      if (it.inl_at == start)
      {
        int inl_x = line_origin + it.cell_x - it.inl_w;
        // What shows in place of hidden text is selected with it.
        if (it.hidden && selected) self.draw_text_rect_h(inl_x, y_top, it.inl_w, row_h, cfg.selection, layout);
        self.draw_inline_group(cfg, layout, it.inl_first, it.inl_i, inl_x, it.inl_w, y_top, row_h, row_baseline);
      }
      if (it.hidden)
      {
        if (is_cursor)
        {
          int hh = it.run.height > 0 ? it.run.height : row_h;
          self.draw_cursor(line_origin + it.cell_x, y_top, self.space_adv_px, cfg, layout, hh, row_baseline,
                           self.space_adv_px, it.run.ascent);
          cursor_drawn = true;
        }
        continue;
      }

      Composed* c  = has_spans ? sc.at((long)start) : null;
      Composed* syn_c = has_syntax ? syn_sc.at((long)start) : null;
      Composed merged @noinit;
      if (syn_c != null)
      {
        if (c != null)
        {
          merged = *syn_c;
          merged.overlay_composed(c);
          c = &merged;
        }
        else
        {
          c = syn_c;
        }
      }
      bool control = is_control(cp);
      Composed escaped @noinit;
      if (control)
      {
        escaped = {};
        if (c != null) escaped = *c;
        escaped.overlay(face_get(CUB_FACE_ESCAPE));
        c = &escaped;
      }
      bool span_bg = c != null && c.has_bg && (!selected || c.bg_priority > REGION_PRIORITY);
      int cell_x   = line_origin + it.cell_x;
      int w        = it.rx - it.cell_x;
      bool has_bg  = span_bg || selected;
      char[3] bg   = plain_bg;
      if (span_bg)
      {
        bg = c.bg;
      }
      else if (selected)
      {
        bg = cfg.selection;
      }
      char[3] fg = c != null && c.has_fg ? c.fg : cfg.fg;
      if (c != null && c.inverse)
      {
        char[3] swap = fg;
        fg = bg;
        bg = swap;
        has_bg = true;
      }
    if (has_bg)
    {
      if (span_bg && c.bg_pill && !c.inverse)
      {
        bool round_l = start <= (sz)c.bg_start || start == row_start;
        bool round_r = start + it.n >= (sz)c.bg_end || start + it.n >= row_end;
        self.draw_pill_cell(cell_x, y_top, w, row_h, bg, round_l, round_r, layout.clip_text);
      }
      else
      {
        self.draw_text_rect_h(cell_x, y_top, w, row_h, bg, layout);
      }
    }
    if (c != null && c.underline != NONE)
    {
      self.draw_underline(c.underline, cell_x, w, y_top, c.has_ul_color ? c.ul_color : fg, layout, row_h, row_baseline);
    }
    if (c != null && c.strike) self.draw_strike(cell_x, w, row_baseline, fg, layout.clip_text);
    // The run's font box for the cursor: the layout run when one is live,
    // the paint face's otherwise (mono views), else the row.
    RunFont* run_ptr = &it.run;
    int cursor_h = run_ptr.height > 0 ? run_ptr.height : row_h;
    if (cp == '\t')
    {
      if ((show_ws & CUB_WS_TABS) != 0 || (trailing_ws && start >= trail_start))
      {
        int mid_y = y_top + cursor_h / 2;
        int u = scale_px(1, g_display_scale);
        int inset = scale_px(2, g_display_scale);
        int bx = cell_x + inset;
        int bw = w - 2 * inset;
        if (bw < inset) { bx = cell_x; bw = w > 0 ? w : 1; }
        self.draw_rect(bx, mid_y, bw, u, ws_fg, layout.clip_text);
        if (bw >= 3 * u) self.draw_rect(bx + bw - u, mid_y - inset, u, scale_px(5, g_display_scale), ws_fg, layout.clip_text);
      }
      if (is_cursor)
      {
        self.draw_cursor(cell_x, y_top, self.space_adv_px, cfg, layout, cursor_h, row_baseline, self.space_adv_px, run_ptr.ascent);
        cursor_drawn = true;
      }
    }
    else
    {
      int first_w = control ? self.run_advance(&it.run, '^') : w;
      bool solid = is_cursor && cfg.cursor_style == BLOCK && !self.unfocused;
      if (solid) self.draw_cursor(cell_x, y_top, first_w, cfg, layout, cursor_h, row_baseline, self.space_adv_px, run_ptr.ascent);
      if (glyphs)
      {
        // Draw with the same run LineIter measured with, plus the paint
        // face's bold/italic. The layout run is authoritative for family,
        // size and natural mode, so measure and draw can never disagree.
        RunFont draw_run = it.run;
        if (c != null) draw_run.style = c.style;
        if (c != null && c.family != 0)
        {
          // A face's family draws its own glyphs; advances stay on the
          // main font's cell in a monospace view (run_for handles that),
          // and take the family's own advances in a proportional view.
          draw_run = self.run_for(c, cfg.family);
        }
        char[3] draw_fg = solid ? plain_bg : fg;
        if (control)
        {
          self.blit_glyph_run('^', cell_x, row_baseline, draw_fg, layout.clip_text, &draw_run);
          self.blit_glyph_run(control_letter(cp), cell_x + first_w, row_baseline, fg, layout.clip_text, &draw_run);
        }
        else if (it.single_cp)
        {
          if (w > 0)
          {
            self.blit_glyph_run((CInt)cp, cell_x, row_baseline, draw_fg, layout.clip_text, &draw_run);
            if (cfg.terminal) self.stretch_box(cp, cell_x, row_baseline, y_top, row_h, draw_fg, layout.clip_text, &draw_run);
          }
          else
          {
            self.draw_cluster_piece(cp, gb_props(cp), 0, cell_x, cell_x, 0, row_baseline, draw_fg, layout.clip_text, &draw_run);
          }
        }
        else
        {
          // Multi-codepoint cluster: the measured run decides cells and offsets;
          // draw_run decides the glyph font and style.
          int cell_w = it.run.natural ? 0 : self.cell_advance('0', it.run.size);
          int base_w = it.base_w;
          CharIter ci = text.chars_from(start);
          GraphemeState gs = {};
          uint c2;
          sz cs2;
          sz cl2;
          int off = 0;
          sz end = start + it.n;
          while (ci.next(&c2, &cs2, &cl2) && cs2 < end)
          {
            ushort p2 = gb_props(c2);
            int take = gs.has_prev ? cluster_join_cells(gs.prev, p2, gs.ext) : gb_width(p2);
            self.draw_cluster_piece(c2, p2, take, cell_x + off, cell_x, base_w, row_baseline, draw_fg, layout.clip_text, &draw_run);
            if (!it.run.natural) off += take * cell_w;
            gs.consume(p2);
          }
        }
      }
      if (cp == ' ' && ((show_ws & CUB_WS_SPACES) != 0 || (trailing_ws && start >= trail_start)))
      {
        int u = scale_px(1, g_display_scale);
        int dx = cell_x + w / 2 - u;
        int dy = y_top + cursor_h / 2 - u;
        int ds = scale_px((trailing_ws && start >= trail_start) ? 3 : 2, g_display_scale);
        self.draw_rect(dx, dy, ds, ds, ws_fg, layout.clip_text);
      }
      if (is_cursor && !solid) self.draw_cursor(cell_x, y_top, first_w, cfg, layout, cursor_h, row_baseline, self.space_adv_px, run_ptr.ascent);
      if (is_cursor) cursor_drawn = true;
    }

      if (line_origin + it.rx >= layout.text_max_x) break;
    }

    // End-of-line handling on the last visual row of a logical line.
    if (row.is_last)
    {
      int eol_x = line_origin + row_rx;
      if (cfg.inl != null)
      {
        // Inline text at the line's end: before the newline, the cursor and the selection.
        InlineItem[] at = cfg.inl.at_items();
        sz i0 = first_inline_from(at, row_end);
        sz i1 = first_inline_from(at, row_end + 1);
        int w = self.inline_width(cfg, i0, i1);
        self.draw_inline_group(cfg, layout, i0, i1, eol_x, w, y_top, row_h, row_baseline);
        eol_x += w;
      }
      if (row.has_newline)
      {
        bool selected = sel_active && row_end >= sel_start && row_end < sel_end;
        Composed* c = has_spans ? sc.at((long)row_end) : null;
        bool span_bg = c != null && c.has_bg && (!selected || c.bg_priority > REGION_PRIORITY);
        if (span_bg)
        {
          if (c.bg_extend) self.draw_rect(eol_x, y_top, clamp_int((long)layout.text_max_x - (long)eol_x), row_h, c.bg, layout.clip_text);
        }
        else if (selected)
        {
          self.draw_text_rect_h(eol_x, y_top, self.space_adv_px / 2, row_h, cfg.selection, layout);
        }
      }
      if (cursor_on && !cursor_drawn && point == row_end)
      {
        int eh = it.run.height > 0 ? it.run.height : row_h;
        self.draw_cursor(eol_x, y_top, self.space_adv_px, cfg, layout, eh, row_baseline, self.space_adv_px, it.run.ascent);
        cursor_drawn = true;
      }
      if (row.is_folded)
      {
        Face* ff = face_get(CUB_FACE_FOLD);
        char[3] fold_fg = ff != null && (ff.flags & CUB_FACE_HAS_FG) != 0 ? rgb_of(ff.fg) : cfg.gutter_fg;
        int fold_fam = ff != null ? ff.family : 0;
        uint fold_style = ff != null ? face_style(ff.flags) : 0;
        int mw = self.measure_string(FOLD_MARKER, cfg.font_px);
        if (ff != null && (ff.flags & CUB_FACE_HAS_BG) != 0)
        {
          self.draw_rect(eol_x, y_top, mw, row_h, rgb_of(ff.bg), layout.clip_text);
        }
        self.draw_string(FOLD_MARKER, eol_x, y_top, cfg.font_px, fold_fg, layout.clip_text, fold_fam, fold_style);
        eol_x += mw;
      }
      if (cfg.inl != null && cfg.inl.end_items().len > 0)
      {
        sz line_start = text.line_to_byte(row.line);
        if (line_start < nb.start_byte) line_start = nb.start_byte;
        self.walk_end_items(cfg, layout, line_start, row_end, eol_x, -1, true, y_top, row_h, row_baseline);
      }
      if (row.below > 0)
      {
        int image_y = y_top + row_h;
        sz line_start = text.line_to_byte(row.line);
        foreach (&item : cfg.inl.images)
        {
          Image* image = item.pos < line_start || item.pos > row_end ? null : image_ready(item.id);
          if (image == null) continue;
          self.draw_image(image, line_origin + self.hang_px(cfg, item.pos + 1), image_y + image_gap(), layout.clip_text);
          image_y += image.h + 2 * image_gap();
        }
      }
    }
  }

  // Empty viewport fallback cursor.
  if (cursor_on && !cursor_drawn && rows.len == 0 && point == nb.start_byte)
  {
    self.draw_cursor(layout.text_x, layout.text_y, self.space_adv_px, cfg, layout, self.line_h, layout.text_y + self.ascent_px, self.space_adv_px);
  }

  int thumb_y;
  int thumb_h;
  if (scrollbar_thumb(rows, nb, folds, layout, &thumb_y, &thumb_h))
  {
    self.draw_rect(layout.scrollbar_x, thumb_y, layout.scrollbar_w, thumb_h, cfg.scrollbar_fg, layout.clip_scrollbar);
  }
}

// The prompt sits left of the text origin on the first visible line and does not scroll
// horizontally. Face 0 or an unset face draws it in cfg.fg without a background.
fn void Renderer.draw_prompt(&self, String prompt, int face_id, UiConfig* cfg, UiLayout* layout)
{
  if (prompt.len == 0) return;
  self.ensure_glyph_cache(cfg.font_px);

  char[3] fg = cfg.fg;
  int family = 0;
  uint style = 0;
  Face* f    = face_get(face_id);
  if (f != null)
  {
    family = f.family;
    style = face_style(f.flags);
    if ((f.flags & CUB_FACE_HAS_FG) != 0) fg = rgb_of(f.fg);
    if ((f.flags & CUB_FACE_HAS_BG) != 0)
    {
      self.draw_rect(layout.prompt_x, layout.text_y, clamp_int((long)layout.text_x - (long)layout.prompt_x), self.line_h, rgb_of(f.bg), layout.clip_prompt);
    }
  }
  self.draw_string(prompt, layout.prompt_x, layout.text_y, cfg.font_px, fg, layout.clip_prompt, family, style);
}

const sz MODE_LINE_MAX = 512;

// Appends decimal `v` to out[*w]; false when the whole number does not fit.
fn bool append_mode_uint(char[] out, sz* w, sz v)
{
  char[24] digits;
  sz n = 0;
  while (true)
  {
    digits[n] = (char)('0' + (int)(v % 10));
    n += 1;
    v /= 10;
    if (v == 0) break;
  }
  if (*w + n > out.len) return false;
  while (n > 0)
  {
    n -= 1;
    out[*w] = digits[n];
    *w += 1;
  }
  return true;
}

// Display column (0-based) of `pos` in the line starting at `line_start`: a tab advances
// to the next multiple of tab_width, a cluster takes its cell width (0, 1 or 2).
fn sz display_column(TextBuf* text, sz line_start, sz pos, sz tab_width)
{
  return text.display_column(line_start, pos, tab_width);
}

// Whether `rows` (non-empty) show the start and the end of the range [start, end] in full,
// from the row geometry: tall or wrapped rows can overflow even when the lines would fit.
fn void rows_reach(VisualRow[] rows, sz start_line, sz start_byte, sz end_line, sz end_byte,
                   FoldSet* folds, int text_y, int text_y1, bool* at_top, bool* at_bot)
{
  *at_top = rows[0].line == start_line && rows[0].byte_start == start_byte && rows[0].y_top >= text_y;
  sz last_vis_line = folds != null ? (sz)folds.visible_header((long)end_line, (long)start_line) : end_line;
  *at_bot = false;
  for (sz i = rows.len; i > 0; i--)
  {
    VisualRow* row = &rows[i - 1];
    if (text_y1 > text_y && row.y_top + row.height > text_y1) continue;
    if (row.line > last_vis_line
      || (row.line == last_vis_line && (row.is_last || row.byte_end >= end_byte)))
    {
      *at_bot = true;
    }
    break;
  }
}

// %p: where a view showing `visible_lines` lines from line `scroll_line` sits in the text:
// "All", "Top", "Bot", or the share of the bytes above the view ("1%".."99%", rounded up).
// When `rows` is supplied and the view is wrapped or sub-row scrolled, top/bottom fit is
// checked against the actual VisualRow geometry so "All" is never reported while wrapped
// rows remain off-screen.
fn bool append_mode_position(char[] out, sz* w, TextBuf* text, long scroll_line, sz visible_lines,
                             NarrowBounds* nb = null, FoldSet* folds = null,
                             VisualRow[] rows = {}, int text_y = 0, int text_y1 = 0,
                             bool wrapped = false, long scroll_row_byte = 0, int scroll_y_px = 0)
{
  sz start_line = nb != null ? nb.start_line : 0;
  sz end_line   = nb != null ? nb.end_line : (text != null && text.line_count() > 0 ? text.line_count() - 1 : 0);
  sz start_byte = nb != null ? nb.start_byte : 0;
  sz end_byte   = nb != null ? nb.end_byte : (text != null ? text.len() : 0);
  sz raw_total  = nb != null ? nb.line_count : (text != null ? text.line_count() : 1);
  sz hidden     = (text != null && folds != null) ? folds.hidden_count_in((long)start_line, (long)end_line, (long)start_line) : 0;
  sz total      = raw_total > hidden ? raw_total - hidden : 1;

  sz clamped_line = scroll_line <= (long)start_line ? start_line : ((sz)scroll_line >= end_line ? end_line : (sz)scroll_line);
  sz hidden_above = (text != null && folds != null) ? folds.hidden_count_in((long)start_line, (long)clamped_line, (long)start_line) : 0;
  sz top          = clamped_line >= start_line ? clamped_line - start_line : 0;
  if (top >= hidden_above) { top -= hidden_above; } else { top = 0; }

  bool at_top = top == 0 && scroll_row_byte == 0 && scroll_y_px == 0;
  bool at_bot = top + visible_lines >= total;
  if (rows.len > 0 && text != null)
  {
    // Tall rows can overflow the viewport even in an unwrapped view:
    // trust the actual row geometry over the line count.
    rows_reach(rows, start_line, start_byte, end_line, end_byte, folds, text_y, text_y1, &at_top, &at_bot);
  }

  if (at_top || at_bot)
  {
    String word = !at_top ? "Bot" : at_bot ? "All" : "Top";
    if (word.len > out.len - *w) return false;
    mem::copy(&out[*w], word.ptr, word.len);
    *w += word.len;
    return true;
  }
  sz range_len = end_byte > start_byte ? end_byte - start_byte : 0;
  if (range_len == 0)
  {
    String word = "All";
    if (word.len > out.len - *w) return false;
    mem::copy(&out[*w], word.ptr, word.len);
    *w += word.len;
    return true;
  }
  sz top_byte = rows.len > 0
    ? rows[0].byte_start
    : text.line_to_byte(clamped_line);
  if (top_byte < start_byte) top_byte = start_byte;
  sz above = top_byte - start_byte;
  sz percent = (above * 100 + range_len - 1) / range_len;
  if (percent > 99) percent = 99;
  if (percent < 1) percent = 1;
  if (!append_mode_uint(out, w, percent) || *w >= out.len) return false;
  out[*w] = '%';
  *w += 1;
  return true;
}

// Expands mode-line format codes in `tmpl` into `out` without allocating: %l point
// line (1-based), %c point column (1-based display column, see display_column), %L
// total line count, %p the view's position (append_mode_position), %% a literal '%'.
// Any other %x is literal. A template with no code is returned as is; otherwise the
// result is truncated to fit `out` without splitting a UTF-8 sequence.
fn String expand_mode_line(char[] out, String tmpl, TextBuf* text, long point, int tab_width,
                           long scroll_line, sz visible_lines,
                           NarrowBounds* nb = null, FoldSet* folds = null,
                           VisualRow[] rows = {}, int text_y = 0, int text_y1 = 0,
                           bool wrapped = false, long scroll_row_byte = 0, int scroll_y_px = 0)
{
  bool has_code = false;
  for (sz i = 0; i + 1 < tmpl.len; i++)
  {
    if (tmpl[i] != '%') continue;
    char n = tmpl[i + 1];
    if (n == 'l' || n == 'c' || n == 'L' || n == 'p' || n == '%')
    {
      has_code = true;
      break;
    }
  }
  if (!has_code) return tmpl;

  sz pos = 0;
  if (text != null)
  {
    sz lo = nb != null ? nb.start_byte : 0;
    sz hi = nb != null ? nb.end_byte : text.len();
    pos = clamp_sz(point, lo, hi);
  }

  sz line         = 1;
  sz col          = 1;
  bool have_lc    = false;
  sz total        = 1;
  bool have_total = false;
  sz w            = 0;

  for (sz i = 0; i < tmpl.len; i++)
  {
    char c = tmpl[i];
    if (c == '%' && i + 1 < tmpl.len)
    {
      char n = tmpl[i + 1];
      if (n == '%')
      {
        if (w >= out.len) break;
        out[w] = '%';
        w += 1;
        i += 1;
        continue;
      }
      if (n == 'l' || n == 'c' || n == 'L')
      {
        if (!have_lc && (n == 'l' || n == 'c'))
        {
          if (text != null)
          {
            LineCol lc    = text.byte_to_line_col(pos);
            sz line_start = pos - lc.col;
            if (nb != null && lc.line == nb.start_line && line_start < nb.start_byte)
            {
              line_start = nb.start_byte;
            }
            line = nb != null ? (lc.line - nb.start_line + 1) : (lc.line + 1);
            col = display_column(text, line_start, pos, tab_width > 0 ? (sz)tab_width : 1) + 1;
          }
          have_lc = true;
        }
        if (!have_total && n == 'L')
        {
          if (text != null)
          {
            sz start_line = nb != null ? nb.start_line : 0;
            sz end_line   = nb != null ? nb.end_line : (text.line_count() > 0 ? text.line_count() - 1 : 0);
            sz raw_total  = nb != null ? nb.line_count : text.line_count();
            sz hidden     = folds != null ? folds.hidden_count_in((long)start_line, (long)end_line, (long)start_line) : 0;
            total = raw_total > hidden ? raw_total - hidden : 1;
          }
          have_total = true;
        }
        sz val = n == 'l' ? line : (n == 'c' ? col : total);
        if (!append_mode_uint(out, &w, val)) break;
        i += 1;
        continue;
      }
      if (n == 'p')
      {
        if (!append_mode_position(out, &w, text, scroll_line, visible_lines, nb, folds,
                                  rows, text_y, text_y1, wrapped, scroll_row_byte, scroll_y_px)) break;
        i += 1;
        continue;
      }
    }
    if (w >= out.len) break;
    out[w] = c;
    w += 1;
  }

  // Drop a UTF-8 sequence cut short by the end of `out`.
  if (w > 0)
  {
    sz last = w;
    while (last > 0 && is_utf8_cont(out[last - 1])) last -= 1;
    if (last > 0 && w - (last - 1) < utf8_seq_len(out[last - 1])) w = last - 1;
  }
  return (String)out[:w];
}

// Expands the left and right mode-line templates for a view.
fn void Renderer.mode_line_strings(&self, char[] left_buf, char[] right_buf, String left, String right,
                                   TextBuf* text, long point, int tab_width, long scroll_line, UiLayout* layout,
                                   NarrowBounds* nb, FoldSet* folds, VisualRow[] rows, bool wrapped,
                                   long scroll_row_byte, int scroll_y_px, String* out_left, String* out_right)
{
  *out_left = expand_mode_line(left_buf, left, text, point, tab_width, scroll_line, layout.visible_lines,
                               nb, folds, rows, layout.text_y, layout.text_y1, wrapped, scroll_row_byte, scroll_y_px);
  *out_right = expand_mode_line(right_buf, right, text, point, tab_width, scroll_line, layout.visible_lines,
                                nb, folds, rows, layout.text_y, layout.text_y1, wrapped, scroll_row_byte, scroll_y_px);
}

// Mode line at the bottom of the view. Colors come from face CUB_FACE_MODE_LINE (active)
// or CUB_FACE_MODE_LINE_INACTIVE; unset attributes fall back to the CubUiConfig mode-line
// colors (inactive: bg and gutter_fg). left/right are format templates expanded with
// the view's text, point and scroll position.
fn void Renderer.draw_mode_line(&self, String left, String right, TextBuf* text, long point, long scroll_line,
                                UiConfig* cfg, UiLayout* layout, NarrowBounds* nb = null, FoldSet* folds = null,
                                VisualRow[] rows = {}, bool wrapped = false, long scroll_row_byte = 0, int scroll_y_px = 0)
{
  if (!layout.mode_line) return;
  self.ensure_glyph_cache(cfg.font_px);

  char[MODE_LINE_MAX] left_buf;
  char[MODE_LINE_MAX] right_buf;
  self.mode_line_strings(left_buf[..], right_buf[..], left, right, text, point, cfg.tab_width, scroll_line,
    layout, nb, folds, rows, wrapped, scroll_row_byte, scroll_y_px, &left, &right);

  char[3] bg = cfg.mode_line_bg;
  char[3] fg = cfg.mode_line_fg;
  int family = 0;
  uint style = 0;
  if (!layout.active)
  {
    bg = { cfg.bg[0], cfg.bg[1], cfg.bg[2] };
    fg = cfg.gutter_fg;
  }
  Face* f = face_get(layout.active ? CUB_FACE_MODE_LINE : CUB_FACE_MODE_LINE_INACTIVE);
  if (f != null)
  {
    family = f.family;
    style = face_style(f.flags);
    if ((f.flags & CUB_FACE_HAS_BG) != 0) bg = rgb_of(f.bg);
    if ((f.flags & CUB_FACE_HAS_FG) != 0) fg = rgb_of(f.fg);
  }

  Clip clip = layout.clip_mode;
  int w     = clamp_int((long)layout.x1 - (long)layout.x0);
  self.draw_rect(layout.x0, layout.mode_y, w, layout.mode_h, bg, clip);
  self.draw_rect(layout.x0, layout.mode_y, w, scale_px(1, g_display_scale), cfg.mode_line_border, clip);

  int text_y  = layout.mode_y + scale_px(4, g_display_scale);
  int left_x  = layout.x0 + cfg.pad_x;
  int right_w = self.measure_string(right, cfg.font_px);
  int right_x = layout.x1 - cfg.pad_x - right_w;
  if (right_x < left_x) right_x = left_x;

  self.draw_string(left, left_x, text_y, cfg.font_px, fg, clip.meet({ int::min, int::min, right_x - cfg.pad_x, int::max }), family, style);
  self.draw_string(right, right_x, text_y, cfg.font_px, fg, clip, family, style);
}

// 1 px divider lines on the rect's left and top edges, over everything else in the view.
fn void Renderer.draw_dividers(&self, UiConfig* cfg, UiLayout* layout)
{
  int div = scale_px(1, g_display_scale);
  if ((layout.flags & CUB_VIEW_DIVIDER_LEFT) != 0)
  {
    self.draw_rect(layout.x0, layout.y0, div, clamp_int((long)layout.y1 - (long)layout.y0), cfg.mode_line_border, layout.clip_view);
  }
  if ((layout.flags & CUB_VIEW_DIVIDER_TOP) != 0)
  {
    self.draw_rect(layout.x0, layout.y0, clamp_int((long)layout.x1 - (long)layout.x0), div, cfg.mode_line_border, layout.clip_view);
  }
}

fn void Renderer.draw_echo_line(&self, String text, bool is_error, UiConfig* cfg, UiLayout* layout)
{
  self.ensure_glyph_cache(cfg.font_px);

  self.draw_rect(0, layout.echo_y, self.fb_w, layout.echo_h, cfg.echo_bg);
  if (text.len == 0) return;

  char[3] col = is_error ? cfg.echo_error_fg : cfg.echo_fg;
  self.draw_string(text, cfg.pad_x, layout.echo_y + scale_px(4, g_display_scale), cfg.font_px, col);
}
