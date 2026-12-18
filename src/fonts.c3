module zz;
import std;

struct StbttBuf {
    char* data;
    CInt cursor;
    CInt size;
}

struct StbttFontInfo
{
   void           * userdata;
   char* data;              // pointer to .ttf file
   CInt              fontstart;         // offset of start of font

   CInt numGlyphs;                     // number of glyphs, needed for range checking

   CInt loca,head,glyf,hhea,hmtx,vhea,vmtx,kern,gpos,svg; // table locations as offset from start of .ttf
   CInt index_map;                     // a cmap mapping for our chosen character encoding
   CInt indexToLocFormat;              // format needed to map from glyph index to glyph

   StbttBuf cff;                    // cff font data
   StbttBuf charstrings;            // the charstring index
   StbttBuf gsubrs;                 // global charstring subroutines index
   StbttBuf subrs;                  // private charstring subroutines index
   StbttBuf fontdicts;              // array of font dicts
   StbttBuf fdselect;               // map from glyph to fontdict
}

extern fn CInt stbtt_init_font(StbttFontInfo* info, char* data, CInt offset) @cname("stbtt_InitFont");
extern fn float stbtt_scale_for_pixel_height(StbttFontInfo* info, float pixels) @cname("stbtt_ScaleForPixelHeight");
extern fn void stbtt_get_font_vmetrics(StbttFontInfo* info, CInt* ascent, CInt* descent, CInt* line_gap)
    @cname("stbtt_GetFontVMetrics");
extern fn void stbtt_get_codepoint_hmetrics(StbttFontInfo* info, CInt codepoint, CInt* advance_width,
    CInt* left_side_bearing) @cname("stbtt_GetCodepointHMetrics");
extern fn CInt stbtt_get_codepoint_kern_advance(StbttFontInfo* info, CInt ch1, CInt ch2)
    @cname("stbtt_GetCodepointKernAdvance");
extern fn void stbtt_get_codepoint_bitmap_box(StbttFontInfo* info, CInt codepoint, float scale_x, float
    scale_y, CInt* ix0, CInt* iy0, CInt* ix1, CInt* iy1) @cname("stbtt_GetCodepointBitmapBox");
extern fn void stbtt_make_codepoint_bitmap(StbttFontInfo* info, char* output, CInt out_w, CInt out_h,
    CInt out_stride, float scale_x, float scale_y, CInt codepoint) @cname("stbtt_MakeCodepointBitmap");

struct Font
{
    char[] ttf_data; // Must stay alive! StbttFontInfo points into this buffer.
    StbttFontInfo info;
}

fn Font? load_font(String path)
{
    char[] bytes = file::load(mem, path)!;
    StbttFontInfo info;
    if (stbtt_init_font(&info, bytes.ptr, 0) == 0)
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