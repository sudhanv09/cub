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

struct RowCacheKey
{
  bool valid;
  MeasureKey key;
  ulong folds_gen;
  ulong narrow_gen;
  ulong prompt_gen;
  long buf;
  long scroll_line;
  long scroll_row_byte;
  int scroll_y_px;
  int scroll_x;
  int wrap;
  CubViewRect rect;
  int fb_w;
  int fb_h;
}

struct UiView
{
  bool used;
  CubViewState state;
  CubViewRect rect;
  SpanSet spans;
  SpanSet syntax_spans; // tree-sitter syntax highlights for the visible range
  SpanSet syntax_layout_spans; // markdown heading/code/emphasis layout geometry
  SyntaxCacheKey syntax_key;
  SpanSet layout_spans; // scaled faces over the buffer; geometry only
  ulong layout_gen;     // bumped on every layout_spans set; point-x cache key
  FoldSet folds;
  ulong folds_gen;
  bool narrowed;
  long narrow_start;
  long narrow_end;
  ulong narrow_gen;
  String mode_left;
  String mode_right;
  String prompt;
  int prompt_face;
  ulong prompt_gen;
  bool styled; // cub_view_set_style: own background face and padding
  int bg_face;
  int pad_x;
  int pad_y;
  PointXCache point_x_cache;
  PointXCache scroll_x_cache;
  InlineSet inl; // inline text (cub_view_set_inline)
  CubLineMark[] marks; // line marks (cub_view_set_marks)
  sz marks_len;
  WrapCache wrap_cache;
  VisualRow[] rows;
  sz rows_len;
  RowCacheKey row_key;
  long term;     // the terminal it shows (cub_view_set_term)
  int term_show; // TERM_CELLS, TERM_TEXT; 0: none
  uint flags;    // as given with the rect; rect.flags leaves out what a terminal does not have
}

fn uint UiView.view_flags(&self) => self.term_show != 0 ? self.flags & ~TERM_HIDDEN_PARTS : self.flags;

// What the view's rows depend on: 0 without wrapping, else its column + 1.
fn int UiView.wrap_key(&self) => self.state.wrap != 0 ? self.state.wrap_column + 1 : 0;

// Width of a wrapped row: the text area, or wrap_column columns when that is less.
fn int UiState.view_wrap_width(&self, UiView* v, UiLayout* layout)
{
  int width = self.r.wrap_width(layout);
  long column = (long)v.state.wrap_column * (long)max(self.r.cell_adv_px, 1);
  return column > 0 && column < width ? (int)column : width;
}

fn void UiView.release(&self)
{
  self.spans.free();
  self.syntax_spans.free();
  self.syntax_layout_spans.free();
  self.layout_spans.free();
  self.folds.free();
  self.inl.free();
  if (self.marks.len > 0) free(self.marks);
  self.point_x_cache.free_store();
  self.scroll_x_cache.free_store();
  self.wrap_cache.free_store();
  if (self.rows.len > 0) free(self.rows);
  if (self.mode_left.len > 0) free(self.mode_left);
  if (self.mode_right.len > 0) free(self.mode_right);
  if (self.prompt.len > 0) free(self.prompt);
  *self = {};
}

fn void UiView.push_row(&self, VisualRow row)
{
  if (self.rows_len >= self.rows.len)
  {
    sz new_cap = self.rows.len == 0 ? 32 : self.rows.len * 2;
    VisualRow[] grown = mem::new_array(VisualRow, new_cap);
    for (sz i = 0; i < self.rows_len; i++) grown[i] = self.rows[i];
    if (self.rows.len > 0) free(self.rows);
    self.rows = grown;
  }
  self.rows[self.rows_len++] = row;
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
  g_fallback.async = true;
  fallback_start();
}

// Measures and draws afresh once a fallback list that was lacking is here.
fn void ui_take_fallbacks()
{
  if (!fallback_arrived()) return;
  UiState* u = ui_state();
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
  term_free_all(); // their programs have ended (proc_shutdown)
  images_free();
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

fn int view_tab_width(UiState* u, UiView* v) @inline => v.state.tab_width > 0 ? v.state.tab_width : u.cfg.tab_width;

fn UiConfig view_cfg(UiState* u, UiView* v) @inline
{
  UiConfig cfg = u.cfg;
  cfg.tab_width = view_tab_width(u, v);
  cfg.family = v.state.family;
  cfg.terminal = v.term_show != 0;
  if (v.styled)
  {
    cfg.pad_x = v.pad_x;
    cfg.pad_y = v.pad_y;
    Face* f = face_get(v.bg_face);
    if (f != null && (f.flags & CUB_FACE_HAS_BG) != 0)
    {
      char[3] bg = rgb_of(f.bg);
      cfg.bg[0] = bg[0];
      cfg.bg[1] = bg[1];
      cfg.bg[2] = bg[2];
    }
  }
  cfg.layout_spans = !v.layout_spans.is_empty() ? &v.layout_spans : (!v.syntax_layout_spans.is_empty() ? &v.syntax_layout_spans : null);
  if (v.inl.rev != 0) view_inline_cfg(u, v, &cfg);
  return cfg;
}

// Adds the view's inline text to cfg. In a wrapped view the inline text before one
// character leaves room on a row for that character and the cursor.
fn void view_inline_cfg(UiState* u, UiView* v, UiConfig* cfg)
{
  cfg.inl = &v.inl;
  cfg.inline_max = int::max;
  TextBuf* text = v.state.wrap != 0 ? api_buf(v.state.buf) : null;
  if (text == null) return;
  CubViewRect rect = ui_view_rect(u, v);
  NarrowBounds nb = compute_narrow_bounds(text, v.narrowed, v.narrow_start, v.narrow_end);
  UiLayout layout = u.r.view_layout(cfg, &rect, nb.line_count, v.prompt);
  int room = u.view_wrap_width(v, &layout) - 2 * u.r.space_adv_px;
  cfg.inline_max = room > 0 ? room : 0;
}

struct ViewFrame
{
  CubViewRect rect;
  NarrowBounds nb;
  UiLayout layout;
  int wrap_w;
}

fn ViewFrame view_frame(UiState* u, UiView* v, TextBuf* text)
{
  UiConfig vcfg = view_cfg(u, v);
  CubViewRect rect = ui_view_rect(u, v);
  NarrowBounds nb = compute_narrow_bounds(text, v.narrowed, v.narrow_start, v.narrow_end);
  UiLayout layout = u.r.view_layout(&vcfg, &rect, nb.line_count, v.prompt);
  return { .rect = rect, .nb = nb, .layout = layout, .wrap_w = u.view_wrap_width(v, &layout) };
}

fn UiLayout ui_view_layout(UiState* u, UiView* v, TextBuf* text)
{
  return view_frame(u, v, text).layout;
}

// Logical anchor helper shared by row building, scrolling, motion, and recenter.
struct RowCursor
{
  sz line;
  sz row_start;
  sz row_end;
  bool is_first;
  bool is_last;
  bool is_folded;
  bool has_newline;
  sz fold_end_line;
  int height;
  int below;
  int baseline;
}

fn RowCursor make_row_cursor(UiState* u, UiView* v, TextBuf* text, NarrowBounds* nb,
                             sz line, sz row_start, sz row_end, int wrap_w)
{
  sz ls = vis_line_start(text, nb, line);
  sz le = vis_line_end(text, nb, line);
  bool is_first = row_start == ls;
  bool is_last  = row_end >= le;
  long fend     = is_last ? v.folds.fold_end_for_line((long)line, (long)nb.start_line, (long)nb.end_line) : -1;
  UiConfig vcfg = view_cfg(u, v);
  int ascent, height;
  u.r.row_height(text, row_start, row_end, &vcfg, &ascent, &height);
  int below = is_last && fend < 0 && vcfg.inl != null ? vcfg.inl.below(ls, le) : 0;
  return {
    .line = line,
    .row_start = row_start,
    .row_end = row_end,
    .is_first = is_first,
    .is_last = is_last,
    .is_folded = fend >= 0,
    .has_newline = is_last && vis_line_has_nl(nb, line),
    .fold_end_line = fend >= 0 ? (sz)fend : 0,
    .height = height + below,
    .below = below,
    .baseline = ascent,
  };
}

fn RowCursor normalize_anchor(UiState* u, UiView* v, TextBuf* text, NarrowBounds* nb,
                              int wrap_w, long in_line, long in_row_byte, int in_y_px, int* out_y_px)
{
  sz line = clamp_sz(in_line, nb.start_line, nb.end_line);
  long hdr = v.folds.visible_header((long)line, (long)nb.start_line);
  bool snapped_fold = hdr != (long)line;
  if (snapped_fold)
  {
    line = (sz)hdr;
    in_row_byte = 0;
    in_y_px = 0;
  }

  sz ls = vis_line_start(text, nb, line);
  sz le = vis_line_end(text, nb, line);
  sz row_start = ls;
  sz row_end = le;
  if (v.state.wrap != 0 && le > ls)
  {
    UiConfig vcfg = view_cfg(u, v);
    sz target = in_row_byte > 0 ? clamp_sz((long)ls + in_row_byte, ls, le) : ls;
    target = snap_utf8_start(text, target, ls);
    u.r.find_wrap_row_containing(text, ls, le, target, wrap_w, &vcfg, u.layout_gen, v.layout_gen, &v.wrap_cache, &row_start, &row_end);
  }
  RowCursor rc = make_row_cursor(u, v, text, nb, line, row_start, row_end, wrap_w);
  int y_px = in_y_px < 0 ? 0 : in_y_px;
  if (rc.height > 0 && y_px >= rc.height) y_px = rc.height - 1;
  if (out_y_px != null) *out_y_px = y_px;
  return rc;
}

fn RowCursor row_cursor_for_pos(UiState* u, UiView* v, TextBuf* text, NarrowBounds* nb, int wrap_w, long raw_pos)
{
  sz pos = clamp_sz(raw_pos, nb.start_byte, nb.end_byte);
  sz line = text.byte_to_line(pos);
  long hdr = v.folds.visible_header((long)line, (long)nb.start_line);
  if (hdr != (long)line)
  {
    line = (sz)hdr;
    pos = vis_line_start(text, nb, line);
  }
  sz ls = vis_line_start(text, nb, line);
  sz le = vis_line_end(text, nb, line);
  sz row_start = ls;
  sz row_end = le;
  if (v.state.wrap != 0 && le > ls)
  {
    UiConfig vcfg = view_cfg(u, v);
    u.r.find_wrap_row_containing(text, ls, le, pos, wrap_w, &vcfg, u.layout_gen, v.layout_gen, &v.wrap_cache, &row_start, &row_end);
  }
  return make_row_cursor(u, v, text, nb, line, row_start, row_end, wrap_w);
}

fn bool next_row_cursor(UiState* u, UiView* v, TextBuf* text, NarrowBounds* nb, int wrap_w, RowCursor* cur)
{
  sz le = vis_line_end(text, nb, cur.line);
  if (v.state.wrap != 0 && cur.row_end < le)
  {
    UiConfig vcfg = view_cfg(u, v);
    sz ls = vis_line_start(text, nb, cur.line);
    sz rs = cur.row_end;
    sz seg_s, seg_e;
    wrap_segment_for(text, ls, le, rs, &vcfg, &seg_s, &seg_e);
    sz re = u.r.wrap_row_end(text, rs, seg_e, wrap_w, &vcfg, seg_e == le);
    // Keep wrap cache warm when moving forward linearly.
    v.wrap_cache.sync(make_measure_key(text, u.layout_gen, v.layout_gen, &vcfg, wrap_w), ls, le);
    *cur = make_row_cursor(u, v, text, nb, cur.line, rs, re, wrap_w);
    return true;
  }
  long nl = v.folds.next_visible_line((long)cur.line, (long)nb.start_line, (long)nb.end_line);
  if (nl > (long)nb.end_line) return false;
  sz nline = (sz)nl;
  sz nls = vis_line_start(text, nb, nline);
  sz nle = vis_line_end(text, nb, nline);
  sz nre = nle;
  if (v.state.wrap != 0 && nle > nls)
  {
    UiConfig vcfg = view_cfg(u, v);
    sz seg_s, seg_e;
    wrap_segment_for(text, nls, nle, nls, &vcfg, &seg_s, &seg_e);
    nre = u.r.wrap_row_end(text, nls, seg_e, wrap_w, &vcfg, seg_e == nle);
  }
  *cur = make_row_cursor(u, v, text, nb, nline, nls, nre, wrap_w);
  return true;
}

fn bool prev_row_cursor(UiState* u, UiView* v, TextBuf* text, NarrowBounds* nb, int wrap_w, RowCursor* cur)
{
  sz ls = vis_line_start(text, nb, cur.line);
  if (v.state.wrap != 0 && cur.row_start > ls)
  {
    UiConfig vcfg = view_cfg(u, v);
    sz le = vis_line_end(text, nb, cur.line);
    sz ps = u.r.wrap_prev_row_start(text, ls, le, cur.row_start, wrap_w, &vcfg, u.layout_gen, v.layout_gen, &v.wrap_cache);
    *cur = make_row_cursor(u, v, text, nb, cur.line, ps, cur.row_start, wrap_w);
    return true;
  }
  long pl = v.folds.prev_visible_line((long)cur.line, (long)nb.start_line, (long)nb.end_line);
  if (pl < (long)nb.start_line) return false;
  sz pline = (sz)pl;
  sz pls = vis_line_start(text, nb, pline);
  sz ple = vis_line_end(text, nb, pline);
  sz prs = pls;
  sz pre = ple;
  if (v.state.wrap != 0 && ple > pls)
  {
    UiConfig vcfg = view_cfg(u, v);
    u.r.find_wrap_row_containing(text, pls, ple, ple, wrap_w, &vcfg, u.layout_gen, v.layout_gen, &v.wrap_cache, &prs, &pre);
  }
  *cur = make_row_cursor(u, v, text, nb, pline, prs, pre, wrap_w);
  return true;
}

fn CubScrollAnchor cursor_to_anchor(TextBuf* text, NarrowBounds* nb, RowCursor* rc, int y_px)
{
  sz ls = vis_line_start(text, nb, rc.line);
  return {
    .line = (long)rc.line,
    .row_byte = rc.row_start >= ls ? (long)(rc.row_start - ls) : 0,
    .y_px = y_px < 0 ? 0 : y_px,
    .reserved = 0,
  };
}

fn RowCacheKey make_row_key(UiState* u, UiView* v, TextBuf* text, CubViewRect* rect)
{
  UiConfig cfg = view_cfg(u, v);
  return {
    .valid = true,
    .key = make_measure_key(text, u.layout_gen, v.layout_gen, &cfg),
    .folds_gen = v.folds_gen,
    .narrow_gen = v.narrow_gen,
    .prompt_gen = v.prompt_gen,
    .buf = v.state.buf,
    .scroll_line = v.state.scroll_line,
    .scroll_row_byte = v.state.scroll_row_byte,
    .scroll_y_px = v.state.scroll_y_px,
    .scroll_x = v.state.scroll_x,
    .wrap = v.wrap_key(),
    .rect = *rect,
    .fb_w = u.r.fb_w,
    .fb_h = u.r.fb_h,
  };
}

fn bool row_key_eq(RowCacheKey* a, RowCacheKey* b)
{
  return a.valid && b.valid
    && a.key.eq(&b.key)
    && a.folds_gen == b.folds_gen
    && a.narrow_gen == b.narrow_gen
    && a.prompt_gen == b.prompt_gen
    && a.buf == b.buf
    && a.scroll_line == b.scroll_line
    && a.scroll_row_byte == b.scroll_row_byte
    && a.scroll_y_px == b.scroll_y_px
    && a.scroll_x == b.scroll_x
    && a.wrap == b.wrap
    && a.rect.x == b.rect.x
    && a.rect.y == b.rect.y
    && a.rect.w == b.rect.w
    && a.rect.h == b.rect.h
    && a.rect.flags == b.rect.flags
    && a.fb_w == b.fb_w
    && a.fb_h == b.fb_h;
}

// Rebuilds v.rows[] for the viewport only when invalidated.
// Unwrapped fast path does NOT scan characters (line_to_byte only).
fn void ensure_rows(UiState* u, UiView* v, TextBuf* text, CubViewRect* rect, UiLayout* layout, NarrowBounds* nb)
{
  RowCacheKey key = make_row_key(u, v, text, rect);
  if (row_key_eq(&v.row_key, &key)) return;

  v.rows_len = 0;

  int wrap_w = u.view_wrap_width(v, layout);
  int y_px;
  RowCursor cur = normalize_anchor(u, v, text, nb, wrap_w, v.state.scroll_line, v.state.scroll_row_byte, v.state.scroll_y_px, &y_px);
  int y_top = layout.text_y - y_px;

  if (layout.text_y1 > layout.text_y)
  {
    if (v.state.wrap == 0)
    {
      // Unwrapped fast path: reuse next line's start byte instead of double querying line_to_byte.
      sz line = cur.line;
      sz line_start = cur.row_start;
      bool no_folds = v.folds.is_empty();
      UiConfig vcfg = view_cfg(u, v);
      int base_ascent, base_height;
      u.r.base_metrics(vcfg.family, &base_ascent, &base_height);
      bool has_layout = vcfg.layout_spans != null;
      while (y_top < layout.text_y1 && line <= nb.end_line)
      {
        bool has_nl = vis_line_has_nl(nb, line);
        sz next_start = has_nl ? text.line_to_byte(line + 1) : nb.end_byte;
        // Before the newline cluster, as vis_line_end: a mixed-file line ends before "\r\n".
        sz line_end = has_nl ? text.cluster_start(next_start > 0 ? next_start - 1 : 0) : nb.end_byte;
        long fend = no_folds ? -1 : v.folds.fold_end_for_line((long)line, (long)nb.start_line, (long)nb.end_line);
        int height = base_height;
        int baseline = base_ascent;
        if (has_layout)
        {
          u.r.row_height(text, line_start, line_end, &vcfg, &baseline, &height);
        }
        int below = fend < 0 && vcfg.inl != null ? vcfg.inl.below(line_start, line_end) : 0;
        height += below;
        v.push_row({
          .line = line,
          .byte_start = line_start,
          .byte_end = line_end,
          .y_top = y_top,
          .height = height,
          .below = below,
          .baseline = baseline,
          .is_first = true,
          .is_last = true,
          .is_folded = fend >= 0,
          .has_newline = has_nl,
          .fold_end_line = fend >= 0 ? (sz)fend : 0,
        });
        y_top += height;
        if (fend >= 0)
        {
          line = (sz)fend + 1;
          if (line <= nb.end_line) line_start = vis_line_start(text, nb, line);
        }
        else
        {
          line += 1;
          line_start = next_start;
        }
      }
    }
    else
    {
      // Wrapped path: starts directly at anchor byte_start (bounded lookback).
      while (y_top < layout.text_y1)
      {
        v.push_row({
          .line = cur.line,
          .byte_start = cur.row_start,
          .byte_end = cur.row_end,
          .y_top = y_top,
          .height = cur.height,
          .below = cur.below,
          .baseline = cur.baseline,
          .is_first = cur.is_first,
          .is_last = cur.is_last,
          .is_folded = cur.is_folded,
          .has_newline = cur.has_newline,
          .fold_end_line = cur.fold_end_line,
        });
        y_top += cur.height;
        if (!next_row_cursor(u, v, text, nb, wrap_w, &cur)) break;
      }
    }
  }

  v.row_key = key;
}

// Query ranges for the visible rows: one range per contiguous run, skipping closed
// folds, and for unwrapped rows only the bytes between the view's left and right
// edge (padded by one cluster so partly visible boundary glyphs stay coloured).
fn void build_view_query_ranges(UiState* u, UiView* v, TextBuf* text, UiLayout* layout,
                           UiConfig* vcfg, List{TsByteRange}* out)
{
  if (v.rows_len == 0) return;
  int scroll_x = v.state.scroll_x > 0 ? v.state.scroll_x : 0;
  long left_x = scroll_x;
  long right_x = scroll_x + (long)(layout.text_max_x - layout.text_x);
  bool have_prev = false;
  sz prev_line = 0;
  bool prev_right_full = false;
  foreach (&row : v.rows[:v.rows_len])
  {
    sz rs = row.byte_start;
    sz re = row.byte_end;
    bool left_full = true;
    bool right_full = true;
    if (v.state.wrap == 0 && re > rs)
    {
      rs = u.r.pos_in_row(text, row.byte_start, row.byte_end, row.is_last, left_x, vcfg,
        u.layout_gen, v.layout_gen, &v.scroll_x_cache, scroll_x > 0);
      if (rs < row.byte_start) rs = row.byte_start;
      if (scroll_x > 0 && rs > row.byte_start)
      {
        sz p = text.prev_char_boundary(rs);
        if (p >= row.byte_start) rs = p;
      }
      re = u.r.pos_in_row(text, row.byte_start, row.byte_end, row.is_last, right_x, vcfg,
        u.layout_gen, v.layout_gen, &v.scroll_x_cache, scroll_x > 0);
      if (re < rs) re = rs;
      if (re < row.byte_end)
      {
        sz n = text.next_char_boundary(re);
        if (n > row.byte_end) n = row.byte_end;
        re = n;
      }
      left_full = rs <= row.byte_start;
      right_full = re >= row.byte_end;
    }

    bool merge = out.len() > 0 && have_prev && prev_right_full && left_full
      && (row.line == prev_line || row.line == prev_line + 1);
    if (merge)
    {
      TsByteRange* last = out.get_ref(out.len() - 1);
      if (re > last.end) last.end = re;
    }
    else if (re > rs)
    {
      out.push({ .start = rs, .end = re });
    }
    have_prev = true;
    prev_line = row.line;
    prev_right_full = right_full;
  }
}

// Draws one view (text, prompt, mode line, dividers) inside `rect`.
fn void ui_draw_view(UiState* u, UiView* v, CubViewRect* rect, String mode_left, String mode_right)
{
  UiConfig vcfg = view_cfg(u, v);
  if ((rect.flags & CUB_VIEW_OPAQUE) != 0)
  {
    char[3] bg = { vcfg.bg[0], vcfg.bg[1], vcfg.bg[2] };
    u.r.draw_rect(rect.x, rect.y, rect.w, rect.h, bg);
  }
  TextBuf* text = api_buf(v.state.buf);
  Term* term = v.term_show != 0 ? term_get(v.term) : null;
  if (term != null && v.term_show == TERM_CELLS)
  {
    UiLayout layout = u.r.view_layout(&vcfg, rect, 1, "");
    u.r.draw_term(term, &vcfg, &layout);
    u.r.draw_mode_line(mode_left, mode_right, null, 0, 0, &vcfg, &layout);
    u.r.draw_dividers(&vcfg, &layout);
  }
  else if (text != null)
  {
    NarrowBounds nb = compute_narrow_bounds(text, v.narrowed, v.narrow_start, v.narrow_end);
    UiLayout layout = u.r.view_layout(&vcfg, rect, nb.line_count, v.prompt);
    ensure_rows(u, v, text, rect, &layout, &nb);
    if (term != null && v.rows_len > 0)
    {
      term.text_colors(text, v.rows[0].line, v.rows[v.rows_len - 1].line, &v.syntax_spans);
    }
    else if (text.ts != null && v.rows_len > 0)
    {
      List{TsByteRange} ranges;
      ranges.init(mem);
      defer ranges.free();
      build_view_query_ranges(u, v, text, &layout, &vcfg, &ranges);
      if (ts_update_view_syntax(v, text, &ranges))
      {
        v.row_key.valid = false;
        vcfg = view_cfg(u, v);
        ensure_rows(u, v, text, rect, &layout, &nb);
        CubScrollAnchor anchor;
        if (view_ensure_visible_anchor(u, v, text, v.state.point, 0, 10000, &anchor) == CUB_OK
          && (anchor.line != v.state.scroll_line
            || anchor.row_byte != v.state.scroll_row_byte
            || anchor.y_px != v.state.scroll_y_px))
        {
          v.state.scroll_line = anchor.line;
          v.state.scroll_row_byte = anchor.row_byte;
          v.state.scroll_y_px = anchor.y_px;
          v.row_key.valid = false;
          ensure_rows(u, v, text, rect, &layout, &nb);
        }
      }
    }
    else if (!v.syntax_spans.is_empty() || !v.syntax_layout_spans.is_empty())
    {
      v.syntax_spans.free();
      v.syntax_layout_spans.free();
      v.syntax_key = {};
    }
    u.r.draw_view(v.rows[:v.rows_len], &v.state, text, &v.spans, &nb, &v.folds, &vcfg, &layout, u.layout_gen, v.layout_gen, &v.scroll_x_cache, &v.syntax_spans, v.marks[:v.marks_len]);
    u.r.draw_prompt(v.prompt, v.prompt_face, &vcfg, &layout);
    u.r.draw_mode_line(mode_left, mode_right, text, v.state.point, v.state.scroll_line, &vcfg, &layout, &nb, &v.folds,
                       v.rows[:v.rows_len], v.state.wrap != 0, v.state.scroll_row_byte, v.state.scroll_y_px);
    u.r.draw_dividers(&vcfg, &layout);
  }
  else
  {
    UiLayout layout = u.r.view_layout(&vcfg, rect, 1, v.prompt);
    u.r.draw_mode_line(mode_left, mode_right, null, 0, 0, &vcfg, &layout);
    u.r.draw_dividers(&vcfg, &layout);
  }
}

// Echo text while a view (the minibuffer) covers the echo row: after the end of the
// view's first visible line, pulled left over the input when it would not fit.
fn void ui_draw_echo_after(UiState* u, UiView* v)
{
  TextBuf* text = api_buf(v.state.buf);
  if (text == null) return;
  UiConfig vcfg = view_cfg(u, v);
  UiLayout layout = u.r.view_layout(&vcfg, &v.rect, text.line_count(), v.prompt);

  sz line = clamp_sz(v.state.scroll_line, 0, text.line_count() - 1);
  sz end = line + 1 < text.line_count() ? text.line_to_byte(line + 1) - 1 : text.len();
  int gap = u.r.advance('0'); // room for the cursor
  int w = u.r.measure_string(u.echo, vcfg.font_px);
  long x = (long)layout.text_x - (long)v.state.scroll_x + (long)u.r.point_x(text, end, &vcfg) + (long)gap;
  long right = (long)layout.x1 - (long)vcfg.pad_x - (long)w;
  if (x > right) x = right;
  if (x < layout.x0) x = layout.x0;

  char[3] bg = { vcfg.bg[0], vcfg.bg[1], vcfg.bg[2] };
  u.r.draw_rect((int)x, layout.text_y, w, u.r.line_h, bg, layout.clip_view);
  u.r.draw_string(u.echo, (int)x, layout.text_y, vcfg.font_px,
    u.echo_error ? vcfg.echo_error_fg : vcfg.echo_fg, layout.clip_view);
}

fn void ui_draw(GfxWindow* win)
{
  UiState* u = ui_state();
  if (win != null) u.r.sync_size(win);

  g_term_faces.clear();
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

  if (win != null && u.r.surf != null) platform_blit(win, u.r.surf);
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

fn bool valid_out(char* out, long cap) @inline => cap >= 0 && (cap == 0 || out != null);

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
  // px is logical: the font is rasterised at the real physical pixel size.
  u.cfg.font_px = (float)((double)px * (double)g_display_scale);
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
  // Padding and line spacing are logical pixel constants, scaled like the font.
  cfg.pad_x = scale_px(c.pad_x, g_display_scale);
  cfg.pad_y = scale_px(c.pad_y, g_display_scale);
  cfg.line_numbers = (LineNumbers)c.line_numbers;
  cfg.cursor_style = (CursorStyle)c.cursor_style;
  cfg.highlight_current_line = c.highlight_current_line != 0;
  cfg.show_scrollbar = c.show_scrollbar != 0;
  cfg.tab_width = c.tab_width;
  u.r.set_line_spacing(scale_px(c.line_spacing, g_display_scale));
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
  if (state.scroll_line < 0 || state.scroll_row_byte < 0 || state.scroll_y_px < 0 || state.scroll_x < 0) return CUB_E_RANGE;
  if (state.wrap < 0 || state.wrap > 1 || state.fill_column < 0 || state.tab_width < 0) return CUB_E_INVALID;
  if (state.wrap_column < 0 || state.cursor_style < 0 || state.cursor_style > 2) return CUB_E_INVALID;
  if (state.family < 0 || state.family >= MAX_FAMILIES) return CUB_E_INVALID;

  if (v.state.buf != state.buf || v.state.family != state.family)
  {
    v.point_x_cache.invalidate();
    v.scroll_x_cache.invalidate();
    v.wrap_cache.invalidate();
    v.row_key.valid = false;
  }
  if (v.state.buf != state.buf)
  {
    v.spans.free();
    v.syntax_spans.free();
    v.syntax_layout_spans.free();
    v.syntax_key = {};
    v.layout_spans.free();
    v.layout_gen += 1;
    v.folds.free();
    v.folds_gen += 1;
    v.narrowed = false;
    v.narrow_start = 0;
    v.narrow_end = 0;
    v.narrow_gen += 1;
    v.inl.free(); // its positions belong to the old text
    if (v.marks.len > 0) free(v.marks);
    v.marks = {};
    v.marks_len = 0;
  }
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
  UiConfig vcfg = view_cfg(u, v);
  NarrowBounds nb = compute_narrow_bounds(text, v.narrowed, v.narrow_start, v.narrow_end);
  sz point = clamp_sz(v.state.point, nb.start_byte, nb.end_byte);

  if (v.state.wrap != 0)
  {
    CubViewRect rect = ui_view_rect(u, v);
    UiLayout layout = u.r.view_layout(&vcfg, &rect, nb.line_count, v.prompt);
    ensure_rows(u, v, text, &rect, &layout, &nb);
    // Check cached viewport rows first.
    VisualRow* row;
    int x = u.r.point_x_in_rows(v.rows[:v.rows_len], text, point, &vcfg, 0, false, &row);
    if (row != null) return x;
    int wrap_w = u.view_wrap_width(v, &layout);
    RowCursor rc = row_cursor_for_pos(u, v, text, &nb, wrap_w, (long)point);
    return u.r.point_x_in_row(text, rc.row_start, point, &vcfg);
  }

  // Unwrapped: if narrowed mid-line on the first line, measure from narrow_start.
  if (v.narrowed)
  {
    sz cur_line = text.byte_to_line(point);
    if (cur_line == nb.start_line)
    {
      sz raw_start = text.line_to_byte(cur_line);
      if (nb.start_byte > raw_start)
      {
        return u.r.point_x_in_row(text, nb.start_byte, point, &vcfg);
      }
    }
  }
  return u.r.point_x_cached(text, point, &vcfg, u.layout_gen, v.layout_gen, &v.point_x_cache);
}

// Where the text at `pos` is drawn, by the rows and advances the view is drawn with: 1 and
// its left edge and row, or 0 when that row is not on screen.
fn int cub_view_pos_rect(long view, long pos, CubPointRect* out) @export("cub_view_pos_rect")
{
  TextBuf* text;
  UiView* v = ui_view_text(view, &text);
  if (v == null) return CUB_E_BAD_HANDLE;
  if (out == null || pos < 0 || pos > (long)text.len()) return CUB_E_INVALID;

  UiState* u = ui_state();
  UiConfig vcfg = view_cfg(u, v);
  ViewFrame f = view_frame(u, v, text);
  if ((sz)pos < f.nb.start_byte || (sz)pos > f.nb.end_byte) return 0;
  ensure_rows(u, v, text, &f.rect, &f.layout, &f.nb);

  VisualRow* row = row_of(v.rows[:v.rows_len], text, (sz)pos, false);
  if (row == null || row.y_top >= f.layout.text_y1 || row.y_top + row.height <= f.layout.text_y) return 0;

  // An unwrapped line may be megabytes long: measure it as the cursor is measured, from what
  // the point's cache knows. A wrapped row, and the rest of a line narrowed away mid-line,
  // are measured from their start.
  int x;
  sz point = clamp_sz(v.state.point, f.nb.start_byte, f.nb.end_byte);
  if (v.state.wrap == 0 && point >= (sz)pos && text.byte_to_line(point) == row.line
      && row.byte_start == text.line_to_byte(row.line))
  {
    u.r.point_x_cached(text, point, &vcfg, u.layout_gen, v.layout_gen, &v.point_x_cache);
    x = u.r.point_x_peek(text, (sz)pos, row.byte_start, &vcfg, &v.point_x_cache);
  }
  else
  {
    x = u.r.point_x_in_row(text, row.byte_start, (sz)pos, &vcfg);
  }
  int scroll_x = v.state.wrap != 0 || v.state.scroll_x < 0 ? 0 : v.state.scroll_x;
  *out = { .x = f.layout.text_x - scroll_x + x, .y = row.y_top, .h = row.height - row.below };
  return 1;
}

fn long cub_view_pos_at(long view, int x, int y) @export("cub_view_pos_at")
{
  TextBuf* text;
  UiView* v = ui_view_text(view, &text);
  if (v == null) return CUB_E_BAD_HANDLE;

  UiState* u = ui_state();
  ViewFrame f = view_frame(u, v, text);
  ensure_rows(u, v, text, &f.rect, &f.layout, &f.nb);

  if (v.rows_len == 0) return (long)f.nb.start_byte;

  int cy = y;
  if (f.layout.text_y1 > f.layout.text_y)
  {
    if (cy < f.layout.text_y) cy = f.layout.text_y;
    if (cy >= f.layout.text_y1) cy = f.layout.text_y1 - 1;
  }
  else
  {
    cy = f.layout.text_y;
  }

  // Find the VisualRow containing cy.
  VisualRow* hit = null;
  for (sz i = 0; i < v.rows_len; i++)
  {
    VisualRow* row = &v.rows[i];
    if (cy >= row.y_top && cy < row.y_top + row.height)
    {
      hit = row;
      break;
    }
  }
  if (hit == null)
  {
    if (cy < v.rows[0].y_top)
    {
      hit = &v.rows[0];
    }
    else
    {
      return (long)f.nb.end_byte;
    }
  }

  if (x < f.layout.text_x) return (long)hit.byte_start;
  UiConfig vcfg = view_cfg(u, v);
  int scroll_x = v.state.wrap != 0 ? 0 : (v.state.scroll_x < 0 ? 0 : v.state.scroll_x);
  if (vcfg.inl != null && hit.is_last && vcfg.inl.end_items().len > 0)
  {
    // A click on a message after the line's text goes to the message's pos.
    int eol_x = f.layout.text_x - scroll_x + u.r.point_x_in_row(text, hit.byte_start, hit.byte_end, &vcfg);
    if (hit.is_folded) eol_x += u.r.measure_string(FOLD_MARKER, vcfg.font_px);
    sz line_start = vis_line_start(text, &f.nb, hit.line);
    long pos = u.r.walk_end_items(&vcfg, &f.layout, line_start, hit.byte_end, eol_x, x, false);
    if (pos >= 0) return pos;
  }
  return (long)u.r.pos_in_row(
    text,
    hit.byte_start,
    hit.byte_end,
    hit.is_last,
    (long)x - (long)f.layout.text_x + (long)scroll_x,
    &vcfg,
    u.layout_gen,
    v.layout_gen,
    &v.scroll_x_cache,
    v.state.wrap == 0 && scroll_x > 0
  );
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
  v.flags = rect.flags;
  v.rect.flags = v.view_flags();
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
  v.prompt_gen += 1;
  ui_state().redraw = true;
  return CUB_OK;
}

// A view drawn over others (a popup): its background is that of face_id (0: the default one),
// and it is padded by pad_x, pad_y instead of the configured padding.
fn int cub_view_set_style(long view, int face_id, int pad_x, int pad_y) @export("cub_view_set_style")
{
  UiView* v = ui_view(view);
  if (v == null) return CUB_E_BAD_HANDLE;
  if (face_id < 0 || face_id >= MAX_FACES || pad_x < 0 || pad_y < 0) return CUB_E_INVALID;
  if (v.styled && v.bg_face == face_id && v.pad_x == pad_x && v.pad_y == pad_y) return CUB_OK;
  v.styled = true;
  v.bg_face = face_id;
  v.pad_x = pad_x;
  v.pad_y = pad_y;
  v.row_key.valid = false;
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

  UiState* u = ui_state();
  ViewFrame f = view_frame(u, v, text);
  ensure_rows(u, v, text, &f.rect, &f.layout, &f.nb);

  int thumb_y;
  int thumb_h;
  if (!scrollbar_thumb(v.rows[:v.rows_len], &f.nb, &v.folds, &f.layout, &thumb_y, &thumb_h)) return 0;

  out[0] = f.layout.scrollbar_x;
  out[1] = f.layout.scrollbar_w;
  out[2] = f.layout.y0;
  out[3] = f.layout.viewport_h;
  out[4] = thumb_y;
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

// The faces that move geometry (scale > 0), over the whole buffer. Replaces
// the layout set and bumps the layout generation so every cache that depends
// on row heights or advances rebuilds.
fn int cub_view_set_layout_spans(long view, CubSpan* spans, int count) @export("cub_view_set_layout_spans")
{
  UiView* v = ui_view(view);
  if (v == null) return CUB_E_BAD_HANDLE;
  int rc = v.layout_spans.set(spans, count);
  if (rc == CUB_OK)
  {
    v.point_x_cache.invalidate();
    v.scroll_x_cache.invalidate();
    v.wrap_cache.invalidate();
    v.row_key.valid = false;
    v.layout_gen += 1;
    ui_state().redraw = true;
  }
  return rc;
}

// The number of visual rows from the view's point in `dir` whose cumulative
// height fits the viewport's text area, at least 1. Paging steps by rows, so
// a tall row never scrolls past the line under it.
fn int cub_view_set_marks(long view, CubLineMark* marks, int count) @export("cub_view_set_marks")
{
  UiView* v = ui_view(view);
  if (v == null) return CUB_E_BAD_HANDLE;
  if (count < 0 || (count > 0 && marks == null)) return CUB_E_INVALID;
  for (int i = 0; i < count; i++)
  {
    if (marks[i].line < 0 || marks[i].face < 0 || marks[i].face >= MAX_FACES) return CUB_E_INVALID;
    if (i > 0 && marks[i].line < marks[i - 1].line) return CUB_E_INVALID;
  }
  if (v.marks.len > 0) free(v.marks);
  v.marks = {};
  v.marks_len = 0;
  if (count > 0)
  {
    v.marks = mem::new_array(CubLineMark, count);
    for (int i = 0; i < count; i++) v.marks[i] = marks[i];
    v.marks_len = count;
  }
  ui_state().redraw = true;
  return CUB_OK;
}

fn int cub_view_page_rows(long view, int dir) @export("cub_view_page_rows")
{
  TextBuf* text;
  UiView* v = ui_view_text(view, &text);
  if (v == null) return CUB_E_BAD_HANDLE;
  if (dir != 1 && dir != -1) return CUB_E_INVALID;

  UiState* u = ui_state();
  ViewFrame f = view_frame(u, v, text);
  int avail = clamp_int((long)f.layout.text_y1 - (long)f.layout.text_y);
  if (avail < 1) avail = 1;
  RowCursor cur = row_cursor_for_pos(u, v, text, &f.nb, f.wrap_w, v.state.point);
  int rows = 0;
  if (dir > 0)
  {
    int used = 0;
    RowCursor p = cur;
    while (true)
    {
      RowCursor nxt = p;
      if (!next_row_cursor(u, v, text, &f.nb, f.wrap_w, &nxt)) break;
      if (used + nxt.height > avail) break;
      used += nxt.height;
      rows += 1;
      p = nxt;
    }
  }
  else
  {
    RowCursor p = cur;
    while (true)
    {
      RowCursor prev = p;
      if (!prev_row_cursor(u, v, text, &f.nb, f.wrap_w, &prev)) break;
      if (prev.height > avail) break;
      avail -= prev.height;
      rows += 1;
      p = prev;
    }
  }
  return rows > 0 ? rows : 1;
}

// ---------------------------------------------------------------------------
// 0.4.6 visual row model, wrap, folds, narrowing. Contract in api_types.c3.
// ---------------------------------------------------------------------------

fn int cub_view_set_inline(long view, CubInline* items, int count) @export("cub_view_set_inline")
{
  TextBuf* text;
  UiView* v = ui_view_text(view, &text);
  if (v == null) return CUB_E_BAD_HANDLE;
  int rc = v.inl.set(text, items, count);
  if (rc == CUB_OK) ui_state().redraw = true;
  return rc;
}

fn int cub_view_set_folds(long view, CubFoldRange* folds, int count) @export("cub_view_set_folds")
{
  UiView* v = ui_view(view);
  if (v == null) return CUB_E_BAD_HANDLE;
  int rc = v.folds.set(folds, count);
  if (rc == CUB_OK)
  {
    v.folds_gen += 1;
    ui_state().redraw = true;
  }
  return rc;
}

fn int cub_view_set_narrow(long view, long start, long end) @export("cub_view_set_narrow")
{
  TextBuf* text;
  UiView* v = ui_view_text(view, &text);
  if (v == null) return CUB_E_BAD_HANDLE;
  if (end < 0)
  {
    if (start != 0) return CUB_E_RANGE;
    v.narrowed = false;
    v.narrow_start = 0;
    v.narrow_end = 0;
  }
  else
  {
    long len = (long)text.len();
    if (start < 0 || start > end || end > len) return CUB_E_RANGE;
    v.narrowed = true;
    v.narrow_start = start;
    v.narrow_end = end;
  }
  v.narrow_gen += 1;
  ui_state().redraw = true;
  return CUB_OK;
}

fn int cub_view_scroll_by_px(long view, int delta_px, CubScrollAnchor* out) @export("cub_view_scroll_by_px")
{
  TextBuf* text;
  UiView* v = ui_view_text(view, &text);
  if (v == null) return CUB_E_BAD_HANDLE;
  if (out == null) return CUB_E_INVALID;

  UiState* u = ui_state();
  ViewFrame f = view_frame(u, v, text);

  int y_px;
  RowCursor cur = normalize_anchor(u, v, text, &f.nb, f.wrap_w, v.state.scroll_line, v.state.scroll_row_byte, v.state.scroll_y_px, &y_px);
  long rem = (long)y_px + (long)delta_px;
  if (delta_px > 0)
  {
    while (rem >= (long)cur.height && cur.height > 0)
    {
      long step = (long)cur.height;
      RowCursor next = cur;
      if (!next_row_cursor(u, v, text, &f.nb, f.wrap_w, &next))
      {
        rem = 0;
        break;
      }
      rem -= step;
      cur = next;
    }
  }
  else if (delta_px < 0)
  {
    while (rem < 0)
    {
      RowCursor prev = cur;
      if (!prev_row_cursor(u, v, text, &f.nb, f.wrap_w, &prev))
      {
        rem = 0;
        break;
      }
      rem += (long)prev.height;
      cur = prev;
    }
  }
  if (rem < 0) rem = 0;
  if (cur.height > 0 && rem >= (long)cur.height) rem = (long)cur.height - 1;
  if (rem > 0)
  {
    // Clamp sub-row offset to 0 when all rows from `cur` to the end fit in the viewport
    // (e.g. a 1-row minibuffer or short buffer), so it can never stay half-hidden.
    RowCursor probe = cur;
    int h_sum = probe.height;
    int vis_h = clamp_int((long)f.layout.text_y1 - (long)f.layout.text_y);
    if (vis_h < cur.height) vis_h = cur.height;
    bool overflows = false;
    while (next_row_cursor(u, v, text, &f.nb, f.wrap_w, &probe))
    {
      h_sum += probe.height;
      if (h_sum > vis_h)
      {
        overflows = true;
        break;
      }
    }
    if (!overflows) rem = 0;
  }
  *out = cursor_to_anchor(text, &f.nb, &cur, (int)rem);
  return CUB_OK;
}

fn int cub_view_scroll_by_rows(long view, int delta_rows, CubScrollAnchor* out) @export("cub_view_scroll_by_rows")
{
  TextBuf* text;
  UiView* v = ui_view_text(view, &text);
  if (v == null) return CUB_E_BAD_HANDLE;
  if (out == null) return CUB_E_INVALID;

  UiState* u = ui_state();
  ViewFrame f = view_frame(u, v, text);

  RowCursor cur = normalize_anchor(u, v, text, &f.nb, f.wrap_w, v.state.scroll_line, v.state.scroll_row_byte, 0, null);
  if (delta_rows > 0)
  {
    for (int i = 0; i < delta_rows; i++)
    {
      if (!next_row_cursor(u, v, text, &f.nb, f.wrap_w, &cur)) break;
    }
  }
  else if (delta_rows < 0)
  {
    long steps = -(long)delta_rows;
    for (long i = 0; i < steps; i++)
    {
      if (!prev_row_cursor(u, v, text, &f.nb, f.wrap_w, &cur)) break;
    }
  }
  *out = cursor_to_anchor(text, &f.nb, &cur, 0);
  return CUB_OK;
}

fn bool same_row_cursor(RowCursor* a, RowCursor* b) @inline => a.line == b.line && a.row_start == b.row_start;

fn bool row_cursor_before(RowCursor* a, RowCursor* b) @inline
{
  return a.line < b.line || (a.line == b.line && a.row_start < b.row_start);
}

fn int cub_view_ensure_visible(long view, long pos, int margin_rows, int conservative, CubScrollAnchor* out) @export("cub_view_ensure_visible")
{
  TextBuf* text;
  UiView* v = ui_view_text(view, &text);
  if (v == null) return CUB_E_BAD_HANDLE;
  return view_ensure_visible_anchor(ui_state(), v, text, pos, margin_rows, conservative, out);
}

fn int view_ensure_visible_anchor(UiState* u, UiView* v, TextBuf* text, long pos,
                                  int margin_rows, int conservative, CubScrollAnchor* out)
{
  if (out == null) return CUB_E_INVALID;

  ViewFrame f = view_frame(u, v, text);
  NarrowBounds nb = f.nb;
  int wrap_w = f.wrap_w;

  int vis_rows = (int)f.layout.visible_lines;
  if (vis_rows < 1) vis_rows = 1;
  int margin = margin_rows < 0 ? 0 : margin_rows;
  int max_margin = (vis_rows - 1) / 2;
  if (max_margin < 0) max_margin = 0;
  if (margin > max_margin) margin = max_margin;

  int avail = vis_rows * u.r.line_h;
  if (avail < 1) avail = 1;

  // Fast path: unwrapped, unfolded, default monospace family with no layout spans or inline
  // images -> every logical line is one row of height u.r.line_h (O(log N) instead of O(rows)).
  if (v.state.wrap == 0 && v.folds.is_empty()
    && v.layout_spans.is_empty() && v.syntax_layout_spans.is_empty()
    && v.inl.images.len == 0 && v.state.family == 0 && u.r.line_h > 0)
  {
    int base_ascent, base_height;
    u.r.base_metrics(0, &base_ascent, &base_height);
    if (base_height == u.r.line_h)
    {
      int line_h = u.r.line_h;
      sz cur_line = clamp_sz(v.state.scroll_line, nb.start_line, nb.end_line);
      int cur_y_px = v.state.scroll_y_px < 0 ? 0 : v.state.scroll_y_px;
      if (cur_y_px >= line_h) cur_y_px = line_h - 1;
      sz target_line = text.byte_to_line(clamp_sz(pos, nb.start_byte, nb.end_byte));

      int top_safe = margin + (cur_y_px > 0 && vis_rows > margin + 1 ? 1 : 0);
      int bot_safe = vis_rows - 1 - margin;
      bool shrink = bot_safe < top_safe;
      if (shrink)
      {
        top_safe = 0;
        bot_safe = vis_rows - 1;
      }

      long max_rel = (long)vis_rows - (cur_y_px > 0 ? 0 : 1);
      if (max_rel > 9999) max_rel = 9999;
      long diff = (long)target_line - (long)cur_line;
      long rel = (diff >= 0 && diff <= max_rel) ? diff : -1;
      long rel_top_px = -(long)cur_y_px + diff * (long)line_h;

      if (rel >= 0)
      {
        if (shrink)
        {
          *out = { .line = (long)cur_line, .row_byte = 0, .y_px = cur_y_px, .reserved = 0 };
          return CUB_OK;
        }
        long before_rows = (long)target_line - (long)nb.start_line;
        if (before_rows > top_safe) before_rows = top_safe;
        long after_rows = (long)nb.end_line - (long)target_line;
        if (after_rows > margin) after_rows = margin;
        if (rel_top_px >= before_rows * (long)line_h
          && rel_top_px + (long)line_h + after_rows * (long)line_h <= (long)avail)
        {
          *out = { .line = (long)cur_line, .row_byte = 0, .y_px = cur_y_px, .reserved = 0 };
          return CUB_OK;
        }
      }

      bool above = target_line < cur_line || (rel >= 0 && rel < top_safe);
      bool minimal = conservative >= 10000 || rel >= 0;
      if (!minimal && conservative > 0)
      {
        if (above)
        {
          minimal = (long)cur_line - (long)target_line <= (long)margin + (long)conservative;
        }
        else
        {
          long probe_line = (long)cur_line + max_rel;
          if (probe_line > (long)nb.end_line) probe_line = (long)nb.end_line;
          minimal = (long)target_line - probe_line < (long)margin + (long)conservative;
        }
      }

      long anchor_line = (long)target_line;
      if (line_h <= avail)
      {
        if (above)
        {
          anchor_line -= minimal ? (long)margin : (long)(vis_rows / 2);
        }
        else if (minimal)
        {
          long after = (long)nb.end_line - (long)target_line;
          if (after > margin) after = margin;
          long back = (long)vis_rows - (1 + after);
          if (back > 0) anchor_line -= back;
        }
        else
        {
          anchor_line -= (long)(vis_rows / 2);
        }
        if (anchor_line < (long)nb.start_line) anchor_line = (long)nb.start_line;
      }
      *out = { .line = anchor_line, .row_byte = 0, .y_px = 0, .reserved = 0 };
      return CUB_OK;
    }
  }

  int cur_y_px;
  RowCursor cur = normalize_anchor(u, v, text, &nb, wrap_w, v.state.scroll_line, v.state.scroll_row_byte, v.state.scroll_y_px, &cur_y_px);
  RowCursor target = row_cursor_for_pos(u, v, text, &nb, wrap_w, pos);

  int top_safe = margin + (cur_y_px > 0 && vis_rows > margin + 1 ? 1 : 0);
  int bot_safe = vis_rows - 1 - margin;
  bool shrink = bot_safe < top_safe;
  if (shrink)
  {
    top_safe = 0;
    bot_safe = vis_rows - 1;
  }

  // Check if target is already inside the viewport. rel_top_px is the
  // target's top offset from the text area top (subtracting the sub-row
  // scroll offset); it grows by each row's height before advancing.
  RowCursor probe = cur;
  int rel = -1;
  int rel_top_px = -cur_y_px;
  for (int i = 0; i < 10000; i++)
  {
    if (same_row_cursor(&probe, &target))
    {
      rel = i;
      break;
    }
    rel_top_px += probe.height;
    if (rel_top_px >= avail) break;
    if (!next_row_cursor(u, v, text, &nb, wrap_w, &probe)) break;
  }
  if (rel >= 0 && !shrink)
  {
    // Margin is a row count: sum the real heights of the top_safe rows
    // before the target and the margin rows after it.
    int before_h = 0;
    RowCursor p = target;
    for (int i = 0; i < top_safe; i++)
    {
      if (!prev_row_cursor(u, v, text, &nb, wrap_w, &p)) break;
      before_h += p.height;
    }
    int after_h = 0;
    RowCursor q = target;
    for (int i = 0; i < margin; i++)
    {
      if (!next_row_cursor(u, v, text, &nb, wrap_w, &q)) break;
      after_h += q.height;
    }
    if (rel_top_px >= before_h && rel_top_px + target.height + after_h <= avail)
    {
      *out = cursor_to_anchor(text, &nb, &cur, cur_y_px);
      return CUB_OK;
    }
  }
  else if (rel >= 0)
  {
    *out = cursor_to_anchor(text, &nb, &cur, cur_y_px);
    return CUB_OK;
  }

  bool minimal = conservative >= 10000;
  bool above = row_cursor_before(&target, &cur) || (rel >= 0 && rel < top_safe);
  if (rel >= 0)
  {
    minimal = true;
  }
  else if (!minimal && conservative > 0)
  {
    RowCursor walk = above ? cur : probe;
    bool within = false;
    for (int i = 0; i < margin + conservative; i++)
    {
      if (above)
      {
        if (!prev_row_cursor(u, v, text, &nb, wrap_w, &walk)) break;
      }
      else
      {
        if (same_row_cursor(&walk, &target)) { within = true; break; }
        if (!next_row_cursor(u, v, text, &nb, wrap_w, &walk)) break;
      }
      if (above && same_row_cursor(&walk, &target)) { within = true; break; }
    }
    minimal = within;
  }

  RowCursor anchor = target;
  if (target.height <= avail)
  {
    if (above)
    {
      if (minimal)
      {
        // Step back exactly `margin` rows.
        for (int i = 0; i < margin; i++)
        {
          if (!prev_row_cursor(u, v, text, &nb, wrap_w, &anchor)) break;
        }
      }
      else
      {
        // Recenter: step back while the summed height stays within half
        // the viewport.
        int above_h = 0;
        while (true)
        {
          RowCursor prev = anchor;
          if (!prev_row_cursor(u, v, text, &nb, wrap_w, &prev)) break;
          if (above_h + prev.height > (vis_rows / 2) * u.r.line_h) break;
          above_h += prev.height;
          anchor = prev;
        }
      }
    }
    else
    {
      if (minimal)
      {
        // used: the target plus up to `margin` rows after it.
        int used = target.height;
        RowCursor q = target;
        for (int i = 0; i < margin; i++)
        {
          if (!next_row_cursor(u, v, text, &nb, wrap_w, &q)) break;
          used += q.height;
        }
        while (used <= avail)
        {
          RowCursor prev = anchor;
          if (!prev_row_cursor(u, v, text, &nb, wrap_w, &prev)) break;
          if (used + prev.height > avail) break;
          used += prev.height;
          anchor = prev;
        }
      }
      else
      {
        int above_h = 0;
        while (true)
        {
          RowCursor prev = anchor;
          if (!prev_row_cursor(u, v, text, &nb, wrap_w, &prev)) break;
          if (above_h + prev.height > (vis_rows / 2) * u.r.line_h) break;
          above_h += prev.height;
          anchor = prev;
        }
      }
    }
  }
  *out = cursor_to_anchor(text, &nb, &anchor, 0);
  return CUB_OK;
}

fn int cub_view_recenter_anchor(long view, long pos, int where, CubScrollAnchor* out) @export("cub_view_recenter_anchor")
{
  TextBuf* text;
  UiView* v = ui_view_text(view, &text);
  if (v == null) return CUB_E_BAD_HANDLE;
  if (out == null || where < 0 || where > 2) return CUB_E_INVALID;

  UiState* u = ui_state();
  ViewFrame f = view_frame(u, v, text);

  int vis_rows = (int)f.layout.visible_lines;
  if (vis_rows < 1) vis_rows = 1;
  // Step back by pixel height, not row count: the anchor's distance
  // above the target is (avail - target.height) / 2 for center and
  // avail - target.height for bottom. With equal rows this is
  // vis_rows / 2 and vis_rows - 1 rows, as before.
  int avail = vis_rows * u.r.line_h;
  if (avail < 1) avail = 1;
  RowCursor anchor = row_cursor_for_pos(u, v, text, &f.nb, f.wrap_w, pos);
  if (where != 1 && anchor.height <= avail)
  {
    // Center: half the viewport above the target; bottom: the whole
    // viewport above it. With equal rows these are vis_rows / 2 and
    // vis_rows - 1 rows, as before.
    int budget = where == 0 ? (vis_rows / 2) * u.r.line_h : avail - anchor.height;
    int above_h = 0;
    while (above_h < budget)
    {
      RowCursor prev = anchor;
      if (!prev_row_cursor(u, v, text, &f.nb, f.wrap_w, &prev)) break;
      if (above_h + prev.height > budget) break;
      above_h += prev.height;
      anchor = prev;
    }
  }
  *out = cursor_to_anchor(text, &f.nb, &anchor, 0);
  return CUB_OK;
}

fn long cub_view_visual_move(long view, long pos, int delta_rows, int goal_x, int* out_x) @export("cub_view_visual_move")
{
  TextBuf* text;
  UiView* v = ui_view_text(view, &text);
  if (v == null) return CUB_E_BAD_HANDLE;
  if (pos < 0 || pos > (long)text.len()) return CUB_E_RANGE;

  UiState* u    = ui_state();
  UiConfig vcfg = view_cfg(u, v);
  ViewFrame f   = view_frame(u, v, text);

  sz cpos = clamp_sz(pos, f.nb.start_byte, f.nb.end_byte);
  RowCursor cur = row_cursor_for_pos(u, v, text, &f.nb, f.wrap_w, (long)cpos);
  bool mono = v.state.family == 0 || v.state.family == CUB_FAMILY_DEFAULT || g_families[v.state.family].fonts[0] == 0;
  int eff_x;
  if (mono)
  {
    // Monospace: the goal is the display column, measured in unscaled cells.
    // goal_x is the column (goal_x < 0: use the current column).
    UiConfig plain = vcfg;
    plain.layout_spans = null;
    plain.family = CUB_FAMILY_DEFAULT;
    int goal_col = goal_x >= 0 ? goal_x : u.r.point_x_in_row(text, cur.row_start, cpos, &plain);
    eff_x = goal_col;
    if (delta_rows > 0)
    {
      for (int i = 0; i < delta_rows; i++)
      {
        if (!next_row_cursor(u, v, text, &f.nb, f.wrap_w, &cur)) break;
      }
    }
    else if (delta_rows < 0)
    {
      long steps = -(long)delta_rows;
      for (long i = 0; i < steps; i++)
      {
        if (!prev_row_cursor(u, v, text, &f.nb, f.wrap_w, &cur)) break;
      }
    }
    sz dst = u.r.pos_in_row(
      text, cur.row_start, cur.row_end, cur.is_last,
      (long)goal_col, &plain,
      u.layout_gen, v.layout_gen, null, v.state.wrap == 0 && goal_col > 512
    );
    if (out_x != null) *out_x = goal_col;
    return (long)dst;
  }
  // Proportional: keep the pixel goal_x.
  eff_x = goal_x >= 0 ? goal_x : u.r.point_x_in_row(text, cur.row_start, cpos, &vcfg);
  if (delta_rows > 0)
  {
    for (int i = 0; i < delta_rows; i++)
    {
      if (!next_row_cursor(u, v, text, &f.nb, f.wrap_w, &cur)) break;
    }
  }
  else if (delta_rows < 0)
  {
    long steps = -(long)delta_rows;
    for (long i = 0; i < steps; i++)
    {
      if (!prev_row_cursor(u, v, text, &f.nb, f.wrap_w, &cur)) break;
    }
  }

  sz dst = u.r.pos_in_row(
    text,
    cur.row_start,
    cur.row_end,
    cur.is_last,
    (long)eff_x,
    &vcfg,
    u.layout_gen,
    v.layout_gen,
    &v.scroll_x_cache,
    v.state.wrap == 0 && eff_x > 512
  );
  if (out_x != null) *out_x = eff_x;
  return (long)dst;
}

fn int cub_view_visual_line_bounds(long view, long pos, long* start_out, long* end_out) @export("cub_view_visual_line_bounds")
{
  TextBuf* text;
  UiView* v = ui_view_text(view, &text);
  if (v == null) return CUB_E_BAD_HANDLE;
  if (pos < 0 || pos > (long)text.len()) return CUB_E_RANGE;

  UiState* u = ui_state();
  ViewFrame f = view_frame(u, v, text);

  RowCursor cur = row_cursor_for_pos(u, v, text, &f.nb, f.wrap_w, pos);
  sz row_end = cur.row_end;
  if (!cur.is_last && cur.row_end > cur.row_start)
  {
    // Non-last wrapped rows end on the row's last character so C-e stays on the
    // current row (idempotent C-e and C-e C-a) for both word-wrapped and hard-split rows.
    row_end = prev_char_in_row(text, cur.row_start, cur.row_end);
  }
  if (start_out != null) *start_out = (long)cur.row_start;
  if (end_out != null) *end_out = (long)row_end;
  return CUB_OK;
}

fn int cub_view_visible_range(long view, CubVisibleRange* out) @export("cub_view_visible_range")
{
  TextBuf* text;
  UiView* v = ui_view_text(view, &text);
  if (v == null) return CUB_E_BAD_HANDLE;
  if (out == null) return CUB_E_INVALID;

  UiState* u = ui_state();
  ViewFrame f = view_frame(u, v, text);
  ensure_rows(u, v, text, &f.rect, &f.layout, &f.nb);

  if (v.rows_len == 0)
  {
    *out = {};
    return CUB_OK;
  }
  VisualRow* first = &v.rows[0];
  VisualRow* last  = &v.rows[v.rows_len - 1];
  *out = {
    .first_line = (long)first.line,
    .last_line = (long)last.line,
    .first_byte = (long)first.byte_start,
    .last_byte = (long)last.byte_end,
    .row_count = (int)v.rows_len,
    .reserved = 0,
  };
  return CUB_OK;
}
