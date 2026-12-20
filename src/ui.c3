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
  char[3] match_bg; // search highlight ranges, drawn under the selection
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
    .match_bg = { 84, 72, 44 },
  };
}

struct UiLayout
{
  int gutter_digits;
  int gutter_w;
  int text_x;
  int text_y;
  int text_max_x;
  int viewport_h;
  int usable_w;
  sz visible_lines;
  int mode_y;
  int mode_h;
  int echo_y;
  int echo_h;
  int scrollbar_x;
  int scrollbar_w;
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

fn UiLayout compute_ui_layout(UiConfig* cfg, int fb_w, int fb_h, int line_h, int char_w, sz total_lines)
{
  int mode_h     = line_h + 8;
  int echo_h     = line_h + 8;
  int viewport_h = fb_h - mode_h - echo_h;
  if (viewport_h < 0) viewport_h = 0;

  int gutter_digits = count_digits(total_lines > 0 ? total_lines : 1);
  if (gutter_digits < 2) gutter_digits = 2;
  int gutter_w = cfg.line_numbers == NONE ? 0 : (gutter_digits + 2) * char_w;

  int scrollbar_w = cfg.show_scrollbar ? 4 : 0;
  int scrollbar_x = fb_w - scrollbar_w;
  int text_x      = gutter_w + cfg.pad_x;
  int text_y      = cfg.pad_y;
  int text_max_x  = scrollbar_x > text_x ? scrollbar_x : text_x;
  int usable_w    = text_max_x - text_x - cfg.pad_x;
  if (usable_w < 0) usable_w = 0;

  int usable_h     = viewport_h - cfg.pad_y * 2;
  sz visible_lines = line_h > 0 && usable_h > 0 ? (sz)(usable_h / line_h) : 1;

  return {
    .gutter_digits = gutter_digits,
    .gutter_w = gutter_w,
    .text_x = text_x,
    .text_y = text_y,
    .text_max_x = text_max_x,
    .viewport_h = viewport_h,
    .usable_w = usable_w,
    .visible_lines = visible_lines,
    .mode_y = viewport_h,
    .mode_h = mode_h,
    .echo_y = viewport_h + mode_h,
    .echo_h = echo_h,
    .scrollbar_x = scrollbar_x,
    .scrollbar_w = scrollbar_w,
  };
}