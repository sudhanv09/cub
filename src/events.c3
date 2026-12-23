module cub;
import std;

// GfxEvent -> CubEvent normalization (see the CubEvent contract in api_types.c3).

// Extra fields of the C ABI struct reused per event kind:
//   RESIZE: x, y = new window size in pixels.
//   mouse events and SCROLL: x, y = pointer position in window pixels.
struct EventNorm
{
  uint buttons_held; // bit per CUB mouse button (1 << (button - 1))
  GfxPoint hover_raw; // pointer position (surface coordinates) of the last hover event
}


// 1 left, 2 middle, 3 right; 0 for buttons outside the contract.
fn int cub_button(GfxMouseButton b)
{
  switch (b)
  {
    case LEFT:   return 1;
    case MIDDLE: return 2;
    case RIGHT:  return 3;
    default:     return 0;
  }
}

// Pure conversion: fills `out` and returns true when the gfx event maps to a
// CubEvent. `mouse` is the pointer position, used for button and scroll events.
// Window side effects (motion mask, close, redraw flag) live in normalize().
fn bool EventNorm.convert(&self, GfxEvent* e, GfxPoint mouse, double time_ms, CubEvent* out)
{
  *out = { .time_ms = time_ms };
  switch (e.type)
  {
    case KEY_PRESSED:
    case KEY_RELEASED:
      return false; // keys come through platform markers only
    case KEY_CHAR:
      if (!platform_marker_event(e.key_char.value, out)) return false;
      out.time_ms = time_ms;
      return true;
    case MOUSE_BUTTON_PRESSED:
    case MOUSE_BUTTON_RELEASED:
      int b = cub_button(e.button.value);
      if (b == 0) return false;
      bool press = e.type == MOUSE_BUTTON_PRESSED;
      uint held_bit = 1u << (b - 1);
      if (press)
      {
        self.buttons_held |= held_bit;
      }
      else
      {
        self.buttons_held &= ~held_bit;
      }
      out.kind = press ? CUB_EV_MOUSE_DOWN : CUB_EV_MOUSE_UP;
      out.mods = platform_mods();
      out.button = b;
      out.x = mouse.x;
      out.y = mouse.y;
      return true;
    case MOUSE_MOTION:
      if (self.buttons_held == 0) return false;
      out.kind = CUB_EV_MOUSE_MOVE;
      out.mods = platform_mods();
      GfxPoint mp = platform_map_point(e.common.win, e.mouse.pos);
      out.x = mp.x;
      out.y = mp.y;
      // Report the held button with the lowest number.
      out.button = (int)self.buttons_held.ctz() + 1;
      return true;
    case MOUSE_SCROLL:
      out.kind = CUB_EV_SCROLL;
      out.mods = platform_mods();
      out.x = mouse.x;
      out.y = mouse.y;
      out.dx = e.delta.vector.x;
      out.dy = e.delta.vector.y;
      return true;
    case WINDOW_RESIZED:
    case WINDOW_MAXIMIZED:
    case WINDOW_RESTORED:
      out.kind = CUB_EV_RESIZE;
      return true;
    case WINDOW_FOCUS_IN:
    case WINDOW_FOCUS_OUT:
      // Modifier and button releases while unfocused are never seen: forget them
      // on focus loss. Focus-in must keep them (a press can arrive just before it).
      if (e.type == WINDOW_FOCUS_OUT)
      {
        self.buttons_held = 0;
        platform_focus_lost();
      }
      out.kind = CUB_EV_FOCUS;
      out.button = e.type == WINDOW_FOCUS_IN ? 1 : 0;
      return true;
    case WINDOW_CLOSE:
      out.kind = CUB_EV_CLOSE;
      return true;
    default:
      return false;
  }
}

// gfx queues no motion while no button is held (it would flood its 32-event queue),
// so the main loop asks once per wake, with the queue drained: true with a
// MOUSE_MOVE (button 0) when the pointer moved since the last call. Also the place
// where a button whose release never arrived is noticed, and reported as such a move.
fn bool EventNorm.hover(&self, GfxWindow* win, CubEvent* out)
{
  desktop_sync(win, g_pointer_shape);
  bool released = false;
  if (self.buttons_held != 0)
  {
    static GfxMouseButton[3] buttons = { LEFT, MIDDLE, RIGHT };
    foreach (i, b : buttons)
    {
      if (!gfx::is_mouse_down(b)) self.buttons_held &= ~(1u << i);
    }
    if (self.buttons_held != 0) return false;
    released = true;
    GfxEventMask mask = win.get_enabled_events();
    mask.mouse_motion = false;
    win.set_enabled_events(mask);
  }
  GfxPoint raw = win.get_mouse();
  if (!released && ((raw.x == self.hover_raw.x && raw.y == self.hover_raw.y) || !win.is_mouse_inside())) return false;
  self.hover_raw = raw;
  GfxPoint at = platform_map_point(win, raw);
  *out = { .kind = CUB_EV_MOUSE_MOVE, .mods = platform_mods(), .x = at.x, .y = at.y, .time_ms = cub_sys_now_ms() };
  return true;
}

// Converts one gfx event for `win` and performs the window-side effects.
fn bool EventNorm.normalize(&self, GfxWindow* win, GfxEvent* e, CubEvent* out)
{
  GfxPoint map = platform_map_point(win, win.get_mouse());
  bool ok = self.convert(e, map, cub_sys_now_ms(), out);
  if (!ok) return false;
  if (out.kind == CUB_EV_FOCUS)
  {
    ui_set_focus(out.button == 1);
    if (out.button == 1) platform_focus_gained();
  }
  switch (out.kind)
  {
    case CUB_EV_RESIZE:
      // Sync framebuffer size BEFORE dispatching CUB_EV_RESIZE to Lua so
      // cub_ui_metrics() returns the new window dimensions during window.layout().
      g_ui.r.sync_size(win);
      out.x = g_ui.r.fb_w;
      out.y = g_ui.r.fb_h;
      ui_mark_resized();
    case CUB_EV_CLOSE:
      win.set_should_close(false); // Lua decides; it calls cub_sys_quit to leave
    case CUB_EV_MOUSE_DOWN:
    case CUB_EV_MOUSE_UP:
    case CUB_EV_FOCUS:
      // Motion events are normally disabled so they cannot flood gfx's
      // 32-event queue; they are only wanted while a button is held (drags).
      GfxEventMask mask = win.get_enabled_events();
      mask.mouse_motion = self.buttons_held != 0;
      win.set_enabled_events(mask);
    default:
  }
  return true;
}
