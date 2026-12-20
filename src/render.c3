module cub;
import std;

const sz TAB_WIDTH       = 2;
const sz GLYPH_CACHE_LEN = 128;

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

struct Renderer
{
  int fb_w;
  int fb_h;
  char[] pixels;
  GfxSurface* surf;
  Font font;

  float cached_px;
  float scale;
  int ascent_px;
  int line_h;
  int space_adv_px;
  CachedGlyph[GLYPH_CACHE_LEN] glyphs;
}

fn Renderer? init_renderer(GfxWindow* win, String font_path, int fallback_w, int fallback_h)
{
  Font font = load_font(font_path)!;

  GfxPoint win_size = win.get_size();
  int fb_w          = win_size.x > 0 ? win_size.x : fallback_w;
  int fb_h          = win_size.y > 0 ? win_size.y : fallback_h;

  char[] pixels    = mem::new_array(char, (sz)fb_w * fb_h * 4);
  GfxSurface* surf = gfx::create_surface(pixels.ptr, fb_w, fb_h, RGBA8, win)!;

  return { .fb_w = fb_w, .fb_h = fb_h, .pixels = pixels, .surf = surf, .font = font };
}

fn void Renderer.free_glyph_cache(&self)
{
  for (sz i = 0; i < GLYPH_CACHE_LEN; i++)
  {
    if (self.glyphs[i].bitmap.len > 0) free(self.glyphs[i].bitmap);
    self.glyphs[i] = {};
  }
  self.cached_px = 0.0f;
}

fn void Renderer.ensure_glyph_cache(&self, float pixel_size)
{
  if (self.cached_px == pixel_size && self.line_h > 0) return;

  self.free_glyph_cache();
  self.cached_px = pixel_size;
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
  sz idx         = (sz)cp;
  CachedGlyph* g = &self.glyphs[idx];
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

fn void Renderer.blit_glyph(&self, CInt cp, int cursor_x, int baseline, char[3] fg_rgb, int min_x = 0, int max_x = -1, int max_y = -1)
{
  if (cp < 0 || (sz)cp >= GLYPH_CACHE_LEN) return;
  CachedGlyph* g = self.get_glyph(cp);
  if (g.w <= 0 || g.h <= 0) return;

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
      self.pixels[idx + 0] = (char)((fg_rgb[0] * alpha + self.pixels[idx + 0] * inv) / 255);
      self.pixels[idx + 1] = (char)((fg_rgb[1] * alpha + self.pixels[idx + 1] * inv) / 255);
      self.pixels[idx + 2] = (char)((fg_rgb[2] * alpha + self.pixels[idx + 2] * inv) / 255);
      self.pixels[idx + 3] = 255;
    }
  }
}

fn void Renderer.free(&self)
{
  self.free_glyph_cache();
  if (self.surf != null) self.surf.destroy();
  if (self.pixels.len > 0) free(self.pixels);
  self.font.free();
  *self = {};
}

fn void Renderer.sync_size(&self, GfxWindow* win)
{
  GfxPoint cur = win.get_size();
  if (cur.x <= 0 || cur.y <= 0 || (cur.x == self.fb_w && cur.y == self.fb_h)) return;

  self.fb_w = cur.x;
  self.fb_h = cur.y;
  self.surf.destroy();
  free(self.pixels);
  self.pixels = mem::new_array(char, (sz)self.fb_w * self.fb_h * 4);
  self.surf = gfx::create_surface(self.pixels.ptr, self.fb_w, self.fb_h, RGBA8, win)!!;
}

fn void Renderer.clear(&self, char[4] rgba)
{
  sz count = (sz)self.fb_w * self.fb_h;
  for (sz i = 0; i < count; i++)
  {
    self.pixels[i * 4 + 0] = rgba[0];
    self.pixels[i * 4 + 1] = rgba[1];
    self.pixels[i * 4 + 2] = rgba[2];
    self.pixels[i * 4 + 3] = rgba[3];
  }
}

fn int Renderer.line_height(&self, float pixel_size)
{
  self.ensure_glyph_cache(pixel_size);
  return self.line_h;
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
      self.pixels[idx + 0] = rgb[0];
      self.pixels[idx + 1] = rgb[1];
      self.pixels[idx + 2] = rgb[2];
      self.pixels[idx + 3] = 255;
    }
  }
}

fn void Renderer.draw_buffer(
  &self,
  Buffer* buf,
  sz scroll_line,
  int scroll_x,
  int x,
  int y,
  float pixel_size,
  char[3] fg_rgb,
  char[3] cursor_rgb,
  char[3] sel_rgb
)
{
  self.ensure_glyph_cache(pixel_size);

  int baseline    =  y + self.ascent_px;
  int line_origin =  x - scroll_x;
  int cursor_x    =  line_origin;
  int tab_advance =  self.space_adv_px * (int)TAB_WIDTH;
  CInt prev_cp    = -1;

  Selection sel     = buf.selection_range();
  sz byte_pos       = buf.text.line_to_byte(scroll_line);
  bool cursor_drawn = false;

  ChunkIter it = buf.text.iter_from(byte_pos);
  while (true)
  {
    char[] text = it.next();
    if (text.len == 0) break;

    for (sz i = 0; i < text.len; i++)
    {
      bool is_cursor = byte_pos == buf.point;
      bool selected  = sel.active && byte_pos >= sel.start && byte_pos < sel.end;
      int cell_x     = cursor_x;

      char ch = text[i];
      byte_pos += 1;

      if (ch == '\r') continue;
      if (ch == '\n')
      {
        if (selected)
        {
          self.draw_rect(cell_x, baseline - self.ascent_px, self.space_adv_px / 2, self.line_h, sel_rgb, x);
        }
        if (is_cursor)
        {
          self.draw_rect(cell_x, baseline - self.ascent_px, 2, self.line_h, cursor_rgb, x);
          cursor_drawn = true;
        }
        cursor_x = line_origin;
        baseline += self.line_h;
        prev_cp = -1;
        if (baseline - self.ascent_px >= self.fb_h) return;
        continue;
      }
      if (ch == '\t')
      {
        if (selected)
        {
          self.draw_rect(cell_x, baseline - self.ascent_px, tab_advance, self.line_h, sel_rgb, x);
        }
        if (is_cursor)
        {
          self.draw_rect(cell_x, baseline - self.ascent_px, 2, self.line_h, cursor_rgb, x);
          cursor_drawn = true;
        }
        cursor_x += tab_advance;
        prev_cp = -1;
        continue;
      }

      CInt cp = (CInt)ch;
      if (cp < 0 || (sz)cp >= GLYPH_CACHE_LEN) cp = '?';

      if (prev_cp >= 0)
      {
        cursor_x += (int)((float)stbtt_get_codepoint_kern_advance(&self.font.info, prev_cp, cp) * self.scale);
      }

      CachedGlyph* g = self.get_glyph(cp);
      if (selected)
      {
        self.draw_rect(cursor_x, baseline - self.ascent_px, g.advance_px, self.line_h, sel_rgb, x);
      }
      self.blit_glyph(cp, cursor_x, baseline, fg_rgb, x);

      if (is_cursor)
      {
        self.draw_rect(cell_x, baseline - self.ascent_px, 2, self.line_h, cursor_rgb, x);
        cursor_drawn = true;
      }

      cursor_x += g.advance_px;
      prev_cp = cp;
    }
  }

  if (!cursor_drawn && byte_pos == buf.point && baseline - self.ascent_px < self.fb_h)
  {
    self.draw_rect(cursor_x, baseline - self.ascent_px, 2, self.line_h, cursor_rgb, x);
  }
}

fn void Renderer.draw_string(&self, String text, int x, int y, float pixel_size, char[3] fg_rgb)
{
  self.ensure_glyph_cache(pixel_size);

  int baseline =  y + self.ascent_px;
  int cursor_x =  x;
  CInt prev_cp = -1;

  for (sz i = 0; i < text.len; i++)
  {
    CInt cp = (CInt)text[i];
    if (cp < 0 || (sz)cp >= GLYPH_CACHE_LEN) cp = '?';
    if (prev_cp >= 0)
    {
      cursor_x += (int)((float)stbtt_get_codepoint_kern_advance(&self.font.info, prev_cp, cp) * self.scale);
    }

    CachedGlyph* g = self.get_glyph(cp);
    self.blit_glyph(cp, cursor_x, baseline, fg_rgb);
    cursor_x += g.advance_px;
    prev_cp = cp;
  }
}

fn int Renderer.point_x_px(&self, Buffer* buf, float pixel_size)
{
  self.ensure_glyph_cache(pixel_size);
  int tab_advance = self.space_adv_px * (int)TAB_WIDTH;

  LineCol lc   =  buf.text.byte_to_line_col(buf.point);
  sz byte_pos  =  buf.text.line_to_byte(lc.line);
  int cx       =  0;
  CInt prev_cp = -1;

  ChunkIter it = buf.text.iter_from(byte_pos);
  while (byte_pos < buf.point)
  {
    char[] text = it.next();
    if (text.len == 0) break;

    for (sz i = 0; i < text.len && byte_pos < buf.point; i++)
    {
      char ch = text[i];
      byte_pos += 1;
      if (ch == '\r') continue;
      if (ch == '\t')
      {
        cx += tab_advance;
        prev_cp = -1;
        continue;
      }
      CInt cp = (CInt)ch;
      if (cp < 0 || (sz)cp >= GLYPH_CACHE_LEN) cp = '?';
      if (prev_cp >= 0)
      {
        cx += (int)((float)stbtt_get_codepoint_kern_advance(&self.font.info, prev_cp, cp) * self.scale);
      }
      cx += self.get_glyph(cp).advance_px;
      prev_cp = cp;
    }
  }
  return cx;
}