module cub;
import std;

// GfxEvent -> CubEvent normalization (see the CubEvent contract in api_types.c3).

// Extra fields of the C ABI struct reused per event kind:
//   RESIZE: x, y = new window size in pixels.
//   mouse events and SCROLL: x, y = pointer position in window pixels.
struct EventNorm
{
  // One bit per physical modifier key (left and right tracked separately):
  // gfx KEY_CHAR carries no modifier state and on X11 arrives before its
  // KEY_PRESSED, so the state must be tracked from modifier key presses.
  // Right Alt is AltGr, the level-3 key of international layouts: it is tracked
  // but is neither Meta nor a reason to drop text, so layouts can type @ { [ \ | ~.
  uint down;
  uint buttons_held; // bit per CUB mouse button (1 << (button - 1))
  GfxPoint hover_at; // pointer position of the last hover event
}

const uint MODKEY_SHIFT_L = 1 << 0;
const uint MODKEY_SHIFT_R = 1 << 1;
const uint MODKEY_CTRL_L  = 1 << 2;
const uint MODKEY_CTRL_R  = 1 << 3;
const uint MODKEY_ALT_L   = 1 << 4;
const uint MODKEY_ALTGR   = 1 << 5; // right Alt
const uint MODKEY_SUPER_L = 1 << 6;
const uint MODKEY_SUPER_R = 1 << 7;

fn uint modkey_bit(GfxKey k)
{
  switch (k)
  {
    case SHIFT_L:   return MODKEY_SHIFT_L;
    case SHIFT_R:   return MODKEY_SHIFT_R;
    case CONTROL_L: return MODKEY_CTRL_L;
    case CONTROL_R: return MODKEY_CTRL_R;
    case ALT_L:     return MODKEY_ALT_L;
    case ALT_R:     return MODKEY_ALTGR;
    case SUPER_L:   return MODKEY_SUPER_L;
    case SUPER_R:   return MODKEY_SUPER_R;
    default:        return 0;
  }
}

fn uint EventNorm.mods(&self)
{
  uint m;
  if (self.down & (MODKEY_SHIFT_L | MODKEY_SHIFT_R)) m |= CUB_MOD_SHIFT;
  if (self.down & (MODKEY_CTRL_L | MODKEY_CTRL_R))   m |= CUB_MOD_CTRL;
  if (self.down & MODKEY_ALT_L)                      m |= CUB_MOD_ALT; // not AltGr
  if (self.down & (MODKEY_SUPER_L | MODKEY_SUPER_R)) m |= CUB_MOD_SUPER;
  return m;
}

// Key name for a gfx key, or an empty string for keys the contract omits.
fn String key_name(GfxKey k)
{
  if (k >= 'a' && k <= 'z') return ((String)"abcdefghijklmnopqrstuvwxyz")[(sz)k - 'a':1];
  if (k >= 'A' && k <= 'Z') return ((String)"abcdefghijklmnopqrstuvwxyz")[(sz)k - 'A':1];
  if (k >= '0' && k <= '9') return ((String)"0123456789")[(sz)k - '0':1];
  switch (k)
  {
    case SPACE:         return "space";
    case ENTER:         return "enter";
    case TAB:           return "tab";
    case BACK_SPACE:    return "backspace";
    case DELETE:        return "delete";
    case ESCAPE:        return "escape";
    case INSERT:        return "insert";
    case LEFT:          return "left";
    case RIGHT:         return "right";
    case UP:            return "up";
    case DOWN:          return "down";
    case HOME:          return "home";
    case END:           return "end";
    case PAGE_UP:       return "pageup";
    case PAGE_DOWN:     return "pagedown";
    case F1:            return "f1";
    case F2:            return "f2";
    case F3:            return "f3";
    case F4:            return "f4";
    case F5:            return "f5";
    case F6:            return "f6";
    case F7:            return "f7";
    case F8:            return "f8";
    case F9:            return "f9";
    case F10:           return "f10";
    case F11:           return "f11";
    case F12:           return "f12";
    case MINUS:         return "-";
    case EQUAL:         return "=";
    case BRACKET:       return "[";
    case CLOSE_BRACKET: return "]";
    case BACK_SLASH:    return "\\";
    case SEMICOLON:     return ";";
    case APOSTROPHE:    return "'";
    case COMMA:         return ",";
    case PERIOD:        return ".";
    case SLASH:         return "/";
    case BACKTICK:      return "`";
    default:            return "";
  }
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

fn void EventNorm.reset_modifiers(&self)
{
  self.down = 0;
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
      uint bit = modkey_bit(e.key.value);
      if (bit != 0)
      {
        self.down |= bit;
        return false;
      }
      String name = key_name(e.key.value);
      if (name.len == 0) return false;
      out.kind = CUB_EV_KEY;
      out.mods = self.mods();
      if (e.key.mod.shift)   out.mods |= CUB_MOD_SHIFT;
      if (e.key.mod.control) out.mods |= CUB_MOD_CTRL;
      if (e.key.mod.super)   out.mods |= CUB_MOD_SUPER;
      out.key_len = (int)name.len;
      mem::copy(&out.key, name.ptr, name.len);
      return true;
    case KEY_RELEASED:
      self.down &= ~modkey_bit(e.key.value);
      return false;
    case KEY_CHAR:
      uint mods = self.mods();
      if (mods & (CUB_MOD_CTRL | CUB_MOD_ALT)) return false;
      uint cp = e.key_char.value;
      if (cp < 32 || cp == 127) return false;
      char[4] utf8;
      sz n = encode_utf8(cp, &utf8);
      if (n == 0) return false;
      out.kind = CUB_EV_TEXT;
      out.mods = mods;
      out.text_len = (int)n;
      mem::copy(&out.text, &utf8, n);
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
      out.mods = self.mods();
      out.button = b;
      out.x = mouse.x;
      out.y = mouse.y;
      return true;
    case MOUSE_MOTION:
      if (self.buttons_held == 0) return false;
      out.kind = CUB_EV_MOUSE_MOVE;
      out.mods = self.mods();
      out.x = e.mouse.pos.x;
      out.y = e.mouse.pos.y;
      // Report the held button with the lowest number.
      out.button = (int)self.buttons_held.ctz() + 1;
      return true;
    case MOUSE_SCROLL:
      out.kind = CUB_EV_SCROLL;
      out.mods = self.mods();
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
        self.down = 0;
        self.buttons_held = 0;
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
  GfxPoint at = win.get_mouse();
  if (!released && ((at.x == self.hover_at.x && at.y == self.hover_at.y) || !win.is_mouse_inside())) return false;
  self.hover_at = at;
  *out = { .kind = CUB_EV_MOUSE_MOVE, .mods = self.mods(), .x = at.x, .y = at.y, .time_ms = cub_sys_now_ms() };
  return true;
}

// Converts one gfx event for `win` and performs the window-side effects.
fn bool EventNorm.normalize(&self, GfxWindow* win, GfxEvent* e, CubEvent* out)
{
  bool ok = self.convert(e, win.get_mouse(), cub_sys_now_ms(), out);
  if (!ok) return false;
  if (out.kind == CUB_EV_FOCUS) ui_set_focus(out.button == 1);
  switch (out.kind)
  {
    case CUB_EV_RESIZE:
      // Sync framebuffer size BEFORE dispatching CUB_EV_RESIZE to Lua so
      // cub_ui_metrics() returns the new window dimensions during window.layout().
      g_ui.r.sync_size(win);
      GfxPoint size = win.get_size();
      out.x = size.x;
      out.y = size.y;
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
