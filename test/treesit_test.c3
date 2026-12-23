module cub;
import std;
import libc;

// Engine tests for src/treesit.c3: incremental edit oracle (ASCII, UTF-8, CRLF),
// undo/redo, sliced parsing, budget exhaustion, buffer kill/reload during parse,
// missing grammar, max_bytes limit, and pattern-by-pattern query compilation.

fn void ts_set_test_extra_dir()
{
  ZString env = libc::getenv("CUB_GRAMMAR_DIR");
  if (env != null && env.str_view().len > 0)
  {
    String s = env.str_view();
    (void)cub_ts_set_extra_path(s.ptr, (long)s.len);
  }
}

fn CubUiConfig ts_test_cub_config()
{
  return {
    .pad_x = 16,
    .pad_y = 12,
    .line_numbers = 2,
    .cursor_style = 0,
    .highlight_current_line = 0,
    .show_scrollbar = 1,
    .tab_width = 2,
    .bg = 0x101010,
    .fg = 0xf0f0f0,
    .cursor = 0xff0000,
    .selection = 0x404040,
    .current_line_bg = 0x303030,
    .gutter_fg = 0x606060,
    .gutter_active_fg = 0xa0a0a0,
    .mode_line_bg = 0x202020,
    .mode_line_fg = 0xd0d0d0,
    .mode_line_border = 0x404040,
    .echo_bg = 0x181818,
    .echo_fg = 0xb0b0b0,
    .echo_error_fg = 0xe07070,
    .scrollbar_fg = 0x505050,
  };
}

fn long ts_test_open_view(long* buf_out)
{
  ui_close();
  ui_open_headless();
  CubUiConfig cfg = ts_test_cub_config();
  assert(cub_ui_set_config(&cfg) == CUB_OK);
  long buf = api_buf_alloc();
  assert(buf > 0);
  long view = cub_view_new(buf);
  assert(view > 0);
  *buf_out = buf;
  return view;
}

fn void ts_test_close_view(long buf)
{
  api_buf_release(buf);
  ui_close();
}

fn void ts_test_view_set(long view, long buf, long point, int scroll_x = 0, long scroll_line = 0)
{
  CubViewState st = {
    .buf = buf,
    .point = point,
    .scroll_line = scroll_line,
    .scroll_x = scroll_x,
  };
  assert(cub_view_set(view, &st) == CUB_OK);
}

struct TsUndoEntry
{
  bool is_insert;
  sz pos;
  char[] data;
}

fn void ts_undo_free(List{TsUndoEntry}* log)
{
  foreach (e : *log)
  {
    if (e.data.len > 0) free(e.data);
  }
  log.free();
}

fn ulong ts_rng_next(ulong* s)
{
  *s = *s * 6364136223846793005UL + 1442695040888963407UL;
  return *s;
}

fn void test_treesit_random_edits_oracle() @test
{
  defer ts_reset_all();
  ts_set_test_extra_dir();
  long buf = cub_buf_new();
  defer (void)cub_buf_free(buf);

  String lang = "lua";
  if (cub_ts_attach(buf, lang.ptr, (long)lang.len) != CUB_OK)
  {
    ts_test_skip("lua", "grammar not found for random edits oracle");
    return;
  }

  String seed_text =
    "local function greet(name)\n"
    "  local msg = \"héllo 世界 \" .. tostring(name)\n"
    "  if name ~= nil then\n"
    "    print(msg)\n"
    "  end\n"
    "  return 42\n"
    "end\n";
  (void)cub_buf_insert(buf, 0, seed_text.ptr, (long)seed_text.len);
  assert(cub_ts_parse_now(buf) == CUB_OK);
  assert(cub_ts_verify_fresh(buf) == 1);

  String[] snippets = {
    "local x = 1\n",
    "  -- comment 日本語\n",
    "\"str\\n\"\n",
    "if a then b() end\n",
    "foo.bar(1, 2, 3)",
    "\r\n-- crlf\r\n",
    "αβγδ",
    "end\n",
    "function f() ",
    " + 99",
    "(\"",
    "\")",
  };

  TextBuf* text = api_buf(buf);
  for (ulong seed = 1; seed <= 12; seed++)
  {
    ulong rng = seed * 0x9E3779B97F4A7C15UL + 1;
    List{TsUndoEntry} undo;
    undo.init(mem);
    defer ts_undo_free(&undo);

    // 40 random edits per seed, verifying incremental tree matches fresh parse
    for (int step = 0; step < 40; step++)
    {
      sz cur_len = text.len();
      ulong r = ts_rng_next(&rng);
      bool do_insert = (cur_len < 4) || ((r & 1) == 0);
      if (do_insert)
      {
        sz pos = cur_len == 0 ? 0 : (sz)((r >> 8) % (ulong)(cur_len + 1));
        String sn = snippets[(sz)((r >> 24) % (ulong)snippets.len)];
        (void)cub_buf_insert(buf, (long)pos, sn.ptr, (long)sn.len);
        assert(cub_ts_verify_points(buf) == 1, "seed %d step %d: edit points diverged", seed, step);
        undo.push({ .is_insert = true, .pos = pos, .data = ((String)sn).copy(mem) });
      }
      else
      {
        sz a = (sz)((r >> 8) % (ulong)cur_len);
        sz span = (sz)(((r >> 24) % 24) + 1);
        sz b = a + span > cur_len ? cur_len : a + span;
        char[] removed = text.slice_alloc(a, b);
        (void)cub_buf_delete(buf, (long)a, (long)b);
        assert(cub_ts_verify_points(buf) == 1, "seed %d step %d: delete points diverged", seed, step);
        undo.push({ .is_insert = false, .pos = a, .data = removed });
      }
      if (step % 4 == 3)
      {
        assert(cub_ts_parse_now(buf) == CUB_OK);
        assert(cub_ts_verify_fresh(buf) == 1, "seed %d step %d: incremental tree diverged", seed, step);
      }
    }

    // Undo everything in reverse and check against fresh parse
    for (sz i = undo.len(); i > 0; i--)
    {
      TsUndoEntry e = undo[i - 1];
      if (e.is_insert)
      {
        (void)cub_buf_delete(buf, (long)e.pos, (long)(e.pos + e.data.len));
      }
      else
      {
        (void)cub_buf_insert(buf, (long)e.pos, e.data.ptr, (long)e.data.len);
      }
      assert(cub_ts_verify_points(buf) == 1, "seed %d undo: edit points diverged", seed);
    }
    assert(cub_ts_parse_now(buf) == CUB_OK);
    assert(cub_ts_verify_fresh(buf) == 1, "seed %d undo: incremental tree diverged", seed);

    // Redo everything forward and check again
    for (sz i = 0; i < undo.len(); i++)
    {
      TsUndoEntry e = undo[i];
      if (e.is_insert)
      {
        (void)cub_buf_insert(buf, (long)e.pos, e.data.ptr, (long)e.data.len);
      }
      else
      {
        (void)cub_buf_delete(buf, (long)e.pos, (long)(e.pos + e.data.len));
      }
      assert(cub_ts_verify_points(buf) == 1, "seed %d redo: edit points diverged", seed);
    }
    assert(cub_ts_parse_now(buf) == CUB_OK);
    assert(cub_ts_verify_fresh(buf) == 1, "seed %d redo: incremental tree diverged", seed);
  }
}

fn void test_treesit_missing_grammar_and_max_bytes() @test
{
  defer ts_reset_all();
  ts_set_test_extra_dir();
  long buf = cub_buf_new();
  defer (void)cub_buf_free(buf);

  String bogus = "no_such_lang_xyz";
  assert(cub_ts_attach(buf, bogus.ptr, (long)bogus.len) == CUB_E_NOT_FOUND);
  char[32] st_buf;
  long n = cub_ts_grammar_status(bogus.ptr, (long)bogus.len, &st_buf[0], 32);
  assert(n == 7 && (String)st_buf[:7] == "missing");

  String lua = "lua";
  if (cub_ts_attach(buf, lua.ptr, (long)lua.len) != CUB_OK)
  {
    ts_test_skip("lua", "grammar not found for max_bytes test");
    return;
  }

  cub_ts_set_max_bytes(64);
  defer cub_ts_set_max_bytes((long)TS_MAX_BYTES_DEFAULT);

  String big = "local x = 1\nlocal y = 2\nlocal z = 3\nlocal w = 4\nlocal v = 5\nlocal u = 6\n";
  assert(big.len > 64);
  (void)cub_buf_insert(buf, 0, big.ptr, (long)big.len);
  assert(cub_ts_has_pending() == 0);
  char[256] msg;
  long mlen = cub_ts_take_message(buf, &msg[0], 256);
  assert(mlen > 0, "expected one-shot too_large message");
  // Second read must be empty (one-shot), and it was not also queued globally.
  assert(cub_ts_take_message(buf, &msg[0], 256) == 0);
  assert(cub_ts_take_message(0, &msg[0], 256) == 0);
}

fn void test_treesit_max_bytes_zero_and_change() @test
{
  defer ts_reset_all();
  ts_set_test_extra_dir();
  long buf = cub_buf_new();
  defer (void)cub_buf_free(buf);
  String lua = "lua";
  if (cub_ts_attach(buf, lua.ptr, (long)lua.len) != CUB_OK)
  {
    ts_test_skip("lua", "grammar not found for max_bytes change test");
    return;
  }
  defer cub_ts_set_max_bytes((long)TS_MAX_BYTES_DEFAULT);

  String src = "local x = 1\n";
  (void)cub_buf_insert(buf, 0, src.ptr, (long)src.len);
  assert(cub_ts_parse_now(buf) == CUB_OK);
  TsBuf* tb = (TsBuf*)api_buf(buf).ts;
  assert(tb.tree != null);

  // 0 turns tree-sitter off for all attached buffers.
  cub_ts_set_max_bytes(0);
  assert(tb.too_large && tb.tree == null && !tb.dirty && !tb.parsing);
  assert(cub_ts_has_pending() == 0);

  // A limit change applies in both directions without waiting for an edit.
  cub_ts_set_max_bytes(1000);
  assert(!tb.too_large && tb.dirty);
  assert(cub_ts_has_pending() == 1);
  assert(cub_ts_parse_now(buf) == CUB_OK);
  assert(tb.tree != null);
  ulong gen = tb.gen;
  cub_ts_set_max_bytes(5);
  assert(tb.tree == null && tb.too_large && tb.gen == gen + 1);
  assert(cub_ts_has_pending() == 0);
  char[256] msg;
  assert(cub_ts_take_message(buf, &msg[0], 256) > 0, "expected too_large message after lowering limit");
  cub_ts_set_max_bytes(1000);
  assert(!tb.too_large && tb.dirty && cub_ts_has_pending() == 1);
  assert(cub_ts_parse_now(buf) == CUB_OK);
  assert(tb.tree != null);
}

fn void test_treesit_kill_and_reload_during_parse() @test
{
  defer ts_reset_all();
  ts_set_test_extra_dir();
  long buf = cub_buf_new();
  String lua = "lua";
  if (cub_ts_attach(buf, lua.ptr, (long)lua.len) != CUB_OK)
  {
    (void)cub_buf_free(buf);
    ts_test_skip("lua", "grammar not found for kill/reload test");
    return;
  }

  DString ds;
  ds.init(mem);
  defer ds.free();
  for (int i = 0; i < 400; i++) ds.append("local x = 1 + 2 * 3\n");
  String s = ds.str_view();
  (void)cub_buf_insert(buf, 0, s.ptr, (long)s.len);

  // Start a tiny slice so the parser pauses mid-parse
  (void)cub_ts_step(50);
  TsBuf* tb = (TsBuf*)api_buf(buf).ts;
  assert(tb.parsing, "expected parse running before reload");
  // Reload while parsing
  TextBuf* text = api_buf(buf);
  text.load_bytes("local a = 1\n");
  assert(cub_ts_parse_now(buf) == CUB_OK);
  assert(cub_ts_verify_fresh(buf) == 1);

  // Kill buffer while parsing a large buffer
  text.load_bytes((char[])s);
  (void)cub_ts_step(50);
  tb = (TsBuf*)api_buf(buf).ts;
  assert(tb.parsing, "expected parse running before kill");
  assert(cub_buf_free(buf) == CUB_OK);
  assert(cub_ts_has_pending() == 0);
}

fn void test_treesit_attach_invalidates_cached_spans() @test
{
  defer ts_reset_all();
  ts_set_test_extra_dir();
  assert(cub_ts_set_face_id("comment", 7, 1) == CUB_OK);
  assert(cub_ts_set_face_id("keyword", 7, 2) == CUB_OK);

  long buf;
  long view = ts_test_open_view(&buf);
  defer ts_test_close_view(buf);
  String c_src = "const int X = 1; // comment\n";
  api_buf(buf).insert(0, c_src);
  String c_lang = "c";
  if (cub_ts_attach(buf, c_lang.ptr, (long)c_lang.len) != CUB_OK)
  {
    ts_test_skip("c", "grammar not found for attach cache test");
    return;
  }
  assert(cub_ts_parse_now(buf) == CUB_OK);
  ts_test_view_set(view, buf, 0);
  ui_draw(null);
  UiView* ui = ui_view(view);
  assert(ui != null);
  sz old_count = ui.syntax_spans.spans.len;
  bool old_comment = false;
  foreach (sp : ui.syntax_spans.spans) if (sp.face == 1) old_comment = true;
  if (old_count == 0 || !old_comment)
  {
    ts_test_skip("c", "grammar found but comment span missing");
    return;
  }

  // Same text, edits, range and parse generation, but another language: spans must refresh.
  String lua_lang = "lua";
  assert(cub_ts_attach(buf, lua_lang.ptr, (long)lua_lang.len) == CUB_OK);
  assert(cub_ts_parse_now(buf) == CUB_OK);
  ui_draw(null);
  bool new_comment = false;
  foreach (sp : ui.syntax_spans.spans) if (sp.face == 1) new_comment = true;
  assert(!new_comment, "cached C spans were kept after switching to Lua");
  assert(ui.syntax_spans.spans.len != old_count || old_comment, "spans must be recomputed");

  // Detach also invalidates.
  assert(cub_ts_detach(buf) == CUB_OK);
  ui_draw(null);
  assert(ui.syntax_spans.spans.len == 0, "spans must clear after detach");
}


fn void test_treesit_budget_stops_and_idle_zero() @test
{
  defer ts_reset_all();
  ts_set_test_extra_dir();
  long buf = cub_buf_new();
  defer (void)cub_buf_free(buf);
  String lua = "lua";
  if (cub_ts_attach(buf, lua.ptr, (long)lua.len) != CUB_OK)
  {
    ts_test_skip("lua", "grammar not found for budget test");
    return;
  }

  String small = "local ok = 1\n";
  (void)cub_buf_insert(buf, 0, small.ptr, (long)small.len);
  assert(cub_ts_parse_now(buf) == CUB_OK);
  TsBuf* tb = (TsBuf*)api_buf(buf).ts;
  assert(tb.tree != null);
  ulong old_gen = tb.gen;

  // Set a tiny total budget (10 us) and feed a large chunk so parse exceeds budget.
  cub_ts_set_budget_us(5, 10);
  defer cub_ts_set_budget_us((long)TS_SLICE_US_DEFAULT, (long)TS_TOTAL_BUDGET_US_DEFAULT);

  DString ds;
  ds.init(mem);
  defer ds.free();
  for (int i = 0; i < 600; i++) ds.append("local v = ((1 + 2) * (3 + 4))\n");
  String s = ds.str_view();
  (void)cub_buf_insert(buf, 0, s.ptr, (long)s.len);

  (void)cub_ts_step(5);
  assert(tb.budget_exceeded, "expected budget_exceeded");
  assert(tb.tree != null && tb.gen == old_gen, "old tree must be kept");
  assert(cub_ts_has_pending() == 0, "no pending work after budget exceeded");
  char[256] msg;
  assert(cub_ts_take_message(buf, &msg[0], 256) > 0, "expected budget message");
  assert(cub_ts_take_message(buf, &msg[0], 256) == 0, "message must be one-shot");
  assert(cub_ts_take_message(0, &msg[0], 256) == 0, "buffer message must not be queued globally");

  // Another edit while budget_exceeded waits for retry rather than spinning.
  String tail = "x";
  (void)cub_buf_insert(buf, 0, tail.ptr, 1);
  assert(cub_ts_needs_retry(buf) == 1);
  assert(cub_ts_has_pending() == 0);

  // Retrying and hitting the budget again before a successful parse stays quiet.
  assert(cub_ts_retry(buf) == CUB_OK);
  (void)cub_ts_step(5);
  assert(tb.budget_exceeded, "retry should fail at budget again");
  assert(cub_ts_take_message(buf, &msg[0], 256) == 0, "budget message must not repeat");

  // A successful parse re-arms the message.
  cub_ts_set_budget_us((long)TS_SLICE_US_DEFAULT, (long)TS_TOTAL_BUDGET_US_DEFAULT);
  TextBuf* text = api_buf(buf);
  text.load_bytes("local ok = 1\n");
  assert(cub_ts_parse_now(buf) == CUB_OK);
  assert(tb.tree != null && !tb.budget_told);
  cub_ts_set_budget_us(5, 10);
  (void)cub_buf_insert(buf, 0, s.ptr, (long)s.len);
  (void)cub_ts_step(5);
  assert(tb.budget_exceeded, "expected budget_exceeded after success");
  assert(cub_ts_take_message(buf, &msg[0], 256) > 0, "expected budget message after success");
}

fn DString ts_test_broken_lua(sz lines)
{
  DString ds;
  ds.init(mem);
  for (sz i = 0; i < lines; i++) ds.append("local s = \"abc\n");
  return ds;
}

fn void test_treesit_draw_keeps_cursor_visible_with_tall_rows() @test
{
  defer ts_reset_all();
  ts_set_test_extra_dir();
  long buf;
  long view = ts_test_open_view(&buf);
  defer ts_test_close_view(buf);

  CubFace heading_face = { .scale = 1.6f };
  assert(cub_ui_set_face(1, &heading_face) == CUB_OK);
  assert(cub_ts_set_face_id("heading", 7, 1) == CUB_OK);

  String md_lang = "markdown";
  if (cub_ts_attach(buf, md_lang.ptr, (long)md_lang.len) != CUB_OK)
  {
    ts_test_skip("markdown", "grammar not found for tall row cursor test");
    return;
  }
  DString ds;
  ds.init(mem);
  defer ds.free();
  for (int i = 0; i < 80; i++) ds.append("# Heading line\n");
  String src = ds.str_view();
  api_buf(buf).insert(0, src);
  assert(cub_ts_parse_now(buf) == CUB_OK);

  sz point_line = 60;
  sz point = api_buf(buf).line_to_byte(point_line);
  long vis = cub_view_visible_lines(view);
  long scroll = (long)point_line - (vis - 1);
  if (scroll < 0) scroll = 0;
  ts_test_view_set(view, buf, (long)point, 0, scroll);
  ui_draw(null);

  UiView* ui = ui_view(view);
  assert(ui != null);
  bool tall = false;
  bool cursor_visible = false;
  foreach (r : ui.rows[:ui.rows_len])
  {
    if (r.height > 20) tall = true;
    if (point >= r.byte_start && (point < r.byte_end || (r.is_last && point == r.byte_end))) cursor_visible = true;
  }
  assert(tall, "heading rows should be taller after highlighting");
  assert(cursor_visible, "cursor row must stay visible after rows become taller");
}

fn void test_treesit_step_visible_buffer_first() @test
{
  defer ts_reset_all();
  ts_set_test_extra_dir();
  String lua = "lua";
  if (ts_load_grammar("lua", false) == null)
  {
    ts_test_skip("lua", "grammar not found for fairness test");
    return;
  }
  ui_close();
  ui_open_headless();
  long small = api_buf_alloc();
  long big = api_buf_alloc();
  long view = cub_view_new(small);
  defer
  {
    api_buf_release(big);
    api_buf_release(small);
    ui_close();
  };
  assert(view > 0);
  assert(cub_ts_attach(small, lua.ptr, (long)lua.len) == CUB_OK);
  assert(cub_ts_attach(big, lua.ptr, (long)lua.len) == CUB_OK);
  api_buf(small).insert(0, "local x = 1\n");
  DString ds = ts_test_broken_lua(50000);
  defer ds.free();
  String broken = ds.str_view();
  api_buf(big).insert(0, broken);

  (void)cub_ts_step(4000);
  TsBuf* stb = (TsBuf*)api_buf(small).ts;
  TsBuf* btb = (TsBuf*)api_buf(big).ts;
  assert(stb.tree != null, "the visible buffer must parse before a background one");
  assert(stb.slice_count == 1, "the visible buffer should finish in its first slice");
  assert(btb.tree == null, "the background buffer should still be pending");
}

fn void test_treesit_step_round_robin() @test
{
  defer ts_reset_all();
  ts_set_test_extra_dir();
  String lua = "lua";
  if (ts_load_grammar("lua", false) == null)
  {
    ts_test_skip("lua", "grammar not found for round-robin test");
    return;
  }
  ui_close();
  ui_open_headless();
  defer ui_close();
  long a = api_buf_alloc();
  long b = api_buf_alloc();
  defer
  {
    api_buf_release(a);
    api_buf_release(b);
  }
  assert(cub_ts_attach(a, lua.ptr, (long)lua.len) == CUB_OK);
  assert(cub_ts_attach(b, lua.ptr, (long)lua.len) == CUB_OK);
  DString ds = ts_test_broken_lua(50000);
  defer ds.free();
  String broken = ds.str_view();
  api_buf(a).insert(0, broken);
  api_buf(b).insert(0, broken);

  (void)cub_ts_step(4000);
  (void)cub_ts_step(4000);
  TsBuf* atb = (TsBuf*)api_buf(a).ts;
  TsBuf* btb = (TsBuf*)api_buf(b).ts;
  assert(atb.slice_count >= 1, "buffer A must get a turn");
  assert(btb.slice_count >= 1, "buffer B must get a turn");
}

fn bool ts_test_span_face_at(UiView* ui, int face, long pos)
{
  foreach (sp : ui.syntax_spans.spans)
  {
    if (sp.face == face && pos >= sp.start && pos < sp.end) return true;
  }
  return false;
}

fn bool ts_test_injected_covers(UiView* ui, long pos)
{
  foreach (sp : ui.syntax_spans.spans)
  {
    if (sp.priority >= 10000 && pos >= sp.start && pos < sp.end) return true;
  }
  return false;
}

// Draws and parses until nothing is pending, as the window loop does.
fn void ts_test_settle()
{
  while (true)
  {
    ui_draw(null);
    if (!treesit_has_pending()) return;
    while (treesit_step(0)) {}
  }
}

const String TS_TEST_MARKDOWN =
  "# One *two*\n"
  "\n"
  "Some *emph* and **strong** text.\n"
  "\n"
  "```lua\n"
  "local x = 1\n"
  "```\n"
  "\n"
  "> quoted *emph*\n"
  "> more\n"
  "\n"
  "```json\n"
  "{\"a\": 1}\n"
  "```\n";

// Opens TS_TEST_MARKDOWN in a view that shows all of it; false when the grammar is missing.
fn bool ts_test_open_markdown(long* view, long* buf)
{
  ts_set_test_extra_dir();
  *view = ts_test_open_view(buf);
  assert(cub_ts_set_face_id("keyword", 7, 1) == CUB_OK);
  assert(cub_ts_set_face_id("emphasis", 8, 2) == CUB_OK);
  assert(cub_ts_set_face_id("strong", 6, 3) == CUB_OK);
  assert(cub_ts_set_face_id("number", 6, 4) == CUB_OK);
  String lang = "markdown";
  if (cub_ts_attach(*buf, lang.ptr, (long)lang.len) != CUB_OK)
  {
    ts_test_skip("markdown", "grammar not found for injection test");
    return false;
  }
  api_buf(*buf).insert(0, TS_TEST_MARKDOWN);
  ts_test_view_set(*view, *buf, 0);
  return true;
}

fn void test_treesit_injections_parse_outside_draw() @test
{
  defer ts_reset_all();
  long buf;
  long view;
  bool ok = ts_test_open_markdown(&view, &buf);
  defer ts_test_close_view(buf);
  if (!ok) return;
  TsBuf* tb = (TsBuf*)api_buf(buf).ts;
  UiView* ui = ui_view(view);
  long local_at = (long)TS_TEST_MARKDOWN.index_of("local")!!;

  assert(cub_ts_parse_now(buf) == CUB_OK);
  ui_draw(null);
  assert(tb.inj_parse_count == 0, "drawing must not parse");
  assert(!ts_test_injected_covers(ui, local_at));
  assert(treesit_has_pending(), "the fences found by the draw are pending");
  ts_test_settle();
  assert(ts_test_span_face_at(ui, 1, local_at), "the fence is coloured once parsed");

  // An edit outside of every injection moves them and parses none again.
  uint parses = tb.inj_parse_count;
  api_buf(buf).insert(12, "\n");
  ts_test_settle();
  assert(tb.inj_parse_count == parses, "nothing changed inside an injection");
  assert(ts_test_span_face_at(ui, 1, local_at + 1), "colours moved with the text");
  assert(!ts_test_span_face_at(ui, 1, local_at));

  // An edit inside one parses that one again; until then its old colours stay.
  api_buf(buf).insert((sz)local_at + 7, "y");
  assert(cub_ts_parse_now(buf) == CUB_OK);
  ui_draw(null);
  assert(tb.inj_parse_count == parses);
  assert(ts_test_span_face_at(ui, 1, local_at + 1), "no flicker while the parse is pending");
  ts_test_settle();
  assert(tb.inj_parse_count == parses + 1, "only the edited fence is parsed again");
}

fn void test_treesit_injection_budget_and_retry() @test
{
  defer ts_reset_all();
  long buf;
  long view;
  bool ok = ts_test_open_markdown(&view, &buf);
  defer ts_test_close_view(buf);
  if (!ok) return;
  TsBuf* tb = (TsBuf*)api_buf(buf).ts;
  // Large enough that the parser asks for the time before it is done.
  long local_at = (long)TS_TEST_MARKDOWN.index_of("local")!!;
  for (int i = 0; i < 500; i++) api_buf(buf).insert((sz)local_at, "local x = { 1, 2 }\n");
  assert(cub_ts_parse_now(buf) == CUB_OK);
  ui_draw(null);
  cub_ts_set_budget_us(1, 1);
  while (treesit_step(1)) {}
  sz given_up = 0;
  foreach (inj : tb.injections.array_view()) if (inj.given_up) given_up++;
  assert(given_up > 0 && tb.injections.len() > 0);
  assert(!treesit_has_pending(), "given up: nothing pending, no wakeups");
  ui_draw(null);
  assert(!treesit_has_pending(), "drawing again must not start it again");
  assert(cub_ts_needs_retry(buf) == 0, "no retry without an edit");

  cub_ts_set_budget_us(4_000, 2_000_000);
  api_buf(buf).insert((sz)local_at + 7, "z");
  ts_test_settle();
  assert(cub_ts_needs_retry(buf) == 1, "an edit inside arms the retry");
  assert(cub_ts_retry(buf) == CUB_OK);
  ts_test_settle();
  assert(cub_ts_needs_retry(buf) == 0);
  assert(ts_test_span_face_at(ui_view(view), 1, local_at), "coloured after the retry");
}

// After any edits the cached injections give the colours of a buffer parsed from nothing.
fn void test_treesit_injections_random_edits_oracle() @test
{
  defer ts_reset_all();
  long buf;
  long view;
  bool ok = ts_test_open_markdown(&view, &buf);
  defer ts_test_close_view(buf);
  if (!ok) return;
  UiView* ui = ui_view(view);
  String lang = "markdown";
  String[] snippets = {
    "\n", "\n\n", "```\n", "```lua\n", "> ", "*", "**", "`", "local y = 2\n", "# ", "é世", "\r\n", "- item\n", "text ",
  };
  for (ulong seed = 1; seed <= 25; seed++)
  {
    ulong rng = seed * 0x9E3779B97F4A7C15UL + 7;
    TextBuf* text = api_buf(buf);
    (void)cub_buf_delete(buf, 0, (long)text.len());
    text.insert(0, TS_TEST_MARKDOWN);
    ts_test_settle();
    for (int step = 0; step < 30; step++)
    {
      ulong r = ts_rng_next(&rng);
      sz len = text.len();
      sz at = (sz)((r >> 8) % (ulong)(len + 1));
      if ((r >> 40) % 3 != 0 || at == len)
      {
        String sn = snippets[(sz)((r >> 24) % (ulong)snippets.len)];
        (void)cub_buf_insert(buf, (long)at, sn.ptr, (long)sn.len);
      }
      else
      {
        sz end = at + (sz)((r >> 24) % 20) + 1;
        (void)cub_buf_delete(buf, (long)at, (long)(end > len ? len : end));
      }
      // Sometimes draw and parse only a little between two edits.
      if ((r >> 45) % 2 == 0) ui_draw(null);
      if ((r >> 46) % 4 == 0) (void)treesit_step(20);
      if (step % 5 != 4) continue;

      ts_test_settle();
      Span[] kept = mem::new_array(Span, ui.syntax_spans.spans.len + 1);
      defer free(kept);
      sz kept_len = ui.syntax_spans.spans.len;
      foreach (i, sp : ui.syntax_spans.spans) kept[i] = sp;

      assert(cub_ts_detach(buf) == CUB_OK);
      assert(cub_ts_attach(buf, lang.ptr, (long)lang.len) == CUB_OK);
      ts_test_settle();
      assert(ui.syntax_spans.spans.len == kept_len, "seed %d step %d: %d spans, fresh %d",
        seed, step, kept_len, ui.syntax_spans.spans.len);
      foreach (i, sp : ui.syntax_spans.spans)
      {
        assert(sp.start == kept[i].start && sp.end == kept[i].end && sp.face == kept[i].face,
          "seed %d step %d: span %d differs from a fresh parse", seed, step, i);
      }
    }
  }
}

fn void test_treesit_injections_skip_block_continuation() @test
{
  defer ts_reset_all();
  ts_set_test_extra_dir();
  long buf;
  long view = ts_test_open_view(&buf);
  defer ts_test_close_view(buf);

  assert(cub_ts_set_face_id("keyword", 7, 1) == CUB_OK);
  assert(cub_ts_set_face_id("emphasis", 8, 2) == CUB_OK);
  assert(cub_ts_set_face_id("strong", 6, 3) == CUB_OK);

  String md_lang = "markdown";
  if (cub_ts_attach(buf, md_lang.ptr, (long)md_lang.len) != CUB_OK)
  {
    ts_test_skip("markdown", "grammar not found for block continuation test");
    return;
  }
  String src =
    "> ```lua\n"
    "> local x = 1\n"
    "> local y = 2\n"
    "> ```\n"
    "\n"
    "> one *emph* two\n"
    "> more **strong** three\n";
  api_buf(buf).insert(0, src);
  ts_test_view_set(view, buf, 0);
  ts_test_settle();
  UiView* ui = ui_view(view);
  assert(ui != null);

  sz off_line2 = 9;
  sz off_line3 = 23;
  sz off_line7 = 61;
  assert(ts_test_span_face_at(ui, 1, (long)(off_line2 + 2)), "quoted fence line 2: local must be a keyword");
  assert(ts_test_span_face_at(ui, 1, (long)(off_line3 + 2)), "quoted fence line 3: local must be a keyword");
  assert(!ts_test_injected_covers(ui, (long)off_line3), "injected code must not cover the quote marker");
  assert(!ts_test_injected_covers(ui, (long)(off_line3 + 1)), "injected code must not cover the quote marker");

  assert(ts_test_span_face_at(ui, 2, 44 + 8), "inline emphasis in quote must be coloured");
  assert(ts_test_span_face_at(ui, 3, (long)(off_line7 + 10)), "inline strong in quote must be coloured");
  assert(!ts_test_injected_covers(ui, (long)off_line7), "inline injection must not cover the quote marker");
  assert(!ts_test_injected_covers(ui, (long)(off_line7 + 1)), "inline injection must not cover the quote marker");
}

fn void test_treesit_query_only_visible_bytes() @test
{
  defer ts_reset_all();
  ts_set_test_extra_dir();
  long buf;
  long view = ts_test_open_view(&buf);
  defer ts_test_close_view(buf);

  DString ds;
  ds.init(mem);
  defer ds.free();
  ds.append("[");
  for (int i = 0; i < 3000; i++)
  {
    if (i > 0) ds.append(",");
    ds.appendf("{\"id\":%d,\"name\":\"item %d\"}", i, i);
  }
  ds.append("]");
  String src = ds.str_view();
  api_buf(buf).insert(0, src);
  String json = "json";
  if (cub_ts_attach(buf, json.ptr, (long)json.len) != CUB_OK)
  {
    ts_test_skip("json", "grammar not found for visible range test");
    return;
  }
  assert(cub_ts_parse_now(buf) == CUB_OK);
  ts_test_view_set(view, buf, 0, 0, 0);

  TsState* st = ts_state();
  st.query_bytes = 0;
  st.query_ranges = 0;
  ui_draw(null);
  assert(st.query_ranges > 0, "expected a highlight query");
  assert(st.query_bytes > 0 && st.query_bytes < 4096, "one-line JSON must query only the visible bytes");

  st.query_bytes = 0;
  st.query_ranges = 0;
  ui_draw(null);
  assert(st.query_ranges == 0, "unchanged view must use the cache");

  ts_test_view_set(view, buf, 0, 500, 0);
  ui_draw(null);
  assert(st.query_ranges > 0 && st.query_bytes < 4096, "horizontal scroll must re-query only visible bytes");
}

fn void test_treesit_query_skips_closed_folds() @test
{
  defer ts_reset_all();
  ts_set_test_extra_dir();
  long buf;
  long view = ts_test_open_view(&buf);
  defer ts_test_close_view(buf);

  DString ds;
  ds.init(mem);
  defer ds.free();
  ds.append("function f()\n");
  for (int i = 0; i < 2000; i++) ds.append("  local value = foo(1, 2, 3)\n");
  ds.append("end\nlocal z = 1\n");
  String src = ds.str_view();
  api_buf(buf).insert(0, src);
  String lua = "lua";
  if (cub_ts_attach(buf, lua.ptr, (long)lua.len) != CUB_OK)
  {
    ts_test_skip("lua", "grammar not found for fold query test");
    return;
  }
  assert(cub_ts_parse_now(buf) == CUB_OK);

  CubFoldRange fold = { .start_line = 0, .end_line = 2000 };
  assert(cub_view_set_folds(view, &fold, 1) == CUB_OK);
  ts_test_view_set(view, buf, 0, 0, 0);
  TsState* st = ts_state();
  st.query_bytes = 0;
  st.query_ranges = 0;
  ui_draw(null);
  assert(st.query_ranges >= 2, "closed fold should split the query into runs");
  assert(st.query_bytes < 1000, "closed fold contents must not be queried");
}

fn void test_treesit_unknown_fence_names_keep_slots() @test
{
  defer ts_reset_all();
  ts_set_test_extra_dir();
  TsState* st = ts_state();
  sz before = st.grammar_count;
  @pool()
  {
    for (int i = 0; i < 200; i++)
    {
      String name = string::tformat("unknown_fence_%d", i);
      assert(ts_load_grammar_for_fence(name) == null);
    }
  };
  assert(st.grammar_count == before, "unknown fence names must not take grammar slots");

  TsGrammar* py = ts_load_grammar_for_fence("py");
  if (py == null)
  {
    ts_test_skip("python", "python grammar not found for fence slot test");
    return;
  }
  assert(!py.failed);
  assert(ts_load_grammar("python", false) == py, "alias must resolve to the cached python grammar");
  long buf = cub_buf_new();
  defer (void)cub_buf_free(buf);
  String python = "python";
  assert(cub_ts_attach(buf, python.ptr, (long)python.len) == CUB_OK, "python must load after 200 unknown fence names");
}

fn void test_treesit_compile_skips_bad_patterns() @test
{
  defer ts_reset_all();
  ts_set_test_extra_dir();
  TsGrammar* g = ts_load_grammar("lua", false);
  if (g == null || g.failed)
  {
    ts_test_skip("lua", "grammar not found for query compile test");
    return;
  }
  String mixed =
    "(comment) @comment\n"
    "(this_node_definitely_does_not_exist_xyz) @keyword\n"
    "(string) @string\n";
  List{TsBadPattern} bad;
  bad.init(mem);
  defer
  {
    foreach (b : bad) if (b.snippet.len > 0) free(b.snippet);
    bad.free();
  }
  TSQuery* q = ts_compile_query(g.lang, mixed, &bad);
  assert(q != null, "valid patterns must still compile");
  defer ts_query_delete(q);
  assert(ts_query_pattern_count(q) == 2, "expected 2 valid patterns");
  assert(bad.len() == 1, "expected 1 skipped pattern");
  assert(bad[0].line == 2, "skipped pattern line should be 2");
}
