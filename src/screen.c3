module cub;
import std;
import libc;
import std::compression::deflate;
import std::hash::crc32;
import std::hash::adler32;

// Headless screen capture, deterministic virtual clock, text layout dump, PNG
// encode/decode + pixel diff, and live-session Unix socket helpers for agents.
// Zero cost in normal windowed runs: nothing here runs unless called via
// `require("screen")` or `cub --screen`.

struct CubScreenDiff
{
  int width;
  int height;
  int x;
  int y;
  int w;
  int h;
  long total_pixels;
  long diff_pixels;
  double diff_ratio;
}

// ---------------------------------------------------------------------------
// Virtual clock & headless framebuffer control
// ---------------------------------------------------------------------------

fn void cub_screen_clock_set(double ms) @export("cub_screen_clock_set")
{
  if (ms >= 0)
  {
    g_fake_clock = true;
    g_fake_now_ms = ms;
  }
  else
  {
    g_fake_clock = false;
  }
}

fn double cub_screen_clock_advance(double delta_ms) @export("cub_screen_clock_advance")
{
  if (g_fake_clock)
  {
    g_fake_now_ms += delta_ms;
    return g_fake_now_ms;
  }
  return cub_sys_now_ms();
}

fn double cub_screen_timer_due_ms() @export("cub_screen_timer_due_ms")
{
  return g_timer_at_ms;
}

fn int cub_screen_timer_take_due() @export("cub_screen_timer_take_due")
{
  return sys_timer_take_due() ? 1 : 0;
}

// Sets the display scale of a headless session, where no platform reports one.
// The caller re-applies the config and the font size, then sends RESIZE, as a
// backend's scale change does.
fn int cub_screen_set_scale(float scale) @export("cub_screen_set_scale")
{
  if (g_win != null || !(scale >= DISPLAY_SCALE_MIN && scale <= DISPLAY_SCALE_MAX)) return CUB_E_INVALID;
  g_display_scale = scale;
  ui_state().redraw = true;
  return CUB_OK;
}

fn int cub_screen_open(int w, int h) @export("cub_screen_open")
{
  if (w <= 0 || h <= 0 || w > 8192 || h > 8192) return CUB_E_INVALID;
  UiState* u = ui_state();
  if (catch u.r.alloc_fb(w, h, null)) return CUB_E_IO;
  u.r.headless = false;
  u.r.cached_px = 0;
  u.layout_gen += 1;
  u.redraw = true;
  return CUB_OK;
}

fn int cub_screen_resize(int w, int h) @export("cub_screen_resize")
{
  if (w <= 0 || h <= 0 || w > 8192 || h > 8192) return CUB_E_INVALID;
  UiState* u = ui_state();
  if (catch u.r.alloc_fb(w, h, null)) return CUB_E_IO;
  u.layout_gen += 1;
  u.redraw = true;
  return CUB_OK;
}

fn int cub_screen_draw() @export("cub_screen_draw")
{
  ui_draw(null);
  return CUB_OK;
}

// ---------------------------------------------------------------------------
// Zero-dependency PNG encoder & decoder (RGB24 / RGBA32, std::compression)
// ---------------------------------------------------------------------------

fn void put_be32(char[] dst, sz off, uint v) @inline
{
  dst[off + 0] = (char)((v >> 24) & 0xFF);
  dst[off + 1] = (char)((v >> 16) & 0xFF);
  dst[off + 2] = (char)((v >> 8) & 0xFF);
  dst[off + 3] = (char)(v & 0xFF);
}

fn uint get_be32(char[] src, sz off) @inline
{
  return ((uint)src[off + 0] << 24)
       | ((uint)src[off + 1] << 16)
       | ((uint)src[off + 2] << 8)
       | ((uint)src[off + 3]);
}

fn void append_png_chunk(List{char}* out, char[4] tag, char[] data)
{
  char[4] hdr;
  put_be32(hdr[..], 0, (uint)data.len);
  out.push_all(hdr[..]);
  out.push_all(tag[..]);
  if (data.len > 0) out.push_all(data);

  Crc32 crc;
  crc.init();
  crc.update(tag[..]);
  if (data.len > 0) crc.update(data);
  put_be32(hdr[..], 0, crc.final());
  out.push_all(hdr[..]);
}

fn bool png_save_rgb(String path, int w, int h, char[] rgb)
{
  if (w <= 0 || h <= 0 || rgb.len < (sz)w * h * 3) return false;
  sz stride = (sz)w * 3;
  sz raw_len = (sz)h * (1 + stride);
  char[] raw = mem::new_array(char, raw_len);
  defer free(raw);

  for (int row = 0; row < h; row++)
  {
    sz dst = (sz)row * (1 + stride);
    raw[dst] = 0; // filter 0: None
    mem::copy(&raw[dst + 1], &rgb[(sz)row * stride], stride);
  }

  char[]? deflated = deflate::compress(mem, raw, 3);
  if (catch deflated) return false;
  defer free(deflated);

  char[] zlib_buf = mem::new_array(char, 2 + deflated.len + 4);
  defer free(zlib_buf);
  zlib_buf[0] = 0x78;
  zlib_buf[1] = 0x9C;
  if (deflated.len > 0) mem::copy(&zlib_buf[2], deflated.ptr, deflated.len);
  put_be32(zlib_buf, 2 + deflated.len, adler32::hash(raw));

  List{char} png;
  png.init(mem, 64 + zlib_buf.len);
  defer png.free();

  char[8] sig = { 0x89, 'P', 'N', 'G', 0x0D, 0x0A, 0x1A, 0x0A };
  png.push_all(sig[..]);

  char[13] ihdr;
  put_be32(ihdr[..], 0, (uint)w);
  put_be32(ihdr[..], 4, (uint)h);
  ihdr[8] = 8;  // bit depth
  ihdr[9] = 2;  // color type: RGB
  ihdr[10] = 0; // compression
  ihdr[11] = 0; // filter
  ihdr[12] = 0; // interlace
  append_png_chunk(&png, { 'I', 'H', 'D', 'R' }, ihdr[..]);
  append_png_chunk(&png, { 'I', 'D', 'A', 'T' }, zlib_buf);
  append_png_chunk(&png, { 'I', 'E', 'N', 'D' }, {});

  if (catch file::save(path, png.array_view())) return false;
  return true;
}

fn char paeth_predictor(int a, int b, int c) @inline
{
  int p = a + b - c;
  int pa = p >= a ? p - a : a - p;
  int pb = p >= b ? p - b : b - p;
  int pc = p >= c ? p - c : c - p;
  if (pa <= pb && pa <= pc) return (char)a;
  if (pb <= pc) return (char)b;
  return (char)c;
}

fn bool png_load_rgb(String path, int* out_w, int* out_h, char[]* out_rgb)
{
  char[]? loaded = file::load(mem, path);
  if (catch loaded) return false;
  char[] data = loaded;
  defer free(data);

  char[8] sig = { 0x89, 'P', 'N', 'G', 0x0D, 0x0A, 0x1A, 0x0A };
  if (data.len < 33) return false;
  for (sz i = 0; i < 8; i++) if (data[i] != sig[i]) return false;

  int w = 0;
  int h = 0;
  int bpp = 0;
  bool got_ihdr = false;
  List{char} idat;
  idat.init(mem);
  defer idat.free();

  sz pos = 8;
  while (pos + 12 <= data.len)
  {
    uint clen = get_be32(data, pos);
    if ((sz)clen > data.len - pos - 12) return false;
    char[4] tag = { data[pos + 4], data[pos + 5], data[pos + 6], data[pos + 7] };
    char[] body = clen > 0 ? data[pos + 8:clen] : (char[]){};
    pos += 12 + (sz)clen;

    if (tag[0] == 'I' && tag[1] == 'H' && tag[2] == 'D' && tag[3] == 'R')
    {
      if (clen != 13) return false;
      w = (int)get_be32(body, 0);
      h = (int)get_be32(body, 4);
      char depth = body[8];
      char ctype = body[9];
      char comp  = body[10];
      char filt  = body[11];
      char inter = body[12];
      if (w <= 0 || h <= 0 || w > 16384 || h > 16384) return false;
      if (depth != 8 || comp != 0 || filt != 0 || inter != 0) return false;
      if (ctype == 2) { bpp = 3; }
      else if (ctype == 6) { bpp = 4; }
      else { return false; }
      got_ihdr = true;
    }
    else if (tag[0] == 'I' && tag[1] == 'D' && tag[2] == 'A' && tag[3] == 'T')
    {
      if (body.len > 0) idat.push_all(body);
    }
    else if (tag[0] == 'I' && tag[1] == 'E' && tag[2] == 'N' && tag[3] == 'D')
    {
      break;
    }
  }

  if (!got_ihdr || idat.len() < 6) return false;
  char[] zdata = idat.array_view();
  sz zoff = 2;
  if ((zdata[1] & 0x20) != 0) zoff += 4; // FDICT
  if (zdata.len < zoff + 4) return false;

  char[]? raw_opt = deflate::decompress(mem, zdata[zoff:(zdata.len - zoff - 4)]);
  if (catch raw_opt) return false;
  char[] raw = raw_opt;
  defer free(raw);

  sz row_bytes = (sz)w * (sz)bpp;
  if (raw.len < (sz)h * (1 + row_bytes)) return false;

  char[] recon = mem::new_array(char, (sz)h * row_bytes);
  defer free(recon);

  for (int row = 0; row < h; row++)
  {
    sz src = (sz)row * (1 + row_bytes);
    char ftype = raw[src];
    sz dst = (sz)row * row_bytes;
    sz prev = row > 0 ? (sz)(row - 1) * row_bytes : 0;
    for (sz i = 0; i < row_bytes; i++)
    {
      int x = (int)raw[src + 1 + i];
      int a = i >= (sz)bpp ? (int)recon[dst + i - (sz)bpp] : 0;
      int b = row > 0 ? (int)recon[prev + i] : 0;
      int c = (row > 0 && i >= (sz)bpp) ? (int)recon[prev + i - (sz)bpp] : 0;
      int val = x;
      switch (ftype)
      {
        case 0: val = x;
        case 1: val = (x + a) & 0xFF;
        case 2: val = (x + b) & 0xFF;
        case 3: val = (x + ((a + b) >> 1)) & 0xFF;
        case 4: val = (x + (int)paeth_predictor(a, b, c)) & 0xFF;
        default: return false;
      }
      recon[dst + i] = (char)val;
    }
  }

  char[] rgb = mem::new_array(char, (sz)w * h * 3);
  if (bpp == 3)
  {
    mem::copy(rgb.ptr, recon.ptr, rgb.len);
  }
  else
  {
    sz npix = (sz)w * h;
    for (sz i = 0; i < npix; i++)
    {
      rgb[i * 3 + 0] = recon[i * 4 + 0];
      rgb[i * 3 + 1] = recon[i * 4 + 1];
      rgb[i * 3 + 2] = recon[i * 4 + 2];
    }
  }
  *out_w = w;
  *out_h = h;
  *out_rgb = rgb;
  return true;
}

// ---------------------------------------------------------------------------
// Screenshot & Diff exports
// ---------------------------------------------------------------------------

fn int cub_screen_shot(char* path, long path_len, int x, int y, int w, int h, int zoom) @export("cub_screen_shot")
{
  if (!valid_text(path, path_len) || path_len == 0) return CUB_E_INVALID;
  ui_draw(null);

  Renderer* r = &g_ui.r;
  if (r.fb_w <= 0 || r.fb_h <= 0 || r.pixels.len < (sz)r.fb_w * r.fb_h * 4) return CUB_E_INVALID;

  int sx = x < 0 ? 0 : (x > r.fb_w ? r.fb_w : x);
  int sy = y < 0 ? 0 : (y > r.fb_h ? r.fb_h : y);
  int sw = w <= 0 ? (r.fb_w - sx) : w;
  int sh = h <= 0 ? (r.fb_h - sy) : h;
  if (sx + sw > r.fb_w) sw = r.fb_w - sx;
  if (sy + sh > r.fb_h) sh = r.fb_h - sy;
  if (sw <= 0 || sh <= 0) return CUB_E_RANGE;

  int z = zoom < 1 ? 1 : (zoom > 16 ? 16 : zoom);
  int ow = sw * z;
  int oh = sh * z;
  char[] rgb = mem::new_array(char, (sz)ow * oh * 3);
  defer free(rgb);

  for (int row = 0; row < sh; row++)
  {
    for (int col = 0; col < sw; col++)
    {
      sz src = ((sz)(sy + row) * (sz)r.fb_w + (sz)(sx + col)) * 4;
      char cr = r.pixels[src + 2];
      char cg = r.pixels[src + 1];
      char cb = r.pixels[src + 0];
      for (int zy = 0; zy < z; zy++)
      {
        sz dst_row = ((sz)(row * z + zy) * (sz)ow + (sz)(col * z)) * 3;
        for (int zx = 0; zx < z; zx++)
        {
          rgb[dst_row + (sz)zx * 3 + 0] = cr;
          rgb[dst_row + (sz)zx * 3 + 1] = cg;
          rgb[dst_row + (sz)zx * 3 + 2] = cb;
        }
      }
    }
  }

  String p = (String)path[:(sz)path_len];
  return png_save_rgb(p, ow, oh, rgb) ? CUB_OK : CUB_E_IO;
}

fn int cub_screen_diff(char* path_a, long len_a, char* path_b, long len_b,
                       char* out_path, long out_len, int zoom, CubScreenDiff* stats) @export("cub_screen_diff")
{
  if (!valid_text(path_a, len_a) || len_a == 0 || !valid_text(path_b, len_b) || len_b == 0 || stats == null)
  {
    return CUB_E_INVALID;
  }
  if (out_len < 0 || (out_len > 0 && out_path == null)) return CUB_E_INVALID;

  int wa, ha, wb, hb;
  char[] ra, rb;
  if (!png_load_rgb((String)path_a[:(sz)len_a], &wa, &ha, &ra)) return CUB_E_IO;
  defer free(ra);
  if (!png_load_rgb((String)path_b[:(sz)len_b], &wb, &hb, &rb)) return CUB_E_IO;
  defer free(rb);

  if (wa != wb || ha != hb) return CUB_E_RANGE;

  long total = (long)wa * ha;
  long diff_count = 0;
  int min_x = wa;
  int min_y = ha;
  int max_x = -1;
  int max_y = -1;

  for (int row = 0; row < ha; row++)
  {
    for (int col = 0; col < wa; col++)
    {
      sz idx = ((sz)row * (sz)wa + (sz)col) * 3;
      if (ra[idx] != rb[idx] || ra[idx + 1] != rb[idx + 1] || ra[idx + 2] != rb[idx + 2])
      {
        diff_count += 1;
        if (col < min_x) min_x = col;
        if (row < min_y) min_y = row;
        if (col > max_x) max_x = col;
        if (row > max_y) max_y = row;
      }
    }
  }

  *stats = {
    .width = wa,
    .height = ha,
    .x = diff_count > 0 ? min_x : 0,
    .y = diff_count > 0 ? min_y : 0,
    .w = diff_count > 0 ? (max_x - min_x + 1) : 0,
    .h = diff_count > 0 ? (max_y - min_y + 1) : 0,
    .total_pixels = total,
    .diff_pixels = diff_count,
    .diff_ratio = total > 0 ? (double)diff_count / (double)total : 0.0,
  };

  if (out_len > 0)
  {
    int pad = 12;
    int cx0 = diff_count > 0 ? (min_x > pad ? min_x - pad : 0) : 0;
    int cy0 = diff_count > 0 ? (min_y > pad ? min_y - pad : 0) : 0;
    int cx1 = diff_count > 0 ? (max_x + 1 + pad < wa ? max_x + 1 + pad : wa) : wa;
    int cy1 = diff_count > 0 ? (max_y + 1 + pad < ha ? max_y + 1 + pad : ha) : ha;
    int cw = cx1 - cx0;
    int ch = cy1 - cy0;
    int z = zoom <= 0 ? (diff_count > 0 ? 2 : 1) : (zoom > 16 ? 16 : zoom);
    int ow = cw * z;
    int oh = ch * z;
    char[] img = mem::new_array(char, (sz)ow * oh * 3);
    defer free(img);

    for (int row = 0; row < ch; row++)
    {
      for (int col = 0; col < cw; col++)
      {
        sz idx = ((sz)(cy0 + row) * (sz)wa + (sz)(cx0 + col)) * 3;
        bool changed = ra[idx] != rb[idx] || ra[idx + 1] != rb[idx + 1] || ra[idx + 2] != rb[idx + 2];
        char cr = changed ? 255 : (char)(rb[idx + 0] / 2);
        char cg = changed ? 0   : (char)(rb[idx + 1] / 2);
        char cb = changed ? 255 : (char)(rb[idx + 2] / 2);
        for (int zy = 0; zy < z; zy++)
        {
          sz dst_row = ((sz)(row * z + zy) * (sz)ow + (sz)(col * z)) * 3;
          for (int zx = 0; zx < z; zx++)
          {
            img[dst_row + (sz)zx * 3 + 0] = cr;
            img[dst_row + (sz)zx * 3 + 1] = cg;
            img[dst_row + (sz)zx * 3 + 2] = cb;
          }
        }
      }
    }
    if (!png_save_rgb((String)out_path[:(sz)out_len], ow, oh, img)) return CUB_E_IO;
  }

  return CUB_OK;
}

// ---------------------------------------------------------------------------
// Text dump directly from rendered UiView.rows / layout / mode line / echo
// ---------------------------------------------------------------------------

fn void dump_escaped(DString* ds, String s)
{
  ds.append_char('"');
  for (sz i = 0; i < s.len; i++)
  {
    char c = s[i];
    switch (c)
    {
      case '"':  ds.append("\\\"");
      case '\\': ds.append("\\\\");
      case '\n': ds.append("\\n");
      case '\r': ds.append("\\r");
      case '\t': ds.append("\\t");
      default:
        if (c < 0x20 || c == 0x7F)
        {
          ds.appendf("\\x%02x", (uint)c);
        }
        else
        {
          ds.append_char(c);
        }
    }
  }
  ds.append_char('"');
}

fn void dump_one_view(DString* ds, UiState* u, int slot, CubViewRect* rc,
                      String mode_left, String mode_right, int echo_y, bool include_faces)
{
  UiView* v = &u.views[slot];
  long vid = handle_encode(&g_view_gens, (sz)slot);
  TextBuf* text = api_buf(v.state.buf);
  UiConfig vcfg = view_cfg(u, v);
  NarrowBounds nb = text != null
    ? compute_narrow_bounds(text, v.narrowed, v.narrow_start, v.narrow_end)
    : (NarrowBounds){ .line_count = 1 };
  UiLayout layout = u.r.view_layout(&vcfg, rc, nb.line_count, v.prompt);

  bool is_minibuffer = rc.y >= echo_y && rc.h > 0;
  String kind = is_minibuffer ? "minibuffer"
    : ((rc.flags & CUB_VIEW_SHOW_MODE_LINE) != 0 ? "window" : "bar");

  ds.appendf("%s id=%d rect=%d,%d,%d,%d text=%d,%d,%d,%d",
    kind, vid, rc.x, rc.y, rc.w, rc.h,
    layout.text_x, layout.text_y, layout.text_max_x, layout.text_y1);
  if ((rc.flags & CUB_VIEW_ACTIVE) != 0) ds.append(" active");
  if (v.state.wrap != 0) ds.append(" wrap");
  if (v.narrowed) ds.appendf(" narrow=%d..%d", v.narrow_start, v.narrow_end);
  ds.append_char('\n');

  if (v.prompt.len > 0)
  {
    ds.append("  prompt ");
    dump_escaped(ds, v.prompt);
    ds.append_char('\n');
  }

  if (text != null)
  {
    // Cursor position using the exact same row geometry as draw_view (supports uneven row heights).
    if ((rc.flags & CUB_VIEW_HIDE_CURSOR) != 0)
    {
      ds.append("  cursor hidden\n");
    }
    else
    {
      sz pt = clamp_sz(v.state.point, nb.start_byte, nb.end_byte);
      sz cur_line = text.byte_to_line(pt);
      sz cur_col = pt - text.line_to_byte(cur_line);
      bool found = false;
      for (sz ri = 0; ri < v.rows_len; ri++)
      {
        VisualRow* r = &v.rows[ri];
        bool on_row = false;
        if (r.is_folded)
        {
          on_row = cur_line == r.line && pt >= r.byte_start && pt <= r.byte_end;
        }
        else if (pt >= r.byte_start && (pt < r.byte_end || (r.is_last && pt == r.byte_end)))
        {
          on_row = true;
        }
        if (on_row)
        {
          int rel_x = u.r.point_x_in_row(text, r.byte_start, pt, &vcfg);
          int abs_x = layout.text_x - (v.state.wrap != 0 ? 0 : v.state.scroll_x) + rel_x;
          ds.appendf("  cursor pos=%d line=%d col=%d x=%d y=%d h=%d\n",
            (long)pt, (long)cur_line + 1, (long)cur_col + 1, abs_x, r.y_top, r.height);
          found = true;
          break;
        }
      }
      if (!found)
      {
        ds.appendf("  cursor pos=%d line=%d col=%d offscreen\n",
          (long)pt, (long)cur_line + 1, (long)cur_col + 1);
      }
    }

    // Selection
    if (v.state.mark_active != 0 && v.state.point != v.state.mark)
    {
      long sa = v.state.point < v.state.mark ? v.state.point : v.state.mark;
      long sb = v.state.point > v.state.mark ? v.state.point : v.state.mark;
      ds.appendf("  selection %d..%d\n", sa, sb);
    }

    // Scrollbar (exact formula from cub_view_scrollbar)
    sz hidden = v.folds.hidden_count_in((long)nb.start_line, (long)nb.end_line, (long)nb.start_line);
    sz vis_total = nb.line_count > hidden ? nb.line_count - hidden : 1;
    if (layout.scrollbar_w > 0 && vis_total > layout.visible_lines && layout.viewport_h > 0)
    {
      sz top_line = v.rows_len > 0 ? v.rows[0].line : nb.start_line;
      sz hidden_above = v.folds.hidden_count_in((long)nb.start_line, (long)top_line, (long)nb.start_line);
      sz rel_top = top_line >= nb.start_line ? (top_line - nb.start_line) : 0;
      if (rel_top >= hidden_above) { rel_top -= hidden_above; } else { rel_top = 0; }
      int thumb_h = (int)((sz)layout.viewport_h * layout.visible_lines / vis_total);
      int min_thumb = scale_px(20, g_display_scale);
      if (thumb_h < min_thumb) thumb_h = min_thumb;
      if (thumb_h > layout.viewport_h) thumb_h = layout.viewport_h;
      sz max_scroll = vis_total - layout.visible_lines;
      sz scrolled = rel_top > max_scroll ? max_scroll : rel_top;
      int thumb_y = layout.y0 + (max_scroll > 0 ? (int)((sz)(layout.viewport_h - thumb_h) * scrolled / max_scroll) : 0);
      ds.appendf("  scrollbar x=%d w=%d track=%d+%d thumb=%d+%d\n",
        layout.scrollbar_x, layout.scrollbar_w, layout.y0, layout.viewport_h, thumb_y, thumb_h);
    }

    // Visible rows directly from v.rows[]
    for (sz ri = 0; ri < v.rows_len; ri++)
    {
      VisualRow* r = &v.rows[ri];
      ds.appendf("  row %d line=%d bytes=%d..%d y=%d h=%d",
        (long)ri, (long)r.line + 1, (long)r.byte_start, (long)r.byte_end, r.y_top, r.height);
      if (r.is_folded) ds.appendf(" fold=%d", (long)r.fold_end_line + 1);
      ds.append_char(' ');
      sz rlen = r.byte_end > r.byte_start ? r.byte_end - r.byte_start : 0;
      if (rlen > 0)
      {
        sz cap_len = rlen > 512 ? 512 : rlen;
        char[] rbuf = mem::new_array(char, cap_len);
        text.read(r.byte_start, rbuf);
        dump_escaped(ds, (String)rbuf);
        free(rbuf);
        if (rlen > cap_len) ds.appendf("(+%dB)", (long)(rlen - cap_len));
      }
      else
      {
        ds.append("\"\"");
      }
      if (include_faces && v.spans.spans.len > 0)
      {
        bool has_faces = false;
        for (sz si = 0; si < v.spans.spans.len; si++)
        {
          Span sp = v.spans.spans[si];
          if (sp.end <= (long)r.byte_start) continue;
          if (sp.start >= (long)r.byte_end) break;
          if (!has_faces) { ds.append(" faces=["); has_faces = true; }
          else { ds.append_char(','); }
          long fs = sp.start < (long)r.byte_start ? (long)r.byte_start : sp.start;
          long fe = sp.end > (long)r.byte_end ? (long)r.byte_end : sp.end;
          ds.appendf("%d..%d:%d", fs, fe, sp.face);
        }
        if (has_faces) ds.append_char(']');
      }
      ds.append_char('\n');
    }
  }

  if ((rc.flags & CUB_VIEW_SHOW_MODE_LINE) != 0)
  {
    char[512] lbuf;
    char[512] rbuf;
    String l_exp = expand_mode_line(lbuf[..], mode_left, text, v.state.point, vcfg.tab_width,
      v.state.scroll_line, layout.visible_lines, text != null ? &nb : null, &v.folds,
      v.rows[:v.rows_len], layout.text_y, layout.text_y1, v.state.wrap != 0,
      v.state.scroll_row_byte, v.state.scroll_y_px);
    String r_exp = expand_mode_line(rbuf[..], mode_right, text, v.state.point, vcfg.tab_width,
      v.state.scroll_line, layout.visible_lines, text != null ? &nb : null, &v.folds,
      v.rows[:v.rows_len], layout.text_y, layout.text_y1, v.state.wrap != 0,
      v.state.scroll_row_byte, v.state.scroll_y_px);
    ds.append("  mode_line left=");
    dump_escaped(ds, l_exp);
    ds.append(" right=");
    dump_escaped(ds, r_exp);
    ds.append_char('\n');
  }
}

fn long cub_screen_dump(int include_faces, char* out, long cap) @export("cub_screen_dump")
{
  if (cap < 0 || (cap > 0 && out == null)) return CUB_E_INVALID;
  ui_draw(null);

  UiState* u = ui_state();
  UiLayout win_layout = u.r.layout(&u.cfg, 1);

  DString ds;
  ds.init(mem, 2048);
  defer ds.free();

  ds.appendf("screen %dx%d font_px=%.1f\n", u.r.fb_w, u.r.fb_h, (double)u.cfg.font_px);

  if (u.views_set)
  {
    for (int i = 0; i < u.order_len; i++)
    {
      int slot = u.order[i];
      UiView* v = &u.views[slot];
      dump_one_view(&ds, u, slot, &v.rect, v.mode_left, v.mode_right, win_layout.echo_y, include_faces != 0);
    }
  }
  else
  {
    CubViewRect rect = u.r.default_rect(&u.cfg);
    for (int slot = 0; slot < MAX_VIEWS; slot++)
    {
      if (!u.views[slot].used) continue;
      dump_one_view(&ds, u, slot, &rect, u.mode_left, u.mode_right, win_layout.echo_y, include_faces != 0);
      break;
    }
  }

  ds.appendf("echo y=%d h=%d", win_layout.echo_y, win_layout.echo_h);
  if (u.echo_error) ds.append(" error");
  ds.append_char(' ');
  dump_escaped(&ds, u.echo);
  ds.append_char('\n');

  String view_str = ds.str_view();
  if (out != null && cap >= (long)view_str.len && view_str.len > 0)
  {
    mem::copy(out, view_str.ptr, view_str.len);
  }
  return (long)view_str.len;
}

// ---------------------------------------------------------------------------
// Private local Unix socket helpers for live `--screen --socket PATH`
// ---------------------------------------------------------------------------

const int SCREEN_AF_UNIX = 1;
const int SCREEN_SOCK_STREAM = 1;

struct ScreenSockaddrUn
{
  ushort sun_family;
  char[108] sun_path;
}

extern fn CInt sc_socket(CInt domain, CInt type, CInt protocol) @cname("socket");
extern fn CInt sc_bind(CInt fd, void* addr, uint addrlen) @cname("bind");
extern fn CInt sc_listen(CInt fd, CInt backlog) @cname("listen");
extern fn CInt sc_accept(CInt fd, void* addr, uint* addrlen) @cname("accept");
extern fn CInt sc_chmod(ZString path, uint mode) @cname("chmod");
extern fn CInt sc_unlink(ZString path) @cname("unlink");
extern fn CInt sc_close(CInt fd) @cname("close");
extern fn long sc_read(CInt fd, void* buf, usz count) @cname("read");
extern fn long sc_write(CInt fd, void* buf, usz count) @cname("write");

fn int cub_screen_sock_listen(char* path, long len) @export("cub_screen_sock_listen")
{
  if (!valid_text(path, len) || len <= 0 || len >= 107) return CUB_E_INVALID;
  CInt fd = sc_socket(SCREEN_AF_UNIX, SCREEN_SOCK_STREAM, 0);
  if (fd < 0) return CUB_E_IO;

  ScreenSockaddrUn addr = {};
  addr.sun_family = SCREEN_AF_UNIX;
  mem::copy(&addr.sun_path[0], path, (sz)len);
  addr.sun_path[(sz)len] = 0;

  // An existing path makes bind fail: it may be a file or another session's socket.
  if (sc_bind(fd, &addr, (uint)(2 + len + 1)) != 0)
  {
    sc_close(fd);
    return CUB_E_IO;
  }
  sc_chmod((ZString)&addr.sun_path[0], 0o600);
  if (sc_listen(fd, 4) != 0)
  {
    sc_close(fd);
    sc_unlink((ZString)&addr.sun_path[0]);
    return CUB_E_IO;
  }
  return (int)fd;
}

fn int cub_screen_sock_accept(int lfd) @export("cub_screen_sock_accept")
{
  if (lfd < 0) return -1;
  return (int)sc_accept((CInt)lfd, null, null);
}

fn long cub_screen_sock_read_line(int fd, char* out, long cap) @export("cub_screen_sock_read_line")
{
  if (fd < 0 || out == null || cap <= 0) return -1;
  long n = 0;
  while (n < cap)
  {
    char c;
    long r = sc_read((CInt)fd, &c, 1);
    if (r <= 0) return n > 0 ? n : -1;
    if (c == '\n') break;
    if (c != '\r') out[n++] = c;
  }
  return n;
}

fn int cub_screen_sock_write(int fd, char* data, long len) @export("cub_screen_sock_write")
{
  if (fd < 0 || (len > 0 && data == null) || len < 0) return CUB_E_INVALID;
  long sent = 0;
  while (sent < len)
  {
    long w = sc_write((CInt)fd, data + sent, (usz)(len - sent));
    if (w <= 0) return CUB_E_IO;
    sent += w;
  }
  return CUB_OK;
}

fn void cub_screen_sock_close(int fd) @export("cub_screen_sock_close")
{
  if (fd >= 0) sc_close((CInt)fd);
}

fn void cub_screen_sock_unlink(char* path, long len) @export("cub_screen_sock_unlink")
{
  if (!valid_text(path, len) || len <= 0 || len >= 107) return;
  char[108] buf;
  mem::copy(&buf[0], path, (sz)len);
  buf[(sz)len] = 0;
  sc_unlink((ZString)&buf[0]);
}

// ---------------------------------------------------------------------------
// CLI entry point for `cub --screen [--socket PATH] [files...]`
// ---------------------------------------------------------------------------

fn int lua_run_screen_session(String[] args)
{
  String sock_path = "";
  List{String} file_args;
  file_args.init(mem);
  defer file_args.free();

  for (sz i = 0; i < args.len; i++)
  {
    if (args[i] == "--socket" && i + 1 < args.len)
    {
      sock_path = args[i + 1];
      i += 1;
    }
    else
    {
      file_args.push(args[i]);
    }
  }

  sys_reset(true, null);
  defer sys_reset(false, null);
  ui_open_headless();
  defer ui_close();

  LuaRt rt;
  defer rt.close();
  if (!rt.init(file_args.array_view(), true)) return 1;

  String code;
  @pool()
  {
    if (sock_path.len > 0)
    {
      // Pass socket path via global to avoid escaping pitfalls.
      lua_pushlstring(rt.l, sock_path.ptr, (usz)sock_path.len);
      lua_setglobal(rt.l, "_cub_screen_socket");
    }
    code = "require('screen').serve(_cub_screen_socket)";
    if (luaL_loadbuffer(rt.l, code.ptr, (usz)code.len, "@screen_session") != LUA_OK)
    {
      rt.report_top();
      return 1;
    }
    return rt.call(0, 0) ? 0 : 1;
  };
}
