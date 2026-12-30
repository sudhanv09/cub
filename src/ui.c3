module cub;
import std;

enum LineNumbers : char
{
  NONE,
  ABSOLUTE,
  RELATIVE,
}

enum CursorStyle : char
{
  BAR,
  BLOCK,
}

struct UiConfig
{
  float font_px;
  int pad_x;
  int pad_y;
  LineNumbers line_numbers;
  CursorStyle cursor_style;
  bool highlight_current_line;
  bool show_scrollbar;
  int tab_width; // columns per tab stop, measured from the line origin
  int family;    // base font family of the view (0 = CUB_FAMILY_DEFAULT)
  bool terminal; // the text of a terminal: lines and blocks fill their rows
  SpanSet* layout_spans; // scaled faces over the buffer; null = none, so the
                         // monospace fast path never walks a span set
  InlineSet* inl;        // the view's inline text; null = none
  int inline_max;        // with inl: the widest the inline text before one character
                         // may be (a wrapped row's width); int::max unwrapped

  char[4] bg;
  char[3] fg;
  char[3] cursor;
  char[3] selection;
  char[3] current_line_bg;
  char[3] gutter_fg;
  char[3] gutter_active_fg;
  char[3] mode_line_bg;
  char[3] mode_line_fg;
  char[3] mode_line_border;
  char[3] echo_bg;
  char[3] echo_fg;
  char[3] echo_error_fg;
  char[3] scrollbar_fg;
}

fn UiConfig default_ui_config()
{
  return {
    .font_px = 20.0f,
    .pad_x = 16,
    .pad_y = 12,
    .line_numbers = RELATIVE,
    .cursor_style = BAR,
    .highlight_current_line = true,
    .show_scrollbar = true,
    .tab_width = 2,
    .bg = { 30, 30, 36, 255 },
    .fg = { 240, 240, 245 },
    .cursor = { 235, 190, 100 },
    .selection = { 62, 74, 102 },
    .current_line_bg = { 38, 38, 46 },
    .gutter_fg = { 98, 100, 118 },
    .gutter_active_fg = { 220, 210, 180 },
    .mode_line_bg = { 42, 42, 52 },
    .mode_line_fg = { 215, 218, 228 },
    .mode_line_border = { 58, 60, 74 },
    .echo_bg = { 30, 30, 36 },
    .echo_fg = { 185, 188, 200 },
    .echo_error_fg = { 230, 120, 120 },
    .scrollbar_fg = { 78, 82, 100 },
  };
}

// Clip rectangle [x0, x1) x [y0, y1) in window pixels. Draw calls also clamp it to the
// framebuffer.
struct Clip
{
  int x0;
  int y0;
  int x1;
  int y1;
}

fn Clip Clip.meet(self, Clip o)
{
  return {
    self.x0 > o.x0 ? self.x0 : o.x0,
    self.y0 > o.y0 ? self.y0 : o.y0,
    self.x1 < o.x1 ? self.x1 : o.x1,
    self.y1 < o.y1 ? self.y1 : o.y1,
  };
}

// One view's geometry in window pixels, everything inside its rect [x0, x1) x [y0, y1):
// gutter on the left, scrollbar on the right, text area between, mode line at the bottom.
// The echo row belongs to the window and sits at its bottom.
struct UiLayout
{
  int x0;
  int y0;
  int x1;
  int y1;
  uint flags;           // CubViewRect.flags
  bool active;          // draws the cursor; active mode-line face
  bool highlight_line;  // flag and cfg.highlight_current_line
  bool mode_line;
  int gutter_digits;
  int gutter_w;
  int prompt_x;         // text origin without the prompt; the prompt is drawn here
  int text_x;           // text origin, shifted right by the prompt width
  int text_y;
  int text_max_x;
  int text_y1;          // bottom of the text area (top of the mode line)
  int viewport_h;       // text area height including padding
  int usable_w;
  sz visible_lines;
  int mode_y;
  int mode_h;
  int echo_y;
  int echo_h;
  int scrollbar_x;
  int scrollbar_w;
  Clip clip_view;
  Clip clip_text;       // text area, right of the prompt
  Clip clip_line;       // current-line highlight: gutter edge to text edge
  Clip clip_gutter;
  Clip clip_prompt;
  Clip clip_scrollbar;
  Clip clip_mode;
}

// Flags of the 0.2 single view: everything on, still gated by the CubUiConfig settings.
const uint DEFAULT_VIEW_FLAGS = CUB_VIEW_SHOW_GUTTER | CUB_VIEW_SHOW_SCROLLBAR | CUB_VIEW_SHOW_MODE_LINE
  | CUB_VIEW_HIGHLIGHT_LINE | CUB_VIEW_ACTIVE;

// Height of a mode line and of the echo line.
fn int bar_height(int line_h) @inline => line_h + scale_px(8, g_display_scale);

// The 0.2 view: full window width, everything above the echo line.
fn CubViewRect default_view_rect(int fb_w, int fb_h, int line_h)
{
  int h = fb_h - bar_height(line_h);
  return { .w = fb_w, .h = h > 0 ? h : 0, .flags = DEFAULT_VIEW_FLAGS };
}

fn int count_digits(sz n)
{
  int digits = 1;
  while (n >= 10)
  {
    n /= 10;
    digits += 1;
  }
  return digits;
}

// Layout of the 0.2 full-window view.
fn UiLayout compute_ui_layout(UiConfig* cfg, int fb_w, int fb_h, int line_h, int char_w, sz total_lines)
{
  CubViewRect rect = default_view_rect(fb_w, fb_h, line_h);
  return compute_view_layout(cfg, &rect, fb_h, line_h, char_w, total_lines, 0);
}

fn int clamp_int(long v) @inline
{
  if (v < int::min) return int::min;
  if (v > int::max) return int::max;
  return (int)v;
}

// Layout of a view inside `rect`. prompt_w is the measured width of the view's prompt,
// which shifts the text origin right on every line.
fn UiLayout compute_view_layout(UiConfig* cfg, CubViewRect* rect, int fb_h, int line_h, int char_w, sz total_lines, int prompt_w)
{
  uint flags     = rect.flags;
  bool mode_line = (flags & CUB_VIEW_SHOW_MODE_LINE) != 0;
  int bar_h      = bar_height(line_h);
  int x0         = rect.x;
  int y0         = rect.y;
  int x1         = clamp_int((long)rect.x + (long)rect.w);
  int y1         = clamp_int((long)rect.y + (long)rect.h);
  long vp_h      = (long)rect.h - (mode_line ? (long)bar_h : 0);
  if (vp_h < 0) vp_h = 0;
  int viewport_h = clamp_int(vp_h);
  int text_y1    = clamp_int((long)y0 + (long)viewport_h);
  // Short rects (the minibuffer row) shrink the vertical padding so one line always fits.
  int pad_y = (int)(((long)viewport_h - (long)line_h) / 2);
  if (pad_y > cfg.pad_y) pad_y = cfg.pad_y;
  if (pad_y < 0) pad_y = 0;

  int gutter_digits = count_digits(total_lines > 0 ? total_lines : 1);
  if (gutter_digits < 2) gutter_digits = 2;
  bool gutter  = (flags & CUB_VIEW_SHOW_GUTTER) != 0 && cfg.line_numbers != NONE;
  int gutter_w = gutter ? (gutter_digits + 2) * char_w : 0;

  int scrollbar_w = (flags & CUB_VIEW_SHOW_SCROLLBAR) != 0 && cfg.show_scrollbar ? scale_px(4, g_display_scale) : 0;
  int scrollbar_x = clamp_int((long)x1 - (long)scrollbar_w);
  int prompt_x    = clamp_int((long)x0 + (long)gutter_w + (long)cfg.pad_x);
  int text_x      = clamp_int((long)prompt_x + (long)prompt_w);
  int text_y      = clamp_int((long)y0 + (long)pad_y);
  int text_max_x  = scrollbar_x > text_x ? scrollbar_x : text_x;
  long u_w        = (long)text_max_x - (long)text_x - (long)cfg.pad_x;
  int usable_w    = u_w > 0 ? clamp_int(u_w) : 0;

  long u_h         = (long)viewport_h - (long)pad_y * 2;
  sz visible_lines = line_h > 0 && u_h > 0 ? (sz)(u_h / (long)line_h) : 1;

  Clip view = { x0, y0, x1, y1 };
  return {
    .x0 = x0,
    .y0 = y0,
    .x1 = x1,
    .y1 = y1,
    .flags = flags,
    .active = (flags & CUB_VIEW_ACTIVE) != 0,
    .highlight_line = (flags & CUB_VIEW_HIGHLIGHT_LINE) != 0 && cfg.highlight_current_line,
    .mode_line = mode_line,
    .gutter_digits = gutter_digits,
    .gutter_w = gutter_w,
    .prompt_x = prompt_x,
    .text_x = text_x,
    .text_y = text_y,
    .text_max_x = text_max_x,
    .text_y1 = text_y1,
    .viewport_h = viewport_h,
    .usable_w = usable_w,
    .visible_lines = visible_lines,
    .mode_y = text_y1,
    .mode_h = bar_h,
    .echo_y = fb_h - bar_h,
    .echo_h = bar_h,
    .scrollbar_x = scrollbar_x,
    .scrollbar_w = scrollbar_w,
    .clip_view = view,
    .clip_text = view.meet({ text_x, y0, text_max_x, text_y1 }),
    .clip_line = view.meet({ x0 + gutter_w, y0, text_max_x, text_y1 }),
    .clip_gutter = view.meet({ x0, y0, x0 + gutter_w, text_y1 }),
    .clip_prompt = view.meet({ prompt_x, y0, text_x, text_y1 }),
    .clip_scrollbar = view.meet({ scrollbar_x, y0, x1, text_y1 }),
    .clip_mode = view.meet({ x0, text_y1, x1, y1 }),
  };
}