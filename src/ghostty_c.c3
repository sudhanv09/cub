module cub;
import std;

// Raw bindings to libghostty-vt 1.1.0 (scripts/build.sh ghostty), the terminal emulation behind
// src/api_term.c3. Only what cub uses. The C ABI is stable for all of 1.x; what each function
// does is documented in vendor/ghostty/include/ghostty/vt/.
//
// test/ghostty_c_test.c3 compares every struct and constant here with what the linked library
// says about itself (ghostty_type_json).

alias GhosttyTerminal = void*;
alias GhosttyRenderState = void*;
alias GhosttyRowIterator = void*;
alias GhosttyRowCells = void*;
alias GhosttyKeyEncoder = void*;
alias GhosttyKeyEvent = void*;
alias GhosttyMouseEncoder = void*;
alias GhosttyMouseEvent = void*;
alias GhosttyTrackedGridRef = void*;

const CInt GHOSTTY_SUCCESS = 0;

const CInt GHOSTTY_TERMINAL_OPT_USERDATA = 1;
const CInt GHOSTTY_TERMINAL_OPT_WRITE_PTY = 2;
const CInt GHOSTTY_TERMINAL_OPT_BELL = 3;
const CInt GHOSTTY_TERMINAL_OPT_XTVERSION = 5;
const CInt GHOSTTY_TERMINAL_OPT_TITLE_CHANGED = 6;
const CInt GHOSTTY_TERMINAL_OPT_SIZE = 7;
const CInt GHOSTTY_TERMINAL_OPT_COLOR_FOREGROUND = 12;
const CInt GHOSTTY_TERMINAL_OPT_COLOR_BACKGROUND = 13;
const CInt GHOSTTY_TERMINAL_OPT_COLOR_CURSOR = 14;
const CInt GHOSTTY_TERMINAL_OPT_COLOR_PALETTE = 15;
const CInt GHOSTTY_TERMINAL_OPT_CLIPBOARD_WRITE = 27;
const CInt GHOSTTY_TERMINAL_OPT_SCROLLBACK_MAX_BYTES = 28;
const CInt GHOSTTY_TERMINAL_OPT_SCROLLBACK_MAX_LINES = 29;
const CInt GHOSTTY_TERMINAL_OPT_DESKTOP_NOTIFICATION = 30;
const CInt GHOSTTY_TERMINAL_OPT_MODE = 35;
const CInt GHOSTTY_TERMINAL_OPT_TERMINFO_NAME = 38;
const CInt GHOSTTY_TERMINAL_OPT_RENDER_HOLD = 42;
const CInt GHOSTTY_TERMINAL_OPT_PROGRAM_STATUS = 47;

const CInt GHOSTTY_TERMINAL_DATA_COLS = 1;
const CInt GHOSTTY_TERMINAL_DATA_ROWS = 2;
const CInt GHOSTTY_TERMINAL_DATA_CURSOR_X = 3;
const CInt GHOSTTY_TERMINAL_DATA_CURSOR_Y = 4;
const CInt GHOSTTY_TERMINAL_DATA_ACTIVE_SCREEN = 6;
const CInt GHOSTTY_TERMINAL_DATA_SCROLLBAR = 9;
const CInt GHOSTTY_TERMINAL_DATA_MOUSE_TRACKING = 11;
const CInt GHOSTTY_TERMINAL_DATA_TITLE = 12;
const CInt GHOSTTY_TERMINAL_DATA_MODE = 37;

const CInt GHOSTTY_TERMINAL_SCREEN_ALTERNATE = 1;

const CInt GHOSTTY_TERMINAL_SCROLL_VIEWPORT_BOTTOM = 1;
const CInt GHOSTTY_TERMINAL_SCROLL_VIEWPORT_ROW = 3;

const CInt GHOSTTY_POINT_TAG_ACTIVE = 0;
const CInt GHOSTTY_POINT_TAG_SCREEN = 2;

// Modes of the DEC kind are their number.
const ushort GHOSTTY_MODE_FOCUS_EVENT = 1004;
const ushort GHOSTTY_MODE_MOUSE_ALTERNATE_SCROLL = 1007;
const ushort GHOSTTY_MODE_SYNCHRONIZED_OUTPUT = 2026;

const CInt GHOSTTY_RENDER_STATE_DIRTY_FALSE = 0;
const CInt GHOSTTY_RENDER_STATE_DIRTY_FULL = 2;
const CInt GHOSTTY_RENDER_STATE_OPT_DIRTY = 1;

const CInt GHOSTTY_RENDER_STATE_DATA_COLS = 1;
const CInt GHOSTTY_RENDER_STATE_DATA_ROWS = 2;
const CInt GHOSTTY_RENDER_STATE_DATA_DIRTY = 3;
const CInt GHOSTTY_RENDER_STATE_DATA_ROW_ITERATOR = 4;
const CInt GHOSTTY_RENDER_STATE_DATA_CURSOR = 18;
const CInt GHOSTTY_RENDER_STATE_DATA_COLORS = 19;

const CInt GHOSTTY_RENDER_STATE_ROW_DATA_RAW = 2;
const CInt GHOSTTY_RENDER_STATE_ROW_DATA_CELLS = 3;

const CInt GHOSTTY_RENDER_STATE_ROW_CELLS_DATA_RAW = 1;
const CInt GHOSTTY_RENDER_STATE_ROW_CELLS_DATA_STYLE = 2;
const CInt GHOSTTY_RENDER_STATE_ROW_CELLS_DATA_GRAPHEMES_BUF = 4;
const CInt GHOSTTY_RENDER_STATE_ROW_CELLS_DATA_BG_COLOR = 5;
const CInt GHOSTTY_RENDER_STATE_ROW_CELLS_DATA_FG_COLOR = 6;
const CInt GHOSTTY_RENDER_STATE_ROW_CELLS_DATA_HAS_STYLING = 8;

const CInt GHOSTTY_CELL_DATA_WIDE = 3;
const CInt GHOSTTY_CELL_WIDE_NARROW = 0;
const CInt GHOSTTY_CELL_WIDE_WIDE = 1;
const CInt GHOSTTY_CELL_WIDE_SPACER_TAIL = 2;
const CInt GHOSTTY_ROW_DATA_WRAP = 1;

const CInt GHOSTTY_CURSOR_STYLE_BAR = 0;
const CInt GHOSTTY_CURSOR_STYLE_BLOCK = 1;
const CInt GHOSTTY_CURSOR_STYLE_UNDERLINE = 2;

const char GHOSTTY_STYLE_COLOR_PALETTE = 1;
const char GHOSTTY_STYLE_COLOR_RGB = 2;
const ushort GHOSTTY_STYLE_FLAG_BOLD = 1 << 0;
const ushort GHOSTTY_STYLE_FLAG_ITALIC = 1 << 1;
const ushort GHOSTTY_STYLE_FLAG_FAINT = 1 << 2;
const ushort GHOSTTY_STYLE_FLAG_INVERSE = 1 << 4;
const ushort GHOSTTY_STYLE_FLAG_INVISIBLE = 1 << 5;
const ushort GHOSTTY_STYLE_FLAG_STRIKETHROUGH = 1 << 6;
const ushort GHOSTTY_STYLE_UNDERLINE_SHIFT = 8;
const ushort GHOSTTY_STYLE_UNDERLINE_MASK = 7 << 8;
const ushort GHOSTTY_SGR_UNDERLINE_CURLY = 3;

const CInt GHOSTTY_PROGRAM_STATUS_STATE_DONE = 2;
const CInt GHOSTTY_PROGRAM_STATUS_STATE_BLOCKED = 3;
const CInt GHOSTTY_PROGRAM_STATUS_STATE_ERROR = 4;

const CInt GHOSTTY_CLIPBOARD_LOCATION_STANDARD = 0;
const CInt GHOSTTY_CLIPBOARD_WRITE_RESULT_SUCCESS = 0;
const CInt GHOSTTY_CLIPBOARD_WRITE_RESULT_UNSUPPORTED = 2;
const CInt GHOSTTY_PASTE_SOURCE_TEXT = 1;

const CInt GHOSTTY_FOCUS_GAINED = 0;
const CInt GHOSTTY_FOCUS_LOST = 1;

const CInt GHOSTTY_KEY_ACTION_PRESS = 1;
const ushort GHOSTTY_MODS_SHIFT = 1 << 0;

const CInt GHOSTTY_KEY_UNIDENTIFIED = 0;
const CInt GHOSTTY_KEY_BACKQUOTE = 1;
const CInt GHOSTTY_KEY_BACKSLASH = 2;
const CInt GHOSTTY_KEY_BRACKET_LEFT = 3;
const CInt GHOSTTY_KEY_BRACKET_RIGHT = 4;
const CInt GHOSTTY_KEY_COMMA = 5;
const CInt GHOSTTY_KEY_DIGIT_0 = 6;
const CInt GHOSTTY_KEY_EQUAL = 16;
const CInt GHOSTTY_KEY_A = 20;
const CInt GHOSTTY_KEY_MINUS = 46;
const CInt GHOSTTY_KEY_PERIOD = 47;
const CInt GHOSTTY_KEY_QUOTE = 48;
const CInt GHOSTTY_KEY_SEMICOLON = 49;
const CInt GHOSTTY_KEY_SLASH = 50;
const CInt GHOSTTY_KEY_BACKSPACE = 53;
const CInt GHOSTTY_KEY_ENTER = 58;
const CInt GHOSTTY_KEY_SPACE = 63;
const CInt GHOSTTY_KEY_TAB = 64;
const CInt GHOSTTY_KEY_DELETE = 68;
const CInt GHOSTTY_KEY_END = 69;
const CInt GHOSTTY_KEY_HOME = 71;
const CInt GHOSTTY_KEY_INSERT = 72;
const CInt GHOSTTY_KEY_PAGE_DOWN = 73;
const CInt GHOSTTY_KEY_PAGE_UP = 74;
const CInt GHOSTTY_KEY_ARROW_DOWN = 75;
const CInt GHOSTTY_KEY_ARROW_LEFT = 76;
const CInt GHOSTTY_KEY_ARROW_RIGHT = 77;
const CInt GHOSTTY_KEY_ARROW_UP = 78;
const CInt GHOSTTY_KEY_ESCAPE = 120;
const CInt GHOSTTY_KEY_F1 = 121;

const CInt GHOSTTY_MOUSE_ENCODER_OPT_SIZE = 3;
const CInt GHOSTTY_MOUSE_ENCODER_OPT_ANY_BUTTON_PRESSED = 4;
const CInt GHOSTTY_MOUSE_ENCODER_OPT_TRACK_LAST_CELL = 5;
const CInt GHOSTTY_MOUSE_BUTTON_LEFT = 1;
const CInt GHOSTTY_MOUSE_BUTTON_RIGHT = 2;
const CInt GHOSTTY_MOUSE_BUTTON_MIDDLE = 3;
const CInt GHOSTTY_MOUSE_BUTTON_FOUR = 4;
const CInt GHOSTTY_MOUSE_BUTTON_FIVE = 5;

struct GhosttyString
{
  char* ptr;
  usz len;
}

struct GhosttyCodepointBuffer
{
  uint* ptr;
  usz cap;
  usz len;
}

struct GhosttyColorRgb
{
  char r;
  char g;
  char b;
}

struct GhosttyStyleColor
{
  char tag;
  union value
  {
    char palette;
    GhosttyColorRgb rgb;
  }
}

struct GhosttyStyle
{
  GhosttyStyleColor fg_color;
  GhosttyStyleColor bg_color;
  GhosttyStyleColor underline_color;
  ushort flags;
  ushort reserved;
}

struct GhosttyTerminalScrollbar
{
  ulong total;
  ulong offset;
  ulong len;
}

struct GhosttyTerminalModeConfig
{
  ushort mode;
  bool value;
}

struct GhosttyTerminalScrollViewport
{
  CInt tag;
  union value
  {
    sz delta;
    usz row;
    ulong[2] _padding;
  }
}

struct GhosttyPointCoordinate
{
  ushort x;
  uint y;
}

struct GhosttyPoint
{
  CInt tag;
  union value
  {
    GhosttyPointCoordinate coordinate;
    ulong[2] _padding;
  }
}

struct GhosttySizeReportSize
{
  ushort rows;
  ushort columns;
  uint cell_width;
  uint cell_height;
}

// Structs with a `size` are set up with it: { .size = X::size }.
struct GhosttyRenderStateCursor
{
  usz size;
  bool viewport_has_value;
  ushort viewport_x;
  ushort viewport_y;
  bool wide_tail;
  bool visible;
  bool blinking;
  bool password_input;
  CInt visual_style;
}

struct GhosttyRenderStateColors
{
  usz size;
  GhosttyColorRgb background;
  GhosttyColorRgb foreground;
  GhosttyColorRgb cursor;
  bool cursor_has_value;
  GhosttyColorRgb[256] palette;
}

struct GhosttyTerminalDesktopNotification
{
  GhosttyString title;
  GhosttyString body;
}

struct GhosttyTerminalProgramStatus
{
  CInt state;
  CInt kind;
  ichar progress;
  GhosttyString id;
  GhosttyString app;
  GhosttyString title;
  GhosttyString message;
}

struct GhosttyClipboardContent
{
  GhosttyString mime;
  GhosttyString data;
}

struct GhosttyClipboardWriteReply
{
  usz size;
  CInt result;
  bool remember;
}

alias GhosttyClipboardWriteReplyFn = fn void(GhosttyClipboardWrite* write, GhosttyClipboardWriteReply* reply);

struct GhosttyClipboardWrite
{
  CInt location;
  GhosttyClipboardContent* contents;
  usz contents_len;
  GhosttyString name;
  bool granted;
  bool can_remember;
  void* ctx;
  GhosttyClipboardWriteReplyFn reply;
}

alias GhosttyWriterFn = fn bool(void* userdata, char* data, usz len);

struct GhosttyWriter
{
  GhosttyWriterFn write;
  void* userdata;
}

alias GhosttyMimeReaderFn = fn bool(void* userdata, GhosttyString mime, GhosttyWriter writer);

struct GhosttyMimeReader
{
  GhosttyMimeReaderFn read;
  void* userdata;
}

struct GhosttyPaste
{
  usz size;
  CInt location;
  CInt source;
  GhosttyString* mimes;
  usz mimes_len;
  GhosttyMimeReader reader;
  bool allow_unsafe;
}

struct GhosttyMouseEncoderSize
{
  usz size;
  uint screen_width;
  uint screen_height;
  uint cell_width;
  uint cell_height;
  uint padding_top;
  uint padding_bottom;
  uint padding_right;
  uint padding_left;
}

struct GhosttyMousePosition
{
  float x;
  float y;
}

// Allocators are null everywhere: the library's own.

extern fn char* ghostty_type_json();
extern fn void ghostty_color_palette_default(GhosttyColorRgb* palette);

extern fn CInt ghostty_terminal_new(void* allocator, GhosttyTerminal* terminal, ushort cols, ushort rows);
extern fn void ghostty_terminal_free(GhosttyTerminal terminal);
extern fn CInt ghostty_terminal_resize(GhosttyTerminal terminal, ushort cols, ushort rows, uint cell_w, uint cell_h);
extern fn CInt ghostty_terminal_set(GhosttyTerminal terminal, CInt option, void* value);
extern fn CInt ghostty_terminal_get(GhosttyTerminal terminal, CInt data, void* out);
extern fn void ghostty_terminal_vt_write(GhosttyTerminal terminal, char* data, usz len);
extern fn CInt ghostty_terminal_scroll_viewport(GhosttyTerminal terminal, GhosttyTerminalScrollViewport to);
extern fn CInt ghostty_terminal_paste(GhosttyTerminal terminal, GhosttyPaste* paste, bool* pasted);
extern fn CInt ghostty_terminal_grid_ref_track(GhosttyTerminal terminal, GhosttyPoint point, GhosttyTrackedGridRef* out);

extern fn void ghostty_tracked_grid_ref_free(GhosttyTrackedGridRef r);
extern fn CInt ghostty_tracked_grid_ref_set(GhosttyTrackedGridRef r, GhosttyTerminal terminal, GhosttyPoint point);
extern fn CInt ghostty_tracked_grid_ref_point(GhosttyTrackedGridRef r, CInt tag, GhosttyPointCoordinate* out);

extern fn CInt ghostty_render_state_new(void* allocator, GhosttyRenderState* state);
extern fn void ghostty_render_state_free(GhosttyRenderState state);
extern fn CInt ghostty_render_state_update(GhosttyRenderState state, GhosttyTerminal terminal);
extern fn CInt ghostty_render_state_clean(GhosttyRenderState state);
extern fn CInt ghostty_render_state_get(GhosttyRenderState state, CInt data, void* out);
extern fn CInt ghostty_render_state_set(GhosttyRenderState state, CInt option, void* value);
extern fn CInt ghostty_render_state_row_iterator_new(void* allocator, GhosttyRowIterator* rows);
extern fn void ghostty_render_state_row_iterator_free(GhosttyRowIterator rows);
extern fn bool ghostty_render_state_row_iterator_next(GhosttyRowIterator rows);
extern fn bool ghostty_render_state_row_iterator_next_dirty(GhosttyRowIterator rows, ushort* y);
extern fn CInt ghostty_render_state_row_get(GhosttyRowIterator rows, CInt data, void* out);
extern fn CInt ghostty_render_state_row_cells_new(void* allocator, GhosttyRowCells* cells);
extern fn void ghostty_render_state_row_cells_free(GhosttyRowCells cells);
extern fn bool ghostty_render_state_row_cells_next(GhosttyRowCells cells);
extern fn CInt ghostty_render_state_row_cells_get(GhosttyRowCells cells, CInt data, void* out);
extern fn CInt ghostty_cell_get(ulong cell, CInt data, void* out);
extern fn CInt ghostty_row_get(ulong row, CInt data, void* out);

extern fn CInt ghostty_key_encoder_new(void* allocator, GhosttyKeyEncoder* encoder);
extern fn void ghostty_key_encoder_free(GhosttyKeyEncoder encoder);
extern fn CInt ghostty_key_encoder_set_from_terminal(GhosttyKeyEncoder encoder, GhosttyTerminal terminal);
extern fn CInt ghostty_key_encoder_encode(GhosttyKeyEncoder encoder, GhosttyKeyEvent event, char* buf, usz cap, usz* written);
extern fn CInt ghostty_key_event_new(void* allocator, GhosttyKeyEvent* event);
extern fn void ghostty_key_event_free(GhosttyKeyEvent event);
extern fn CInt ghostty_key_event_set_action(GhosttyKeyEvent event, CInt action);
extern fn CInt ghostty_key_event_set_key(GhosttyKeyEvent event, CInt key);
extern fn CInt ghostty_key_event_set_mods(GhosttyKeyEvent event, ushort mods);
extern fn CInt ghostty_key_event_set_consumed_mods(GhosttyKeyEvent event, ushort mods);
extern fn CInt ghostty_key_event_set_utf8(GhosttyKeyEvent event, GhosttyString text);
extern fn CInt ghostty_key_event_set_unshifted_codepoint(GhosttyKeyEvent event, uint codepoint);

extern fn CInt ghostty_mouse_encoder_new(void* allocator, GhosttyMouseEncoder* encoder);
extern fn void ghostty_mouse_encoder_free(GhosttyMouseEncoder encoder);
extern fn CInt ghostty_mouse_encoder_set(GhosttyMouseEncoder encoder, CInt option, void* value);
extern fn CInt ghostty_mouse_encoder_set_from_terminal(GhosttyMouseEncoder encoder, GhosttyTerminal terminal);
extern fn CInt ghostty_mouse_encoder_encode(GhosttyMouseEncoder encoder, GhosttyMouseEvent event, char* buf, usz cap, usz* written);
extern fn CInt ghostty_mouse_event_new(void* allocator, GhosttyMouseEvent* event);
extern fn void ghostty_mouse_event_free(GhosttyMouseEvent event);
extern fn CInt ghostty_mouse_event_set_action(GhosttyMouseEvent event, CInt action);
extern fn CInt ghostty_mouse_event_set_button(GhosttyMouseEvent event, CInt button);
extern fn CInt ghostty_mouse_event_clear_button(GhosttyMouseEvent event);
extern fn CInt ghostty_mouse_event_set_mods(GhosttyMouseEvent event, ushort mods);
extern fn CInt ghostty_mouse_event_set_position(GhosttyMouseEvent event, GhosttyMousePosition position);
extern fn CInt ghostty_focus_encode(CInt event, char* buf, usz cap, usz* written);
