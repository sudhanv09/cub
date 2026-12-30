module cub;
import std;

// Compare the hand-written bindings in src/ghostty_c.c3 with what libghostty-vt
// reports about its own ABI through ghostty_type_json().

macro void ghostty_check_struct($Type, Object* types)
{
  Object*? maybe_type = types.get($Type::name);
  if (catch err = maybe_type)
  {
    assert(false, "%s: missing from ghostty_type_json", $Type::name);
  }
  else
  {
    Object* type = maybe_type;
    String kind = type.get_string("kind")!!;
    assert(kind == "struct", "%s: expected struct in ghostty_type_json, got %s", $Type::name, kind);

    ulong lib_size = type.get_ulong("size")!!;
    assert($Type::size == lib_size, "%s: size src=%s lib=%s", $Type::name, $Type::size, lib_size);

    Object* fields = type.get("fields")!!;

    int $field_count = 0;
    $foreach $member : $Type::members:
      $field_count++;
    $endforeach
    assert(fields.len() == (sz)$field_count,
        "%s: field count src=%s lib=%s", $Type::name, $field_count, fields.len());

    $foreach $member : $Type::members:
    {
      Object*? maybe_field = fields.get($member.name);
      if (catch field_err = maybe_field)
      {
        assert(false, "%s.%s: field missing from ghostty_type_json", $Type::name, $member.name);
      }
      else
      {
        Object* field = maybe_field;
        ulong lib_offset = field.get_ulong("offset")!!;
        assert($member.offset == lib_offset,
            "%s.%s: offset src=%s lib=%s", $Type::name, $member.name, $member.offset, lib_offset);
        ulong lib_field_size = field.get_ulong("size")!!;
        assert($member.size == lib_field_size,
            "%s.%s: size src=%s lib=%s", $Type::name, $member.name, $member.size, lib_field_size);
      }
    }
    $endforeach
  }
}

fn Object* ghostty_json_types()
{
  String json = ZString.str_view((ZString)ghostty_type_json());
  Object* root = json.parse_json(tmem)!!;
  return root.get("types")!!;
}

fn void test_ghostty_c_structs() @test => @pool()
{
  Object* types = ghostty_json_types();
  ghostty_check_struct(GhosttyString, types);
  ghostty_check_struct(GhosttyCodepointBuffer, types);
  ghostty_check_struct(GhosttyColorRgb, types);
  ghostty_check_struct(GhosttyStyleColor, types);
  ghostty_check_struct(GhosttyStyle, types);
  ghostty_check_struct(GhosttyTerminalScrollbar, types);
  ghostty_check_struct(GhosttyTerminalModeConfig, types);
  ghostty_check_struct(GhosttyTerminalScrollViewport, types);
  ghostty_check_struct(GhosttyPointCoordinate, types);
  ghostty_check_struct(GhosttyPoint, types);
  ghostty_check_struct(GhosttySizeReportSize, types);
  ghostty_check_struct(GhosttyRenderStateCursor, types);
  ghostty_check_struct(GhosttyRenderStateColors, types);
  ghostty_check_struct(GhosttyTerminalDesktopNotification, types);
  ghostty_check_struct(GhosttyTerminalProgramStatus, types);
  ghostty_check_struct(GhosttyClipboardContent, types);
  ghostty_check_struct(GhosttyClipboardWriteReply, types);
  ghostty_check_struct(GhosttyClipboardWrite, types);
  ghostty_check_struct(GhosttyWriter, types);
  ghostty_check_struct(GhosttyMimeReader, types);
  ghostty_check_struct(GhosttyPaste, types);
  ghostty_check_struct(GhosttyMouseEncoderSize, types);
  ghostty_check_struct(GhosttyMousePosition, types);
}

fn bool ghostty_enum_constant(Object* types, String constant_name, long* lib_value)
{
  bool found = false;
  types.@each_entry(; String type_name, Object* type)
  {
    if (!found && type.get_string("kind")!! == "enum")
    {
      String prefix = type.get_string("prefix")!!;
      if (constant_name.starts_with(prefix))
      {
        String value_name = constant_name[prefix.len..];
        Object* values = type.get("values")!!;
        if (values.has_key(value_name))
        {
          *lib_value = (long)values.get_ulong(value_name)!!;
          found = true;
        }
      }
    }
  };
  return found;
}

struct GhosttyConstant
{
  String name;
  long value;
}

fn void test_ghostty_c_constants() @test => @pool()
{
  Object* types = ghostty_json_types();
  GhosttyConstant[] constants = {
    { "GHOSTTY_SUCCESS", GHOSTTY_SUCCESS },

    { "GHOSTTY_TERMINAL_OPT_USERDATA", GHOSTTY_TERMINAL_OPT_USERDATA },
    { "GHOSTTY_TERMINAL_OPT_WRITE_PTY", GHOSTTY_TERMINAL_OPT_WRITE_PTY },
    { "GHOSTTY_TERMINAL_OPT_BELL", GHOSTTY_TERMINAL_OPT_BELL },
    { "GHOSTTY_TERMINAL_OPT_XTVERSION", GHOSTTY_TERMINAL_OPT_XTVERSION },
    { "GHOSTTY_TERMINAL_OPT_TITLE_CHANGED", GHOSTTY_TERMINAL_OPT_TITLE_CHANGED },
    { "GHOSTTY_TERMINAL_OPT_SIZE", GHOSTTY_TERMINAL_OPT_SIZE },
    { "GHOSTTY_TERMINAL_OPT_COLOR_FOREGROUND", GHOSTTY_TERMINAL_OPT_COLOR_FOREGROUND },
    { "GHOSTTY_TERMINAL_OPT_COLOR_BACKGROUND", GHOSTTY_TERMINAL_OPT_COLOR_BACKGROUND },
    { "GHOSTTY_TERMINAL_OPT_COLOR_CURSOR", GHOSTTY_TERMINAL_OPT_COLOR_CURSOR },
    { "GHOSTTY_TERMINAL_OPT_COLOR_PALETTE", GHOSTTY_TERMINAL_OPT_COLOR_PALETTE },
    { "GHOSTTY_TERMINAL_OPT_CLIPBOARD_WRITE", GHOSTTY_TERMINAL_OPT_CLIPBOARD_WRITE },
    { "GHOSTTY_TERMINAL_OPT_SCROLLBACK_MAX_BYTES", GHOSTTY_TERMINAL_OPT_SCROLLBACK_MAX_BYTES },
    { "GHOSTTY_TERMINAL_OPT_SCROLLBACK_MAX_LINES", GHOSTTY_TERMINAL_OPT_SCROLLBACK_MAX_LINES },
    { "GHOSTTY_TERMINAL_OPT_DESKTOP_NOTIFICATION", GHOSTTY_TERMINAL_OPT_DESKTOP_NOTIFICATION },
    { "GHOSTTY_TERMINAL_OPT_MODE", GHOSTTY_TERMINAL_OPT_MODE },
    { "GHOSTTY_TERMINAL_OPT_TERMINFO_NAME", GHOSTTY_TERMINAL_OPT_TERMINFO_NAME },
    { "GHOSTTY_TERMINAL_OPT_RENDER_HOLD", GHOSTTY_TERMINAL_OPT_RENDER_HOLD },
    { "GHOSTTY_TERMINAL_OPT_PROGRAM_STATUS", GHOSTTY_TERMINAL_OPT_PROGRAM_STATUS },

    { "GHOSTTY_TERMINAL_DATA_COLS", GHOSTTY_TERMINAL_DATA_COLS },
    { "GHOSTTY_TERMINAL_DATA_ROWS", GHOSTTY_TERMINAL_DATA_ROWS },
    { "GHOSTTY_TERMINAL_DATA_CURSOR_X", GHOSTTY_TERMINAL_DATA_CURSOR_X },
    { "GHOSTTY_TERMINAL_DATA_CURSOR_Y", GHOSTTY_TERMINAL_DATA_CURSOR_Y },
    { "GHOSTTY_TERMINAL_DATA_ACTIVE_SCREEN", GHOSTTY_TERMINAL_DATA_ACTIVE_SCREEN },
    { "GHOSTTY_TERMINAL_DATA_SCROLLBAR", GHOSTTY_TERMINAL_DATA_SCROLLBAR },
    { "GHOSTTY_TERMINAL_DATA_MOUSE_TRACKING", GHOSTTY_TERMINAL_DATA_MOUSE_TRACKING },
    { "GHOSTTY_TERMINAL_DATA_TITLE", GHOSTTY_TERMINAL_DATA_TITLE },
    { "GHOSTTY_TERMINAL_DATA_MODE", GHOSTTY_TERMINAL_DATA_MODE },

    { "GHOSTTY_TERMINAL_SCREEN_ALTERNATE", GHOSTTY_TERMINAL_SCREEN_ALTERNATE },
    { "GHOSTTY_TERMINAL_SCROLL_VIEWPORT_BOTTOM", GHOSTTY_TERMINAL_SCROLL_VIEWPORT_BOTTOM },
    { "GHOSTTY_TERMINAL_SCROLL_VIEWPORT_ROW", GHOSTTY_TERMINAL_SCROLL_VIEWPORT_ROW },
    { "GHOSTTY_POINT_TAG_ACTIVE", GHOSTTY_POINT_TAG_ACTIVE },
    { "GHOSTTY_POINT_TAG_SCREEN", GHOSTTY_POINT_TAG_SCREEN },

    { "GHOSTTY_RENDER_STATE_DIRTY_FALSE", GHOSTTY_RENDER_STATE_DIRTY_FALSE },
    { "GHOSTTY_RENDER_STATE_DIRTY_FULL", GHOSTTY_RENDER_STATE_DIRTY_FULL },
    { "GHOSTTY_RENDER_STATE_OPT_DIRTY", GHOSTTY_RENDER_STATE_OPT_DIRTY },
    { "GHOSTTY_RENDER_STATE_DATA_COLS", GHOSTTY_RENDER_STATE_DATA_COLS },
    { "GHOSTTY_RENDER_STATE_DATA_ROWS", GHOSTTY_RENDER_STATE_DATA_ROWS },
    { "GHOSTTY_RENDER_STATE_DATA_DIRTY", GHOSTTY_RENDER_STATE_DATA_DIRTY },
    { "GHOSTTY_RENDER_STATE_DATA_ROW_ITERATOR", GHOSTTY_RENDER_STATE_DATA_ROW_ITERATOR },
    { "GHOSTTY_RENDER_STATE_DATA_CURSOR", GHOSTTY_RENDER_STATE_DATA_CURSOR },
    { "GHOSTTY_RENDER_STATE_DATA_COLORS", GHOSTTY_RENDER_STATE_DATA_COLORS },
    { "GHOSTTY_RENDER_STATE_ROW_DATA_RAW", GHOSTTY_RENDER_STATE_ROW_DATA_RAW },
    { "GHOSTTY_RENDER_STATE_ROW_DATA_CELLS", GHOSTTY_RENDER_STATE_ROW_DATA_CELLS },
    { "GHOSTTY_RENDER_STATE_ROW_CELLS_DATA_RAW", GHOSTTY_RENDER_STATE_ROW_CELLS_DATA_RAW },
    { "GHOSTTY_RENDER_STATE_ROW_CELLS_DATA_STYLE", GHOSTTY_RENDER_STATE_ROW_CELLS_DATA_STYLE },
    { "GHOSTTY_RENDER_STATE_ROW_CELLS_DATA_GRAPHEMES_BUF", GHOSTTY_RENDER_STATE_ROW_CELLS_DATA_GRAPHEMES_BUF },
    { "GHOSTTY_RENDER_STATE_ROW_CELLS_DATA_BG_COLOR", GHOSTTY_RENDER_STATE_ROW_CELLS_DATA_BG_COLOR },
    { "GHOSTTY_RENDER_STATE_ROW_CELLS_DATA_FG_COLOR", GHOSTTY_RENDER_STATE_ROW_CELLS_DATA_FG_COLOR },
    { "GHOSTTY_RENDER_STATE_ROW_CELLS_DATA_HAS_STYLING", GHOSTTY_RENDER_STATE_ROW_CELLS_DATA_HAS_STYLING },

    { "GHOSTTY_CELL_DATA_WIDE", GHOSTTY_CELL_DATA_WIDE },
    { "GHOSTTY_CELL_WIDE_NARROW", GHOSTTY_CELL_WIDE_NARROW },
    { "GHOSTTY_CELL_WIDE_WIDE", GHOSTTY_CELL_WIDE_WIDE },
    { "GHOSTTY_CELL_WIDE_SPACER_TAIL", GHOSTTY_CELL_WIDE_SPACER_TAIL },
    { "GHOSTTY_ROW_DATA_WRAP", GHOSTTY_ROW_DATA_WRAP },

    { "GHOSTTY_CURSOR_STYLE_BAR", GHOSTTY_CURSOR_STYLE_BAR },
    { "GHOSTTY_CURSOR_STYLE_BLOCK", GHOSTTY_CURSOR_STYLE_BLOCK },
    { "GHOSTTY_CURSOR_STYLE_UNDERLINE", GHOSTTY_CURSOR_STYLE_UNDERLINE },

    { "GHOSTTY_STYLE_COLOR_PALETTE", GHOSTTY_STYLE_COLOR_PALETTE },
    { "GHOSTTY_STYLE_COLOR_RGB", GHOSTTY_STYLE_COLOR_RGB },
    { "GHOSTTY_SGR_UNDERLINE_CURLY", GHOSTTY_SGR_UNDERLINE_CURLY },

    { "GHOSTTY_PROGRAM_STATUS_STATE_DONE", GHOSTTY_PROGRAM_STATUS_STATE_DONE },
    { "GHOSTTY_PROGRAM_STATUS_STATE_BLOCKED", GHOSTTY_PROGRAM_STATUS_STATE_BLOCKED },
    { "GHOSTTY_PROGRAM_STATUS_STATE_ERROR", GHOSTTY_PROGRAM_STATUS_STATE_ERROR },

    { "GHOSTTY_CLIPBOARD_LOCATION_STANDARD", GHOSTTY_CLIPBOARD_LOCATION_STANDARD },
    { "GHOSTTY_CLIPBOARD_WRITE_RESULT_SUCCESS", GHOSTTY_CLIPBOARD_WRITE_RESULT_SUCCESS },
    { "GHOSTTY_CLIPBOARD_WRITE_RESULT_UNSUPPORTED", GHOSTTY_CLIPBOARD_WRITE_RESULT_UNSUPPORTED },
    { "GHOSTTY_PASTE_SOURCE_TEXT", GHOSTTY_PASTE_SOURCE_TEXT },

    { "GHOSTTY_FOCUS_GAINED", GHOSTTY_FOCUS_GAINED },
    { "GHOSTTY_FOCUS_LOST", GHOSTTY_FOCUS_LOST },

    { "GHOSTTY_KEY_ACTION_PRESS", GHOSTTY_KEY_ACTION_PRESS },

    { "GHOSTTY_KEY_UNIDENTIFIED", GHOSTTY_KEY_UNIDENTIFIED },
    { "GHOSTTY_KEY_BACKQUOTE", GHOSTTY_KEY_BACKQUOTE },
    { "GHOSTTY_KEY_BACKSLASH", GHOSTTY_KEY_BACKSLASH },
    { "GHOSTTY_KEY_BRACKET_LEFT", GHOSTTY_KEY_BRACKET_LEFT },
    { "GHOSTTY_KEY_BRACKET_RIGHT", GHOSTTY_KEY_BRACKET_RIGHT },
    { "GHOSTTY_KEY_COMMA", GHOSTTY_KEY_COMMA },
    { "GHOSTTY_KEY_DIGIT_0", GHOSTTY_KEY_DIGIT_0 },
    { "GHOSTTY_KEY_EQUAL", GHOSTTY_KEY_EQUAL },
    { "GHOSTTY_KEY_A", GHOSTTY_KEY_A },
    { "GHOSTTY_KEY_MINUS", GHOSTTY_KEY_MINUS },
    { "GHOSTTY_KEY_PERIOD", GHOSTTY_KEY_PERIOD },
    { "GHOSTTY_KEY_QUOTE", GHOSTTY_KEY_QUOTE },
    { "GHOSTTY_KEY_SEMICOLON", GHOSTTY_KEY_SEMICOLON },
    { "GHOSTTY_KEY_SLASH", GHOSTTY_KEY_SLASH },
    { "GHOSTTY_KEY_BACKSPACE", GHOSTTY_KEY_BACKSPACE },
    { "GHOSTTY_KEY_ENTER", GHOSTTY_KEY_ENTER },
    { "GHOSTTY_KEY_SPACE", GHOSTTY_KEY_SPACE },
    { "GHOSTTY_KEY_TAB", GHOSTTY_KEY_TAB },
    { "GHOSTTY_KEY_DELETE", GHOSTTY_KEY_DELETE },
    { "GHOSTTY_KEY_END", GHOSTTY_KEY_END },
    { "GHOSTTY_KEY_HOME", GHOSTTY_KEY_HOME },
    { "GHOSTTY_KEY_INSERT", GHOSTTY_KEY_INSERT },
    { "GHOSTTY_KEY_PAGE_DOWN", GHOSTTY_KEY_PAGE_DOWN },
    { "GHOSTTY_KEY_PAGE_UP", GHOSTTY_KEY_PAGE_UP },
    { "GHOSTTY_KEY_ARROW_DOWN", GHOSTTY_KEY_ARROW_DOWN },
    { "GHOSTTY_KEY_ARROW_LEFT", GHOSTTY_KEY_ARROW_LEFT },
    { "GHOSTTY_KEY_ARROW_RIGHT", GHOSTTY_KEY_ARROW_RIGHT },
    { "GHOSTTY_KEY_ARROW_UP", GHOSTTY_KEY_ARROW_UP },
    { "GHOSTTY_KEY_ESCAPE", GHOSTTY_KEY_ESCAPE },
    { "GHOSTTY_KEY_F1", GHOSTTY_KEY_F1 },

    { "GHOSTTY_MOUSE_ENCODER_OPT_SIZE", GHOSTTY_MOUSE_ENCODER_OPT_SIZE },
    { "GHOSTTY_MOUSE_ENCODER_OPT_ANY_BUTTON_PRESSED", GHOSTTY_MOUSE_ENCODER_OPT_ANY_BUTTON_PRESSED },
    { "GHOSTTY_MOUSE_ENCODER_OPT_TRACK_LAST_CELL", GHOSTTY_MOUSE_ENCODER_OPT_TRACK_LAST_CELL },
    { "GHOSTTY_MOUSE_BUTTON_LEFT", GHOSTTY_MOUSE_BUTTON_LEFT },
    { "GHOSTTY_MOUSE_BUTTON_RIGHT", GHOSTTY_MOUSE_BUTTON_RIGHT },
    { "GHOSTTY_MOUSE_BUTTON_MIDDLE", GHOSTTY_MOUSE_BUTTON_MIDDLE },
    { "GHOSTTY_MOUSE_BUTTON_FOUR", GHOSTTY_MOUSE_BUTTON_FOUR },
    { "GHOSTTY_MOUSE_BUTTON_FIVE", GHOSTTY_MOUSE_BUTTON_FIVE },
  };

  foreach (c : constants)
  {
    long lib_value;
    bool found = ghostty_enum_constant(types, c.name, &lib_value);
    assert(found, "%s: missing from ghostty_type_json enums", c.name);
    assert(c.value == lib_value, "%s: value src=%s lib=%s", c.name, c.value, lib_value);
  }
}
