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

  // Ctrl held (reported by server state): KEY carries the ctrl bit, TEXT is suppressed.
  g_server_mods = x11_state_to_mods(1u << 2); // ControlMask
  assert((platform_mods() & CUB_MOD_CTRL) != 0);
  uint id = g_next_key_id;
  platform_key_event(37, 'q', 'q', 0, platform_mods(), 0, false, false);
  assert(g_next_key_id == id + 1, "one key record");
  assert(marker_event(&n, id, mouse, 2.5, &out));
  assert(out.kind == CUB_EV_KEY && (out.mods & CUB_MOD_CTRL) != 0);
  assert(out.key_len == 1 && out.key[0] == 'q' && out.time_ms == 2.5);
  assert(!marker_event(&n, id | PLATFORM_MARKER_TEXT, mouse, 2.5, &out), "Ctrl suppresses text");
  g_server_mods = 0;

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

  // Focus loss clears cached server modifiers so nothing sticks while unfocused.
  g_server_mods = x11_state_to_mods((1u << 2) | (1u << 3)); // ControlMask | Mod1Mask
  assert(platform_mods() == (CUB_MOD_CTRL | CUB_MOD_ALT));
  GfxEvent focus = { .type = WINDOW_FOCUS_OUT };
  assert(n.convert(&focus, mouse, 1.0, &out) && out.kind == CUB_EV_FOCUS && out.button == 0);
  assert(platform_mods() == 0, "focus loss clears modifiers");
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

struct TestXkbRuleNames
{
  ZString rules;
  ZString model;
  ZString layout;
  ZString variant;
  ZString options;
}

extern fn void* test_xkb_keymap_new_from_names(void* ctx, TestXkbRuleNames* names, int flags) @cname("xkb_keymap_new_from_names");
extern fn void* test_xkb_state_new(void* km) @cname("xkb_state_new");
extern fn uint test_xkb_state_update_key(void* st, uint kc, int dir) @cname("xkb_state_update_key");
extern fn void test_xkb_state_unref(void* st) @cname("xkb_state_unref");
extern fn void test_xkb_keymap_unref(void* km) @cname("xkb_keymap_unref");
extern fn void test_xkb_context_unref(void* ctx) @cname("xkb_context_unref");

// Right Alt follows the active layout: Alt_R/Meta on US sets CUB_MOD_ALT (Mod1),
// while ISO_Level3_Shift (AltGr) on German sets Mod5 and is not Meta.
fn void test_event_altgr_is_not_alt() @test
{
  reset_key_path();
  EventNorm n;
  CubEvent out;
  GfxPoint mouse = { 0, 0 };

  // X11 core masks: Mod5Mask (bit 7) is AltGr and is not Meta; Mod1Mask (bit 3) is Alt.
  assert(x11_state_to_mods(1u << 7) == 0, "X11 Mod5Mask (AltGr) is not Meta");
  assert(x11_state_to_mods(1u << 3) == CUB_MOD_ALT, "X11 Mod1Mask is Meta");
  assert(x11_state_to_mods((1u << 0) | (1u << 2) | (1u << 3) | (1u << 6) | (1u << 7))
    == (CUB_MOD_SHIFT | CUB_MOD_CTRL | CUB_MOD_ALT | CUB_MOD_SUPER));

  // Real XKB keymaps: physical Right Alt (evdev 100 -> XKB keycode 108).
  void* ctx = cub_xkb_context_new(0);
  assert(ctx != null);
  defer test_xkb_context_unref(ctx);

  // German layout: keycode 108 is ISO_Level3_Shift (AltGr / Mod5) -> not Meta.
  TestXkbRuleNames de_names = { .layout = "de" };
  void* de_km = test_xkb_keymap_new_from_names(ctx, &de_names, 0);
  assert(de_km != null);
  defer test_xkb_keymap_unref(de_km);
  void* de_st = test_xkb_state_new(de_km);
  assert(de_st != null);
  defer test_xkb_state_unref(de_st);
  test_xkb_state_update_key(de_st, 108, 1); // press Right Alt (AltGr)
  assert(xkb_state_to_mods(de_st) == 0, "de Right Alt (ISO_Level3_Shift) is not Meta");

  // AltGr + symbol: KEY and TEXT, no ALT bit.
  uint id = g_next_key_id;
  platform_key_event(108, '@', '@', 0, xkb_state_to_mods(de_st), 0, false, false);
  assert(marker_event(&n, id, mouse, 1.0, &out));
  assert(out.kind == CUB_EV_KEY && (out.mods & CUB_MOD_ALT) == 0 && out.key_len == 1 && out.key[0] == '@');
  assert(marker_event(&n, id | PLATFORM_MARKER_TEXT, mouse, 1.0, &out), "AltGr must not suppress text");
  assert(out.kind == CUB_EV_TEXT && out.text_len == 1 && out.text[0] == '@' && out.mods == 0);
  test_xkb_state_update_key(de_st, 108, 0);

  // US layout: keycode 108 is Alt_R (Mod1) -> Meta.
  TestXkbRuleNames us_names = { .layout = "us" };
  void* us_km = test_xkb_keymap_new_from_names(ctx, &us_names, 0);
  assert(us_km != null);
  defer test_xkb_keymap_unref(us_km);
  void* us_st = test_xkb_state_new(us_km);
  assert(us_st != null);
  defer test_xkb_state_unref(us_st);
  test_xkb_state_update_key(us_st, 108, 1); // press Alt_R
  assert(xkb_state_to_mods(us_st) == CUB_MOD_ALT, "us Right Alt (Alt_R) is Meta");
  id = g_next_key_id;
  platform_key_event(53, 'x', 'x', 0, xkb_state_to_mods(us_st), 0, false, false);
  assert(marker_event(&n, id, mouse, 1.0, &out));
  assert(out.kind == CUB_EV_KEY && (out.mods & CUB_MOD_ALT) != 0 && out.key[0] == 'x');
  assert(!marker_event(&n, id | PLATFORM_MARKER_TEXT, mouse, 1.0, &out), "text typed with Alt_R held is dropped");
  test_xkb_state_update_key(us_st, 108, 0);
  assert(xkb_state_to_mods(us_st) == 0);

  // Left Alt (keycode 64) is Meta on both layouts.
  test_xkb_state_update_key(de_st, 64, 1);
  assert(xkb_state_to_mods(de_st) == CUB_MOD_ALT, "de Left Alt is Meta");
  test_xkb_state_update_key(de_st, 64, 0);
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
