module cub;
import std;

// Unicode grapheme clusters and display width (UAX #29, Unicode 17.0).
//
// Properties come from the generated tables in unicode_tables.c3. ASCII (below
// 0x80) is answered by gb_ascii_props and the cluster fast paths without touching
// those tables.
//
// A cluster's display width is the sum of its codepoints' widths, except that
// characters which join the cluster's base without taking a cell of their own
// (combining marks, ZWJ, skin-tone modifiers, variation selectors) add 0, Hangul
// vowel and trailing jamo add 0 after their leading composition, the second
// regional indicator of a flag pair adds 0, and an Extended_Pictographic after a
// ZWJ (an emoji ZWJ sequence) adds 0. Thus a flag is 2 cells and a ZWJ emoji
// sequence is its first glyph's 2 cells.

fn ushort gb_class(ushort p) @inline => p & 0x0F;
fn ushort gb_incb(ushort p) @inline => (p >> GB_INCB_SHIFT) & 3;
fn int gb_width(ushort p) @inline => (int)((p >> GB_WIDTH_SHIFT) & 3);
fn bool gb_ext_pict(ushort p) @inline => (p & GB_EXT_PICT) != 0;

// Properties of an ASCII codepoint: C0 controls and DEL are drawn as "^X" (2 cells),
// CR and LF have no width, everything else is one cell.
fn ushort gb_ascii_props(uint cp) @inline
{
  if (cp == '\r') return GB_CR;
  if (cp == '\n') return GB_LF;
  if (cp < 0x20 || cp == 0x7F) return GB_CONTROL | (2 << GB_WIDTH_SHIFT);
  return GB_OTHER | (1 << GB_WIDTH_SHIFT);
}

// Packed properties of cp. ASCII never touches the tables.
fn ushort gb_props(uint cp)
{
  if (cp < 0x80) return gb_ascii_props(cp);
  if (cp > MAX_CODEPOINT) cp = MAX_CODEPOINT;
  sz lo = 0;
  sz hi = UNICODE_RANGE_COUNT;
  while (lo < hi)
  {
    sz mid = lo + (hi - lo) / 2;
    if (UNICODE_STARTS[mid] <= cp)
    {
      lo = mid + 1;
    }
    else
    {
      hi = mid;
    }
  }
  if (lo == 0) return GB_OTHER | (1 << GB_WIDTH_SHIFT);
  return UNICODE_PROPS[lo - 1];
}

// UAX #29 break state after the previous codepoint; evaluates GB3..GB13 for the next.
struct GraphemeState
{
  ushort prev;    // properties of the previous codepoint
  bool has_prev;
  bool ri_odd;    // odd number of Regional_Indicators ending at the previous codepoint
  char ext;      // 0 none, 1 ExtPict Extend*, 2 ExtPict Extend* ZWJ
  char incb;     // 0 none, 1 Consonant Extend*, 2 Consonant ... Linker Extend*
}

fn void GraphemeState.start(&self) @inline
{
  *self = {};
}

// True when a cluster boundary falls before a codepoint with properties `cur`.
fn bool GraphemeState.breaks_before(&self, ushort cur) @inline
{
  if (!self.has_prev) return true;
  ushort a = self.prev;
  ushort ca = gb_class(a);
  ushort cb = gb_class(cur);
  if (ca == GB_CR && cb == GB_LF) return false; // GB3
  if (ca == GB_CONTROL || ca == GB_CR || ca == GB_LF) return true; // GB4
  if (cb == GB_CONTROL || cb == GB_CR || cb == GB_LF) return true; // GB5
  if (ca == GB_L && (cb == GB_L || cb == GB_V || cb == GB_LV || cb == GB_LVT)) return false; // GB6
  if ((ca == GB_LV || ca == GB_V) && (cb == GB_V || cb == GB_T)) return false; // GB7
  if ((ca == GB_LVT || ca == GB_T) && cb == GB_T) return false; // GB8
  if (cb == GB_EXTEND || cb == GB_ZWJ) return false; // GB9
  if (cb == GB_SPACING_MARK) return false; // GB9a
  if (ca == GB_PREPEND) return false; // GB9b
  if (self.incb == 2 && gb_incb(cur) == GB_INCB_CONSONANT) return false; // GB9c
  if (self.ext == 2 && gb_ext_pict(cur)) return false; // GB11
  if (ca == GB_RI && cb == GB_RI && self.ri_odd) return false; // GB12, GB13
  return true;
}

// Advances the state over a codepoint with properties `cur` (after any boundary).
fn void GraphemeState.consume(&self, ushort cur) @inline
{
  ushort c = gb_class(cur);
  if (c == GB_RI)
  {
    self.ri_odd = !self.ri_odd;
  }
  else
  {
    self.ri_odd = false;
  }

  if (gb_ext_pict(cur))
  {
    self.ext = 1;
  }
  else if (self.ext == 1 && c == GB_EXTEND)
  {
    self.ext = 1;
  }
  else if (self.ext == 1 && c == GB_ZWJ)
  {
    self.ext = 2;
  }
  else
  {
    self.ext = 0;
  }

  ushort ic = gb_incb(cur);
  if (ic == GB_INCB_CONSONANT)
  {
    self.incb = 1;
  }
  else if (ic == GB_INCB_LINKER)
  {
    self.incb = (self.incb == 1 || self.incb == 2) ? 2 : 0;
  }
  else if (ic == GB_INCB_EXTEND)
  {
    if (self.incb != 1 && self.incb != 2) self.incb = 0;
  }
  else
  {
    self.incb = 0;
  }

  self.prev = cur;
  self.has_prev = true;
}

// Display cells added by a codepoint `cur` that continues a cluster whose previous
// codepoint has properties `prev`, with break state `*st` taken before consuming cur.
fn int cluster_join_cells(ushort prev, ushort cur, char ext_before) @inline
{
  int w = gb_width(cur);
  if (w == 0) return 0;
  ushort pc = gb_class(prev);
  ushort cc = gb_class(cur);
  if (pc == GB_ZWJ && gb_ext_pict(cur) && ext_before == 2) return 0; // GB11 emoji ZWJ sequence
  if (cc == GB_RI && pc == GB_RI) return 0; // flag pair
  if (cc == GB_V && (pc == GB_L || pc == GB_LV || pc == GB_V)) return 0; // Hangul syllable
  if (cc == GB_T && (pc == GB_LV || pc == GB_LVT || pc == GB_V || pc == GB_T)) return 0;
  return w;
}

// One grapheme cluster: bytes [start, start + len), its first codepoint and cells
// (tabs count 0 here; the caller expands them to the next tab stop).
struct Cluster
{
  sz start;
  sz len;
  uint cp;
  ushort props;
  int cells;
  bool single_cp;
}

// Iterates grapheme clusters of a TextBuf from a byte position. The ASCII fast path
// never evaluates the break rules or looks at the tables.
struct ClusterIter
{
  CharIter chars;
  bool has_pending;
  uint pend_cp;
  sz pend_start;
  sz pend_len;
}

fn ClusterIter TextBuf.clusters_from(&self, sz byte_pos)
{
  return { .chars = self.chars_from(byte_pos) };
}

fn bool ClusterIter.take(&self, uint* cp, sz* start, sz* len)
{
  if (self.has_pending)
  {
    *cp = self.pend_cp;
    *start = self.pend_start;
    *len = self.pend_len;
    self.has_pending = false;
    return true;
  }
  return self.chars.next(cp, start, len);
}

fn bool ClusterIter.peek(&self, uint* cp, sz* start, sz* len)
{
  if (!self.has_pending)
  {
    if (!self.chars.next(&self.pend_cp, &self.pend_start, &self.pend_len)) return false;
    self.has_pending = true;
  }
  *cp = self.pend_cp;
  *start = self.pend_start;
  *len = self.pend_len;
  return true;
}

fn bool ClusterIter.scan_tail(&self, sz start, sz first_end, sz end, uint first_cp, ushort first_props, int cells, GraphemeState gs, Cluster* out)
{
  uint cp;
  sz st;
  sz ln;
  while (self.peek(&cp, &st, &ln))
  {
    ushort p2 = gb_props(cp);
    if (gs.breaks_before(p2)) break;
    cells += cluster_join_cells(gs.prev, p2, gs.ext);
    (void)self.take(&cp, &st, &ln);
    gs.consume(p2);
    end = st + ln;
  }
  *out = { .start = start, .len = end - start, .cp = first_cp, .props = first_props, .cells = cells, .single_cp = end == first_end };
  return true;
}

// Next cluster: codepoint (of its first character), start, byte length and cells.
fn bool ClusterIter.next(&self, Cluster* out)
{
  uint cp;
  sz start;
  sz len;
  if (!self.take(&cp, &start, &len)) return false;

  if (cp < 0x80)
  {
    if (cp == '\r')
    {
      uint c2;
      sz s2;
      sz n2;
      if (self.peek(&c2, &s2, &n2) && c2 == '\n')
      {
        (void)self.take(&c2, &s2, &n2);
        *out = { .start = start, .len = s2 + n2 - start, .cp = cp, .props = GB_CR, .cells = 0, .single_cp = false };
        return true;
      }
      *out = { .start = start, .len = len, .cp = cp, .props = GB_CR, .cells = 0, .single_cp = true };
      return true;
    }
    ushort p = gb_ascii_props(cp);
    if (cp < 0x20 || cp == 0x7F)
    {
      *out = { .start = start, .len = len, .cp = cp, .props = p, .cells = gb_width(p), .single_cp = true };
      return true;
    }
    // Fast path: another printable ASCII byte already in the chunk means this
    // character is a whole cluster; no peek, no pushback, no break state.
    if (self.chars.back_len == 0 && self.chars.idx < self.chars.chunk.len)
    {
      uint nb = (uint)self.chars.chunk[self.chars.idx] & 0xFF;
      if (nb >= 0x20 && nb <= 0x7E)
      {
        *out = { .start = start, .len = len, .cp = cp, .props = p, .cells = 1, .single_cp = true };
        return true;
      }
    }
    // Printable ASCII is its own cluster unless combining marks follow it.
    uint c2;
    sz s2;
    sz n2;
    if (!self.peek(&c2, &s2, &n2) || c2 < 0x80)
    {
      *out = { .start = start, .len = len, .cp = cp, .props = p, .cells = 1, .single_cp = true };
      return true;
    }
    GraphemeState gs = {};
    gs.consume(p);
    return self.scan_tail(start, start + len, start + len, cp, p, 1, gs, out);
  }

  ushort p = gb_props(cp);
  GraphemeState gs = {};
  gs.consume(p);
  return self.scan_tail(start, start + len, start + len, cp, p, gb_width(p), gs, out);
}

// Cluster iterator over a plain byte slice (strings for measure/draw/width).
fn bool next_cluster_slice(char[] s, sz* i, uint* cp_out, int* cells_out, bool* single_out)
{
  sz at = *i;
  if (at >= s.len) return false;
  sz used;
  uint cp = utf8_unit(s[at..], &used);
  sz first_end = at + used;
  sz end = first_end;

  if (cp < 0x80)
  {
    if (cp == '\r' && end < s.len && s[end] == '\n')
    {
      *i = end + 1;
      *cp_out = cp;
      *cells_out = 0;
      *single_out = false;
      return true;
    }
    ushort p = gb_ascii_props(cp);
    *cp_out = cp;
    *cells_out = cp == '\r' || cp == '\n' ? 0 : gb_width(p);
    if (cp >= 0x20 && cp != 0x7F && end < s.len && (s[end] & 0x80) != 0)
    {
      GraphemeState gs = {};
      gs.consume(p);
      int cells = 1;
      while (end < s.len)
      {
        sz u2;
        uint c2 = utf8_unit(s[end..], &u2);
        ushort p2 = gb_props(c2);
        if (gs.breaks_before(p2)) break;
        cells += cluster_join_cells(gs.prev, p2, gs.ext);
        gs.consume(p2);
        end += u2;
      }
      *i = end;
      *cells_out = cells;
      *single_out = end == first_end;
      return true;
    }
    *i = end;
    if (cp == '\r') *cells_out = 0;
    *single_out = true;
    return true;
  }

  ushort p = gb_props(cp);
  GraphemeState gs = {};
  gs.consume(p);
  int cells = gb_width(p);
  while (end < s.len)
  {
    sz u2;
    uint c2 = utf8_unit(s[end..], &u2);
    ushort p2 = gb_props(c2);
    if (gs.breaks_before(p2)) break;
    cells += cluster_join_cells(gs.prev, p2, gs.ext);
    gs.consume(p2);
    end += u2;
  }
  *i = end;
  *cp_out = cp;
  *cells_out = cells;
  *single_out = end == first_end;
  return true;
}

// True when the unit starting at s[pos] is complete inside s. A lead byte whose
// announced bytes run past the end of s may continue in the next chunk and join
// the following codepoint, so its cluster cannot be trusted from this slice.
fn bool slice_has_codepoint(char[] s, sz pos) @inline
{
  if (pos >= s.len) return false;
  sz n = utf8_seq_len(s[pos]);
  return n == 1 || pos + n <= s.len;
}

// Display columns of s when it starts at column 0 (tabs advance to the next multiple
// of tab_width, which is 1 when <= 0).
fn sz text_width_slice(char[] s, sz tab_width)
{
  sz tw = tab_width > 0 ? tab_width : 1;
  sz col = 0;
  sz i = 0;
  while (i < s.len)
  {
    uint cp;
    int cells;
    bool single;
    next_cluster_slice(s, &i, &cp, &cells, &single);
    if (cp == '\t')
    {
      col += tw - col % tw;
    }
    else
    {
      col += (sz)cells;
    }
  }
  return col;
}

// Byte length of the longest prefix of s that fits in `cols` columns.
fn sz text_fit_slice(char[] s, sz cols, sz tab_width)
{
  sz tw = tab_width > 0 ? tab_width : 1;
  sz col = 0;
  sz i = 0;
  sz fit = 0;
  while (i < s.len)
  {
    sz start = i;
    uint cp;
    int cells;
    bool single;
    next_cluster_slice(s, &i, &cp, &cells, &single);
    sz w = cp == '\t' ? tw - col % tw : (sz)cells;
    if (col + w > cols)
    {
      i = start;
      break;
    }
    col += w;
    fit = i;
  }
  return fit;
}

// Number of grapheme clusters in s.
fn sz text_clusters_slice(char[] s)
{
  sz n = 0;
  sz i = 0;
  while (i < s.len)
  {
    uint cp;
    int cells;
    bool single;
    next_cluster_slice(s, &i, &cp, &cells, &single);
    n += 1;
  }
  return n;
}
