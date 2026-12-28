module cub;
import std;
import libc;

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
extern fn float stbtt_scale_for_mapping_em_to_pixels(StbttFontInfo* info, float pixels) @cname("stbtt_ScaleForMappingEmToPixels");
extern fn CInt stbtt_find_glyph_index(StbttFontInfo* info, CInt codepoint) @cname("stbtt_FindGlyphIndex");
extern fn CInt stbtt_is_glyph_empty(StbttFontInfo* info, CInt glyph) @cname("stbtt_IsGlyphEmpty");

// The file is mapped, not read: a font of tens of MB costs only the pages stb touches.
struct Font
{
  char[] ttf_data; // Must stay alive! StbttFontInfo points into this mapping.
  FileMmap map;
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
// font `index` of a collection), or -1 when the file is not a usable font.
// Contents of CFF tables and individual glyph outlines are not validated.
fn long validate_sfnt(char[] d, ulong index = 0)
{
  ulong size = d.len;
  if (size < 12) return -1;
  ulong tag = be32(d, 0);
  ulong font = 0;
  if (tag == 0x74746366) // 'ttcf': a collection
  {
    if (size < 16 || index >= be32(d, 8) || (size - 12) / 4 <= index) return -1;
    font = be32(d, 12 + 4 * index);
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
  if (be16(d, head.offset + 18) == 0) return -1; // unitsPerEm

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

fn Font? load_font(String path, ulong index = 0)
{
  File f = file::open(path, "rb")!;
  defer (void)f.close(); // the mapping outlives the descriptor
  long size = f.size()!;
  if (size <= 0) return io::GENERAL_ERROR~; // nothing to map
  FileMmap map = file::mmap_file(f, 0, (sz)size)!;
  defer catch (void)map.vm.destroy();
  char[] bytes = map.bytes();
  long start = validate_sfnt(bytes, index);
  if (start < 0) return io::GENERAL_ERROR~;
  StbttFontInfo info;
  if (stbtt_init_font(&info, bytes.ptr, (CInt)start) == 0) return io::GENERAL_ERROR~;
  return { .ttf_data = bytes, .map = map, .info = info };
}

fn void Font.free(&self)
{
  (void)self.map.vm.destroy();
  *self = {};
}

// ---------------------------------------------------------------------------
// The font table and the family table.
//
// Fonts are loaded once per (file, face index) and counted by the cub_font_load
// calls and fallback chains holding them; their ids are generational. A family names a font per style (bold / italic bits) and an
// ordered fallback chain for the codepoints its fonts lack: the configured files,
// or fontconfig's candidates shared by every family without its own list. Chains
// are loaded on demand, and which font draws a codepoint is remembered per family
// and style, so a miss in every font is searched only once. Glyphs are cached per
// (font, pixel size).
//
// fontconfig is asked once, for all fonts in order of preference with their
// character sets. The window UI asks when it opens, a thread reads the answer, and
// a frame that needs it earlier draws the main font's notdef and is redrawn when
// it is here; headless, the lookup waits instead.
// ---------------------------------------------------------------------------

// Style bits; 0 is the regular font.
const uint FONT_BOLD   = 1;
const uint FONT_ITALIC = 2;
const sz FONT_STYLES   = 4;

const int MAX_FONTS    = 128; // slot + 1 fits a byte of SourcePages
const int MAX_FAMILIES = 32;

const int MAX_FALLBACK_TRIES = 6;   // fonts loaded in vain per codepoint
const int FALLBACK_PENDING   = -2;  // FontChain.find: the list is not here yet

const sz GLYPH_SIZES = 8; // pixel sizes cached per font, least recently used dropped

// Glyphs are cached in 256-codepoint pages allocated on first use, so any codepoint
// gets an O(1) slot without reserving space for all of Unicode up front.
const sz GLYPH_PAGE_SIZE  = 256;
const sz GLYPH_PAGE_COUNT = ((sz)MAX_CODEPOINT + 1) / GLYPH_PAGE_SIZE;

struct CachedGlyph
{
  bool loaded;
  int advance_px; // the layout's cell: the main font's advance for the codepoint
  int x0;
  int y0;
  int w;
  int h;
  char[] bitmap;
}

struct GlyphCache
{
  float px;
  bool natural; // the font's own advance, not the main font's cell
  CachedGlyph*[GLYPH_PAGE_COUNT] pages;
}

struct FontEntry
{
  Font font;                       // unused slot: ttf_data is empty
  String path;
  ulong index;                     // face within a collection
  int loads;                       // cub_font_load calls not yet freed
  int chains;                      // fallback chains holding it
  GlyphCache*[GLYPH_SIZES] caches; // most recently used first
}

// Font slot + 1 drawing each codepoint; 0 = not resolved yet.
struct SourcePages
{
  char*[GLYPH_PAGE_COUNT] pages;
}

// A fallback chain: the fonts loaded so far (slots) and where the search goes on.
struct FontChain
{
  int[MAX_FONTS] slots; // distinct, each holding one reference
  int len;
  bool listed;          // the files of `list`; else fontconfig's candidates
  String list;          // NUL-separated files
  sz list_pos;          // first listed file not tried yet
}

struct FontFamily
{
  int[FONT_STYLES] fonts; // slot + 1 per style bits; 0 = none (the regular font)
  FontChain chain;        // used when chain.listed, else g_auto_chain
  SourcePages*[FONT_STYLES] sources;
}

FontEntry[MAX_FONTS] g_fonts;
// Font generations outlive fonts_reset, so ids from an earlier session stay stale.
uint[MAX_FONTS] g_font_gens;
FontFamily[MAX_FAMILIES] g_families;
FontChain g_auto_chain;

fn bool font_slot_used(int slot) @inline => g_fonts[slot].font.ttf_data.len > 0;

fn long font_id(int slot) => handle_encode(&g_font_gens, slot);

// Slot of a live font id, else -1.
fn int font_slot(long id)
{
  long slot = handle_slot(&g_font_gens, id);
  return slot >= 0 && font_slot_used((int)slot) ? (int)slot : -1;
}

// The id of the default family's regular font, which every layout measures with; 0 without one.
fn long font_main_id()
{
  int font = g_families[CUB_FAMILY_DEFAULT].fonts[0];
  return font == 0 ? 0 : font_id(font - 1);
}

// The slot of the font at (path, index), loading it on first use. The caller
// counts its hold in .loads or .chains. A fault when it cannot be loaded or the
// table is full.
fn int? font_open(String path, ulong index)
{
  int free_slot = -1;
  for (int i = 0; i < MAX_FONTS; i++)
  {
    if (!font_slot_used(i))
    {
      if (free_slot < 0) free_slot = i;
      continue;
    }
    if (g_fonts[i].index == index && g_fonts[i].path == path) return i;
  }
  if (free_slot < 0) return io::GENERAL_ERROR~;
  Font font = load_font(path, index)!;
  g_fonts[free_slot] = { .font = font, .path = path.copy(mem), .index = index };
  return free_slot;
}

fn void GlyphCache.destroy(&self)
{
  foreach (page : self.pages)
  {
    if (page == null) continue;
    for (sz i = 0; i < GLYPH_PAGE_SIZE; i++)
    {
      if (page[i].bitmap.len > 0) free(page[i].bitmap);
    }
    free(page);
  }
  free(self);
}

fn void FontEntry.flush(&self)
{
  foreach (&cache : self.caches)
  {
    if (*cache != null) (*cache).destroy();
    *cache = null;
  }
}

// Glyphs depend on the main font (em size and cell), so changing it drops all of them.
fn void fonts_flush_glyphs()
{
  foreach (&entry : g_fonts) entry.flush();
}

fn void FontFamily.forget_sources(&self)
{
  foreach (&sources : self.sources)
  {
    if (*sources == null) continue;
    foreach (page : (*sources).pages)
    {
      if (page != null) free(page);
    }
    free(*sources);
    *sources = null;
  }
}

fn void fonts_forget_sources()
{
  foreach (&family : g_families) family.forget_sources();
}

// Unloads the font once nothing holds it, dropping it from the families.
fn void font_unload_unused(int slot)
{
  FontEntry* entry = &g_fonts[slot];
  if (entry.loads > 0 || entry.chains > 0) return;
  entry.flush();
  entry.font.free();
  free(entry.path);
  *entry = {};
  g_font_gens[slot] += 1;
  foreach (&family : g_families)
  {
    foreach (&font : family.fonts)
    {
      if (*font == slot + 1) *font = 0;
    }
  }
  fonts_forget_sources();
}

fn void FontChain.free(&self)
{
  foreach (slot : self.slots[:self.len])
  {
    g_fonts[slot].chains--;
    font_unload_unused(slot);
  }
  if (self.list.len > 0) free(self.list);
  *self = {};
}

fn void fonts_reset()
{
  fallback_free();
  foreach (&family : g_families)
  {
    family.chain.free();
    family.forget_sources();
    *family = {};
  }
  g_auto_chain.free();
  for (int i = 0; i < MAX_FONTS; i++)
  {
    if (!font_slot_used(i)) continue;
    g_fonts[i].loads = 0;
    font_unload_unused(i);
  }
}

// Sets the fonts of a family; `slots` are live font slots or -1 for none. The
// family holds no reference: releasing a font removes it from its families.
fn void family_set_fonts(int family, int[FONT_STYLES] slots)
{
  bool main_changed = family == CUB_FAMILY_DEFAULT && g_families[family].fonts[0] != slots[0] + 1;
  foreach (i, slot : slots) g_families[family].fonts[i] = slot + 1;
  g_families[family].forget_sources();
  if (main_changed) fonts_flush_glyphs();
}

fn void family_set_fallbacks(int family, bool listed, String list)
{
  FontChain* chain = &g_families[family].chain;
  if (chain.listed == listed && chain.list == list) return;
  chain.free();
  chain.listed = listed;
  if (list.len > 0) chain.list = list.copy(mem);
  g_families[family].forget_sources();
}

// Invisible controls and format characters: no fallback is searched for them.
fn bool is_invisible(CInt cp)
{
  return cp < 0xA0 || (cp >= 0x200B && cp <= 0x200F) || (cp >= 0x2028 && cp <= 0x202E)
    || (cp >= 0x2060 && cp <= 0x206F) || (cp >= 0xFE00 && cp <= 0xFE0F) || cp == 0xFEFF
    || (cp >= 0xE0000 && cp <= 0xE01EF);
}

fn bool is_blank_space(CInt cp)
{
  return cp == 0xA0 || cp == 0x1680 || (cp >= 0x2000 && cp <= 0x200A) || cp == 0x202F || cp == 0x205F || cp == 0x3000;
}

// Whether the font in `slot` maps cp to a glyph at all.
fn bool font_has(int slot, CInt cp) => stbtt_find_glyph_index(&g_fonts[slot].font.info, cp) != 0;

// Whether a fallback shows cp: it maps it to a glyph with an outline (or cp is a space).
fn bool font_draws(int slot, CInt cp)
{
  StbttFontInfo* info = &g_fonts[slot].font.info;
  CInt glyph = stbtt_find_glyph_index(info, cp);
  return glyph != 0 && (is_blank_space(cp) || stbtt_is_glyph_empty(info, glyph) == 0);
}

// Code points lo..hi inclusive.
struct FcRange
{
  uint lo;
  uint hi;
}

// One face of the fontconfig list.
struct FcFont
{
  uint path; // paths[path:path_len]
  uint path_len;
  uint face;
  uint first; // ranges[first:count], ascending; faces may share them
  uint count;
  bool lang;  // covers the locale's language
  bool tried; // loaded or rejected already
}

struct FcList
{
  List{char} paths;
  List{FcRange} ranges;
  List{FcFont} fonts; // in fontconfig's order of preference
}

fn String FcList.path(&self, FcFont* font) @inline => (String)self.paths.array_view()[font.path:font.path_len];

extern fn ZString posix_getenv(ZString name) @cname("getenv");

// The language fontconfig assumes for a pattern without one, from the locale:
// "de_DE.UTF-8" is "de-de"; "C" and no locale are "en".
fn String fc_locale_lang(char[] buffer)
{
  String value;
  foreach (name : (ZString[]){ "FC_LANG", "LC_ALL", "LC_CTYPE", "LANG" })
  {
    ZString set = posix_getenv(name);
    if (set != null) value = set.str_view();
    if (value.len > 0) break;
  }
  sz len = 0;
  foreach (c : value)
  {
    if (c == '.' || c == '@' || c == ':' || len == buffer.len) break;
    buffer[len++] = c == '_' ? '-' : (c >= 'A' && c <= 'Z' ? (char)(c + 32) : c);
  }
  String lang = (String)buffer[:len];
  return lang == "" || lang == "c" || lang == "posix" ? "en" : lang;
}

// Whether a fontconfig %{lang} value ("aa|de|zh-cn") has `lang` or its language.
fn bool fc_has_lang(String set, String lang)
{
  sz dash = 0;
  while (dash < lang.len && lang[dash] != '-') dash++;
  String language = lang[:dash];
  sz at = 0;
  while (at < set.len)
  {
    sz end = at;
    while (end < set.len && set[end] != '|') end++;
    String one = set[at:end - at];
    if (one == lang || one == language) return true;
    at = end + 1;
  }
  return false;
}

// Parses lines of "file \t index \t lang \t charset", the charset being ascending
// space-separated "lo-hi" or single hex values. Named instances (the high bits of
// the index) are the same face to stb, so only the first of a face is kept.
fn void FcList.parse(&self, String output, String lang)
{
  self.paths.init(mem);
  self.ranges.init(mem);
  self.fonts.init(mem);
  String last_set;
  FcFont last;
  sz at = 0;
  while (at < output.len)
  {
    sz end = at;
    while (end < output.len && output[end] != '\n') end++;
    String line = output[at:end - at];
    at = end + 1;

    sz tab1 = 0;
    while (tab1 < line.len && line[tab1] != '\t') tab1++;
    sz tab2 = tab1 + 1;
    while (tab2 < line.len && line[tab2] != '\t') tab2++;
    sz tab3 = tab2 + 1;
    while (tab3 < line.len && line[tab3] != '\t') tab3++;
    if (tab3 >= line.len) continue;
    String file = line[:tab1];
    uint face = 0;
    foreach (c : line[tab1 + 1:tab2 - tab1 - 1]) face = face * 10 + (uint)(c - '0');
    face &= 0xFFFF;

    bool seen = false;
    foreach (&font : self.fonts)
    {
      if (font.face == face && self.path(font) == file)
      {
        seen = true;
        break;
      }
    }
    if (seen) continue;

    String set = line[tab3 + 1..];
    FcFont font = {
      .path = (uint)self.paths.len(),
      .path_len = (uint)file.len,
      .face = face,
      .lang = fc_has_lang(line[tab2 + 1:tab3 - tab2 - 1], lang),
    };
    foreach (c : file) self.paths.push(c);
    if (set == last_set)
    {
      font.first = last.first;
      font.count = last.count;
    }
    else
    {
      font.first = (uint)self.ranges.len();
      uint[2] range;
      int part = 0;
      bool digits = false;
      for (sz i = 0; i <= set.len; i++)
      {
        char c = i < set.len ? set[i] : ' ';
        if (c == ' ')
        {
          if (digits) self.ranges.push({ range[0], range[part] });
          range = {};
          part = 0;
          digits = false;
        }
        else if (c == '-')
        {
          part = 1;
        }
        else
        {
          range[part] = range[part] * 16 + (uint)(c <= '9' ? c - '0' : (c | 32) - 'a' + 10);
          digits = true;
        }
      }
      font.count = (uint)self.ranges.len() - font.first;
      last_set = set;
    }
    last = font;
    self.fonts.push(font);
  }
}

fn bool FcList.holds(&self, FcFont* font, CInt cp)
{
  sz lo = font.first;
  sz hi = lo + font.count;
  while (lo < hi)
  {
    sz mid = (lo + hi) / 2;
    FcRange r = self.ranges[mid];
    if ((uint)cp < r.lo)
    {
      hi = mid;
    }
    else if ((uint)cp > r.hi)
    {
      lo = mid + 1;
    }
    else
    {
      return true;
    }
  }
  return false;
}

fn void FcList.free(&self)
{
  self.paths.free();
  self.ranges.free();
  self.fonts.free();
  *self = {};
}

// The one fontconfig query of a UI session. Between `started` and `ready` the
// thread owns `list` and reads `process`; the main thread may only kill it.
struct Fallback
{
  bool started;
  bool ready;    // `list` is final (empty without fc-match)
  bool async;    // the window UI: lookups do not wait
  bool awaited;  // a lookup went without the list: redraw when it is here
  Process process;
  Thread thread;
  Atomic{bool} read; // the thread is done
  char[16] lang;     // fc_locale_lang's, taken on the main thread
  sz lang_len;
  char* raw;         // stdout bytes from fc-match (libc-allocated on worker, freed on main)
  sz raw_len;
  FcList list;
}

Fallback g_fallback;

// Runs on the fallback worker thread: libc's allocator only (no C3 `mem` calls).
fn int fallback_read(void* arg)
{
  char* buf = null;
  sz len = 0;
  sz cap = 0;
  char[4096] chunk;
  while (true)
  {
    sz? n = g_fallback.process.read_stdout(&chunk, chunk.len);
    if (catch n) break;
    if (n == 0) break;
    if (len + n > cap)
    {
      sz new_cap = cap == 0 ? 8192 : cap * 2;
      while (new_cap < len + n) new_cap *= 2;
      char* grown = (char*)libc::realloc(buf, (usz)new_cap);
      if (grown == null)
      {
        libc::free(buf);
        buf = null;
        len = 0;
        break;
      }
      buf = grown;
      cap = new_cap;
    }
    mem::copy(buf + len, &chunk[0], n);
    len += n;
  }
  g_fallback.raw = buf;
  g_fallback.raw_len = len;
  g_fallback.read.store(true);
  return 0;
}

// Asks for the list unless that was done; `command` replaces fc-match in tests.
fn void fallback_start(String[] command = {})
{
  if (g_fallback.started) return;
  g_fallback.started = true;
  String[5] fc_match = { "fc-match", "-a", "-f", "%{file}\t%{index}\t%{lang}\t%{charset}\n", "monospace" };
  if (command.len == 0) command = &fc_match;
  Process? spawned = process::spawn(command, INHERIT_ENV);
  if (catch spawned)
  {
    g_fallback.ready = true;
    return;
  }
  g_fallback.process = spawned;
  String lang = fc_locale_lang(&g_fallback.lang);
  g_fallback.lang_len = lang.len;
  g_fallback.lang[:lang.len] = lang[..];
  if (catch g_fallback.thread.create(&fallback_read, null))
  {
    (void)g_fallback.process.terminate();
    (void)g_fallback.process.join();
    (void)g_fallback.process.destroy();
    g_fallback.ready = true;
  }
}

// Whether the list is final; `wait` blocks until it is.
fn bool fallback_ready(bool wait)
{
  fallback_start();
  if (g_fallback.ready) return true;
  if (!wait && !g_fallback.read.load()) return false;
  (void)g_fallback.thread.join();
  CInt? status = g_fallback.process.join();
  (void)g_fallback.process.destroy();
  if (!@catch(status) && status!! == 0 && g_fallback.raw != null && g_fallback.raw_len > 0)
  {
    g_fallback.list.parse((String)g_fallback.raw[:g_fallback.raw_len], (String)g_fallback.lang[:g_fallback.lang_len]);
  }
  if (g_fallback.raw != null)
  {
    libc::free(g_fallback.raw);
    g_fallback.raw = null;
    g_fallback.raw_len = 0;
  }
  g_fallback.ready = true;
  return true;
}

// Whether a list that a lookup went without has arrived since; true once.
fn bool fallback_arrived()
{
  if (!g_fallback.awaited || !fallback_ready(false)) return false;
  g_fallback.awaited = false;
  return true;
}

fn void fallback_free()
{
  if (g_fallback.started && !g_fallback.ready)
  {
    (void)g_fallback.process.terminate(); // not reaped yet, so the pid is still ours
    fallback_ready(true);
  }
  g_fallback.list.free();
  g_fallback = {};
}

// Loads (file, index) into the chain; its slot when it draws cp, else -1. Files
// stb cannot load (colour or CFF2 outlines) are skipped.
fn int FontChain.add(&self, String file, ulong index, CInt cp)
{
  int? slot = font_open(file, index);
  if (catch slot) return -1;
  foreach (s : self.slots[:self.len])
  {
    if (s == slot) return -1;
  }
  g_fonts[slot].chains++;
  self.slots[self.len++] = slot;
  return font_draws(slot, cp) ? slot : -1;
}

// Loads the fontconfig fonts holding cp until one draws it: first the best one
// covering the locale's language, as `fc-match monospace:charset=cp` promotes it,
// then the others in order. -1 when none does, or MAX_FALLBACK_TRIES of them
// joined the chain without drawing it (files stb cannot load cost next to nothing
// and do not count).
fn int FontChain.match(&self, CInt cp)
{
  FcList* list = &g_fallback.list;
  FcFont* preferred;
  foreach (&font : list.fonts)
  {
    if (!font.lang || !list.holds(font, cp)) continue;
    preferred = font;
    break;
  }
  int tries = 0;
  for (sz i = preferred ? -1 : 0; i < list.fonts.len(); i++)
  {
    FcFont* font = i < 0 ? preferred : &list.fonts.array_view()[i];
    if (font.tried || !list.holds(font, cp)) continue;
    font.tried = true;
    int len = self.len;
    int slot = self.add(list.path(font), font.face, cp);
    if (slot >= 0) return slot;
    if (self.len > len && ++tries == MAX_FALLBACK_TRIES) break;
  }
  return -1;
}

// The first font of the chain that draws cp, loading more of it when needed; -1
// when none does, FALLBACK_PENDING when that is not known yet.
fn int FontChain.find(&self, CInt cp)
{
  foreach (slot : self.slots[:self.len])
  {
    if (font_draws(slot, cp)) return slot;
  }
  if (!self.listed) return fallback_ready(!g_fallback.async) ? self.match(cp) : FALLBACK_PENDING;
  while (self.list_pos < self.list.len)
  {
    sz end = self.list_pos;
    while (end < self.list.len && self.list[end] != 0) end++;
    String file = self.list[self.list_pos:end - self.list_pos];
    self.list_pos = end + 1;
    int slot = self.add(file, 0, cp);
    if (slot >= 0) return slot;
  }
  return -1;
}

// Whether cp, drawn from `slot` in (family, style), has to be slanted: italic text the
// family has no italic font for.
fn bool font_slants(int family, uint style, int slot)
{
  if ((style & FONT_ITALIC) == 0) return false;
  if (family <= 0 || family >= MAX_FAMILIES || g_families[family].fonts[0] == 0) family = CUB_FAMILY_DEFAULT;
  FontFamily* f = &g_families[family];
  return slot != f.fonts[style] - 1 || f.fonts[style] == f.fonts[style & FONT_BOLD];
}

// The slot of the font drawing cp (at most MAX_CODEPOINT) in (family, style): the
// family's font of that style (bold for a missing bold italic), else its regular font, else its fallback chain;
// the regular font's .notdef when none has it. A family without a regular font
// is the default family, which must have one.
fn int font_source(int family, uint style, CInt cp)
{
  if (family <= 0 || family >= MAX_FAMILIES || g_families[family].fonts[0] == 0) family = CUB_FAMILY_DEFAULT;
  FontFamily* f = &g_families[family];
  if (f.fonts[style] == 0) style &= FONT_BOLD;
  if (f.fonts[style] == 0) style = 0;

  SourcePages** sources = &f.sources[style];
  if (*sources == null) *sources = mem::new(SourcePages);
  char** page = &(*sources).pages[(sz)cp / GLYPH_PAGE_SIZE];
  if (*page == null) *page = mem::new_array(char, GLYPH_PAGE_SIZE).ptr;
  char* memo = &(*page)[(sz)cp % GLYPH_PAGE_SIZE];
  if (*memo != 0) return *memo - 1;

  int slot = f.fonts[style] - 1;
  if (!font_has(slot, cp))
  {
    int regular = f.fonts[0] - 1;
    slot = regular;
    if (!font_has(regular, cp) && !is_invisible(cp))
    {
      FontChain* chain = f.chain.listed ? &f.chain : &g_auto_chain;
      int fallback = chain.find(cp);
      if (fallback == FALLBACK_PENDING)
      {
        g_fallback.awaited = true;
        return slot; // the notdef for now, not remembered
      }
      if (fallback >= 0) slot = fallback;
    }
  }
  *memo = (char)(slot + 1);
  return slot;
}

// The glyph slot of cp in this font at `px`; .loaded is false until rasterised.
// `natural` selects the font's own advance over the main font's cell: the two
// draw differently, so they never share a cache entry.
fn CachedGlyph* FontEntry.glyph(&self, float px, CInt cp, bool natural)
{
  GlyphCache* cache = self.caches[0];
  if (cache == null || cache.px != px || cache.natural != natural)
  {
    sz i = 0;
    while (i < GLYPH_SIZES - 1 && self.caches[i] != null && (self.caches[i].px != px || self.caches[i].natural != natural)) i++;
    cache = self.caches[i];
    if (cache == null || cache.px != px || cache.natural != natural)
    {
      if (cache != null) cache.destroy();
      cache = mem::new(GlyphCache);
      cache.px = px;
      cache.natural = natural;
    }
    for (; i > 0; i--) self.caches[i] = self.caches[i - 1];
    self.caches[0] = cache;
  }
  CachedGlyph** page = &cache.pages[(sz)cp / GLYPH_PAGE_SIZE];
  if (*page == null) *page = mem::new_array(CachedGlyph, GLYPH_PAGE_SIZE).ptr;
  return &(*page)[(sz)cp % GLYPH_PAGE_SIZE];
}