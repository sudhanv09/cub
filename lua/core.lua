-- core: the only module that talks to the C3 ABI (src/api_types.c3).
-- Thin wrappers: int64 results become Lua numbers, C3 -> Lua strings are copied
-- out of a reusable scratch buffer, and errors become Lua errors or (nil, name).

local ffi = require("ffi")

local CDEF = [[
typedef struct {
  int kind;
  unsigned int mods;
  int key_len;
  int text_len;
  char key[16];
  char text[16];
  int x;
  int y;
  int button;
  float dx;
  float dy;
  int reserved;
  double time_ms;
} CubEvent;

typedef struct {
  int64_t buf;
  int64_t point;
  int64_t mark;
  int64_t scroll_line;
  int64_t scroll_row_byte;
  int scroll_y_px;
  int mark_active;
  int scroll_x;
  int wrap;
  int fill_column;
  unsigned int show_whitespace;
  int tab_width;
  int family;
  int wrap_column;
  int cursor_style;
} CubViewState;

typedef struct {
  int64_t start_line;
  int64_t end_line;
} CubFoldRange;

typedef struct {
  int64_t line;
  int64_t row_byte;
  int y_px;
  int reserved;
} CubScrollAnchor;

typedef struct {
  int64_t first_line;
  int64_t last_line;
  int64_t first_byte;
  int64_t last_byte;
  int row_count;
  int reserved;
} CubVisibleRange;

typedef struct {
  int pad_x;
  int pad_y;
  int line_numbers;
  int cursor_style;
  int highlight_current_line;
  int show_scrollbar;
  int tab_width;
  int line_spacing;
  int gamma_correct;
  unsigned int bg;
  unsigned int fg;
  unsigned int cursor;
  unsigned int selection;
  unsigned int current_line_bg;
  unsigned int gutter_fg;
  unsigned int gutter_active_fg;
  unsigned int mode_line_bg;
  unsigned int mode_line_fg;
  unsigned int mode_line_border;
  unsigned int echo_bg;
  unsigned int echo_fg;
  unsigned int echo_error_fg;
  unsigned int scrollbar_fg;
} CubUiConfig;

typedef struct {
  int exists;
  int is_dir;
  int mode;
  int reserved;
  int64_t size;
  int64_t mtime_ns;
  int64_t ctime_ns;
  int64_t dev;
  int64_t ino;
} CubStat;

typedef struct {
  int type;
  int mode;
  int nlink;
  int uid;
  int gid;
  int target_is_dir;
  int64_t size;
  int64_t mtime_ns;
} CubLstat;

typedef struct {
  int fb_w;
  int fb_h;
  int line_h;
  int char_w;
  int mode_h;
  int echo_h;
} CubUiMetrics;

typedef struct {
  int x;
  int y;
  int w;
  int h;
  unsigned int flags;
} CubViewRect;

typedef struct {
  int x;
  int y;
  int h;
} CubPointRect;

typedef struct {
  unsigned int fg;
  unsigned int bg;
  unsigned int ul_color;
  unsigned int flags;
  int family_id;
  float scale;
} CubFace;

typedef struct {
  int64_t regular;
  int64_t bold;
  int64_t italic;
  int64_t bold_italic;
} CubFamily;

typedef struct {
  int64_t start;
  int64_t end;
  int32_t face;
  int32_t priority;
} CubSpan;

typedef struct {
  int64_t pos;
  const char* text;
  int64_t len;
  int32_t face;
  int32_t kind;
} CubInline;

typedef struct {
  int64_t line;
  int32_t face;
  int32_t reserved;
} CubLineMark;

typedef struct {
  int width;
  int height;
  int normal_w;
  int normal_h;
  int state;
  int screen_w;
  int screen_h;
} CubWindowInfo;

typedef struct {
  unsigned int mods;
  int key_len;
  char key[16];
  int text_len;
  char text[16];
  int emit_key;
} CubKeyResult;

int64_t cub_buf_new(void);
int     cub_buf_free(int64_t buf);
int64_t cub_buf_len(int64_t buf);
int64_t cub_buf_line_count(int64_t buf);
int64_t cub_buf_line_to_byte(int64_t buf, int64_t line);
int64_t cub_buf_byte_to_line(int64_t buf, int64_t pos);
int64_t cub_buf_char_index(int64_t buf, int64_t pos);
int64_t cub_buf_char_to_byte(int64_t buf, int64_t char_idx);
int64_t cub_buf_next_char(int64_t buf, int64_t pos);
int64_t cub_buf_prev_char(int64_t buf, int64_t pos);
int64_t cub_buf_column(int64_t buf, int64_t pos, int64_t tab_width);
int64_t cub_buf_at_column(int64_t buf, int64_t line, int64_t col, int64_t tab_width);
int64_t cub_buf_cluster_start(int64_t buf, int64_t pos);
int64_t cub_buf_cluster_count(int64_t buf, int64_t start, int64_t end);
int64_t cub_text_width(const char* s, int64_t len, int64_t tab_width);
int64_t cub_text_fit(const char* s, int64_t len, int64_t cols, int64_t tab_width);
int64_t cub_text_clusters(const char* s, int64_t len);
int     cub_buf_insert(int64_t buf, int64_t pos, const char* text, int64_t len);
int     cub_buf_delete(int64_t buf, int64_t start, int64_t end);
int64_t cub_buf_read(int64_t buf, int64_t start, int64_t len, char* out);
int64_t cub_buf_find(int64_t buf, const char* needle, int64_t len, int64_t from, int flags);
int64_t cub_buf_find_range(int64_t buf, const char* needle, int64_t len, int64_t lo, int64_t hi, int flags);

typedef struct {
  int64_t start_line;
  int64_t start_char;
  int64_t end_line;
  int64_t end_char;
  int64_t text_off;
  int64_t text_len;
} CubChange;

int     cub_buf_position(int64_t buf, int64_t pos, int utf8, int64_t* out_line_char);
int64_t cub_buf_offset(int64_t buf, int64_t line, int64_t character, int utf8);
int64_t cub_watch_new(int64_t buf, int utf8);
int     cub_watch_free(int64_t buf, int64_t watch);
int64_t cub_watch_take(int64_t buf, int64_t watch, CubChange** changes, char** text);

int     cub_buf_crlf(int64_t buf);
int     cub_buf_set_crlf(int64_t buf, int crlf);
int     cub_file_load(int64_t buf, const char* path, int64_t path_len);
int     cub_file_write(int64_t buf, const char* path, int64_t path_len, int mode);
int     cub_file_stat(const char* path, int64_t path_len, CubStat* out);
int     cub_file_remove(const char* path, int64_t path_len);
int     cub_file_writable(const char* path, int64_t len);
int     cub_file_hash(const char* path, int64_t len, int64_t* hash);
int64_t cub_file_realpath(const char* path, int64_t len, char* out, int64_t cap);
int64_t cub_dir_list(const char* path, int64_t path_len, char* out, int64_t cap);
int     cub_file_lstat(const char* path, int64_t len, CubLstat* out);
int64_t cub_file_readlink(const char* path, int64_t len, char* out, int64_t cap);
int     cub_file_rename(const char* from, int64_t flen, const char* to, int64_t tlen);
int     cub_file_copy(const char* from, int64_t flen, const char* to, int64_t tlen);
int     cub_dir_create(const char* path, int64_t len, int mode);
int     cub_dir_remove(const char* path, int64_t len);
int     cub_file_chmod(const char* path, int64_t len, int mode);
int     cub_file_symlink(const char* target, int64_t tlen, const char* link, int64_t llen);
int     cub_file_touch(const char* path, int64_t len);
int64_t cub_user_name(int uid, char* out, int64_t cap);
int64_t cub_group_name(int gid, char* out, int64_t cap);

double  cub_sys_now_ms(void);
void    cub_sys_quit(void);
void    cub_sys_set_timer(double ms);
int     cub_sys_set_title(const char* text, int64_t len);
int     cub_sys_headless(void);
const char* cub_lua_source(const char* name, int64_t len, int64_t* size);
int     cub_clip_set(const char* text, int64_t len);
int64_t cub_clip_get(char* out, int64_t cap);
int     cub_primary_set(const char* text, int64_t len);
int64_t cub_primary_get(char* out, int64_t cap);
int     cub_sys_set_pointer(int shape);
float   cub_sys_display_scale(void);
int     cub_sys_window_info(CubWindowInfo* out);
int     cub_sys_window_resize(int w, int h);
int     cub_sys_window_set_state(int state);
int     cub_sys_drop_put(const char* data, int64_t len);
int64_t cub_sys_drop_get(char* out, int64_t cap);
int64_t cub_uri_list_parse(const char* data, int64_t len, char* out, int64_t cap);

typedef struct {
  int64_t handle;
  int kind;
  int code;
  int signal;
  int reserved;
  int64_t len;
} CubProcEvent;

int64_t cub_proc_start(const char* args, int64_t args_len, const char* env, int64_t env_len,
                       const char* cwd, int want_stdin, char* err, int64_t errcap);
int     cub_proc_pid(int64_t proc);
int     cub_proc_write(int64_t proc, const char* data, int64_t len);
int64_t cub_proc_pending(int64_t proc);
int     cub_proc_close_stdin(int64_t proc);
int     cub_proc_kill(int64_t proc);
int     cub_proc_next(CubProcEvent* ev, char* out, int64_t cap);
double  cub_proc_now(void);
int     cub_proc_wait(double timeout_ms);

typedef struct {
  int64_t total;
  int64_t top;
  int cols;
  int rows;
  int alt;
  int mouse;
  int alt_scroll;
  int held;
} CubTermInfo;

typedef struct {
  int64_t dropped;
  int64_t kept;
  const char* text;
  int64_t len;
  int64_t top;
  int64_t cursor_row;
  int64_t cursor_col;
} CubTermText;

int64_t cub_term_open(const char* args, int64_t args_len, const char* env, int64_t env_len, const char* cwd,
                      int cols, int rows, int64_t scrollback, int64_t* proc, char* err, int64_t errcap);
int     cub_term_free(int64_t term);
int     cub_term_resize(int64_t term, int cols, int rows);
int     cub_term_colors(int64_t term, unsigned int fg, unsigned int bg, unsigned int cursor, const unsigned int* ansi);
int     cub_term_info(int64_t term, CubTermInfo* info);
int     cub_term_news(int64_t term);
int64_t cub_term_string(int64_t term, int what, const char** out);
int     cub_term_busy(int64_t term);
int     cub_term_scroll(int64_t term, int64_t row);
int     cub_term_text(int64_t term, int all, CubTermText* out);
int     cub_term_row_wrapped(int64_t term, int64_t row);
int     cub_term_print(int64_t term, const char* text, int64_t len);
int     cub_term_key(int64_t term, const char* name, int64_t len, unsigned int mods);
int     cub_term_type(int64_t term, const char* text, int64_t len);
int     cub_term_paste(int64_t term, const char* text, int64_t len);
int     cub_term_mouse(int64_t term, int64_t view, int action, int button, unsigned int mods, int x, int y, int pressed);
int     cub_term_focus(int64_t term, int focused);
int     cub_view_set_term(int64_t view, int64_t term, int show);
int     cub_view_grid(int64_t view, int* cols, int* rows);
int     cub_key_translate(unsigned int keysym, unsigned int base, unsigned int latin,
                          unsigned int mods, unsigned int composed, CubKeyResult* out);
float   cub_display_scale_from_wayland(int scale_120);
float   cub_display_scale_from_xft(const char* resources, int64_t len);
int     cub_scale_px(int logical, float display_scale);
int     cub_scale_coord(int logical, float display_scale);

int64_t cub_font_load(const char* path, int64_t len, int index);
int     cub_font_free(int64_t font);
int     cub_family_set(int family, const CubFamily* fonts);
int     cub_family_set_fallbacks(int family, const char* paths, int64_t len);
int     cub_ui_set_font_size(float px);
int     cub_ui_set_config(const CubUiConfig* cfg);
int64_t cub_view_new(int64_t buf);
int     cub_view_set(int64_t view, const CubViewState* state);
int     cub_view_visible_lines(int64_t view);
int     cub_view_text_width(int64_t view);
int     cub_view_point_x(int64_t view);
int64_t cub_view_pos_at(int64_t view, int x, int y);
int     cub_view_pos_rect(int64_t view, int64_t pos, CubPointRect* out);
int     cub_view_set_style(int64_t view, int face_id, int pad_x, int pad_y);
int     cub_ui_set_echo(const char* text, int64_t len, int is_error);
int     cub_ui_set_mode_line(const char* left, int64_t left_len, const char* right, int64_t right_len);
void    cub_ui_redraw(void);

int     cub_view_free(int64_t view);
int     cub_ui_metrics(CubUiMetrics* out);
int     cub_view_set_rect(int64_t view, const CubViewRect* rect);
int     cub_view_set_mode_line(int64_t view, const char* left, int64_t left_len, const char* right, int64_t right_len);
int     cub_view_set_prompt(int64_t view, const char* text, int64_t len, int face_id);
int     cub_ui_set_views(const int64_t* ids, int count);
int     cub_ui_set_face(int id, const CubFace* face);
int     cub_view_set_spans(int64_t view, const CubSpan* spans, int count);
int     cub_view_scrollbar(int64_t view, int* out);

int     cub_view_set_folds(int64_t view, const CubFoldRange* folds, int count);
int     cub_view_set_narrow(int64_t view, int64_t start, int64_t end);
int     cub_view_scroll_by_px(int64_t view, int delta_px, CubScrollAnchor* out);
int     cub_view_scroll_by_rows(int64_t view, int delta_rows, CubScrollAnchor* out);
int     cub_view_ensure_visible(int64_t view, int64_t pos, int margin_rows, int conservative, CubScrollAnchor* out);
int     cub_view_recenter_anchor(int64_t view, int64_t pos, int where, CubScrollAnchor* out);
int64_t cub_view_visual_move(int64_t view, int64_t pos, int delta_rows, int goal_x, int* out_x);
int     cub_view_visual_line_bounds(int64_t view, int64_t pos, int64_t* start_out, int64_t* end_out);
int     cub_view_visible_range(int64_t view, CubVisibleRange* out);
int     cub_view_set_layout_spans(int64_t view, const CubSpan* spans, int count);
int     cub_view_set_inline(int64_t view, const CubInline* items, int count);
int     cub_image_load(const char* path, int64_t len, int max_w, int max_h);
int     cub_image_info(int id, int* out_w, int* out_h);
int     cub_image_free(int id);
int     cub_view_set_marks(int64_t view, const CubLineMark* marks, int count);
int     cub_view_page_rows(int64_t view, int dir);

int     cub_ts_attach(int64_t buf, const char* lang, int64_t lang_len);
int     cub_ts_detach(int64_t buf);
int     cub_ts_set_extra_path(const char* path, int64_t path_len);
void    cub_ts_set_max_bytes(int64_t max_bytes);
void    cub_ts_set_budget_us(int64_t slice_us, int64_t total_us);
int     cub_ts_set_face_id(const char* name, int64_t name_len, int face_id);
int     cub_ts_has_pending(void);
int     cub_ts_step(int64_t budget_us);
int     cub_ts_parse_now(int64_t buf);
int     cub_ts_retry(int64_t buf);
int     cub_ts_needs_retry(int64_t buf);
int64_t cub_ts_take_message(int64_t buf, char* out, int64_t cap);
int64_t cub_ts_sexp(int64_t buf, char* out, int64_t cap);
int     cub_ts_verify_fresh(int64_t buf);
int64_t cub_ts_grammar_status(const char* lang, int64_t lang_len, char* out, int64_t cap);
int64_t cub_ts_status_info(int64_t buf, char* out, int64_t cap);
int64_t cub_ts_node_info(int64_t buf, int64_t pos, char* out, int64_t cap);
int     cub_ts_node_motion(int64_t buf, int64_t pos, int kind, int64_t* out_pos);
int     cub_ts_node_expand(int64_t buf, int64_t start, int64_t end, int64_t* out_start, int64_t* out_end);
int     cub_ts_fold_ranges(int64_t buf, int64_t* out_starts, int64_t* out_ends, int max_count);
]]
ffi.cdef(CDEF)

local C = ffi.C
local tonumber = tonumber

local M = { C = C, ffi = ffi }

-- Names of every C function declared above (for the ABI coverage test).
function M.cdef_functions()
  local names = {}
  for name in CDEF:gmatch("([%w_]+)%(") do names[#names + 1] = name end
  return names
end

M.EV = {
  KEY = 1, TEXT = 2, MOUSE_DOWN = 3, MOUSE_UP = 4, MOUSE_MOVE = 5,
  SCROLL = 6, RESIZE = 7, FOCUS = 8, CLOSE = 9, TIMER = 10, DROP = 11, PROC = 12,
}
M.MOD = { SHIFT = 1, CTRL = 2, ALT = 4, SUPER = 8 }
M.POINTER = { ARROW = 0, TEXT = 1, HAND = 2, RESIZE_H = 3, RESIZE_V = 4 }
M.WIN = { NORMAL = 0, MAXIMIZED = 1, FULLSCREEN = 2 }

local ERR = {
  [-1] = "bad_handle", [-2] = "range", [-3] = "io", [-4] = "not_found",
  [-5] = "is_dir", [-6] = "font", [-7] = "invalid", [-8] = "exists", [-9] = "not_empty",
  [-10] = "xdev", [-11] = "perm",
}
M.ERR = ERR

local function err_name(rc)
  return ERR[rc] or ("error " .. tostring(rc))
end

-- Raises for any negative code; returns the value as a Lua number otherwise.
local function check(rc, what)
  rc = tonumber(rc)
  if rc < 0 then error(what .. ": " .. err_name(rc), 3) end
  return rc
end

-- Reusable scratch buffer for C3 -> Lua copies.
local scratch_cap = 4096
local scratch = ffi.new("char[?]", scratch_cap)
local function scratch_of(n)
  if n > scratch_cap then
    while scratch_cap < n do scratch_cap = scratch_cap * 2 end
    scratch = ffi.new("char[?]", scratch_cap)
  end
  return scratch
end

-- Calls fill(out, cap) -> full length; regrows the scratch buffer until the result fits
-- (the data may grow between calls).
local function copy_out(fill)
  local n = tonumber(fill(scratch, scratch_cap))
  while n >= 0 and n > scratch_cap do
    scratch_of(n)
    n = tonumber(fill(scratch, scratch_cap))
  end
  if n < 0 then return nil, n end
  return ffi.string(scratch, n)
end
M.copy_out = copy_out

---------------------------------------------------------------------------
-- Text
---------------------------------------------------------------------------

local buf = {}
M.buf = buf

function buf.new() return check(C.cub_buf_new(), "buf.new") end
function buf.free(b) check(C.cub_buf_free(b), "buf.free") end
function buf.len(b) return check(C.cub_buf_len(b), "buf.len") end
function buf.line_count(b) return check(C.cub_buf_line_count(b), "buf.line_count") end
function buf.line_to_byte(b, line) return check(C.cub_buf_line_to_byte(b, line), "buf.line_to_byte") end
function buf.byte_to_line(b, pos) return check(C.cub_buf_byte_to_line(b, pos), "buf.byte_to_line") end
function buf.char_index(b, pos) return check(C.cub_buf_char_index(b, pos), "buf.char_index") end
function buf.crlf(b) return check(C.cub_buf_crlf(b), "buf.crlf") == 1 end
function buf.set_crlf(b, on) check(C.cub_buf_set_crlf(b, on and 1 or 0), "buf.set_crlf") end
function buf.char_to_byte(b, ci) return check(C.cub_buf_char_to_byte(b, ci), "buf.char_to_byte") end
function buf.next_char(b, pos) return check(C.cub_buf_next_char(b, pos), "buf.next_char") end
function buf.prev_char(b, pos) return check(C.cub_buf_prev_char(b, pos), "buf.prev_char") end
function buf.column(b, pos, tab_width) return check(C.cub_buf_column(b, pos, tab_width or 1), "buf.column") end
function buf.at_column(b, line, col, tab_width) return check(C.cub_buf_at_column(b, line, col, tab_width or 1), "buf.at_column") end
function buf.cluster_count(b, start, finish) return check(C.cub_buf_cluster_count(b, start, finish), "buf.cluster_count") end
function buf.cluster_start(b, pos) return check(C.cub_buf_cluster_start(b, pos), "buf.cluster_start") end

-- Raw mutations. Editor code must go through the `edit` module instead, so
-- undo, marks and change hooks stay consistent.
function buf.insert(b, pos, s) check(C.cub_buf_insert(b, pos, s, #s), "buf.insert") end
function buf.delete(b, s, e) check(C.cub_buf_delete(b, s, e), "buf.delete") end

function buf.read(b, start, len)
  if len <= 0 then return "" end
  local out = scratch_of(len)
  local n = check(C.cub_buf_read(b, start, len, out), "buf.read")
  return ffi.string(out, n)
end

-- Returns the match start or nil. opts: { backward = bool, case_fold = bool }.
function buf.find(b, needle, from, opts)
  local flags = 0
  if opts then
    if opts.backward then flags = flags + 1 end
    if opts.case_fold then flags = flags + 2 end
  end
  local rc = tonumber(C.cub_buf_find(b, needle, #needle, from, flags))
  if rc == -4 then return nil end
  return check(rc, "buf.find")
end

-- Bounded search within [lo, hi). Returns match start or nil.
function buf.find_range(b, needle, lo, hi, opts)
  local flags = 0
  if opts then
    if opts.backward then flags = flags + 1 end
    if opts.case_fold then flags = flags + 2 end
  end
  local rc = tonumber(C.cub_buf_find_range(b, needle, #needle, lo, hi, flags))
  if rc == -4 then return nil end
  return check(rc, "buf.find_range")
end

-- LSP positions: 0-based line and character, in UTF-16 units or (utf8) bytes; clamped.
local line_char = ffi.new("int64_t[2]")
function buf.position(b, pos, utf8)
  check(C.cub_buf_position(b, pos, utf8 and 1 or 0, line_char), "buf.position")
  return tonumber(line_char[0]), tonumber(line_char[1])
end
function buf.offset(b, line, character, utf8)
  return check(C.cub_buf_offset(b, line, character, utf8 and 1 or 0), "buf.offset")
end

-- Records of edits (see lsp.text). take returns the edits since the last call as LSP
-- content changes, or nil when the record was dropped.
function buf.watch_new(b, utf8) return check(C.cub_watch_new(b, utf8 and 1 or 0), "buf.watch_new") end
function buf.watch_free(b, w) check(C.cub_watch_free(b, w), "buf.watch_free") end

local changes_out = ffi.new("CubChange*[1]")
local text_out = ffi.new("char*[1]")
function buf.watch_take(b, w)
  local n = tonumber(C.cub_watch_take(b, w, changes_out, text_out))
  if n == -2 then return nil end
  check(n, "buf.watch_take")
  local changes, text = {}, text_out[0]
  for i = 0, n - 1 do
    local c = changes_out[0][i]
    local len = tonumber(c.text_len)
    changes[i + 1] = {
      range = {
        start = { line = tonumber(c.start_line), character = tonumber(c.start_char) },
        ["end"] = { line = tonumber(c.end_line), character = tonumber(c.end_char) },
      },
      text = len > 0 and ffi.string(text + c.text_off, len) or "",
    }
  end
  return changes
end

-- Start and end (excluding the newline) of a line.
function buf.line_bounds(b, line)
  local start = buf.line_to_byte(b, line)
  if line + 1 < buf.line_count(b) then
    local finish = buf.line_to_byte(b, line + 1) - 1
    -- A mixed-file CRLF line ends before its "\r\n" cluster.
    return start, buf.cluster_start(b, finish)
  end
  return start, buf.len(b)
end

function buf.line_text(b, line)
  local s, e = buf.line_bounds(b, line)
  return buf.read(b, s, e - s)
end

---------------------------------------------------------------------------
-- Text: grapheme clusters and display width of plain strings
---------------------------------------------------------------------------

local text = {}
M.text = text

-- Display columns of s from column 0 (tabs to stops of tab_width).
function text.width(s, tab_width) return check(C.cub_text_width(s, #s, tab_width or 1), "text.width") end
-- Byte length of the longest prefix of s fitting in cols display columns.
function text.fit(s, cols, tab_width) return check(C.cub_text_fit(s, #s, cols, tab_width or 1), "text.fit") end
-- Number of grapheme clusters in s.
function text.clusters(s) return check(C.cub_text_clusters(s, #s), "text.clusters") end

---------------------------------------------------------------------------
-- Files. Return true / value, or nil plus an error name.
---------------------------------------------------------------------------

local file = {}
M.file = file

local function status(rc)
  if rc < 0 then return nil, err_name(rc) end
  return true
end

function file.load(b, path) return status(C.cub_file_load(b, path, #path)) end
-- mode (optional): file mode to set; nil keeps the existing mode (0644 for a new file).
function file.write(b, path, mode) return status(C.cub_file_write(b, path, #path, mode or -1)) end
function file.remove(path) return status(C.cub_file_remove(path, #path)) end
function file.writable(path) return C.cub_file_writable(path, #path) == 1 end

local hash_out = ffi.new("int64_t[1]")
-- A hash (int64 cdata) of a regular file's bytes; nil when it cannot be read.
function file.hash(path)
  if C.cub_file_hash(path, #path, hash_out) ~= 0 then return nil end
  return hash_out[0] + 0LL
end
-- Canonical name (symlinks resolved; the last component may be missing), or nil, err.
function file.realpath(path)
  local s, rc = copy_out(function(out, cap) return C.cub_file_realpath(path, #path, out, cap) end)
  if not s then return nil, err_name(rc) end
  return s
end

local stat_out = ffi.new("CubStat")
-- nil when the path does not exist. Follows symlinks. The times, dev and ino stay int64
-- cdata (compare with ==).
function file.stat(path)
  local rc = C.cub_file_stat(path, #path, stat_out)
  if rc < 0 then return nil, err_name(rc) end
  if stat_out.exists == 0 then return nil, "not_found" end
  return {
    is_dir = stat_out.is_dir ~= 0,
    mode = stat_out.mode,
    size = tonumber(stat_out.size),
    mtime_ns = stat_out.mtime_ns + 0LL,
    ctime_ns = stat_out.ctime_ns + 0LL,
    dev = stat_out.dev + 0LL,
    ino = stat_out.ino + 0LL,
  }
end

-- Sorted entry names; directories end with '/'.
function file.list(path)
  local s, rc = copy_out(function(out, cap) return C.cub_dir_list(path, #path, out, cap) end)
  if not s then return nil, err_name(rc) end
  local names = {}
  for name in s:gmatch("[^%z]+") do names[#names + 1] = name end
  return names
end

-- 0.4 file operations (contract: src/api_types.c3). Status calls return true or nil, err name.
file.TYPE = { [1] = "file", [2] = "dir", [3] = "symlink", [4] = "fifo", [5] = "socket",
  [6] = "char", [7] = "block", [8] = "other" }

local lstat_out = ffi.new("CubLstat")
-- { type = "file"|"dir"|"symlink"|..., mode, nlink, uid, gid, size, mtime_ns (int64 cdata),
--   target_is_dir = true|false|nil (symlinks; nil = dangling) } or nil, err name.
function file.lstat(path)
  local rc = C.cub_file_lstat(path, #path, lstat_out)
  if rc < 0 then return nil, err_name(rc) end
  local o = lstat_out
  local t = file.TYPE[o.type] or "other"
  local target_is_dir
  if t == "symlink" and o.target_is_dir >= 0 then target_is_dir = o.target_is_dir == 1 end
  return {
    type = t, mode = o.mode, nlink = o.nlink, uid = o.uid, gid = o.gid,
    size = tonumber(o.size), mtime_ns = o.mtime_ns + 0LL, target_is_dir = target_is_dir,
  }
end

function file.readlink(path)
  local s, rc = copy_out(function(out, cap) return C.cub_file_readlink(path, #path, out, cap) end)
  if not s then return nil, err_name(rc) end
  return s
end

function file.rename(from, to) return status(C.cub_file_rename(from, #from, to, #to)) end
function file.copy(from, to) return status(C.cub_file_copy(from, #from, to, #to)) end
function file.mkdir(path, mode) return status(C.cub_dir_create(path, #path, mode or 493)) end -- 0o755
function file.rmdir(path) return status(C.cub_dir_remove(path, #path)) end
function file.chmod(path, mode) return status(C.cub_file_chmod(path, #path, mode)) end
function file.symlink(target, link) return status(C.cub_file_symlink(target, #target, link, #link)) end
function file.touch(path) return status(C.cub_file_touch(path, #path)) end

local user_names, group_names = {}, {}
-- Name for a uid/gid, cached; the number as a string when unknown.
function file.user_name(uid)
  local n = user_names[uid]
  if not n then
    n = copy_out(function(out, cap) return C.cub_user_name(uid, out, cap) end) or tostring(uid)
    user_names[uid] = n
  end
  return n
end
function file.group_name(gid)
  local n = group_names[gid]
  if not n then
    n = copy_out(function(out, cap) return C.cub_group_name(gid, out, cap) end) or tostring(gid)
    group_names[gid] = n
  end
  return n
end

---------------------------------------------------------------------------
-- Platform
---------------------------------------------------------------------------

local sys = {}
M.sys = sys

function sys.now() return C.cub_sys_now_ms() end
-- "exit" hooks run first: what has to be said to other programs before cub leaves.
function sys.quit()
  require("hooks").run("exit")
  C.cub_sys_quit()
end
function sys.set_timer(ms) C.cub_sys_set_timer(ms) end
function sys.set_title(s) C.cub_sys_set_title(s, #s) end
function sys.headless() return C.cub_sys_headless() ~= 0 end
-- The source of a module compiled into cub ("cmd.help"), nil for any other.
local source_len = ffi.new("int64_t[1]")
function sys.lua_source(name)
  local data = C.cub_lua_source(name, #name, source_len)
  if data ~= nil then return ffi.string(data, source_len[0]) end
end
-- Whether other programs can paste it; cub itself always can.
function sys.clip_set(s) return C.cub_clip_set(s, #s) == 0 end
function sys.clip_get()
  return copy_out(function(out, cap) return C.cub_clip_get(out, cap) end) or ""
end
function sys.primary_set(s) C.cub_primary_set(s, #s) end
function sys.primary_get()
  return copy_out(function(out, cap) return C.cub_primary_get(out, cap) end) or ""
end
-- shape: a value of M.POINTER.
function sys.set_pointer(shape) C.cub_sys_set_pointer(shape) end

function sys.display_scale() return C.cub_sys_display_scale() end

local window_info_out = ffi.new("CubWindowInfo")
-- -> { width, height (logical window units), normal_w, normal_h, state (M.WIN), screen_w, screen_h }
function sys.window_info()
  local rc = C.cub_sys_window_info(window_info_out)
  if rc ~= 0 then return nil, err_name(rc) end
  local w = window_info_out
  return {
    width = w.width, height = w.height, normal_w = w.normal_w, normal_h = w.normal_h,
    state = w.state, screen_w = w.screen_w, screen_h = w.screen_h,
  }
end

function sys.window_resize(w, h) return C.cub_sys_window_resize(w, h) end
function sys.window_set_state(state) return C.cub_sys_window_set_state(state) end

-- Delivers a text/uri-list file drop through the platform drop queue.
function sys.drop_put(data) return check(C.cub_sys_drop_put(data, #data), "drop_put") end

-- Paths of the last file drop (NUL-separated), consumed by the call.
function sys.drop_get()
  return copy_out(function(out, cap) return C.cub_sys_drop_get(out, cap) end) or ""
end

---------------------------------------------------------------------------
-- Background programs (use through lua/proc.lua)
---------------------------------------------------------------------------

local proc = { STDOUT = 1, STDERR = 2, EXIT = 3, TERM = 4, CHUNK = 64 * 1024 }
M.proc = proc

local proc_err = ffi.new("char[512]")
local proc_event = ffi.new("CubProcEvent")
local proc_out = ffi.new("char[?]", proc.CHUNK)

-- args, env: NUL-terminated strings; cwd may be nil. -> handle | nil, message
function proc.start(args, env, cwd, want_stdin)
  local h = C.cub_proc_start(args, #args, env, #env, cwd, want_stdin and 1 or 0, proc_err, 512)
  if h > 0 then return tonumber(h) end
  if h == -3 then return nil, ffi.string(proc_err) end
  return nil, err_name(tonumber(h))
end

function proc.pid(h) return C.cub_proc_pid(h) end
-- false when stdin is not open.
function proc.write(h, data) return C.cub_proc_write(h, data, #data) == 0 end
function proc.pending(h)
  local n = C.cub_proc_pending(h)
  return n >= 0 and tonumber(n) or 0
end
function proc.close_stdin(h) C.cub_proc_close_stdin(h) end
function proc.kill(h) C.cub_proc_kill(h) end

-- -> handle, kind, data  |  handle, EXIT, code, signal  |  handle, TERM, bytes  |  nil when nothing waits
function proc.next()
  if C.cub_proc_next(proc_event, proc_out, proc.CHUNK) ~= 1 then return nil end
  local h, kind = tonumber(proc_event.handle), proc_event.kind
  if kind == proc.EXIT then return h, kind, proc_event.code, proc_event.signal end
  if kind == proc.TERM then return h, kind, tonumber(proc_event.len) end
  return h, kind, ffi.string(proc_out, tonumber(proc_event.len))
end

function proc.now() return C.cub_proc_now() end
function proc.wait(timeout_ms) return C.cub_proc_wait(timeout_ms) == 1 end

---------------------------------------------------------------------------
-- Terminals (use through lua/terminal.lua)
---------------------------------------------------------------------------

-- CELLS, TEXT: what a view shows of its terminal. The others: term.news and term.string.
local term = { CELLS = 1, TEXT = 2, BELL = 1, TITLE = 2, NOTIFY = 4, CLIPBOARD = 8 }
M.term = term

local term_proc = ffi.new("int64_t[1]")
local term_info = ffi.new("CubTermInfo")
local term_text = ffi.new("CubTermText")
local term_string = ffi.new("const char*[1]")
local grid_cols, grid_rows = ffi.new("int[1]"), ffi.new("int[1]")

-- args, env, cwd as for proc.start. -> terminal, program | nil, message
function term.open(args, env, cwd, cols, rows, scrollback)
  local t = C.cub_term_open(args, #args, env, #env, cwd, cols, rows, scrollback, term_proc, proc_err, 512)
  if t > 0 then return tonumber(t), tonumber(term_proc[0]) end
  if t == -3 then return nil, ffi.string(proc_err) end
  return nil, err_name(tonumber(t))
end

function term.free(t) C.cub_term_free(t) end
function term.resize(t, cols, rows) check(C.cub_term_resize(t, cols, rows), "term.resize") end
function term.colors(t, fg, bg, cursor) check(C.cub_term_colors(t, fg, bg, cursor, nil), "term.colors") end
function term.info(t)
  check(C.cub_term_info(t, term_info), "term.info")
  local i = term_info
  return {
    total = tonumber(i.total), top = tonumber(i.top), cols = i.cols, rows = i.rows,
    alt = i.alt ~= 0, mouse = i.mouse ~= 0, alt_scroll = i.alt_scroll ~= 0, held = i.held ~= 0,
  }
end
function term.news(t) return check(C.cub_term_news(t), "term.news") end
function term.string(t, what)
  local n = tonumber(C.cub_term_string(t, what, term_string))
  return n > 0 and ffi.string(term_string[0], n) or ""
end
function term.busy(t) return C.cub_term_busy(t) == 1 end
-- Shows the rows from `row` on; the screen when it is negative.
function term.scroll(t, row) check(C.cub_term_scroll(t, row), "term.scroll") end
-- What to do to text that was right at the last call: drop the first `dropped` lines, keep the next
-- `kept`, and put `text` in the place of all others.
function term.text(t, all)
  check(C.cub_term_text(t, all and 1 or 0, term_text), "term.text")
  local d = term_text
  return {
    dropped = tonumber(d.dropped), kept = tonumber(d.kept), text = ffi.string(d.text, tonumber(d.len)),
    top = tonumber(d.top), cursor_row = tonumber(d.cursor_row), cursor_col = tonumber(d.cursor_col),
  }
end
function term.row_wrapped(t, row) return C.cub_term_row_wrapped(t, row) == 1 end
-- Shows text as if the program had written it.
function term.print(t, text) check(C.cub_term_print(t, text, #text), "term.print") end
-- A key that gives no text; false when terminals do not know it.
function term.key(t, name, mods) return C.cub_term_key(t, name, #name, mods) == 1 end
function term.type(t, text) check(C.cub_term_type(t, text, #text), "term.type") end
function term.paste(t, text) C.cub_term_paste(t, text, #text) end
-- action: 0 press, 1 release, 2 move; button: 1 left, 2 middle, 3 right, 4 and 5 the wheel.
function term.mouse(t, v, action, button, mods, x, y, pressed)
  check(C.cub_term_mouse(t, v, action, button, mods, x, y, pressed and 1 or 0), "term.mouse")
end
function term.focus(t, on) C.cub_term_focus(t, on and 1 or 0) end
function term.show(v, t, show) check(C.cub_view_set_term(v, t, show), "term.show") end
-- -> columns, rows that fit into the view
function term.grid(v)
  check(C.cub_view_grid(v, grid_cols, grid_rows), "term.grid")
  return grid_cols[0], grid_rows[0]
end

---------------------------------------------------------------------------
-- Pixels
---------------------------------------------------------------------------

local ui = {}
M.ui = ui

ui.default_config = {
  pad_x = 16, pad_y = 12,
  line_numbers = "relative",   -- "none" | "absolute" | "relative"
  cursor_style = "bar",        -- "bar" | "block"
  highlight_current_line = true,
  show_scrollbar = true,
  tab_width = 2,
  line_spacing = 0,            -- extra pixels per line
  gamma_correct = true,        -- blend glyphs in linear light
  colors = {
    bg = 0x1e1e24, fg = 0xf0f0f5, cursor = 0xebbe64, selection = 0x3e4a66,
    current_line_bg = 0x26262e, gutter_fg = 0x626476, gutter_active_fg = 0xdcd2b4,
    mode_line_bg = 0x2a2a34, mode_line_fg = 0xd7dae4, mode_line_border = 0x3a3c4a,
    echo_bg = 0x1e1e24, echo_fg = 0xb9bcc8, echo_error_fg = 0xe67878,
    scrollbar_fg = 0x4e5264, match_bg = 0x54482c,
  },
}

local LINE_NUMBERS = { none = 0, absolute = 1, relative = 2 }
local CURSOR_STYLE = { bar = 0, block = 1 }

-- Fonts and families (contract: src/api_types.c3).

-- -> font id, or nil, err. index: face within a collection.
function ui.font_load(path, index)
  local id = tonumber(C.cub_font_load(path, #path, index or 0))
  if id < 0 then return nil, err_name(id) end
  return id
end

function ui.font_free(id) check(C.cub_font_free(id), "ui.font_free") end

local family_out = ffi.new("CubFamily")
-- ids: { regular, bold, italic, bold_italic }; all but regular may be nil.
function ui.family_set(family, ids)
  family_out.regular = ids.regular
  family_out.bold = ids.bold or 0
  family_out.italic = ids.italic or 0
  family_out.bold_italic = ids.bold_italic or 0
  check(C.cub_family_set(family, family_out), "ui.family_set")
end

-- list: font files tried for glyphs the family lacks, or nil for fc-match candidates.
function ui.family_fallbacks(family, list)
  local paths, len = nil, 0
  if list then
    paths = table.concat(list, "\0")
    len = #paths
  end
  check(C.cub_family_set_fallbacks(family, paths, len), "ui.family_fallbacks")
end

function ui.set_font_size(px) check(C.cub_ui_set_font_size(px), "ui.set_font_size") end

-- Physical pixels per logical pixel (1 at 100%); pixel constants and font size given to
-- C3 are multiplied by it, and Lua-layout pixel constants use ui.scale_px.
function ui.display_scale() return C.cub_sys_display_scale() end
function ui.scale_px(px) return C.cub_scale_px(px, C.cub_sys_display_scale()) end
function ui.scale_coord(x) return C.cub_scale_coord(x, C.cub_sys_display_scale()) end

-- cfg: same shape as ui.default_config (missing fields use the defaults).
local cfg_out = ffi.new("CubUiConfig")
function ui.set_config(cfg)
  local d = ui.default_config
  local function get(k) if cfg[k] == nil then return d[k] end return cfg[k] end
  local colors = cfg.colors or {}
  cfg_out.pad_x = get("pad_x")
  cfg_out.pad_y = get("pad_y")
  cfg_out.line_numbers = assert(LINE_NUMBERS[get("line_numbers")], "line_numbers")
  cfg_out.cursor_style = assert(CURSOR_STYLE[get("cursor_style")], "cursor_style")
  cfg_out.highlight_current_line = get("highlight_current_line") and 1 or 0
  cfg_out.show_scrollbar = get("show_scrollbar") and 1 or 0
  cfg_out.tab_width = get("tab_width")
  cfg_out.line_spacing = get("line_spacing")
  cfg_out.gamma_correct = get("gamma_correct") and 1 or 0
  for name, value in pairs(d.colors) do
    -- match_bg is Lua-only: faces.lua builds the "match" face from it.
    if name ~= "match_bg" then cfg_out[name] = colors[name] or value end
  end
  check(C.cub_ui_set_config(cfg_out), "ui.set_config")
end

function ui.view_new(b) return check(C.cub_view_new(b), "ui.view_new") end

local state_out = ffi.new("CubViewState")
-- st: { buf, point, mark, mark_active, scroll_line, scroll_row_byte, scroll_y_px,
--       scroll_x, wrap, fill_column, show_whitespace, tab_width, family, wrap_column,
--       cursor_style ("bar" | "block" | nil: the config's) }
function ui.view_set(view, st)
  state_out.buf = st.buf
  state_out.point = st.point
  state_out.mark = st.mark or 0
  state_out.mark_active = st.mark_active and 1 or 0
  state_out.scroll_line = st.scroll_line or 0
  state_out.scroll_row_byte = st.scroll_row_byte or 0
  state_out.scroll_y_px = st.scroll_y_px or 0
  state_out.scroll_x = st.scroll_x or 0
  state_out.wrap = st.wrap and 1 or 0
  state_out.fill_column = st.fill_column or 0
  state_out.wrap_column = st.wrap_column or 0
  state_out.cursor_style = (CURSOR_STYLE[st.cursor_style or ""] or -1) + 1
  state_out.show_whitespace = st.show_whitespace or 0
  state_out.tab_width = st.tab_width or 0
  state_out.family = st.family or 0
  check(C.cub_view_set(view, state_out), "ui.view_set")
end

function ui.visible_lines(view) return check(C.cub_view_visible_lines(view), "ui.visible_lines") end
function ui.text_width(view) return check(C.cub_view_text_width(view), "ui.text_width") end
function ui.point_x(view) return check(C.cub_view_point_x(view), "ui.point_x") end
function ui.pos_at(view, x, y) return check(C.cub_view_pos_at(view, x, y), "ui.pos_at") end

local point_rect = ffi.new("CubPointRect")
-- -> left edge of the text at pos, top and height of its row, or nil when not on screen.
function ui.pos_rect(view, pos)
  if check(C.cub_view_pos_rect(view, pos, point_rect), "ui.pos_rect") == 0 then return nil end
  return point_rect.x, point_rect.y, point_rect.h
end

function ui.set_style(view, face_id, pad_x, pad_y)
  check(C.cub_view_set_style(view, face_id, pad_x, pad_y), "ui.set_style")
end

local scrollbar_out = ffi.new("int[6]")
-- -> x, width, track y, track height, thumb y, thumb height, or nil when the view draws
-- no scrollbar.
function ui.scrollbar(view)
  local o = scrollbar_out
  if check(C.cub_view_scrollbar(view, o), "ui.scrollbar") == 0 then return nil end
  return o[0], o[1], o[2], o[3], o[4], o[5]
end

function ui.echo(text, is_error)
  text = text or ""
  C.cub_ui_set_echo(text, #text, is_error and 1 or 0)
end

function ui.mode_line(left, right)
  C.cub_ui_set_mode_line(left, #left, right, #right)
end

function ui.redraw() C.cub_ui_redraw() end

-- 0.3 views, layout, faces and spans (contract: src/api_types.c3).

ui.VIEW = {
  SHOW_GUTTER = 1, SHOW_SCROLLBAR = 2, SHOW_MODE_LINE = 4, HIGHLIGHT_LINE = 8,
  ACTIVE = 16, DIVIDER_LEFT = 32, DIVIDER_TOP = 64, HIDE_CURSOR = 128, OPAQUE = 256,
}
ui.FACE = {
  HAS_FG = 1, HAS_BG = 2, HAS_UL_COLOR = 4, UNDERLINE = 8, WAVY = 16, INVERSE = 32, EXTEND = 64,
  BOLD = 128, ITALIC = 256, PILL = 512,
}
ui.FACE_MODE_LINE = 1
ui.FACE_MODE_LINE_INACTIVE = 2
ui.FACE_ESCAPE = 3
ui.FACE_FOLD = 4
ui.FACE_WHITESPACE = 5
ui.WS = { TABS = 1, TRAILING = 2, SPACES = 4 }
ui.FAMILY_DEFAULT = 1
ui.MAX_FAMILIES = 32
ui.MAX_FACES = 256
ui.MAX_SPAN_OVERLAP = 32
ui.REGION_PRIORITY = 100

function ui.view_free(view) check(C.cub_view_free(view), "ui.view_free") end

local metrics_out = ffi.new("CubUiMetrics")
-- -> { fb_w, fb_h, line_h, char_w, mode_h, echo_h }
function ui.metrics()
  check(C.cub_ui_metrics(metrics_out), "ui.metrics")
  local m = metrics_out
  return {
    fb_w = m.fb_w, fb_h = m.fb_h, line_h = m.line_h, char_w = m.char_w,
    mode_h = m.mode_h, echo_h = m.echo_h,
  }
end

local rect_out = ffi.new("CubViewRect")
-- r: { x, y, w, h, flags } (window pixels; flags from ui.VIEW)
function ui.set_rect(view, r)
  rect_out.x, rect_out.y, rect_out.w, rect_out.h = r.x, r.y, r.w, r.h
  rect_out.flags = r.flags or 0
  check(C.cub_view_set_rect(view, rect_out), "ui.set_rect")
end

function ui.view_mode_line(view, left, right)
  check(C.cub_view_set_mode_line(view, left, #left, right, #right), "ui.view_mode_line")
end

-- Empty text removes the prompt. face_id 0 draws it with the default fg.
function ui.set_prompt(view, text, face_id)
  check(C.cub_view_set_prompt(view, text, #text, face_id or 0), "ui.set_prompt")
end

-- ids: array of view ids, painted in order.
function ui.set_views(ids)
  local n = #ids
  local arr = ffi.new("int64_t[?]", math.max(n, 1))
  for i = 1, n do arr[i - 1] = ids[i] end
  check(C.cub_ui_set_views(arr, n), "ui.set_views")
end

local face_out = ffi.new("CubFace")
-- f: { fg, bg, ul_color, flags, family_id, scale } with raw ui.FACE flags (faces.lua builds these).
function ui.set_face(id, f)
  face_out.fg, face_out.bg, face_out.ul_color = f.fg or 0, f.bg or 0, f.ul_color or 0
  face_out.flags = f.flags or 0
  face_out.family_id = f.family_id or 0
  face_out.scale = f.scale or 0
  check(C.cub_ui_set_face(id, face_out), "ui.set_face")
end

-- spans: CubSpan[?] cdata (decor.lua keeps a reusable array), n: count.
function ui.set_spans(view, spans, n)
  check(C.cub_view_set_spans(view, spans, n), "ui.set_spans")
end

-- 0.4.6 visual row model, wrap, folds, narrowing.

-- folds: array of { start_line, end_line } tables (or nil/empty to clear).
function ui.set_folds(view, folds)
  local n = folds and #folds or 0
  if n == 0 then
    check(C.cub_view_set_folds(view, nil, 0), "ui.set_folds")
    return
  end
  local arr = ffi.new("CubFoldRange[?]", n)
  for i = 1, n do
    arr[i - 1].start_line = folds[i].start_line or folds[i][1]
    arr[i - 1].end_line = folds[i].end_line or folds[i][2]
  end
  check(C.cub_view_set_folds(view, arr, n), "ui.set_folds")
end

-- end_byte < 0 (or nil) clears narrowing.
function ui.set_narrow(view, start_byte, end_byte)
  if end_byte == nil then
    check(C.cub_view_set_narrow(view, 0, -1), "ui.set_narrow")
  else
    check(C.cub_view_set_narrow(view, start_byte, end_byte), "ui.set_narrow")
  end
end

local anchor_out = ffi.new("CubScrollAnchor")
local function unpack_anchor()
  return { line = tonumber(anchor_out.line), row_byte = tonumber(anchor_out.row_byte), y_px = anchor_out.y_px }
end

function ui.scroll_by_px(view, delta_px)
  check(C.cub_view_scroll_by_px(view, delta_px, anchor_out), "ui.scroll_by_px")
  return unpack_anchor()
end

function ui.scroll_by_rows(view, delta_rows)
  check(C.cub_view_scroll_by_rows(view, delta_rows, anchor_out), "ui.scroll_by_rows")
  return unpack_anchor()
end

function ui.ensure_visible(view, pos, margin_rows, conservative)
  check(C.cub_view_ensure_visible(view, pos, margin_rows or 0, conservative or 0, anchor_out), "ui.ensure_visible")
  return unpack_anchor()
end

function ui.recenter_anchor(view, pos, where)
  check(C.cub_view_recenter_anchor(view, pos, where or 0, anchor_out), "ui.recenter_anchor")
  return unpack_anchor()
end

local move_x_out = ffi.new("int[1]")
function ui.visual_move(view, pos, delta_rows, goal_x)
  local dst = check(C.cub_view_visual_move(view, pos, delta_rows, goal_x or -1, move_x_out), "ui.visual_move")
  return dst, move_x_out[0]
end

local bounds_out = ffi.new("int64_t[2]")
function ui.visual_line_bounds(view, pos)
  check(C.cub_view_visual_line_bounds(view, pos, bounds_out, bounds_out + 1), "ui.visual_line_bounds")
  return tonumber(bounds_out[0]), tonumber(bounds_out[1])
end

local vis_range_out = ffi.new("CubVisibleRange")
function ui.visible_range(view)
  check(C.cub_view_visible_range(view, vis_range_out), "ui.visible_range")
  return {
    first_line = tonumber(vis_range_out.first_line),
    last_line = tonumber(vis_range_out.last_line),
    first_byte = tonumber(vis_range_out.first_byte),
    last_byte = tonumber(vis_range_out.last_byte),
    row_count = vis_range_out.row_count,
  }
end

-- spans: CubSpan[?] cdata of the faces that move geometry (scale > 0), whole
-- buffer; n: count. C3 invalidates the row cache on every push.
function ui.set_layout_spans(view, spans, n)
  check(C.cub_view_set_layout_spans(view, spans, n), "ui.set_layout_spans")
end

-- Kinds of CubInline: before the character at pos, after the last one of pos's line, or the
-- len bytes from pos not shown, or the picture `face` below pos's line.
ui.INLINE_AT, ui.INLINE_END, ui.INLINE_HIDE, ui.INLINE_IMAGE, ui.INLINE_HANG = 0, 1, 2, 3, 4

local image_w, image_h = ffi.new("int[1]"), ffi.new("int[1]")

-- Starts loading a picture shrunk to fit; a handle, or nil when it cannot.
function ui.image_load(path, max_w, max_h)
  local id = tonumber(C.cub_image_load(path, #path, max_w, max_h))
  return id > 0 and id or nil
end

-- width, height when it is loaded; nil while it is not; false when it cannot be shown.
function ui.image_size(id)
  local rc = tonumber(C.cub_image_info(id, image_w, image_h))
  if rc == 0 then return nil end
  if rc < 0 then return false end
  return image_w[0], image_h[0]
end

function ui.image_free(id) C.cub_image_free(id) end

-- items: CubInline[?] cdata sorted by pos, n: count. Core copies the texts.
function ui.set_inline(view, items, n)
  check(C.cub_view_set_inline(view, items, n), "ui.set_inline")
end

-- marks: CubLineMark[?] cdata sorted by line, n: count. Core copies them.
function ui.set_marks(view, marks, n)
  check(C.cub_view_set_marks(view, marks, n), "ui.set_marks")
end

-- Rows a page move takes from the view's current point, in `dir` (-1 or 1),
-- whose cumulative height fits the viewport's text area.
function ui.page_rows(view, dir)
  return check(C.cub_view_page_rows(view, dir), "ui.page_rows")
end

-- Tree-sitter engine wrappers (0.5.0).
local ts = {}
M.ts = ts

function ts.attach(buf, lang)
  local rc = C.cub_ts_attach(buf, lang, #lang)
  if rc == 0 then return true end
  return nil, ERR[rc] or ("error " .. tostring(rc))
end

function ts.detach(buf)
  return check(C.cub_ts_detach(buf), "ts.detach")
end

function ts.set_extra_path(path)
  path = path or ""
  return check(C.cub_ts_set_extra_path(path, #path), "ts.set_extra_path")
end

function ts.set_max_bytes(n)
  C.cub_ts_set_max_bytes(n or 0)
end

function ts.set_budget_us(slice_us, total_us)
  C.cub_ts_set_budget_us(slice_us or 0, total_us or 0)
end

function ts.set_face_id(name, face_id)
  return check(C.cub_ts_set_face_id(name, #name, face_id or 0), "ts.set_face_id")
end

function ts.has_pending()
  return C.cub_ts_has_pending() ~= 0
end

function ts.step(budget_us)
  return C.cub_ts_step(budget_us or 0) ~= 0
end

function ts.parse_now(buf)
  local rc = C.cub_ts_parse_now(buf)
  if rc == 0 then return true end
  return nil, ERR[rc] or ("error " .. tostring(rc))
end

function ts.retry(buf)
  return check(C.cub_ts_retry(buf), "ts.retry")
end

function ts.needs_retry(buf)
  return C.cub_ts_needs_retry(buf) ~= 0
end

local ts_cap = 256
local ts_buf = ffi.new("char[?]", ts_cap)

local function ts_get_string(fn, arg1, arg2)
  local n = tonumber(arg2 ~= nil and fn(arg1, arg2, ts_buf, ts_cap) or fn(arg1, ts_buf, ts_cap))
  if n <= 0 then return "" end
  if n > ts_cap then
    ts_cap = n
    ts_buf = ffi.new("char[?]", ts_cap)
    n = tonumber(arg2 ~= nil and fn(arg1, arg2, ts_buf, ts_cap) or fn(arg1, ts_buf, ts_cap))
    if n <= 0 then return "" end
  end
  return ffi.string(ts_buf, n)
end

function ts.take_message(buf)
  return ts_get_string(C.cub_ts_take_message, buf or 0)
end

function ts.sexp(buf)
  return ts_get_string(C.cub_ts_sexp, buf)
end

function ts.verify_fresh(buf)
  return C.cub_ts_verify_fresh(buf) == 1
end

function ts.grammar_status(lang)
  return ts_get_string(C.cub_ts_grammar_status, lang, #lang)
end

function ts.status_info(buf)
  return ts_get_string(C.cub_ts_status_info, buf)
end

function ts.node_info(buf, pos)
  return ts_get_string(C.cub_ts_node_info, buf, pos)
end

local ts_pos_out = ffi.new("int64_t[2]")
function ts.node_motion(buf, pos, kind)
  local rc = C.cub_ts_node_motion(buf, pos, kind, ts_pos_out)
  if rc == 1 then return tonumber(ts_pos_out[0]), 1 end
  return nil, rc
end

function ts.node_expand(buf, start, finish)
  local rc = C.cub_ts_node_expand(buf, start, finish, ts_pos_out, ts_pos_out + 1)
  if rc == 1 then return tonumber(ts_pos_out[0]), tonumber(ts_pos_out[1]) end
  return nil
end

function ts.fold_ranges(buf, max_count)
  local cap = max_count or 1024
  local starts = ffi.new("int64_t[?]", cap)
  local ends = ffi.new("int64_t[?]", cap)
  local total = C.cub_ts_fold_ranges(buf, starts, ends, cap)
  if total <= 0 then return {} end
  if total > cap then
    cap = total
    starts = ffi.new("int64_t[?]", cap)
    ends = ffi.new("int64_t[?]", cap)
    total = C.cub_ts_fold_ranges(buf, starts, ends, cap)
    if total <= 0 then return {} end
  end
  local out = {}
  for i = 0, total - 1 do
    out[i + 1] = { tonumber(starts[i]), tonumber(ends[i]) }
  end
  return out
end

return M
