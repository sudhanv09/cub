module cub;
import std;

// Glyphs are cached in 256-codepoint pages allocated on first use, so any codepoint
// gets an O(1) slot without reserving space for all of Unicode up front.
const sz GLYPH_PAGE_SIZE  = 256;
const sz GLYPH_PAGE_COUNT = ((sz)MAX_CODEPOINT + 1) / GLYPH_PAGE_SIZE;

// Fixed metrics used when no glyphs are drawn (headless mode).
const int HEADLESS_CHAR_W = 10;
const int HEADLESS_LINE_H = 20;

struct CachedGlyph
{
  bool loaded;
  int advance_px;
  int x0;
  int y0;
  int w;
  int h;
  char[] bitmap;
}

// A half-open byte range [start, end) to paint with UiConfig.match_bg.
struct HlRange
{
  long start;
  long end;
}

// BGRA8 software renderer. Draws into an owned framebuffer; `surf` is the optional
// window surface over it. Without a font (or in headless mode) text takes fixed
// metrics and no glyphs are drawn, only backgrounds.
struct Renderer
{
  int fb_w;
  int fb_h;
  char[] pixels;
  GfxSurface* surf;

  bool headless;
  bool has_font;
  Font font;

  float cached_px; // 0 = metrics and glyph cache invalid
  float scale;
  int ascent_px;
  int line_h;
  int space_adv_px;
  CachedGlyph*[GLYPH_PAGE_COUNT] glyph_pages;
}

// Replaces the framebuffer. With a window, also creates the blit surface over it.
fn void? Renderer.alloc_fb(&self, int w, int h, GfxWindow* win = null)
{
  self.free_fb();
  char[] pixels = mem::new_array(char, (sz)w * h * 4);
  if (win != null)
  {
    GfxSurface*? surf = gfx::create_surface(pixels.ptr, w, h, BGRA8, win);
    if (catch err = surf)
    {
      free(pixels);
      return err~;
    }
    self.surf = surf;
  }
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
  self.free_glyph_cache();
  self.free_fb();
  if (self.has_font) self.font.free();
  *self = {};
}

fn void Renderer.set_font(&self, Font font)
{
  if (self.has_font) self.font.free();
  self.font = font;
  self.has_font = true;
  self.free_glyph_cache();
}

fn void Renderer.sync_size(&self, GfxWindow* win)
{
  GfxPoint cur = win.get_size();
  if (cur.x <= 0 || cur.y <= 0 || (cur.x == self.fb_w && cur.y == self.fb_h)) return;
  self.alloc_fb(cur.x, cur.y, win)!!;
}

fn bool Renderer.use_font(&self) @inline => self.has_font && !self.headless;

fn void Renderer.free_glyph_cache(&self)
{
  foreach (&page : self.glyph_pages)
  {
    if (*page == null) continue;
    for (sz i = 0; i < GLYPH_PAGE_SIZE; i++)
    {
      if ((*page)[i].bitmap.len > 0) free((*page)[i].bitmap);
    }
    free(*page);
    *page = null;
  }
  self.cached_px = 0.0f;
}

// Recomputes metrics (and drops cached glyphs) when the pixel size changed.
fn void Renderer.ensure_glyph_cache(&self, float pixel_size)
{
  if (self.cached_px == pixel_size) return;

  self.free_glyph_cache();
  self.cached_px = pixel_size;

  if (self.headless)
  {
    self.scale = 0.0f;
    self.line_h = HEADLESS_LINE_H;
    self.ascent_px = HEADLESS_LINE_H * 4 / 5;
    self.space_adv_px = HEADLESS_CHAR_W;
    return;
  }
  if (!self.has_font)
  {
    self.scale = 0.0f;
    self.line_h = pixel_size >= 1.0f ? (int)pixel_size : 1;
    self.ascent_px = self.line_h * 4 / 5;
    self.space_adv_px = pixel_size >= 2.0f ? (int)(pixel_size / 2.0f) : 1;
    return;
  }

  self.scale = stbtt_scale_for_pixel_height(&self.font.info, pixel_size);

  CInt ascent, descent, line_gap;
  stbtt_get_font_vmetrics(&self.font.info, &ascent, &descent, &line_gap);
  self.ascent_px = (int)((float)ascent * self.scale);
  self.line_h = (int)((float)(ascent - descent + line_gap) * self.scale);

  CInt space_adv, space_lsb;
  stbtt_get_codepoint_hmetrics(&self.font.info, ' ', &space_adv, &space_lsb);
  self.space_adv_px = (int)((float)space_adv * self.scale);
}

fn CachedGlyph* Renderer.get_glyph(&self, CInt cp)
{
  if (cp < 0 || cp > (CInt)MAX_CODEPOINT) cp = (CInt)REPLACEMENT_CHAR;
  CachedGlyph** page = &self.glyph_pages[(sz)cp / GLYPH_PAGE_SIZE];
  if (*page == null) *page = mem::new_array(CachedGlyph, GLYPH_PAGE_SIZE).ptr;
  CachedGlyph* g = &(*page)[(sz)cp % GLYPH_PAGE_SIZE];
  if (g.loaded) return g;

  CInt advance, lsb;
  stbtt_get_codepoint_hmetrics(&self.font.info, cp, &advance, &lsb);

  CInt x0, y0, x1, y1;
  stbtt_get_codepoint_bitmap_box(&self.font.info, cp, self.scale, self.scale, &x0, &y0, &x1, &y1);

  int bw = x1 - x0;
  int bh = y1 - y0;

  g.loaded = true;
  g.advance_px = (int)((float)advance * self.scale);
  g.x0 = x0;
  g.y0 = y0;
  g.w = bw;
  g.h = bh;

  if (bw > 0 && bh > 0)
  {
    g.bitmap = mem::new_array(char, (sz)bw * bh);
    stbtt_make_codepoint_bitmap(&self.font.info, g.bitmap.ptr, bw, bh, bw, self.scale, self.scale, cp);
  }
  return g;
}

// Horizontal advance of one codepoint (the fixed cell width without glyphs).
fn int Renderer.advance(&self, CInt cp)
{
  return self.use_font() ? self.get_glyph(cp).advance_px : self.space_adv_px;
}

fn int Renderer.kern(&self, CInt prev, CInt cp)
{
  if (prev < 0 || !self.use_font()) return 0;
  return (int)((float)stbtt_get_codepoint_kern_advance(&self.font.info, prev, cp) * self.scale);
}

fn int Renderer.line_height(&self, float pixel_size)
{
  self.ensure_glyph_cache(pixel_size);
  return self.line_h;
}

fn int Renderer.char_width(&self, float pixel_size)
{
  self.ensure_glyph_cache(pixel_size);
  return self.advance('0');
}

fn UiLayout Renderer.layout(&self, UiConfig* cfg, sz total_lines)
{
  self.ensure_glyph_cache(cfg.font_px);
  return compute_ui_layout(cfg, self.fb_w, self.fb_h, self.line_h, self.advance('0'), total_lines);
}

// Width in pixels of one tab stop interval.
fn int Renderer.tab_stop(&self, UiConfig* cfg)
{
  int stop = self.space_adv_px * (cfg.tab_width > 0 ? cfg.tab_width : 1);
  return stop > 0 ? stop : 1;
}

// Advances *rx (pixels from the line origin) across one character and returns the
// x where its cell starts. Tabs run to the next stop measured from the line origin;
// '\r' has no width. Shared by drawing, point_x and pos_at so they always agree.
fn int Renderer.step(&self, int* rx, CInt* prev, uint cp, int tab_stop)
{
  if (cp == '\r') return *rx;
  if (cp == '\t')
  {
    int start = *rx;
    *rx = (start / tab_stop + 1) * tab_stop;
    *prev = -1;
    return start;
  }
  *rx += self.kern(*prev, (CInt)cp);
  int start = *rx;
  *rx += self.advance((CInt)cp);
  *prev = (CInt)cp;
  return start;
}

// Pixel x of byte position `point` measured from the start of its line.
fn int Renderer.point_x(&self, TextBuf* text, sz point, UiConfig* cfg)
{
  self.ensure_glyph_cache(cfg.font_px);
  int stop = self.tab_stop(cfg);

  LineCol lc   = text.byte_to_line_col(point);
  int rx       = 0;
  CInt prev_cp = -1;

  CharIter chars = text.chars_from(point - lc.col);
  uint cp_u;
  sz start;
  sz n;
  while (chars.next(&cp_u, &start, &n) && start < point)
  {
    self.step(&rx, &prev_cp, cp_u, stop);
  }
  return rx;
}

// Byte position of the character boundary nearest to x (pixels from the line
// origin) on the line starting at line_start. Right half of a glyph -> after it;
// past the end of the line -> the line end (before '\n' or at end of text).
fn sz Renderer.pos_in_line(&self, TextBuf* text, sz line_start, int x, UiConfig* cfg)
{
  self.ensure_glyph_cache(cfg.font_px);
  int stop = self.tab_stop(cfg);

  int rx       = 0;
  CInt prev_cp = -1;
  sz pos       = line_start;

  CharIter chars = text.chars_from(line_start);
  uint cp_u;
  sz start;
  sz n;
  while (chars.next(&cp_u, &start, &n))
  {
    if (cp_u == '\n') return start;
    int cell_x = self.step(&rx, &prev_cp, cp_u, stop);
    if ((x - cell_x) * 2 < rx - cell_x) return start;
    pos = start + n;
  }
  return pos;
}

fn void Renderer.blit_glyph(&self, CInt cp, int cursor_x, int baseline, char[3] fg_rgb, int min_x = 0, int max_x = -1, int max_y = -1)
{
  CachedGlyph* g = self.get_glyph(cp);
  if (g.w <= 0 || g.h <= 0) return;
  if (cursor_x + g.x0 + g.w <= min_x) return; // entirely left of the clip (horizontally scrolled)

  int clip_x1 = max_x < 0 || max_x > self.fb_w ? self.fb_w : max_x;
  int clip_y1 = max_y < 0 || max_y > self.fb_h ? self.fb_h : max_y;

  for (int gy = 0; gy < g.h; gy++)
  {
    int dy = baseline + g.y0 + gy;
    if (dy < 0 || dy >= clip_y1) continue;

    for (int gx = 0; gx < g.w; gx++)
    {
      int dx = cursor_x + g.x0 + gx;
      if (dx < min_x || dx >= clip_x1) continue;

      uint alpha = g.bitmap[(sz)gy * g.w + gx];
      if (alpha == 0) continue;

      sz idx   = ((sz)dy * self.fb_w + dx) * 4;
      uint inv = 255 - alpha;
      self.pixels[idx + 0] = (char)((fg_rgb[2] * alpha + self.pixels[idx + 0] * inv) / 255);
      self.pixels[idx + 1] = (char)((fg_rgb[1] * alpha + self.pixels[idx + 1] * inv) / 255);
      self.pixels[idx + 2] = (char)((fg_rgb[0] * alpha + self.pixels[idx + 2] * inv) / 255);
      self.pixels[idx + 3] = 255;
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
    w += self.kern(prev_cp, cp) + self.advance(cp);
    prev_cp = cp;
  }
  return w;
}

fn void Renderer.draw_rect(&self, int x, int y, int w, int h, char[3] rgb, int min_x = 0, int max_x = -1, int max_y = -1)
{
  int clip_x1 = max_x < 0 || max_x > self.fb_w ? self.fb_w : max_x;
  int clip_y1 = max_y < 0 || max_y > self.fb_h ? self.fb_h : max_y;

  int x0 = x < min_x ? min_x : x;
  int y0 = y < 0 ? 0 : y;
  int x1 = x + w > clip_x1 ? clip_x1 : x + w;
  int y1 = y + h > clip_y1 ? clip_y1 : y + h;

  for (int py = y0; py < y1; py++)
  {
    for (int px = x0; px < x1; px++)
    {
      sz idx = ((sz)py * self.fb_w + px) * 4;
      self.pixels[idx + 0] = rgb[2];
      self.pixels[idx + 1] = rgb[1];
      self.pixels[idx + 2] = rgb[0];
      self.pixels[idx + 3] = 255;
    }
  }
}

// Draws text on one line; does nothing without a font. Used for gutter, mode line, echo.
fn void Renderer.draw_string(&self, String text, int x, int y, float pixel_size, char[3] fg_rgb, int min_x = 0, int max_x = -1, int max_y = -1)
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
    cursor_x += self.kern(prev_cp, cp);
    self.blit_glyph(cp, cursor_x, baseline, fg_rgb, min_x, max_x, max_y);
    cursor_x += self.advance(cp);
    prev_cp = cp;
  }
}

fn void Renderer.draw_gutter_number(&self, sz line_idx, sz cur_line, int y_top, UiConfig* cfg, UiLayout* layout)
{
  if (cfg.line_numbers == NONE || layout.gutter_w <= 0 || !self.use_font()) return;

  sz display_num = line_idx + 1;
  if (cfg.line_numbers == RELATIVE && line_idx != cur_line)
  {
    display_num = line_idx > cur_line ? line_idx - cur_line : cur_line - line_idx;
  }

  @pool()
  {
    String label = string::tformat("%d", display_num);
    int w        = self.measure_string(label, cfg.font_px);
    int gx       = layout.gutter_w - self.space_adv_px - w;
    char[3] col  = line_idx == cur_line ? cfg.gutter_active_fg : cfg.gutter_fg;
    self.draw_string(label, gx, y_top, cfg.font_px, col, 0, layout.gutter_w, layout.viewport_h);
  };
}

// Rect clipped to the text area.
fn void Renderer.draw_text_rect(&self, int x, int y, int w, char[3] rgb, UiLayout* layout)
{
  self.draw_rect(x, y, w, self.line_h, rgb, layout.text_x, layout.text_max_x, layout.viewport_h);
}

fn void Renderer.draw_cursor(&self, int x, int y_top, int cell_w, UiConfig* cfg, UiLayout* layout)
{
  int w = cfg.cursor_style == BLOCK ? (cell_w > 2 ? cell_w : self.space_adv_px) : 2;
  self.draw_text_rect(x, y_top, w, cfg.cursor, layout);
}

// Current-line background and gutter number for one visible line.
fn void Renderer.draw_line_chrome(&self, sz line_idx, sz cur_line, int y_top, UiConfig* cfg, UiLayout* layout)
{
  if (cfg.highlight_current_line && line_idx == cur_line)
  {
    self.draw_rect(
      layout.gutter_w,
      y_top,
      layout.text_max_x - layout.gutter_w,
      self.line_h,
      cfg.current_line_bg,
      layout.gutter_w,
      layout.text_max_x,
      layout.viewport_h
    );
  }
  self.draw_gutter_number(line_idx, cur_line, y_top, cfg, layout);
}

fn sz clamp_sz(long v, sz lo, sz hi)
{
  if (v < lo) return lo;
  if (v > hi) return hi;
  return (sz)v;
}

// Draws the visible part of a view: line backgrounds, gutter, highlights, selection,
// text, cursor and scrollbar. `hl` must be sorted by start and non-overlapping.
fn void Renderer.draw_view(&self, CubViewState* st, TextBuf* text, HlRange[] hl, UiConfig* cfg, UiLayout* layout)
{
  self.ensure_glyph_cache(cfg.font_px);

  sz total_lines = text.line_count();
  sz len         = text.len();
  sz point       = clamp_sz(st.point, 0, len);
  sz scroll_line = clamp_sz(st.scroll_line, 0, total_lines - 1);
  int scroll_x   = st.scroll_x < 0 ? 0 : st.scroll_x;
  sz cur_line    = text.byte_to_line_col(point).line;

  bool sel_active = st.mark_active != 0 && st.mark != st.point;
  sz mark         = clamp_sz(st.mark, 0, len);
  sz sel_start    = point < mark ? point : mark;
  sz sel_end      = point < mark ? mark : point;

  int line_origin = layout.text_x - scroll_x;
  int stop        = self.tab_stop(cfg);
  bool glyphs     = self.use_font();

  sz line_idx  = scroll_line;
  int y_top    = layout.text_y;
  int rx       = 0; // pixels from the line origin
  CInt prev_cp = -1;

  self.draw_line_chrome(line_idx, cur_line, y_top, cfg, layout);

  sz byte_pos = text.line_to_byte(scroll_line);

  // First highlight that ends after the first visible byte.
  sz hl_i = 0;
  sz hl_hi = hl.len;
  while (hl_i < hl_hi)
  {
    sz mid = (hl_i + hl_hi) / 2;
    if (hl[mid].end <= byte_pos)
    {
      hl_i = mid + 1;
    }
    else
    {
      hl_hi = mid;
    }
  }

  bool cursor_drawn = false;
  CharIter chars    = text.chars_from(byte_pos);
  uint cp_u;
  sz start;
  sz n;
  while (chars.next(&cp_u, &start, &n))
  {
    byte_pos = start + n;
    if (cp_u == '\r') continue;

    // Cursor, selection and highlights are tested at the character's first byte.
    bool is_cursor = start == point;
    bool selected  = sel_active && start >= sel_start && start < sel_end;
    while (hl_i < hl.len && hl[hl_i].end <= start) hl_i += 1;
    bool matched = hl_i < hl.len && hl[hl_i].start <= start;

    bool newline = cp_u == '\n';
    if (newline)
    {
      int cell_x = line_origin + rx;
      if (selected) self.draw_text_rect(cell_x, y_top, self.space_adv_px / 2, cfg.selection, layout);
      if (is_cursor)
      {
        self.draw_cursor(cell_x, y_top, self.space_adv_px, cfg, layout);
        cursor_drawn = true;
      }
    }
    else if (cp_u == '\t')
    {
      int cell_x = line_origin + self.step(&rx, &prev_cp, cp_u, stop);
      int w      = line_origin + rx - cell_x;
      if (matched) self.draw_text_rect(cell_x, y_top, w, cfg.match_bg, layout);
      if (selected) self.draw_text_rect(cell_x, y_top, w, cfg.selection, layout);
      if (is_cursor)
      {
        self.draw_cursor(cell_x, y_top, self.space_adv_px, cfg, layout);
        cursor_drawn = true;
      }
    }
    else
    {
      int cell_x = line_origin + self.step(&rx, &prev_cp, cp_u, stop);
      int w      = line_origin + rx - cell_x;
      if (matched) self.draw_text_rect(cell_x, y_top, w, cfg.match_bg, layout);
      if (selected) self.draw_text_rect(cell_x, y_top, w, cfg.selection, layout);

      char[3] glyph_rgb = cfg.fg;
      if (is_cursor && cfg.cursor_style == BLOCK)
      {
        self.draw_cursor(cell_x, y_top, w, cfg, layout);
        glyph_rgb = { cfg.bg[0], cfg.bg[1], cfg.bg[2] };
        cursor_drawn = true;
      }
      if (glyphs) self.blit_glyph((CInt)cp_u, cell_x, y_top + self.ascent_px, glyph_rgb, layout.text_x, layout.text_max_x, layout.viewport_h);
      if (is_cursor && cfg.cursor_style == BAR)
      {
        self.draw_cursor(cell_x, y_top, w, cfg, layout);
        cursor_drawn = true;
      }
    }

    // A newline starts the next line; so does running past the right edge, in which
    // case the rest of this line is skipped.
    bool off_right = !newline && line_origin + rx >= layout.text_max_x;
    if (!newline && !off_right) continue;

    line_idx += 1;
    if (off_right)
    {
      if (line_idx >= total_lines) break;
      byte_pos = text.line_to_byte(line_idx);
      chars = text.chars_from(byte_pos);
    }
    rx = 0;
    prev_cp = -1;
    y_top += self.line_h;
    if (y_top >= layout.viewport_h) break;
    self.draw_line_chrome(line_idx, cur_line, y_top, cfg, layout);
  }

  if (!cursor_drawn && byte_pos == point && y_top < layout.viewport_h)
  {
    self.draw_cursor(line_origin + rx, y_top, self.space_adv_px, cfg, layout);
  }

  // Thin right-edge scrollbar when content exceeds the viewport.
  if (cfg.show_scrollbar && layout.scrollbar_w > 0 && total_lines > layout.visible_lines && layout.viewport_h > 0)
  {
    int thumb_h = (int)((sz)layout.viewport_h * layout.visible_lines / total_lines);
    if (thumb_h < 20) thumb_h = 20;
    if (thumb_h > layout.viewport_h) thumb_h = layout.viewport_h;

    sz max_scroll = total_lines - layout.visible_lines;
    sz clamped    = scroll_line > max_scroll ? max_scroll : scroll_line;
    int thumb_y   = max_scroll > 0 ? (int)((sz)(layout.viewport_h - thumb_h) * clamped / max_scroll) : 0;

    self.draw_rect(layout.scrollbar_x, thumb_y, layout.scrollbar_w, thumb_h, cfg.scrollbar_fg, layout.scrollbar_x, self.fb_w, layout.viewport_h);
  }
}

fn void Renderer.draw_mode_line(&self, String left, String right, UiConfig* cfg, UiLayout* layout)
{
  self.ensure_glyph_cache(cfg.font_px);

  self.draw_rect(0, layout.mode_y, self.fb_w, layout.mode_h, cfg.mode_line_bg);
  self.draw_rect(0, layout.mode_y, self.fb_w, 1, cfg.mode_line_border);

  int text_y  = layout.mode_y + 4;
  int right_w = self.measure_string(right, cfg.font_px);
  int right_x = self.fb_w - cfg.pad_x - right_w;
  if (right_x < cfg.pad_x) right_x = cfg.pad_x;

  self.draw_string(left, cfg.pad_x, text_y, cfg.font_px, cfg.mode_line_fg, 0, right_x - cfg.pad_x, layout.mode_y + layout.mode_h);
  self.draw_string(right, right_x, text_y, cfg.font_px, cfg.mode_line_fg, 0, self.fb_w, layout.mode_y + layout.mode_h);
}

fn void Renderer.draw_echo_line(&self, String text, bool is_error, UiConfig* cfg, UiLayout* layout)
{
  self.ensure_glyph_cache(cfg.font_px);

  self.draw_rect(0, layout.echo_y, self.fb_w, layout.echo_h, cfg.echo_bg);
  if (text.len == 0) return;

  char[3] col = is_error ? cfg.echo_error_fg : cfg.echo_fg;
  self.draw_string(text, cfg.pad_x, layout.echo_y + 4, cfg.font_px, col, 0, self.fb_w, self.fb_h);
}
