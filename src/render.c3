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
  CachedGlyph* g = &self.glyphs[(sz)cp];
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
  if (self.fb_w <= 0 || self.fb_h <= 0) return;

  sz row_bytes = (sz)self.fb_w * 4;
  for (int x = 0; x < self.fb_w; x++)
  {
    sz idx = (sz)x * 4;
    self.pixels[idx + 0] = rgba[0];
    self.pixels[idx + 1] = rgba[1];
    self.pixels[idx + 2] = rgba[2];
    self.pixels[idx + 3] = rgba[3];
  }
  for (int y = 1; y < self.fb_h; y++)
  {
    mem::copy(&self.pixels[(sz)y * row_bytes], &self.pixels[0], row_bytes);
  }
}

fn int Renderer.line_height(&self, float pixel_size)
{
  self.ensure_glyph_cache(pixel_size);
  return self.line_h;
}

fn int Renderer.char_width(&self, float pixel_size)
{
  self.ensure_glyph_cache(pixel_size);
  return self.get_glyph('0').advance_px;
}

fn int Renderer.measure_string(&self, String text, float pixel_size)
{
  self.ensure_glyph_cache(pixel_size);
  int w        =  0;
  CInt prev_cp = -1;
  for (sz i = 0; i < text.len; i++)
  {
    CInt cp = (CInt)text[i];
    if (cp < 0 || (sz)cp >= GLYPH_CACHE_LEN) cp = '?';
    if (prev_cp >= 0)
    {
      w += (int)((float)stbtt_get_codepoint_kern_advance(&self.font.info, prev_cp, cp) * self.scale);
    }
    w += self.get_glyph(cp).advance_px;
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
      self.pixels[idx + 0] = rgb[0];
      self.pixels[idx + 1] = rgb[1];
      self.pixels[idx + 2] = rgb[2];
      self.pixels[idx + 3] = 255;
    }
  }
}

fn void Renderer.draw_string(&self, String text, int x, int y, float pixel_size, char[3] fg_rgb, int min_x = 0, int max_x = -1, int max_y = -1)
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
    self.blit_glyph(cp, cursor_x, baseline, fg_rgb, min_x, max_x, max_y);
    cursor_x += g.advance_px;
    prev_cp = cp;
  }
}

fn void Renderer.draw_gutter_number(&self, sz line_idx, sz cur_line, int y_top, UiConfig* cfg, UiLayout* layout)
{
  if (cfg.line_numbers == NONE || layout.gutter_w <= 0) return;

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

fn void Renderer.draw_cursor(&self, int x, int y_top, int cell_w, UiConfig* cfg, UiLayout* layout)
{
  int w = cfg.cursor_style == BLOCK ? (cell_w > 2 ? cell_w : self.space_adv_px) : 2;
  self.draw_rect(x, y_top, w, self.line_h, cfg.cursor, layout.text_x, layout.text_max_x, layout.viewport_h);
}

fn void Renderer.draw_buffer(&self, Buffer* buf, sz scroll_line, int scroll_x, UiConfig* cfg, UiLayout* layout)
{
  self.ensure_glyph_cache(cfg.font_px);

  sz total_lines = buf.text.line_count();
  LineCol cur_lc = buf.text.byte_to_line_col(buf.point);

  int baseline    =  layout.text_y + self.ascent_px;
  int line_origin =  layout.text_x - scroll_x;
  int cursor_x    =  line_origin;
  int tab_advance =  self.space_adv_px * (int)TAB_WIDTH;
  CInt prev_cp    = -1;

  sz line_idx = scroll_line;
  int y_top   = baseline - self.ascent_px;

  if (cfg.highlight_current_line && line_idx == cur_lc.line && y_top < layout.viewport_h)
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
  self.draw_gutter_number(line_idx, cur_lc.line, y_top, cfg, layout);

  Selection sel     = buf.selection_range();
  sz byte_pos       = buf.text.line_to_byte(scroll_line);
  bool cursor_drawn = false;

  ChunkIter it = buf.text.iter_from(byte_pos);
  bool done    = false;
  while (!done)
  {
    char[] text = it.next();
    if (text.len == 0) break;

    for (sz i = 0; i < text.len; i++)
    {
      bool is_cursor = byte_pos == buf.point;
      bool selected  = sel.active && byte_pos >= sel.start && byte_pos < sel.end;
      int cell_x     = cursor_x;
      y_top = baseline - self.ascent_px;

      char ch = text[i];
      byte_pos += 1;

      if (ch == '\r') continue;
      if (ch == '\n')
      {
        if (selected)
        {
          self.draw_rect(cell_x, y_top, self.space_adv_px / 2, self.line_h, cfg.selection, layout.text_x, layout.text_max_x, layout.viewport_h);
        }
        if (is_cursor)
        {
          self.draw_cursor(cell_x, y_top, self.space_adv_px, cfg, layout);
          cursor_drawn = true;
        }
        cursor_x = line_origin;
        baseline += self.line_h;
        line_idx += 1;
        prev_cp = -1;
        y_top = baseline - self.ascent_px;
        if (y_top >= layout.viewport_h)
        {
          done = true;
          break;
        }

        if (cfg.highlight_current_line && line_idx == cur_lc.line)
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
        self.draw_gutter_number(line_idx, cur_lc.line, y_top, cfg, layout);
        continue;
      }
      if (ch == '\t')
      {
        if (selected)
        {
          self.draw_rect(cell_x, y_top, tab_advance, self.line_h, cfg.selection, layout.text_x, layout.text_max_x, layout.viewport_h);
        }
        if (is_cursor)
        {
          self.draw_cursor(cell_x, y_top, self.space_adv_px, cfg, layout);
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
        self.draw_rect(cursor_x, y_top, g.advance_px, self.line_h, cfg.selection, layout.text_x, layout.text_max_x, layout.viewport_h);
      }

      char[3] glyph_rgb = cfg.fg;
      if (is_cursor && cfg.cursor_style == BLOCK)
      {
        self.draw_cursor(cursor_x, y_top, g.advance_px, cfg, layout);
        glyph_rgb = { cfg.bg[0], cfg.bg[1], cfg.bg[2] };
        cursor_drawn = true;
      }
      self.blit_glyph(cp, cursor_x, baseline, glyph_rgb, layout.text_x, layout.text_max_x, layout.viewport_h);

      if (is_cursor && cfg.cursor_style == BAR)
      {
        self.draw_cursor(cell_x, y_top, g.advance_px, cfg, layout);
        cursor_drawn = true;
      }

      cursor_x += g.advance_px;
      prev_cp = cp;

      if (cursor_x >= layout.text_max_x)
      {
        if (line_idx + 1 >= total_lines)
        {
          done = true;
          break;
        }
        line_idx += 1;
        byte_pos = buf.text.line_to_byte(line_idx);
        it = buf.text.iter_from(byte_pos);
        cursor_x = line_origin;
        baseline += self.line_h;
        prev_cp = -1;
        y_top = baseline - self.ascent_px;
        if (y_top >= layout.viewport_h)
        {
          done = true;
          break;
        }

        if (cfg.highlight_current_line && line_idx == cur_lc.line)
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
        self.draw_gutter_number(line_idx, cur_lc.line, y_top, cfg, layout);
        break;
      }
    }
  }

  y_top = baseline - self.ascent_px;
  if (!cursor_drawn && byte_pos == buf.point && y_top < layout.viewport_h)
  {
    self.draw_cursor(cursor_x, y_top, self.space_adv_px, cfg, layout);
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

fn void Renderer.draw_mode_line(&self, Buffer* buf, UiConfig* cfg, UiLayout* layout)
{
  self.ensure_glyph_cache(cfg.font_px);

  self.draw_rect(0, layout.mode_y, self.fb_w, layout.mode_h, cfg.mode_line_bg);
  self.draw_rect(0, layout.mode_y, self.fb_w, 1, cfg.mode_line_border);

  LineCol lc     = buf.text.byte_to_line_col(buf.point);
  sz total_lines = buf.text.line_count();
  int text_y     = layout.mode_y + 4;

  @pool()
  {
    String name   = buf.path.len > 0 ? buf.path : "[scratch]";
    String prefix = buf.dirty ? "* " : "  ";
    String left   = string::tformat("%s%s", prefix, name);
    String right  = string::tformat("Ln %d, Col %d   %d lines", lc.line + 1, lc.col + 1, total_lines);

    int right_w = self.measure_string(right, cfg.font_px);
    int right_x = self.fb_w - cfg.pad_x - right_w;
    if (right_x < cfg.pad_x) right_x = cfg.pad_x;

    self.draw_string(left, cfg.pad_x, text_y, cfg.font_px, cfg.mode_line_fg, 0, right_x - cfg.pad_x, layout.mode_y + layout.mode_h);
    self.draw_string(right, right_x, text_y, cfg.font_px, cfg.mode_line_fg, 0, self.fb_w, layout.mode_y + layout.mode_h);
  };
}

fn void Renderer.draw_echo_line(&self, String text, bool is_error, UiConfig* cfg, UiLayout* layout)
{
  self.ensure_glyph_cache(cfg.font_px);

  self.draw_rect(0, layout.echo_y, self.fb_w, layout.echo_h, cfg.echo_bg);
  if (text.len == 0) return;

  char[3] col = is_error ? cfg.echo_error_fg : cfg.echo_fg;
  self.draw_string(text, cfg.pad_x, layout.echo_y + 4, cfg.font_px, col, 0, self.fb_w, self.fb_h);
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