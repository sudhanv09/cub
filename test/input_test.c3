module cub;
import std;
import std::core::dstring;

fn void test_event_burst_drops_no_keys() @test
{
  Editor ed;
  ed.init(use_system_clipboard: false);
  defer ed.free();

  String typed = "the quick brown fox jumps over the lazy dog 0123456789! the quick brown fox jumps over the lazy dog.";
  // More than 32 chars => > 3× gfx's MAX_EVENTS=32 when paired with press/release/motion.
  assert(typed.len == 100);

  int redraw_count = 0;
  for (sz i = 0; i < typed.len; i++)
  {
    GfxEvent press = { .type = KEY_PRESSED };
    press.key.value = (GfxKey)'a';
    assert(!ed.handle_event(&press, 20), "unhandled key press must not trigger redraw");

    GfxEvent ch = { .type = KEY_CHAR };
    ch.key_char.value = (uint)typed[i];
    if (ed.handle_event(&ch, 20)) redraw_count += 1;

    GfxEvent release = { .type = KEY_RELEASED };
    release.key.value = (GfxKey)'a';
    assert(!ed.handle_event(&release, 20), "key release must not trigger redraw");

    GfxEvent motion = { .type = MOUSE_MOTION };
    assert(!ed.handle_event(&motion, 20), "mouse motion must not trigger redraw");
  }

  assert(redraw_count == (int)typed.len);
  assert_buf_matches(&ed.buf.text, typed);
  assert(ed.buf.point == typed.len);
}

fn void test_event_drain_preserves_order_with_save() @test
{
  String tmp_path = "build/__cub_event_drain_test__.txt";
  defer (void)file::delete(tmp_path);

  Editor ed;
  ed.init(use_system_clipboard: false);
  defer ed.free();
  ed.buf.path = tmp_path.copy(mem);

  // Simulate a fast burst: 72 typed chars followed immediately by Ctrl+S.
  String expected = "0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef01234567";
  assert(expected.len == 72);

  for (sz i = 0; i < expected.len; i++)
  {
    GfxEvent ch = { .type = KEY_CHAR };
    ch.key_char.value = (uint)expected[i];
    assert(ed.handle_event(&ch, 20));
  }

  GfxEvent save = { .type = KEY_PRESSED };
  save.key.value = S;
  save.key.mod.control = true;
  assert(ed.handle_event(&save, 20));
  assert(!ed.buf.dirty);

  Buffer reloaded;
  defer reloaded.free();
  reloaded.load_file(tmp_path)!!;
  assert_buf_matches(&reloaded.text, expected);
}

fn void test_non_visual_events_skip_redraw() @test
{
  Editor ed;
  ed.init(use_system_clipboard: false);
  defer ed.free();

  GfxEvent motion = { .type = MOUSE_MOTION };
  assert(!ed.handle_event(&motion, 20));

  GfxEvent enter = { .type = MOUSE_ENTER };
  assert(!ed.handle_event(&enter, 20));

  GfxEvent leave = { .type = MOUSE_LEAVE };
  assert(!ed.handle_event(&leave, 20));

  GfxEvent rel = { .type = KEY_RELEASED };
  assert(!ed.handle_event(&rel, 20));

  GfxEvent resized = { .type = WINDOW_RESIZED };
  assert(ed.handle_event(&resized, 20));

  GfxEvent close = { .type = WINDOW_CLOSE };
  assert(!ed.handle_event(&close, 20));
  assert(ed.should_quit);
}

fn void test_escape_does_not_quit() @test
{
  Editor ed;
  ed.init(use_system_clipboard: false);
  defer ed.free();

  GfxEvent esc = { .type = KEY_PRESSED };
  esc.key.value = ESCAPE;
  ed.handle_event(&esc, 20);
  assert(!ed.should_quit);

  ed.buf.insert_char('x');
  ed.handle_event(&esc, 20);
  assert(!ed.should_quit);
  assert_buf_matches(&ed.buf.text, "x");
}

fn void test_quit_confirms_when_dirty() @test
{
  Editor ed;
  ed.init(use_system_clipboard: false);
  defer ed.free();

  GfxEvent quit = { .type = KEY_PRESSED };
  quit.key.value = Q;
  quit.key.mod.control = true;

  // Clean buffer quits immediately on Ctrl+Q.
  assert(!ed.handle_event(&quit, 20));
  assert(ed.should_quit);

  // Dirty buffer asks for confirmation on first Ctrl+Q.
  ed.should_quit = false;
  ed.buf.insert_char('x');
  assert(ed.buf.dirty);
  assert(ed.handle_event(&quit, 20));
  assert(!ed.should_quit);
  assert(ed.confirm_quit);
  assert(ed.echo_msg.len() > 0);

  // Modifier press between first and second Ctrl+Q must NOT cancel confirm_quit.
  GfxEvent ctrl_press = { .type = KEY_PRESSED };
  ctrl_press.key.value = CONTROL_L;
  assert(!ed.handle_event(&ctrl_press, 20));
  assert(ed.confirm_quit);

  // Pressing another key cancels confirm_quit.
  GfxEvent esc = { .type = KEY_PRESSED };
  esc.key.value = ESCAPE;
  assert(ed.handle_event(&esc, 20));
  assert(!ed.confirm_quit);
  assert(!ed.should_quit);
  assert(ed.echo_msg.len() == 0);

  // WINDOW_CLOSE also requires confirmation when dirty, then quits on second request.
  GfxEvent close = { .type = WINDOW_CLOSE };
  assert(ed.handle_event(&close, 20));
  assert(!ed.should_quit);
  assert(ed.confirm_quit);
  assert(!ed.handle_event(&close, 20));
  assert(ed.should_quit);
}