module cub;
import std;

// Platform ABI (see api_types.c3): clock, quit flag, one-shot timer, window
// title, headless flag, clipboard, primary selection and pointer shape. State
// lives in globals because the ABI is a flat C API; the main loop (app.c3) reads
// it back through the sys_* helpers below. desktop.c3 does what std::gfx cannot.

bool g_headless;
bool g_quit;
GfxWindow* g_win;       // null when headless
double g_timer_at_ms;   // absolute now_ms deadline; <= 0 means no timer
bool g_fake_clock;
double g_fake_now_ms;
float g_display_scale = DISPLAY_SCALE_DEFAULT; // physical pixels per logical pixel

// Clipboard and primary selection. `mem` is the last text set through the ABI:
// the whole selection when headless and the fallback when the OS one is empty or
// unreadable. `read` caches the last OS read so the size-then-copy call pair of
// a get touches the OS once.
struct Selection
{
  char[] mem;
  char[] read;
  double read_at_ms;
}

const double SELECTION_STALE = -1.0e9;
const double SELECTION_CACHE_MS = 100.0;
Selection g_clip = { .read_at_ms = SELECTION_STALE };
Selection g_primary = { .read_at_ms = SELECTION_STALE };

int g_pointer_shape; // CUB_POINTER_*

fn void Selection.reset(&self)
{
  if (self.mem.len > 0) free(self.mem);
  if (self.read.len > 0) free(self.read);
  *self = { .read_at_ms = SELECTION_STALE };
}

fn void Selection.store(&self, char* text, long len)
{
  if (self.mem.len > 0) free(self.mem);
  self.mem = len > 0 ? mem::new_array(char, (usz)len) : {};
  if (len > 0) mem::copy(self.mem.ptr, text, (usz)len);
  self.read_at_ms = SELECTION_STALE; // the next get must see what we just wrote
}

// Whether the OS must be read again; drops the previous read when so.
fn bool Selection.stale(&self, double now)
{
  if (now - self.read_at_ms <= SELECTION_CACHE_MS && now >= self.read_at_ms) return false;
  if (self.read.len > 0) free(self.read);
  self.read = {};
  self.read_at_ms = now;
  return true;
}

// Returns the full length; copies only when it fits in `cap`.
fn long Selection.copy_out(&self, char* out, long cap)
{
  char[] src = self.read.len > 0 ? self.read : self.mem;
  if ((long)src.len <= cap && src.len > 0) mem::copy(out, src.ptr, src.len);
  return (long)src.len;
}

// Resets platform state for a fresh run (window or headless).
fn void sys_reset(bool headless, GfxWindow* win)
{
  g_headless = headless;
  g_win = win;
  g_quit = false;
  g_timer_at_ms = 0;
  g_fake_clock = false;
  g_fake_now_ms = 0;
  g_clip.reset();
  g_primary.reset();
  platform_queue_clear();
  g_pointer_shape = CUB_POINTER_ARROW;
  if (win != null) desktop_open(win);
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
  if (g_fake_clock) return g_fake_now_ms;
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
  g_clip.store(text, len);
  if (!g_headless)
  {
    GfxDataTransfer transfer = { .text = (String)g_clip.mem, .type = TEXT };
    if (catch gfx::write_clipboard(&transfer)) return CUB_E_IO;
  }
  return CUB_OK;
}

// Returns the full clipboard length; copies only when it fits in `cap`.
fn long cub_clip_get(char* out, long cap) @export("cub_clip_get")
{
  if (cap < 0 || (out == null && cap > 0)) return CUB_E_INVALID;
  if (!g_headless && g_clip.stale(cub_sys_now_ms()))
  {
    @pool()
    {
      if (try data = gfx::read_clipboard(tmem, TEXT))
      {
        if (data.text.len > 0) g_clip.read = mem::new_array(char, data.text.len);
        if (data.text.len > 0) mem::copy(g_clip.read.ptr, data.text.ptr, data.text.len);
      }
    };
  }
  return g_clip.copy_out(out, cap);
}

fn int cub_primary_set(char* text, long len) @export("cub_primary_set")
{
  if (len < 0 || (text == null && len > 0)) return CUB_E_INVALID;
  g_primary.store(text, len);
  if (g_primary.read.len > 0) free(g_primary.read);
  g_primary.read = {};
  if (g_win != null) desktop_primary_claim();
  return CUB_OK;
}

// Returns the full length of the primary selection; copies only when it fits in `cap`.
fn long cub_primary_get(char* out, long cap) @export("cub_primary_get")
{
  if (cap < 0 || (out == null && cap > 0)) return CUB_E_INVALID;
  if (g_win != null && g_primary.stale(cub_sys_now_ms())) g_primary.read = desktop_primary_read();
  return g_primary.copy_out(out, cap);
}

fn int cub_sys_set_pointer(int shape) @export("cub_sys_set_pointer")
{
  if (shape < CUB_POINTER_ARROW || shape > CUB_POINTER_RESIZE_V) return CUB_E_INVALID;
  g_pointer_shape = shape;
  if (g_win != null) desktop_pointer(g_win, shape);
  return CUB_OK;
}

fn float cub_sys_display_scale() @export("cub_sys_display_scale") => g_display_scale;

fn int cub_sys_window_info(CubWindowInfo* out) @export("cub_sys_window_info")
{
  if (out == null) return CUB_E_INVALID;
  if (g_win == null) return CUB_E_INVALID;
  if (!platform_window_info(g_win, out)) return CUB_E_INVALID;
  return CUB_OK;
}

fn int cub_sys_window_resize(int w, int h) @export("cub_sys_window_resize")
{
  if (w <= 0 || h <= 0) return CUB_E_INVALID;
  if (g_win == null) return CUB_OK;
  return platform_window_resize(g_win, w, h) ? CUB_OK : CUB_E_INVALID;
}

fn int cub_sys_window_set_state(int state) @export("cub_sys_window_set_state")
{
  if (state < CUB_WIN_NORMAL || state > CUB_WIN_FULLSCREEN) return CUB_E_INVALID;
  if (g_win == null) return CUB_OK;
  return platform_window_set_state(g_win, state) ? CUB_OK : CUB_E_INVALID;
}

fn int cub_sys_drop_put(char* data, long len) @export("cub_sys_drop_put")
{
  if (len < 0 || (data == null && len > 0)) return CUB_E_INVALID;
  platform_store_drop(data, len);
  return CUB_OK;
}

fn long cub_sys_drop_get(char* out, long cap) @export("cub_sys_drop_get")
{
  if (cap < 0 || (out == null && cap > 0)) return CUB_E_INVALID;
  return platform_drop_get(out, cap);
}

// Pure platform helpers (also exported for tests and Lua).
fn int cub_key_translate(uint keysym, uint base, uint latin, uint mods, uint composed, CubKeyResult* out) @export("cub_key_translate")
{
  if (out == null) return CUB_E_INVALID;
  return key_translate(keysym, base, latin, mods, composed, out);
}

fn long cub_uri_list_parse(char* data, long len, char* out, long cap) @export("cub_uri_list_parse")
{
  if (cap < 0 || (out == null && cap > 0)) return CUB_E_INVALID;
  return uri_list_parse(data, len, out, cap);
}

fn float cub_display_scale_from_wayland(int scale_120) @export("cub_display_scale_from_wayland")
{
  return display_scale_from_wayland(scale_120);
}

fn float cub_display_scale_from_xft(char* resources, long len) @export("cub_display_scale_from_xft")
{
  return display_scale_from_xft(resources, len);
}

fn int cub_scale_px(int logical, float display_scale) @export("cub_scale_px")
{
  return scale_px(logical, display_scale);
}

fn int cub_scale_coord(int logical, float display_scale) @export("cub_scale_coord")
{
  return scale_coord(logical, display_scale);
}
