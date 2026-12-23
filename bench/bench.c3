module cub_bench;
import std, cub;

// Standalone benchmark for cub's core. Build and run (from repo root):
//   cc -O2 -c csource/stb_truetype.c -o build/stb.o
//   cc -O2 -c csource/cub_fs.c -o build/cub_fs.o
//   c3c compile -O3 -o build/bench bench/bench.c3 src/rope.c3 src/fileio.c3 src/render.c3 \
//     src/fonts.c3 src/ui.c3 src/utf8.c3 src/api_types.c3 src/api_ui.c3 src/spans.c3 -z build/stb.o -z build/cub_fs.o \
//     && ./build/bench [font.otf]

struct Rng
{
  ulong s;
}
fn ulong Rng.next(&self)
{
  ulong x = self.s;
  x ^= x << 13;
  x ^= x >> 7;
  x ^= x << 17;
  self.s = x;
  return x;
}

// Source-code-like text: lines 0..100 bytes, ~10% tab-indented.
fn char[] gen_text(sz bytes, ulong seed)
{
  char[] out = mem::new_array(char, bytes);
  Rng r      = { seed };
  sz i       = 0;
  while (i < bytes)
  {
    sz line = (sz)(r.next() % 100);
    if (r.next() % 10 == 0 && i < bytes) out[i++] = '\t';
    for (sz k = 0; k < line && i < bytes; k++)
    {
      ulong c = r.next() % 40;
      out[i++] = c < 6 ? ' ' : (char)('a' + c % 26);
    }
    if (i < bytes) out[i++] = '\n';
  }
  return out;
}

struct TreeStats
{
  sz leaves;
  sz internals;
  sz leaf_bytes;
  sz depth;
  sz single_child;
}

fn void walk(Node* n, sz d, TreeStats* st)
{
  if (d > st.depth) st.depth = d;
  if (n.kind == LEAF)
  {
    st.leaves++;
    st.leaf_bytes += n.len;
    return;
  }
  st.internals++;
  if (n.len == 1) st.single_child++;
  for (sz i = 0; i < n.len; i++) walk(cub::as_internal(n).children[i], d + 1, st);
}

fn TreeStats stats(TextBuf* t)
{
  TreeStats st;
  if (t.root) walk(t.root, 1, &st);
  return st;
}

fn void print_stats(String label, TextBuf* t)
{
  TreeStats st   = stats(t);
  sz total_bytes = st.leaves * LeafNode::size + st.internals * InternalNode::size;
  double mem_mb  = (double)total_bytes / (1 << 20);
  io::printfn(
    "  %-34s leaves=%d internals=%d (1-child=%d) depth=%d fill=%.0f%% tree-mem=%.1fMB (%.1fx text)",
    label,
    st.leaves,
    st.internals,
    st.single_child,
    st.depth,
    st.leaves ? 100.0 * (double)st.leaf_bytes / (double)(st.leaves * cub::MAX_LEAF_BYTES) : 0.0,
    mem_mb,
    (double)total_bytes / (double)max(t.len(), (sz)1)
  );
}

fn double ms(Clock c) => (double)(long)c.to_now() / 1e6;

fn void report(String label, double total_ms, sz ops, sz bytes = 0)
{
  if (bytes > 0)
  {
    io::printfn("  %-34s %9.2f ms   %8.1f MB/s", label, total_ms, (double)bytes / (1 << 20) / (total_ms / 1000));
  }
  else
  {
    io::printfn("  %-34s %9.2f ms   %8.0f ns/op  (%d ops)", label, total_ms, total_ms * 1e6 / (double)ops, ops);
  }
}

ulong sink;

fn void bench_load()
{
  io::printn("\n== load (TextBuf.append_bytes of whole file) ==");
  foreach (mb : (sz[]){ 1, 10, 100 })
  {
    char[] text = gen_text(mb << 20, 1);
    defer free(text);
    TextBuf t;
    defer t.free();
    Clock c = clock::now();
    t.append_bytes(text);
    report(string::tformat("load %dMB", mb), ms(c), 0, text.len);
    print_stats(string::tformat("after load %dMB", mb), &t);

    c = clock::now();
    ChunkIter it = t.iter();
    sz total;
    while (true)
    {
      char[] ch = it.next();
      if (!ch.len) break;
      total += ch.len;
      sink += ch[0];
    }
    report(string::tformat("iterate %dMB (ChunkIter)", mb), ms(c), 0, total);

    if (mb == 100)
    {
      c = clock::now();
      char[] all = t.slice_alloc(0, t.len());
      report("slice_alloc whole 100MB (copy)", ms(c), 0, all.len);
      free(all);
    }
  }
}

fn void bench_io()
{
  io::printn("\n== file IO (file::load + TextBuf.load_bytes / write_text_atomic) ==");
  String path = "/tmp/__cub_bench__.txt";
  defer (void)file::delete(path);
  char[] text = gen_text(100 << 20, 2);
  defer free(text);
  {
    File f = file::open(path, "wb")!!;
    f.write(text)!!;
    (void)f.close();
  }
  TextBuf t;
  defer t.free();
  Clock c = clock::now();
  char[] bytes = file::load(mem, path)!!;
  t.load_bytes(bytes);
  free(bytes);
  report("load 100MB", ms(c), 0, text.len);
  c = clock::now();
  cub::write_text_atomic(&t, path)!!;
  report("save 100MB", ms(c), 0, text.len);
}

// The per-keystroke text work of an editor: the edit plus the line/column
// query the status line needs afterwards.
fn void type_char(TextBuf* t, sz* point, char ch)
{
  char[1] one = { ch };
  t.insert_bytes(*point, one[..]);
  *point += 1;
  sink += (ulong)t.byte_to_line_col(*point).col;
}

fn void backspace(TextBuf* t, sz* point)
{
  if (*point == 0) return;
  sz prev = t.prev_char_boundary(*point);
  t.delete(prev, *point);
  *point = prev;
  sink += (ulong)t.byte_to_line_col(*point).col;
}

fn void move_right(TextBuf* t, sz* point)
{
  *point = t.next_char_boundary(*point);
  sink += (ulong)t.byte_to_line_col(*point).col;
}

// Moves point by delta lines keeping the character column `goal` (clamped to the line).
fn void move_lines(TextBuf* t, sz* point, long delta, sz goal)
{
  long last = (long)t.line_count() - 1;
  long line = (long)t.byte_to_line_col(*point).line + delta;
  if (line < 0) line = 0;
  if (line > last) line = last;
  sz start = t.line_to_byte((sz)line);
  sz end   = line < last ? t.line_to_byte((sz)line + 1) - 1 : t.len();
  sz pos   = t.char_to_byte(t.char_index(start) + goal);
  *point   = pos > end ? end : pos;
  sink += (ulong)*point;
}

fn void bench_editing()
{
  io::printn("\n== editing on a 10MB document (TextBuf + per-keystroke line/col query) ==");
  char[] text = gen_text(10 << 20, 3);
  defer free(text);

  {
    TextBuf t;
    defer t.free();
    t.append_bytes(text);
    sz point = t.len() / 2;
    sz n     = 200_000;
    Clock c  = clock::now();
    for (sz i = 0; i < n; i++) type_char(&t, &point, (char)('a' + i % 26));
    report("type 200k chars mid-doc", ms(c), n);
    c = clock::now();
    for (sz i = 0; i < n; i++) backspace(&t, &point);
    report("backspace 200k mid-doc", ms(c), n);
    print_stats("after type+backspace", &t);
  }
  {
    TextBuf t;
    defer t.free();
    t.append_bytes(text);
    Rng r    = { 9 };
    sz n     = 200_000;
    Clock c  = clock::now();
    for (sz i = 0; i < n; i++)
    {
      sz point = (sz)(r.next() % (ulong)(t.len() + 1));
      type_char(&t, &point, 'x');
    }
    report("insert 200k chars at random pos", ms(c), n);
    print_stats("after random inserts", &t);
  }
  {
    TextBuf t;
    defer t.free();
    sz point = 0;
    sz n     = 1_000_000;
    Clock c  = clock::now();
    for (sz i = 0; i < n; i++) type_char(&t, &point, i % 64 == 63 ? '\n' : 'a');
    report("type 1M chars into empty buffer", ms(c), n);
    print_stats("after typing 1M", &t);
  }
  {
    TextBuf t;
    defer t.free();
    t.append_bytes(text);
    char[] paste = gen_text(10 << 20, 4);
    defer free(paste);
    Clock c = clock::now();
    t.insert_bytes(t.len() / 2, paste);
    report("paste 10MB mid-doc", ms(c), 0, paste.len);
    c = clock::now();
    char[] cut = t.slice_alloc(0, t.len());
    t.delete(0, t.len());
    report("select all + cut 20MB", ms(c), 0, cut.len);
    free(cut);
  }
}

fn void bench_queries()
{
  io::printn("\n== queries & motion on a 10MB document ==");
  char[] text = gen_text(10 << 20, 5);
  defer free(text);
  TextBuf t;
  defer t.free();
  t.append_bytes(text);
  sz lines = t.line_count();
  Rng r    = { 11 };
  sz n     = 1_000_000;

  Clock c = clock::now();
  for (sz i = 0; i < n; i++) sink += (ulong)t.line_to_byte((sz)(r.next() % (ulong)(long)lines));
  report("line_to_byte random", ms(c), n);

  c = clock::now();
  for (sz i = 0; i < n; i++) sink += (ulong)t.byte_to_line_col((sz)(r.next() % (ulong)(long)t.len())).line;
  report("byte_to_line_col random", ms(c), n);

  c = clock::now();
  for (sz i = 0; i < n; i++) sink += (ulong)t.char_index((sz)(r.next() % (ulong)(long)t.len()));
  report("char_index random", ms(c), n);

  sz point = 0;
  c = clock::now();
  sz down = 0;
  while (t.byte_to_line_col(point).line + 1 < lines)
  {
    move_lines(&t, &point, 1, 0);
    down++;
  }
  report("move down through whole doc", ms(c), down);

  point = 0;
  c = clock::now();
  for (sz i = 0; i < n; i++) move_right(&t, &point);
  report("move_right x1M", ms(c), n);

  c = clock::now();
  sz pages = 0;
  while (t.byte_to_line_col(point).line > 0)
  {
    move_lines(&t, &point, -30, 0);
    pages++;
  }
  report("page up (30 lines) to top", ms(c), pages);
}

fn void bench_fragmentation()
{
  io::printn("\n== deletes never merge leaves ==");
  char[] text = gen_text(10 << 20, 6);
  defer free(text);
  TextBuf t;
  defer t.free();
  t.append_bytes(text);
  print_stats("fresh 10MB", &t);

  Clock c      = clock::now();
  ChunkIter it = t.iter();
  while (true)
  {
    char[] ch = it.next();
    if (!ch.len) break;
    sink += ch[0];
  }
  double fresh_ms = ms(c);

  // Delete 15 of every 16 bytes (like deleting most lines of a log).
  sz pos = 0;
  c = clock::now();
  sz ops;
  while (pos < t.len())
  {
    t.delete(pos + 1, pos + 16);
    pos += 1;
    ops++;
  }
  report("delete 15/16 bytes in 1-byte strides", ms(c), ops);
  print_stats("after deletes", &t);

  c = clock::now();
  it = t.iter();
  while (true)
  {
    char[] ch = it.next();
    if (!ch.len) break;
    sink += ch[0];
  }
  double frag_ms = ms(c);
  io::printfn(
    "  iterate fresh 10MB: %.2f ms; iterate fragmented %.2fMB: %.2f ms (%.1fx slower per byte)",
    fresh_ms,
    (double)t.len() / (1 << 20),
    frag_ms,
    (frag_ms / (double)t.len()) / (fresh_ms / (double)text.len)
  );
}

fn void set_main_font(String path)
{
  int slot = cub::font_open(path, 0)!!;
  cub::g_fonts[slot].loads++;
  int[cub::FONT_STYLES] fonts = { slot, -1, -1, -1 };
  cub::family_set_fonts(cub::CUB_FAMILY_DEFAULT, fonts);
}

// Offscreen renderer (no window, no surface) with a real font.
fn Renderer make_renderer(String font, int w, int h)
{
  Renderer r;
  r.alloc_fb(w, h)!!;
  set_main_font(font);
  return r;
}

// One full frame through ui_draw (clear, view, mode line, echo line).
fn void frame_bench(String text, String label, int frames, int w, int h, int point = 0, int mark_active = 0)
{
  cub::ui_close();
  cub::ui_open_headless();
  cub::g_ui.r.headless = false;
  cub::g_ui.r.alloc_fb(w, h)!!;
  CubUiConfig ccfg = {
    .pad_x = 16, .pad_y = 12, .line_numbers = 2, .cursor_style = 0,
    .highlight_current_line = 1, .show_scrollbar = 1, .tab_width = 2,
    .line_spacing = 0, .gamma_correct = 1,
    .bg = 0x1e1e24, .fg = 0xf0f0f5, .cursor = 0xebbe64, .selection = 0x3e4a66,
    .current_line_bg = 0x26262e, .gutter_fg = 0x626476, .gutter_active_fg = 0xdcd2b4,
    .mode_line_bg = 0x2a2a34, .mode_line_fg = 0xd7dae4, .mode_line_border = 0x3a3c4a,
    .echo_bg = 0x1e1e24, .echo_fg = 0xb9bcc8, .echo_error_fg = 0xe67878, .scrollbar_fg = 0x4e5264,
  };
  cub::cub_ui_set_config(&ccfg);
  long buf = cub::api_buf_alloc();
  if (text.len > 0) cub::api_buf(buf).insert(0, text);
  long view = cub::cub_view_new(buf);
  CubViewState vs = { .buf = buf, .point = point, .mark = 0, .mark_active = mark_active };
  cub::cub_view_set(view, &vs);
  Clock c = clock::now();
  for (int i = 0; i < frames; i++) cub::ui_draw(null);
  double frame_ms = ms(c) / frames;
  io::printfn("  %-34s %4dx%-4d ui_draw %7.2f ms/frame (%5.0f fps)", label, w, h, frame_ms, 1000 / frame_ms);
  cub::cub_view_free(view);
  cub::api_buf_release(buf);
  cub::ui_close();
}

fn void bench_render(String font)
{
  char[] code = gen_text(1 << 20, 7);
  defer free(code);
  char[] longline = mem::new_array(char, 1 << 20);
  defer free(longline);
  foreach (i, &c : longline) *c = (char)('a' + i % 26);

  foreach (dims : (int[2][]){ { 900, 600 }, { 1920, 1080 } })
  {
    frame_bench("", "empty buffer", 20, dims[0], dims[1]);
    frame_bench((String)code[..], "1MB code, top of file", 10, dims[0], dims[1]);
    frame_bench((String)code[..], "1MB code, all selected", 10, dims[0], dims[1], (int)code.len, 1);
    frame_bench((String)longline[..], "single 1MB line", 2, dims[0], dims[1]);
  }
}

fn void bench_spans(String font)
{
  char[] code = gen_text(1 << 20, 7);
  defer free(code);
  cub::ui_close();
  cub::ui_open_headless();
  cub::g_ui.r.headless = false;
  cub::g_ui.r.alloc_fb(1600, 1200)!!;
  CubUiConfig ccfg = {
    .pad_x = 16, .pad_y = 12, .line_numbers = 2, .cursor_style = 0,
    .highlight_current_line = 1, .show_scrollbar = 1, .tab_width = 2,
    .line_spacing = 0, .gamma_correct = 1,
    .bg = 0x1e1e24, .fg = 0xf0f0f5, .cursor = 0xebbe64, .selection = 0x3e4a66,
    .current_line_bg = 0x26262e, .gutter_fg = 0x626476, .gutter_active_fg = 0xdcd2b4,
    .mode_line_bg = 0x2a2a34, .mode_line_fg = 0xd7dae4, .mode_line_border = 0x3a3c4a,
    .echo_bg = 0x1e1e24, .echo_fg = 0xb9bcc8, .echo_error_fg = 0xe67878, .scrollbar_fg = 0x4e5264,
  };
  cub::cub_ui_set_config(&ccfg);
  long buf = cub::api_buf_alloc();
  cub::api_buf(buf).insert(0, (String)code[..]);
  long view = cub::cub_view_new(buf);
  CubViewState vs = { .buf = buf, .point = 0 };
  cub::cub_view_set(view, &vs);
  cub::cub_ui_set_views((long[]){ view }.ptr, 1);
  Clock c = clock::now();
  for (int i = 0; i < 200; i++) cub::ui_draw(null);
  io::printfn("  %-34s %8.1f us/frame (ui_draw, no spans)", "1MB code", ms(c) * 1000 / 200);
  cub::cub_view_free(view);
  cub::api_buf_release(buf);
  cub::ui_close();
}

fn void main(String[] args)
{
  String font = args.len > 1 ? args[1] : "/home/sudhanv/.local/share/fonts/sfmono/LigaSFMonoNerdFont-Regular.otf";
  io::printfn(
    "LeafNode::size=%d InternalNode::size=%d cub::MAX_LEAF_BYTES=%d MAX_CHILDREN=%d",
    LeafNode::size,
    InternalNode::size,
    cub::MAX_LEAF_BYTES,
    cub::MAX_CHILDREN
  );
  bench_load();
  bench_io();
  bench_editing();
  bench_queries();
  bench_fragmentation();
  bench_render(font);
  bench_spans(font);
  io::printfn("\n(sink %d)", sink);
}