module zz;
import std;

const int WIDTH  = 900;
const int HEIGHT = 600;


fn void draw_text(char[] fb, int fb_w, int fb_h, Font* font, TextBuf* buf, int x, int y, float pixel_size, char[3] rgb)
{
  float scale = stbtt_scale_for_pixel_height(&font.info, pixel_size);
  CInt ascent, descent, line_gap;
  stbtt_get_font_vmetrics(&font.info, &ascent, &descent, &line_gap);

  int baseline    =  y + (int)((float)ascent * scale);
  int line_height =  (int)((float)(ascent - descent + line_gap) * scale);
  int cursor_x    =  x;
  CInt prev_cp    = -1;

  ChunkIter it = buf.iter();
  while (true)
  {
    char[] text = it.next();
    if (text.len == 0) break;

    for (sz i = 0; i < text.len; i++)
    {
      if (text[i] == '\n')
      {
        cursor_x = x;
        baseline += line_height;
        prev_cp = -1;
        continue;
      }

      CInt cp = (CInt)text[i];

      if (prev_cp >= 0)
      {
        cursor_x += (int)((float)stbtt_get_codepoint_kern_advance(&font.info, prev_cp, cp) * scale);
      }

      CInt advance, lsb;
      stbtt_get_codepoint_hmetrics(&font.info, cp, &advance, &lsb);

      CInt x0, y0, x1, y1;
      stbtt_get_codepoint_bitmap_box(&font.info, cp, scale, scale, &x0, &y0, &x1, &y1);

      int bw = x1 - x0;
      int bh = y1 - y0;

      if (bw > 0 && bh > 0) @pool()
      {
        char[] glyph = mem::temp_array(char, (sz)bw * bh);
        stbtt_make_codepoint_bitmap(&font.info, glyph.ptr, bw, bh, bw, scale, scale, cp);

        for (int gy = 0; gy < bh; gy++)
        {
          int dy = baseline + y0 + gy;
          if (dy < 0 || dy >= fb_h) continue;

          for (int gx = 0; gx < bw; gx++)
          {
            int dx = cursor_x + x0 + gx;
            if (dx < 0 || dx >= fb_w) continue;

            uint alpha = glyph[(sz)gy * bw + gx];
            if (alpha == 0) continue;

            sz idx   = ((sz)dy * fb_w + dx) * 4;
            uint inv = 255 - alpha;
            fb[idx + 0] = (char)((rgb[0] * alpha + fb[idx + 0] * inv) / 255);
            fb[idx + 1] = (char)((rgb[1] * alpha + fb[idx + 1] * inv) / 255);
            fb[idx + 2] = (char)((rgb[2] * alpha + fb[idx + 2] * inv) / 255);
            fb[idx + 3] = 255;
          }
        }
      };

      cursor_x += (int)((float)advance * scale);
      prev_cp = cp;
    }
  }
}

fn void main()
{
  gfx::init("Hello")!!;
  defer gfx::finalize();
  GfxWindow* win = gfx::create_window("Hello", 200, 200, WIDTH, HEIGHT)!!;
  defer win.destroy();

  GfxPoint win_size = win.get_size();
  int fb_w          = win_size.x > 0 ? win_size.x : WIDTH;
  int fb_h          = win_size.y > 0 ? win_size.y : HEIGHT;

  char[] pixels = mem::new_array(char, (sz)fb_w * fb_h * 4);
  defer free(pixels);

  TextBuf text_buf;
  defer text_buf.free();

  Font font = load_font("/home/sudhanv/.local/share/fonts/sfmono/LigaSFMonoNerdFont-Regular.otf")!!; // adjust to a .ttf on your machine
  defer font.free();

  GfxSurface* surf = gfx::create_surface(pixels.ptr, fb_w, fb_h, RGBA8, win)!!;
  defer surf.destroy();

  while (!win.should_close())
  {
    GfxPoint cur = win.get_size();
    if (cur.x > 0 && cur.y > 0 && (cur.x != fb_w || cur.y != fb_h))
    {
      fb_w = cur.x;
      fb_h = cur.y;
      surf.destroy();
      free(pixels);
      pixels = mem::new_array(char, (sz)fb_w * fb_h * 4);
      surf = gfx::create_surface(pixels.ptr, fb_w, fb_h, RGBA8, win)!!;
    }

    for (sz i = 0; i < (sz)fb_w * fb_h; i++)
    {
      pixels[i * 4 + 0] = 30;
      pixels[i * 4 + 1] = 30;
      pixels[i * 4 + 2] = 36;
      pixels[i * 4 + 3] = 255;
    }

    draw_text(pixels, fb_w, fb_h, &font, &text_buf, 30, 30, 28.0f, { 240, 240, 245 });
    win.blit_surface(surf);

    if (try e = gfx::wait(gfx::WAIT_FOREVER))
    {
      switch (e.type)
      {
        case WINDOW_CLOSE:
          return;
        case KEY_CHAR:
          if (e.key_char.value >= 32 && e.key_char.value != 127)
          {
            text_buf.append_char((char)e.key_char.value);
          }
        case KEY_PRESSED:
          if (e.key.value == ESCAPE) return;
          if (e.key.value == ENTER)
          {
            text_buf.append_char('\n');
          }
          if (e.key.value == BACK_SPACE && text_buf.len() > 0)
          {
            text_buf.delete(text_buf.len() - 1, text_buf.len());
          }
        default:
          break;
      }
    }
  }
}