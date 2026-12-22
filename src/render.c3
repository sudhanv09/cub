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
  float em_px;     // em size of the main font, matched by other fonts
  int ascent_px;
  int line_h;
  int space_adv_px;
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

fn void Renderer.sync_size(&self, GfxWindow* win)
{
  GfxPoint cur = win.get_size();
  if (cur.x <= 0 || cur.y <= 0 || (cur.x == self.fb_w && cur.y == self.fb_h)) return;
  // On failure keep drawing into the old framebuffer; the size check retries next frame.
  if (catch self.alloc_fb(cur.x, cur.y, win)) return;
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
    return;
  }
  if (self.main == 0)
  {
    self.scale = 0.0f;
    int h = pixel_size >= 1.0f ? (int)pixel_size : 1;
    self.line_h = h + self.line_spacing;
    self.ascent_px = h * 4 / 5;
    self.space_adv_px = pixel_size >= 2.0f ? (int)(pixel_size / 2.0f) : 1;
    return;
  }

  StbttFontInfo* info = &g_fonts[self.main - 1].font.info;
  self.scale = stbtt_scale_for_pixel_height(info, pixel_size);
  self.em_px = self.scale / stbtt_scale_for_mapping_em_to_pixels(info, 1.0f);

  CInt ascent, descent, line_gap;
  stbtt_get_font_vmetrics(info, &ascent, &descent, &line_gap);
  self.ascent_px = (int)((float)ascent * self.scale);
  int font_h = (int)((float)(ascent - descent + line_gap) * self.scale);

  CInt space_adv, space_lsb;
  stbtt_get_codepoint_hmetrics(info, ' ', &space_adv, &space_lsb);
  self.space_adv_px = (int)((float)space_adv * self.scale);
  if (self.ascent_px < 1) self.ascent_px = 1;
  if (font_h < 1) font_h = 1;
  self.line_h = font_h + self.line_spacing;
  if (self.space_adv_px < 1) self.space_adv_px = 1;
}

fn CInt clamp_cp(CInt cp) @inline => cp < 0 || cp > (CInt)MAX_CODEPOINT ? (CInt)REPLACEMENT_CHAR : cp;

// The cached glyph of cp from the font in `slot` at the current size. Its advance
// is the cell layout gives cp (the main font's), so layout never depends on which
// font draws it. Any other font is rasterised at the main font's em size,
// narrowed into the cell when wider and centred when narrower, on the shared
// baseline.
fn CachedGlyph* Renderer.get_glyph(&self, int slot, CInt cp)
{
  CachedGlyph* g = g_fonts[slot].glyph(self.cached_px, cp);
  if (g.loaded) return g;

  CInt advance, lsb;
  stbtt_get_codepoint_hmetrics(&g_fonts[self.main - 1].font.info, cp, &advance, &lsb);
  g.loaded = true;
  g.advance_px = (int)((float)advance * self.scale);

  StbttFontInfo* info = &g_fonts[slot].font.info;
  float scale_x = self.scale;
  float scale_y = self.scale;
  int shift = 0;
  if (slot != self.main - 1)
  {
    scale_y = stbtt_scale_for_mapping_em_to_pixels(info, self.em_px);
    scale_x = scale_y;
    CInt own, own_lsb;
    stbtt_get_codepoint_hmetrics(info, cp, &own, &own_lsb);
    int width = (int)((float)own * scale_y);
    if (width > g.advance_px + 1 && g.advance_px > 0)
    {
      scale_x = (float)g.advance_px / (float)own;
    }
    else if (width < g.advance_px - 1)
    {
      shift = (g.advance_px - width) / 2;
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

// Horizontal advance of one codepoint (the fixed cell width without glyphs).
fn int Renderer.advance(&self, CInt cp)
{
  return self.use_font() ? self.get_glyph(self.main - 1, clamp_cp(cp)).advance_px : self.space_adv_px;
}

// Width of the two cells "^X" of a control character.
fn int Renderer.control_width(&self, uint cp) => self.advance('^') + self.advance(control_letter(cp));

fn int Renderer.kern(&self, CInt prev, CInt cp)
{
  if (prev < 0 || !self.use_font()) return 0;
  return (int)((float)stbtt_get_codepoint_kern_advance(&g_fonts[self.main - 1].font.info, prev, cp) * self.scale);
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

// Walks characters measuring their cells in pixels from the line origin. Tabs run to the
// next stop measured from the line origin; '\r' and '\n' have no width; other control
// characters take the two cells of "^X"; glyph advances include kerning against the
// previous character. draw_view, point_x and pos_in_line all
// step with it, so drawing, cursor x and hit testing always agree.
struct LineIter
{
  Renderer* r;
  CharIter chars;
  int tab_stop;
  CInt prev;
  uint cp;    // current character
  sz start;   // its first byte
  sz n;       // its length in bytes
  int cell_x; // start of its cell
  int rx;     // end of its cell
}

// Starts at `pos`, which must begin a line.
fn void LineIter.init(&self, Renderer* r, TextBuf* text, sz pos, UiConfig* cfg)
{
  r.ensure_glyph_cache(cfg.font_px);
  *self = { .r = r, .tab_stop = r.tab_stop(cfg) };
  self.restart(text, pos);
}

// Continues at the line starting at `pos`.
fn void LineIter.restart(&self, TextBuf* text, sz pos)
{
  self.chars = text.chars_from(pos);
  self.new_line();
}

// Starts mid-line at `pos`, continuing with the accumulated rx and kerning
// predecessor of a previous walk that stopped there.
fn void LineIter.init_at(&self, Renderer* r, TextBuf* text, sz pos, int rx, CInt prev, UiConfig* cfg)
{
  r.ensure_glyph_cache(cfg.font_px);
  *self = { .r = r, .tab_stop = r.tab_stop(cfg), .prev = prev, .rx = rx };
  self.chars = text.chars_from(pos);
}

// The next character starts a new line (call after a '\n').
fn void LineIter.new_line(&self) @inline
{
  self.rx = 0;
  self.prev = -1;
}

fn bool LineIter.next(&self)
{
  if (!self.chars.next(&self.cp, &self.start, &self.n)) return false;
  uint cp = self.cp;
  if (cp == '\r' || cp == '\n')
  {
    self.cell_x = self.rx;
    return true;
  }
  if (cp == '\t')
  {
    self.cell_x = self.rx;
    self.rx = (self.rx / self.tab_stop + 1) * self.tab_stop;
    self.prev = -1;
    return true;
  }
  if (is_control(cp))
  {
    self.cell_x = self.rx;
    self.rx += self.r.control_width(cp);
    self.prev = -1;
    return true;
  }
  self.rx += self.r.kern(self.prev, (CInt)cp);
  self.cell_x = self.rx;
  self.rx += self.r.advance((CInt)cp);
  self.prev = (CInt)cp;
  return true;
}

// Pixel x of byte position `point` measured from the start of its line.
fn int Renderer.point_x(&self, TextBuf* text, sz point, UiConfig* cfg)
{
  LineCol lc = text.byte_to_line_col(point);
  LineIter it;
  it.init(self, text, point - lc.col, cfg);
  while (it.next())
  {
    if (it.start >= point) return it.cell_x;
  }
  return it.rx;
}

const sz POINT_X_CHECKPOINT_STEP = 256;
const sz POINT_X_CHECKPOINT_INIT_CAP = 8;

struct PointXCheckpoint
{
  sz pos;
  int rx;
  CInt prev;
}

// Walk state cached at byte `pos` on the line starting at `line_start`: the next
// character starts at `pos`, with rx and kerning predecessor `prev`. Checkpoints
// record the same state every 256 bytes of a long line so backward moves and
// edits at the point can resume near the point instead of at the line start.
struct PointXCache
{
  TextBuf* text;
  ulong edits;
  ulong layout_gen;
  sz line_start;
  sz pos;
  int rx;
  CInt prev;
  PointXCheckpoint[] checkpoints; // len is capacity; cp_len entries are used
  sz cp_len;
  TextBuf* cps_text;
  ulong cps_edits;
  ulong cps_layout_gen;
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

// Incremental point_x. Resumes from the cached walk state when it is usable, else
// from the last valid checkpoint at or before `point`, else from the line start.
// Checkpoints stay valid for the same text, layout and line; after one edit only
// the prefix up to the edit remains, and any other change drops them. Always stores
// the new walk state and records missing checkpoints passed on the way.
fn int Renderer.point_x_cached(&self, TextBuf* text, sz point, UiConfig* cfg, ulong layout_gen, PointXCache* cache)
{
  LineCol lc    = text.byte_to_line_col(point);
  sz line_start = point - lc.col;

  if (cache.cps_text != text || cache.cps_layout_gen != layout_gen || cache.cps_line_start != line_start)
  {
    cache.cp_len = 0;
  }
  else if (cache.cps_edits != text.edits)
  {
    if (cache.cps_edits < text.edits && text.edits - cache.cps_edits == 1)
    {
      while (cache.cp_len > 0 && cache.checkpoints[cache.cp_len - 1].pos > text.last_edit_pos)
      {
        cache.cp_len -= 1;
      }
    }
    else
    {
      cache.cp_len = 0;
    }
  }
  cache.cps_text = text;
  cache.cps_edits = text.edits;
  cache.cps_layout_gen = layout_gen;
  cache.cps_line_start = line_start;

  LineIter it;
  bool reuse = cache.text == text
    && cache.layout_gen == layout_gen
    && cache.line_start == line_start
    && point >= cache.pos
    && (cache.edits == text.edits
      || (cache.edits < text.edits && text.edits - cache.edits == 1 && text.last_edit_pos >= cache.pos));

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
    if (it.start >= point)
    {
      cache.text = text;
      cache.edits = text.edits;
      cache.layout_gen = layout_gen;
      cache.line_start = line_start;
      cache.pos = it.start;
      cache.rx = rx_before;
      cache.prev = prev_before;
      return it.cell_x;
    }
    pos = it.start + it.n;
  }

  cache.text = text;
  cache.edits = text.edits;
  cache.layout_gen = layout_gen;
  cache.line_start = line_start;
  cache.pos = pos;
  cache.rx = it.rx;
  cache.prev = it.prev;
  return it.rx;
}

// Byte position of the character boundary nearest to x (pixels from the line
// origin) on the line starting at line_start. Right half of a glyph -> after it;
// past the end of the line -> the line end (before '\n' or at end of text).
fn sz Renderer.pos_in_line(&self, TextBuf* text, sz line_start, long x, UiConfig* cfg)
{
  LineIter it;
  it.init(self, text, line_start, cfg);
  sz pos = line_start;
  while (it.next())
  {
    if (it.cp == '\n') return it.start;
    if ((x - (long)it.cell_x) * 2 < (long)(it.rx - it.cell_x)) return it.start;
    pos = it.start + it.n;
  }
  return pos;
}

const Clip NO_CLIP = { int::min, int::min, int::max, int::max };

fn Clip Renderer.bound(&self, Clip clip) @inline => clip.meet({ 0, 0, self.fb_w, self.fb_h });

// Needs a font (use_font). `family` 0 is the default family.
fn void Renderer.blit_glyph(&self, CInt cp, int cursor_x, int baseline, char[3] fg_rgb, Clip clip = NO_CLIP, int family = 0, uint style = 0)
{
  cp = clamp_cp(cp);
  CachedGlyph* g = self.get_glyph(font_source(family, style, cp), cp);
  if (g.w <= 0 || g.h <= 0) return;

  int gx0 = cursor_x + g.x0;
  int gy0 = baseline + g.y0;
  Clip c  = self.bound(clip).meet({ gx0, gy0, gx0 + g.w, gy0 + g.h });

  uint fg         = 0xFF000000 | ((uint)fg_rgb[0] << 16) | ((uint)fg_rgb[1] << 8) | (uint)fg_rgb[2];
  bool raw        = self.raw_blend;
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

fn int Renderer.measure_string(&self, String text, float pixel_size)
{
  self.ensure_glyph_cache(pixel_size);
  int w        =  0;
  CInt prev_cp = -1;
  sz i         =  0;
  while (i < text.len)
  {
    CInt cp = (CInt)utf8_next(text, &i);
    if (is_control((uint)cp))
    {
      w += self.control_width((uint)cp);
      prev_cp = -1;
      continue;
    }
    w += self.kern(prev_cp, cp) + self.advance(cp);
    prev_cp = cp;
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

  while (i < text.len)
  {
    CInt cp = (CInt)utf8_next(text, &i);
    if (is_control((uint)cp))
    {
      Face* esc = face_get(CUB_FACE_ESCAPE);
      char[3] fg = esc != null && (esc.flags & CUB_FACE_HAS_FG) != 0 ? rgb_of(esc.fg) : fg_rgb;
      self.blit_glyph('^', cursor_x, baseline, fg, clip, family, style);
      cursor_x += self.advance('^');
      CInt letter = control_letter((uint)cp);
      self.blit_glyph(letter, cursor_x, baseline, fg, clip, family, style);
      cursor_x += self.advance(letter);
      prev_cp = -1;
      continue;
    }
    cursor_x += self.kern(prev_cp, cp);
    self.blit_glyph(cp, cursor_x, baseline, fg_rgb, clip, family, style);
    cursor_x += self.advance(cp);
    prev_cp = cp;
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

// One line-high rect clipped to the text area.
fn void Renderer.draw_text_rect(&self, int x, int y, int w, char[3] rgb, UiLayout* layout)
{
  self.draw_rect(x, y, w, self.line_h, rgb, layout.clip_text);
}

// A block or bar, or a hollow box for either style while the window lacks focus.
fn void Renderer.draw_cursor(&self, int x, int y_top, int cell_w, UiConfig* cfg, UiLayout* layout)
{
  int cell = cell_w > 2 ? cell_w : self.space_adv_px;
  if (self.unfocused)
  {
    self.draw_rect(x, y_top, cell, 1, cfg.cursor, layout.clip_text);
    self.draw_rect(x, y_top + self.line_h - 1, cell, 1, cfg.cursor, layout.clip_text);
    self.draw_text_rect(x, y_top, 1, cfg.cursor, layout);
    self.draw_text_rect(x + cell - 1, y_top, 1, cfg.cursor, layout);
    return;
  }
  self.draw_text_rect(x, y_top, cfg.cursor_style == BLOCK ? cell : 2, cfg.cursor, layout);
}

// Underline under one cell, kept inside the line. LINE is a 1 px row 2 px below the
// baseline; WAVY a zigzag of 2 px amplitude and 4 px period, phased on window x so
// adjacent cells join up.
fn void Renderer.draw_underline(&self, UlStyle style, int x, int w, int y_top, char[3] rgb, UiLayout* layout)
{
  int last = y_top + self.line_h - 1;
  if (style == LINE)
  {
    int y = y_top + self.ascent_px + 2;
    self.draw_rect(x, y < last ? y : last, w, 1, rgb, layout.clip_text);
    return;
  }
  int top = y_top + self.ascent_px + 1;
  if (top > last - 2) top = last - 2;
  if (top < y_top) top = y_top;
  for (int px = x; px < x + w; px++)
  {
    int phase = px & 3;
    self.draw_rect(px, top + (phase <= 2 ? phase : 4 - phase), 1, 1, rgb, layout.clip_text);
  }
}

// Current-line background and gutter number for one visible line.
fn void Renderer.draw_line_chrome(&self, sz line_idx, sz cur_line, int y_top, UiConfig* cfg, UiLayout* layout)
{
  if (layout.highlight_line && line_idx == cur_line)
  {
    int x = layout.x0 + layout.gutter_w;
    self.draw_rect(x, y_top, clamp_int((long)layout.text_max_x - (long)x), self.line_h, cfg.current_line_bg, layout.clip_line);
  }
  self.draw_gutter_number(line_idx, cur_line, y_top, cfg, layout);
}

fn sz clamp_sz(long v, sz lo, sz hi)
{
  if (v < lo) return lo;
  if (v > hi) return hi;
  return (sz)v;
}

// Draws the visible part of a view inside its layout: line backgrounds, gutter, spans,
// selection, text, cursor (active views only) and scrollbar.
//
// Stacking per cell, bottom to top: current-line highlight, selection (priority
// REGION_PRIORITY) or span bg (a span above the region wins), underline, cursor.
// Control characters take the escape face over their spans.
fn void Renderer.draw_view(&self, CubViewState* st, TextBuf* text, SpanSet* spans, UiConfig* cfg, UiLayout* layout)
{
  self.ensure_glyph_cache(cfg.font_px);

  sz total_lines = text.line_count();
  sz len         = text.len();
  sz point       = clamp_sz(st.point, 0, len);
  sz scroll_line = clamp_sz(st.scroll_line, 0, total_lines - 1);
  int scroll_x   = st.scroll_x < 0 ? 0 : st.scroll_x;
  sz cur_line    = text.byte_to_line(point);
  bool cursor_on = layout.active && (layout.flags & CUB_VIEW_HIDE_CURSOR) == 0;

  bool sel_active = st.mark_active != 0 && st.mark != st.point;
  sz mark         = clamp_sz(st.mark, 0, len);
  sz sel_start    = point < mark ? point : mark;
  sz sel_end      = point < mark ? mark : point;

  int line_origin  = layout.text_x - scroll_x;
  bool glyphs      = self.use_font();
  char[3] plain_bg = { cfg.bg[0], cfg.bg[1], cfg.bg[2] };

  sz line_idx = scroll_line;
  int y_top   = layout.text_y;

  self.draw_line_chrome(line_idx, cur_line, y_top, cfg, layout);

  sz byte_pos = text.line_to_byte(scroll_line);

  bool has_spans = !spans.is_empty();
  SpanCursor sc @noinit;
  if (has_spans) sc.init(spans, (long)byte_pos);

  bool cursor_drawn = false;
  LineIter it;
  it.init(self, text, byte_pos, cfg);
  while (it.next())
  {
    sz start = it.start;
    uint cp  = it.cp;
    byte_pos = start + it.n;
    if (cp == '\r') continue;

    // Cursor, selection and spans are tested at the character's first byte.
    bool is_cursor = cursor_on && start == point;
    bool selected  = sel_active && start >= sel_start && start < sel_end;

    Composed* c  = has_spans ? sc.at((long)start) : null;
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

    bool newline = cp == '\n';
    if (newline)
    {
      if (span_bg)
      {
        if (c.bg_extend) self.draw_rect(cell_x, y_top, clamp_int((long)layout.text_max_x - (long)cell_x), self.line_h, c.bg, layout.clip_text);
      }
      else if (selected)
      {
        self.draw_text_rect(cell_x, y_top, self.space_adv_px / 2, cfg.selection, layout);
      }
      if (is_cursor)
      {
        self.draw_cursor(cell_x, y_top, self.space_adv_px, cfg, layout);
        cursor_drawn = true;
      }
    }
    else
    {
      int w       = it.rx - it.cell_x;
      bool has_bg = span_bg || selected;
      char[3] bg  = plain_bg;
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
      if (has_bg) self.draw_text_rect(cell_x, y_top, w, bg, layout);
      if (c != null && c.underline != NONE)
      {
        self.draw_underline(c.underline, cell_x, w, y_top, c.has_ul_color ? c.ul_color : fg, layout);
      }

      if (cp == '\t')
      {
        if (is_cursor)
        {
          self.draw_cursor(cell_x, y_top, self.space_adv_px, cfg, layout);
          cursor_drawn = true;
        }
      }
      else
      {
        // The cursor sits on the first cell of a "^X" pair, as in Emacs.
        int first_w = control ? self.advance('^') : w;
        bool solid = is_cursor && cfg.cursor_style == BLOCK && !self.unfocused;
        if (solid) self.draw_cursor(cell_x, y_top, first_w, cfg, layout);
        if (glyphs)
        {
          int family = c != null ? c.family : 0;
          uint style = c != null ? c.style : 0;
          int baseline = y_top + self.ascent_px;
          self.blit_glyph(control ? '^' : (CInt)cp, cell_x, baseline, solid ? plain_bg : fg, layout.clip_text, family, style);
          if (control) self.blit_glyph(control_letter(cp), cell_x + first_w, baseline, fg, layout.clip_text, family, style);
        }
        if (is_cursor && !solid) self.draw_cursor(cell_x, y_top, first_w, cfg, layout);
        if (is_cursor) cursor_drawn = true;
      }
    }

    // A newline starts the next line; so does running past the right edge, in which
    // case the rest of this line is skipped.
    bool off_right = !newline && line_origin + it.rx >= layout.text_max_x;
    if (!newline && !off_right) continue;

    line_idx += 1;
    if (off_right)
    {
      if (line_idx >= total_lines) break;
      byte_pos = text.line_to_byte(line_idx);
      it.restart(text, byte_pos);
    }
    else
    {
      it.new_line();
    }
    y_top += self.line_h;
    if (y_top >= layout.text_y1) break;
    self.draw_line_chrome(line_idx, cur_line, y_top, cfg, layout);
  }

  if (cursor_on && !cursor_drawn && byte_pos == point && y_top < layout.text_y1)
  {
    self.draw_cursor(line_origin + it.rx, y_top, self.space_adv_px, cfg, layout);
  }

  // Thin right-edge scrollbar when content exceeds the viewport.
  if (layout.scrollbar_w > 0 && total_lines > layout.visible_lines && layout.viewport_h > 0)
  {
    int thumb_h = (int)((sz)layout.viewport_h * layout.visible_lines / total_lines);
    if (thumb_h < 20) thumb_h = 20;
    if (thumb_h > layout.viewport_h) thumb_h = layout.viewport_h;

    sz max_scroll = total_lines - layout.visible_lines;
    sz clamped    = scroll_line > max_scroll ? max_scroll : scroll_line;
    int thumb_y   = layout.y0 + (max_scroll > 0 ? (int)((sz)(layout.viewport_h - thumb_h) * clamped / max_scroll) : 0);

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
// to the next multiple of tab_width, every other character takes one column.
fn sz display_column(TextBuf* text, sz line_start, sz pos, sz tab_width)
{
  sz col       = 0;
  sz left      = pos - line_start;
  ChunkIter it = text.iter_from(line_start);
  while (left > 0)
  {
    char[] chunk = it.next();
    if (chunk.len == 0) break;
    if (chunk.len > left) chunk = chunk[:left];
    foreach (c : chunk)
    {
      if (c == '\t')
      {
        col += tab_width - col % tab_width;
      }
      else if (!is_utf8_cont(c))
      {
        col += 1;
      }
    }
    left -= chunk.len;
  }
  return col;
}

// %p: where a view showing `visible_lines` lines from line `scroll_line` sits in the text:
// "All", "Top", "Bot", or the share of the bytes above the view ("1%".."99%", rounded up).
fn bool append_mode_position(char[] out, sz* w, TextBuf* text, long scroll_line, sz visible_lines)
{
  sz total  = text != null ? text.line_count() : 1;
  sz top    = scroll_line <= 0 ? 0 : (sz)scroll_line >= total ? total - 1 : (sz)scroll_line;
  bool end  = top + visible_lines >= total;
  if (top == 0 || end)
  {
    String word = top > 0 ? "Bot" : end ? "All" : "Top";
    if (word.len > out.len - *w) return false;
    mem::copy(&out[*w], word.ptr, word.len);
    *w += word.len;
    return true;
  }
  sz len     = text.len();
  sz percent = (text.line_to_byte(top) * 100 + len - 1) / len;
  if (percent > 99) percent = 99;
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
                           long scroll_line, sz visible_lines)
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
  if (text != null && point > 0)
  {
    sz len = text.len();
    pos = (sz)point < len ? (sz)point : len;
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
            line = lc.line + 1;
            col = display_column(text, line_start, pos, tab_width > 0 ? (sz)tab_width : 1) + 1;
          }
          have_lc = true;
        }
        if (!have_total && n == 'L')
        {
          if (text != null) total = text.line_count();
          have_total = true;
        }
        sz val = n == 'l' ? line : (n == 'c' ? col : total);
        if (!append_mode_uint(out, &w, val)) break;
        i += 1;
        continue;
      }
      if (n == 'p')
      {
        if (!append_mode_position(out, &w, text, scroll_line, visible_lines)) break;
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

// Mode line at the bottom of the view. Colors come from face CUB_FACE_MODE_LINE (active)
// or CUB_FACE_MODE_LINE_INACTIVE; unset attributes fall back to the CubUiConfig mode-line
// colors (inactive: bg and gutter_fg). left/right are format templates expanded with
// the view's text, point and scroll position.
fn void Renderer.draw_mode_line(&self, String left, String right, TextBuf* text, long point, long scroll_line,
                                UiConfig* cfg, UiLayout* layout)
{
  if (!layout.mode_line) return;
  self.ensure_glyph_cache(cfg.font_px);

  char[MODE_LINE_MAX] left_buf;
  char[MODE_LINE_MAX] right_buf;
  left = expand_mode_line(left_buf[..], left, text, point, cfg.tab_width, scroll_line, layout.visible_lines);
  right = expand_mode_line(right_buf[..], right, text, point, cfg.tab_width, scroll_line, layout.visible_lines);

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
  self.draw_rect(layout.x0, layout.mode_y, w, 1, cfg.mode_line_border, clip);

  int text_y  = layout.mode_y + 4;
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
  if ((layout.flags & CUB_VIEW_DIVIDER_LEFT) != 0)
  {
    self.draw_rect(layout.x0, layout.y0, 1, clamp_int((long)layout.y1 - (long)layout.y0), cfg.mode_line_border, layout.clip_view);
  }
  if ((layout.flags & CUB_VIEW_DIVIDER_TOP) != 0)
  {
    self.draw_rect(layout.x0, layout.y0, clamp_int((long)layout.x1 - (long)layout.x0), 1, cfg.mode_line_border, layout.clip_view);
  }
}

fn void Renderer.draw_echo_line(&self, String text, bool is_error, UiConfig* cfg, UiLayout* layout)
{
  self.ensure_glyph_cache(cfg.font_px);

  self.draw_rect(0, layout.echo_y, self.fb_w, layout.echo_h, cfg.echo_bg);
  if (text.len == 0) return;

  char[3] col = is_error ? cfg.echo_error_fg : cfg.echo_fg;
  self.draw_string(text, cfg.pad_x, layout.echo_y + 4, cfg.font_px, col);
}
