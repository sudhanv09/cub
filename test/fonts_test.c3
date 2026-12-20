module cub;
import std;

// A minimal but structurally valid TrueType font (one empty glyph), assembled in
// memory so the tests do not depend on installed fonts. Tables, in record order:
// cmap head hhea maxp hmtx loca glyf.
const usz TF_TABLES = 7;
const usz TF_CMAP = 0;
const usz TF_HEAD = 1;
const usz TF_HHEA = 2;
const usz TF_HMTX = 4;
const usz TF_LOCA = 5;
const usz TF_GLYF = 6;

struct FontBuilder
{
  char[512] bytes;
  usz len;
}

fn void FontBuilder.u16(&self, uint v)
{
  self.bytes[self.len] = (char)(v >> 8);
  self.bytes[self.len + 1] = (char)v;
  self.len += 2;
}

fn void FontBuilder.u32(&self, uint v)
{
  self.u16(v >> 16);
  self.u16(v & 0xFFFF);
}

fn void FontBuilder.zeros(&self, usz n)
{
  for (usz i = 0; i < n; i++) self.bytes[self.len + i] = 0;
  self.len += n;
}

fn void FontBuilder.record(&self, String tag, uint off, uint len)
{
  foreach (c : tag) self.bytes[self.len++] = c;
  self.u32(0);
  self.u32(off);
  self.u32(len);
}

// `base` bytes of zeros come first (room for a collection header); table offsets
// are absolute, so the font starts at `base`.
fn void FontBuilder.build(&self, uint base = 0)
{
  self.len = 0;
  self.zeros(base);
  self.u32(0x00010000);
  self.u16(TF_TABLES);
  self.zeros(6);
  uint data = base + 12 + 16 * (uint)TF_TABLES;
  self.record("cmap", data, 22);
  self.record("head", data + 22, 54);
  self.record("hhea", data + 76, 36);
  self.record("maxp", data + 112, 6);
  self.record("hmtx", data + 118, 4);
  self.record("loca", data + 122, 4);
  self.record("glyf", data + 126, 4);
  // cmap: one Microsoft/Unicode-BMP record -> format 6 subtable with no entries.
  self.u16(0); self.u16(1);
  self.u16(3); self.u16(1); self.u32(12);
  self.u16(6); self.u16(10); self.u16(0); self.u16(0x41); self.u16(0);
  // head: unitsPerEm at 18, indexToLocFormat (short) at 50.
  self.zeros(18); self.u16(1000); self.zeros(34);
  // hhea: ascent 800, descent -200, numberOfHMetrics 1 at 34.
  self.zeros(4); self.u16(800); self.u16(0xFF38); self.zeros(26); self.u16(1);
  // maxp: numGlyphs = 1.
  self.u32(0x00005000); self.u16(1);
  // hmtx: advance 600, lsb 0. loca: two short offsets. glyf: padding.
  self.u16(600); self.u16(0);
  self.zeros(4);
  self.zeros(4);
}

// Sets the offset / length field of table record `table` (font at offset 0).
fn void FontBuilder.set_offset(&self, usz table, uint v) => self.put32(12 + 16 * table + 8, v);

fn void FontBuilder.set_len(&self, usz table, uint v) => self.put32(12 + 16 * table + 12, v);

fn void FontBuilder.put32(&self, usz at, uint v)
{
  self.bytes[at] = (char)(v >> 24);
  self.bytes[at + 1] = (char)(v >> 16);
  self.bytes[at + 2] = (char)(v >> 8);
  self.bytes[at + 3] = (char)v;
}

fn char[] FontBuilder.data(&self) => self.bytes[:self.len];

fn void test_validate_sfnt_accepts_wellformed_font() @test
{
  FontBuilder f;
  f.build();
  assert(validate_sfnt(f.data()) == 0);
  StbttFontInfo info;
  assert(stbtt_init_font(&info, f.data().ptr, 0) != 0, "the synthetic font must be a real font for stbtt");
}

fn void test_validate_sfnt_rejects_garbage() @test
{
  assert(validate_sfnt({}) == -1, "empty file");
  char[] text = (char[])"The quick brown fox jumps over the lazy dog. Not a font at all.";
  assert(validate_sfnt(text) == -1, "text file");

  FontBuilder f;
  f.build();
  // Truncation anywhere inside the directory or the tables.
  foreach (cut : (usz[]){ 5, 11, 12, 40, 123, 150, f.len - 1 })
  {
    assert(validate_sfnt(f.bytes[:cut]) == -1, "truncated font");
  }

  f.build();
  f.bytes[3] = 7; // unknown sfnt version
  assert(validate_sfnt(f.data()) == -1);

  f.build();
  f.bytes[5] = 200; // numTables larger than the file holds
  assert(validate_sfnt(f.data()) == -1);

  f.build();
  f.bytes[5] = 0; // no tables at all
  assert(validate_sfnt(f.data()) == -1);
}

fn void test_validate_sfnt_rejects_tables_outside_file() @test
{
  FontBuilder f;
  f.build();
  f.set_offset(TF_HMTX, 0x7FFFFFF0);
  assert(validate_sfnt(f.data()) == -1, "offset past EOF");

  f.build();
  f.set_len(TF_GLYF, 0xFFFFFFFF);
  assert(validate_sfnt(f.data()) == -1, "length overflows past EOF");

  f.build();
  f.set_offset(TF_CMAP, (uint)f.len - 4);
  assert(validate_sfnt(f.data()) == -1, "offset + length past EOF");
}

fn void test_validate_sfnt_rejects_missing_or_short_tables() @test
{
  FontBuilder f;
  f.build();
  f.bytes[12 + 16 * TF_LOCA] = 'x'; // loca renamed: glyf without loca
  assert(validate_sfnt(f.data()) == -1);

  f.build();
  f.bytes[12 + 16 * TF_CMAP] = 'x'; // no cmap
  assert(validate_sfnt(f.data()) == -1);

  f.build();
  f.bytes[12 + 16 * TF_GLYF] = 'x'; // neither glyf nor CFF
  assert(validate_sfnt(f.data()) == -1);

  f.build();
  f.set_len(TF_HEAD, 20); // head too short for indexToLocFormat
  assert(validate_sfnt(f.data()) == -1);

  f.build();
  f.set_len(TF_HMTX, 2); // fewer metrics than hhea promises
  assert(validate_sfnt(f.data()) == -1);

  f.build();
  f.set_len(TF_LOCA, 2); // loca shorter than numGlyphs + 1 entries
  assert(validate_sfnt(f.data()) == -1);

  f.build();
  usz glyf_at = (usz)(12 + 16 * TF_TABLES + 126);
  usz loca_at = (usz)(12 + 16 * TF_TABLES + 122);
  f.bytes[loca_at + 3] = 100; // glyph 1 would start past the end of glyf
  f.bytes[glyf_at] = 0;
  assert(validate_sfnt(f.data()) == -1, "loca entry beyond glyf");

  f.build();
  usz cmap_sub = (usz)(12 + 16 * TF_TABLES + 4 + 4);
  f.bytes[cmap_sub + 3] = 100; // cmap subtable offset past the table
  assert(validate_sfnt(f.data()) == -1);
}

fn void test_validate_sfnt_collection_uses_first_font() @test
{
  FontBuilder f;
  f.build(16);
  // 'ttcf' header: version 1.0, numFonts = 1, offset of font 0 = 16.
  f.put32(0, 0x74746366);
  f.put32(4, 0x00010000);
  f.put32(8, 1);
  f.put32(12, 16);
  assert(validate_sfnt(f.data()) == 16);
  assert(validate_sfnt(f.bytes[:20]) == -1, "truncated collection");

  f.put32(12, (uint)f.len - 8); // font header would not fit
  assert(validate_sfnt(f.data()) == -1);
  f.put32(12, 16);
  f.put32(8, 0); // numFonts = 0
  assert(validate_sfnt(f.data()) == -1);
}

fn void write_font_file(String path, char[] data)
{
  if (catch err = file::save(path, data)) unreachable("cannot write test font");
}

fn void test_ui_set_font_rejects_invalid_files() @test
{
  long buf;
  long view = open_test_view("abc\n", &buf);
  defer close_test_view(buf);

  String good = "build/font_test_good.ttf";
  String empty = "build/font_test_empty.ttf";
  String garbage = "build/font_test_garbage.ttf";
  String truncated = "build/font_test_truncated.ttf";
  String past_eof = "build/font_test_past_eof.ttf";
  defer { foreach (p : (String[]){ good, empty, garbage, truncated, past_eof }) (void)file::delete(p); }

  FontBuilder f;
  f.build();
  write_font_file(good, f.data());
  write_font_file(empty, {});
  write_font_file(garbage, (char[])"hello, I am a text file and not a font");
  write_font_file(truncated, f.bytes[:100]);
  f.set_offset(TF_GLYF, 0x10000);
  write_font_file(past_eof, f.data());

  assert(cub_ui_set_font(good.ptr, good.len, 18.0f) == CUB_OK);
  assert(g_ui.r.has_font && g_ui.cfg.font_px == 18.0f);
  char* kept = g_ui.r.font.ttf_data.ptr;

  foreach (bad : (String[]){ empty, garbage, truncated, past_eof })
  {
    assert(cub_ui_set_font(bad.ptr, bad.len, 22.0f) == CUB_E_FONT, "invalid font must be rejected");
    assert(g_ui.r.has_font && g_ui.r.font.ttf_data.ptr == kept, "the previous font stays loaded");
    assert(g_ui.cfg.font_px == 18.0f, "size is not applied on failure");
  }

  set_view(view, buf, 0);
  ui_draw(null);
  assert(pixel_at(T_TEXT_X + 200, T_TEXT_Y + 100) == T_BG);
}
