module cub;
import std;
import libc;
import std::gfx @public;
import std::gfx::wl @public;
import std::gfx::x11 @public;

// Pointer shapes and the primary selection on Wayland and X11, neither of which
// std::gfx offers: this reaches into the backends it has open. Only api_sys.c3
// (the ABI) and EventNorm.hover (once per main-loop wake) call in here, and
// desktop_open runs before either, only when there is a window.

extern fn void* wl_proxy_get_listener(wl::WlProxy* proxy) @cname("wl_proxy_get_listener");
alias X11WireFn = fn int(x11::XDisplay*, x11::XEvent*, void*);
extern fn X11WireFn x_set_wire_to_event(x11::XDisplay* d, int type, X11WireFn proc) @cname("XESetWireToEvent");
extern fn CLong x_max_request_size(x11::XDisplay* d) @cname("XMaxRequestSize");

const x11::Atom XA_PRIMARY = 1;
const x11::Atom XA_STRING = 31;
const x11::Atom XA_ATOM = 4;
const long SELECTION_TIMEOUT_MS = 500;
const CInt CUB_EINTR = 4;

// EINTR-safe single-fd poll with a millisecond timeout (< 0 waits forever).
fn CInt desktop_poll_eintr(Posix_pollfd* fd, double timeout_ms)
{
  double deadline = timeout_ms > 0.0 ? cub_sys_now_ms() + timeout_ms : 0.0;
  bool first = true;
  while (true)
  {
    CInt ms = -1;
    if (timeout_ms >= 0.0)
    {
      double left = deadline - cub_sys_now_ms();
      if (left <= 0.0)
      {
        if (!first) return 0;
        ms = 0;
      }
      else
      {
        ms = left >= (double)(CInt::max - 1) ? CInt::max : (CInt)left + 1;
      }
    }
    first = false;
    CInt r = os::poll(fd, 1, ms);
    if (r < 0 && libc::errno() == CUB_EINTR) continue;
    return r;
  }
}

fn bool on_wayland() @inline => gfx::_gfx.use_wayland;

fn void desktop_open(GfxWindow* win)
{
  if (on_wayland())
  {
    wl_hook_input();
    wl_clip_open();
    wl_primary_open();
    platform_open(win);
  }
  else
  {
    g_x11_wire = x_set_wire_to_event(x11::ctx.display, 30 /* SelectionRequest */, &x11_wire);
    g_x11_property = x11::xInternAtom(x11::ctx.display, "CUB_PRIMARY", 0);
    platform_open(win);
  }
}

// Finishes what callbacks may not do inside an event dispatch; call with the event
// queue drained.
fn void desktop_sync(GfxWindow* win, int shape)
{
  if (!on_wayland())
  {
    x11_serve();
    platform_sync(win);
    return;
  }
  wl_hook_input(); // the seat may have gained a pointer or keyboard
  platform_sync(win);
  // gfx sets its own cursor whenever the pointer enters; ours goes on top of it.
  if (g_wl_cursor_serial != wl::ctx.mouse_enter_serial) wl_set_cursor(POINTER_SHAPES[shape].cursor_name);
}

struct PointerShape
{
  GfxMouseIcon icon;
  ZString cursor_name;
}

const PointerShape[5] POINTER_SHAPES = {
  { ARROW, "left_ptr" },
  { IBEAM, "xterm" },
  { POINTING_HAND, "hand2" },
  { RESIZE_EW, "sb_h_double_arrow" },
  { RESIZE_NS, "sb_v_double_arrow" },
};

// `shape` is a CUB_POINTER_* value.
fn void desktop_pointer(GfxWindow* win, int shape)
{
  PointerShape s = POINTER_SHAPES[shape];
  if (on_wayland())
  {
    wl_set_cursor(s.cursor_name);
    return;
  }
  win.set_mouse_standard(s.icon);
  x11::xFlush(x11::ctx.display);
}

// Offers g_clip.mem to other clients as the clipboard. False when that failed.
fn bool desktop_clip_claim()
{
  if (on_wayland()) return wl_clip_claim();
  GfxDataTransfer transfer = { .text = (String)g_clip.mem, .type = TEXT };
  if (catch gfx::write_clipboard(&transfer)) return false;
  return true;
}

// Another client's clipboard text as a heap copy; empty when there is none.
fn char[] desktop_clip_read()
{
  if (on_wayland()) return wl_clip_read();
  @pool()
  {
    if (try data = gfx::read_clipboard(tmem, TEXT)) return data.text.len > 0 ? (char[])data.text.copy(mem) : {};
    return {};
  };
}

// Takes ownership of the primary selection; its text is g_primary.mem, read
// whenever another client asks.
fn void desktop_primary_claim()
{
  if (on_wayland())
  {
    wl_primary_claim();
    return;
  }
  x11::xSetSelectionOwner(x11::ctx.display, XA_PRIMARY, x11::ctx.helper_window, 0);
  x11::xFlush(x11::ctx.display);
}

// Another client's primary selection as a heap copy; empty when we own it, nobody
// does, or it cannot be read.
fn char[] desktop_primary_read()
{
  return on_wayland() ? wl_primary_read() : x11_primary_read();
}

// ---------------------------------------------------------------------------
// Wayland: input serials, hover wake-up and cursor
// ---------------------------------------------------------------------------

// gfx keeps neither the serial of input events (needed to set a selection) nor
// wakes its wait for motion it has filtered out, so the relevant entries of its
// listeners are wrapped. The listener tables are static, so a re-created pointer
// or keyboard keeps the wrappers.
alias WlEnterFn = fn void(void*, wl::WlProxy*, uint, wl::WlProxy*, wl::WlFixed, wl::WlFixed);
alias WlMotionFn = fn void(void*, wl::WlProxy*, uint, wl::WlFixed, wl::WlFixed);
alias WlButtonFn = fn void(void*, wl::WlProxy*, uint, uint, uint, uint);
alias WlSeatCapsFn = fn void(void*, wl::WlProxy*, uint);
alias WlKbEnterFn = fn void(void*, wl::WlProxy*, uint, wl::WlProxy*, wl::WlArray*);
alias WlKbLeaveFn = fn void(void*, wl::WlProxy*, uint, wl::WlProxy*);
alias WlKbKeymapFn = fn void(void*, wl::WlProxy*, uint, int, uint);
alias WlKbModsFn = fn void(void*, wl::WlProxy*, uint, uint, uint, uint, uint);
alias WlKeyFn = fn void(void*, wl::WlProxy*, uint, uint, uint, uint);

WlSeatCapsFn g_wl_seat_caps;
WlEnterFn g_wl_enter;
WlMotionFn g_wl_motion;
WlButtonFn g_wl_button;
WlKbEnterFn g_wl_kb_enter;
WlKbLeaveFn g_wl_kb_leave;
WlKbKeymapFn g_wl_kb_keymap;
WlKbModsFn g_wl_kb_mods;
uint g_wl_serial;        // latest key or button serial
uint g_wl_cursor_serial; // enter serial the cursor was last set with

fn void wl_hook_input()
{
  if (wl::ctx.seat != null)
  {
    wl::WlSeatListener* sl = (wl::WlSeatListener*)wl_proxy_get_listener(wl::ctx.seat);
    WlSeatCapsFn caps = &wl_on_seat_caps;
    if (sl != null && sl.capabilities != (void*)caps)
    {
      g_wl_seat_caps = (WlSeatCapsFn)sl.capabilities;
      sl.capabilities = (void*)caps;
    }
  }
  if (wl::ctx.wl_pointer != null)
  {
    wl::WlPointerListener* l = (wl::WlPointerListener*)wl_proxy_get_listener(wl::ctx.wl_pointer);
    WlButtonFn button = &wl_on_button;
    if (l != null && l.button != (void*)button)
    {
      g_wl_enter = (WlEnterFn)l.enter;
      g_wl_motion = (WlMotionFn)l.motion;
      g_wl_button = (WlButtonFn)l.button;
      WlEnterFn enter = &wl_on_enter;
      WlMotionFn motion = &wl_on_motion;
      l.enter = (void*)enter;
      l.motion = (void*)motion;
      l.button = (void*)button;
    }
  }
  if (wl::ctx.wl_keyboard != null)
  {
    wl::WlKeyboardListener* l = (wl::WlKeyboardListener*)wl_proxy_get_listener(wl::ctx.wl_keyboard);
    WlKeyFn key = &wl_on_key;
    if (l != null && l.key != (void*)key)
    {
      g_wl_kb_enter = (WlKbEnterFn)l.enter;
      g_wl_kb_leave = (WlKbLeaveFn)l.leave;
      g_wl_kb_keymap = (WlKbKeymapFn)l.keymap;
      g_wl_kb_mods = (WlKbModsFn)l.modifiers;
      WlKbEnterFn enter = &wl_on_kb_enter;
      WlKbLeaveFn leave = &wl_on_kb_leave;
      WlKbKeymapFn keymap = &wl_on_keymap;
      WlKbModsFn mods = &wl_on_kb_mods;
      l.enter = (void*)enter;
      l.leave = (void*)leave;
      l.key = (void*)key;
      l.keymap = (void*)keymap;
      l.modifiers = (void*)mods;
    }
  }
}

fn void wl_on_enter(void* data, wl::WlProxy* pointer, uint serial, wl::WlProxy* surface, wl::WlFixed x, wl::WlFixed y)
{
  g_wl_enter(data, pointer, serial, surface, x, y);
  wl::ctx.woken = true;
}

fn void wl_on_motion(void* data, wl::WlProxy* pointer, uint time, wl::WlFixed x, wl::WlFixed y)
{
  g_wl_motion(data, pointer, time, x, y);
  wl::ctx.woken = true;
}

fn void wl_on_button(void* data, wl::WlProxy* pointer, uint serial, uint time, uint button, uint state)
{
  g_wl_serial = serial;
  g_wl_button(data, pointer, serial, time, button, state);
}

fn void wl_on_kb_enter(void* data, wl::WlProxy* keyboard, uint serial, wl::WlProxy* surface, wl::WlArray* keys)
{
  g_wl_serial = serial;
  if (g_wl_kb_enter != null) g_wl_kb_enter(data, keyboard, serial, surface, keys);
  platform_wl_modifiers_refresh();
}

fn void wl_on_seat_caps(void* data, wl::WlProxy* seat, uint capabilities)
{
  if ((capabilities & 2 /* WL_SEAT_CAPABILITY_KEYBOARD */) == 0)
  {
    platform_focus_lost();
  }
  if (g_wl_seat_caps != null) g_wl_seat_caps(data, seat, capabilities);
}

fn void wl_on_kb_mods(void* data, wl::WlProxy* keyboard, uint serial, uint depressed, uint latched, uint locked, uint group)
{
  if (g_wl_kb_mods != null) g_wl_kb_mods(data, keyboard, serial, depressed, latched, locked, group);
  platform_wl_modifiers_changed();
}

fn void wl_on_key(void* data, wl::WlProxy* keyboard, uint serial, uint time, uint key, uint state)
{
  g_wl_serial = serial;
  platform_wl_key(data, keyboard, serial, key, state);
}

fn void wl_on_kb_leave(void* data, wl::WlProxy* keyboard, uint serial, wl::WlProxy* surface)
{
  platform_focus_lost();
  if (g_wl_kb_leave != null) g_wl_kb_leave(data, keyboard, serial, surface);
}

fn void wl_on_keymap(void* data, wl::WlProxy* keyboard, uint format, int fd, uint size)
{
  if (g_wl_kb_keymap != null) g_wl_kb_keymap(data, keyboard, format, fd, size);
  wl_scan_layouts();
  platform_wl_modifiers_refresh();
  platform_repeat_clear();
}

fn void wl_set_cursor(ZString name)
{
  if (wl::ctx.wl_pointer == null || wl::ctx.wl_cursor_theme == null) return;
  wl::WlCursor* cursor = wl::wl_cursor_theme_get_cursor(wl::ctx.wl_cursor_theme, name);
  if (cursor == null) return;
  wl::WlCursorImage* image = cursor.images[0];
  wl::wl_surface_attach(wl::ctx.cursor_surface, wl::wl_cursor_image_get_buffer(image), 0, 0);
  wl::wl_surface_damage(wl::ctx.cursor_surface, 0, 0, (int)image.width, (int)image.height);
  wl::wl_surface_commit(wl::ctx.cursor_surface);
  g_wl_cursor_serial = wl::ctx.mouse_enter_serial;
  wl::wl_pointer_set_cursor(wl::ctx.wl_pointer, g_wl_cursor_serial, wl::ctx.cursor_surface,
    (int)image.hotspot_x, (int)image.hotspot_y);
}

// ---------------------------------------------------------------------------
// Wayland: zwp_primary_selection_unstable_v1
// ---------------------------------------------------------------------------

wl::WlInterface*[2] wl_primary_types_device = { &wl_primary_device_if, null }; // [1] = wl_seat, set at open
wl::WlInterface*[2] wl_primary_types_source = { &wl_primary_source_if, null };
wl::WlInterface*[1] wl_primary_types_offer = { &wl_primary_offer_if };
wl::WlInterface*[2] wl_primary_types_none = { null, null };

wl::WlMessage[3] wl_primary_manager_requests = {
  { "create_source", "n", &wl_primary_types_source },
  { "get_device", "no", &wl_primary_types_device },
  { "destroy", "", null },
};
wl::WlMessage[2] wl_primary_device_requests = {
  { "set_selection", "?ou", &wl_primary_types_source },
  { "destroy", "", null },
};
wl::WlMessage[2] wl_primary_device_events = {
  { "data_offer", "n", &wl_primary_types_offer },
  { "selection", "?o", &wl_primary_types_offer },
};
wl::WlMessage[2] wl_primary_offer_requests = {
  { "receive", "sh", &wl_primary_types_none },
  { "destroy", "", null },
};
wl::WlMessage[1] wl_primary_offer_events = { { "offer", "s", &wl_primary_types_none } };
wl::WlMessage[2] wl_primary_source_requests = {
  { "offer", "s", &wl_primary_types_none },
  { "destroy", "", null },
};
wl::WlMessage[2] wl_primary_source_events = {
  { "send", "sh", &wl_primary_types_none },
  { "cancelled", "", null },
};

wl::WlInterface wl_primary_manager_if = {
  .name = "zwp_primary_selection_device_manager_v1", .version = 1,
  .method_count = 3, .methods = &wl_primary_manager_requests,
};
wl::WlInterface wl_primary_device_if = {
  .name = "zwp_primary_selection_device_v1", .version = 1,
  .method_count = 2, .methods = &wl_primary_device_requests,
  .event_count = 2, .events = &wl_primary_device_events,
};
wl::WlInterface wl_primary_offer_if = {
  .name = "zwp_primary_selection_offer_v1", .version = 1,
  .method_count = 2, .methods = &wl_primary_offer_requests,
  .event_count = 1, .events = &wl_primary_offer_events,
};
wl::WlInterface wl_primary_source_if = {
  .name = "zwp_primary_selection_source_v1", .version = 1,
  .method_count = 2, .methods = &wl_primary_source_requests,
  .event_count = 2, .events = &wl_primary_source_events,
};

struct WlPrimaryDeviceListener
{
  void* data_offer;
  void* selection;
}
struct WlPrimarySourceListener
{
  void* send;
  void* cancelled;
}

wl::WlProxy* g_primary_manager;
wl::WlProxy* g_primary_device;
wl::WlProxy* g_primary_source; // non-null while we own the selection
wl::WlProxy* g_primary_offer;  // the current selection, ours included
uint g_primary_serial;         // serial the source was set with

fn void wl_primary_global(void* data, wl::WlProxy* registry, uint id, ZString iface, uint version)
{
  if (iface.str_view() != "zwp_primary_selection_device_manager_v1") return;
  g_primary_manager = (wl::WlProxy*)wl::wl_registry_bind(registry, id, &wl_primary_manager_if, 1);
}

fn void wl_primary_global_remove(void* data, wl::WlProxy* registry, uint id) {}

fn void wl_primary_data_offer(void* data, wl::WlProxy* device, wl::WlProxy* offer) {}

fn void wl_primary_selection(void* data, wl::WlProxy* device, wl::WlProxy* offer)
{
  if (g_primary_offer != null && g_primary_offer != offer)
  {
    wl::wl_proxy_marshal_flags(g_primary_offer, 1, null, 1, 1 /* DESTROY */);
  }
  g_primary_offer = offer;
  g_primary.read_at_ms = SELECTION_STALE;
}

fn void wl_primary_cancelled(void* data, wl::WlProxy* source)
{
  if (source == g_primary_source) g_primary_source = null;
  wl::wl_proxy_marshal_flags(source, 1, null, 1, 1 /* DESTROY */);
}

fn void ignore_sigpipe(CInt signal) {}

// Writes the text of `data`, a Selection, to the client that asked for it.
fn void wl_selection_send(void* data, wl::WlProxy* source, ZString mime, int fd)
{
  defer libc::close(fd);
  char[] text = ((Selection*)data).mem;
  Posix_pollfd ready = { .fd = fd, .events = os::POLLOUT };
  sz sent = 0;
  while (sent < text.len)
  {
    // At most PIPE_BUF bytes after POLLOUT never blocks, so a stalled reader only
    // costs the timeout.
    if (desktop_poll_eintr(&ready, (double)SELECTION_TIMEOUT_MS) <= 0 || (ready.revents & os::POLLOUT) == 0) return;
    sz chunk = min(text.len - sent, (sz)4096);
    sz n = (sz)libc::write(fd, &text[sent], (usz)chunk);
    if (n < 0 && libc::errno() == CUB_EINTR) continue;
    if (n <= 0) return;
    sent += n;
  }
}

fn void wl_primary_open()
{
  g_primary_manager = null;
  g_primary_device = null;
  g_primary_source = null;
  g_primary_offer = null;
  wl_primary_types_device[1] = &wl::wlSeatInterface;

  static wl::WlRegistryListener registry_listener;
  WlGlobalFn global = &wl_primary_global;
  WlGlobalRemoveFn global_remove = &wl_primary_global_remove;
  registry_listener = { (void*)global, (void*)global_remove };
  wl::WlProxy* registry = wl::wl_display_get_registry(wl::ctx.wl_display);
  wl::wl_registry_add_listener(registry, &registry_listener, null);
  wl::wl_display_roundtrip(wl::ctx.wl_display);
  if (g_primary_manager == null || wl::ctx.seat == null) return;

  static WlPrimaryDeviceListener device_listener;
  WlPrimaryOfferFn data_offer = &wl_primary_data_offer;
  WlPrimaryOfferFn selection = &wl_primary_selection;
  device_listener = { (void*)data_offer, (void*)selection };
  g_primary_device = wl::wl_proxy_marshal_flags(g_primary_manager, 1, &wl_primary_device_if, 1, 0, null, wl::ctx.seat);
  wl::wl_proxy_add_listener(g_primary_device, &device_listener, null);
}

alias WlGlobalFn = fn void(void*, wl::WlProxy*, uint, ZString, uint);
alias WlGlobalRemoveFn = fn void(void*, wl::WlProxy*, uint);
alias WlPrimaryOfferFn = fn void(void*, wl::WlProxy*, wl::WlProxy*);
alias WlPrimarySendFn = fn void(void*, wl::WlProxy*, ZString, int);
alias WlPrimaryCancelFn = fn void(void*, wl::WlProxy*);

fn void wl_primary_claim()
{
  // Without a serial from real input the compositor rejects the request.
  if (g_primary_device == null || g_wl_serial == 0) return;
  if (g_primary_source != null)
  {
    if (g_primary_serial == g_wl_serial) return;
    wl::wl_proxy_marshal_flags(g_primary_source, 1, null, 1, 1 /* DESTROY */);
  }

  static WlPrimarySourceListener source_listener;
  WlPrimarySendFn send = &wl_selection_send;
  WlPrimaryCancelFn cancelled = &wl_primary_cancelled;
  source_listener = { (void*)send, (void*)cancelled };
  libc::signal(libc::SIGPIPE, &ignore_sigpipe); // a handler, so child processes keep the default
  g_primary_source = wl::wl_proxy_marshal_flags(g_primary_manager, 0, &wl_primary_source_if, 1, 0, null);
  wl::wl_proxy_add_listener(g_primary_source, &source_listener, &g_primary);
  wl::wl_proxy_marshal_flags(g_primary_source, 0, null, 1, 0, (ZString)"text/plain;charset=utf-8");
  wl::wl_proxy_marshal_flags(g_primary_source, 0, null, 1, 0, (ZString)"text/plain");
  wl::wl_proxy_marshal_flags(g_primary_source, 0, null, 1, 0, (ZString)"UTF8_STRING");
  g_primary_serial = g_wl_serial;
  wl::wl_proxy_marshal_flags(g_primary_device, 0, null, 1, 0, g_primary_source, g_primary_serial);
  wl::wl_display_flush(wl::ctx.wl_display);
}

fn char[] wl_primary_read()
{
  // Reading our own selection would deadlock: its send event is dispatched by us.
  if (g_primary_source != null || g_primary_offer == null) return {};
  char[] text = wl_selection_receive(g_primary_offer, 0, "text/plain;charset=utf-8");
  return text.len > 0 ? text : wl_selection_receive(g_primary_offer, 0, "text/plain");
}

// The offer's text of type `mime` as a heap copy; `opcode` is the offer's receive request.
fn char[] wl_selection_receive(wl::WlProxy* offer, uint opcode, ZString mime)
{
  int[2] pipe;
  if (posix::pipe(&pipe) != 0) return {};
  defer libc::close(pipe[0]);
  wl::wl_proxy_marshal_flags(offer, opcode, null, wl::wl_proxy_get_version(offer), 0, mime, pipe[1]);
  libc::close(pipe[1]);
  wl::wl_display_flush(wl::ctx.wl_display);

  @pool()
  {
    DString text = dstring::temp();
    Posix_pollfd ready = { .fd = pipe[0], .events = os::POLLIN };
    char[4096] buf;
    while (desktop_poll_eintr(&ready, (double)SELECTION_TIMEOUT_MS) > 0)
    {
      sz n = (sz)libc::read(pipe[0], &buf, (usz)buf.len);
      if (n < 0 && libc::errno() == CUB_EINTR) continue;
      if (n <= 0) break;
      text.append_bytes(buf[:n]);
    }
    return text.len() > 0 ? text.copy_str(mem) : (char[]){};
  };
}

// ---------------------------------------------------------------------------
// Wayland: clipboard
// ---------------------------------------------------------------------------

// gfx announces a copied text only when the window next gets the focus, and reads at most
// 1024 bytes of another client's, so its clipboard is not used here.
wl::WlProxy* g_clip_source; // non-null while we own the clipboard
wl::WlProxy* g_clip_offer;  // the current clipboard, ours included
uint g_clip_serial;         // serial the source was set with

fn void wl_clip_open()
{
  g_clip_source = null;
  g_clip_offer = null;
  if (wl::ctx.data_device == null) return;
  wl::WlDataDeviceListener* l = (wl::WlDataDeviceListener*)wl_proxy_get_listener(wl::ctx.data_device);
  WlPrimaryOfferFn selection = &wl_clip_selection;
  if (l != null) l.selection = (void*)selection;
}

fn void wl_clip_selection(void* data, wl::WlProxy* device, wl::WlProxy* offer)
{
  if (g_clip_offer != null && g_clip_offer != offer) wl_drop_destroy_offer(g_clip_offer, false);
  if (offer != null && offer == wl::ctx.dnd_offer) wl::ctx.dnd_offer = null;
  g_clip_offer = offer;
  g_clip.read_at_ms = SELECTION_STALE;
}

fn void wl_clip_cancelled(void* data, wl::WlProxy* source)
{
  if (source == g_clip_source) g_clip_source = null;
  wl::wl_data_source_destroy(source);
}

// Events of a drag, which this source never starts.
fn void wl_clip_ignore(void* data, wl::WlProxy* source) {}

fn bool wl_clip_claim()
{
  // Without a serial from real input the compositor rejects the request.
  if (wl::ctx.data_device == null || g_wl_serial == 0) return false;
  if (g_clip_source != null)
  {
    if (g_clip_serial == g_wl_serial) return true; // g_clip.mem is read when asked for
    wl::wl_data_source_destroy(g_clip_source);
  }

  static wl::WlDataSourceListener listener;
  WlPrimarySendFn send = &wl_selection_send;
  WlPrimaryCancelFn cancelled = &wl_clip_cancelled;
  WlPrimaryCancelFn ignore = &wl_clip_ignore;
  listener = {
    .target = (void*)ignore, .send = (void*)send, .cancelled = (void*)cancelled,
    .dnd_drop_performed = (void*)ignore, .dnd_finished = (void*)ignore, .action = (void*)ignore,
  };
  libc::signal(libc::SIGPIPE, &ignore_sigpipe);
  g_clip_source = wl::wl_data_device_manager_create_data_source(wl::ctx.data_device_manager);
  if (g_clip_source == null) return false;
  wl::wl_data_source_add_listener(g_clip_source, &listener, &g_clip);
  wl::wl_data_source_offer(g_clip_source, "text/plain;charset=utf-8");
  wl::wl_data_source_offer(g_clip_source, "text/plain");
  wl::wl_data_source_offer(g_clip_source, "UTF8_STRING");
  g_clip_serial = g_wl_serial;
  wl::wl_data_device_set_selection(wl::ctx.data_device, g_clip_source, g_clip_serial);
  wl::wl_display_flush(wl::ctx.wl_display);
  return true;
}

fn char[] wl_clip_read()
{
  // Reading our own would deadlock: its send event is dispatched by us.
  if (g_clip_source != null || g_clip_offer == null) return {};
  char[] text = wl_selection_receive(g_clip_offer, 1, "text/plain;charset=utf-8");
  return text.len > 0 ? text : wl_selection_receive(g_clip_offer, 1, "text/plain");
}

// ---------------------------------------------------------------------------
// X11: PRIMARY
// ---------------------------------------------------------------------------

// gfx answers every SelectionRequest it reads with the clipboard text, so those
// for PRIMARY are turned into (ignored) client messages as they are decoded and
// answered once the queue is drained.
X11WireFn g_x11_wire;
x11::Atom g_x11_property;
x11::XSelectionRequestEvent[16] g_x11_requests;
int g_x11_request_count;

fn int x11_wire(x11::XDisplay* d, x11::XEvent* event, void* wire)
{
  int ok = g_x11_wire(d, event, wire);
  if (ok == 0 || event.xselectionrequest.selection != XA_PRIMARY || g_x11_request_count == g_x11_requests.len) return ok;
  g_x11_requests[g_x11_request_count++] = event.xselectionrequest;
  event.xclient.type = 33; // ClientMessage
  event.xclient.message_type = 0;
  return ok;
}

fn void x11_serve()
{
  x11::XDisplay* d = x11::ctx.display;
  foreach (&request : g_x11_requests[:g_x11_request_count])
  {
    x11::Atom property = request.property != 0 ? request.property : request.target;
    char[] text = g_primary.mem;
    if (request.target == x11::ctx.targets)
    {
      x11::Atom[3] targets = { x11::ctx.targets, x11::ctx.utf8_string, XA_STRING };
      x11::xChangeProperty(d, request.requestor, property, XA_ATOM, 32, 0, (char*)&targets, 3);
    }
    else if ((request.target == x11::ctx.utf8_string || request.target == XA_STRING)
      && (long)text.len < (long)x_max_request_size(d) * 4 - 128)
    {
      x11::xChangeProperty(d, request.requestor, property, request.target, 8, 0, text.ptr, (int)text.len);
    }
    else
    {
      property = 0; // refused
    }
    x11::XEvent reply;
    reply.type = 31; // SelectionNotify
    reply.xselection.display = request.display;
    reply.xselection.requestor = request.requestor;
    reply.xselection.selection = request.selection;
    reply.xselection.target = request.target;
    reply.xselection.property = property;
    reply.xselection.time = request.time;
    x11::xSendEvent(d, request.requestor, 0, 0, &reply);
  }
  if (g_x11_request_count > 0) x11::xFlush(d);
  g_x11_request_count = 0;
}

fn char[] x11_primary_read()
{
  x11::XDisplay* d = x11::ctx.display;
  x11::XWindow self_window = x11::ctx.helper_window;
  x11::XWindow owner = x11::xGetSelectionOwner(d, XA_PRIMARY);
  if (owner == 0 || owner == self_window) return {};
  x11::xConvertSelection(d, XA_PRIMARY, x11::ctx.utf8_string, g_x11_property, self_window, 0);
  x11::xFlush(d);

  x11::XEvent event;
  Posix_pollfd ready = { .fd = x11::xConnectionNumber(d), .events = os::POLLIN };
  double deadline = cub_sys_now_ms() + SELECTION_TIMEOUT_MS;
  while (x11::xCheckTypedWindowEvent(d, self_window, 31 /* SelectionNotify */, &event) == 0)
  {
    double left = deadline - cub_sys_now_ms();
    if (left <= 0.0) return {};
    desktop_poll_eintr(&ready, left < 10.0 ? left : 10.0);
  }
  if (event.xselection.property == 0) return {};

  x11::Atom type;
  int format;
  CULong count, left;
  char* data;
  x11::xGetWindowProperty(d, self_window, g_x11_property, 0, 0x1fffffff, 1, 0,
    &type, &format, &count, &left, &data);
  if (data == null) return {};
  defer x11::xFree(data);
  // Incremental (INCR, format 32) transfers of huge selections are not followed.
  if (format != 8 || count == 0) return {};
  char[] copy = mem::new_array(char, (sz)count);
  mem::copy(copy.ptr, data, (sz)count);
  return copy;
}
