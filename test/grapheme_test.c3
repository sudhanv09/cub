module cub;
import std;

// Grapheme cluster (UAX #29) stepping, display width, column conversion, wrapping
// and random-edit oracle tests for 0.4.8.

fn uint parse_hex_token(String tok)
{
  uint v = 0;
  foreach (c : tok)
  {
    v = v * 16 + (uint)(c <= '9' ? c - '0' : (c | 32) - 'a' + 10);
  }
  return v;
}

fn bool is_break_token(String tok)
{
  return tok.len == 2 && ((uint)tok[0] & 0xFF) == 0xC3 && ((uint)tok[1] & 0xFF) == 0xB7; // U+00F7 ÷
}

fn bool is_no_break_token(String tok)
{
  return tok.len == 2 && ((uint)tok[0] & 0xFF) == 0xC3 && ((uint)tok[1] & 0xFF) == 0x97; // U+00D7 ×
}

// Walks one line of GraphemeBreakTest.txt and checks every boundary against
// next_char_boundary, prev_char_boundary, cluster_start and ClusterIter, from
// every byte position.
fn void check_grapheme_case(TextBuf* text, char[] bytes, sz[] bounds, sz nb, int line_no)
{
  text.load_bytes(bytes);
  sz len = bytes.len;
  assert(nb >= 2 && bounds[0] == 0 && bounds[nb - 1] == len);

  // Forward steps at boundaries agree.
  sz p = 0;
  sz bi = 1;
  while (p < len)
  {
    p = text.next_char_boundary(p);
    assert(bi < nb && bounds[bi] == p, "line %d: forward boundary %d got %d want %d", line_no, bi, p, bounds[bi]);
    bi += 1;
  }
  assert(bi == nb, "line %d: forward count", line_no);

  // Backward steps agree.
  p = len;
  sz bj = nb - 2;
  while (p > 0)
  {
    p = text.prev_char_boundary(p);
    assert(bounds[bj] == p, "line %d: backward boundary %d got %d want %d", line_no, bj, p, bounds[bj]);
    if (bj == 0) break;
    bj -= 1;
  }
  assert(bj == 0 && p == 0, "line %d: backward count", line_no);

  // ClusterIter lists the same clusters.
  ClusterIter ci = text.clusters_from(0);
  Cluster cl;
  sz idx = 0;
  while (ci.next(&cl))
  {
    assert(idx + 1 < nb && cl.start == bounds[idx] && cl.start + cl.len == bounds[idx + 1],
      "line %d: cluster %d [%d,%d) want [%d,%d)", line_no, idx, cl.start, cl.start + cl.len, bounds[idx], bounds[idx + 1]);
    idx += 1;
  }
  assert(idx + 1 == nb, "line %d: cluster count", line_no);

  // Every byte position: next is the next boundary after it, prev the one before,
  // cluster_start the boundary at or before it.
  for (sz pos = 0; pos < len; pos++)
  {
    sz k = 0;
    while (bounds[k] <= pos) k += 1;
    assert(text.next_char_boundary(pos) == bounds[k], "line %d: next(%d) got %d want %d", line_no, pos, text.next_char_boundary(pos), bounds[k]);
    sz j = nb - 1;
    while (bounds[j] > pos) j -= 1;
    assert(text.cluster_start(pos) == bounds[j], "line %d: cluster_start(%d) got %d want %d", line_no, pos, text.cluster_start(pos), bounds[j]);
    assert(text.is_cluster_boundary(pos) == (bounds[j] == pos));
  }
  assert(text.cluster_start(len) == len);
  for (sz pos = 1; pos <= len; pos++)
  {
    sz j = nb - 1;
    while (bounds[j] >= pos) j -= 1;
    assert(text.prev_char_boundary(pos) == bounds[j], "line %d: prev(%d) got %d want %d", line_no, pos, text.prev_char_boundary(pos), bounds[j]);
  }
}

fn void test_grapheme_break_official() @test
{
  char[] data = file::load(mem, "test/data/GraphemeBreakTest.txt")!!;
  defer free(data);

  TextBuf text;
  defer text.free();

  sz cases = 0;
  sz i = 0;
  int line_no = 0;
  while (i < data.len)
  {
    line_no += 1;
    sz end = i;
    while (end < data.len && data[end] != '\n') end += 1;
    String line = (String)data[i:end - i];
    i = end < data.len ? end + 1 : end;

    // Drop a trailing comment and trim spaces and '\r'.
    sz a = 0;
    sz b = line.len;
    while (a < b && (line[a] == ' ' || line[a] == '\t' || line[a] == '\r')) a += 1;
    for (sz k = a; k < b; k++)
    {
      if (line[k] == '#')
      {
        b = k;
        break;
      }
    }
    while (b > a && (line[b - 1] == ' ' || line[b - 1] == '\t' || line[b - 1] == '\r')) b -= 1;
    line = line[a:b];
    if (line.len == 0) continue;

    char[256] bytes;
    sz nbytes = 0;
    sz[128] bounds;
    sz nb = 0;

    sz t = 0;
    while (t < line.len)
    {
      while (t < line.len && (line[t] == ' ' || line[t] == '\t')) t += 1;
      sz s = t;
      while (t < line.len && line[t] != ' ' && line[t] != '\t') t += 1;
      if (s == t) break;
      String tok = line[s:t - s];
      if (is_break_token(tok))
      {
        bounds[nb++] = nbytes;
      }
      else if (is_no_break_token(tok))
      {
        continue;
      }
      else
      {
        uint cp = parse_hex_token(tok);
        char[4] enc;
        sz n = encode_utf8(cp, &enc);
        assert(n > 0 && nbytes + n <= bytes.len);
        mem::copy(&bytes[nbytes], &enc[0], n);
        nbytes += n;
      }
    }

    check_grapheme_case(&text, bytes[:nbytes], bounds[:nb], nb, line_no);
    cases += 1;
  }
  assert(cases > 700, "expected the full official test file, got %d cases", cases);
}

fn int cluster_cells_of(TextBuf* text, String s)
{
  text.load_bytes((char[])s);
  ClusterIter ci = text.clusters_from(0);
  Cluster cl;
  int total = 0;
  while (ci.next(&cl)) total += cl.cells;
  return total;
}

fn void test_grapheme_width_and_columns() @test
{
  TextBuf text;
  defer text.free();

  // One cell per ASCII, two for CJK and emoji, zero for combining marks, ZWJ,
  // variation selectors, skin-tone modifiers, and Hangul vowel/trailing jamo;
  // two cells for a flag pair and for a ZWJ emoji sequence.
  assert(cluster_cells_of(&text, "a") == 1);
  assert(cluster_cells_of(&text, "\xE6\xB1\x89") == 2, "CJK wide");
  assert(cluster_cells_of(&text, "e\xCC\x81") == 1, "combining acute");
  assert(cluster_cells_of(&text, "\xF0\x9F\x98\x80") == 2, "emoji presentation");
  assert(cluster_cells_of(&text, "\xF0\x9F\x98\x80\xF0\x9F\x8F\xBB") == 2, "skin tone modifier");
  assert(cluster_cells_of(&text, "\xF0\x9F\x91\xA8\xE2\x80\x8D\xF0\x9F\x91\xA9\xE2\x80\x8D\xF0\x9F\x91\xA7\xE2\x80\x8D\xF0\x9F\x91\xA6") == 2, "ZWJ family");
  assert(cluster_cells_of(&text, "\xF0\x9F\x87\xBA\xF0\x9F\x87\xB8") == 2, "flag pair");
  assert(cluster_cells_of(&text, "\xF0\x9F\x87\xBA\xF0\x9F\x87\xB8\xF0\x9F\x87\xAB\xF0\x9F\x87\xB7") == 4, "two flags");
  assert(cluster_cells_of(&text, "\xE1\x84\x80\xE1\x85\xA1\xE1\x86\xA8") == 2, "decomposed Hangul");
  assert(cluster_cells_of(&text, "\xE0\xA4\x95\xE0\xA5\x8D\xE0\xA4\xB7") == 2, "Indic conjunct");

  // Line mixing ASCII, a tab, CJK, combining marks and emoji (tab_width 4).
  String line = "a\t\xE6\xB1\x89\xE5\xAD\x97 e\xCC\x81 \xF0\x9F\x98\x80 x";
  text.load_bytes((char[])line);
  // Display columns at each cluster start:
  // 0:a 1:tab 4:汉 6:字 8:space 9:e+mark 10:space 11:emoji 13:space 14:x 15:end
  sz[] starts = { 0, 1, 2, 5, 8, 9, 12, 13, 17, 18, 19 };
  sz[] cols   = { 0, 1, 4, 6, 8, 9, 10, 11, 13, 14, 15 };
  foreach (i, pos : starts)
  {
    assert(text.display_column(0, pos, 4) == cols[i], "column at %d got %d want %d", pos, text.display_column(0, pos, 4), cols[i]);
  }
  // Columns round-trip to cluster starts; a column inside a wide character or tab
  // maps to that cluster's start; beyond the line is the line end.
  assert(text.pos_at_column(0, 0, 4) == 0);
  assert(text.pos_at_column(0, 1, 4) == 1);
  assert(text.pos_at_column(0, 3, 4) == 1, "inside tab");
  assert(text.pos_at_column(0, 4, 4) == 2);
  assert(text.pos_at_column(0, 5, 4) == 2, "inside wide char");
  assert(text.pos_at_column(0, 6, 4) == 5);
  assert(text.pos_at_column(0, 7, 4) == 5, "second cell of wide char");
  assert(text.pos_at_column(0, 8, 4) == 8);
  assert(text.pos_at_column(0, 9, 4) == 9, "e + combining mark");
  assert(text.pos_at_column(0, 10, 4) == 12);
  assert(text.pos_at_column(0, 10, 4) == 12, "space after the mark");
  assert(text.pos_at_column(0, 11, 4) == 13);
  assert(text.pos_at_column(0, 12, 4) == 13, "inside emoji");
  assert(text.pos_at_column(0, 13, 4) == 17);
  assert(text.pos_at_column(0, 14, 4) == 18);
  assert(text.pos_at_column(0, 15, 4) == 19);
  assert(text.pos_at_column(0, 99, 4) == 19);
  foreach (i, pos : starts)
  {
    if (i == starts.len - 1) continue;
    assert(text.pos_at_column(0, cols[i], 4) == pos, "at_column(%d) != %d", cols[i], pos);
    assert(text.display_column(0, text.pos_at_column(0, cols[i], 4), 4) == cols[i]);
  }

  // String helpers use the same widths.
  assert(text_width_slice((char[])line, 4) == 15);
  assert(text_fit_slice((char[])line, 5, 4) == 2, "a and tab fit in 5, the wide char does not");
  assert(text_fit_slice((char[])line, 6, 4) == 5, "a, tab and one wide char");
  assert(text_fit_slice((char[])"e\xCC\x81x", 1, 4) == 3, "never splits base and mark");
  assert(text_fit_slice((char[])"\xF0\x9F\x98\x80x", 1, 4) == 0, "wide char needs two columns");
  assert(text_clusters_slice((char[])"e\xCC\x81\xF0\x9F\x87\xBA\xF0\x9F\x87\xB8x") == 3);

  // C0 controls and DEL take the two cells of "^X"; CRLF has no width.
  TextBuf ctrl;
  defer ctrl.free();
  ctrl.load_bytes((char[])"a\x01b\x7F");
  assert(ctrl.display_column(0, 4, 4) == 6, "a, ^A, b, ^?");
  assert(ctrl.display_column(0, 3, 4) == 4);
  TextBuf crlf;
  defer crlf.free();
  crlf.load_bytes((char[])"a\r\nb");
  assert(crlf.next_char_boundary(1) == 3, "CRLF is one cluster");
  assert(crlf.prev_char_boundary(3) == 1);
  assert(crlf.display_column(0, 4, 4) == 2);
}

fn void test_grapheme_mid_cluster_column() @test
{
  TextBuf text;
  defer text.free();

  // Inside a cluster, display_column is the column of the cluster start.
  text.load_bytes((char[])"e\xCC\x81x");
  assert(text.display_column(0, 0, 4) == 0);
  assert(text.display_column(0, 1, 4) == 0, "combining mark byte mid-cluster");
  assert(text.display_column(0, 2, 4) == 0);
  assert(text.display_column(0, 3, 4) == 1);
  assert(text.display_column(0, 4, 4) == 2);

  text.load_bytes((char[])"a\xCC\x81\xCC\x82b");
  assert(text.display_column(0, 1, 4) == 0);
  assert(text.display_column(0, 2, 4) == 0);
  assert(text.display_column(0, 3, 4) == 0);
  assert(text.display_column(0, 4, 4) == 0);
  assert(text.display_column(0, 5, 4) == 1);
  assert(text.display_column(0, 6, 4) == 2);

  String fam = "x\xF0\x9F\x91\xA8\xE2\x80\x8D\xF0\x9F\x91\xA9y";
  // x + man(4) + zwj(3) + woman(4) + y
  text.load_bytes((char[])fam);
  for (sz p = 1; p < 12; p++)
  {
    assert(text.display_column(0, p, 4) == 1, "family mid-cluster at %d", p);
  }
  assert(text.display_column(0, 12, 4) == 3);
  assert(text.display_column(0, 13, 4) == 4);

  String cjk = "\xE6\xB1\x89\xCC\x81x";
  text.load_bytes((char[])cjk);
  for (sz p = 1; p < cjk.len - 1; p++)
  {
    assert(text.display_column(0, p, 4) == 0, "CJK+mark mid-cluster at %d", p);
  }
  assert(text.display_column(0, cjk.len - 1, 4) == 2);
  assert(text.display_column(0, cjk.len, 4) == 3);
}

fn void test_grapheme_clusters_across_leaves() @test
{
  TextBuf text;
  defer text.free();

  // A ZWJ family starts two bytes before the 1024-byte leaf boundary.
  char[3000] bytes;
  sz n = 0;
  for (sz i = 0; i < MAX_LEAF_BYTES - 2; i++) bytes[n++] = 'a';
  String family = "\xF0\x9F\x91\xA8\xE2\x80\x8D\xF0\x9F\x91\xA9\xE2\x80\x8D\xF0\x9F\x91\xA7\xE2\x80\x8D\xF0\x9F\x91\xA6";
  foreach (c : family) bytes[n++] = c;
  bytes[n++] = 'b';
  text.load_bytes(bytes[:n]);

  sz fstart = MAX_LEAF_BYTES - 2;
  sz fend = fstart + family.len;
  assert(text.next_char_boundary(fstart) == fend, "family across leaf border: got %d want %d", text.next_char_boundary(fstart), fend);
  assert(text.prev_char_boundary(fend) == fstart);
  assert(text.prev_char_boundary(fstart + 5) == fstart, "inside cluster steps back to its start");
  assert(text.cluster_start(fstart + 12) == fstart);
  ClusterIter ci = text.clusters_from(fstart);
  Cluster cl;
  assert(ci.next(&cl) && cl.start == fstart && cl.len == family.len && cl.cells == 2);
  assert(ci.next(&cl) && cl.start == fend && cl.cp == 'b');

  // Base 'e' at 1023 and its combining mark in the next leaf.
  TextBuf comb;
  defer comb.free();
  n = 0;
  for (sz i = 0; i < MAX_LEAF_BYTES - 1; i++) bytes[n++] = 'a';
  bytes[n++] = 'e';
  bytes[n++] = 0xCC;
  bytes[n++] = 0x81;
  comb.load_bytes(bytes[:n]);
  assert(comb.next_char_boundary(MAX_LEAF_BYTES - 1) == MAX_LEAF_BYTES + 2);
  assert(comb.prev_char_boundary(MAX_LEAF_BYTES + 2) == MAX_LEAF_BYTES - 1);
  assert(comb.cluster_start(MAX_LEAF_BYTES) == MAX_LEAF_BYTES - 1);
  assert(comb.display_column(0, comb.len(), 4) == MAX_LEAF_BYTES);
}

// Places one case text at every byte offset around a leaf border and checks
// cluster stepping, display_column and pos_at_column against the contiguous
// byte slice.
fn void leaf_border_sweep_case_fn(TextBuf* text, char[] case_bytes)
{
  sz clen = case_bytes.len;
  for (sz rel = -(sz)clen - 1; rel <= 2; rel++)
  {
    sz start = MAX_LEAF_BYTES + rel;
    char[1400] all;
    sz total = 0;
    for (sz k = 0; k < start; k++) all[total++] = 'a';
    foreach (c : case_bytes) all[total++] = c;
    for (int k = 0; k < 16; k++) all[total++] = 'b';
    text.load_bytes(all[:total]);

    // Reference clusters of the contiguous bytes.
    sz[1400] rstart;
    sz[1400] rend;
    int[1400] rcells;
    int[1400] rcol;
    uint[1400] rcp;
    sz nr = 0;
    int col = 0;
    {
      sz i = 0;
      while (i < total)
      {
        sz s0 = i;
        uint cp;
        int cells;
        bool single_cp;
        next_cluster_slice(all[:total], &i, &cp, &cells, &single_cp);
        assert(nr < 1400);
        rstart[nr] = s0;
        rend[nr] = i;
        rcells[nr] = cells;
        rcol[nr] = col;
        rcp[nr] = cp;
        if (cp == '\t')
        {
          col += 4 - col % 4;
        }
        else
        {
          col += cells;
        }
        nr += 1;
      }
    }

    // Window around the case: clusters touching [start-1, start+clen+1].
    sz j0 = 0;
    while (j0 < nr && rend[j0] <= start - 1) j0 += 1;
    sz j1 = j0;
    while (j1 < nr && rstart[j1] < start + clen + 1) j1 += 1;

    for (sz j = j0; j < j1; j++)
    {
      sz cs = rstart[j];
      sz ce = rend[j];
      assert(text.cluster_start(cs) == cs, "rel %d cluster %d: start", rel, j);
      assert(text.display_column(0, cs, 4) == (sz)rcol[j], "rel %d cluster %d: column at start %d got %d want %d", rel, j, cs, text.display_column(0, cs, 4), rcol[j]);
      assert(text.next_char_boundary(cs) == ce, "rel %d cluster %d: next", rel, j);
      assert(text.prev_char_boundary(ce) == cs, "rel %d cluster %d: prev", rel, j);
      if (j > 0) assert(text.prev_char_boundary(cs) == rstart[j - 1], "rel %d cluster %d: prev before", rel, j);
      sz next_end = j + 1 < nr ? rend[j + 1] : total;
      assert(text.next_char_boundary(ce) == next_end, "rel %d cluster %d: next after", rel, j);
      assert(text.display_column(0, ce, 4) == (sz)(rcol[j] + (rcp[j] == '\t' ? 4 - rcol[j] % 4 : rcells[j])), "rel %d cluster %d: column at end", rel, j);
      for (sz p = cs + 1; p < ce; p++)
      {
        assert(text.cluster_start(p) == cs, "rel %d cluster %d: cluster_start(%d)", rel, j, p);
        assert(text.next_char_boundary(p) == ce, "rel %d cluster %d: next(%d)", rel, j, p);
        assert(text.prev_char_boundary(p) == cs, "rel %d cluster %d: prev(%d)", rel, j, p);
      }
    }

    ClusterIter iter = text.clusters_from(rstart[j0]);
    Cluster cl;
    for (sz j = j0; j < j1; j++)
    {
      assert(iter.next(&cl), "rel %d cluster %d: ClusterIter ended", rel, j);
      assert(cl.start == rstart[j] && cl.len == rend[j] - rstart[j] && cl.cells == rcells[j],
        "rel %d cluster %d: ClusterIter got %d/%d/%d want %d/%d/%d", rel, j,
        cl.start, cl.len, cl.cells, rstart[j], rend[j] - rstart[j], rcells[j]);
    }
    if (j1 < nr)
    {
      assert(iter.next(&cl) && cl.start == rstart[j1] && cl.len == rend[j1] - rstart[j1]);
    }

    // Line 0 of the buffer ends at its first '\n' (the suffix has none),
    // before a CRLF cluster.
    sz finish = total;
    for (sz q = 0; q < clen; q++)
    {
      if (case_bytes[q] == '\n')
      {
        finish = start + q;
        break;
      }
    }
    for (sz k = 0; k < nr; k++)
    {
      if (rstart[k] <= finish && finish < rend[k])
      {
        finish = rstart[k];
        break;
      }
    }

    // pos_at_column around every cluster of the window.
    for (sz j = j0; j < j1; j++)
    {
      int base_c = rcol[j];
      for (int off = -1; off <= 1; off++)
      {
        int gcol = base_c + off;
        if (gcol < 0) continue;
        int at = rcol[j0];
        sz pos = rstart[j0];
        sz expected = finish > pos ? finish : pos;
        bool found = false;
        if (gcol < rcol[j0])
        {
          expected = (sz)gcol;
          found = true;
        }
        for (sz k = j0; k < nr && !found; k++)
        {
          if (rstart[k] >= finish) break;
          if (rcp[k] == '\r' && rend[k] > finish)
          {
            expected = rstart[k];
            found = true;
            break;
          }
          if (rcp[k] == '\n' || rcp[k] == '\r') continue;
          sz end = rend[k] > finish ? finish : rend[k];
          int w = rcp[k] == '\t' ? 4 - at % 4 : rcells[k];
          if (w == 0)
          {
            if (at == gcol)
            {
              expected = rstart[k];
              found = true;
            }
            pos = end;
            continue;
          }
          if (at + w > gcol)
          {
            expected = rstart[k];
            found = true;
            break;
          }
          at += w;
          pos = end;
          if (at >= gcol)
          {
            expected = pos;
            found = true;
            break;
          }
        }
        if (!found) expected = finish > pos ? finish : pos;
        assert(text.pos_at_column(0, (sz)gcol, 4) == expected, "rel %d col %d: pos_at got %d want %d", rel, gcol, text.pos_at_column(0, (sz)gcol, 4), expected);
      }
    }
    assert(text.display_column(0, total, 4) == (sz)col);
  }
}

fn sz extract_case_bytes(String line, char[] bytes)
{
  sz nbytes = 0;
  sz t = 0;
  while (t < line.len)
  {
    while (t < line.len && (line[t] == ' ' || line[t] == '\t')) t += 1;
    sz s = t;
    while (t < line.len && line[t] != ' ' && line[t] != '\t') t += 1;
    if (s == t) break;
    String tok = line[s:t - s];
    if (!is_break_token(tok) && !is_no_break_token(tok))
    {
      uint cp = parse_hex_token(tok);
      char[4] enc;
      sz n = encode_utf8(cp, &enc);
      assert(n > 0 && nbytes + n <= bytes.len);
      mem::copy(&bytes[nbytes], &enc[0], n);
      nbytes += n;
    }
  }
  return nbytes;
}

fn String trim_test_line(String line)
{
  sz a = 0;
  sz b = line.len;
  while (a < b && (line[a] == ' ' || line[a] == '\t' || line[a] == '\r')) a += 1;
  for (sz k = a; k < b; k++)
  {
    if (line[k] == '#')
    {
      b = k;
      break;
    }
  }
  while (b > a && (line[b - 1] == ' ' || line[b - 1] == '\t' || line[b - 1] == '\r')) b -= 1;
  return line[a:b];
}

fn void test_grapheme_leaf_border_sweep() @test
{
  char[] data = file::load(mem, "test/data/GraphemeBreakTest.txt")!!;
  defer free(data);
  TextBuf text;
  defer text.free();

  sz cases = 0;
  sz i = 0;
  while (i < data.len)
  {
    sz end = i;
    while (end < data.len && data[end] != '\n') end += 1;
    String line = trim_test_line((String)data[i:end - i]);
    i = end < data.len ? end + 1 : end;
    if (line.len == 0) continue;
    char[256] bytes;
    sz n = extract_case_bytes(line, bytes[..]);
    leaf_border_sweep_case_fn(&text, bytes[:n]);
    cases += 1;
  }
  assert(cases > 700, "expected the full official test file, got %d cases", cases);

  // Long clusters bigger than any codepoint: ZWJ chain, combining-mark run,
  // flag run, Hangul jamo run and an Indic conjunct run.
  {
    char[256] z;
    sz n = 0;
    String man = "\xF0\x9F\x91\xA8";
    String zwj_woman = "\xE2\x80\x8D\xF0\x9F\x91\xA9";
    foreach (c : man) z[n++] = c;
    for (int k = 0; k < 15; k++) foreach (c : zwj_woman) z[n++] = c;
    leaf_border_sweep_case_fn(&text, z[:n]);
  }
  {
    char[256] m;
    sz n = 0;
    m[n++] = 'e';
    for (int k = 0; k < 40; k++)
    {
      m[n++] = (char)0xCC;
      m[n++] = (char)0x81;
    }
    leaf_border_sweep_case_fn(&text, m[:n]);
  }
  {
    char[256] f;
    sz n = 0;
    String ru = "\xF0\x9F\x87\xBA";
    String us = "\xF0\x9F\x87\xB8";
    for (int k = 0; k < 6; k++)
    {
      foreach (c : ru) f[n++] = c;
      foreach (c : us) f[n++] = c;
    }
    leaf_border_sweep_case_fn(&text, f[:n]);
  }
  {
    char[256] h;
    sz n = 0;
    String l = "\xE1\x84\x80";
    String v = "\xE1\x85\xA1";
    foreach (c : l) h[n++] = c;
    for (int k = 0; k < 20; k++) foreach (c : v) h[n++] = c;
    leaf_border_sweep_case_fn(&text, h[:n]);
  }
  {
    char[256] ind;
    sz n = 0;
    String ka = "\xE0\xA4\x95";
    String virama = "\xE0\xA5\x8D";
    foreach (c : ka) ind[n++] = c;
    for (int k = 0; k < 10; k++)
    {
      foreach (c : virama) ind[n++] = c;
      foreach (c : ka) ind[n++] = c;
    }
    leaf_border_sweep_case_fn(&text, ind[:n]);
  }
}

fn void test_grapheme_wrap_wide_and_positions() @test
{
  Renderer r = { .headless = true, .line_spacing = 0 };
  r.ensure_glyph_cache(16.0f);
  UiConfig cfg = default_ui_config();
  cfg.font_px = 16.0f;
  cfg.tab_width = 4;
  assert(r.cell_adv_px == HEADLESS_CHAR_W);

  // "a汉字 e\u0301b": cells a=1, 汉字=2 each, e+mark=1, b=1; 10px cells.
  TextBuf text;
  defer text.free();
  String s = "a\xE6\xB1\x89\xE5\xAD\x97 e\xCC\x81b";
  text.load_bytes((char[])s);
  sz len = text.len();

  // wrap_w 25px = 2.5 cells: never splits the second wide char or the e+mark cluster.
  sz row0 = r.wrap_row_end(&text, 0, len, 25, &cfg);
  assert(row0 == 1, "row ends before the wide char that overflows: %d", row0);
  sz row1 = r.wrap_row_end(&text, row0, len, 25, &cfg);
  assert(row1 == 4, "one wide char per row: %d", row1);
  sz row2 = r.wrap_row_end(&text, row1, len, 25, &cfg);
  assert(row2 == 8, "wide char then overflowing space: %d", row2);
  assert(r.wrap_row_end(&text, row2, len, 25, &cfg) == len);
  sz[] ends = { row0, row1, row2, len };
  foreach (end : ends)
  {
    assert(text.is_cluster_boundary(end), "row boundary %d splits a cluster", end);
  }

  // A wide char or combining cluster alone on a row is still emitted whole even
  // when it is wider than wrap_w.
  assert(r.wrap_row_end(&text, 1, len, 5, &cfg) == 4, "wide char alone advances whole");
  assert(r.wrap_row_end(&text, 8, len, 5, &cfg) == 11, "combining cluster alone advances whole");

  // pos_in_row and point_x_in_row agree at cell edges and cluster boundaries.
  sz[] bpos = { 0, 1, 4, 7, 8, 11, 12 };
  int[] bx = { 0, 10, 30, 50, 60, 70, 80 };
  foreach (i, p : bpos)
  {
    assert(r.point_x_in_row(&text, 0, p, &cfg) == bx[i], "point_x(%d) got %d want %d", p, r.point_x_in_row(&text, 0, p, &cfg), bx[i]);
    assert(r.pos_in_row(&text, 0, len, true, bx[i], &cfg) == p, "pos_in_row(%d) != %d", bx[i], p);
  }
  assert(r.pos_in_row(&text, 0, len, true, 12, &cfg) == 1, "left half of wide char");
  assert(r.pos_in_row(&text, 0, len, true, 25, &cfg) == 4, "right half of wide char");
}

fn void test_grapheme_random_edits_oracle() @test
{
  String[] alphabet = {
    "a", "b", " ", "\xC3\xA9", "e\xCC\x81", "\xF0\x9F\x98\x80",
    "\xF0\x9F\x91\xA8\xE2\x80\x8D\xF0\x9F\x91\xA9\xE2\x80\x8D\xF0\x9F\x91\xA7\xE2\x80\x8D\xF0\x9F\x91\xA6",
    "\xF0\x9F\x87\xBA\xF0\x9F\x87\xB8",
    "\xE1\x84\x80\xE1\x85\xA1\xE1\x86\xA8", "\xE0\xA4\x95\xE0\xA5\x8D\xE0\xA4\xB7",
    "\xE6\xB1\x89", "\r\n", "\t", "x\xCC\x81\xCC\x82",
  };
  ushort[600] ref;
  sz ref_len = 0;

  TextBuf text;
  defer text.free();
  Rng rng = { .state = 0xC0FF_EE12_3456_789A };

  for (int step = 0; step < 400; step++)
  {
    bool insert = ref_len == 0 || (ref_len < 600 && rng.next() % 100 < 62);
    if (insert)
    {
      sz at = (sz)(rng.next() % (ulong)(ref_len + 1));
      ushort idx = (ushort)(rng.next() % (ulong)alphabet.len);
      sz pos = 0;
      for (sz i = 0; i < at; i++) pos += alphabet[ref[i]].len;
      for (sz i = ref_len; i > at; i--) ref[i] = ref[i - 1];
      ref[at] = idx;
      ref_len += 1;
      text.insert_bytes(pos, (char[])alphabet[idx]);
    }
    else
    {
      sz a = (sz)(rng.next() % (ulong)ref_len);
      sz b = a + 1 + (sz)(rng.next() % 16);
      if (b > ref_len) b = ref_len;
      sz pa = 0;
      for (sz i = 0; i < a; i++) pa += alphabet[ref[i]].len;
      sz pb = pa;
      for (sz i = a; i < b; i++) pb += alphabet[ref[i]].len;
      text.delete(pa, pb);
      for (sz i = b; i < ref_len; i++) ref[i - (b - a)] = ref[i];
      ref_len -= b - a;
    }

    // Build the reference byte string.
    char[6000] expect_bytes;
    sz expect_len = 0;
    sz[601] exp_starts;
    for (sz i = 0; i < ref_len; i++)
    {
      exp_starts[i] = expect_len;
      String cl = alphabet[ref[i]];
      foreach (c : cl) expect_bytes[expect_len++] = c;
    }
    exp_starts[ref_len] = expect_len;

    assert(text.len() == expect_len, "step %d: len %d != %d", step, text.len(), expect_len);
    // Forward cluster walk matches the reference clusters.
    ClusterIter ci = text.clusters_from(0);
    Cluster cl;
    sz k = 0;
    while (ci.next(&cl))
    {
      assert(k < ref_len && cl.start == exp_starts[k] && cl.len == alphabet[ref[k]].len,
        "step %d: cluster %d [%d,%d) want [%d,%d)", step, k, cl.start, cl.len, exp_starts[k], alphabet[ref[k]].len);
      char[64] buf;
      sz got = text.read(cl.start, buf[:cl.len]);
      String e = alphabet[ref[k]];
      assert(got == e.len, "step %d: cluster %d length", step, k);
      for (sz j = 0; j < got; j++) assert(buf[j] == e[j], "step %d: cluster %d byte %d", step, k, j);
      k += 1;
    }
    assert(k == ref_len, "step %d: cluster count %d != %d", step, k, ref_len);

    // Forward and backward boundary walks agree with the cluster starts.
    sz p = 0;
    for (sz i = 0; i < ref_len; i++)
    {
      sz next = text.next_char_boundary(p);
      assert(next == exp_starts[i + 1], "step %d: next(%d) got %d want %d", step, p, next, exp_starts[i + 1]);
      assert(text.prev_char_boundary(next) == p, "step %d: prev(%d) got %d want %d", step, next, text.prev_char_boundary(next), p);
      p = next;
    }
    p = expect_len;
    for (sz i = ref_len; i > 0; i--)
    {
      sz prev = text.prev_char_boundary(p);
      assert(prev == exp_starts[i - 1], "step %d: backward prev(%d) got %d want %d", step, p, prev, exp_starts[i - 1]);
      assert(text.next_char_boundary(prev) == p, "step %d: forward next(%d) got %d want %d", step, prev, text.next_char_boundary(prev), p);
      p = prev;
    }
  }
}
