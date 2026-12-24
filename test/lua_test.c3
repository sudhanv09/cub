module cub;
import std;
import libc;

// Runs every test/lua/test_*.lua headless through the runtime. scripts/test.sh sets
// CUB_TEST_QUICK and runs them itself, side by side.
fn void test_lua_scripts() @test
{
  if (libc::getenv("CUB_TEST_QUICK") != null) return;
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

// Pops the next platform CubEvent from the unified arrival-ordered queue.
fn bool pop_cub_event(CubEvent* out)
{
  PlatformQueueItem item;
  if (!platform_queue_pop(&item) || item.kind != CUB) return false;
  *out = item.cub;
  return true;
}

fn void reset_key_path()
{
  platform_focus_lost();
  platform_queue_clear();
}

fn void test_event_normalization() @test
{
  assert(g_win == null);
  reset_key_path();
  defer platform_queue_clear();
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
  assert(!n.convert(&raw_ch, mouse, 1.0, &out), "raw KEY_CHAR is ignored");

  // Ctrl held (reported by server state): KEY carries the ctrl bit, TEXT is suppressed.
  g_server_mods = x11_state_to_mods(1u << 2); // ControlMask
  assert((platform_mods() & CUB_MOD_CTRL) != 0);
  platform_key_event(37, 'q', 'q', 0, platform_mods(), 0, false, false);
  assert(pop_cub_event(&out));
  assert(out.kind == CUB_EV_KEY && (out.mods & CUB_MOD_CTRL) != 0);
  assert(out.key_len == 1 && out.key[0] == 'q');
  assert(!platform_queue_has_events(), "Ctrl suppresses text");
  g_server_mods = 0;

  // Without Ctrl the same key is KEY + TEXT; a non-ASCII keysym is text only.
  platform_key_event(24, 0x20ac, 0x20ac, 0, platform_mods(), 0, false, false);
  assert(pop_cub_event(&out));
  assert(out.kind == CUB_EV_TEXT && out.text_len == 3 && out.mods == 0);
  assert(out.text[0] == (char)0xE2 && out.text[1] == (char)0x82 && out.text[2] == (char)0xAC);
  assert(!platform_queue_has_events());

  // Control characters give no text (and no key).
  platform_key_event(28, 0x0a, 0x0a, 0, platform_mods(), 0, false, false);
  assert(!platform_queue_has_events(), "control characters are not text");
  platform_key_event(30, 0, 0, 0, platform_mods(), 0, false, false);
  assert(!platform_queue_has_events(), "unnamed keys are dropped");

  // Named keys.
  platform_key_event(117, 0xff56, 0xff56, 0, platform_mods(), 0, false, false);
  assert(pop_cub_event(&out));
  assert(out.kind == CUB_EV_KEY && out.key_len == 8 && out.key[0] == 'p');
  assert(!platform_queue_has_events());
  platform_key_event(41, '`', '`', 0, platform_mods(), 0, false, false);
  assert(pop_cub_event(&out) && out.kind == CUB_EV_KEY && out.key[0] == '`');
  assert(pop_cub_event(&out) && out.kind == CUB_EV_TEXT && out.text[0] == '`');

  // Focus loss clears cached server modifiers so nothing sticks while unfocused.
  g_server_mods = x11_state_to_mods((1u << 2) | (1u << 3)); // ControlMask | Mod1Mask
  assert(platform_mods() == (CUB_MOD_CTRL | CUB_MOD_ALT));
  GfxEvent focus = { .type = WINDOW_FOCUS_OUT };
  assert(n.convert(&focus, mouse, 1.0, &out) && out.kind == CUB_EV_FOCUS && out.button == 0);
  assert(platform_mods() == 0, "focus loss clears modifiers");
  platform_key_event(30, 'a', 'a', 0, platform_mods(), 0, false, false);
  assert(pop_cub_event(&out) && out.kind == CUB_EV_KEY && out.mods == 0 && out.key[0] == 'a');
  assert(pop_cub_event(&out) && out.kind == CUB_EV_TEXT && out.mods == 0 && out.text[0] == 'a');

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
extern fn uint test_xkb_state_update_mask(void* st, uint dep, uint lat, uint lock, uint dg, uint lg, uint lockg) @cname("xkb_state_update_mask");
extern fn void test_xkb_state_unref(void* st) @cname("xkb_state_unref");
extern fn void test_xkb_keymap_unref(void* km) @cname("xkb_keymap_unref");
extern fn void test_xkb_context_unref(void* ctx) @cname("xkb_context_unref");

// Right Alt follows the active layout: Alt_R/Meta on US sets CUB_MOD_ALT (Mod1),
// while ISO_Level3_Shift (AltGr) on German sets Mod5 and is not Meta.
fn void test_event_altgr_is_not_alt() @test
{
  reset_key_path();
  defer platform_queue_clear();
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
  platform_key_event(108, '@', '@', 0, xkb_state_to_mods(de_st), 0, false, false);
  assert(pop_cub_event(&out));
  assert(out.kind == CUB_EV_KEY && (out.mods & CUB_MOD_ALT) == 0 && out.key_len == 1 && out.key[0] == '@');
  assert(pop_cub_event(&out), "AltGr must not suppress text");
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
  platform_key_event(53, 'x', 'x', 0, xkb_state_to_mods(us_st), 0, false, false);
  assert(pop_cub_event(&out));
  assert(out.kind == CUB_EV_KEY && (out.mods & CUB_MOD_ALT) != 0 && out.key[0] == 'x');
  assert(!platform_queue_has_events(), "text typed with Alt_R held is dropped");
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

// Unified arrival-ordered queue: large bursts never drop events, and interleaved
// key, mouse and focus events stay in exact arrival order.
fn void test_platform_queue_burst_and_order() @test
{
  reset_key_path();
  defer platform_queue_clear();
  // 100 printable keys -> 200 events (KEY + TEXT), well past gfx's 32-slot limit.
  for (uint i = 0; i < 100; i++)
  {
    uint ch = 'a' + (i % 26);
    platform_key_event(30 + (i % 26), ch, ch, 0, 0, 0, false, false);
  }
  for (uint i = 0; i < 100; i++)
  {
    char expect = (char)('a' + (i % 26));
    CubEvent k, t;
    assert(pop_cub_event(&k) && k.kind == CUB_EV_KEY && k.key[0] == expect);
    assert(pop_cub_event(&t) && t.kind == CUB_EV_TEXT && t.text[0] == expect);
  }
  assert(!platform_queue_has_events());

  // Interleaved X11 key -> mouse press -> focus out -> X11 key release stay ordered.
  x11_on_repaint_cb(null, { 64, 0, -1, -1 }); // Alt_L press
  GfxEvent down = { .type = MOUSE_BUTTON_PRESSED };
  down.button.value = LEFT;
  platform_on_gfx_event(&down);
  GfxEvent fout = { .type = WINDOW_FOCUS_OUT };
  platform_on_gfx_event(&fout);
  x11_on_repaint_cb(null, { 64, 8, -2, -1 }); // Alt_L release

  PlatformQueueItem it;
  assert(platform_queue_pop(&it) && it.kind == X11_KEY && it.x11_key.keycode == 64 && it.x11_key.press);
  assert(platform_queue_pop(&it) && it.kind == GFX && it.gfx.type == MOUSE_BUTTON_PRESSED);
  assert(platform_queue_pop(&it) && it.kind == GFX && it.gfx.type == WINDOW_FOCUS_OUT);
  assert(platform_queue_pop(&it) && it.kind == X11_KEY && it.x11_key.keycode == 64 && !it.x11_key.press);
  assert(!platform_queue_has_events());

  // Consecutive resize events coalesce into one.
  GfxEvent rz = { .type = WINDOW_RESIZED };
  platform_on_gfx_event(&rz);
  platform_push_resize_event();
  GfxEvent mx = { .type = WINDOW_MAXIMIZED };
  platform_on_gfx_event(&mx);
  assert(platform_queue_pop(&it) && platform_queue_item_is_resize(&it));
  assert(!platform_queue_has_events(), "consecutive resizes coalesced");
}

// Wayland repeat re-translates the held key when modifiers or layout group change,
// honors xkb_keymap_key_repeats, and stops on window close or focus loss.
fn void test_wayland_repeat_retranslate() @test
{
  reset_key_path();
  defer platform_queue_clear();
  void* ctx = cub_xkb_context_new(0);
  assert(ctx != null);
  defer test_xkb_context_unref(ctx);
  TestXkbRuleNames names = { .layout = "us,ru" };
  void* km = test_xkb_keymap_new_from_names(ctx, &names, 0);
  assert(km != null);
  defer test_xkb_keymap_unref(km);
  void* st = test_xkb_state_new(km);
  assert(st != null);
  defer test_xkb_state_unref(st);

  wl_scan_layouts_from(km);
  int prev_rate, prev_delay;
  platform_repeat_set_info_for_test(25, 200, &prev_rate, &prev_delay);
  defer {
    platform_repeat_set_info_for_test(prev_rate, prev_delay, null, null);
    platform_repeat_clear();
  };

  // Hold Shift (keycode 50) + 'a' (keycode 38) -> initial repeat produces 'A' with SHIFT.
  test_xkb_state_update_key(st, 50, 1);
  uint kc_a = 38;
  assert(cub_xkb_keymap_key_repeats(km, kc_a) != 0);
  platform_key_event(kc_a, 'a', 'A', 0, xkb_state_to_mods(st), 0, false, true);
  platform_queue_clear();
  assert(g_repeat_active && g_repeat_kc == kc_a);

  // Release Shift while 'a' stays held -> re-translate gives lowercase 'a', mods=0.
  test_xkb_state_update_key(st, 50, 0);
  platform_repeat_retranslate(km, st);
  platform_repeat_fire();
  CubEvent k, t;
  assert(pop_cub_event(&k) && k.kind == CUB_EV_KEY && k.mods == 0 && k.key[0] == 'a');
  assert(pop_cub_event(&t) && t.kind == CUB_EV_TEXT && t.mods == 0 && t.text[0] == 'a');

  // Switch layout group to Russian (group 1) while 'a' (Cyrillic 'ф', U+0444) stays held.
  test_xkb_state_update_mask(st, 0, 0, 0, 0, 0, 1);
  platform_repeat_retranslate(km, st);
  platform_repeat_fire();
  assert(pop_cub_event(&t) && t.kind == CUB_EV_TEXT && t.text_len == 2);
  assert(t.text[0] == (char)0xD1 && t.text[1] == (char)0x84, "Russian ф after layout switch");

  // Window close stops repeat.
  EventNorm n;
  CubEvent out;
  GfxEvent close_ev = { .type = WINDOW_CLOSE };
  assert(n.convert(&close_ev, { 0, 0 }, 1.0, &out) && out.kind == CUB_EV_CLOSE);
  assert(!g_repeat_active, "window close stops repeat");

  // Non-repeatable key (Caps_Lock = 66) does not repeat according to XKB keymap.
  assert(cub_xkb_keymap_key_repeats(km, 66) == 0);
}

// Non-blocking Wayland drop pipe reader: multi-chunk delivery, text/plain file-URI
// gating, 1 MB cap, and total deadline cancellation without blocking.
fn void test_wayland_drop_nonblocking_and_gating() @test
{
  reset_key_path();
  defer {
    wl_drop_finish(false);
    platform_queue_clear();
    if (g_drop_mem.len > 0) { free(g_drop_mem); g_drop_mem = {}; }
  };

  // uri_list_all_file_uris gating for text/plain drops.
  String ok1 = "file:///tmp/a\r\n# comment\r\n\r\nfile:///tmp/b%20c\n";
  assert(uri_list_all_file_uris(ok1.ptr, (long)ok1.len));
  String bad1 = "see file:///tmp/a\n";
  assert(!uri_list_all_file_uris(bad1.ptr, (long)bad1.len));
  String bad2 = "file:///tmp/a\nnot a uri\n";
  assert(!uri_list_all_file_uris(bad2.ptr, (long)bad2.len));
  String bad3 = "# only comment\n\n";
  assert(!uri_list_all_file_uris(bad3.ptr, (long)bad3.len));

  // Helper to start an async pipe transfer directly.
  int[2] pfds;
  assert(posix::pipe(&pfds) == 0);
  int fl = cub_fcntl(pfds[0], 3 /* F_GETFL */);
  assert(fl >= 0 && cub_fcntl(pfds[0], 4 /* F_SETFL */, fl | 0x800 /* O_NONBLOCK */) == 0);
  g_wl_drop = { .fd = pfds[0], .offer = null, .is_plain_text = false, .deadline_ms = cub_sys_now_ms() + 2000.0 };

  // Empty pipe returns immediately without blocking.
  platform_wl_drop_pump();
  assert(g_wl_drop.fd >= 0 && !platform_queue_has_events());

  // Multi-chunk write completes on EOF and enqueues CUB_EV_DROP.
  String part1 = "file:///tmp/chunk";
  String part2 = "_ok.txt\r\n";
  assert((sz)libc::write(pfds[1], part1.ptr, part1.len) == part1.len);
  platform_wl_drop_pump();
  assert(g_wl_drop.fd >= 0 && !platform_queue_has_events());
  assert((sz)libc::write(pfds[1], part2.ptr, part2.len) == part2.len);
  libc::close(pfds[1]);
  platform_wl_drop_pump();
  assert(g_wl_drop.fd < 0, "pipe closed on EOF");
  CubEvent ev;
  assert(pop_cub_event(&ev) && ev.kind == CUB_EV_DROP);
  char[64] out;
  long got = platform_drop_get(&out, out.len);
  assert(got == 18 && ((String)out[:17]) == "/tmp/chunk_ok.txt");

  // text/plain with non-URI content does not emit CUB_EV_DROP.
  assert(posix::pipe(&pfds) == 0);
  fl = cub_fcntl(pfds[0], 3);
  assert(cub_fcntl(pfds[0], 4, fl | 0x800) == 0);
  g_wl_drop = { .fd = pfds[0], .offer = null, .is_plain_text = true, .deadline_ms = cub_sys_now_ms() + 2000.0 };
  String plain = "hello world\n";
  assert((sz)libc::write(pfds[1], plain.ptr, plain.len) == plain.len);
  libc::close(pfds[1]);
  platform_wl_drop_pump();
  assert(g_wl_drop.fd < 0 && !platform_queue_has_events());

  // Stalled source past total deadline is cancelled without blocking.
  assert(posix::pipe(&pfds) == 0);
  fl = cub_fcntl(pfds[0], 3);
  assert(cub_fcntl(pfds[0], 4, fl | 0x800) == 0);
  g_wl_drop = { .fd = pfds[0], .offer = null, .is_plain_text = false, .deadline_ms = cub_sys_now_ms() - 1.0 };
  platform_wl_drop_pump();
  libc::close(pfds[1]);
  assert(g_wl_drop.fd < 0 && !platform_queue_has_events());
}

// Compose: intermediate consumed keys emit neither KEY nor TEXT; completed Compose
// emits TEXT only (including multi-codepoint UTF-8 strings).
fn void test_compose_suppresses_key_and_supports_utf8() @test
{
  reset_key_path();
  defer platform_queue_clear();

  // Intermediate key of Compose (consumed = true) emits nothing.
  platform_key_event(38, 'a', 'a', 0, 0, 0, true, false);
  assert(!platform_queue_has_events(), "consumed compose key emits neither KEY nor TEXT");

  // Multi-codepoint UTF-8 Compose result emits TEXT only (no KEY).
  String multi = "e\xcc\x81!";
  platform_key_event(26, 'e', 'e', 0, 0, 0, false, false, multi.ptr, (int)multi.len);
  CubEvent ev;
  assert(pop_cub_event(&ev) && ev.kind == CUB_EV_TEXT && ev.text_len == (int)multi.len);
  assert(((String)ev.text[:ev.text_len]) == multi);
  assert(!platform_queue_has_events(), "no KEY event alongside composed UTF-8");
}
