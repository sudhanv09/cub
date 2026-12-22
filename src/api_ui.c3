module cub;
import std;

// Pixels ABI (owner: UI slice). Internal entry points used by the runtime loop:
//   fn void? ui_open(GfxWindow* win)   create the framebuffer and blit surface for the window
//   fn void ui_open_headless()         fixed metrics, 800x600 offscreen framebuffer (batch/tests)
//   fn void ui_close()                 free everything and reset to defaults
//   fn bool ui_wants_redraw()          true after cub_ui_redraw, any setter, or ui_mark_resized
//   fn void ui_set_focus(bool focused) without focus the cursor is drawn hollow
//   fn void ui_draw(GfxWindow* win)    sync size, render, blit, clear the flag
//   fn void ui_mark_resized()
//
// All UI state is global. Setters may run before ui_open (font, config, echo...);
// ui_close resets everything, including the font, all views and all faces.

const int MAX_VIEWS     = 256;
const int DEFAULT_FB_W  = 900;
const int DEFAULT_FB_H  = 600;
const int HEADLESS_FB_W = 800;
const int HEADLESS_FB_H = 600;

struct UiView
{
  bool used;
  CubViewState state;
  CubViewRect rect;
  SpanSet spans;
  String mode_left;
  String mode_right;
  String prompt;
  int prompt_face;
  PointXCache point_x_cache;
}

fn void UiView.release(&self)
{
  self.spans.free();
  self.point_x_cache.free_store();
  if (self.mode_left.len > 0) free(self.mode_left);
  if (self.mode_right.len > 0) free(self.mode_right);
  if (self.prompt.len > 0) free(self.prompt);
  *self = {};
}

struct UiState
{
  bool inited;
  bool redraw;
  ulong layout_gen;        // bumped when glyph advances or tab width may change
  Renderer r;
  UiConfig cfg;
  UiView[MAX_VIEWS] views;
  bool views_set;          // cub_ui_set_views was called: draw `order`, not the 0.2 default view
  int order_len;
  int[MAX_VIEWS] order;    // view slots in paint order
  String echo;
  bool echo_error;
  String mode_left;        // global mode line of the 0.2 default view
  String mode_right;
}

UiState g_ui;
// View generations outlive ui_close, so ids from an earlier session stay stale.
uint[MAX_VIEWS] g_view_gens;

fn UiState* ui_state()
{
  if (!g_ui.inited)
  {
    g_ui.cfg = default_ui_config();
    g_ui.inited = true;
  }
  return &g_ui;
}

fn void? ui_open(GfxWindow* win)
{
  UiState* u = ui_state();
  GfxPoint size = win.get_size();
  u.r.headless = false;
  u.r.invalidate_metrics();
  u.r.alloc_fb(size.x > 0 ? size.x : DEFAULT_FB_W, size.y > 0 ? size.y : DEFAULT_FB_H, win)!;
  u.layout_gen += 1;
  u.redraw = true;
}

fn void ui_open_headless()
{
  UiState* u = ui_state();
  u.r.headless = true;
  u.r.invalidate_metrics();
  u.r.alloc_fb(HEADLESS_FB_W, HEADLESS_FB_H)!!;
  u.layout_gen += 1;
  u.redraw = true;
}

fn void ui_close()
{
  for (sz i = 0; i < MAX_VIEWS; i++)
  {
    if (g_ui.views[i].used) g_view_gens[i] += 1;
    g_ui.views[i].release();
  }
  faces_reset();
  fonts_reset();
  if (g_ui.echo.len > 0) free(g_ui.echo);
  if (g_ui.mode_left.len > 0) free(g_ui.mode_left);
  if (g_ui.mode_right.len > 0) free(g_ui.mode_right);
  g_ui.r.free();
  g_ui = {};
}

fn bool ui_wants_redraw() => ui_state().redraw;

fn void ui_set_focus(bool focused)
{
  UiState* u = ui_state();
  u.r.unfocused = !focused;
  u.redraw = true;
}

fn void ui_mark_resized()
{
  ui_state().redraw = true;
}

fn UiView* ui_view(long id)
{
  long slot = handle_slot(&g_view_gens, id);
  if (slot < 0) return null;
  UiView* v = &ui_state().views[(sz)slot];
  return v.used ? v : null;
}

// The rect a view is laid out in: its own once cub_ui_set_views was called, else the
// 0.2 full-window rect.
fn CubViewRect ui_view_rect(UiState* u, UiView* v)
{
  return u.views_set ? v.rect : u.r.default_rect(&u.cfg);
}

fn UiLayout ui_view_layout(UiState* u, UiView* v, TextBuf* text)
{
  CubViewRect rect = ui_view_rect(u, v);
  return u.r.view_layout(&u.cfg, &rect, text.line_count(), v.prompt);
}

// Draws one view (text, prompt, mode line, dividers) inside `rect`.
fn void ui_draw_view(UiState* u, UiView* v, CubViewRect* rect, String mode_left, String mode_right)
{
  TextBuf* text   = api_buf(v.state.buf);
  UiLayout layout = u.r.view_layout(&u.cfg, rect, text != null ? text.line_count() : 1, v.prompt);
  if (text != null)
  {
    u.r.draw_view(&v.state, text, &v.spans, &u.cfg, &layout);
    u.r.draw_prompt(v.prompt, v.prompt_face, &u.cfg, &layout);
  }
  u.r.draw_mode_line(mode_left, mode_right, text, v.state.point, v.state.scroll_line, &u.cfg, &layout);
  u.r.draw_dividers(&u.cfg, &layout);
}

// Echo text while a view (the minibuffer) covers the echo row: after the end of the
// view's first visible line, pulled left over the input when it would not fit.
fn void ui_draw_echo_after(UiState* u, UiView* v)
{
  TextBuf* text = api_buf(v.state.buf);
  if (text == null) return;
  UiLayout layout = u.r.view_layout(&u.cfg, &v.rect, text.line_count(), v.prompt);

  sz line = clamp_sz(v.state.scroll_line, 0, text.line_count() - 1);
  sz end = line + 1 < text.line_count() ? text.line_to_byte(line + 1) - 1 : text.len();
  int gap = u.r.advance('0'); // room for the cursor
  int w = u.r.measure_string(u.echo, u.cfg.font_px);
  long x = (long)layout.text_x - (long)v.state.scroll_x + (long)u.r.point_x(text, end, &u.cfg) + (long)gap;
  long right = (long)layout.x1 - (long)u.cfg.pad_x - (long)w;
  if (x > right) x = right;
  if (x < layout.x0) x = layout.x0;

  char[3] bg = { u.cfg.bg[0], u.cfg.bg[1], u.cfg.bg[2] };
  u.r.draw_rect((int)x, layout.text_y, w, u.r.line_h, bg, layout.clip_view);
  u.r.draw_string(u.echo, (int)x, layout.text_y, u.cfg.font_px,
    u.echo_error ? u.cfg.echo_error_fg : u.cfg.echo_fg, layout.clip_view);
}

fn void ui_draw(GfxWindow* win)
{
  UiState* u = ui_state();
  if (win != null) u.r.sync_size(win);

  UiLayout window = u.r.layout(&u.cfg, 1);
  u.r.clear(u.cfg.bg);
  bool echo_visible = true;

  UiView* over_echo = null;
  if (u.views_set)
  {
    for (int i = 0; i < u.order_len; i++)
    {
      UiView* v = &u.views[u.order[i]];
      CubViewRect* rc = &v.rect;
      ui_draw_view(u, v, rc, v.mode_left, v.mode_right);
      bool covers_echo = rc.w > 0 && rc.h > 0 && rc.y < u.r.fb_h && (long)rc.y + (long)rc.h > window.echo_y
        && rc.x < u.r.fb_w && (long)rc.x + (long)rc.w > 0;
      if (covers_echo)
      {
        echo_visible = false;
        over_echo = v;
      }
    }
  }
  else
  {
    // 0.2: the first live view fills the window above the echo line.
    CubViewRect rect = u.r.default_rect(&u.cfg);
    UiView* first = null;
    foreach (&v : u.views)
    {
      if (!v.used) continue;
      first = v;
      break;
    }
    if (first != null)
    {
      ui_draw_view(u, first, &rect, u.mode_left, u.mode_right);
    }
    else
    {
      u.r.draw_mode_line(u.mode_left, u.mode_right, null, 0, 0, &u.cfg, &window);
    }
  }
  if (echo_visible) u.r.draw_echo_line(u.echo, u.echo_error, &u.cfg, &window);
  if (over_echo != null && u.echo.len > 0) ui_draw_echo_after(u, over_echo);

  if (win != null && u.r.surf != null) win.blit_surface(u.r.surf);
  u.redraw = false;
}

fn char[3] rgb_of(uint c) @inline => { (char)(c >> 16), (char)(c >> 8), (char)c };

// Replaces *dst with a copy of (text, len). The caller has validated the arguments.
fn void store_text(String* dst, char* text, long len)
{
  if (dst.len > 0) free(*dst);
  *dst = {};
  if (len > 0)
  {
    char[] copy = mem::new_array(char, (sz)len);
    mem::copy(copy.ptr, text, (sz)len);
    *dst = (String)copy;
  }
}

fn bool valid_text(char* text, long len) @inline => len >= 0 && (len == 0 || text != null);

fn long cub_font_load(char* path, long len, int index) @export("cub_font_load")
{
  if (!valid_text(path, len) || index < 0) return CUB_E_INVALID;
  int? slot = font_open((String)path[:(sz)len], (ulong)index);
  if (catch slot) return CUB_E_FONT;
  g_fonts[slot].loads++;
  return font_id(slot);
}

fn int cub_font_free(long font) @export("cub_font_free")
{
  int slot = font_slot(font);
  if (slot < 0 || g_fonts[slot].loads == 0) return CUB_E_BAD_HANDLE;
  g_fonts[slot].loads--;
  font_unload_unused(slot);
  UiState* u = ui_state();
  u.layout_gen += 1; // the main font may be gone
  u.redraw = true;
  return CUB_OK;
}

fn int cub_family_set(int family, CubFamily* fonts) @export("cub_family_set")
{
  if (family <= 0 || family >= MAX_FAMILIES || fonts == null) return CUB_E_INVALID;
  long[FONT_STYLES] ids = { fonts.regular, fonts.bold, fonts.italic, fonts.bold_italic };
  int[FONT_STYLES] slots @noinit;
  foreach (i, id : ids)
  {
    slots[i] = id == 0 ? -1 : font_slot(id);
    if (slots[i] < 0 && id != 0) return CUB_E_BAD_HANDLE;
  }
  if (slots[0] < 0) return CUB_E_INVALID;
  family_set_fonts(family, slots);
  UiState* u = ui_state();
  u.layout_gen += 1;
  u.redraw = true;
  return CUB_OK;
}

fn int cub_family_set_fallbacks(int family, char* paths, long len) @export("cub_family_set_fallbacks")
{
  if (family <= 0 || family >= MAX_FAMILIES || !valid_text(paths, len)) return CUB_E_INVALID;
  family_set_fallbacks(family, paths != null, (String)paths[:(sz)len]);
  ui_state().redraw = true;
  return CUB_OK;
}

fn int cub_ui_set_font_size(float px) @export("cub_ui_set_font_size")
{
  if (!(px > 0.0f)) return CUB_E_INVALID;
  UiState* u = ui_state();
  u.cfg.font_px = px;
  u.layout_gen += 1;
  u.redraw = true;
  return CUB_OK;
}

fn int cub_ui_set_config(CubUiConfig* c) @export("cub_ui_set_config")
{
  if (c == null) return CUB_E_INVALID;
  if (c.pad_x < 0 || c.pad_y < 0 || c.tab_width < 1 || c.line_spacing < 0) return CUB_E_INVALID;
  if (c.line_numbers < 0 || c.line_numbers > 2 || c.cursor_style < 0 || c.cursor_style > 1) return CUB_E_INVALID;

  UiState* u = ui_state();
  UiConfig* cfg = &u.cfg;
  cfg.pad_x = c.pad_x;
  cfg.pad_y = c.pad_y;
  cfg.line_numbers = (LineNumbers)c.line_numbers;
  cfg.cursor_style = (CursorStyle)c.cursor_style;
  cfg.highlight_current_line = c.highlight_current_line != 0;
  cfg.show_scrollbar = c.show_scrollbar != 0;
  cfg.tab_width = c.tab_width;
  u.r.set_line_spacing(c.line_spacing);
  u.r.raw_blend = c.gamma_correct == 0;
  cfg.bg = { (char)(c.bg >> 16), (char)(c.bg >> 8), (char)c.bg, 255 };
  cfg.fg = rgb_of(c.fg);
  cfg.cursor = rgb_of(c.cursor);
  cfg.selection = rgb_of(c.selection);
  cfg.current_line_bg = rgb_of(c.current_line_bg);
  cfg.gutter_fg = rgb_of(c.gutter_fg);
  cfg.gutter_active_fg = rgb_of(c.gutter_active_fg);
  cfg.mode_line_bg = rgb_of(c.mode_line_bg);
  cfg.mode_line_fg = rgb_of(c.mode_line_fg);
  cfg.mode_line_border = rgb_of(c.mode_line_border);
  cfg.echo_bg = rgb_of(c.echo_bg);
  cfg.echo_fg = rgb_of(c.echo_fg);
  cfg.echo_error_fg = rgb_of(c.echo_error_fg);
  cfg.scrollbar_fg = rgb_of(c.scrollbar_fg);
  u.layout_gen += 1;
  u.redraw = true;
  return CUB_OK;
}

fn long cub_view_new(long buf) @export("cub_view_new")
{
  if (api_buf(buf) == null) return CUB_E_BAD_HANDLE;

  UiState* u = ui_state();
  for (sz i = 0; i < MAX_VIEWS; i++)
  {
    if (u.views[i].used) continue;
    u.views[i] = { .used = true, .state = { .buf = buf } };
    u.redraw = true;
    return handle_encode(&g_view_gens, i);
  }
  return CUB_E_INVALID;
}

fn int cub_view_set(long view, CubViewState* state) @export("cub_view_set")
{
  UiView* v = ui_view(view);
  if (v == null) return CUB_E_BAD_HANDLE;
  if (state == null) return CUB_E_INVALID;
  TextBuf* text = api_buf(state.buf);
  if (text == null) return CUB_E_BAD_HANDLE;

  long len = (long)text.len();
  if (state.point < 0 || state.point > len) return CUB_E_RANGE;
  if (state.mark_active != 0 && (state.mark < 0 || state.mark > len)) return CUB_E_RANGE;
  if (state.scroll_line < 0 || state.scroll_x < 0) return CUB_E_RANGE;

  if (v.state.buf != state.buf) v.point_x_cache.invalidate();
  v.state = *state;
  ui_state().redraw = true;
  return CUB_OK;
}

// Resolves a view to its renderer state and live buffer; null when either handle is stale.
fn UiView* ui_view_text(long view, TextBuf** text)
{
  UiView* v = ui_view(view);
  if (v == null) return null;
  *text = api_buf(v.state.buf);
  return *text == null ? null : v;
}

fn int cub_view_visible_lines(long view) @export("cub_view_visible_lines")
{
  TextBuf* text;
  UiView* v = ui_view_text(view, &text);
  if (v == null) return CUB_E_BAD_HANDLE;

  return (int)ui_view_layout(ui_state(), v, text).visible_lines;
}

fn int cub_view_text_width(long view) @export("cub_view_text_width")
{
  TextBuf* text;
  UiView* v = ui_view_text(view, &text);
  if (v == null) return CUB_E_BAD_HANDLE;

  return ui_view_layout(ui_state(), v, text).usable_w;
}

fn int cub_view_point_x(long view) @export("cub_view_point_x")
{
  TextBuf* text;
  UiView* v = ui_view_text(view, &text);
  if (v == null) return CUB_E_BAD_HANDLE;

  UiState* u = ui_state();
  return u.r.point_x_cached(text, clamp_sz(v.state.point, 0, text.len()), &u.cfg, u.layout_gen, &v.point_x_cache);
}

fn long cub_view_pos_at(long view, int x, int y) @export("cub_view_pos_at")
{
  TextBuf* text;
  UiView* v = ui_view_text(view, &text);
  if (v == null) return CUB_E_BAD_HANDLE;

  UiState* u      = ui_state();
  sz total_lines  = text.line_count();
  UiLayout layout = ui_view_layout(u, v, text);

  int cy = y;
  if (layout.text_y1 > layout.text_y)
  {
    if (cy < layout.text_y) cy = layout.text_y;
    if (cy >= layout.text_y1) cy = layout.text_y1 - 1;
  }
  else
  {
    cy = layout.text_y;
  }

  sz scroll_line = clamp_sz(v.state.scroll_line, 0, total_lines - 1);
  sz line        = scroll_line;
  if (cy > layout.text_y && u.r.line_h > 0) line += (sz)(((long)cy - (long)layout.text_y) / (long)u.r.line_h);
  if (line >= total_lines) return (long)text.len();

  sz line_start = text.line_to_byte(line);
  if (x < layout.text_x) return (long)line_start;

  int scroll_x = v.state.scroll_x < 0 ? 0 : v.state.scroll_x;
  return (long)u.r.pos_in_line(text, line_start, (long)x - (long)layout.text_x + (long)scroll_x, &u.cfg);
}

fn int cub_ui_set_echo(char* text, long len, int is_error) @export("cub_ui_set_echo")
{
  if (!valid_text(text, len)) return CUB_E_INVALID;

  UiState* u = ui_state();
  store_text(&u.echo, text, len);
  u.echo_error = is_error != 0;
  u.redraw = true;
  return CUB_OK;
}

fn int cub_ui_set_mode_line(char* left, long left_len, char* right, long right_len) @export("cub_ui_set_mode_line")
{
  if (!valid_text(left, left_len) || !valid_text(right, right_len)) return CUB_E_INVALID;

  UiState* u = ui_state();
  store_text(&u.mode_left, left, left_len);
  store_text(&u.mode_right, right, right_len);
  u.redraw = true;
  return CUB_OK;
}

fn void cub_ui_redraw() @export("cub_ui_redraw")
{
  ui_state().redraw = true;
}

// ---------------------------------------------------------------------------
// 0.3 views, layout and spans. Contract in api_types.c3.
// ---------------------------------------------------------------------------

fn int cub_view_free(long view) @export("cub_view_free")
{
  UiView* v = ui_view(view);
  if (v == null) return CUB_E_BAD_HANDLE;
  UiState* u = ui_state();
  int slot   = (int)(v - &u.views[0]);
  v.release();
  g_view_gens[slot] += 1;

  // Drop it from the paint order.
  int n = 0;
  for (int i = 0; i < u.order_len; i++)
  {
    if (u.order[i] != slot) u.order[n++] = u.order[i];
  }
  u.order_len = n;
  u.redraw = true;
  return CUB_OK;
}

fn int cub_ui_metrics(CubUiMetrics* out) @export("cub_ui_metrics")
{
  if (out == null) return CUB_E_INVALID;
  UiState* u = ui_state();
  u.r.ensure_glyph_cache(u.cfg.font_px);
  int bar_h = bar_height(u.r.line_h);
  int char_w = u.r.advance('0');
  if (char_w < 1) char_w = 1;
  *out = {
    .fb_w = u.r.fb_w,
    .fb_h = u.r.fb_h,
    .line_h = u.r.line_h,
    .char_w = char_w,
    .mode_h = bar_h,
    .echo_h = bar_h,
  };
  return CUB_OK;
}

fn int cub_view_set_rect(long view, CubViewRect* rect) @export("cub_view_set_rect")
{
  UiView* v = ui_view(view);
  if (v == null) return CUB_E_BAD_HANDLE;
  if (rect == null || rect.w < 0 || rect.h < 0) return CUB_E_INVALID;
  v.rect = *rect;
  ui_state().redraw = true;
  return CUB_OK;
}

fn int cub_view_set_mode_line(long view, char* left, long left_len, char* right, long right_len) @export("cub_view_set_mode_line")
{
  UiView* v = ui_view(view);
  if (v == null) return CUB_E_BAD_HANDLE;
  if (!valid_text(left, left_len) || !valid_text(right, right_len)) return CUB_E_INVALID;
  store_text(&v.mode_left, left, left_len);
  store_text(&v.mode_right, right, right_len);
  ui_state().redraw = true;
  return CUB_OK;
}

fn int cub_view_set_prompt(long view, char* text, long len, int face_id) @export("cub_view_set_prompt")
{
  UiView* v = ui_view(view);
  if (v == null) return CUB_E_BAD_HANDLE;
  if (!valid_text(text, len) || face_id < 0 || face_id >= MAX_FACES) return CUB_E_INVALID;
  store_text(&v.prompt, text, len);
  v.prompt_face = face_id;
  ui_state().redraw = true;
  return CUB_OK;
}

fn int cub_ui_set_views(long* ids, int count) @export("cub_ui_set_views")
{
  if (count < 0 || count > MAX_VIEWS || (count > 0 && ids == null)) return CUB_E_INVALID;
  UiState* u = ui_state();

  // Validate everything before touching the current order.
  int[MAX_VIEWS] slots @noinit;
  for (int i = 0; i < count; i++)
  {
    if (ui_view(ids[i]) == null) return CUB_E_BAD_HANDLE;
    slots[i] = (int)handle_slot(&g_view_gens, ids[i]);
    for (int j = 0; j < i; j++)
    {
      if (slots[j] == slots[i]) return CUB_E_INVALID;
    }
  }
  u.order[:count] = slots[:count];
  u.order_len = count;
  u.views_set = true;
  u.redraw = true;
  return CUB_OK;
}

// The scrollbar of a view as draw_view places it. 1 and out = { x, width, track y,
// track height, thumb y, thumb height } when the view draws one, else 0.
fn int cub_view_scrollbar(long view, int* out) @export("cub_view_scrollbar")
{
  if (out == null) return CUB_E_INVALID;
  TextBuf* text;
  UiView* v = ui_view_text(view, &text);
  if (v == null) return CUB_E_BAD_HANDLE;

  UiLayout layout = ui_view_layout(ui_state(), v, text);
  sz total = text.line_count();
  if (layout.scrollbar_w <= 0 || total <= layout.visible_lines || layout.viewport_h <= 0) return 0;

  int thumb_h = (int)((sz)layout.viewport_h * layout.visible_lines / total);
  if (thumb_h < 20) thumb_h = 20;
  if (thumb_h > layout.viewport_h) thumb_h = layout.viewport_h;
  sz max_scroll = total - layout.visible_lines;
  sz scrolled = clamp_sz(v.state.scroll_line, 0, max_scroll);

  out[0] = layout.scrollbar_x;
  out[1] = layout.scrollbar_w;
  out[2] = layout.y0;
  out[3] = layout.viewport_h;
  out[4] = layout.y0 + (int)((sz)(layout.viewport_h - thumb_h) * scrolled / max_scroll);
  out[5] = thumb_h;
  return 1;
}

fn int cub_view_set_spans(long view, CubSpan* spans, int count) @export("cub_view_set_spans")
{
  UiView* v = ui_view(view);
  if (v == null) return CUB_E_BAD_HANDLE;
  int rc = v.spans.set(spans, count);
  if (rc == CUB_OK) ui_state().redraw = true;
  return rc;
}
