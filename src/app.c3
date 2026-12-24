module cub;
import std;

const int WINDOW_W = 900;
const int WINDOW_H = 600;

// Headless run for tests and scripts: creates and closes its own Lua state
// (and headless UI), loads lua/main.lua, then runs `script` with `args` as
// cub_args. Returns 0 on success, 1 on any error (reported on stderr).
fn int lua_run_batch(String script, String[] args, bool jit = true)
{
  sys_reset(true, null);
  defer sys_reset(false, null); // frees the in-memory clipboard between runs
  defer ts_reset_all();
  ui_open_headless();
  defer ui_close();

  LuaRt rt;
  defer rt.close();
  defer proc_shutdown();
  if (!rt.init(args, jit)) return 1;
  return rt.run_file(script) ? 0 : 1;
}

// Cap finite wait deadlines well below Duration's signed 64-bit nanosecond limit (~9.2e12 ms).
const double MAX_WAIT_MS = 1.0e11;

// Shortest wait until the next pending parse slice, Lua timer, key repeat, drop
// pump or delivery of program output. A pending parse only shortens the wait.
fn Duration state_wait_time(bool pending, double timer_ms, double repeat_ms, double drop_ms, double proc_ms = -1.0)
{
  Duration wait_for = pending ? time::us(100) : gfx::WAIT_FOREVER;
  double[4] deadlines = { timer_ms, repeat_ms, drop_ms, proc_ms };
  foreach (ms : deadlines)
  {
    if (!(ms >= 0.0)) continue; // skips negative and NaN
    double clamped = ms > MAX_WAIT_MS ? MAX_WAIT_MS : ms;
    Duration d = time::us((long)(clamped * 1000.0) + 1);
    if (wait_for == gfx::WAIT_FOREVER || d < wait_for) wait_for = d;
  }
  return wait_for;
}

fn int run_window(String[] args, Cli* cli)
{
  if (catch err = gfx::init("cub"))
  {
    io::eprintfn("cub: cannot initialise graphics: %s", err);
    return 1;
  }
  defer gfx::finalize();

  GfxWindow*? win = gfx::create_window("cub", 200, 200, WINDOW_W, WINDOW_H);
  if (catch err = win)
  {
    io::eprintfn("cub: cannot create window: %s", err);
    return 1;
  }
  defer win.destroy();
  win.set_dnd(true);

  // Mouse motion/enter/leave would flood gfx's 32-event queue; motion is
  // re-enabled only while a button is held (see EventNorm.normalize).
  win.set_disabled_events({ .mouse_motion, .mouse_raw_motion, .mouse_enter, .mouse_leave, .window_moved });

  sys_reset(false, win);
  defer platform_close();
  if (catch err = ui_open(win))
  {
    io::eprintfn("cub: cannot open ui: %s", err);
    return 1;
  }
  defer ui_close();

  // Startup errors are reported (stderr + echo line) and the window stays open
  // showing them; without a Lua dispatch function only CLOSE is handled (it quits).
  LuaRt rt;
  defer rt.close();
  defer proc_shutdown();
  proc_set_gui();
  quit_start();
  defer quit_stop();
  (void)rt.init(args, cli: cli);

  EventNorm norm;
  while (!sys_quit_requested())
  {
    if (treesit_has_pending())
    {
      (void)treesit_step(TS_SLICE_US_DEFAULT);
    }
    ui_take_fallbacks();
    if (ui_wants_redraw())
    {
      if (g_ui.r.sync_size(win))
      {
        CubEvent rev = { .kind = CUB_EV_RESIZE, .x = g_ui.r.fb_w, .y = g_ui.r.fb_h, .time_ms = cub_sys_now_ms() };
        rt.dispatch(&rev);
        if (sys_quit_requested()) break;
      }
      ui_draw(win);
    }

    // Wayland key repeat: fire when due and wake the wait no later than the next one.
    double repeat_ms = platform_repeat_wait_ms();
    if (repeat_ms == 0.0)
    {
      platform_repeat_fire();
      repeat_ms = platform_repeat_wait_ms();
    }

    // Async Wayland drop transfer: pump non-blockingly and bound wait_for while active.
    platform_wl_drop_pump();
    double drop_ms = platform_drop_wait_ms();

    double remaining = sys_timer_remaining_ms();
    double proc_ms = proc_delivery_wait_ms();
    Duration wait_for = state_wait_time(treesit_has_pending(), remaining, repeat_ms, drop_ms, proc_ms);
    // A frame lacked the fallback list: look again shortly. gfx::wake() from the
    // reading thread would be lost on Wayland when gfx::poll dispatches it.
    if (g_fallback.awaited && (wait_for == gfx::WAIT_FOREVER || wait_for > time::ms(5))) wait_for = time::ms(5);

    // Drain every queued event in arrival order before redrawing so fast typing never
    // drops keys or reorders them relative to mouse and focus events.
    if (!platform_queue_has_events())
    {
      // Output that is due must not skip reading the keys, and a wait too short
      // to reach the display's descriptor would.
      if (proc_ms == 0.0)
      {
        (void)gfx::poll();
      }
      else
      {
        (void)gfx::wait(wait_for);
      }
      platform_discard_gfx_events();
    }
    PlatformQueueItem item;
    while (platform_queue_pop(&item))
    {
      switch (item.kind)
      {
        case GFX:
          CubEvent cev;
          if (norm.normalize(win, &item.gfx, &cev)) rt.dispatch(&cev);
        case CUB:
          CubEvent cev = item.cub;
          cev.time_ms = cub_sys_now_ms();
          if (cev.kind == CUB_EV_RESIZE) event_resize_sync(win, &cev);
          rt.dispatch(&cev);
        case X11_KEY:
          CubEvent key_ev, text_ev;
          bool has_key, has_text;
          x11_translate_key(item.x11_key, &key_ev, &has_key, &text_ev, &has_text);
          double now = cub_sys_now_ms();
          if (has_key && !sys_quit_requested())
          {
            key_ev.time_ms = now;
            rt.dispatch(&key_ev);
          }
          if (has_text && !sys_quit_requested())
          {
            text_ev.time_ms = now;
            rt.dispatch(&text_ev);
          }
      }
      if (sys_quit_requested()) break;
      (void)gfx::poll();
      platform_discard_gfx_events();
    }
    CubEvent hover;
    if (!sys_quit_requested() && norm.hover(win, &hover)) rt.dispatch(&hover);

    if (!sys_quit_requested() && proc_take_due())
    {
      CubEvent cev = { .kind = CUB_EV_PROC, .time_ms = cub_sys_now_ms() };
      rt.dispatch(&cev);
    }

    if (!sys_quit_requested() && sys_timer_take_due())
    {
      CubEvent cev = { .kind = CUB_EV_TIMER, .time_ms = cub_sys_now_ms() };
      rt.dispatch(&cev);
    }
  }
  return 0;
}

// cub [args...]          window mode, see cli.c3; the files become cub_args
// cub --batch script.lua [args...]   headless: run the script, exit 0/1
// cub --screen [--socket PATH] [args...]  headless live screen session
fn int main(String[] args)
{
  if (args.len > 1 && args[1] == "--batch")
  {
    if (args.len < 3)
    {
      io::eprintfn("usage: cub --batch script.lua [args...]");
      return 1;
    }
    return lua_run_batch(args[2], args[3..]);
  }
  if (args.len > 1 && args[1] == "--screen")
  {
    return lua_run_screen_session(args[2..]);
  }
  return cli_run(args[1..]);
}
