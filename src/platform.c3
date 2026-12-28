module cub;
import std;
import libc;
import std::gfx @public;
import std::gfx::wl @public;
import std::gfx::x11 @public;

// Platform layer beyond what std::gfx offers: display scale (fractional-scale-v1 /
// viewporter on Wayland, Xft.dpi on X11), XKB key translation with Compose, window
// state and geometry, file drops, and the full-buffer blit used when a Wayland buffer
// is larger than the logical surface.

extern fn uint cub_xkb_state_key_get_level(void* state, uint key, uint layout) @cname("xkb_state_key_get_level");
extern fn int cub_xkb_state_mod_name_is_active(void* state, ZString name, uint type) @cname("xkb_state_mod_name_is_active");
extern fn int cub_xkb_keymap_num_levels_for_key(void* keymap, uint key, uint layout) @cname("xkb_keymap_num_levels_for_key");
extern fn int cub_xkb_keymap_num_layouts(void* keymap) @cname("xkb_keymap_num_layouts");
extern fn int cub_xkb_keymap_key_repeats(void* keymap, uint key) @cname("xkb_keymap_key_repeats");
extern fn void* cub_xkb_compose_state_new(void* table, int flags) @cname("xkb_compose_state_new");
extern fn void cub_xkb_compose_state_unref(void* state) @cname("xkb_compose_state_unref");
extern fn void cub_xkb_compose_state_reset(void* state) @cname("xkb_compose_state_reset");
extern fn int cub_xkb_compose_state_get_utf8(void* state, char* buf, usz size) @cname("xkb_compose_state_get_utf8");
extern fn void* cub_xkb_context_new(int flags) @cname("xkb_context_new");
extern fn void cub_xkb_context_unref(void* ctx) @cname("xkb_context_unref");
extern fn void* cub_xkb_compose_table_new_from_locale(void* ctx, ZString locale, int flags) @cname("xkb_compose_table_new_from_locale");
extern fn void cub_xkb_compose_table_unref(void* table) @cname("xkb_compose_table_unref");

// Xlib XKB entry points absent from std::gfx's bindings.
extern fn CULong cub_xkb_lookup_keysym(x11::XDisplay* d, x11::KeyCode kc, uint modifiers, uint* mods_ret, CULong* sym_ret) @cname("XkbLookupKeySym");
extern fn int cub_x_refresh_keyboard_mapping(void* event) @cname("XRefreshKeyboardMapping");
extern fn CInt cub_fcntl(CInt fd, CInt cmd, ...) @cname("fcntl");

const sz PLATFORM_DROP_MAX_BYTES = 1024 * 1024; // 1 MB limit for drop payloads
const double PLATFORM_DROP_DEADLINE_MS = 2000.0; // total deadline for async Wayland drop read

// ---------------------------------------------------------------------------
// Shared state
// ---------------------------------------------------------------------------

int g_win_state = CUB_WIN_NORMAL; // compositor/WM reported: CUB_WIN_*
int g_normal_w = 900;             // last normal (not maximized/fullscreen) logical size
int g_normal_h = 600;
uint g_server_mods;               // authoritative CUB_MOD_* reported by Wayland XKB / X11 server

char[] g_drop_mem;                // pending NUL-separated dropped paths

// Unified arrival-ordered platform event queue (dynamically grown; no fixed-size
// drops and no separate X11 key drain that could reorder keys past FocusOut/mouse).
struct X11KeyRecord
{
  uint keycode;
  uint state;
  bool press;
}

enum PlatformQueueKind
{
  GFX,
  CUB,
  X11_KEY,
}

struct PlatformQueueItem
{
  PlatformQueueKind kind;
  GfxEvent gfx;
  CubEvent cub;
  X11KeyRecord x11_key;
}

PlatformQueueItem* g_ev_buf;
sz g_ev_len;
sz g_ev_cap;
sz g_ev_head;

// Wayland client-side repeat (the compositor only reports rate/delay).
bool g_repeat_active;
uint g_repeat_kc;
double g_repeat_next_ms;
bool g_repeat_has_key;
bool g_repeat_has_text;
CubEvent g_repeat_key;
CubEvent g_repeat_text;

// Shared Compose state (Wayland and X11); dead keys and Compose sequences.
void* g_compose_state;

// ---------------------------------------------------------------------------
// Unified arrival-ordered event queue
// ---------------------------------------------------------------------------

fn bool platform_queue_item_is_resize(PlatformQueueItem* it)
{
  if (it.kind == CUB) return it.cub.kind == CUB_EV_RESIZE;
  if (it.kind == GFX)
  {
    return it.gfx.type == WINDOW_RESIZED || it.gfx.type == WINDOW_MAXIMIZED || it.gfx.type == WINDOW_RESTORED;
  }
  return false;
}

fn void platform_queue_push(PlatformQueueItem item)
{
  if (g_ev_len > g_ev_head && platform_queue_item_is_resize(&item) && platform_queue_item_is_resize(&g_ev_buf[g_ev_len - 1]))
  {
    g_ev_buf[g_ev_len - 1] = item;
    if (on_wayland()) wl::ctx.woken = true;
    return;
  }
  if (g_ev_len == g_ev_cap)
  {
    sz next_cap = g_ev_cap == 0 ? 64 : g_ev_cap * 2;
    PlatformQueueItem* next = (PlatformQueueItem*)libc::realloc(g_ev_buf, (usz)next_cap * PlatformQueueItem::size);
    if (next == null) return;
    g_ev_buf = next;
    g_ev_cap = next_cap;
  }
  g_ev_buf[g_ev_len++] = item;
  if (on_wayland()) wl::ctx.woken = true;
}

fn void platform_queue_push_cub(CubEvent ev)
{
  platform_queue_push({ .kind = CUB, .cub = ev });
}

fn bool platform_queue_has_events() @inline => g_ev_head < g_ev_len;

fn bool platform_queue_pop(PlatformQueueItem* out)
{
  if (g_ev_head >= g_ev_len) return false;
  *out = g_ev_buf[g_ev_head++];
  if (g_ev_head >= g_ev_len)
  {
    g_ev_len = 0;
    g_ev_head = 0;
  }
  return true;
}

fn void platform_queue_clear()
{
  if (g_ev_buf != null) libc::free(g_ev_buf);
  g_ev_buf = null;
  g_ev_len = 0;
  g_ev_cap = 0;
  g_ev_head = 0;
}

fn void platform_on_gfx_event(GfxEvent* event)
{
  if (event == null) return;
  platform_queue_push({ .kind = GFX, .gfx = *event });
}

// gfx::wait and gfx::poll re-enable gfx's own 32-slot queue on every call.
// Every event has already reached platform_on_gfx_event, so discard its copy.
fn void platform_discard_gfx_events()
{
  gfx::event_queue_flush();
  gfx::set_queue_events(false);
}

fn void platform_push_drop_event()
{
  CubEvent ev = { .kind = CUB_EV_DROP };
  platform_queue_push_cub(ev);
}

fn void platform_push_resize_event()
{
  CubEvent ev = { .kind = CUB_EV_RESIZE, .x = g_ui.r.fb_w, .y = g_ui.r.fb_h };
  platform_queue_push_cub(ev);
  ui_mark_resized();
}

// ---------------------------------------------------------------------------
// Modifiers (single authoritative source: Wayland XKB state / X11 event state)
// ---------------------------------------------------------------------------

const uint XKB_STATE_MODS_EFFECTIVE = 1u << 3;

// True for pure modifier/lock/group-switch keysyms that do not emit key/text events
// and should not feed Compose.
fn bool is_modifier_sym(uint sym)
{
  switch (sym)
  {
    case 0xffe1: // Shift_L
    case 0xffe2: // Shift_R
    case 0xffe3: // Control_L
    case 0xffe4: // Control_R
    case 0xffe5: // Caps_Lock
    case 0xffe6: // Shift_Lock
    case 0xffe7: // Meta_L
    case 0xffe8: // Meta_R
    case 0xffe9: // Alt_L
    case 0xffea: // Alt_R
    case 0xffeb: // Super_L
    case 0xffec: // Super_R
    case 0xffed: // Hyper_L
    case 0xffee: // Hyper_R
    case 0xff7e: // Mode_switch
    case 0xff7f: // Num_Lock
    case 0xff14: // Scroll_Lock
    case 0xfe03: // ISO_Level3_Shift (AltGr)
    case 0xfe11: // ISO_Level5_Shift
    case 0xfe08: // ISO_Next_Group
    case 0xfe0a: // ISO_Prev_Group
    case 0xfe0c: // ISO_First_Group
    case 0xfe0e: // ISO_Last_Group
      return true;
    default:
      return false;
  }
}

// CUB_MOD_* from an xkb_state: Mod1 covers Alt_L/Alt_R/Meta by layout, while
// ISO_Level3_Shift (AltGr) is Mod5 and is not Meta.
fn uint xkb_state_to_mods(void* st)
{
  if (st == null) return 0;
  uint m;
  if (cub_xkb_state_mod_name_is_active(st, "Shift", XKB_STATE_MODS_EFFECTIVE) > 0) m |= CUB_MOD_SHIFT;
  if (cub_xkb_state_mod_name_is_active(st, "Control", XKB_STATE_MODS_EFFECTIVE) > 0) m |= CUB_MOD_CTRL;
  if (cub_xkb_state_mod_name_is_active(st, "Mod1", XKB_STATE_MODS_EFFECTIVE) > 0) m |= CUB_MOD_ALT;
  if (cub_xkb_state_mod_name_is_active(st, "Mod4", XKB_STATE_MODS_EFFECTIVE) > 0) m |= CUB_MOD_SUPER;
  return m;
}

// CUB_MOD_* from an X11 core modifier bitmask (ev.xkey.state / XkbStateRec.mods).
// Mod1Mask (bit 3) is Alt/Meta; Mod5Mask (bit 7) is AltGr and is excluded.
fn uint x11_state_to_mods(uint state)
{
  uint m;
  if ((state & (1u << 0)) != 0) m |= CUB_MOD_SHIFT; // ShiftMask
  if ((state & (1u << 2)) != 0) m |= CUB_MOD_CTRL;  // ControlMask
  if ((state & (1u << 3)) != 0) m |= CUB_MOD_ALT;   // Mod1Mask
  if ((state & (1u << 6)) != 0) m |= CUB_MOD_SUPER; // Mod4Mask
  return m;
}

fn uint platform_mods() @inline => g_server_mods;

fn void platform_modifiers_clear()
{
  g_server_mods = 0;
}

fn void platform_wl_modifiers_refresh()
{
  g_server_mods = xkb_state_to_mods(wl::ctx.xkb_state);
}

fn void platform_wl_modifiers_changed()
{
  platform_wl_modifiers_refresh();
  if (g_repeat_active && g_repeat_kc != 0)
  {
    platform_repeat_retranslate(wl::ctx.keymap, wl::ctx.xkb_state);
  }
}

fn void platform_x11_modifiers_refresh()
{
  if (x11::ctx.display == null) return;
  x11::XkbStateRec st;
  x11::xkbGetState(x11::ctx.display, 0x0100 /* XkbUseCoreKbd */, &st);
  g_server_mods = x11_state_to_mods((uint)(char)st.mods);
}

fn void platform_focus_gained()
{
  if (on_wayland())
  {
    platform_wl_modifiers_refresh();
  }
  else
  {
    platform_x11_modifiers_refresh();
  }
}

// ---------------------------------------------------------------------------
// Key event emission and repeat
// ---------------------------------------------------------------------------

fn void platform_push_key_record(CubEvent* key, bool has_key, CubEvent* text, bool has_text)
{
  if (has_key) platform_queue_push_cub(*key);
  if (has_text) platform_queue_push_cub(*text);
}

fn void platform_key_fill_events(CubKeyResult* res, CubEvent* key, bool* has_key, CubEvent* text, bool* has_text)
{
  *key = { .kind = CUB_EV_KEY, .mods = res.mods, .key_len = res.key_len };
  if (res.key_len > 0) mem::copy(&key.key, &res.key, (usz)res.key_len);
  *text = { .kind = CUB_EV_TEXT, .mods = res.mods, .text_len = res.text_len };
  if (res.text_len > 0) mem::copy(&text.text, &res.text, (usz)res.text_len);
  *has_key = res.emit_key != 0 && res.key_len > 0;
  *has_text = res.text_len > 0;
}

fn void platform_key_emit(CubKeyResult* res, uint repeat_kc, bool can_repeat)
{
  if (res.key_len == 0 && res.text_len == 0) return;
  CubEvent key, text;
  bool has_key, has_text;
  platform_key_fill_events(res, &key, &has_key, &text, &has_text);
  platform_push_key_record(&key, has_key, &text, has_text);
  if (!has_key && !has_text) return;

  g_repeat_has_key = has_key;
  g_repeat_has_text = has_text;
  g_repeat_key = key;
  g_repeat_text = text;
  g_repeat_kc = repeat_kc;
  if (can_repeat && repeat_kc != 0 && wl::ctx.wl_repeat_info_rate > 0)
  {
    g_repeat_active = true;
    double delay = (double)wl::ctx.wl_repeat_info_delay;
    if (delay < 0.0) delay = 0.0;
    g_repeat_next_ms = cub_sys_now_ms() + delay;
  }
  else
  {
    g_repeat_active = false;
  }
}

fn void platform_repeat_set_info_for_test(int rate, int delay, int* prev_rate, int* prev_delay)
{
  if (prev_rate != null) *prev_rate = wl::ctx.wl_repeat_info_rate;
  if (prev_delay != null) *prev_delay = wl::ctx.wl_repeat_info_delay;
  wl::ctx.wl_repeat_info_rate = rate;
  wl::ctx.wl_repeat_info_delay = delay;
}

fn void platform_repeat_clear()
{
  g_repeat_active = false;
  g_repeat_kc = 0;
}

// Re-translates the currently held repeat key against an updated XKB state (e.g.
// after Shift/Ctrl release or a layout group switch). Stops repeat if the key now
// maps to nothing or to a modifier/dead key.
fn void platform_repeat_retranslate(void* km, void* st)
{
  if (!g_repeat_active || g_repeat_kc == 0 || km == null || st == null) return;
  if (cub_xkb_keymap_key_repeats(km, g_repeat_kc) == 0)
  {
    platform_repeat_clear();
    return;
  }
  uint group = (uint)wl::xkb_state_key_get_layout(st, g_repeat_kc);
  uint base = wl_level_sym(km, g_repeat_kc, group, 0);
  if (is_modifier_sym(base))
  {
    platform_repeat_clear();
    return;
  }
  uint mods = xkb_state_to_mods(st);
  uint sym = (uint)wl::xkb_state_key_get_one_sym(st, g_repeat_kc);
  uint latin = 0;
  if (group < 8 && !g_wl_group_latin[group] && g_wl_latin_group >= 0 && g_wl_latin_group != (int)group)
  {
    uint level = cub_xkb_state_key_get_level(st, g_repeat_kc, group);
    latin = wl_level_sym(km, g_repeat_kc, (uint)g_wl_latin_group, level);
  }
  CubKeyResult res;
  if (key_translate(sym, base, latin, mods, 0, &res) == 0)
  {
    platform_repeat_clear();
    return;
  }
  CubEvent key, text;
  bool has_key, has_text;
  platform_key_fill_events(&res, &key, &has_key, &text, &has_text);
  if (!has_key && !has_text)
  {
    platform_repeat_clear();
    return;
  }
  g_repeat_key = key;
  g_repeat_text = text;
  g_repeat_has_key = has_key;
  g_repeat_has_text = has_text;
}

fn double platform_repeat_wait_ms()
{
  if (!on_wayland() || !g_repeat_active) return -1.0;
  double rem = g_repeat_next_ms - cub_sys_now_ms();
  return rem > 0.0 ? rem : 0.0;
}

fn void platform_repeat_fire()
{
  if (!g_repeat_active) return;
  int rate = wl::ctx.wl_repeat_info_rate;
  if (rate <= 0)
  {
    g_repeat_active = false;
    return;
  }
  platform_push_key_record(&g_repeat_key, g_repeat_has_key, &g_repeat_text, g_repeat_has_text);
  double period = 1000.0 / (double)rate;
  double now = cub_sys_now_ms();
  g_repeat_next_ms += period;
  if (g_repeat_next_ms <= now) g_repeat_next_ms = now + period;
}

// ---------------------------------------------------------------------------
// Compose / dead keys
// ---------------------------------------------------------------------------

fn void platform_compose_init()
{
  if (g_compose_state != null) return;
  void* ctx = cub_xkb_context_new(0);
  if (ctx == null) return;
  ZString loc = libc::getenv("LC_ALL");
  if (loc == null) loc = libc::getenv("LC_CTYPE");
  if (loc == null) loc = libc::getenv("LANG");
  if (loc == null) loc = "C";
  void* table = cub_xkb_compose_table_new_from_locale(ctx, loc, 0);
  if (table != null)
  {
    g_compose_state = cub_xkb_compose_state_new(table, 0);
    cub_xkb_compose_table_unref(table);
  }
  cub_xkb_context_unref(ctx);
}

// Feeds `sym` to Compose; returns the composed keysym when a sequence completed,
// else 0, and fills `utf8_out`/`utf8_len` with any completed UTF-8 string (including
// multi-codepoint sequences where get_one_sym returns NoSymbol). `consumed` is true
// while composing or after a cancelled sequence (no KEY or TEXT should be emitted).
fn uint platform_compose_feed(uint sym, bool* consumed, char* utf8_out, int* utf8_len)
{
  *consumed = false;
  if (utf8_len != null) *utf8_len = 0;
  if (g_compose_state == null || sym == 0) return 0;
  if (wl::xkb_compose_state_feed(g_compose_state, sym) != 1 /* ACCEPTED */) return 0;
  switch (wl::xkb_compose_state_get_status(g_compose_state))
  {
    case 2: // COMPOSED
      if (utf8_out != null && utf8_len != null)
      {
        int n = cub_xkb_compose_state_get_utf8(g_compose_state, utf8_out, 16);
        if (n > 0)
        {
          int fit = utf8_truncate_len(utf8_out, n, 15);
          utf8_out[fit] = 0;
          *utf8_len = fit;
        }
      }
      return (uint)wl::xkb_compose_state_get_one_sym(g_compose_state);
    case 1: // COMPOSING
    case 3: // CANCELLED
      *consumed = true;
      return 0;
    default:
      return 0;
  }
}

fn void platform_compose_reset()
{
  if (g_compose_state != null) cub_xkb_compose_state_reset(g_compose_state);
}

fn bool platform_compose_apply_utf8(uint mods, char* utf8, int utf8_len, CubKeyResult* res)
{
  if ((mods & (CUB_MOD_CTRL | CUB_MOD_ALT)) != 0 || utf8 == null || utf8_len <= 0) return false;
  int fit = utf8_truncate_len(utf8, utf8_len, 15);
  if (fit <= 0) return false;
  *res = { .mods = mods, .text_len = fit };
  mem::copy(&res.text, utf8, (usz)res.text_len);
  return true;
}

// Shared translation of one non-modifier key press from its physical keycode, keysyms
// and modifier bits; queues the resulting KEY/TEXT events.
fn void platform_key_event(uint keycode, uint base, uint sym, uint latin, uint mods, uint composed, bool consumed, bool can_repeat, char* composed_utf8 = null, int composed_utf8_len = 0)
{
  if (consumed) return;
  CubKeyResult res;
  if (platform_compose_apply_utf8(mods, composed_utf8, composed_utf8_len, &res))
  {
    platform_key_emit(&res, keycode, false);
    return;
  }
  if (key_translate(sym, base, latin, mods, composed, &res) == 0) return;
  if (res.key_len == 0 && res.text_len == 0) return;
  platform_key_emit(&res, keycode, can_repeat && composed == 0);
}

fn void platform_focus_lost()
{
  platform_modifiers_clear();
  platform_repeat_clear();
  platform_compose_reset();
}

fn GfxPoint platform_map_point(GfxPoint p)
{
  if (!on_wayland()) return p;
  float s = g_ui.r.display_scale > 0.0f ? g_ui.r.display_scale : g_display_scale;
  return { .x = scale_coord(p.x, s), .y = scale_coord(p.y, s) };
}

// ---------------------------------------------------------------------------
// Wayland: viewporter + fractional-scale-v1
// ---------------------------------------------------------------------------

wl::WlInterface*[2] wp_viewporter_get_types = { &wp_viewport_if, &wl::wlSurfaceInterface };
wl::WlMessage[2] wp_viewporter_requests = {
  { "destroy", "", null },
  { "get_viewport", "no", &wp_viewporter_get_types },
};
wl::WlMessage[3] wp_viewport_requests = {
  { "destroy", "", null },
  { "set_source", "ffff", null },
  { "set_destination", "ii", null },
};

wl::WlInterface wp_viewporter_if = {
  .name = "wp_viewporter", .version = 1,
  .method_count = 2, .methods = &wp_viewporter_requests,
};
wl::WlInterface wp_viewport_if = {
  .name = "wp_viewport", .version = 1,
  .method_count = 3, .methods = &wp_viewport_requests,
};

wl::WlInterface*[2] wp_fractional_get_types = { &wp_fractional_scale_if, &wl::wlSurfaceInterface };
wl::WlMessage[2] wp_fractional_manager_requests = {
  { "destroy", "", null },
  { "get_fractional_scale", "no", &wp_fractional_get_types },
};
wl::WlMessage[1] wp_fractional_scale_requests = {
  { "destroy", "", null },
};
wl::WlMessage[1] wp_fractional_scale_events = {
  { "preferred_scale", "u", null },
};

wl::WlInterface wp_fractional_scale_manager_if = {
  .name = "wp_fractional_scale_manager_v1", .version = 1,
  .method_count = 2, .methods = &wp_fractional_manager_requests,
};
wl::WlInterface wp_fractional_scale_if = {
  .name = "wp_fractional_scale_v1", .version = 1,
  .method_count = 1, .methods = &wp_fractional_scale_requests,
  .event_count = 1, .events = &wp_fractional_scale_events,
};

wl::WlProxy* g_viewporter;
wl::WlProxy* g_fractional_manager;
wl::WlProxy* g_viewport;   // the window surface's wp_viewport
wl::WlProxy* g_fractional; // the window surface's wp_fractional_scale_v1
bool g_fractional_mode;
int g_integer_scale = 1;

fn void platform_set_scale(float scale)
{
  if (scale == g_display_scale) return;
  g_display_scale = scale;
  if (g_win != null) platform_push_resize_event();
}

fn void wl_scale_global(void* data, wl::WlProxy* registry, uint id, ZString iface, uint version)
{
  if (iface.str_view() == "wp_viewporter")
  {
    g_viewporter = (wl::WlProxy*)wl::wl_registry_bind(registry, id, &wp_viewporter_if, 1);
  }
  else if (iface.str_view() == "wp_fractional_scale_manager_v1")
  {
    g_fractional_manager = (wl::WlProxy*)wl::wl_registry_bind(registry, id, &wp_fractional_scale_manager_if, 1);
  }
}

fn void wl_scale_global_remove(void* data, wl::WlProxy* registry, uint id) {}

fn void wl_preferred_scale_cb(void* data, wl::WlProxy* obj, uint scale)
{
  platform_set_scale(display_scale_from_wayland((int)scale));
}

struct WlFractionalScaleListener
{
  void* preferred_scale;
}

const int WL_SURFACE_OUTPUTS_MAX = 16;
wl::WlProxy*[WL_SURFACE_OUTPUTS_MAX] g_surface_outputs;
int g_surface_outputs_len;

fn GfxMonitorNode* wl_find_live_output(wl::WlProxy* output)
{
  GfxMonitorNode* node = gfx::_gfx.monitors.list.head;
  while (node != null)
  {
    if (node.output == output) return node;
    node = node.next;
  }
  return null;
}

fn bool wl_prune_dead_outputs()
{
  bool pruned = false;
  int i = 0;
  while (i < g_surface_outputs_len)
  {
    if (wl_find_live_output(g_surface_outputs[i]) == null)
    {
      g_surface_outputs[i] = g_surface_outputs[--g_surface_outputs_len];
      pruned = true;
      continue;
    }
    i += 1;
  }
  return pruned;
}

fn void wl_recompute_integer_scale(GfxWindow* win)
{
  if (g_fractional_mode) return;
  int iscale = 0;
  int i = 0;
  while (i < g_surface_outputs_len)
  {
    GfxMonitorNode* node = wl_find_live_output(g_surface_outputs[i]);
    if (node == null)
    {
      g_surface_outputs[i] = g_surface_outputs[--g_surface_outputs_len];
      continue;
    }
    float s = node.mon.scale.x;
    int si = s >= 1.0f ? (int)(s + 0.5f) : 1;
    if (si > iscale) iscale = si;
    i += 1;
  }
  if (iscale < 1 && win != null && win.src.active_monitor != null)
  {
    float s = win.src.active_monitor.mon.scale.x;
    if (s >= 1.0f) iscale = (int)(s + 0.5f);
  }
  if (iscale < 1)
  {
    if (try mon = gfx::get_primary_monitor())
    {
      float s = mon.scale.x;
      if (s >= 1.0f) iscale = (int)(s + 0.5f);
    }
  }
  if (iscale < 1) iscale = 1;
  g_integer_scale = iscale;
  platform_set_scale((float)iscale);
}


fn void wl_scale_open(GfxWindow* win)
{
  g_viewporter = null;
  g_fractional_manager = null;
  g_viewport = null;
  g_fractional = null;
  g_fractional_mode = false;
  g_surface_outputs_len = 0;

  static wl::WlRegistryListener registry_listener;
  WlGlobalFn global = &wl_scale_global;
  WlGlobalRemoveFn global_remove = &wl_scale_global_remove;
  registry_listener = { (void*)global, (void*)global_remove };
  wl::WlProxy* registry = wl::wl_display_get_registry(wl::ctx.wl_display);
  wl::wl_registry_add_listener(registry, &registry_listener, null);
  wl::wl_display_roundtrip(wl::ctx.wl_display);
  wl::wl_registry_destroy(registry);

  if (g_viewporter != null && g_fractional_manager != null)
  {
    g_fractional_mode = true;
    g_viewport = wl::wl_proxy_marshal_flags(g_viewporter, 1, &wp_viewport_if, 1, 0, null, win.src.surface);
    g_fractional = wl::wl_proxy_marshal_flags(g_fractional_manager, 1, &wp_fractional_scale_if, 1, 0, null, win.src.surface);
    static WlFractionalScaleListener listener;
    WlPreferredScaleFn preferred = &wl_preferred_scale_cb;
    listener.preferred_scale = (void*)preferred;
    wl::wl_proxy_add_listener(g_fractional, &listener, win);
    wl::wl_display_roundtrip(wl::ctx.wl_display);
  }
  else
  {
    wl_recompute_integer_scale(win);
  }
}

alias WlPreferredScaleFn = fn void(void*, wl::WlProxy*, uint);
alias WlSurfaceEnterFn = fn void(void*, wl::WlProxy*, wl::WlProxy*);
alias WlSurfaceLeaveFn = fn void(void*, wl::WlProxy*, wl::WlProxy*);
alias WlOutputScaleFn = fn void(void*, wl::WlProxy*, int);

WlSurfaceEnterFn g_surface_enter_original;
WlSurfaceLeaveFn g_surface_leave_original;
WlOutputScaleFn g_output_scale_original;
bool g_surface_hooked;

fn void wl_surface_enter_hook(void* data, wl::WlProxy* surface, wl::WlProxy* output)
{
  if (g_surface_enter_original != null) g_surface_enter_original(data, surface, output);
  if (output != null)
  {
    bool seen = false;
    for (int i = 0; i < g_surface_outputs_len; i++)
    {
      if (g_surface_outputs[i] == output) { seen = true; break; }
    }
    if (!seen && g_surface_outputs_len >= WL_SURFACE_OUTPUTS_MAX) wl_prune_dead_outputs();
    if (!seen && g_surface_outputs_len < WL_SURFACE_OUTPUTS_MAX)
    {
      g_surface_outputs[g_surface_outputs_len++] = output;
    }
  }
  if (!g_fractional_mode && data != null) wl_recompute_integer_scale((GfxWindow*)data);
}

fn void wl_surface_leave_hook(void* data, wl::WlProxy* surface, wl::WlProxy* output)
{
  if (g_surface_leave_original != null) g_surface_leave_original(data, surface, output);
  if (output != null)
  {
    for (int i = 0; i < g_surface_outputs_len; i++)
    {
      if (g_surface_outputs[i] == output)
      {
        g_surface_outputs[i] = g_surface_outputs[--g_surface_outputs_len];
        break;
      }
    }
  }
  if (!g_fractional_mode && data != null) wl_recompute_integer_scale((GfxWindow*)data);
}

fn void wl_output_scale_hook(void* data, wl::WlProxy* output, int factor)
{
  if (g_output_scale_original != null) g_output_scale_original(data, output, factor);
  if (!g_fractional_mode && g_win != null) wl_recompute_integer_scale(g_win);
}

fn void wl_window_scale_hooks(GfxWindow* win)
{
  if (!g_surface_hooked && win.src.surface != null)
  {
    wl::WlSurfaceListener* l = (wl::WlSurfaceListener*)wl_proxy_get_listener(win.src.surface);
    if (l != null)
    {
      WlSurfaceEnterFn enter = &wl_surface_enter_hook;
      WlSurfaceLeaveFn leave = &wl_surface_leave_hook;
      if (l.enter != (void*)enter)
      {
        g_surface_enter_original = (WlSurfaceEnterFn)l.enter;
        l.enter = (void*)enter;
      }
      if (l.leave != (void*)leave)
      {
        g_surface_leave_original = (WlSurfaceLeaveFn)l.leave;
        l.leave = (void*)leave;
      }
      g_surface_hooked = true;
    }
  }
  GfxMonitorNode* node = gfx::_gfx.monitors.list.head;
  WlOutputScaleFn scale = &wl_output_scale_hook;
  while (node != null)
  {
    if (node.output != null)
    {
      wl::WlOutputListener* l = (wl::WlOutputListener*)wl_proxy_get_listener(node.output);
      if (l != null && l.scale != (void*)scale)
      {
        if (g_output_scale_original == null) g_output_scale_original = (WlOutputScaleFn)l.scale;
        l.scale = (void*)scale;
      }
    }
    node = node.next;
  }
  if (wl_prune_dead_outputs() && !g_fractional_mode && win != null)
  {
    wl_recompute_integer_scale(win);
  }
}

fn void platform_surface_sized(GfxWindow* win)
{
  if (!on_wayland() || win == null) return;
  GfxPoint dims = win.get_size();
  if (dims.x <= 0 || dims.y <= 0) return;
  if (g_fractional_mode && g_viewport != null)
  {
    wl::wl_proxy_marshal_flags(g_viewport, 2, null, 1, 0, dims.x, dims.y);
  }
  else if (win.src.surface != null)
  {
    uint ver = wl::wl_proxy_get_version(win.src.surface);
    if (ver >= 3)
    {
      wl::wl_proxy_marshal_flags(win.src.surface, 8, null, ver, 0, g_integer_scale);
    }
  }
}

fn void platform_blit(GfxWindow* win, GfxSurface* surf)
{
  if (!on_wayland() || g_display_scale == 1.0f || win == null || surf == null)
  {
    win.blit_surface(surf);
    return;
  }
  GfxPoint dims = win.get_size();
  if (dims.x <= 0 || dims.y <= 0) return;
  platform_surface_sized(win);
  mem::copy(surf.native.buffer, surf.data, (usz)surf.size.x * (usz)surf.size.y * 4);
  surf.native.wl_buffer = wl::wl_shm_pool_create_buffer(surf.native.pool, 0, surf.size.x, surf.size.y, surf.size.x * 4, 0);
  wl::wl_surface_attach(win.src.surface, surf.native.wl_buffer, 0, 0);
  wl::wl_surface_damage(win.src.surface, 0, 0, dims.x, dims.y);
  wl::wl_surface_commit(win.src.surface);
  wl::wl_buffer_destroy(surf.native.wl_buffer);
  surf.native.wl_buffer = null;
}

// ---------------------------------------------------------------------------
// Wayland: layout scanning and keys
// ---------------------------------------------------------------------------

bool[8] g_wl_group_latin;
int g_wl_latin_group = -1;

fn uint wl_level_sym(void* keymap, uint kc, uint group, uint level)
{
  if (keymap == null) return 0;
  int levels = cub_xkb_keymap_num_levels_for_key(keymap, kc, group);
  if (levels <= 0) return 0;
  if (level >= (uint)levels) level = 0;
  wl::XkbKeysym* syms;
  if (wl::xkb_keymap_key_get_syms_by_level(keymap, kc, group, level, &syms) == 1) return (uint)syms[0];
  return 0;
}

fn void wl_scan_layouts_from(void* km)
{
  g_wl_group_latin = {};
  g_wl_latin_group = -1;
  if (km == null) return;
  int groups = cub_xkb_keymap_num_layouts(km);
  if (groups > 8) groups = 8;
  for (int g = 0; g < groups; g++)
  {
    bool latin = false;
    for (uint kc = 8; kc < 256 && !latin; kc++)
    {
      uint sym = wl_level_sym(km, kc, (uint)g, 0);
      if (sym >= 'a' && sym <= 'z') latin = true;
    }
    g_wl_group_latin[g] = latin;
    if (latin && g_wl_latin_group < 0) g_wl_latin_group = g;
  }
}

fn void wl_scan_layouts()
{
  wl_scan_layouts_from(wl::ctx.keymap);
}

fn void platform_wl_key(void* data, wl::WlProxy* keyboard, uint serial, uint key, uint state)
{
  uint kc = key + 8;
  void* km = wl::ctx.keymap;
  void* st = wl::ctx.xkb_state;
  uint group = 0;
  uint base = 0;
  if (st != null && km != null)
  {
    group = (uint)wl::xkb_state_key_get_layout(st, kc);
    base = wl_level_sym(km, kc, group, 0);
  }
  if (state == 0)
  {
    if (g_repeat_active && g_repeat_kc == kc) platform_repeat_clear();
    return;
  }
  if (is_modifier_sym(base)) return;
  // Press: stop repeating whatever was active, then translate using live XKB state.
  platform_repeat_clear();
  if (st == null || km == null) return;
  uint mods = xkb_state_to_mods(st);
  g_server_mods = mods;
  uint sym = (uint)wl::xkb_state_key_get_one_sym(st, kc);
  uint latin = 0;
  if (group < 8 && !g_wl_group_latin[group] && g_wl_latin_group >= 0 && g_wl_latin_group != (int)group)
  {
    uint level = cub_xkb_state_key_get_level(st, kc, group);
    latin = wl_level_sym(km, kc, (uint)g_wl_latin_group, level);
  }
  bool consumed;
  char[16] comp_utf8;
  int comp_len;
  uint composed = platform_compose_feed(sym, &consumed, &comp_utf8, &comp_len);
  bool can_repeat = cub_xkb_keymap_key_repeats(km, kc) != 0;
  platform_key_event(kc, base, sym, latin, mods, composed, consumed, can_repeat, &comp_utf8, comp_len);
}

// ---------------------------------------------------------------------------
// Wayland: drops, window state
// ---------------------------------------------------------------------------

alias WlDropFn = fn void(void*, wl::WlProxy*);
WlDropFn g_wl_drop_original;
bool g_wl_drop_hooked;

struct WlDropTransfer
{
  int fd;
  wl::WlProxy* offer;
  bool is_plain_text;
  double deadline_ms;
  char* buf;
  sz len;
  sz cap;
}

WlDropTransfer g_wl_drop = { .fd = -1 };

fn void wl_drop_destroy_offer(wl::WlProxy* offer, bool finish)
{
  if (offer == null) return;
  if (finish && wl::wl_proxy_get_version(offer) >= 3)
  {
    wl::wl_data_offer_finish(offer);
  }
  void* ud = wl::wl_proxy_get_user_data(offer);
  if (ud != null) free(ud);
  wl::wl_data_offer_destroy(offer);
  if (wl::ctx.wl_display != null) wl::wl_display_flush(wl::ctx.wl_display);
}

fn void wl_drop_finish(bool ok)
{
  if (g_wl_drop.fd >= 0) libc::close(g_wl_drop.fd);
  if (g_wl_drop.buf != null) libc::free(g_wl_drop.buf);
  wl::WlProxy* offer = g_wl_drop.offer;
  g_wl_drop = { .fd = -1 };
  wl_drop_destroy_offer(offer, ok);
}

fn void platform_wl_drop_pump()
{
  if (g_wl_drop.fd < 0) return;
  char[4096] tmp;
  while (true)
  {
    sz n = (sz)libc::read(g_wl_drop.fd, &tmp, tmp.len);
    if (n > 0)
    {
      if (g_wl_drop.len + n > PLATFORM_DROP_MAX_BYTES)
      {
        wl_drop_finish(false);
        return;
      }
      if (g_wl_drop.len + n > g_wl_drop.cap)
      {
        sz next_cap = g_wl_drop.cap == 0 ? 4096 : g_wl_drop.cap * 2;
        while (next_cap < g_wl_drop.len + n) next_cap *= 2;
        if (next_cap > PLATFORM_DROP_MAX_BYTES) next_cap = PLATFORM_DROP_MAX_BYTES;
        char* next = (char*)libc::realloc(g_wl_drop.buf, (usz)next_cap);
        if (next == null)
        {
          wl_drop_finish(false);
          return;
        }
        g_wl_drop.buf = next;
        g_wl_drop.cap = next_cap;
      }
      mem::copy(&g_wl_drop.buf[g_wl_drop.len], &tmp, (usz)n);
      g_wl_drop.len += n;
      continue;
    }
    if (n == 0)
    {
      if (g_wl_drop.len > 0)
      {
        if (!g_wl_drop.is_plain_text || uri_list_all_file_uris(g_wl_drop.buf, (long)g_wl_drop.len))
        {
          cub_sys_drop_put(g_wl_drop.buf, (long)g_wl_drop.len);
        }
      }
      wl_drop_finish(true);
      return;
    }
    int err = libc::errno();
    if (err == 4 /* EINTR */) continue;
    if (err == 11 /* EAGAIN */) break;
    wl_drop_finish(false);
    return;
  }
  if (cub_sys_now_ms() >= g_wl_drop.deadline_ms)
  {
    wl_drop_finish(false);
  }
}

fn double platform_drop_wait_ms()
{
  if (g_wl_drop.fd < 0) return -1.0;
  double rem = g_wl_drop.deadline_ms - cub_sys_now_ms();
  if (rem <= 0.0) return 0.0;
  return rem < 10.0 ? rem : 10.0;
}

fn void platform_store_drop(char* data, long len)
{
  long n = uri_list_parse(data, len, null, 0);
  if (n <= 0) return;
  char[] parsed = mem::new_array(char, (usz)n);
  uri_list_parse(data, len, parsed.ptr, n);
  if (g_drop_mem.len > 0)
  {
    char[] both = mem::new_array(char, g_drop_mem.len + parsed.len);
    mem::copy(both.ptr, g_drop_mem.ptr, g_drop_mem.len);
    mem::copy(&both[g_drop_mem.len], parsed.ptr, parsed.len);
    free(g_drop_mem);
    free(parsed);
    g_drop_mem = both;
  }
  else
  {
    g_drop_mem = parsed;
  }
  platform_push_drop_event();
}

fn void platform_wl_drop(void* data, wl::WlProxy* device)
{
  // Own the entire Wayland drop transfer so we issue exactly one wl_data_offer_receive
  // and read asynchronously without ever blocking the main loop.
  GfxWindow* win = wl::ctx.dnd_win;
  wl::WlProxy* offer = wl::ctx.dnd_offer;
  wl::ctx.dnd_win = null;
  wl::ctx.dnd_offer = null;
  if (offer == null) return;

  wl_drop_finish(false);

  void* ud = wl::wl_proxy_get_user_data(offer);
  int type = ud != null ? *(int*)ud : 0; // 1 = TEXT, 2 = FILE
  if (win == null || (type != 1 && type != 2))
  {
    wl_drop_destroy_offer(offer, false);
    return;
  }

  int[2] pfds;
  if (posix::pipe(&pfds) != 0)
  {
    wl_drop_destroy_offer(offer, false);
    return;
  }
  (void)cub_fcntl(pfds[0], 2 /* F_SETFD */, 1 /* FD_CLOEXEC */);
  (void)cub_fcntl(pfds[1], 2 /* F_SETFD */, 1 /* FD_CLOEXEC */);
  int fl = cub_fcntl(pfds[0], 3 /* F_GETFL */);
  if (fl >= 0) (void)cub_fcntl(pfds[0], 4 /* F_SETFL */, fl | 0x800 /* O_NONBLOCK */);

  ZString mime = type == 2 ? "text/uri-list" : "text/plain;charset=utf-8";
  wl::wl_data_offer_receive(offer, mime, pfds[1]);
  libc::close(pfds[1]);
  wl::wl_display_flush(wl::ctx.wl_display);

  g_wl_drop = {
    .fd = pfds[0],
    .offer = offer,
    .is_plain_text = type == 1,
    .deadline_ms = cub_sys_now_ms() + PLATFORM_DROP_DEADLINE_MS,
  };
  platform_wl_drop_pump();
}

fn void wl_drop_hook()
{
  if (g_wl_drop_hooked || wl::ctx.data_device == null) return;
  wl::WlDataDeviceListener* l = (wl::WlDataDeviceListener*)wl_proxy_get_listener(wl::ctx.data_device);
  if (l == null) return;
  WlDropFn drop = &platform_wl_drop;
  if (l.drop != (void*)drop)
  {
    g_wl_drop_original = (WlDropFn)l.drop;
    l.drop = (void*)drop;
  }
  g_wl_drop_hooked = true;
}

alias XdgToplevelConfigureFn = fn void(void*, wl::WlProxy*, int, int, wl::WlArray*);
XdgToplevelConfigureFn g_xdg_configure_original;
bool g_wl_toplevel_hooked;

fn void wl_toplevel_configure_hook(void* data, wl::WlProxy* toplevel, int width, int height, wl::WlArray* states)
{
  if (g_xdg_configure_original != null) g_xdg_configure_original(data, toplevel, width, height, states);
  bool maximized = false;
  bool fullscreen = false;
  if (states != null)
  {
    uint* state = (uint*)states.data;
    sz count = states.size / uint::size;
    for (sz i = 0; i < count; i++)
    {
      if (state[i] == 1)
      {
        maximized = true;
      }
      else if (state[i] == 2)
      {
        fullscreen = true;
      }
    }
  }
  int next = fullscreen ? CUB_WIN_FULLSCREEN : maximized ? CUB_WIN_MAXIMIZED : CUB_WIN_NORMAL;
  if (next != g_win_state)
  {
    g_win_state = next;
    platform_push_resize_event();
  }
}

fn void wl_window_hooks(GfxWindow* win)
{
  if (!g_wl_toplevel_hooked && win.src.xdg_toplevel != null)
  {
    wl::XdgToplevelListener* l = (wl::XdgToplevelListener*)wl_proxy_get_listener(win.src.xdg_toplevel);
    if (l != null)
    {
      XdgToplevelConfigureFn conf = &wl_toplevel_configure_hook;
      if (l.configure != (void*)conf)
      {
        g_xdg_configure_original = (XdgToplevelConfigureFn)l.configure;
        l.configure = (void*)conf;
      }
      g_wl_toplevel_hooked = true;
    }
  }
  wl_window_scale_hooks(win);
}

fn void platform_wl_send_state(GfxWindow* win, int state)
{
  wl::WlProxy* top = win.src.xdg_toplevel;
  if (top == null) return;
  bool cur_max = g_win_state == CUB_WIN_MAXIMIZED;
  bool cur_full = g_win_state == CUB_WIN_FULLSCREEN;
  if (state == CUB_WIN_NORMAL)
  {
    if (cur_full) wl::xdg_toplevel_unset_fullscreen(top);
    if (cur_max) wl::xdg_toplevel_unset_maximized(top);
  }
  else if (state == CUB_WIN_MAXIMIZED)
  {
    if (cur_full) wl::xdg_toplevel_unset_fullscreen(top);
    if (!cur_max) wl::xdg_toplevel_set_maximized(top);
  }
  else if (state == CUB_WIN_FULLSCREEN)
  {
    if (!cur_full) wl::xdg_toplevel_set_fullscreen(top, null);
  }
  wl::wl_display_flush(wl::ctx.wl_display);
}

fn void platform_wl_set_state(GfxWindow* win, int state)
{
  if (win.src.xdg_toplevel == null) return;
  platform_wl_send_state(win, state);
}

// ---------------------------------------------------------------------------
// X11: scale (Xft.dpi), keys, fullscreen, drops
// ---------------------------------------------------------------------------

x11::Atom g_x11_incr;
x11::Atom g_x11_resource_manager;

bool g_x11_xft_dirty;
bool g_x11_state_dirty;
bool g_x11_map_dirty;

struct X11DropRecord
{
  x11::XWindow requestor;
  x11::Atom property;
  x11::Atom target;
}

const int X11_DROP_MAX = 8;
X11DropRecord[X11_DROP_MAX] g_x11_drops;
int g_x11_drops_len;

// X11 key events are rewritten in the wire hook into a sentinel Expose event so they
// stay in exact arrival order with mouse and focus events, then translated outside Xlib's
// wire decoding when popped from g_ev_queue.

X11WireFn g_x11_prev_press;
X11WireFn g_x11_prev_release;
X11WireFn g_x11_prev_button_press;
X11WireFn g_x11_prev_button_release;
X11WireFn g_x11_prev_motion;
X11WireFn g_x11_prev_property;
X11WireFn g_x11_prev_mapping;
X11WireFn g_x11_prev_selectnotify;

bool[4] g_x11_group_latin;
int g_x11_latin_group = -1;

struct CubXMappingEvent
{
  int type;
  CULong serial;
  int send_event;
  x11::XDisplay* display;
  x11::XWindow window;
  int request;
  int first_keycode;
  int count;
}

const int X11_MAPPING_MAX = 16;
CubXMappingEvent[X11_MAPPING_MAX] g_x11_mappings;
int g_x11_mappings_len;

fn void x11_scan_layouts()
{
  g_x11_group_latin = {};
  g_x11_latin_group = -1;
  x11::XDisplay* d = x11::ctx.display;
  if (d == null) return;
  for (int g = 0; g < 4; g++)
  {
    bool latin = false;
    for (uint kc = 8; kc < 256 && !latin; kc++)
    {
      CULong sym = x11::xkbKeycodeToKeysym(d, (x11::KeyCode)(char)kc, g, 0);
      if (sym >= 'a' && sym <= 'z') latin = true;
    }
    g_x11_group_latin[g] = latin;
    if (latin && g_x11_latin_group < 0) g_x11_latin_group = g;
  }
}

// Reads the root RESOURCE_MANAGER property directly: XResourceManagerString caches the
// first value and would miss a live Xft.dpi change.
fn void x11_apply_xft_dpi()
{
  x11::XDisplay* d = x11::ctx.display;
  if (d == null) return;
  x11::Atom actual_type;
  int actual_format;
  CULong nitems, bytes_after;
  char* data = null;
  int status = x11::xGetWindowProperty(d, x11::xDefaultRootWindow(d), g_x11_resource_manager,
    0, 0x1fffffff, 0, 31 /* XA_STRING */, &actual_type, &actual_format, &nitems, &bytes_after, &data);
  if (status != 0 || data == null || actual_format != 8 || nitems == 0)
  {
    if (data != null) x11::xFree(data);
    platform_set_scale(DISPLAY_SCALE_DEFAULT);
    return;
  }
  float scale = display_scale_from_xft(data, (long)nitems);
  x11::xFree(data);
  platform_set_scale(scale);
}

fn int x11_current_state(GfxWindow* win)
{
  if (win == null) return CUB_WIN_NORMAL;
  x11::XDisplay* d = x11::ctx.display;
  x11::Atom actual_type;
  int actual_format;
  CULong nitems, bytes_after;
  x11::Atom* atoms = null;
  int status = x11::xGetWindowProperty(d, win.src.window, x11::ctx.net_wm_state, 0, 1024, 0,
    XA_ATOM, &actual_type, &actual_format, &nitems, &bytes_after, (char**)&atoms);
  if (status != 0 || atoms == null || actual_format != 32 || actual_type != XA_ATOM)
  {
    if (atoms != null) x11::xFree(atoms);
    return CUB_WIN_NORMAL;
  }
  bool maximized = false;
  bool fullscreen = false;
  for (CULong i = 0; i < nitems; i++)
  {
    if (atoms[i] == x11::ctx.net_wm_state_maximized_vert || atoms[i] == x11::ctx.net_wm_state_maximized_horz)
    {
      maximized = true;
    }
    else if (atoms[i] == x11::ctx.net_wm_state_fullscreen)
    {
      fullscreen = true;
    }
  }
  x11::xFree(atoms);
  return fullscreen ? CUB_WIN_FULLSCREEN : maximized ? CUB_WIN_MAXIMIZED : CUB_WIN_NORMAL;
}

fn void x11_send_state_message(GfxWindow* win, x11::Atom first, x11::Atom second, bool add)
{
  x11::XEvent xev;
  xev.type = 33; // ClientMessage
  xev.xclient.window = win.src.window;
  xev.xclient.message_type = x11::ctx.net_wm_state;
  xev.xclient.format = 32;
  xev.xclient.data.l[0] = add ? 1 : 0;
  xev.xclient.data.l[1] = (CLong)first;
  xev.xclient.data.l[2] = (CLong)second;
  xev.xclient.data.l[3] = 1; // normal application source
  x11::xSendEvent(x11::ctx.display, x11::xDefaultRootWindow(x11::ctx.display), 0, (1 << 19) | (1 << 20), &xev);
}

fn void platform_x11_set_state(GfxWindow* win, int state)
{
  x11::Atom max_v = x11::ctx.net_wm_state_maximized_vert;
  x11::Atom max_h = x11::ctx.net_wm_state_maximized_horz;
  x11::Atom full = x11::ctx.net_wm_state_fullscreen;
  x11::XDisplay* d = x11::ctx.display;
  int cur = x11_current_state(win);
  if (state == CUB_WIN_NORMAL)
  {
    if (cur == CUB_WIN_FULLSCREEN)
    {
      // Leave fullscreen only so a previously maximized window returns to maximized,
      // matching Wayland xdg_toplevel_unset_fullscreen.
      x11_send_state_message(win, full, 0, false);
    }
    else if (cur == CUB_WIN_MAXIMIZED)
    {
      x11_send_state_message(win, max_v, max_h, false);
    }
  }
  else if (state == CUB_WIN_MAXIMIZED)
  {
    if (cur == CUB_WIN_FULLSCREEN) x11_send_state_message(win, full, 0, false);
    if (cur != CUB_WIN_MAXIMIZED) x11_send_state_message(win, max_v, max_h, true);
  }
  else if (state == CUB_WIN_FULLSCREEN)
  {
    if (cur != CUB_WIN_FULLSCREEN) x11_send_state_message(win, full, 0, true);
  }
  x11::xFlush(d);
}

fn void x11_translate_key(X11KeyRecord rec, CubEvent* key_out, bool* has_key, CubEvent* text_out, bool* has_text)
{
  *has_key = false;
  *has_text = false;
  x11::XDisplay* d = x11::ctx.display;
  if (d == null) return;
  x11::KeyCode kc = (x11::KeyCode)(char)rec.keycode;
  // ev.xkey.state holds the authoritative server modifiers (Mod1=Alt, Mod5=AltGr)
  // and XKB group for this event.
  uint state = rec.state & 0xffff;
  uint group = (state >> 13) & 3;
  uint mods = x11_state_to_mods(state);
  g_server_mods = mods;
  CULong base_sym = x11::xkbKeycodeToKeysym(d, kc, (int)group, 0);
  if (!rec.press)
  {
    if (g_repeat_active && g_repeat_kc == (uint)kc) platform_repeat_clear();
    return;
  }
  if (is_modifier_sym((uint)base_sym)) return;
  platform_repeat_clear();
  uint consumed_mods;
  CULong sym = 0;
  cub_xkb_lookup_keysym(d, kc, state, &consumed_mods, &sym);
  if (sym == 0) sym = x11::xkbKeycodeToKeysym(d, kc, (int)group, (state & 1) != 0 ? 1 : 0);
  CULong latin_sym = 0;
  if (group < 4 && !g_x11_group_latin[group] && g_x11_latin_group >= 0 && g_x11_latin_group != (int)group)
  {
    uint lstate = (state & ~(uint)(3 << 13)) | (((uint)g_x11_latin_group & 3) << 13);
    uint lm;
    cub_xkb_lookup_keysym(d, kc, lstate, &lm, &latin_sym);
    if (latin_sym == 0) latin_sym = x11::xkbKeycodeToKeysym(d, kc, g_x11_latin_group, (state & 1) != 0 ? 1 : 0);
  }
  bool consumed;
  char[16] comp_utf8;
  int comp_len;
  uint composed = platform_compose_feed((uint)sym, &consumed, &comp_utf8, &comp_len);
  if (consumed) return;
  CubKeyResult res;
  if (!platform_compose_apply_utf8(mods, &comp_utf8, comp_len, &res))
  {
    if (key_translate((uint)sym, (uint)base_sym, (uint)latin_sym, mods, composed, &res) == 0) return;
  }
  platform_key_fill_events(&res, key_out, has_key, text_out, has_text);
}

fn void x11_on_repaint_cb(GfxWindow* win, GfxRect bounds)
{
  if (bounds.height == -1 && (bounds.width == -1 || bounds.width == -2))
  {
    platform_queue_push({
      .kind = X11_KEY,
      .x11_key = {
        .keycode = (uint)bounds.x,
        .state = (uint)bounds.y,
        .press = bounds.width == -1,
      },
    });
  }
}

fn int x11_mods_wire(x11::XDisplay* d, x11::XEvent* ev, void* wire)
{
  // ev is filled by the converter chosen here: the type is that of the wire event, without
  // the send_event bit.
  int type = *(char*)wire & 0x7f;
  X11WireFn prev = type == 4 ? g_x11_prev_button_press
                 : type == 5 ? g_x11_prev_button_release : g_x11_prev_motion;
  int ok = prev != null ? prev(d, ev, wire) : 1;
  if (ok != 0 && g_win != null)
  {
    if (ev.type == 6)
    {
      if (ev.xmotion.window == g_win.src.window) g_server_mods = x11_state_to_mods(ev.xmotion.state);
    }
    else if (ev.type == 4 || ev.type == 5)
    {
      if (ev.xbutton.window == g_win.src.window) g_server_mods = x11_state_to_mods(ev.xbutton.state);
    }
  }
  return ok;
}

fn void x11_rewrite_ignored(x11::XEvent* ev)
{
  ev.xclient.type = 33; // ClientMessage, ignored by gfx (message_type 0)
  ev.xclient.message_type = 0;
  ev.xclient.format = 0;
}

fn void x11_rewrite_key_expose(x11::XEvent* ev, uint keycode, uint state, bool press)
{
  // Keep ev.xany.window intact; real Expose always has width/height >= 0.
  ev.xexpose.type = 12; // Expose
  ev.xexpose.x = (int)keycode;
  ev.xexpose.y = (int)(state & 0xffff);
  ev.xexpose.width = press ? -1 : -2;
  ev.xexpose.height = -1;
  ev.xexpose.count = 0;
}

fn int x11_key_press_wire(x11::XDisplay* d, x11::XEvent* ev, void* wire)
{
  int ok = g_x11_prev_press != null ? g_x11_prev_press(d, ev, wire) : 1;
  if (ok == 0) return ok;
  if (ev.type == 2)
  {
    if (g_win != null && ev.xkey.window == g_win.src.window)
    {
      x11_rewrite_key_expose(ev, (uint)ev.xkey.keycode, (uint)ev.xkey.state, true);
    }
    else
    {
      x11_rewrite_ignored(ev);
    }
  }
  return ok;
}

fn int x11_key_release_wire(x11::XDisplay* d, x11::XEvent* ev, void* wire)
{
  int ok = g_x11_prev_release != null ? g_x11_prev_release(d, ev, wire) : 1;
  if (ok == 0) return ok;
  if (ev.type == 3)
  {
    if (g_win != null && ev.xkey.window == g_win.src.window)
    {
      x11_rewrite_key_expose(ev, (uint)ev.xkey.keycode, (uint)ev.xkey.state, false);
    }
    else
    {
      x11_rewrite_ignored(ev);
    }
  }
  return ok;
}

fn int x11_property_wire(x11::XDisplay* d, x11::XEvent* ev, void* wire)
{
  int ok = g_x11_prev_property != null ? g_x11_prev_property(d, ev, wire) : 1;
  if (ok == 0) return ok;
  if (ev.type == 28 && g_win != null)
  {
    if (ev.xproperty.window == x11::xDefaultRootWindow(d) && ev.xproperty.atom == g_x11_resource_manager)
    {
      g_x11_xft_dirty = true;
    }
    else if (ev.xproperty.window == g_win.src.window && ev.xproperty.atom == x11::ctx.net_wm_state)
    {
      g_x11_state_dirty = true;
    }
  }
  return ok;
}

fn int x11_mapping_wire(x11::XDisplay* d, x11::XEvent* ev, void* wire)
{
  int ok = g_x11_prev_mapping != null ? g_x11_prev_mapping(d, ev, wire) : 1;
  if (ok == 0) return ok;
  if (ev.type == 34)
  {
    // Wire callbacks run with LockDisplay held (xInitThreads is active); defer
    // XRefreshKeyboardMapping to platform_sync() to avoid a recursive-mutex deadlock.
    if (g_x11_mappings_len < X11_MAPPING_MAX)
    {
      g_x11_mappings[g_x11_mappings_len++] = *(CubXMappingEvent*)ev;
    }
    g_x11_map_dirty = true;
  }
  return ok;
}

fn int x11_selectnotify_wire(x11::XDisplay* d, x11::XEvent* ev, void* wire)
{
  int ok = g_x11_prev_selectnotify != null ? g_x11_prev_selectnotify(d, ev, wire) : 1;
  if (ok == 0) return ok;
  if (ev.type == 31 /* SelectionNotify */ && ev.xselection.selection == x11::ctx.xdnd_selection
    && ev.xselection.property != 0 && g_win != null && ev.xselection.requestor == g_win.src.window)
  {
    if (g_x11_drops_len < X11_DROP_MAX)
    {
      g_x11_drops[g_x11_drops_len++] = {
        .requestor = ev.xselection.requestor,
        .property = ev.xselection.property,
        .target = ev.xselection.target,
      };
    }
  }
  return ok;
}

fn void x11_wire_install(int type, X11WireFn hook, X11WireFn* previous)
{
  *previous = x_set_wire_to_event(x11::ctx.display, type, hook);
}

fn void x11_open(GfxWindow* win)
{
  platform_repeat_clear();
  g_x11_xft_dirty = false;
  g_x11_state_dirty = false;
  g_x11_map_dirty = false;
  g_x11_mappings_len = 0;
  g_x11_drops_len = 0;
  win.set_repaint_callback(&x11_on_repaint_cb);
  x11::XDisplay* d = x11::ctx.display;
  g_x11_incr = x11::xInternAtom(d, "INCR", 0);
  g_x11_resource_manager = x11::xInternAtom(d, "RESOURCE_MANAGER", 0);
  g_win_state = x11_current_state(win);
  GfxPoint dims = win.get_size();
  if (dims.x > 0 && dims.y > 0)
  {
    g_normal_w = dims.x;
    g_normal_h = dims.y;
  }
  x11_apply_xft_dpi();
  x11_scan_layouts();

  // Fix the XdndAware property (gfx writes it with the wrong width); a format-32
  // property needs a long per item.
  if (win.src.window != 0)
  {
    CLong version = 5;
    x11::xChangeProperty(d, win.src.window, x11::ctx.xdnd_aware, XA_ATOM, 32, 0, (char*)&version, 1);
    x11::xFlush(d);
  }

  x11::XWindow root = x11::xDefaultRootWindow(d);
  x11::xSelectInput(d, root, 1 << 22 /* PropertyChangeMask */);

  x11_wire_install(2, &x11_key_press_wire, &g_x11_prev_press);
  x11_wire_install(3, &x11_key_release_wire, &g_x11_prev_release);
  x11_wire_install(4, &x11_mods_wire, &g_x11_prev_button_press);
  x11_wire_install(5, &x11_mods_wire, &g_x11_prev_button_release);
  x11_wire_install(6, &x11_mods_wire, &g_x11_prev_motion);
  x11_wire_install(28, &x11_property_wire, &g_x11_prev_property);
  x11_wire_install(34, &x11_mapping_wire, &g_x11_prev_mapping);
  x11_wire_install(31, &x11_selectnotify_wire, &g_x11_prev_selectnotify);
  platform_x11_modifiers_refresh();
}

// ---------------------------------------------------------------------------
// Open / sync
// ---------------------------------------------------------------------------

fn void platform_open(GfxWindow* win)
{
  g_win_state = CUB_WIN_NORMAL;
  g_repeat_active = false;
  g_drop_mem = {};
  platform_modifiers_clear();
  g_compose_state = null;
  platform_compose_init();

  // Route every std::gfx event into the dynamically-grown arrival-ordered queue so
  // gfx's 32-slot ring buffer cannot drop bursts.
  gfx::set_all_event_callback(&platform_on_gfx_event, null);
  gfx::_gfx.queue_events = false;

  GfxPoint dims = win.get_size();
  if (dims.x > 0 && dims.y > 0)
  {
    g_normal_w = dims.x;
    g_normal_h = dims.y;
  }
  if (on_wayland())
  {
    g_wl_drop_hooked = false;
    g_wl_toplevel_hooked = false;
    g_surface_hooked = false;
    wl_scale_open(win);
    wl_window_hooks(win);
    wl_drop_hook();
    wl_scan_layouts();
  }
  else
  {
    x11_open(win);
  }
}

fn void platform_close()
{
  wl_drop_finish(false);
  platform_queue_clear();
  platform_repeat_clear();
  if (g_drop_mem.len > 0)
  {
    free(g_drop_mem);
    g_drop_mem = {};
  }
  if (g_compose_state != null)
  {
    cub_xkb_compose_state_unref(g_compose_state);
    g_compose_state = null;
  }
  if (on_wayland())
  {
    if (g_fractional != null)
    {
      wl::wl_proxy_marshal_flags(g_fractional, 0, null, 1, wl::WL_MARSHAL_FLAG_DESTROY);
      g_fractional = null;
    }
    if (g_viewport != null)
    {
      wl::wl_proxy_marshal_flags(g_viewport, 0, null, 1, wl::WL_MARSHAL_FLAG_DESTROY);
      g_viewport = null;
    }
    if (g_fractional_manager != null)
    {
      wl::wl_proxy_marshal_flags(g_fractional_manager, 0, null, 1, wl::WL_MARSHAL_FLAG_DESTROY);
      g_fractional_manager = null;
    }
    if (g_viewporter != null)
    {
      wl::wl_proxy_marshal_flags(g_viewporter, 0, null, 1, wl::WL_MARSHAL_FLAG_DESTROY);
      g_viewporter = null;
    }
    g_surface_outputs_len = 0;
  }
}

fn void platform_sync(GfxWindow* win)
{
  if (on_wayland())
  {
    wl_drop_hook();
    wl_window_hooks(win);
    return;
  }
  x11::XDisplay* d = x11::ctx.display;
  if (d == null) return;
  if (g_x11_xft_dirty)
  {
    g_x11_xft_dirty = false;
    x11_apply_xft_dpi();
  }
  if (g_x11_map_dirty)
  {
    g_x11_map_dirty = false;
    int n = g_x11_mappings_len;
    g_x11_mappings_len = 0;
    for (int i = 0; i < n; i++)
    {
      cub_x_refresh_keyboard_mapping(&g_x11_mappings[i]);
    }
    x11_scan_layouts();
  }
  if (g_x11_state_dirty && win != null)
  {
    g_x11_state_dirty = false;
    int next = x11_current_state(win);
    if (next != g_win_state)
    {
      g_win_state = next;
      platform_push_resize_event();
    }
  }
  if (g_x11_drops_len > 0)
  {
    int n = g_x11_drops_len;
    g_x11_drops_len = 0;
    for (int i = 0; i < n; i++)
    {
      X11DropRecord rec = g_x11_drops[i];
      x11::Atom actual_type;
      int actual_format;
      CULong result, bytes_after;
      char* data = null;
      x11::xGetWindowProperty(d, rec.requestor, rec.property, 0, (CLong)(PLATFORM_DROP_MAX_BYTES / 4),
        1 /* delete */, 0 /* AnyPropertyType */, &actual_type, &actual_format, &result, &bytes_after, &data);
      if (data != null)
      {
        if (actual_type != g_x11_incr && actual_format == 8 && result > 0 && bytes_after == 0)
        {
          bool is_uri_list = rec.target == x11::ctx.xtext_uri_list || actual_type == x11::ctx.xtext_uri_list;
          if (is_uri_list || uri_list_all_file_uris(data, (long)result))
          {
            cub_sys_drop_put(data, (long)result);
          }
        }
        x11::xFree(data);
      }
    }
  }
}

// ---------------------------------------------------------------------------
// ABI support
// ---------------------------------------------------------------------------

fn void platform_screen_size(GfxWindow* win, int* sw, int* sh)
{
  *sw = 0;
  *sh = 0;
  if (win == null) return;
  if (try mon = win.find_monitor())
  {
    GfxRect wa = mon.get_workarea();
    if (wa.size.x > 0 && wa.size.y > 0)
    {
      *sw = wa.size.x;
      *sh = wa.size.y;
    }
  }
  if (*sw <= 0)
  {
    if (try mon2 = gfx::get_primary_monitor())
    {
      GfxRect wa = mon2.get_workarea();
      if (wa.size.x > 0 && wa.size.y > 0)
      {
        *sw = wa.size.x;
        *sh = wa.size.y;
      }
    }
  }
}

fn bool platform_window_info(GfxWindow* win, CubWindowInfo* out)
{
  if (win == null) return false;
  GfxPoint dims = win.get_size();
  int state = on_wayland() ? g_win_state : x11_current_state(win);
  if (state == CUB_WIN_NORMAL && dims.x > 0 && dims.y > 0)
  {
    g_normal_w = dims.x;
    g_normal_h = dims.y;
  }
  int sw, sh;
  platform_screen_size(win, &sw, &sh);
  *out = {
    .width = dims.x,
    .height = dims.y,
    .normal_w = g_normal_w,
    .normal_h = g_normal_h,
    .state = state,
    .screen_w = sw,
    .screen_h = sh,
  };
  return true;
}

fn bool platform_window_resize(GfxWindow* win, int w, int h)
{
  if (win == null || w <= 0 || h <= 0 || w > 32000 || h > 32000) return false;
  int sw, sh;
  platform_screen_size(win, &sw, &sh);
  if (sw > 0 && w > sw) w = sw;
  if (sh > 0 && h > sh) h = sh;
  if (w < 1) w = 1;
  if (h < 1) h = 1;
  win.resize({ .x = w, .y = h });
  g_normal_w = w;
  g_normal_h = h;
  if (on_wayland()) ui_mark_resized();
  return true;
}

fn bool platform_window_set_state(GfxWindow* win, int state)
{
  if (win == null || state < CUB_WIN_NORMAL || state > CUB_WIN_FULLSCREEN) return false;
  if (on_wayland())
  {
    platform_wl_set_state(win, state);
  }
  else
  {
    platform_x11_set_state(win, state);
  }
  return true;
}

fn long platform_drop_get(char* out, long cap)
{
  long len = (long)g_drop_mem.len;
  if (out != null && cap >= len)
  {
    if (len > 0) mem::copy(out, g_drop_mem.ptr, (usz)len);
    if (len > 0) free(g_drop_mem);
    g_drop_mem = {};
  }
  return len;
}
