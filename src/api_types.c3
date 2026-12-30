module cub;
import std;

// ============================================================================
// cub C ABI (0.2) — shared types, rules and the complete function list.
//
// Boundary: C3 owns text, files, platform and pixels. Lua owns everything with
// a name (commands, keymaps, undo, point/mark, prompts, hooks, settings).
//
// Rules
//  1. One entry: C3 calls Lua only through one lua_pcall per event (plus
//     startup). No cub_* function ever calls into Lua.
//  2. Strings: Lua -> C3 is a borrowed (ptr, len), valid for the call only.
//     C3 -> Lua copies into a caller-provided buffer (out, cap); the function
//     returns the full length, and copies only when it fits.
//  3. Buffers and views are integer ids (> 0). Status functions return
//     CUB_OK (0) or a negative CUB_E_* code. Query functions return a value
//     >= 0, or a negative CUB_E_* code.
//  4. No C3 fault or Lua error crosses the ABI: every cub_* function handles
//     its own faults and reports them as status codes.
//  5. Rendering never calls Lua; it draws only from state set via cub_ui_* and
//     cub_view_*.
//
// Positions are UTF-8 byte offsets (int64). Lua converts results with tonumber().
//
// Function list (C notation for ffi.cdef; long = int64_t, char* = const char*
// for inputs). Owner file in brackets.
//
// Text [src/api_text.c3]
//   int64_t cub_buf_new(void);
//   int     cub_buf_free(int64_t buf);
//   int64_t cub_buf_len(int64_t buf);
//   int64_t cub_buf_line_count(int64_t buf);
//   int64_t cub_buf_line_to_byte(int64_t buf, int64_t line);
//   int64_t cub_buf_byte_to_line(int64_t buf, int64_t pos);
//   int64_t cub_buf_char_index(int64_t buf, int64_t pos);
//   int64_t cub_buf_char_to_byte(int64_t buf, int64_t char_idx);
//   int64_t cub_buf_next_char(int64_t buf, int64_t pos);   next grapheme cluster boundary
//   int64_t cub_buf_prev_char(int64_t buf, int64_t pos);   previous cluster start
//   int64_t cub_buf_column(int64_t buf, int64_t pos, int64_t tab_width);
//           display column of pos on its line (0-based; tabs to tab stops, clusters 0/1/2 cells)
//   int64_t cub_buf_at_column(int64_t buf, int64_t line, int64_t col, int64_t tab_width);
//           byte position of the cluster at display column col (end of line when shorter)
//   int64_t cub_buf_cluster_start(int64_t buf, int64_t pos);
//   int64_t cub_buf_cluster_count(int64_t buf, int64_t start, int64_t end);
//   int64_t cub_text_width(const char* s, int64_t len, int64_t tab_width);
//           display columns of a string from column 0
//   int64_t cub_text_fit(const char* s, int64_t len, int64_t cols, int64_t tab_width);
//           byte length of the longest prefix fitting in cols columns
//   int64_t cub_text_clusters(const char* s, int64_t len);
//   int     cub_buf_insert(int64_t buf, int64_t pos, const char* text, int64_t len);
//   int     cub_buf_delete(int64_t buf, int64_t start, int64_t end);
//   int64_t cub_buf_read(int64_t buf, int64_t start, int64_t len, char* out);
//   int64_t cub_buf_find(int64_t buf, const char* needle, int64_t len, int64_t from, int flags);
//   int64_t cub_buf_find_range(int64_t buf, const char* needle, int64_t len, int64_t lo, int64_t hi, int flags);
//   int     cub_buf_position(int64_t buf, int64_t pos, int utf8, int64_t* out_line_char);
//           LSP line and character of pos (UTF-16 units, or bytes when utf8), clamped
//   int64_t cub_buf_offset(int64_t buf, int64_t line, int64_t character, int utf8);   the reverse
//   int64_t cub_watch_new(int64_t buf, int utf8);        records the buffer's edits; returns a watch id
//   int     cub_watch_free(int64_t buf, int64_t watch);
//   int64_t cub_watch_take(int64_t buf, int64_t watch, CubChange** changes, char** text);
//           the number of edits since the last take (valid until the next take or free), or
//           CUB_E_RANGE when the record was dropped and only the whole text is right
// Files [src/api_text.c3]
//   int     cub_file_load(int64_t buf, const char* path, int64_t path_len);
//           a file whose line endings are all "\r\n" is loaded with "\n" and marks the buffer CRLF
//   int     cub_file_write(int64_t buf, const char* path, int64_t path_len, int mode);
//           mode >= 0 sets the file mode; mode < 0 keeps the existing mode (0666 less the umask when new);
//           a CRLF buffer is written with "\r\n"
//   int     cub_buf_crlf(int64_t buf);                   1 when the buffer is CRLF, else 0
//   int     cub_buf_set_crlf(int64_t buf, int crlf);
//   int     cub_file_stat(const char* path, int64_t path_len, CubStat* out);
//   int     cub_file_writable(const char* path, int64_t len);            1 | 0
//   int     cub_file_hash(const char* path, int64_t len, int64_t* hash); of a regular file's bytes
//   int64_t cub_file_realpath(const char* path, int64_t len, char* out, int64_t cap);
//           canonical name; a missing last component is kept under its resolved directory
//   int     cub_file_remove(const char* path, int64_t path_len);
//   int64_t cub_dir_list(const char* path, int64_t path_len, char* out, int64_t cap);
//           NUL-separated entries sorted by name, dirs suffixed '/', no trailing separator
// File operations (0.4) [src/api_text.c3]. All synchronous; paths are (ptr, len).
//   int     cub_file_lstat(const char* path, int64_t len, CubLstat* out);   CUB_E_NOT_FOUND when missing
//   int64_t cub_file_readlink(const char* path, int64_t len, char* out, int64_t cap);
//   int     cub_file_rename(const char* from, int64_t flen, const char* to, int64_t tlen);
//           never overwrites: CUB_E_EXISTS when `to` exists, CUB_E_XDEV across filesystems
//   int     cub_file_copy(const char* from, int64_t flen, const char* to, int64_t tlen);
//           regular files only (CUB_E_INVALID otherwise), keeps the mode, CUB_E_EXISTS when `to` exists
//   int     cub_dir_create(const char* path, int64_t len, int mode);       no parents; CUB_E_EXISTS
//   int     cub_dir_remove(const char* path, int64_t len);                 empty only; CUB_E_NOT_EMPTY
//   int     cub_file_chmod(const char* path, int64_t len, int mode);       mode 0..0o7777
//   int     cub_file_symlink(const char* target, int64_t tlen, const char* link, int64_t llen);
//   int     cub_file_touch(const char* path, int64_t len);                 creates when missing, else mtime = now
//   int64_t cub_user_name(int uid, char* out, int64_t cap);                CUB_E_NOT_FOUND when unknown
//   int64_t cub_group_name(int gid, char* out, int64_t cap);
// Errors map errno: ENOENT/ENOTDIR -> NOT_FOUND, EEXIST -> EXISTS, ENOTEMPTY -> NOT_EMPTY,
// EXDEV -> XDEV, EACCES/EPERM -> PERM, EISDIR -> IS_DIR, anything else -> IO.
// Platform [src/api_sys.c3]
//   double  cub_sys_now_ms(void);
//   void    cub_sys_quit(void);
//   void    cub_sys_set_timer(double ms);
//   int     cub_sys_set_title(const char* text, int64_t len);
//   int     cub_sys_headless(void);
//   const char* cub_lua_source(const char* name, int64_t len, int64_t* size);
//           an embedded module's source [src/lua.c3], NULL when there is none
//   int     cub_clip_set(const char* text, int64_t len);
//   int64_t cub_clip_get(char* out, int64_t cap);
//   int     cub_primary_set(const char* text, int64_t len);
//   int64_t cub_primary_get(char* out, int64_t cap);
//           the primary selection (Wayland, X11), with the clipboard's in-memory fallback
//   int     cub_sys_set_pointer(int shape);              a CUB_POINTER_* value
// Platform 0.4.8 [src/api_sys.c3, src/desktop.c3]
//   float   cub_sys_display_scale(void);                 physical pixels per logical pixel
//   int     cub_sys_window_info(CubWindowInfo* out);     logical window/state/screen size
//   int     cub_sys_window_resize(int w, int h);         logical window size
//   int     cub_sys_window_set_state(int state);         CUB_WIN_* (0 normal, 1 maximized, 2 fullscreen)
//   int     cub_sys_drop_put(const char* data, int64_t len);  feed a text/uri-list file drop
//   int64_t cub_sys_drop_get(char* out, int64_t cap);    NUL-separated paths of the last file drop
//   int64_t cub_uri_list_parse(const char* data, int64_t len, char* out, int64_t cap);
//           NUL-separated decoded local paths from a text/uri-list
//   int     cub_key_translate(uint keysym, uint base, uint latin, uint mods, uint composed, CubKeyResult* out);
//           pure key translation (see src/keys.c3); 1 when a KEY/TEXT event results
//   float   cub_display_scale_from_wayland(int scale_120);
//   float   cub_display_scale_from_xft(const char* resources, int64_t len);
//   int     cub_scale_px(int logical, float display_scale);
//   int     cub_scale_coord(int logical, float display_scale);
// Pixels [src/api_ui.c3]
//   int     cub_ui_set_config(const CubUiConfig* cfg);
//   int64_t cub_view_new(int64_t buf);
//   int     cub_view_set(int64_t view, const CubViewState* state);
//   int     cub_view_visible_lines(int64_t view);
//   int     cub_view_text_width(int64_t view);
//   int     cub_view_point_x(int64_t view);
//   int64_t cub_view_pos_at(int64_t view, int x, int y);
//   int     cub_view_pos_rect(int64_t view, int64_t pos, CubPointRect* out);
//           1 and where the text at pos is drawn (left edge, row top and height), 0 when its
//           row is not on screen
//   int     cub_view_set_style(int64_t view, int face_id, int pad_x, int pad_y);
//           background face and padding of one view, for popups
//   int     cub_ui_set_echo(const char* text, int64_t len, int is_error);
//   int     cub_ui_set_mode_line(const char* left, int64_t left_len, const char* right, int64_t right_len);
//           left/right are format templates expanded when drawn: %l point line (1-based),
//           %c point column (1-based; a tab advances to the next multiple of tab_width),
//           %L total line count, %p position of the view in the text ("All", "Top", "Bot"
//           or "NN%"), %% a literal '%'; any other %x is literal
//   void    cub_ui_redraw(void);
// Fonts and families (0.4.3) [src/api_ui.c3, src/fonts.c3]
//   int64_t cub_font_load(const char* path, int64_t len, int index);
//           font id of face `index` (0 unless a collection) of the file, with one more
//           reference when already loaded. CUB_E_FONT when it cannot be loaded.
//   int     cub_font_free(int64_t font);
//           drops one reference; the last one unloads it and removes it from families
//   int     cub_family_set(int family, const CubFamily* fonts);
//           family 1..31; CUB_FAMILY_DEFAULT is the one views draw with, and its regular
//           font is the main font every layout measures with
//   int     cub_family_set_fallbacks(int family, const char* paths, int64_t len);
//           NUL-separated font files tried in order for glyphs the family lacks (files
//           that cannot be loaded are skipped); paths == NULL: fc-match candidates
//   int     cub_ui_set_font_size(float px);
// Views, layout, faces and spans (0.3) [src/api_ui.c3, src/spans.c3]
//   int     cub_view_free(int64_t view);
//   int     cub_ui_metrics(CubUiMetrics* out);
//   int     cub_view_set_rect(int64_t view, const CubViewRect* rect);
//   int     cub_view_set_mode_line(int64_t view, const char* left, int64_t left_len, const char* right, int64_t right_len);
//           format codes are the same as cub_ui_set_mode_line, expanded with the view's point
//   int     cub_view_set_prompt(int64_t view, const char* text, int64_t len, int face_id);
//   int     cub_ui_set_views(const int64_t* ids, int count);
//   int     cub_ui_set_face(int id, const CubFace* face);
//   int     cub_view_set_spans(int64_t view, const CubSpan* spans, int count);
//   int     cub_view_scrollbar(int64_t view, int* out);
//           1 when the view draws a scrollbar, else 0; out[0..5] = x, width, track y,
//           track height, thumb y, thumb height in window pixels
// Variable pitch and face scale (0.4.7) [src/api_ui.c3, src/render.c3, src/spans.c3]
//   CubViewState.family is the view's base font family (0 = CUB_FAMILY_DEFAULT); the gutter,
//   mode line, tabs, echo and prompt stay in the main font. CubFace.scale (0 = unset) sizes
//   the face's glyphs relative to the view's base size; a row takes the height of its tallest
//   span and every span on it shares one baseline. The layout spans (cub_view_set_layout_spans,
//   the same CubSpan shape) are the only faces that move geometry: Lua pushes the scaled faces
//   over the whole buffer so scrolling and paging see the same heights as drawing.
//   int     cub_view_set_folds(int64_t view, const CubFoldRange* folds, int count);
//   int     cub_view_set_narrow(int64_t view, int64_t start, int64_t end);
//   int     cub_view_scroll_by_px(int64_t view, int delta_px, CubScrollAnchor* out);
//   int     cub_view_scroll_by_rows(int64_t view, int delta_rows, CubScrollAnchor* out);
//   int     cub_view_ensure_visible(int64_t view, int64_t pos, int margin_rows, int conservative, CubScrollAnchor* out);
//   int     cub_view_recenter_anchor(int64_t view, int64_t pos, int where, CubScrollAnchor* out);
//   int64_t cub_view_visual_move(int64_t view, int64_t pos, int delta_rows, int goal_x, int* out_x);
//   int     cub_view_visual_line_bounds(int64_t view, int64_t pos, int64_t* start_out, int64_t* end_out);
//   int     cub_view_visible_range(int64_t view, CubVisibleRange* out);
//   int     cub_view_set_layout_spans(int64_t view, const CubSpan* spans, int count);
//   int     cub_view_page_rows(int64_t view, int dir);
//   int     cub_view_set_marks(int64_t view, const CubLineMark* marks, int count);
//           a narrow colour bar left of the text on each logical line named; marks
//           sorted by line, lines 0-based, face is a face id (its foreground is drawn).
// Background programs (0.6) [src/api_proc.c3, csource/cub_proc.c]
//   int64_t cub_proc_start(const char* args, int64_t args_len, const char* env, int64_t env_len,
//                          const char* cwd, int want_stdin, char* err, int64_t errcap);
//           args: NUL-terminated strings, args[0] looked up in PATH; env: NUL-terminated NAME=value
//           entries added to ours; cwd may be NULL; want_stdin 0: /dev/null. A handle (> 0), or
//           CUB_E_IO with the reason in err
//   int     cub_proc_pid(int64_t proc);
//   int     cub_proc_write(int64_t proc, const char* data, int64_t len);   queued, never blocks
//   int64_t cub_proc_pending(int64_t proc);     bytes queued for stdin and not written yet (-1: bad handle)
//   int     cub_proc_close_stdin(int64_t proc);                           after the queue is written
//   int     cub_proc_kill(int64_t proc);        TERM to the group, KILL 2 s later; drops output
//   int     cub_proc_next(CubProcEvent* ev, char* out, int64_t cap);
//           the next piece of output or exit (1), 0 when nothing is waiting; the exit comes after
//           all output and frees the handle
//   double  cub_proc_now(void);                 real monotonic ms (not the screen driver's clock)
//   int     cub_proc_wait(double timeout_ms);   headless runs: sleep until something is waiting
//
// Inline text (0.6.2) [src/inline.c3, src/api_ui.c3, src/render.c3]
//   int     cub_view_set_inline(int64_t view, const CubInline* items, int count);
//           replaces the view's text that is shown but not in the buffer; items sorted by
//           pos, copied. CUB_INLINE_AT draws before the character at pos (pos snaps to its
//           cluster) and counts for the line's width; the cursor at pos is after it.
//           CUB_INLINE_END draws after the last character of pos's line. CUB_INLINE_HIDE
//           (0.7.5) hides the len bytes from pos, except line breaks; text and face are
//           ignored, ranges may overlap, and an AT item inside shows in their place.
//           CUB_INLINE_IMAGE (0.7.5) shows the picture `face`, a loaded cub_image_load
//           handle, below pos's line; text and len are ignored. Nothing shows for one that is
//           not ready or freed. Empty
//           items are dropped; line breaks and control characters are drawn as a space. Switching the
//           view to another buffer drops the items. CUB_E_RANGE for pos outside the text,
//           CUB_E_INVALID for unsorted items or a bad face, kind or text.
//
// Pictures (0.7.5) [src/image.c3]
//   int     cub_image_load(const char* path, int64_t len, int max_w, int max_h);
//           starts reading a PNG, JPEG, GIF (first frame) or BMP file on a thread, shrunk to
//           fit; returns a handle > 0. CUB_E_INVALID when 128 are loaded.
//   int     cub_image_info(int id, int* out_w, int* out_h);
//           1 when it is loaded, 0 while it is not, CUB_E_IO when it cannot be shown
//   int     cub_image_free(int id);
//           waits for its thread; items that still name it show nothing
//
// Handles (0.3): buffer and view ids are generational, (gen << 16) | (slot + 1) with gen >= 1
// bumped when a slot is freed, so a freed id never aliases a later allocation.
//
// Multi-view layout (0.3): cub_ui_set_views fixes the ordered list of views ui_draw paints,
// each inside its CubViewRect (window pixels; the rect includes the view's mode line when
// CUB_VIEW_SHOW_MODE_LINE is set). The echo line is painted at the bottom of the window
// unless a listed view's rect overlaps it; then echo text is painted after that view's input
// (a message during a prompt). Until cub_ui_set_views is first called, the first
// live view is drawn full-window above the echo line with the global cub_ui_set_mode_line
// text and flags taken from CubUiConfig (0.2 behaviour).
// ============================================================================

const int CUB_OK           = 0;
const int CUB_E_BAD_HANDLE = -1;
const int CUB_E_RANGE      = -2;
const int CUB_E_IO         = -3;
const int CUB_E_NOT_FOUND  = -4;
const int CUB_E_IS_DIR     = -5;
const int CUB_E_FONT       = -6;
const int CUB_E_INVALID    = -7;
const int CUB_E_EXISTS     = -8;  // target already exists (rename, copy, mkdir)
const int CUB_E_NOT_EMPTY  = -9;  // directory not empty (rmdir)
const int CUB_E_XDEV       = -10; // rename across filesystems; callers copy + delete
const int CUB_E_PERM       = -11; // permission denied

// CubLstat.type
const int CUB_FT_FILE    = 1;
const int CUB_FT_DIR     = 2;
const int CUB_FT_SYMLINK = 3;
const int CUB_FT_FIFO    = 4;
const int CUB_FT_SOCKET  = 5;
const int CUB_FT_CHAR    = 6;
const int CUB_FT_BLOCK   = 7;
const int CUB_FT_OTHER   = 8;

// cub_buf_find flags. Forward: first match starting at >= from.
// Backward: last match starting at < from. CASE_FOLD folds ASCII letters only.
const int CUB_FIND_BACKWARD  = 1;
const int CUB_FIND_CASE_FOLD = 2;

// Event kinds.
const int CUB_EV_KEY        = 1; // key press or repeat; `key` holds the name
const int CUB_EV_TEXT       = 2; // committed UTF-8 text; never sent while Ctrl or Alt is held
const int CUB_EV_MOUSE_DOWN = 3;
const int CUB_EV_MOUSE_UP   = 4;
const int CUB_EV_MOUSE_MOVE = 5; // while a button is held; button 0: hover, once per wake
const int CUB_EV_SCROLL     = 6; // dx/dy as reported by gfx
const int CUB_EV_RESIZE     = 7;
const int CUB_EV_FOCUS      = 8; // button = 1 focus in, 0 focus out
const int CUB_EV_CLOSE      = 9; // window close requested; Lua decides (cub_sys_quit)
const int CUB_EV_TIMER      = 10; // one-shot timer from cub_sys_set_timer fired
const int CUB_EV_DROP       = 11; // files were dropped on the window; cub_sys_drop_get reads the paths
const int CUB_EV_PROC       = 12; // programs have output or ended; cub_proc_next takes it

// CubProcEvent.kind
const int CUB_PROC_STDOUT = 1;
const int CUB_PROC_STDERR = 2;
const int CUB_PROC_EXIT   = 3;
const int CUB_PROC_TERM   = 4; // output that went to the program's terminal (api_term.c3)

struct CubProcEvent
{
  long handle;
  int kind;
  int code;    // EXIT: exit status, or 128 + signal
  int signal;  // EXIT: the signal that ended the program, else 0
  int reserved;
  long len;    // STDOUT, STDERR: bytes copied; TERM: bytes there were
}

// Modifier bits.
const uint CUB_MOD_SHIFT = 1;
const uint CUB_MOD_CTRL  = 2;
const uint CUB_MOD_ALT   = 4;
const uint CUB_MOD_SUPER = 8;

// Pointer shapes (cub_sys_set_pointer).
const int CUB_POINTER_ARROW    = 0;
const int CUB_POINTER_TEXT     = 1;
const int CUB_POINTER_HAND     = 2;
const int CUB_POINTER_RESIZE_H = 3; // left-right
const int CUB_POINTER_RESIZE_V = 4; // up-down

// Key names (lowercase, not NUL-terminated, length in key_len):
//   "a".."z" (also with Shift), "0".."9", "space", "enter", "tab", "backspace",
//   "delete", "escape", "insert", "left", "right", "up", "down", "home", "end",
//   "pageup", "pagedown", "f1".."f12", and every printable ASCII symbol as the layout
//   produces it ("!" "<" "/" "{" ...; Shift is cleared because the symbol is the shifted
//   level). Non-ASCII text arrives as TEXT only. Modifier keys alone produce no event.
struct CubEvent
{
  int kind;
  uint mods;
  int key_len;
  int text_len;
  char[16] key;
  char[16] text;
  int x;          // mouse position, window pixels
  int y;
  int button;     // 1 left, 2 middle, 3 right (FOCUS: 1 in, 0 out)
  float dx;       // scroll deltas
  float dy;
  int reserved;
  double time_ms; // monotonic milliseconds
}

// Whitespace indicator bitmask for CubViewState.show_whitespace.
const uint CUB_WS_TABS     = 1;
const uint CUB_WS_TRAILING = 2;
const uint CUB_WS_SPACES   = 4;

// View state pushed by Lua before drawing. Selection is drawn when
// mark_active != 0 and mark != point. All 0.4.6 fields default to 0.
struct CubViewState
{
  long buf;
  long point;
  long mark;
  long scroll_line;
  long scroll_row_byte; // byte offset within scroll_line of top visual row (>= 0)
  int scroll_y_px;      // sub-row pixel offset inside top visual row (>= 0)
  int mark_active;
  int scroll_x;         // horizontal scroll in pixels (>= 0)
  int wrap;             // 0 = off, 1 = word wrap (long words split at char boundary)
  int fill_column;      // 0 = off, >0 = vertical 1px ruler at this column
  uint show_whitespace; // bitmask: CUB_WS_TABS=1, CUB_WS_TRAILING=2, CUB_WS_SPACES=4
  int tab_width;        // 0 = use global cfg.tab_width, >0 = per-view override
  int family;           // 0 = the default family (mono); > 0 a proportional base family
  int wrap_column;      // > 0: rows wrap after this many columns, when the view is wider
  int cursor_style;     // 0 = the config's, 1 bar, 2 block
}

// Logical line fold range: lines start_line+1 .. end_line are hidden; start_line
// stays visible and draws " ..." after its last visual row.
struct CubFoldRange
{
  long start_line;
  long end_line;
}

// Viewport scroll anchor returned by scroll/ensure_visible/recenter queries.
struct CubScrollAnchor
{
  long line;
  long row_byte;
  int y_px;
  int reserved;
}

// Visible logical lines, byte span, and visual row count of a view's viewport.
struct CubVisibleRange
{
  long first_line;
  long last_line;
  long first_byte;
  long last_byte;
  int row_count;
  int reserved;
}

// Colors are 0xRRGGBB. Fonts go through cub_family_set, their size through
// cub_ui_set_font_size.
struct CubUiConfig
{
  int pad_x;
  int pad_y;
  int line_numbers;           // 0 none, 1 absolute, 2 relative
  int cursor_style;           // 0 bar, 1 block
  int highlight_current_line;
  int show_scrollbar;
  int tab_width;              // columns per tab stop
  int line_spacing;           // extra pixels per line
  int gamma_correct;          // blend glyphs in linear light
  uint bg;
  uint fg;
  uint cursor;
  uint selection;
  uint current_line_bg;
  uint gutter_fg;
  uint gutter_active_fg;
  uint mode_line_bg;
  uint mode_line_fg;
  uint mode_line_border;
  uint echo_bg;
  uint echo_fg;
  uint echo_error_fg;
  uint scrollbar_fg;
}

// Window state and screen size for cub_sys_window_info. Sizes are logical window units
// (Wayland surface-local coordinates, X11 pixels); screen_w/h is the current monitor's
// work area in the same units.
const int CUB_WIN_NORMAL     = 0;
const int CUB_WIN_MAXIMIZED  = 1;
const int CUB_WIN_FULLSCREEN = 2;

struct CubWindowInfo
{
  int width;
  int height;
  int normal_w;
  int normal_h;
  int state;    // CUB_WIN_*
  int screen_w;
  int screen_h;
}

// Result of cub_key_translate. mods are the adjusted CUB_MOD_* bits, key the key name,
// text the UTF-8 committed text (empty while Ctrl/Alt is held or for named keys).
struct CubKeyResult
{
  uint mods;
  int key_len;
  char[16] key;
  int text_len;
  char[16] text;
  int emit_key; // 1 when key_len > 0 (a KEY event is produced)
}

// Pixel metrics for laying out views (cub_ui_metrics).
struct CubUiMetrics
{
  int fb_w;
  int fb_h;
  int line_h;
  int char_w;  // advance of '0'
  int mode_h;  // height of a view's mode line
  int echo_h;  // height of the echo line
}

// CubViewRect.flags. Gutter, scrollbar and current-line highlight additionally require
// the matching CubUiConfig setting (line_numbers != 0, show_scrollbar, highlight_current_line).
const uint CUB_VIEW_SHOW_GUTTER    = 1 << 0;
const uint CUB_VIEW_SHOW_SCROLLBAR = 1 << 1;
const uint CUB_VIEW_SHOW_MODE_LINE = 1 << 2;
const uint CUB_VIEW_HIGHLIGHT_LINE = 1 << 3;
const uint CUB_VIEW_ACTIVE         = 1 << 4; // draws the cursor; mode line uses face 1 (else 2)
const uint CUB_VIEW_DIVIDER_LEFT   = 1 << 5; // 1 px line on the rect's left edge
const uint CUB_VIEW_DIVIDER_TOP    = 1 << 6; // 1 px line on the rect's top edge
const uint CUB_VIEW_HIDE_CURSOR    = 1 << 7; // no cursor even when ACTIVE (full-line highlight UIs)
const uint CUB_VIEW_OPAQUE         = 1 << 8; // fills the rect with the default background first, for views drawn over others

struct CubPointRect
{
  int x;
  int y;
  int h;
}

struct CubViewRect
{
  int x;
  int y;
  int w;
  int h;
  uint flags;
}

// CubFace.flags. Colors are 0xRRGGBB.
const uint CUB_FACE_HAS_FG       = 1 << 0;
const uint CUB_FACE_HAS_BG       = 1 << 1;
const uint CUB_FACE_HAS_UL_COLOR = 1 << 2; // unset: the underline uses the composed fg
const uint CUB_FACE_UNDERLINE    = 1 << 3;
const uint CUB_FACE_WAVY         = 1 << 4;
const uint CUB_FACE_INVERSE      = 1 << 5;
const uint CUB_FACE_EXTEND       = 1 << 6; // bg covering '\n' fills to the right text edge
const uint CUB_FACE_BOLD         = 1 << 7;
const uint CUB_FACE_ITALIC       = 1 << 8;
const uint CUB_FACE_PILL         = 1 << 9; // solid rounded pill background

// The family views draw with.
const int CUB_FAMILY_DEFAULT = 1;

// The fonts of a family as ids from cub_font_load; bold, italic and bold_italic
// are 0 when the family has none and its regular font is used instead.
struct CubFamily
{
  long regular;
  long bold;
  long italic;
  long bold_italic;
}

// Face ids 1..255 (0 = no face). C3 reads ids 1 and 2 for the active and inactive mode
// lines (when unset, the CubUiConfig mode-line colors are used), id 3 for the "^X"
// of control characters, id 4 for fold indicators (" ..."), and id 5 for fill-column
// ruler and whitespace indicators.
const int CUB_FACE_MODE_LINE          = 1;
const int CUB_FACE_MODE_LINE_INACTIVE = 2;
const int CUB_FACE_ESCAPE             = 3;
const int CUB_FACE_FOLD               = 4;
const int CUB_FACE_WHITESPACE         = 5;

struct CubFace
{
  uint fg;
  uint bg;
  uint ul_color;
  uint flags;
  int family_id; // 0 = the view's (default) family
  float scale;   // 0 = unset; > 0 the font size is the base size times this
}

// A decorated byte range [start, end) of the view's buffer. Higher priority wins per
// attribute (fg, bg, underline); equal priorities: the later span in the array wins.
// The region (selection) sits at priority 100: spans above it paint over the selection.
struct CubSpan
{
  long start;
  long end;
  int face;
  int priority;
}

const int CUB_INLINE_AT  = 0; // before the character at pos
const int CUB_INLINE_END = 1; // after the last character of pos's line
const int CUB_INLINE_HIDE = 2; // the bytes [pos, pos + len) are not shown
const int CUB_INLINE_IMAGE = 3; // the picture `face` below pos's line
const int CUB_INLINE_HANG = 4; // rows after the first of the line [pos, pos + len] start `face` cells in

// A bar left of the text on one logical line (as wide as its first visual row).
struct CubLineMark
{
  long line;   // 0-based logical line
  int face;    // face id; its foreground color is drawn
  int reserved;
}

struct CubInline
{
  long pos;
  char* text;
  long len;
  int face;
  int kind; // CUB_INLINE_*
}

// lstat(2) of a path (does not follow a final symlink).
struct CubLstat
{
  int type;          // CUB_FT_*
  int mode;          // permission bits (0o7777)
  int nlink;
  int uid;
  int gid;
  int target_is_dir; // symlinks: 1 target is a directory, 0 not, -1 dangling; 0 for others
  long size;
  long mtime_ns;
}

// One recorded edit (cub_watch_take): [start, end) of the text as it was just before
// was replaced by the `text_len` bytes at `text_off` of the take's text.
struct CubChange
{
  long start_line;
  long start_char;
  long end_line;
  long end_char;
  long text_off;
  long text_len;
}

struct CubStat
{
  int exists;
  int is_dir;
  int mode;       // permission bits
  int reserved;
  long size;
  long mtime_ns;
  long ctime_ns;
  long dev;
  long ino;
}

// ---------------------------------------------------------------------------
// Generational handles, shared by the buffer and view tables. A slot's stored
// generation counts its frees, so its live id carries gen = stored + 1 >= 1.
// ---------------------------------------------------------------------------

fn long handle_encode(uint[] gens, sz slot) @inline => (((long)gens[slot] + 1) << 16) | (long)(slot + 1);

// Slot of `id` when its generation is current, else -1. Rejects garbage (gen 0,
// slot out of range) and ids of freed slots. Liveness is the table's own check.
fn long handle_slot(uint[] gens, long id)
{
  if (id <= 0) return -1;
  long slot = (id & 0xFFFF) - 1;
  if (slot < 0 || slot >= (long)gens.len) return -1;
  return (id >> 16) == (long)gens[(sz)slot] + 1 ? slot : -1;
}

// Buffer handle table, shared by text, file and ui code.
const sz MAX_BUFFERS = 4096;
TextBuf*[MAX_BUFFERS] g_buffers;
uint[MAX_BUFFERS] g_buffer_gens;

fn TextBuf* api_buf(long id)
{
  long slot = handle_slot(&g_buffer_gens, id);
  return slot < 0 ? null : g_buffers[(sz)slot];
}

// Returns the new id, or CUB_E_INVALID when the table is full.
fn long api_buf_alloc()
{
  for (sz i = 0; i < MAX_BUFFERS; i++)
  {
    if (g_buffers[i] == null)
    {
      g_buffers[i] = mem::new(TextBuf);
      return handle_encode(&g_buffer_gens, i);
    }
  }
  return CUB_E_INVALID;
}

fn int api_buf_release(long id)
{
  long slot = handle_slot(&g_buffer_gens, id);
  if (slot < 0 || g_buffers[(sz)slot] == null) return CUB_E_BAD_HANDLE;
  TextBuf* t = g_buffers[(sz)slot];
  if (t.ts != null) ts_buf_detach(t);
  t.watches_free();
  t.free();
  free(t);
  g_buffers[(sz)slot] = null;
  g_buffer_gens[(sz)slot] += 1;
  return CUB_OK;
}

// Frees every buffer; the runtime calls this when a Lua state is torn down.
fn void api_buf_release_all()
{
  for (sz i = 0; i < MAX_BUFFERS; i++)
  {
    if (g_buffers[i] != null) api_buf_release(handle_encode(&g_buffer_gens, i));
  }
}
