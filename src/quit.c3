module cub;
import std, std::thread, std::atomic, libc;
import std::gfx::x11 @public;

// ============================================================================
// C-g while Lua is stuck (experiment).
//
// A watchdog thread sees one lua_pcall running for QUIT_AFTER_TICKS ticks and
// signals the main thread, whose handler sets a one-shot count hook, as
// luajit.c does for Ctrl-C. (lua_sethook straight from another thread loses
// about 1 hook in 600: it races with the VM's own writes.) The hook runs on
// the main thread between two bytecodes: it moves pending window events into
// the queue, and when a C-g is among them takes it out and raises an error in Lua.
// Compiled loops see the hook only when LuaJIT has LUAJIT_ENABLE_CHECKHOOK.
//
// Which code may be stopped is in CubQuit.allow, set by lua/quit.lua.
// ============================================================================

const int QUIT_AFTER_TICKS = 5;
const int QUIT_TICK_MS = 100;
const int QUIT_GRACE = 10000; // instructions for cleanup after the first raise, before raising at each one
const int QUIT_STUCK_LUA = 200000; // hook calls (~100M instructions) before breaking an infinite loop inside @lua/ while open
const int LUA_MASKCOUNT = 8;
const CInt SIGURG = 23;
const String QUIT_EXEMPT = "@lua/quit.lua"; // never interrupted, so it can hand control back

struct LuaDebug
{
  int event;
  ZString name, namewhat, what, source;
  int currentline, nups, linedefined, lastlinedefined;
  char[60] short_src;
  int i_ci;
}

alias LuaHook = fn void(LuaState* l, LuaDebug* ar);
alias QuitSignalFn = fn void(CInt sig);

extern fn int lua_sethook(LuaState* l, LuaHook func, int mask, int count);
extern fn int lua_getinfo(LuaState* l, ZString what, LuaDebug* ar);
extern fn int lua_getstack(LuaState* l, int level, LuaDebug* ar);
extern fn void* quit_signal(CInt sig, QuitSignalFn func) @cname("signal");
extern fn ulong quit_pthread_self() @cname("pthread_self");
extern fn CInt quit_pthread_kill(ulong t, CInt sig) @cname("pthread_kill");

struct CubQuit // mirrored in lua/quit.lua
{
  int allow;    // 1: may be stopped; 0: closed (never interrupted); -1: edit (never interrupted)
  int quitting; // a quit is being raised
  int again;    // reserved / unused (kept for struct layout stability)
  int presses;  // C-g seen during this event
  int raised;   // times the current quit was raised
  int waited;   // hook calls spent waiting for code that may be stopped
  char[256] msg;
}

CubQuit g_quit_state;
LuaState* g_quit_l;
Atomic{uint} g_quit_serial; // odd while Lua runs
Atomic{uint} g_quit_stuck;  // the serial the watchdog signals for
Atomic{int} g_quit_asleep;
Atomic{int} g_quit_stop;
bool g_quit_armed;
bool g_quit_test;
double g_quit_polled;
Thread g_quit_thread;
bool g_quit_watched;
ulong g_quit_main;
Mutex g_quit_lock;
ConditionVariable g_quit_cond;

fn CubQuit* cub_quit_state() @export("cub_quit_state") => &g_quit_state;

// Tests only: acts as if C-g was seen after `count` more instructions; 0 takes that back.
fn void cub_quit_test(int count) @export("cub_quit_test")
{
  g_quit_test = count > 0;
  quit_disarm();
  if (count > 0) quit_arm(count);
}

fn void quit_arm(int count)
{
  g_quit_armed = true;
  lua_sethook(g_quit_l, &quit_hook, LUA_MASKCOUNT, count);
}

fn void quit_disarm()
{
  g_quit_armed = false;
  lua_sethook(g_quit_l, null, 0, 0);
}

// Around every lua_pcall.
fn void quit_begin(LuaState* l)
{
  g_quit_l = l;
  g_quit_state.allow = 0;
  g_quit_state.quitting = 0;
  g_quit_state.again = 0;
  g_quit_state.presses = 0;
  g_quit_serial.add(1);
  if (g_quit_asleep.load() != 0)
  {
    g_quit_lock.lock();
    g_quit_asleep.store(0);
    g_quit_cond.signal();
    g_quit_lock.unlock();
  }
}

fn void quit_end()
{
  g_quit_serial.add(1);
  if (g_quit_armed) quit_disarm();
  if (g_quit_state.presses > 0)
  {
    ZString msg = (ZString)&g_quit_state.msg;
    io::eprintfn("cub: %s", msg);
    cub_ui_set_echo((char*)msg, (long)msg.len(), 1);
  }
}

fn void quit_on_signal(CInt sig)
{
  uint s = g_quit_serial.load();
  if ((s & 1) != 0 && s == g_quit_stuck.load() && g_quit_state.quitting == 0) quit_arm(1);
}

fn int quit_watch(void* arg)
{
  uint seen;
  int held, idle;
  while (g_quit_stop.load() == 0)
  {
    uint s = g_quit_serial.load();
    held = s == seen ? held + 1 : 0;
    idle = s == seen && (s & 1) == 0 ? idle + 1 : 0;
    seen = s;
    if ((s & 1) != 0 && held >= QUIT_AFTER_TICKS)
    {
      g_quit_stuck.store(s);
      quit_pthread_kill(g_quit_main, SIGURG);
    }
    if (idle > 10)
    {
      // No timer wakeups while cub idles: the next event wakes this thread.
      g_quit_lock.lock();
      g_quit_asleep.store(1);
      while (g_quit_asleep.load() != 0 && g_quit_serial.load() == s && g_quit_stop.load() == 0)
      {
        g_quit_cond.wait(&g_quit_lock);
      }
      g_quit_asleep.store(0);
      g_quit_lock.unlock();
      idle = 0;
    }
    thread::sleep_ms(QUIT_TICK_MS);
  }
  return 0;
}

fn void quit_start()
{
  g_quit_main = quit_pthread_self();
  quit_signal(SIGURG, &quit_on_signal);
  g_quit_stop.store(0);
  (void)g_quit_lock.init();
  (void)g_quit_cond.init();
  if (catch g_quit_thread.create(&quit_watch, null)) return;
  g_quit_watched = true;
}

fn void quit_stop()
{
  if (!g_quit_watched) return;
  g_quit_lock.lock();
  g_quit_stop.store(1);
  g_quit_cond.signal();
  g_quit_lock.unlock();
  g_quit_thread.join();
  g_quit_watched = false;
}

fn bool quit_is_key(PlatformQueueItem* it)
{
  if (it.kind == CUB)
  {
    return it.cub.kind == CUB_EV_KEY && it.cub.mods == CUB_MOD_CTRL && it.cub.key_len == 1 && it.cub.key[0] == 'g';
  }
  if (it.kind != X11_KEY || !it.x11_key.press || x11::ctx.display == null) return false;
  if (x11_state_to_mods(it.x11_key.state) != CUB_MOD_CTRL) return false;
  int group = (int)((it.x11_key.state >> 13) & 3);
  if (group < 4 && !g_x11_group_latin[group] && g_x11_latin_group >= 0) group = g_x11_latin_group;
  return x11::xkbKeycodeToKeysym(x11::ctx.display, (x11::KeyCode)(char)it.x11_key.keycode, group, 0) == 'g';
}

// Reads the window's events into the queue and takes the first C-g out of it.
fn bool quit_take_key()
{
  if (g_win != null)
  {
    (void)gfx::poll();
    platform_discard_gfx_events();
  }
  g_quit_polled = cub_sys_now_ms();
  for (sz i = g_ev_head; i < g_ev_len; i++)
  {
    if (!quit_is_key(&g_ev_buf[i])) continue;
    for (sz k = i + 1; k < g_ev_len; k++) g_ev_buf[k - 1] = g_ev_buf[k];
    g_ev_len--;
    return true;
  }
  return false;
}

// "Quit: NAME (FILE:LINE)": the innermost function that is not cub's own, else the innermost.
fn void quit_describe(LuaState* l)
{
  LuaDebug ar;
  int level = 0;
  for (int i = 0; i < 50 && lua_getstack(l, i, &ar) != 0; i++)
  {
    lua_getinfo(l, "S", &ar);
    if (ar.source.str_view().starts_with("@lua/") || ar.short_src[0] == '[' && ar.short_src[1] != 's') continue;
    level = i;
    break;
  }
  if (lua_getstack(l, level, &ar) == 0) return;
  lua_getinfo(l, "nSl", &ar);
  ZString name = ar.name != null ? ar.name : (ZString)"a function";
  (void)io::bprintf(g_quit_state.msg[:255], "Quit: %s (%s:%d)\0", name, (ZString)&ar.short_src, ar.currentline);
}

fn void quit_hook(LuaState* l, LuaDebug* ar)
{
  CubQuit* q = &g_quit_state;
  bool pressed = g_quit_test;
  g_quit_test = false;
  if (!pressed && (q.quitting == 0 || cub_sys_now_ms() - g_quit_polled > 50.0)) pressed = quit_take_key();
  if (pressed)
  {
    if (q.quitting == 0) q.raised = q.waited = 0;
    q.quitting = 1;
    q.presses++;
    quit_describe(l);
  }
  if (q.quitting == 0)
  {
    quit_disarm(); // the watchdog sets it again
    return;
  }
  // table.remove and a few others are bytecode too ("[builtin:remove]"): their caller counts.
  int level = 0;
  do
  {
    lua_getinfo(l, "S", ar);
  }
  while (((ZString)&ar.short_src).str_view().starts_with("[builtin:") && lua_getstack(l, ++level, ar) != 0);
  String source = ar.source.str_view();
  // Cub's own @lua/ functions and closed/edit regions (allow <= 0) are never interrupted by
  // impatient repeated C-g presses, so they never leave editor state half changed. Wait until
  // execution returns to open package/user code, with only a high safety threshold if cub's
  // own @lua/ code is genuinely stuck in an infinite loop while open.
  bool in_ours = source.starts_with("@lua/");
  if (source == QUIT_EXEMPT || q.allow <= 0 || (in_ours && q.waited < QUIT_STUCK_LUA))
  {
    quit_arm(q.waited++ < 100000 ? 1 : 1000);
    return;
  }
  quit_arm(q.raised++ == 0 ? QUIT_GRACE : 1);
  lua_pushstring(l, (ZString)&q.msg);
  lua_error(l);
}
