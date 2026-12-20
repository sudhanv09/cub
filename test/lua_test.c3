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

fn void test_event_normalization() @test
{
  EventNorm n;
  CubEvent out;
  GfxPoint mouse = { 7, 9 };

  // Ctrl held: KEY carries the ctrl bit, TEXT is suppressed.
  GfxEvent ctrl = { .type = KEY_PRESSED };
  ctrl.key.value = CONTROL_L;
  assert(!n.convert(&ctrl, mouse, 1.0, &out), "modifier alone produces no event");
  GfxEvent ch = { .type = KEY_CHAR };
  ch.key_char.value = 'q';
  assert(!n.convert(&ch, mouse, 1.0, &out));
  GfxEvent key = { .type = KEY_PRESSED };
  key.key.value = Q;
  assert(n.convert(&key, mouse, 2.5, &out));
  assert(out.kind == CUB_EV_KEY && (out.mods & CUB_MOD_CTRL) != 0);
  assert(out.key_len == 1 && out.key[0] == 'q' && out.time_ms == 2.5);

  GfxEvent ctrl_up = { .type = KEY_RELEASED };
  ctrl_up.key.value = CONTROL_L;
  assert(!n.convert(&ctrl_up, mouse, 1.0, &out));
  ch.key_char.value = 0x20AC; // euro sign, 3 bytes
  assert(n.convert(&ch, mouse, 1.0, &out));
  assert(out.kind == CUB_EV_TEXT && out.text_len == 3 && out.mods == 0);
  assert(out.text[0] == (char)0xE2 && out.text[1] == (char)0x82 && out.text[2] == (char)0xAC);
  ch.key_char.value = 10;
  assert(!n.convert(&ch, mouse, 1.0, &out), "control characters are not text");

  key.key.value = PAGE_DOWN;
  assert(n.convert(&key, mouse, 1.0, &out));
  assert(out.key_len == 8 && out.key[0] == 'p');
  key.key.value = BACKTICK;
  assert(n.convert(&key, mouse, 1.0, &out) && out.key[0] == '`');
  key.key.value = WORLD1;
  assert(!n.convert(&key, mouse, 1.0, &out), "unnamed keys are dropped");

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
  GfxEvent focus = { .type = WINDOW_FOCUS_OUT };
  assert(n.convert(&focus, mouse, 1.0, &out) && out.kind == CUB_EV_FOCUS && out.button == 0);
  assert(!n.convert(&motion, mouse, 1.0, &out));

  GfxEvent scroll = { .type = MOUSE_SCROLL };
  scroll.delta.vector = { 1.5f, -2.0f };
  assert(n.convert(&scroll, mouse, 1.0, &out));
  assert(out.kind == CUB_EV_SCROLL && out.dx == 1.5f && out.dy == -2.0f && out.x == 7);
}
