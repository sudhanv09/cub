module cub;
import std;

// Display scaling and pixel rounding shared by the platform layer, the renderer and
// Lua (through the ABI). display_scale is physical pixels per logical pixel: 1.0 at
// 100%. Wayland reports it in 1/120ths (fractional-scale-v1, else the integer output
// scale); X11 derives it from Xft.dpi. All pixel constants (padding, scrollbar,
// dividers) and the font's pixel size are multiplied by display_scale when a value is
// converted to surface pixels.

const float DISPLAY_SCALE_DEFAULT = 1.0f;
const float DISPLAY_SCALE_MIN = 0.5f;
const float DISPLAY_SCALE_MAX = 4.0f;

fn float scale_clamp(double scale)
{
  if (scale < DISPLAY_SCALE_MIN) scale = DISPLAY_SCALE_MIN;
  if (scale > DISPLAY_SCALE_MAX) scale = DISPLAY_SCALE_MAX;
  return (float)scale;
}

// Fractional-scale-v1 preferred_scale event: 120thths of a logical pixel.
fn float display_scale_from_wayland(int scale_120)
{
  if (scale_120 <= 0) return DISPLAY_SCALE_DEFAULT;
  return scale_clamp((double)scale_120 / 120.0);
}

fn float display_scale_from_dpi(double dpi)
{
  if (!(dpi > 0.0)) return DISPLAY_SCALE_DEFAULT;
  return scale_clamp(dpi / 96.0);
}

// A number of non-negative decimal digits and at most one fractional part; back at the
// first byte that is not part of it. `ok` is false when no digit was found.
fn double parse_positive_number(String s, sz* used, bool* ok)
{
  double value = 0.0;
  double frac = 0.1;
  bool digits = false;
  bool dot = false;
  sz i = 0;
  for (; i < s.len; i++)
  {
    char c = s[i];
    if (c >= '0' && c <= '9')
    {
      digits = true;
      if (dot)
      {
        value += (double)(c - '0') * frac;
        frac *= 0.1;
      }
      else
      {
        value = value * 10.0 + (double)(c - '0');
      }
    }
    else if (c == '.' && !dot)
    {
      dot = true;
    }
    else
    {
      break;
    }
  }
  *used = i;
  *ok = digits;
  return value;
}

fn bool is_ascii_space(char c) @inline => c == ' ' || c == '\t' || c == '\r';

// display_scale from an X resource manager string ("Xft.dpi: 144"); the last Xft.dpi
// entry wins. Missing, malformed or non-positive values give 1.0.
fn float display_scale_from_xft(char* data, long len)
{
  if (data == null || len <= 0) return DISPLAY_SCALE_DEFAULT;
  String all = ((String)data[:len]);
  double dpi = 0.0;
  bool found = false;
  sz start = 0;
  while (start <= all.len)
  {
    sz end = start;
    while (end < all.len && all[end] != '\n') end++;
    String line = all[start:end - start];
    if (line.starts_with("Xft.dpi"))
    {
      sz pos = 7;
      while (pos < line.len && is_ascii_space(line[pos])) pos++;
      if (pos < line.len && line[pos] == ':')
      {
        pos++;
        while (pos < line.len && is_ascii_space(line[pos])) pos++;
        sz used;
        bool ok;
        double value = parse_positive_number(line[pos..], &used, &ok);
        sz rest = pos + used;
        while (rest < line.len && (is_ascii_space(line[rest]) || line[rest] == '.')) rest++;
        if (ok && value > 0.0 && rest == line.len)
        {
          dpi = value;
          found = true;
        }
      }
    }
    if (end >= all.len) break;
    start = end + 1;
  }
  return found ? display_scale_from_dpi(dpi) : DISPLAY_SCALE_DEFAULT;
}

// A length in logical pixels as surface pixels, at least 1 for a positive input.
fn int scale_px(int px, float display_scale)
{
  if (px <= 0) return 0;
  double v = (double)px * (double)display_scale;
  if (v < 0.0) v = 0.0;
  int r = (int)math::floor(v + 0.5);
  return r < 1 ? 1 : r;
}

// A logical coordinate (pointer, position) as a surface pixel: the pixel containing it.
fn int scale_coord(int coord, float display_scale)
{
  return (int)math::floor((double)coord * (double)display_scale);
}
