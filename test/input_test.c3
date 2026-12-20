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

fn void test_utf8_key_char_encoding() @test
{
  Editor ed;
  ed.init(use_system_clipboard: false);
  defer ed.free();

  uint[] cps = { 'a', 0x00E9, 0x20AC, 0x1F600 }; // a, é, €, 😀
  foreach (cp : cps)
  {
    GfxEvent ch = { .type = KEY_CHAR };
    ch.key_char.value = cp;
    assert(ed.handle_event(&ch, 20));
  }

  // Invalid surrogate and out-of-range codepoint are ignored.
  GfxEvent bad1 = { .type = KEY_CHAR };
  bad1.key_char.value = 0xD800;
  assert(!ed.handle_event(&bad1, 20));

  GfxEvent bad2 = { .type = KEY_CHAR };
  bad2.key_char.value = 0x110000;
  assert(!ed.handle_event(&bad2, 20));

  char[10] expected = { 'a', 0xC3, 0xA9, 0xE2, 0x82, 0xAC, 0xF0, 0x9F, 0x98, 0x80 };
  assert_buf_matches(&ed.buf.text, (String)expected[:10]);
  assert(ed.buf.point == 10);

  // Also works inside search prompt.
  ed.searching = true;
  ed.search_origin = 0;
  GfxEvent search_ch = { .type = KEY_CHAR };
  search_ch.key_char.value = 0x00E9;
  assert(ed.handle_event(&search_ch, 20));
  assert(ed.search_query.len() == 2);
  char[2] expected_q = { 0xC3, 0xA9 };
  assert(ed.search_query.str_view() == (String)expected_q[:2]);
}

fn void test_ctrl_suppresses_key_char() @test
{
  Editor ed;
  ed.init(use_system_clipboard: false);
  defer ed.free();

  GfxEvent ctrl_l_down = { .type = KEY_PRESSED };
  ctrl_l_down.key.value = CONTROL_L;
  assert(!ed.handle_event(&ctrl_l_down, 20));

  GfxEvent ctrl_a = { .type = KEY_PRESSED };
  ctrl_a.key.value = A;
  ctrl_a.key.mod.control = true;
  ed.handle_event(&ctrl_a, 20);

  // Wayland stray KEY_CHAR 's' while Ctrl is held must be ignored.
  GfxEvent stray_s = { .type = KEY_CHAR };
  stray_s.key_char.value = 's';
  assert(!ed.handle_event(&stray_s, 20));
  assert(ed.buf.text.len() == 0);

  // Holding both Ctrl keys and releasing only one keeps suppression active.
  GfxEvent ctrl_r_down = { .type = KEY_PRESSED };
  ctrl_r_down.key.value = CONTROL_R;
  assert(!ed.handle_event(&ctrl_r_down, 20));

  GfxEvent ctrl_l_up = { .type = KEY_RELEASED };
  ctrl_l_up.key.value = CONTROL_L;
  assert(!ed.handle_event(&ctrl_l_up, 20));

  GfxEvent stray_a = { .type = KEY_CHAR };
  stray_a.key_char.value = 'a';
  assert(!ed.handle_event(&stray_a, 20));
  assert(ed.buf.text.len() == 0);

  // Releasing the other Ctrl allows typing again.
  GfxEvent ctrl_r_up = { .type = KEY_RELEASED };
  ctrl_r_up.key.value = CONTROL_R;
  assert(!ed.handle_event(&ctrl_r_up, 20));

  GfxEvent real_x = { .type = KEY_CHAR };
  real_x.key_char.value = 'x';
  assert(ed.handle_event(&real_x, 20));
  assert_buf_matches(&ed.buf.text, "x");

  // Focus out clears stuck Ctrl state.
  assert(!ed.handle_event(&ctrl_l_down, 20));
  GfxEvent focus_out = { .type = WINDOW_FOCUS_OUT };
  assert(ed.handle_event(&focus_out, 20));
  assert(ed.handle_event(&real_x, 20));
  assert_buf_matches(&ed.buf.text, "xx");
}

fn void test_save_as_prompt_flow() @test
{
  String tmp_path = "build/__cub_save_as_prompt__.txt";
  defer (void)file::delete(tmp_path);

  Editor ed;
  ed.init(use_system_clipboard: false);
  defer ed.free();
  ed.buf.insert_bytes("draft");

  // Ctrl+S on untitled buffer opens the save_as prompt.
  GfxEvent save = { .type = KEY_PRESSED };
  save.key.value = S;
  save.key.mod.control = true;
  assert(ed.handle_event(&save, 20));
  assert(ed.saving_as);
  assert(ed.save_path.len() == 0);

  for (sz i = 0; i < tmp_path.len; i++)
  {
    GfxEvent ch = { .type = KEY_CHAR };
    ch.key_char.value = (uint)tmp_path[i];
    assert(ed.handle_event(&ch, 20));
  }

  GfxEvent enter = { .type = KEY_PRESSED };
  enter.key.value = ENTER;
  assert(ed.handle_event(&enter, 20));
  assert(!ed.saving_as);
  assert(!ed.buf.dirty);
  assert(ed.buf.path == tmp_path);

  // Ctrl+Shift+S opens save_as pre-filled with the current path; Escape cancels.
  GfxEvent save_as = { .type = KEY_PRESSED };
  save_as.key.value = S;
  save_as.key.mod.control = true;
  save_as.key.mod.shift = true;
  assert(ed.handle_event(&save_as, 20));
  assert(ed.saving_as);
  assert(ed.save_path.str_view() == tmp_path);

  GfxEvent esc = { .type = KEY_PRESSED };
  esc.key.value = ESCAPE;
  assert(ed.handle_event(&esc, 20));
  assert(!ed.saving_as);
}