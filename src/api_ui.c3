module cub;
import std;

// Pixels ABI (owner: UI slice). Internal entry points used by the runtime loop:
//   fn void? ui_open(GfxWindow* win)   create the framebuffer and blit surface for the window
//   fn void ui_open_headless()         fixed metrics, 800x600 offscreen framebuffer (batch/tests)
//   fn void ui_close()                 free everything and reset to defaults
//   fn bool ui_wants_redraw()          true after cub_ui_redraw, any setter, or ui_mark_resized
//   fn void ui_draw(GfxWindow* win)    sync size, render, blit, clear the flag
//   fn void ui_mark_resized()
//
// All UI state is global. Setters may run before ui_open (font, config, echo...);
// ui_close resets everything, including the font, all views and all faces.

const int MAX_VIEWS     = 64;
const int DEFAULT_FB_W  = 900;
const int DEFAULT_FB_H  = 600;
const int HEADLESS_FB_W = 800;
const int HEADLESS_FB_H = 600;

struct UiView
{
  bool used;
  CubViewState state;
  CubViewRect rect;
  HlRange[] highlights; // sorted by start, non-overlapping, non-empty
  SpanSet spans;
  String mode_left;
  String mode_right;
  String prompt;
  int prompt_face;
}

fn void UiView.release(&self)
{
  if (self.highlights.len > 0) free(self.highlights);
  self.spans.free();
  if (self.mode_left.len > 0) free(self.mode_left);
  if (self.mode_right.len > 0) free(self.mode_right);
  if (self.prompt.len > 0) free(self.prompt);
  *self = {};
}

struct UiState
{
  bool inited;
  bool redraw;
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
  u.r.free_glyph_cache();
  u.r.alloc_fb(size.x > 0 ? size.x : DEFAULT_FB_W, size.y > 0 ? size.y : DEFAULT_FB_H, win)!;
  u.redraw = true;
}

fn void ui_open_headless()
{
  UiState* u = ui_state();
  u.r.headless = true;
  u.r.free_glyph_cache();
  u.r.alloc_fb(HEADLESS_FB_W, HEADLESS_FB_H)!!;
  u.redraw = true;
}

fn void ui_close()
{
  foreach (&v : g_ui.views) v.release();
  faces_reset();
  if (g_ui.echo.len > 0) free(g_ui.echo);
  if (g_ui.mode_left.len > 0) free(g_ui.mode_left);
  if (g_ui.mode_right.len > 0) free(g_ui.mode_right);
  g_ui.r.free();
  g_ui = {};
}

fn bool ui_wants_redraw() => ui_state().redraw;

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
    u.r.draw_view(&v.state, text, v.highlights, &v.spans, &u.cfg, &layout);
    u.r.draw_prompt(v.prompt, v.prompt_face, &u.cfg, &layout);
  }
  u.r.draw_mode_line(mode_left, mode_right, &u.cfg, &layout);
  u.r.draw_dividers(&u.cfg, &layout);
}

fn void ui_draw(GfxWindow* win)
{
  UiState* u = ui_state();
  if (win != null) u.r.sync_size(win);

  UiLayout window = u.r.layout(&u.cfg, 1);
  u.r.clear(u.cfg.bg);
  bool echo_visible = true;

  if (u.views_set)
  {
    for (int i = 0; i < u.order_len; i++)
    {
      UiView* v = &u.views[u.order[i]];
      CubViewRect* rc = &v.rect;
      ui_draw_view(u, v, rc, v.mode_left, v.mode_right);
      bool covers_echo = rc.w > 0 && rc.h > 0 && rc.y < u.r.fb_h && rc.y + rc.h > window.echo_y
        && rc.x < u.r.fb_w && rc.x + rc.w > 0;
      if (covers_echo) echo_visible = false;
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
      u.r.draw_mode_line(u.mode_left, u.mode_right, &u.cfg, &window);
    }
  }
  if (echo_visible) u.r.draw_echo_line(u.echo, u.echo_error, &u.cfg, &window);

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

fn int cub_ui_set_font(char* path, long path_len, float px) @export("cub_ui_set_font")
{
  if (!valid_text(path, path_len) || !(px > 0.0f)) return CUB_E_INVALID;

  Font? font = load_font((String)path[:(sz)path_len]);
  if (catch font) return CUB_E_FONT;

  UiState* u = ui_state();
  u.r.set_font(font);
  u.cfg.font_px = px;
  u.redraw = true;
  return CUB_OK;
}

fn int cub_ui_set_config(CubUiConfig* c) @export("cub_ui_set_config")
{
  if (c == null) return CUB_E_INVALID;
  if (c.pad_x < 0 || c.pad_y < 0 || c.tab_width < 1) return CUB_E_INVALID;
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
  cfg.match_bg = rgb_of(c.match_bg);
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
  return u.r.point_x(text, clamp_sz(v.state.point, 0, text.len()), &u.cfg);
}

fn long cub_view_pos_at(long view, int x, int y) @export("cub_view_pos_at")
{
  TextBuf* text;
  UiView* v = ui_view_text(view, &text);
  if (v == null) return CUB_E_BAD_HANDLE;

  UiState* u      = ui_state();
  sz total_lines  = text.line_count();
  UiLayout layout = ui_view_layout(u, v, text);

  sz scroll_line = clamp_sz(v.state.scroll_line, 0, total_lines - 1);
  sz line        = scroll_line;
  if (y > layout.text_y && u.r.line_h > 0) line += (sz)((y - layout.text_y) / u.r.line_h);
  if (line >= total_lines) return (long)text.len();

  sz line_start = text.line_to_byte(line);
  if (x < layout.text_x) return (long)line_start;

  int scroll_x = v.state.scroll_x < 0 ? 0 : v.state.scroll_x;
  return (long)u.r.pos_in_line(text, line_start, x - layout.text_x + scroll_x, &u.cfg);
}

fn int cub_view_set_highlights(long view, long* ranges, int count) @export("cub_view_set_highlights")
{
  UiView* v = ui_view(view);
  if (v == null) return CUB_E_BAD_HANDLE;
  if (count < 0 || (count > 0 && ranges == null)) return CUB_E_INVALID;

  // Ranges arrive as flat (start, end) pairs. Validate everything before touching state.
  for (int i = 0; i < count; i++)
  {
    long s = ranges[2 * i];
    long e = ranges[2 * i + 1];
    if (s < 0 || e < s) return CUB_E_RANGE;
  }

  if (v.highlights.len > 0) free(v.highlights);
  v.highlights = {};

  if (count > 0)
  {
    HlRange[] sorted = mem::new_array(HlRange, (sz)count);
    sz n = 0;
    for (int i = 0; i < count; i++)
    {
      if (ranges[2 * i + 1] > ranges[2 * i]) sorted[n++] = { ranges[2 * i], ranges[2 * i + 1] };
    }
    sort::quicksort(sorted[:n], fn int(HlRange a, HlRange b) => a.start < b.start ? -1 : (a.start > b.start ? 1 : 0));

    // Merge overlaps so drawing can walk the list with one moving index.
    sz m = 0;
    for (sz i = 0; i < n; i++)
    {
      if (m > 0 && sorted[i].start <= sorted[m - 1].end)
      {
        if (sorted[i].end > sorted[m - 1].end) sorted[m - 1].end = sorted[i].end;
      }
      else
      {
        sorted[m++] = sorted[i];
      }
    }
    if (m > 0)
    {
      v.highlights = sorted[:m];
    }
    else
    {
      free(sorted);
    }
  }
  ui_state().redraw = true;
  return CUB_OK;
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
  *out = {
    .fb_w = u.r.fb_w,
    .fb_h = u.r.fb_h,
    .line_h = u.r.line_h,
    .char_w = u.r.advance('0'),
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

fn int cub_view_set_spans(long view, CubSpan* spans, int count) @export("cub_view_set_spans")
{
  UiView* v = ui_view(view);
  if (v == null) return CUB_E_BAD_HANDLE;
  int rc = v.spans.set(spans, count);
  if (rc == CUB_OK) ui_state().redraw = true;
  return rc;
}
