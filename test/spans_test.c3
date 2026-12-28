module cub;
import std;

fn void sp_face(int id, uint flags, uint fg = 0, uint bg = 0, uint ul = 0)
{
  g_faces[id] = { .set = true, .fg = fg, .bg = bg, .ul_color = ul, .flags = flags };
}

fn bool rgb_is(char[3] c, uint v) => c[0] == (char)(v >> 16) && c[1] == (char)(v >> 8) && c[2] == (char)v;

fn void test_spans_validation() @test
{
  faces_reset();
  SpanSet set;
  defer set.free();
  CubSpan[2] ok = { { 0, 5, 1, 0 }, { 2, 8, 2, 0 } };
  assert(set.set(&ok, 2) == CUB_OK);
  assert(set.spans.len == 2);
  assert(set.set(null, 1) == CUB_E_INVALID);
  assert(set.set(&ok, -1) == CUB_E_INVALID);
  CubSpan[1] neg = { { -1, 5, 1, 0 } };
  assert(set.set(&neg, 1) == CUB_E_RANGE);
  CubSpan[1] rev = { { 5, 4, 1, 0 } };
  assert(set.set(&rev, 1) == CUB_E_RANGE);
  CubSpan[1] badf = { { 0, 4, 256, 0 } };
  assert(set.set(&badf, 1) == CUB_E_INVALID);
  badf[0].face = -1;
  assert(set.set(&badf, 1) == CUB_E_INVALID);
  CubSpan[33] many;
  for (int i = 0; i < 33; i++) many[i] = { i, 100, 1, 0 };
  assert(set.set(&many, 32) == CUB_OK);
  assert(set.spans.len == 32);
  assert(set.set(&many, 33) == CUB_E_INVALID);
  assert(set.spans.len == 32);
  // 33 spans but never more than 32 at one byte.
  many[32] = { 100, 200, 1, 0 };
  assert(set.set(&many, 33) == CUB_OK);
  assert(set.set(null, 0) == CUB_OK);
  assert(set.is_empty());
}

fn void test_spans_dropped() @test
{
  faces_reset();
  SpanSet set;
  defer set.free();
  CubSpan[3] s = { { 3, 3, 1, 0 }, { 0, 9, 0, 0 }, { 4, 6, 2, 0 } };
  assert(set.set(&s, 3) == CUB_OK);
  assert(set.spans.len == 1);
  assert(set.spans[0].order == 2);
  assert(set.set(&s, 2) == CUB_OK);
  assert(set.is_empty());
}

fn void test_spans_composition() @test
{
  faces_reset();
  sp_face(1, CUB_FACE_HAS_FG, 0x112233);
  sp_face(2, CUB_FACE_HAS_BG | CUB_FACE_EXTEND, 0, 0x445566);
  sp_face(3, CUB_FACE_HAS_FG | CUB_FACE_INVERSE | CUB_FACE_UNDERLINE, 0xaabbcc);
  sp_face(4, CUB_FACE_WAVY | CUB_FACE_HAS_UL_COLOR | CUB_FACE_HAS_BG, 0, 0x010203, 0x0a0b0c);
  // face 9 never set
  SpanSet set;
  defer set.free();
  CubSpan[5] s = {
    { 0, 10, 1, 0 },
    { 0, 10, 2, 5 },
    { 2, 4, 3, 1 },
    { 3, 6, 4, 1 },
    { 0, 10, 9, 50 },
  };
  assert(set.set(&s, 5) == CUB_OK);
  SpanCursor c;
  c.init(&set, 0);
  Composed* r = c.at(0);
  assert(r.has_fg && rgb_is(r.fg, 0x112233));
  assert(r.has_bg && rgb_is(r.bg, 0x445566) && r.bg_extend && r.bg_priority == 5);
  assert(!r.inverse && r.underline == UlStyle.NONE);
  r = c.at(2);
  assert(rgb_is(r.fg, 0xaabbcc) && r.inverse && r.underline == UlStyle.LINE && !r.has_ul_color);
  assert(rgb_is(r.bg, 0x445566));
  r = c.at(3); // span 3 (order 3) beats span 2 (order 2) at equal priority for underline
  assert(r.underline == UlStyle.WAVY && r.has_ul_color && rgb_is(r.ul_color, 0x0a0b0c));
  assert(rgb_is(r.fg, 0xaabbcc) && r.inverse);
  assert(rgb_is(r.bg, 0x445566) && r.bg_priority == 5); // priority 5 beats 1
  r = c.at(4); // span 2 ended exactly here
  assert(!r.inverse && rgb_is(r.fg, 0x112233) && r.underline == UlStyle.WAVY);
  r = c.at(6);
  assert(r.underline == UlStyle.NONE && !r.has_ul_color);
  r = c.at(10);
  assert(!r.has_fg && !r.has_bg);
  // equal priority, later order wins
  CubSpan[2] eq = { { 0, 5, 3, 0 }, { 0, 5, 1, 0 } };
  assert(set.set(&eq, 2) == CUB_OK);
  c.init(&set, 0);
  assert(rgb_is(c.at(1).fg, 0x112233));
  // bg priority / extend come from the winning bg span
  CubSpan[2] bgs = { { 0, 5, 4, 7 }, { 0, 5, 2, 3 } };
  assert(set.set(&bgs, 2) == CUB_OK);
  c.init(&set, 0);
  r = c.at(0);
  assert(r.bg_priority == 7 && !r.bg_extend && rgb_is(r.bg, 0x010203));
}

fn void test_spans_boundaries() @test
{
  faces_reset();
  sp_face(1, CUB_FACE_HAS_FG, 0x000001);
  sp_face(2, CUB_FACE_HAS_FG, 0x000002);
  sp_face(3, CUB_FACE_HAS_FG, 0x000003);
  SpanSet set;
  defer set.free();
  CubSpan[4] s = { { 0, 5, 1, 0 }, { 5, 8, 2, 0 }, { 10, 12, 3, 0 }, { 14, 100, 1, 0 } };
  assert(set.set(&s, 4) == CUB_OK);
  SpanCursor c;
  c.init(&set, 0);
  assert(rgb_is(c.at(4).fg, 1));
  assert(rgb_is(c.at(5).fg, 2)); // adjacent: end == next start
  assert(!c.at(8).has_fg);
  assert(rgb_is(c.at(10).fg, 3));
  assert(rgb_is(c.at(50).fg, 1)); // jump over the gap at 12..14
  c.init(&set, 50); // middle of a long span
  assert(rgb_is(c.at(50).fg, 1));
  assert(!c.at(100).has_fg);
  c.init(&set, 6);
  assert(rgb_is(c.at(6).fg, 2));
  assert(rgb_is(c.at(11).fg, 3)); // forward jump over several boundaries
}

fn Composed sp_brute(SpanSet* set, long pos)
{
  Composed c;
  Span* bf; Span* bb; Span* bu;
  foreach (&s : set.spans)
  {
    if (s.start > pos || s.end <= pos) continue;
    Face* f = face_get(s.face);
    if (!f) continue;
    if (f.flags & CUB_FACE_INVERSE) c.inverse = true;
    if ((f.flags & CUB_FACE_HAS_FG) && (!bf || bf.priority < s.priority || (bf.priority == s.priority && bf.order < s.order))) bf = s;
    if ((f.flags & CUB_FACE_HAS_BG) && (!bb || bb.priority < s.priority || (bb.priority == s.priority && bb.order < s.order))) bb = s;
    if ((f.flags & (CUB_FACE_UNDERLINE | CUB_FACE_WAVY)) && (!bu || bu.priority < s.priority || (bu.priority == s.priority && bu.order < s.order))) bu = s;
  }
  if (bf)
  {
    c.has_fg = true;
    uint v = g_faces[bf.face].fg;
    c.fg = { (char)(v >> 16), (char)(v >> 8), (char)v };
  }
  if (bb)
  {
    Face* f = &g_faces[bb.face];
    c.has_bg = true;
    c.bg_priority = bb.priority;
    c.bg_extend = (f.flags & CUB_FACE_EXTEND) != 0;
    c.bg = { (char)(f.bg >> 16), (char)(f.bg >> 8), (char)f.bg };
  }
  if (bu)
  {
    Face* f = &g_faces[bu.face];
    c.underline = (f.flags & CUB_FACE_WAVY) ? UlStyle.WAVY : UlStyle.LINE;
    if (f.flags & CUB_FACE_HAS_UL_COLOR)
    {
      c.has_ul_color = true;
      c.ul_color = { (char)(f.ul_color >> 16), (char)(f.ul_color >> 8), (char)f.ul_color };
    }
  }
  return c;
}

fn bool sp_same(Composed* a, Composed* b)
{
  return a.has_fg == b.has_fg && a.has_bg == b.has_bg && a.bg_extend == b.bg_extend
    && a.has_ul_color == b.has_ul_color && a.inverse == b.inverse && a.underline == b.underline
    && a.bg_priority == b.bg_priority && a.fg == b.fg && a.bg == b.bg && a.ul_color == b.ul_color;
}

fn void test_spans_random() @test
{
  faces_reset();
  uint seed = 12345;
  for (int i = 1; i < 12; i++)
  {
    seed = seed * 1103515245 + 12345;
    sp_face(i, (seed >> 8) & 0x7f, seed * 3, seed * 7, seed * 11);
  }
  SpanSet set;
  defer set.free();
  CubSpan[120] s;
  for (int i = 0; i < 120; i++)
  {
    seed = seed * 1103515245 + 12345;
    long st = (long)((seed >> 4) % 2000);
    seed = seed * 1103515245 + 12345;
    long len = (long)((seed >> 4) % 60);
    s[i] = { st, st + len, (int)((seed >> 12) % 14), (int)((seed >> 20) % 4) };
  }
  assert(set.set(&s, 120) == CUB_OK);
  for (int round = 0; round < 4; round++)
  {
    SpanCursor c;
    long pos = (long)round * 37;
    c.init(&set, pos);
    for (int k = 0; k < 250; k++)
    {
      Composed want = sp_brute(&set, pos);
      Composed* got = c.at(pos);
      assert(sp_same(&want, got), "pos %d", pos);
      seed = seed * 1103515245 + 12345;
      pos += (long)((seed >> 8) % 12);
    }
  }
}

fn void test_spans_pill() @test
{
  faces_reset();
  sp_face(1, CUB_FACE_HAS_FG | CUB_FACE_HAS_BG | CUB_FACE_PILL | CUB_FACE_BOLD, 0x111111, 0x98c379, 0);
  SpanSet set;
  defer set.free();
  CubSpan[1] s = { { 10, 16, 1, 0 } };
  assert(set.set(&s, 1) == CUB_OK);
  SpanCursor c;
  c.init(&set, 0);
  assert(!c.at(9).bg_pill);
  Composed* inside = c.at(10);
  assert(inside.has_bg && inside.bg_pill && inside.bg_start == 10 && inside.bg_end == 16);
  Composed* mid = c.at(13);
  assert(mid.has_bg && mid.bg_pill && mid.bg_start == 10 && mid.bg_end == 16);
  assert(!c.at(16).bg_pill);
}
