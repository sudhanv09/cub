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
extern fn float stbtt_scale_for_mapping_em_to_pixels(StbttFontInfo* info, float pixels) @cname("stbtt_ScaleForMappingEmToPixels");
extern fn CInt stbtt_find_glyph_index(StbttFontInfo* info, CInt codepoint) @cname("stbtt_FindGlyphIndex");
extern fn CInt stbtt_is_glyph_empty(StbttFontInfo* info, CInt glyph) @cname("stbtt_IsGlyphEmpty");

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
  char[] bytes = file::load(mem, path)!;
  long start = validate_sfnt(bytes, index);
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

// ---------------------------------------------------------------------------
// The font table and the family table.
//
// Fonts are loaded once per (file, face index) and counted by the cub_font_load
// calls and fallback chains holding them; their ids are generational. A family names a font per style (bold / italic bits) and an
// ordered fallback chain for the codepoints its fonts lack: the configured files,
// or fc-match candidates shared by every family without its own list. Chains are
// loaded on demand, and which font draws a codepoint is remembered per family and
// style, so a miss in every font is searched only once. Glyphs are cached per
// (font, pixel size).
// ---------------------------------------------------------------------------

// Style bits; 0 is the regular font.
const uint FONT_BOLD   = 1;
const uint FONT_ITALIC = 2;
const sz FONT_STYLES   = 4;

const int MAX_FONTS    = 128; // slot + 1 fits a byte of SourcePages
const int MAX_FAMILIES = 32;

const int MAX_FALLBACK_QUERIES = 16; // fc-match runs for missing glyphs
const int MAX_FALLBACK_TRIES   = 6;  // files loaded per run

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
  bool listed;          // the files of `list`; else fc-match candidates
  String list;          // NUL-separated files
  sz list_pos;          // first listed file not tried yet
  List{String} tried;   // fc-match results already loaded or rejected (on the heap)
  int queries;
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
  foreach (s : self.tried) free(s);
  self.tried.free();
  if (self.list.len > 0) free(self.list);
  *self = {};
}

fn void fonts_reset()
{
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

// Whether a fontconfig %{charset} value (ascending "lo-hi" hex ranges) holds cp.
fn bool charset_has(String set, CInt cp)
{
  uint[2] range;
  sz i = 0;
  while (i < set.len)
  {
    int end = 0;
    range = {};
    for (; i < set.len && set[i] != ' '; i++)
    {
      char c = set[i];
      if (c == '-')
      {
        end = 1;
        continue;
      }
      range[end] = range[end] * 16 + (uint)(c <= '9' ? c - '0' : (c | 32) - 'a' + 10);
    }
    i++;
    if ((uint)cp < range[0]) return false;
    if ((uint)cp <= range[end]) return true;
  }
  return false;
}

// Standard output of a fontconfig tool (temp memory); empty when it is missing or fails.
fn String fc_output(String[] command)
{
  Process? spawned = process::spawn(command, INHERIT_ENV);
  if (catch spawned) return "";
  Process p = spawned;
  defer (void)p.destroy();
  DString out;
  out.init(tmem);
  char[4096] chunk;
  while (true)
  {
    sz? n = p.read_stdout(&chunk, chunk.len);
    if (catch n) break;
    if (n == 0) break;
    out.append((String)chunk[:n]);
  }
  CInt? status = p.join();
  if (catch status) return "";
  return status == 0 ? out.str_view() : "";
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

fn int FontChain.query(&self, CInt cp)
{
  if (self.queries >= MAX_FALLBACK_QUERIES) return -1;
  self.queries++;
  @pool()
  {
    String pattern = string::tformat("monospace:charset=%x", cp);
    String found = fc_output((String[]){ "fc-match", "-s", "-f", "%{file}\t%{index}\t%{charset}\n", pattern });
    int tries = 0;
    foreach (line : found.tsplit("\n"))
    {
      String[] field = line.tsplit("\t");
      if (field.len != 3 || !charset_has(field[2], cp)) continue;
      int? index = field[1].to_int();
      if (catch index) continue;
      String key = string::tformat("%s\t%d", field[0], index & 0xFFFF);
      bool seen = false;
      foreach (s : self.tried) seen |= s == key;
      if (seen) continue;
      if (!self.tried.is_initialized()) self.tried.init(mem);
      self.tried.push(key.copy(mem));
      int slot = self.add(field[0], (ulong)(index & 0xFFFF), cp);
      if (slot >= 0) return slot;
      if (++tries == MAX_FALLBACK_TRIES) break;
    }
  };
  return -1;
}

// The first font of the chain that draws cp, loading more of it when needed; -1
// when none does.
fn int FontChain.find(&self, CInt cp)
{
  foreach (slot : self.slots[:self.len])
  {
    if (font_draws(slot, cp)) return slot;
  }
  if (!self.listed) return self.query(cp);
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

// The slot of the font drawing cp (at most MAX_CODEPOINT) in (family, style): the
// family's font of that style, else its regular font, else its fallback chain;
// the regular font's .notdef when none has it. A family without a regular font
// is the default family, which must have one.
fn int font_source(int family, uint style, CInt cp)
{
  if (family <= 0 || family >= MAX_FAMILIES || g_families[family].fonts[0] == 0) family = CUB_FAMILY_DEFAULT;
  FontFamily* f = &g_families[family];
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