module cub;
import std;

// Runs every test/lua/test_*.lua headless through the runtime.
fn void test_lua_scripts() @test
{
  @pool()
  {
    Path dir = path::new(tmem, "test/lua")!!;
    PathList files = path::ls(tmem, dir, no_dirs: true, mask: "test_*.lua", rebase: dir)!!;
    assert(files.len() > 0, "no test/lua/test_*.lua found (run from the project root)");
    foreach (f : files)
    {
      String name = (String)f;
      int code = lua_run_batch(name, {}, jit: false); // see LuaRt.init
      assert(code == 0, "lua test failed: %s", name);
    }
  };
}

fn void test_lua_batch_args_and_errors() @test
{
  assert(lua_run_batch("test/lua/args_check.lua", { "alpha", "beta" }) == 0);
  assert(lua_run_batch("test/lua/args_check.lua", {}) == 1, "assert failure must give exit code 1");
  assert(lua_run_batch("test/lua/syntax_error.lua", {}) == 1);
  assert(lua_run_batch("test/lua/does_not_exist.lua", {}) == 1);
}

// A Lua error inside cub_dispatch is caught by the runtime; the editor keeps
// running and later events still dispatch.
fn void test_lua_dispatch_error_is_contained() @test
{
  sys_reset(true, null);
  ui_open_headless();
  defer ui_close();

  LuaRt rt;
  defer rt.close();
  assert(rt.init({}));

  CubEvent ev = { .kind = CUB_EV_TEXT };
  assert(rt.dispatch(&ev), "stub dispatch must succeed");

  assert(rt.run_file("test/lua/fail_dispatch.lua"));
  assert(rt.bind_dispatch());
  assert(!rt.dispatch(&ev), "failing dispatch must report failure, not crash");
  assert(!rt.dispatch(&ev), "runtime must survive repeated dispatch errors");

  assert(lua_gettop(rt.l) == 0, "errors must not leak stack slots");
}

// When startup left no cub_dispatch, Lua cannot quit: the window CLOSE must
// quit directly or the window could never be closed. Other events are dropped.
fn void test_lua_close_without_dispatch_quits() @test
{
  sys_reset(true, null);
  ui_open_headless();
  defer ui_close();

  LuaRt rt;
  defer rt.close();
  assert(rt.init({}));
  assert(rt.run_file("test/lua/no_dispatch.lua"));
  assert(!rt.bind_dispatch(), "no function to bind");

  CubEvent text = { .kind = CUB_EV_TEXT };
  assert(!rt.dispatch(&text));
  assert(!sys_quit_requested(), "ordinary events do nothing");

  CubEvent close = { .kind = CUB_EV_CLOSE };
  assert(!rt.dispatch(&close));
  assert(sys_quit_requested());
  assert(lua_gettop(rt.l) == 0);
}

// With a working dispatch, CLOSE is Lua's decision: the runtime never quits by itself.
fn void test_lua_close_with_dispatch_is_left_to_lua() @test
{
  sys_reset(true, null);
  ui_open_headless();
  defer ui_close();

  LuaRt rt;
  defer rt.close();
  assert(rt.init({}));
  assert(rt.run_file("test/lua/fail_dispatch.lua"));
  assert(rt.bind_dispatch());

  CubEvent close = { .kind = CUB_EV_CLOSE };
  assert(!rt.dispatch(&close), "the failing handler reports an error");
  assert(!sys_quit_requested());
}

fn void test_quit_and_timer_state() @test
{
  sys_reset(true, null);
  assert(!sys_quit_requested());
  assert(sys_timer_remaining_ms() < 0);
  cub_sys_set_timer(10_000);
  assert(sys_timer_remaining_ms() > 0);
  assert(!sys_timer_take_due());
  cub_sys_set_timer(0);
  assert(sys_timer_remaining_ms() < 0);
  cub_sys_set_timer(0.001);
  while (!sys_timer_take_due()) {}
  assert(!sys_timer_take_due(), "timer is one-shot");
  cub_sys_quit();
  assert(sys_quit_requested());
}

// Drives the real key translation and marker path from (keycode, keysym, modifiers)
// instead of raw gfx key events.
fn bool marker_event(EventNorm* n, uint marker, GfxPoint mouse, double time, CubEvent* out)
{
  GfxEvent ev = { .type = KEY_CHAR };
  ev.key_char.value = marker;
  return n.convert(&ev, mouse, time, out);
}

fn void reset_key_path()
{
  platform_focus_lost();
  g_pending_keys = {};
  g_next_key_id = 1;
}

fn void test_event_normalization() @test
{
  assert(g_win == null);
  reset_key_path();
  EventNorm n;
  CubEvent out;
  GfxPoint mouse = { 7, 9 };

  // Raw gfx key events no longer produce KEY/TEXT events.
  GfxEvent raw_key = { .type = KEY_PRESSED };
  raw_key.key.value = Q;
  assert(!n.convert(&raw_key, mouse, 1.0, &out), "raw KEY_PRESSED is ignored");
  GfxEvent raw_up = { .type = KEY_RELEASED };
  raw_up.key.value = Q;
  assert(!n.convert(&raw_up, mouse, 1.0, &out), "raw KEY_RELEASED is ignored");
  GfxEvent raw_ch = { .type = KEY_CHAR };
  raw_ch.key_char.value = 'q';
  assert(!n.convert(&raw_ch, mouse, 1.0, &out), "a raw KEY_CHAR codepoint is not a marker");

  // Ctrl held: KEY carries the ctrl bit, TEXT is suppressed.
  platform_modifier_press(2, 37); // Control_L
  assert((platform_mods() & CUB_MOD_CTRL) != 0);
  uint id = g_next_key_id;
  platform_key_event(37, 'q', 'q', 0, platform_mods(), 0, false, false);
  assert(g_next_key_id == id + 1, "one key record");
  assert(marker_event(&n, id, mouse, 2.5, &out));
  assert(out.kind == CUB_EV_KEY && (out.mods & CUB_MOD_CTRL) != 0);
  assert(out.key_len == 1 && out.key[0] == 'q' && out.time_ms == 2.5);
  assert(!marker_event(&n, id | PLATFORM_MARKER_TEXT, mouse, 2.5, &out), "Ctrl suppresses text");
  platform_modifier_release(2, 37);

  // Without Ctrl the same key is KEY + TEXT; a non-ASCII keysym is text only.
  id = g_next_key_id;
  platform_key_event(24, 0x20ac, 0x20ac, 0, platform_mods(), 0, false, false);
  assert(!marker_event(&n, id, mouse, 1.0, &out), "non-ASCII has no key name");
  assert(marker_event(&n, id | PLATFORM_MARKER_TEXT, mouse, 1.0, &out));
  assert(out.kind == CUB_EV_TEXT && out.text_len == 3 && out.mods == 0);
  assert(out.text[0] == (char)0xE2 && out.text[1] == (char)0x82 && out.text[2] == (char)0xAC);

  // Control characters give no text (and no key).
  id = g_next_key_id;
  platform_key_event(28, 0x0a, 0x0a, 0, platform_mods(), 0, false, false);
  assert(g_next_key_id == id, "control characters are not text");
  id = g_next_key_id;
  platform_key_event(30, 0, 0, 0, platform_mods(), 0, false, false);
  assert(g_next_key_id == id, "unnamed keys are dropped");

  // Named keys.
  id = g_next_key_id;
  platform_key_event(117, 0xff56, 0xff56, 0, platform_mods(), 0, false, false);
  assert(marker_event(&n, id, mouse, 1.0, &out));
  assert(out.kind == CUB_EV_KEY && out.key_len == 8 && out.key[0] == 'p');
  assert(!marker_event(&n, id | PLATFORM_MARKER_TEXT, mouse, 1.0, &out));
  id = g_next_key_id;
  platform_key_event(41, '`', '`', 0, platform_mods(), 0, false, false);
  assert(marker_event(&n, id, mouse, 1.0, &out) && out.key[0] == '`');
  assert(marker_event(&n, id | PLATFORM_MARKER_TEXT, mouse, 1.0, &out) && out.text[0] == '`');

  // A modifier released while unfocused does not stick.
  platform_modifier_press(2, 37);
  platform_modifier_press(4, 56);
  assert(platform_mods() == (CUB_MOD_CTRL | CUB_MOD_ALT));
  GfxEvent focus = { .type = WINDOW_FOCUS_OUT };
  assert(n.convert(&focus, mouse, 1.0, &out) && out.kind == CUB_EV_FOCUS && out.button == 0);
  assert(platform_mods() == 0, "focus loss clears modifiers");
  platform_modifier_release(2, 37);
  platform_modifier_release(4, 56);
  id = g_next_key_id;
  platform_key_event(30, 'a', 'a', 0, platform_mods(), 0, false, false);
  assert(marker_event(&n, id, mouse, 1.0, &out));
  assert(out.kind == CUB_EV_KEY && out.mods == 0 && out.key[0] == 'a');
  assert(marker_event(&n, id | PLATFORM_MARKER_TEXT, mouse, 1.0, &out));
  assert(out.kind == CUB_EV_TEXT && out.mods == 0 && out.text[0] == 'a');

  // Mouse: MOVE only while a button is held; focus loss forgets the button.
  GfxEvent motion = { .type = MOUSE_MOTION };
  motion.mouse.pos = { 30, 40 };
  assert(!n.convert(&motion, mouse, 1.0, &out));
  GfxEvent down = { .type = MOUSE_BUTTON_PRESSED };
  down.button.value = RIGHT;
  assert(n.convert(&down, mouse, 1.0, &out));
  assert(out.kind == CUB_EV_MOUSE_DOWN && out.button == 3 && out.x == 7 && out.y == 9);
  assert(n.convert(&motion, mouse, 1.0, &out));
  assert(out.kind == CUB_EV_MOUSE_MOVE && out.x == 30 && out.y == 40 && out.button == 3);
  GfxEvent focus_in = { .type = WINDOW_FOCUS_IN };
  assert(n.convert(&focus_in, mouse, 1.0, &out) && out.kind == CUB_EV_FOCUS && out.button == 1);
  assert(n.convert(&motion, mouse, 1.0, &out), "focus-in must not drop a held button");
  assert(out.kind == CUB_EV_MOUSE_MOVE && out.button == 3);
  GfxEvent focus_out = { .type = WINDOW_FOCUS_OUT };
  assert(n.convert(&focus_out, mouse, 1.0, &out) && out.kind == CUB_EV_FOCUS && out.button == 0);
  assert(!n.convert(&motion, mouse, 1.0, &out));

  GfxEvent resize = { .type = WINDOW_RESIZED };
  assert(n.convert(&resize, mouse, 1.0, &out) && out.kind == CUB_EV_RESIZE);

  GfxEvent scroll = { .type = MOUSE_SCROLL };
  scroll.delta.vector = { 1.5f, -2.0f };
  assert(n.convert(&scroll, mouse, 1.0, &out));
  assert(out.kind == CUB_EV_SCROLL && out.dx == 1.5f && out.dy == -2.0f && out.x == 7);
}

// AltGr (right Alt) is a character-level shifter, not Meta: it must neither report
// ALT nor suppress the text it produces. Left Alt stays Meta and suppresses text.
fn void test_event_altgr_is_not_alt() @test
{
  reset_key_path();
  EventNorm n;
  CubEvent out;
  GfxPoint mouse = { 0, 0 };

  // AltGr is tracked but is not Meta and produces no event on its own.
  platform_modifier_press(5, 100); // ALT_R / AltGr
  assert(platform_mods() == 0, "AltGr is not Meta");

  // AltGr + symbol: KEY and TEXT, no ALT bit.
  uint id = g_next_key_id;
  platform_key_event(100, '@', '@', 0, platform_mods(), 0, false, false);
  assert(marker_event(&n, id, mouse, 1.0, &out));
  assert(out.kind == CUB_EV_KEY && (out.mods & CUB_MOD_ALT) == 0 && out.key_len == 1 && out.key[0] == '@');
  assert(marker_event(&n, id | PLATFORM_MARKER_TEXT, mouse, 1.0, &out), "AltGr must not suppress text");
  assert(out.kind == CUB_EV_TEXT && out.text_len == 1 && out.text[0] == '@' && out.mods == 0);

  // AltGr + letter: the letter still arrives as KEY + TEXT, not M-letter.
  id = g_next_key_id;
  platform_key_event(16, 'q', 'q', 0, platform_mods(), 0, false, false);
  assert(marker_event(&n, id, mouse, 1.0, &out));
  assert(out.kind == CUB_EV_KEY && (out.mods & CUB_MOD_ALT) == 0 && out.key[0] == 'q');
  assert(marker_event(&n, id | PLATFORM_MARKER_TEXT, mouse, 1.0, &out));
  assert(out.kind == CUB_EV_TEXT && out.mods == 0 && out.text[0] == 'q');
  platform_modifier_release(5, 100);

  // Left Alt is Meta and suppresses text.
  platform_modifier_press(4, 56); // ALT_L
  assert((platform_mods() & CUB_MOD_ALT) != 0);
  id = g_next_key_id;
  platform_key_event(38, 'l', 'l', 0, platform_mods(), 0, false, false);
  assert(marker_event(&n, id, mouse, 1.0, &out));
  assert(out.kind == CUB_EV_KEY && (out.mods & CUB_MOD_ALT) != 0 && out.key[0] == 'l');
  assert(!marker_event(&n, id | PLATFORM_MARKER_TEXT, mouse, 1.0, &out), "text typed with left Alt held is dropped");
  platform_modifier_release(4, 56);
  platform_focus_lost();
}

fn void test_x11_mapping_event_layout() @test
{
  // Matches XMappingEvent in <X11/Xlib.h>: request, first_keycode and count are int.
  CubXMappingEvent ev;
  uptr base = (uptr)&ev;
  assert((uptr)&ev.request - base == (uptr)&ev.window - base + CULong::size);
  assert((uptr)&ev.first_keycode - base == (uptr)&ev.request - base + int::size);
  assert((uptr)&ev.count - base == (uptr)&ev.first_keycode - base + int::size);
}
