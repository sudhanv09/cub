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
  int cell_adv_px; // one display cell: the main font's advance for '0'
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
    self.cell_adv_px = self.space_adv_px;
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
  int cells = cp >= 0 ? gb_width(gb_props((uint)cp)) : 1;
  int target = (int)((float)advance * self.scale);
  if (cells == 2)
  {
    target = 2 * self.cell_adv_px;
  }
  else if (cells == 0)
  {
    target = 0;
  }
  else if (target <= 0)
  {
    target = self.cell_adv_px;
  }
  g.advance_px = target;

  StbttFontInfo* info = &g_fonts[slot].font.info;
  float scale_x = self.scale;
  float scale_y = self.scale;
  int shift = 0;
  if (slot != self.main - 1)
  {
    scale_y = stbtt_scale_for_mapping_em_to_pixels(info, self.em_px);
    scale_x = scale_y;
  }
  // Zero-width marks keep the font's own shape at its own origin; a nonzero cell
  // target may narrow or centre a glyph into its cells.
  if (cells != 0 && (slot != self.main - 1 || cells != 1))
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

// Horizontal advance of one codepoint (the fixed cell width without glyphs).
fn int Renderer.advance(&self, CInt cp)
{
  return self.use_font() ? self.get_glyph(self.main - 1, clamp_cp(cp)).advance_px : self.space_adv_px;
}

// Advance of a whole cluster: a single one-cell character keeps the main font's
// advance for its glyph; wide and multi-codepoint clusters take whole cells.
fn int Renderer.cluster_advance_px(&self, uint cp, int cells, bool single_cp) @inline
{
  if (cells == 0) return 0;
  if (cells == 1 && single_cp) return self.advance((CInt)cp);
  return cells * self.cell_adv_px;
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

// Walks grapheme clusters measuring their cells in pixels from the line origin. Tabs
// run to the next stop measured from the line origin; '\r' and '\n' have no width;
// other control characters take the two cells of "^X"; a cluster takes its display
// cells (0, 1 or 2) except that a single one-cell codepoint keeps the main font's
// advance and kerning against the previous character. draw_view, point_x and
// pos_in_line all step with it, so drawing, cursor x and hit testing always agree.
struct LineIter
{
  Renderer* r;
  ClusterIter chars;
  int tab_stop;
  CInt prev;
  uint cp;        // first codepoint of the current cluster
  bool single_cp; // the cluster is one codepoint
  sz start;       // its first byte
  sz n;           // its length in bytes
  int cell_x;     // start of its cell
  int rx;         // end of its cell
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
  self.chars = text.clusters_from(pos);
  self.new_line();
}

// Starts mid-line at `pos`, continuing with the accumulated rx and kerning
// predecessor of a previous walk that stopped there.
fn void LineIter.init_at(&self, Renderer* r, TextBuf* text, sz pos, int rx, CInt prev, UiConfig* cfg)
{
  r.ensure_glyph_cache(cfg.font_px);
  *self = { .r = r, .tab_stop = r.tab_stop(cfg), .prev = prev, .rx = rx };
  self.chars = text.clusters_from(pos);
}

// The next character starts a new line (call after a '\n').
fn void LineIter.new_line(&self) @inline
{
  self.rx = 0;
  self.prev = -1;
}

fn bool LineIter.next(&self)
{
  // Fast path for runs of printable ASCII: both bytes already in the chunk means
  // this character is a whole cluster, so skip the cluster machinery entirely.
  CharIter* ch = &self.chars.chars;
  if (!self.chars.has_pending && ch.back_len == 0 && ch.idx + 1 < ch.chunk.len)
  {
    uint b = (uint)ch.chunk[ch.idx] & 0xFF;
    uint nb = (uint)ch.chunk[ch.idx + 1] & 0xFF;
    if (b >= 0x20 && b <= 0x7E && nb < 0x80)
    {
      sz at = ch.pos;
      ch.idx += 1;
      ch.pos = at + 1;
      self.cp = b;
      self.single_cp = true;
      self.start = at;
      self.n = 1;
      self.rx += self.r.kern(self.prev, (CInt)b);
      self.cell_x = self.rx;
      self.rx += self.r.advance((CInt)b);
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
  if (cl.cells == 1 && cl.single_cp)
  {
    self.rx += self.r.kern(self.prev, (CInt)cp);
    self.cell_x = self.rx;
    self.rx += self.r.advance((CInt)cp);
    self.prev = (CInt)cp;
    return true;
  }
  self.cell_x = self.rx;
  self.rx += self.r.cluster_advance_px(cp, cl.cells, cl.single_cp);
  self.prev = -1;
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
    if (point < it.start + it.n) return it.cell_x;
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
  int tab_width;
  sz line_start;
  sz pos;
  int rx;
  CInt prev;
  PointXCheckpoint[] checkpoints; // len is capacity; cp_len entries are used
  sz cp_len;
  TextBuf* cps_text;
  ulong cps_edits;
  ulong cps_layout_gen;
  int cps_tab_width;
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

  if (cache.cps_text != text || cache.cps_layout_gen != layout_gen || cache.cps_tab_width != cfg.tab_width || cache.cps_line_start != line_start)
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
      // An edit at or before the last checkpoint may have merged its cluster
      // (a combining mark, ZWJ or regional indicator inserted next to it).
      while (cache.cp_len > 0 && !text.is_cluster_boundary(cache.checkpoints[cache.cp_len - 1].pos))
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
  cache.cps_tab_width = cfg.tab_width;
  cache.cps_line_start = line_start;

  LineIter it;
  bool reuse = cache.text == text
    && cache.layout_gen == layout_gen
    && cache.tab_width == cfg.tab_width
    && cache.line_start == line_start
    && point >= cache.pos
    && (cache.edits == text.edits
      || (cache.edits < text.edits && text.edits - cache.edits == 1 && text.last_edit_pos >= cache.pos))
    && text.is_cluster_boundary(cache.pos);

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
      cache.text = text;
      cache.edits = text.edits;
      cache.layout_gen = layout_gen;
      cache.tab_width = cfg.tab_width;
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
  cache.tab_width = cfg.tab_width;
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
    if (it.cp == '\r') continue;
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

// Codepoints that draw nothing of their own: joiners, variation selectors,
// emoji modifiers, invisible format characters.
fn bool cluster_cp_noglyph(uint cp, ushort props) @inline
{
  if (gb_class(props) == GB_ZWJ) return true;
  if (cp >= 0x1F3FB && cp <= 0x1F3FF) return true; // emoji skin-tone modifiers
  if (cp < 0xA0) return false; // controls are handled by the caller; ASCII draws
  return is_invisible((CInt)cp);
}

// Draws one codepoint of a cluster: pieces that take cells draw at `x`; combining
// marks (which take no cell) draw over the base glyph whose cells span
// [base_x, base_x + base_w). A mark whose ink lies left of the origin expects the
// pen after the base; one designed around its own origin is centred over the base.
fn void Renderer.draw_cluster_cp(&self, uint cp, ushort props, int cells, int x, int base_x, int base_w, int baseline,
  char[3] fg, Clip clip, int family, uint style)
{
  if (cluster_cp_noglyph(cp, props)) return;
  if (cells > 0)
  {
    self.blit_glyph((CInt)cp, x, baseline, fg, clip, family, style);
    return;
  }
  if (gb_class(props) == GB_EXTEND)
  {
    CInt c = clamp_cp((CInt)cp);
    CachedGlyph* g = self.get_glyph(font_source(family, style, c), c);
    if (g.w <= 0 || g.h <= 0) return;
    int bw = base_w > 0 ? base_w : self.cell_adv_px;
    int mx;
    if (g.x0 + g.w / 2 < 0)
    {
      mx = base_x + bw;
    }
    else
    {
      mx = base_x + (bw - g.w) / 2 - g.x0;
    }
    self.blit_glyph(c, mx, baseline, fg, clip, family, style);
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
    sz start = i;
    uint cp;
    int cells;
    next_cluster_slice(text, &i, &cp, &cells);
    if (is_control(cp))
    {
      w += self.control_width(cp);
      prev_cp = -1;
      continue;
    }
    if (cp == '\t')
    {
      w += self.advance(' ');
      prev_cp = -1;
      continue;
    }
    bool single = (i - start) == utf8_seq_len(text[start]);
    if (cells == 1 && single)
    {
      w += self.kern(prev_cp, (CInt)cp) + self.advance((CInt)cp);
      prev_cp = (CInt)cp;
      continue;
    }
    w += self.cluster_advance_px(cp, cells, single);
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
    sz start = i;
    uint cp;
    int cells;
    next_cluster_slice(text, &i, &cp, &cells);
    if (is_control(cp))
    {
      Face* esc = face_get(CUB_FACE_ESCAPE);
      char[3] fg = esc != null && (esc.flags & CUB_FACE_HAS_FG) != 0 ? rgb_of(esc.fg) : fg_rgb;
      self.blit_glyph('^', cursor_x, baseline, fg, clip, family, style);
      cursor_x += self.advance('^');
      CInt letter = control_letter(cp);
      self.blit_glyph(letter, cursor_x, baseline, fg, clip, family, style);
      cursor_x += self.advance(letter);
      prev_cp = -1;
      continue;
    }
    if (cp == '\t')
    {
      cursor_x += self.advance(' ');
      prev_cp = -1;
      continue;
    }
    bool single = (i - start) == utf8_seq_len(text[start]);
    if (cells == 1 && single)
    {
      cursor_x += self.kern(prev_cp, (CInt)cp);
      self.blit_glyph((CInt)cp, cursor_x, baseline, fg_rgb, clip, family, style);
      cursor_x += self.advance((CInt)cp);
      prev_cp = (CInt)cp;
      continue;
    }
    int base_x = cursor_x;
    int base_w = 0;
    int off    = 0;
    GraphemeState gs = {};
    sz j = start;
    while (j < i)
    {
      sz u;
      uint c = utf8_unit(text[j..], &u);
      ushort p = gb_props(c);
      int take = gs.has_prev ? cluster_join_cells(gs.prev, p, gs.ext) : gb_width(p);
      if (!gs.has_prev) base_w = take * self.cell_adv_px;
      self.draw_cluster_cp(c, p, take, base_x + off, base_x, base_w, baseline, fg_rgb, clip, family, style);
      off += take * self.cell_adv_px;
      gs.consume(p);
      j += u;
    }
    cursor_x = base_x + cells * self.cell_adv_px;
    prev_cp = -1;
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

// ============================================================================
// Visual Row Model (0.4.6): folds, narrowing, bounded wrap, scroll_x skipping
// ============================================================================

const sz WRAP_SEG_BYTES       = 4096;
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
  int height;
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
  return next > 0 ? next - 1 : 0;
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
  TextBuf* text;
  ulong edits;
  ulong layout_gen;
  int wrap_w;
  int tab_width;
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

fn void WrapCache.sync(&self, TextBuf* text, ulong edits, ulong layout_gen, int wrap_w, int tab_width, sz line_start, sz line_end)
{
  if (self.text != text
    || self.edits != edits
    || self.layout_gen != layout_gen
    || self.wrap_w != wrap_w
    || self.tab_width != tab_width
    || self.line_start != line_start
    || self.line_end != line_end)
  {
    self.cp_len = 0;
    self.last_row_valid = false;
  }
  self.text = text;
  self.edits = edits;
  self.layout_gen = layout_gen;
  self.wrap_w = wrap_w;
  self.tab_width = tab_width;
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
fn sz wrap_seg_bound(TextBuf* text, sz line_start, sz line_end, sz k)
{
  if (k == 0) return line_start;
  sz line_len = line_end - line_start;
  if (k > line_len / WRAP_SEG_BYTES) return line_end;
  sz raw = line_start + k * WRAP_SEG_BYTES;
  if (raw >= line_end) return line_end;
  return snap_utf8_start(text, raw, line_start);
}

// Returns the canonical segment [seg_start, seg_end) containing `pos` inside [line_start, line_end].
// Segment boundaries depend ONLY on (line_start, line_end, text), never on the query position.
fn void wrap_segment_for(TextBuf* text, sz line_start, sz line_end, sz pos, sz* seg_start, sz* seg_end)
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
  sz e = wrap_seg_bound(text, line_start, line_end, k + 1);
  while (pos >= e && e < line_end)
  {
    k += 1;
    s = e;
    e = wrap_seg_bound(text, line_start, line_end, k + 1);
  }
  if (s == line_end && s > line_start && k > 0)
  {
    k -= 1;
    e = s;
    s = wrap_seg_bound(text, line_start, line_end, k);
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

// Computes the end byte offset of one visual row starting at `row_start` (<= line_end).
// Breaks after whitespace when a word overflows `wrap_w`; splits long words at cluster
// boundaries (a wide character or combining sequence is never split); always advances
// at least 1 cluster when row_start < line_end.
fn sz Renderer.wrap_row_end(&self, TextBuf* text, sz row_start, sz line_end, int wrap_w, UiConfig* cfg)
{
  if (row_start >= line_end) return line_end;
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
    bool is_ws = it.cp == ' ' || it.cp == '\t';
    if (it.rx > wrap_w)
    {
      if (it.start == row_start) return char_end; // always advance >= 1 cluster
      if (is_ws) return char_end;                 // break after overflowing whitespace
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
                                          int wrap_w, UiConfig* cfg, ulong layout_gen, WrapCache* cache,
                                          sz* out_start, sz* out_end)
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
    cache.sync(text, text.edits, layout_gen, wrap_w, cfg.tab_width, line_start, line_end);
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
  wrap_segment_for(text, line_start, line_end, pos, &seg_start, &seg_end);

  sz cur = seg_start;
  sz cp;
  if (cache != null && cache.checkpoint_before(seg_start, pos, false, &cp))
  {
    cur = cp;
  }

  sz next_cp = cur + WRAP_CHECKPOINT_STEP;
  while (true)
  {
    sz row_end = self.wrap_row_end(text, cur, seg_end, wrap_w, cfg);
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
                                    int wrap_w, UiConfig* cfg, ulong layout_gen, WrapCache* cache)
{
  if (cur_row_start <= line_start) return line_start;
  if (cache != null) cache.sync(text, text.edits, layout_gen, wrap_w, cfg.tab_width, line_start, line_end);

  sz seg_start, seg_end;
  wrap_segment_for(text, line_start, line_end, cur_row_start - 1, &seg_start, &seg_end);

  sz cur = seg_start;
  sz cp;
  if (cache != null && cache.checkpoint_before(seg_start, cur_row_start, true, &cp))
  {
    cur = cp;
  }

  sz next_cp = cur + WRAP_CHECKPOINT_STEP;
  sz prev = cur;
  while (cur < cur_row_start)
  {
    sz row_end = self.wrap_row_end(text, cur, seg_end, wrap_w, cfg);
    if (cache != null && cur >= next_cp)
    {
      cache.push(cur);
      while (next_cp <= cur) next_cp += WRAP_CHECKPOINT_STEP;
    }
    prev = cur;
    if (row_end >= cur_row_start || row_end >= seg_end) break;
    cur = row_end;
  }
  return prev;
}

// Skips off-left text on an unwrapped line using PointXCache checkpoints (binary search by rx).
// Returns the byte offset of the first character whose rx > target_x (or line_end).
fn sz Renderer.skip_to_scroll_x(&self, TextBuf* text, sz line_start, sz line_end, int target_x,
                                UiConfig* cfg, ulong layout_gen, PointXCache* cache,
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
    if (cache.cps_text != text || cache.cps_layout_gen != layout_gen || cache.cps_tab_width != cfg.tab_width || cache.cps_line_start != line_start)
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
        while (cache.cp_len > 0 && !text.is_cluster_boundary(cache.checkpoints[cache.cp_len - 1].pos))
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
    cache.cps_tab_width = cfg.tab_width;
    cache.cps_line_start = line_start;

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
  if (pos <= row_start) return 0;
  LineIter it;
  it.init(self, text, row_start, cfg);
  while (it.next())
  {
    if (it.start >= pos) return it.cell_x;
    if (pos < it.start + it.n) return it.cell_x;
  }
  return it.rx;
}

// Byte position nearest to x (pixels from row_start) within [row_start, row_end].
// On a non-last wrapped row, clamps to prev_char_in_row so the position stays on that row.
fn sz Renderer.pos_in_row(&self, TextBuf* text, sz row_start, sz row_end, bool is_last, long x, UiConfig* cfg,
                          ulong layout_gen = 0, PointXCache* scroll_x_cache = null, bool skip_left = false)
{
  if (row_start >= row_end) return row_start;
  if (x <= 0) return row_start;

  LineIter it;
  sz pos = row_start;
  if (skip_left && scroll_x_cache != null && x > 512 && (row_end - row_start > 512))
  {
    int rx0;
    CInt prev0;
    sz start = self.skip_to_scroll_x(text, row_start, row_end, (int)x, cfg, layout_gen, scroll_x_cache, &rx0, &prev0);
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

// Draws the visible rows of a view inside its layout. Single source of truth:
// iterates the cached VisualRow[] slice directly.
fn void Renderer.draw_view(&self, VisualRow[] rows, CubViewState* st, TextBuf* text, SpanSet* spans,
                           NarrowBounds* nb, FoldSet* folds, UiConfig* cfg, UiLayout* layout,
                           ulong layout_gen, PointXCache* scroll_x_cache)
{
  self.ensure_glyph_cache(cfg.font_px);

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
      self.draw_rect((int)rx, layout.y0, 1, clamp_int((long)layout.text_y1 - (long)layout.y0), ruler_col, layout.clip_text);
    }
  }

  bool has_spans = !spans.is_empty();
  SpanCursor sc @noinit;
  if (has_spans && rows.len > 0) sc.init(spans, (long)rows[0].byte_start);

  bool cursor_drawn = false;

  foreach (&row : rows)
  {
    int y_top = row.y_top;
    int row_h = row.height;
    int row_baseline = y_top + row.baseline;

    // Current-line highlight covers every visual row of cur_line.
    if (layout.highlight_line && row.line == cur_line)
    {
      int hx = layout.x0 + layout.gutter_w;
      self.draw_rect(hx, y_top, clamp_int((long)layout.text_max_x - (long)hx), row_h, cfg.current_line_bg, layout.clip_line);
    }
    // Gutter line number only on the first visual row of a logical line.
    if (row.is_first)
    {
      self.draw_gutter_number(row.line, cur_line, y_top, cfg, layout);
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
      iter_start = self.skip_to_scroll_x(text, row_start, row_end, scroll_x, cfg, layout_gen, scroll_x_cache, &rx0, &prev0);
      it.init_at(self, text, iter_start, rx0, prev0, cfg);
    }
    else
    {
      it.init(self, text, row_start, cfg);
    }

    if (has_spans && iter_start > row_start) sc.init(spans, (long)iter_start);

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
      if (has_bg) self.draw_text_rect(cell_x, y_top, w, bg, layout);
      if (c != null && c.underline != NONE)
      {
        self.draw_underline(c.underline, cell_x, w, y_top, c.has_ul_color ? c.ul_color : fg, layout);
      }

      if (cp == '\t')
      {
        if ((show_ws & CUB_WS_TABS) != 0 || (trailing_ws && start >= trail_start))
        {
          int mid_y = y_top + row_h / 2;
          int bx = cell_x + 2;
          int bw = w - 4;
          if (bw < 2) { bx = cell_x; bw = w > 0 ? w : 1; }
          self.draw_rect(bx, mid_y, bw, 1, ws_fg, layout.clip_text);
          if (bw >= 3) self.draw_rect(bx + bw - 1, mid_y - 2, 1, 5, ws_fg, layout.clip_text);
        }
        if (is_cursor)
        {
          self.draw_cursor(cell_x, y_top, self.space_adv_px, cfg, layout);
          cursor_drawn = true;
        }
      }
      else
      {
        int first_w = control ? self.advance('^') : w;
        bool solid = is_cursor && cfg.cursor_style == BLOCK && !self.unfocused;
        if (solid) self.draw_cursor(cell_x, y_top, first_w, cfg, layout);
        if (glyphs)
        {
          int family = c != null ? c.family : 0;
          uint style = c != null ? c.style : 0;
          char[3] draw_fg = solid ? plain_bg : fg;
          if (control)
          {
            self.blit_glyph('^', cell_x, row_baseline, draw_fg, layout.clip_text, family, style);
            self.blit_glyph(control_letter(cp), cell_x + first_w, row_baseline, fg, layout.clip_text, family, style);
          }
          else if (it.single_cp)
          {
            ushort p1 = gb_props(cp);
            if (w > 0)
            {
              self.blit_glyph((CInt)cp, cell_x, row_baseline, draw_fg, layout.clip_text, family, style);
            }
            else
            {
              self.draw_cluster_cp(cp, p1, 0, cell_x, cell_x, 0, row_baseline, draw_fg, layout.clip_text, family, style);
            }
          }
          else
          {
            CharIter ci = text.chars_from(start);
            GraphemeState gs = {};
            uint c2;
            sz cs2;
            sz cl2;
            int off = 0;
            int base_w = 0;
            sz end = start + it.n;
            while (ci.next(&c2, &cs2, &cl2) && cs2 < end)
            {
              ushort p2 = gb_props(c2);
              int take = gs.has_prev ? cluster_join_cells(gs.prev, p2, gs.ext) : gb_width(p2);
              if (!gs.has_prev) base_w = take * self.cell_adv_px;
              self.draw_cluster_cp(c2, p2, take, cell_x + off, cell_x, base_w, row_baseline, draw_fg, layout.clip_text, family, style);
              off += take * self.cell_adv_px;
              gs.consume(p2);
            }
          }
        }
        if (cp == ' ' && ((show_ws & CUB_WS_SPACES) != 0 || (trailing_ws && start >= trail_start)))
        {
          int dx = cell_x + w / 2 - 1;
          int dy = y_top + row_h / 2 - 1;
          int ds = (trailing_ws && start >= trail_start) ? 3 : 2;
          self.draw_rect(dx, dy, ds, ds, ws_fg, layout.clip_text);
        }
        if (is_cursor && !solid) self.draw_cursor(cell_x, y_top, first_w, cfg, layout);
        if (is_cursor) cursor_drawn = true;
      }

      if (line_origin + it.rx >= layout.text_max_x) break;
    }

    // End-of-line handling on the last visual row of a logical line.
    if (row.is_last)
    {
      int eol_x = line_origin + row_rx;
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
          self.draw_text_rect(eol_x, y_top, self.space_adv_px / 2, cfg.selection, layout);
        }
      }
      if (cursor_on && !cursor_drawn && point == row_end)
      {
        self.draw_cursor(eol_x, y_top, self.space_adv_px, cfg, layout);
        cursor_drawn = true;
      }
      if (row.is_folded)
      {
        Face* ff = face_get(CUB_FACE_FOLD);
        char[3] fold_fg = ff != null && (ff.flags & CUB_FACE_HAS_FG) != 0 ? rgb_of(ff.fg) : cfg.gutter_fg;
        int fold_fam = ff != null ? ff.family : 0;
        uint fold_style = ff != null ? face_style(ff.flags) : 0;
        String marker = " ...";
        int mw = self.measure_string(marker, cfg.font_px);
        if (ff != null && (ff.flags & CUB_FACE_HAS_BG) != 0)
        {
          self.draw_rect(eol_x, y_top, mw, row_h, rgb_of(ff.bg), layout.clip_text);
        }
        self.draw_string(marker, eol_x, y_top, cfg.font_px, fold_fg, layout.clip_text, fold_fam, fold_style);
      }
    }
  }

  // Empty viewport fallback cursor.
  if (cursor_on && !cursor_drawn && rows.len == 0 && point == nb.start_byte)
  {
    self.draw_cursor(layout.text_x, layout.text_y, self.space_adv_px, cfg, layout);
  }

  // O(1) scrollbar from logical unfolded lines within the narrowed range.
  sz hidden = folds != null ? folds.hidden_count_in((long)nb.start_line, (long)nb.end_line, (long)nb.start_line) : 0;
  sz vis_total = nb.line_count > hidden ? nb.line_count - hidden : 1;
  if (layout.scrollbar_w > 0 && vis_total > layout.visible_lines && layout.viewport_h > 0)
  {
    sz top_line = rows.len > 0 ? rows[0].line : nb.start_line;
    sz hidden_above = folds != null ? folds.hidden_count_in((long)nb.start_line, (long)top_line, (long)nb.start_line) : 0;
    sz rel_top = top_line >= nb.start_line ? (top_line - nb.start_line) : 0;
    if (rel_top >= hidden_above) { rel_top -= hidden_above; } else { rel_top = 0; }

    int thumb_h = (int)((sz)layout.viewport_h * layout.visible_lines / vis_total);
    if (thumb_h < 20) thumb_h = 20;
    if (thumb_h > layout.viewport_h) thumb_h = layout.viewport_h;

    sz max_scroll = vis_total - layout.visible_lines;
    sz clamped    = rel_top > max_scroll ? max_scroll : rel_top;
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
// to the next multiple of tab_width, a cluster takes its cell width (0, 1 or 2).
fn sz display_column(TextBuf* text, sz line_start, sz pos, sz tab_width)
{
  return text.display_column(line_start, pos, tab_width);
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
  if (rows.len > 0 && text != null && (wrapped || scroll_row_byte > 0 || scroll_y_px > 0))
  {
    at_top = rows[0].line == start_line && rows[0].byte_start == start_byte && rows[0].y_top >= text_y;
    sz last_vis_line = folds != null ? (sz)folds.visible_header((long)end_line, (long)start_line) : end_line;
    at_bot = false;
    for (sz i = rows.len; i > 0; i--)
    {
      VisualRow* row = &rows[i - 1];
      if (text_y1 > text_y && row.y_top + row.height > text_y1) continue;
      if (row.line > last_vis_line
        || (row.line == last_vis_line && (row.is_last || row.byte_end >= end_byte)))
      {
        at_bot = true;
      }
      break;
    }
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
  sz top_byte = (rows.len > 0 && (wrapped || scroll_row_byte > 0))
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
  left = expand_mode_line(left_buf[..], left, text, point, cfg.tab_width, scroll_line, layout.visible_lines,
                          nb, folds, rows, layout.text_y, layout.text_y1, wrapped, scroll_row_byte, scroll_y_px);
  right = expand_mode_line(right_buf[..], right, text, point, cfg.tab_width, scroll_line, layout.visible_lines,
                           nb, folds, rows, layout.text_y, layout.text_y1, wrapped, scroll_row_byte, scroll_y_px);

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
