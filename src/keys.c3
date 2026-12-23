module cub;
import std;

// Key translation from an XKB keysym and modifier state to the key name and text the
// rest of cub works with. The caller (desktop.c3) obtains the keysyms from the
// platform's XKB state:
//   sym     the effective keysym: active layout group, Shift/CapsLock/AltGr applied
//   base    the level-0 keysym of the key in the active group
//   latin   the keysym at the same level in the Latin (first) group when another group
//           is active, else 0; Control and Meta chords on a non-Latin layout use it
//   mods    CUB_MOD_* from the physical modifiers (AltGr is not Meta and is not here)
//   composed  the keysym Compose/dead keys produced for this key, or 0
//
// Names are ASCII: a letter becomes its lowercase name (Shift stays in mods so the name
// is C-S-a), any other printable ASCII character is its own name with Shift cleared (a
// shifted symbol already selects its level, so C-S-/ arrives as C-/ on any layout).
// Non-ASCII characters, dead keys and unknown keysyms produce no KEY event; printable
// text is the UTF-8 of the composed (or effective) keysym and is omitted while Control
// or Alt is held. Named keys (enter, left, f11...) never produce text.

extern fn uint cub_keysym_to_utf32(uint sym) @cname("xkb_keysym_to_utf32");

fn String special_key_name(uint sym)
{
  switch (sym)
  {
    case 0xff08: return "backspace";
    case 0xff09: return "tab";
    case 0xfe20: return "tab";           // ISO_Left_Tab (Shift+Tab)
    case 0xff0d: return "enter";
    case 0xff1b: return "escape";
    case 0xffff: return "delete";
    case 0xff63: return "insert";
    case 0xff51: return "left";
    case 0xff53: return "right";
    case 0xff52: return "up";
    case 0xff54: return "down";
    case 0xff50: return "home";
    case 0xff57: return "end";
    case 0xff55: return "pageup";
    case 0xff56: return "pagedown";
    case 0xffbe: return "f1";
    case 0xffbf: return "f2";
    case 0xffc0: return "f3";
    case 0xffc1: return "f4";
    case 0xffc2: return "f5";
    case 0xffc3: return "f6";
    case 0xffc4: return "f7";
    case 0xffc5: return "f8";
    case 0xffc6: return "f9";
    case 0xffc7: return "f10";
    case 0xffc8: return "f11";
    case 0xffc9: return "f12";
    case 0xff89: return "tab";          // KP_Tab
    case 0xff8d: return "enter";        // KP_Enter
    case 0xff95: return "home";         // KP_Home
    case 0xff96: return "left";         // KP_Left
    case 0xff97: return "up";           // KP_Up
    case 0xff98: return "right";        // KP_Right
    case 0xff99: return "down";         // KP_Down
    case 0xff9a: return "pageup";       // KP_Page_Up
    case 0xff9b: return "pagedown";     // KP_Page_Down
    case 0xff9c: return "end";          // KP_End
    case 0xff9e: return "insert";       // KP_Insert
    case 0xff9f: return "delete";       // KP_Delete
    default: return "";
  }
}

fn void key_result_set_name(CubKeyResult* out, String name)
{
  sz n = name.len;
  if (n > 15) n = 15;
  mem::copy(&out.key, name.ptr, n);
  out.key_len = (int)n;
  out.emit_key = n > 0 ? 1 : 0;
}

fn void key_result_set_text(CubKeyResult* out, uint cp)
{
  char[4] utf8;
  sz n = encode_utf8(cp, &utf8);
  if (n == 0) return;
  mem::copy(&out.text, &utf8, n);
  out.text_len = (int)n;
}

// True for a keysym that is a dead key (XK_dead_*), which inputs no character alone.
fn bool is_dead_key(uint sym) @inline => sym >= 0xfe50 && sym <= 0xfe93;

// Fills `out` and returns 1 when the key produces a KEY or TEXT event (0 otherwise).
fn int key_translate(uint sym, uint base, uint latin, uint mods, uint composed, CubKeyResult* out)
{
  *out = {};
  out.mods = mods;
  bool chord = (mods & (CUB_MOD_CTRL | CUB_MOD_ALT)) != 0;

  String special = special_key_name(sym);
  if (special.len == 0 && base != sym) special = special_key_name(base);
  bool named = special.len > 0;

  // On a non-Latin layout Control/Meta chords use the Latin key in the same place.
  if (chord && !named && latin != 0)
  {
    sym = latin;
    special = special_key_name(sym);
    named = special.len > 0;
  }

  if (named)
  {
    key_result_set_name(out, special);
    return 1;
  }

  if (is_dead_key(sym))
  {
    // Only a completed Compose/dead-key sequence yields text (from `composed`).
  }
  else if (!chord && composed != 0)
  {
    // Completed Compose/dead-key sequence emits text only (no KEY for the final key).
    uint ccp = cub_keysym_to_utf32(composed);
    if (ccp >= 32 && ccp != 127) key_result_set_text(out, ccp);
    return out.text_len > 0 ? 1 : 0;
  }
  else
  {
    uint cp = cub_keysym_to_utf32(sym);
    if (cp < 32 || cp == 127) cp = 0;
    if (cp == ' ')
    {
      key_result_set_name(out, "space");
    }
    else if (cp >= 33 && cp < 127)
    {
      if (cp >= 'A' && cp <= 'Z')
      {
        out.key[0] = (char)(cp + ('a' - 'A'));
        // Shift stays in mods: the layout maps the same key to the uppercase level.
      }
      else if (cp >= 'a' && cp <= 'z')
      {
        out.key[0] = (char)cp;
      }
      else
      {
        // The symbol is the shifted level itself; the name carries it.
        out.key[0] = (char)cp;
        out.mods &= ~CUB_MOD_SHIFT;
      }
      out.key_len = 1;
      out.emit_key = 1;
    }
    // cp >= 128: a non-ASCII character is text only, no key name.

    if (!chord && out.text_len == 0)
    {
      if (cp >= 32 && cp != 127) key_result_set_text(out, cp);
    }
    return out.key_len > 0 || out.text_len > 0 ? 1 : 0;
  }

  // Dead key: text only when Compose completed it; no key event.
  if (!chord && composed != 0)
  {
    uint ccp = cub_keysym_to_utf32(composed);
    if (ccp >= 32 && ccp != 127) key_result_set_text(out, ccp);
  }
  return out.text_len > 0 ? 1 : 0;
}
