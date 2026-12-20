module cub;
import std;

struct StbttBuf
{
  char* data;
  CInt cursor;
  CInt size;
}

struct StbttFontInfo
{
  void* userdata;
  char* data; // pointer to .ttf file
  CInt fontstart; // offset of start of font

  CInt numGlyphs; // number of glyphs, needed for range checking

  CInt loca, head, glyf, hhea, hmtx, vhea, vmtx, kern, gpos, svg; // table locations as offset from start of .ttf
  CInt index_map; // a cmap mapping for our chosen character encoding
  CInt indexToLocFormat; // format needed to map from glyph index to glyph

  StbttBuf cff; // cff font data
  StbttBuf charstrings; // the charstring index
  StbttBuf gsubrs; // global charstring subroutines index
  StbttBuf subrs; // private charstring subroutines index
  StbttBuf fontdicts; // array of font dicts
  StbttBuf fdselect; // map from glyph to fontdict
}

extern fn CInt stbtt_init_font(StbttFontInfo* info, char* data, CInt offset) @cname("stbtt_InitFont");
extern fn float stbtt_scale_for_pixel_height(StbttFontInfo* info, float pixels) @cname("stbtt_ScaleForPixelHeight");
extern fn void stbtt_get_font_vmetrics(StbttFontInfo* info, CInt* ascent, CInt* descent, CInt* line_gap) @cname("stbtt_GetFontVMetrics");
extern fn void stbtt_get_codepoint_hmetrics(
  StbttFontInfo* info,
  CInt codepoint,
  CInt* advance_width,
  CInt* left_side_bearing
) @cname("stbtt_GetCodepointHMetrics");
extern fn CInt stbtt_get_codepoint_kern_advance(StbttFontInfo* info, CInt ch1, CInt ch2) @cname("stbtt_GetCodepointKernAdvance");
extern fn void stbtt_get_codepoint_bitmap_box(
  StbttFontInfo* info,
  CInt codepoint,
  float scale_x,
  float scale_y,
  CInt* ix0,
  CInt* iy0,
  CInt* ix1,
  CInt* iy1
) @cname("stbtt_GetCodepointBitmapBox");
extern fn void stbtt_make_codepoint_bitmap(
  StbttFontInfo* info,
  char* output,
  CInt out_w,
  CInt out_h,
  CInt out_stride,
  float scale_x,
  float scale_y,
  CInt codepoint
) @cname("stbtt_MakeCodepointBitmap");

struct Font
{
  char[] ttf_data; // Must stay alive! StbttFontInfo points into this buffer.
  StbttFontInfo info;
}

fn ulong be16(char[] d, ulong at) @inline => ((ulong)d[at] << 8) | d[at + 1];
fn ulong be32(char[] d, ulong at) @inline => (be16(d, at) << 16) | be16(d, at + 2);

// Location of one sfnt table inside the file.
struct SfntTable
{
  ulong offset;
  ulong len;
  bool found;
}

// The table record tagged `tag`, or { .found = false }. The directory was already
// bounds-checked by validate_sfnt.
fn SfntTable sfnt_find(char[] d, ulong font, String tag)
{
  ulong n = be16(d, font + 4);
  for (ulong i = 0; i < n; i++)
  {
    ulong rec = font + 12 + 16 * i;
    if (d[rec] == tag[0] && d[rec + 1] == tag[1] && d[rec + 2] == tag[2] && d[rec + 3] == tag[3])
    {
      return { .offset = be32(d, rec + 8), .len = be32(d, rec + 12), .found = true };
    }
  }
  return {};
}

// stb_truetype does no bounds checking, so a file is checked before it is trusted:
// the table directory and every table lie inside the file, the tables stbtt needs are
// present, and the structures stbtt indexes without checks (cmap encoding records,
// hmtx, loca) fit their tables. Returns the offset of the font to initialise (0, or
// the first font of a collection), or -1 when the file is not a usable font.
// Contents of CFF tables and individual glyph outlines are not validated.
fn long validate_sfnt(char[] d)
{
  ulong size = d.len;
  if (size < 12) return -1;
  ulong tag = be32(d, 0);
  ulong font = 0;
  if (tag == 0x74746366) // 'ttcf': a collection; use its first font
  {
    if (size < 16 || be32(d, 8) == 0) return -1;
    font = be32(d, 12);
    if (font > size || size - font < 12) return -1;
    tag = be32(d, font);
  }
  if (tag != 0x00010000 && tag != 0x74727565 /* true */ && tag != 0x4F54544F /* OTTO */) return -1;

  ulong n = be16(d, font + 4);
  if (n == 0 || size - font - 12 < 16 * n) return -1;
  for (ulong i = 0; i < n; i++)
  {
    ulong rec = font + 12 + 16 * i;
    ulong off = be32(d, rec + 8);
    ulong len = be32(d, rec + 12);
    if (off > size || len > size - off) return -1;
  }

  SfntTable cmap = sfnt_find(d, font, "cmap");
  SfntTable head = sfnt_find(d, font, "head");
  SfntTable hhea = sfnt_find(d, font, "hhea");
  SfntTable hmtx = sfnt_find(d, font, "hmtx");
  SfntTable maxp = sfnt_find(d, font, "maxp");
  SfntTable loca = sfnt_find(d, font, "loca");
  SfntTable glyf = sfnt_find(d, font, "glyf");
  if (!cmap.found || !head.found || !hhea.found || !hmtx.found) return -1;
  if (head.len < 54 || hhea.len < 36) return -1;

  // cmap: encoding records (and the 4 header bytes of each subtable) inside the table.
  if (cmap.len < 4) return -1;
  ulong records = be16(d, cmap.offset + 2);
  if (cmap.len - 4 < 8 * records) return -1;
  for (ulong i = 0; i < records; i++)
  {
    ulong sub = be32(d, cmap.offset + 4 + 8 * i + 4);
    if (sub > cmap.len || cmap.len - sub < 4) return -1;
  }

  ulong glyphs = 0xFFFF; // what stbtt assumes without maxp
  if (maxp.found)
  {
    if (maxp.len < 6) return -1;
    glyphs = be16(d, maxp.offset + 4);
  }

  // hmtx: numOfLongHorMetrics full records, then 16-bit bearings up to numGlyphs.
  ulong long_metrics = be16(d, hhea.offset + 34);
  if (long_metrics == 0) return -1;
  ulong hmtx_need = 4 * long_metrics + (glyphs > long_metrics ? 2 * (glyphs - long_metrics) : 0);
  if (maxp.found && hmtx.len < hmtx_need) return -1;
  if (!maxp.found && hmtx.len < 4 * long_metrics) return -1;

  if (glyf.found)
  {
    if (!loca.found || !maxp.found) return -1;
    bool wide = be16(d, head.offset + 50) != 0;
    ulong entry = wide ? 4 : 2;
    if (loca.len / entry < glyphs + 1) return -1;
    ulong prev = 0;
    for (ulong g = 0; g <= glyphs; g++)
    {
      ulong at = loca.offset + g * entry;
      ulong v = wide ? be32(d, at) : 2 * be16(d, at);
      if (v < prev || v > glyf.len) return -1;
      prev = v;
    }
  }
  else if (!sfnt_find(d, font, "CFF ").found)
  {
    return -1;
  }
  return (long)font;
}

fn Font? load_font(String path)
{
  char[] bytes = file::load(mem, path)!;
  long start = validate_sfnt(bytes);
  if (start < 0)
  {
    free(bytes);
    return io::GENERAL_ERROR~;
  }
  StbttFontInfo info;
  if (stbtt_init_font(&info, bytes.ptr, (CInt)start) == 0)
  {
    free(bytes);
    return io::GENERAL_ERROR~;
  }
  return { .ttf_data = bytes, .info = info };
}

fn void Font.free(&self)
{
  free(self.ttf_data);
  *self = {};
}