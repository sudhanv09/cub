module cub;
import std;

// Platform ABI (see api_types.c3): clock, quit flag, one-shot timer, window
// title, headless flag and clipboard. State lives in globals because the ABI
// is a flat C API; the main loop (app.c3) reads it back through the sys_*
// helpers below.

bool g_headless;
bool g_quit;
GfxWindow* g_win;       // null when headless
double g_timer_at_ms;   // absolute now_ms deadline; <= 0 means no timer

// Clipboard. g_clip_mem is the last text set through cub_clip_set: the whole
// clipboard when headless and the fallback when the OS clipboard is empty or
// unreadable. g_clip_read caches the last OS read so the size-then-copy call
// pair of cub_clip_get touches the OS once.
char[] g_clip_mem;
char[] g_clip_read;
double g_clip_read_at_ms = -1.0e9;
const double CLIP_CACHE_MS = 100.0;

// Resets platform state for a fresh run (window or headless).
fn void sys_reset(bool headless, GfxWindow* win)
{
  g_headless = headless;
  g_win = win;
  g_quit = false;
  g_timer_at_ms = 0;
  if (g_clip_mem.len > 0) free(g_clip_mem);
  if (g_clip_read.len > 0) free(g_clip_read);
  g_clip_mem = {};
  g_clip_read = {};
  g_clip_read_at_ms = -1.0e9;
}

fn bool sys_quit_requested() => g_quit;

// Milliseconds until the timer is due (0 when overdue), or -1 when none is set.
fn double sys_timer_remaining_ms()
{
  if (g_timer_at_ms <= 0) return -1.0;
  double rem = g_timer_at_ms - cub_sys_now_ms();
  return rem > 0 ? rem : 0;
}

// True once, when the timer is due; clears it so Lua can arm a new one.
fn bool sys_timer_take_due()
{
  if (g_timer_at_ms <= 0 || cub_sys_now_ms() < g_timer_at_ms) return false;
  g_timer_at_ms = 0;
  return true;
}

fn double cub_sys_now_ms() @export("cub_sys_now_ms")
{
  return (double)(ulong)clock::now() / 1.0e6;
}

fn void cub_sys_quit() @export("cub_sys_quit")
{
  g_quit = true;
}

// Arms the single one-shot timer to fire `ms` milliseconds from now; a later
// call replaces it. ms <= 0 cancels.
fn void cub_sys_set_timer(double ms) @export("cub_sys_set_timer")
{
  g_timer_at_ms = ms > 0 ? cub_sys_now_ms() + ms : 0;
}

fn int cub_sys_set_title(char* text, long len) @export("cub_sys_set_title")
{
  if (len < 0 || (text == null && len > 0)) return CUB_E_INVALID;
  if (g_win == null) return CUB_OK;
  g_win.set_name((String)text[:len]);
  return CUB_OK;
}

fn int cub_sys_headless() @export("cub_sys_headless")
{
  return g_headless ? 1 : 0;
}

fn int cub_clip_set(char* text, long len) @export("cub_clip_set")
{
  if (len < 0 || (text == null && len > 0)) return CUB_E_INVALID;
  if (g_clip_mem.len > 0) free(g_clip_mem);
  g_clip_mem = len > 0 ? mem::new_array(char, (usz)len) : {};
  if (len > 0) mem::copy(g_clip_mem.ptr, text, (usz)len);
  g_clip_read_at_ms = -1.0e9; // the next get must see what we just wrote
  if (!g_headless)
  {
    GfxDataTransfer transfer = { .text = (String)g_clip_mem, .type = TEXT };
    if (catch gfx::write_clipboard(&transfer)) return CUB_E_IO;
  }
  return CUB_OK;
}

// Returns the full clipboard length; copies only when it fits in `cap`.
fn long cub_clip_get(char* out, long cap) @export("cub_clip_get")
{
  if (cap < 0 || (out == null && cap > 0)) return CUB_E_INVALID;
  char[] src = g_clip_mem;
  if (!g_headless)
  {
    double now = cub_sys_now_ms();
    if (now - g_clip_read_at_ms > CLIP_CACHE_MS || now < g_clip_read_at_ms)
    {
      if (g_clip_read.len > 0) free(g_clip_read);
      g_clip_read = {};
      @pool()
      {
        if (try data = gfx::read_clipboard(tmem, TEXT))
        {
          if (data.text.len > 0) g_clip_read = mem::new_array(char, data.text.len);
          if (data.text.len > 0) mem::copy(g_clip_read.ptr, data.text.ptr, data.text.len);
        }
      };
      g_clip_read_at_ms = now;
    }
    if (g_clip_read.len > 0) src = g_clip_read;
  }
  if ((long)src.len <= cap && src.len > 0) mem::copy(out, src.ptr, src.len);
  return (long)src.len;
}
