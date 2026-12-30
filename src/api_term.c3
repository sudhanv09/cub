module cub;
import std::collections::list;
import std, libc;

// Terminals: a program on a pseudo-terminal (api_proc.c3) and libghostty-vt (ghostty_c.c3), which
// makes a grid of cells out of its output. ABI for lua/terminal.lua; only the main thread is here.
//
// Output goes from the reader thread's ring straight into the terminal (cub_proc_next); Lua only
// hears that there was some. A view shows a terminal in one of two ways (cub_view_set_term):
//   TERM_CELLS  the grid itself, with the program's cursor (INSERT)
//   TERM_TEXT   the view's buffer, which Lua keeps equal to the scrollback and the screen with
//               cub_term_text; the colors come from here (NORMAL)
//
// The library calls back in the middle of a write and must not be written to then: the callbacks
// only note what happened and collect what is for the program (Term.reply).

const int MAX_TERMS = 64;
const double TERM_FRAME_MS = 16.0;   // between two redraws because of output
const double TERM_HOLD_MS = 1000.0;  // a program that does not finish its frame freezes no longer than this

// A view of a terminal has no line numbers and no current line, in both of its ways.
const uint TERM_HIDDEN_PARTS = CUB_VIEW_SHOW_GUTTER | CUB_VIEW_HIGHLIGHT_LINE;

const int TERM_CELLS = 1;
const int TERM_TEXT  = 2;

// cub_term_news
const uint TERM_BELL      = 1;
const uint TERM_TITLE     = 2;
const uint TERM_NOTIFY    = 4; // the program has something to tell the user
const uint TERM_CLIPBOARD = 8; // text for the clipboard

// Looks of cells are CUB_FACE_* bits, and this one.
const uint TERM_STRIKE = 1u << 31;

// A cell with its final colors, 0xRRGGBB.
struct TermCell
{
  uint cp;      // 0: blank
  uint[3] more; // characters joined to it; 0 when unused
  uint fg;
  uint bg;
  uint ul;
  uint flags;
  int wide;     // cells it takes; 0: the right half of a wide one
}

// A run of cells that does not look like plain text; bytes from the row's start.
struct TermSpan
{
  int start;
  int end;
  uint fg;
  uint bg;
  uint ul;
  uint flags;
}

struct TermRow
{
  int len;      // bytes, without a newline
  int spans;    // index of its first span
  bool wrapped; // goes on in the next row
}

struct Term
{
  GhosttyTerminal vt;
  // Of what is drawn, and for read_text. Only one: an update takes the changes from the terminal,
  // and another state would not see them.
  GhosttyRenderState shown;
  GhosttyRowIterator iter;
  GhosttyRowCells cells;
  GhosttyKeyEncoder keys;
  GhosttyKeyEvent key;
  GhosttyMouseEncoder mouse;
  GhosttyMouseEvent pointer;
  long proc;       // 0 once it has ended
  int cell_w;
  int cell_h;
  uint news;
  double held_at;  // > 0: in the middle of a frame since then, the last one stays on screen
  DString reply;
  DString note;
  DString clip;

  TermCell[] grid; // cols * rows, by rows
  int cols;
  int rows;
  int cursor_x;    // -1: not on screen
  int cursor_y;
  CInt cursor_style;
  uint fg;
  uint bg;
  uint cursor;

  // text(): the rows as they were read last, for the colors, and what was read of them.
  TermCell[] line;
  List{TermRow} text_rows;
  List{TermSpan} text_spans;
  DString text;
  GhosttyTrackedGridRef mark; // the first row of the screen at that time
  long mark_row;
  GhosttyTrackedGridRef last; // the cursor's row then, for when even `mark` has left the top
  long last_row;
  bool mark_alt;
  int mark_cols;
  bool restart;               // nothing of it is right any more
}

struct CubTermInfo
{
  long total;       // rows with the scrollback
  long top;         // the first one shown
  int cols;
  int rows;
  int alt;          // the alternate screen: a full-screen program
  int mouse;        // the program takes the mouse
  int alt_scroll;   // there the wheel is arrow keys
  int held;
}

struct CubTermText
{
  long dropped;     // rows that left the top since the last call
  long kept;        // after that, rows that are still right; `text` replaces all below them
  char* text;       // valid until the next call
  long len;
  long top;         // the first row on screen
  long cursor_row;
  long cursor_col;  // bytes into the row
}

Term*[MAX_TERMS] g_terms;
uint[MAX_TERMS] g_term_gens;

// Faces of the terminal text being drawn; ids from MAX_FACES on (face_get).
List{Face} g_term_faces;

fn Term* term_get(long id)
{
  long slot = handle_slot(&g_term_gens, id);
  return slot < 0 ? null : g_terms[(sz)slot];
}

fn uint rgb_uint(GhosttyColorRgb c) @inline => ((uint)c.r << 16) | ((uint)c.g << 8) | (uint)c.b;
fn GhosttyColorRgb ghostty_rgb(uint c) @inline => { (char)(c >> 16), (char)(c >> 8), (char)c };
fn String ghostty_text(GhosttyString s) @inline => s.len == 0 ? "" : (String)s.ptr[:(sz)s.len];
fn GhosttyString to_ghostty(String s) @inline => { s.ptr, (usz)s.len };

// ---------------------------------------------------------------------------
// Callbacks
// ---------------------------------------------------------------------------

fn void term_on_write(GhosttyTerminal vt, void* data, char* bytes, usz len)
{
  ((Term*)data).reply.append_bytes(bytes[:(sz)len]);
}

fn void term_on_bell(GhosttyTerminal vt, void* data)
{
  ((Term*)data).news |= TERM_BELL;
}

fn void term_on_title(GhosttyTerminal vt, void* data)
{
  ((Term*)data).news |= TERM_TITLE;
}

fn void Term.take_note(&self, GhosttyString who, GhosttyString what)
{
  self.note.clear();
  self.note.append_string(ghostty_text(who));
  if (who.len > 0 && what.len > 0) self.note.append_string(": ");
  self.note.append_string(ghostty_text(what));
  self.news |= TERM_NOTIFY;
}

fn void term_on_notification(GhosttyTerminal vt, void* data, GhosttyTerminalDesktopNotification* n)
{
  ((Term*)data).take_note(n.title, n.body);
}

fn void term_on_status(GhosttyTerminal vt, void* data, GhosttyTerminalProgramStatus* s)
{
  switch (s.state)
  {
    case GHOSTTY_PROGRAM_STATUS_STATE_BLOCKED:
    case GHOSTTY_PROGRAM_STATUS_STATE_DONE:
    case GHOSTTY_PROGRAM_STATUS_STATE_ERROR:
      ((Term*)data).take_note(s.app, s.message.len > 0 ? s.message : s.title);
  }
}

fn void term_on_clipboard(GhosttyTerminal vt, void* data, GhosttyClipboardWrite* write)
{
  Term* t = data;
  GhosttyClipboardWriteReply reply = { .size = GhosttyClipboardWriteReply::size, .result = GHOSTTY_CLIPBOARD_WRITE_RESULT_UNSUPPORTED };
  foreach (&content : write.contents[:(sz)write.contents_len])
  {
    if (!ghostty_text(content.mime).starts_with("text/plain")) continue;
    t.clip.clear();
    t.clip.append_string(ghostty_text(content.data));
    t.news |= TERM_CLIPBOARD;
    reply.result = GHOSTTY_CLIPBOARD_WRITE_RESULT_SUCCESS;
    break;
  }
  write.reply(write, &reply);
}

fn void term_on_hold(GhosttyTerminal vt, void* data, bool held)
{
  Term* t = data;
  if (held) ghostty_render_state_update(t.shown, vt);
  t.held_at = held ? proc_now() : 0.0;
}

fn bool term_on_size(GhosttyTerminal vt, void* data, GhosttySizeReportSize* out)
{
  Term* t = data;
  ghostty_terminal_get(vt, GHOSTTY_TERMINAL_DATA_COLS, &out.columns);
  ghostty_terminal_get(vt, GHOSTTY_TERMINAL_DATA_ROWS, &out.rows);
  out.cell_width = (uint)t.cell_w;
  out.cell_height = (uint)t.cell_h;
  return true;
}

fn GhosttyString term_on_version(GhosttyTerminal vt, void* data) => to_ghostty("cub");

// ---------------------------------------------------------------------------
// Life
// ---------------------------------------------------------------------------

fn void Term.free(&self)
{
  ghostty_tracked_grid_ref_free(self.mark);
  ghostty_tracked_grid_ref_free(self.last);
  ghostty_mouse_event_free(self.pointer);
  ghostty_mouse_encoder_free(self.mouse);
  ghostty_key_event_free(self.key);
  ghostty_key_encoder_free(self.keys);
  ghostty_render_state_row_cells_free(self.cells);
  ghostty_render_state_row_iterator_free(self.iter);
  ghostty_render_state_free(self.shown);
  ghostty_terminal_free(self.vt);
  if (self.grid.len > 0) free(self.grid);
  if (self.line.len > 0) free(self.line);
  self.reply.free();
  self.note.free();
  self.clip.free();
  self.text.free();
  self.text_rows.free();
  self.text_spans.free();
  free(self);
}

fn Term* term_create(int cols, int rows, int cell_w, int cell_h, long scrollback)
{
  Term* t = mem::new(Term);
  t.reply.init(mem);
  t.note.init(mem);
  t.clip.init(mem);
  t.text.init(mem);
  t.text_rows.init(mem);
  t.text_spans.init(mem);
  t.restart = true;
  t.cell_w = cell_w;
  t.cell_h = cell_h;
  if (ghostty_terminal_new(null, &t.vt, (ushort)cols, (ushort)rows) != GHOSTTY_SUCCESS
    || ghostty_render_state_new(null, &t.shown) != GHOSTTY_SUCCESS
    || ghostty_render_state_row_iterator_new(null, &t.iter) != GHOSTTY_SUCCESS
    || ghostty_render_state_row_cells_new(null, &t.cells) != GHOSTTY_SUCCESS
    || ghostty_key_encoder_new(null, &t.keys) != GHOSTTY_SUCCESS
    || ghostty_key_event_new(null, &t.key) != GHOSTTY_SUCCESS
    || ghostty_mouse_encoder_new(null, &t.mouse) != GHOSTTY_SUCCESS
    || ghostty_mouse_event_new(null, &t.pointer) != GHOSTTY_SUCCESS)
  {
    t.free();
    return null;
  }
  usz lines = (usz)scrollback;
  usz bytes = usz::max;
  GhosttyString name = to_ghostty("xterm-256color");
  ghostty_terminal_set(t.vt, GHOSTTY_TERMINAL_OPT_USERDATA, t);
  ghostty_terminal_set(t.vt, GHOSTTY_TERMINAL_OPT_WRITE_PTY, (void*)&term_on_write);
  ghostty_terminal_set(t.vt, GHOSTTY_TERMINAL_OPT_BELL, (void*)&term_on_bell);
  ghostty_terminal_set(t.vt, GHOSTTY_TERMINAL_OPT_TITLE_CHANGED, (void*)&term_on_title);
  ghostty_terminal_set(t.vt, GHOSTTY_TERMINAL_OPT_DESKTOP_NOTIFICATION, (void*)&term_on_notification);
  ghostty_terminal_set(t.vt, GHOSTTY_TERMINAL_OPT_PROGRAM_STATUS, (void*)&term_on_status);
  ghostty_terminal_set(t.vt, GHOSTTY_TERMINAL_OPT_CLIPBOARD_WRITE, (void*)&term_on_clipboard);
  ghostty_terminal_set(t.vt, GHOSTTY_TERMINAL_OPT_RENDER_HOLD, (void*)&term_on_hold);
  ghostty_terminal_set(t.vt, GHOSTTY_TERMINAL_OPT_SIZE, (void*)&term_on_size);
  ghostty_terminal_set(t.vt, GHOSTTY_TERMINAL_OPT_XTVERSION, (void*)&term_on_version);
  ghostty_terminal_set(t.vt, GHOSTTY_TERMINAL_OPT_TERMINFO_NAME, &name);
  ghostty_terminal_set(t.vt, GHOSTTY_TERMINAL_OPT_SCROLLBACK_MAX_BYTES, &bytes);
  ghostty_terminal_set(t.vt, GHOSTTY_TERMINAL_OPT_SCROLLBACK_MAX_LINES, &lines);
  ghostty_terminal_resize(t.vt, (ushort)cols, (ushort)rows, (uint)cell_w, (uint)cell_h);
  return t;
}

// Gives the program what the terminal has for it.
fn void Term.flush(&self)
{
  if (self.reply.len() == 0) return;
  String bytes = self.reply.str_view();
  if (self.proc != 0) (void)cub_proc_write(self.proc, bytes.ptr, bytes.len);
  self.reply.clear();
}

// Output of the program (cub_proc_next).
fn void Term.feed(&self, char[] bytes)
{
  ghostty_terminal_vt_write(self.vt, bytes.ptr, (usz)bytes.len);
  self.flush();
}

fn bool Term.mode(&self, ushort mode)
{
  GhosttyTerminalModeConfig config = { .mode = mode };
  return ghostty_terminal_get(self.vt, GHOSTTY_TERMINAL_DATA_MODE, &config) == GHOSTTY_SUCCESS && config.value;
}

fn bool Term.on_alt_screen(&self)
{
  CInt screen = 0;
  ghostty_terminal_get(self.vt, GHOSTTY_TERMINAL_DATA_ACTIVE_SCREEN, &screen);
  return screen == GHOSTTY_TERMINAL_SCREEN_ALTERNATE;
}

fn GhosttyTerminalScrollbar Term.scrollbar(&self)
{
  GhosttyTerminalScrollbar bar;
  ghostty_terminal_get(self.vt, GHOSTTY_TERMINAL_DATA_SCROLLBAR, &bar);
  return bar;
}

// Shows the rows from `row` on; the screen when row < 0.
fn void Term.scroll_to(&self, long row)
{
  GhosttyTerminalScrollViewport to = { .tag = GHOSTTY_TERMINAL_SCROLL_VIEWPORT_BOTTOM };
  if (row >= 0)
  {
    to.tag = GHOSTTY_TERMINAL_SCROLL_VIEWPORT_ROW;
    to.value.row = (usz)row;
  }
  ghostty_terminal_scroll_viewport(self.vt, to);
}

// ---------------------------------------------------------------------------
// Cells
// ---------------------------------------------------------------------------

fn uint halfway(uint a, uint b) @inline => ((a & 0xfefefe) >> 1) + ((b & 0xfefefe) >> 1);

// Fills `out` with the row the iterator is at.
fn void Term.read_row(&self, TermCell[] out, GhosttyRenderStateColors* colors)
{
  uint plain_fg = rgb_uint(colors.foreground);
  uint plain_bg = rgb_uint(colors.background);
  foreach (&cell : out) *cell = { .fg = plain_fg, .bg = plain_bg, .ul = plain_fg, .wide = 1 };
  if (ghostty_render_state_row_get(self.iter, GHOSTTY_RENDER_STATE_ROW_DATA_CELLS, &self.cells) != GHOSTTY_SUCCESS) return;
  for (sz x = 0; x < out.len && ghostty_render_state_row_cells_next(self.cells); x++)
  {
    TermCell* cell = &out[x];
    ulong raw;
    CInt wide;
    uint[4] text;
    GhosttyCodepointBuffer cps = { .ptr = &text, .cap = text.len };
    ghostty_render_state_row_cells_get(self.cells, GHOSTTY_RENDER_STATE_ROW_CELLS_DATA_RAW, &raw);
    ghostty_cell_get(raw, GHOSTTY_CELL_DATA_WIDE, &wide);
    ghostty_render_state_row_cells_get(self.cells, GHOSTTY_RENDER_STATE_ROW_CELLS_DATA_GRAPHEMES_BUF, &cps);
    cell.cp = text[0];
    cell.more = text[1..3];
    cell.wide = wide == GHOSTTY_CELL_WIDE_WIDE ? 2 : (wide == GHOSTTY_CELL_WIDE_SPACER_TAIL ? 0 : 1);

    GhosttyColorRgb color;
    bool own_bg = ghostty_render_state_row_cells_get(self.cells, GHOSTTY_RENDER_STATE_ROW_CELLS_DATA_BG_COLOR, &color) == GHOSTTY_SUCCESS;
    if (own_bg) cell.bg = rgb_uint(color);
    bool styled;
    ghostty_render_state_row_cells_get(self.cells, GHOSTTY_RENDER_STATE_ROW_CELLS_DATA_HAS_STYLING, &styled);
    if (styled)
    {
      GhosttyStyle style;
      ghostty_render_state_row_cells_get(self.cells, GHOSTTY_RENDER_STATE_ROW_CELLS_DATA_STYLE, &style);
      if (ghostty_render_state_row_cells_get(self.cells, GHOSTTY_RENDER_STATE_ROW_CELLS_DATA_FG_COLOR, &color) == GHOSTTY_SUCCESS)
      {
        cell.fg = rgb_uint(color);
      }
      if ((style.flags & GHOSTTY_STYLE_FLAG_INVERSE) != 0)
      {
        uint swap = cell.fg;
        cell.fg = cell.bg;
        cell.bg = swap;
        own_bg = true;
      }
      if ((style.flags & GHOSTTY_STYLE_FLAG_FAINT) != 0) cell.fg = halfway(cell.fg, cell.bg);
      if ((style.flags & GHOSTTY_STYLE_FLAG_INVISIBLE) != 0) cell.fg = cell.bg;
      if ((style.flags & GHOSTTY_STYLE_FLAG_BOLD) != 0) cell.flags |= CUB_FACE_BOLD;
      if ((style.flags & GHOSTTY_STYLE_FLAG_ITALIC) != 0) cell.flags |= CUB_FACE_ITALIC;
      if ((style.flags & GHOSTTY_STYLE_FLAG_STRIKETHROUGH) != 0) cell.flags |= TERM_STRIKE;
      ushort underline = (style.flags & GHOSTTY_STYLE_UNDERLINE_MASK) >> GHOSTTY_STYLE_UNDERLINE_SHIFT;
      if (underline != 0) cell.flags |= underline == GHOSTTY_SGR_UNDERLINE_CURLY ? CUB_FACE_WAVY : CUB_FACE_UNDERLINE;
      switch (style.underline_color.tag)
      {
        case GHOSTTY_STYLE_COLOR_RGB: cell.ul = rgb_uint(style.underline_color.value.rgb);
        case GHOSTTY_STYLE_COLOR_PALETTE: cell.ul = rgb_uint(colors.palette[style.underline_color.value.palette]);
        default: cell.ul = cell.fg;
      }
    }
    if (own_bg) cell.flags |= CUB_FACE_HAS_BG;
  }
}

// Brings the grid, the cursor and the colors up to what is to be drawn.
fn void Term.update(&self)
{
  if (self.held_at > 0.0 && proc_now() - self.held_at > TERM_HOLD_MS)
  {
    GhosttyTerminalModeConfig off = { .mode = GHOSTTY_MODE_SYNCHRONIZED_OUTPUT };
    ghostty_terminal_set(self.vt, GHOSTTY_TERMINAL_OPT_MODE, &off);
    self.held_at = 0.0;
  }
  if (self.held_at == 0.0) ghostty_render_state_update(self.shown, self.vt);

  ushort cols, rows;
  CInt dirty;
  GhosttyRenderStateColors colors = { .size = GhosttyRenderStateColors::size };
  GhosttyRenderStateCursor cursor = { .size = GhosttyRenderStateCursor::size };
  ghostty_render_state_get(self.shown, GHOSTTY_RENDER_STATE_DATA_COLS, &cols);
  ghostty_render_state_get(self.shown, GHOSTTY_RENDER_STATE_DATA_ROWS, &rows);
  ghostty_render_state_get(self.shown, GHOSTTY_RENDER_STATE_DATA_DIRTY, &dirty);
  ghostty_render_state_get(self.shown, GHOSTTY_RENDER_STATE_DATA_COLORS, &colors);
  ghostty_render_state_get(self.shown, GHOSTTY_RENDER_STATE_DATA_CURSOR, &cursor);
  if ((int)cols != self.cols || (int)rows != self.rows)
  {
    if (self.grid.len > 0) free(self.grid);
    self.grid = mem::new_array(TermCell, (sz)cols * (sz)rows);
    self.cols = cols;
    self.rows = rows;
    dirty = GHOSTTY_RENDER_STATE_DIRTY_FULL;
    ghostty_render_state_set(self.shown, GHOSTTY_RENDER_STATE_OPT_DIRTY, &dirty);
  }
  if (dirty != GHOSTTY_RENDER_STATE_DIRTY_FALSE)
  {
    ghostty_render_state_get(self.shown, GHOSTTY_RENDER_STATE_DATA_ROW_ITERATOR, &self.iter);
    ushort y;
    while (ghostty_render_state_row_iterator_next_dirty(self.iter, &y))
    {
      if (y < rows) self.read_row(self.grid[(sz)y * (sz)cols : (sz)cols], &colors);
    }
    ghostty_render_state_clean(self.shown);
  }
  self.fg = rgb_uint(colors.foreground);
  self.bg = rgb_uint(colors.background);
  self.cursor = colors.cursor_has_value ? rgb_uint(colors.cursor) : self.fg;
  self.cursor_style = cursor.visual_style;
  bool on = cursor.visible && cursor.viewport_has_value;
  self.cursor_x = on ? (int)cursor.viewport_x - (cursor.wide_tail && cursor.viewport_x > 0 ? 1 : 0) : -1;
  self.cursor_y = on ? (int)cursor.viewport_y : -1;
}

// Draws the grid where the view's text would be: cell for character in the same places.
fn void Renderer.draw_term(&self, Term* t, UiConfig* cfg, UiLayout* layout)
{
  t.update();
  int cell_w = self.advance('0');
  int row_h = self.line_h;
  Clip clip = layout.clip_text;
  uint view_bg = ((uint)cfg.bg[0] << 16) | ((uint)cfg.bg[1] << 8) | (uint)cfg.bg[2];
  if (t.bg != view_bg) self.draw_rect(layout.x0, layout.y0, layout.x1 - layout.x0, layout.text_y1 - layout.y0, rgb_of(t.bg), layout.clip_view);

  RunFont[4] fonts;
  for (int i = 0; i < 4; i++)
  {
    fonts[i] = self.run_font(CUB_FAMILY_DEFAULT, ((i & 1) != 0 ? FONT_BOLD : 0) | ((i & 2) != 0 ? FONT_ITALIC : 0), 1.0f);
  }
  bool glyphs = self.use_font();
  bool cursor_on = layout.active && (layout.flags & CUB_VIEW_HIDE_CURSOR) == 0;

  for (int y = 0; y < t.rows; y++)
  {
    int y_top = layout.text_y + y * row_h;
    if (y_top >= clip.y1) break;
    int baseline = y_top + self.ascent_px;
    TermCell[] row = t.grid[(sz)y * (sz)t.cols : (sz)t.cols];

    // The backgrounds first: a glyph may reach into the cell beside it.
    for (int x = 0; x < t.cols;)
    {
      TermCell* cell = &row[x];
      int from = x++;
      if ((cell.flags & CUB_FACE_HAS_BG) == 0) continue;
      while (x < t.cols && (row[x].flags & CUB_FACE_HAS_BG) != 0 && row[x].bg == cell.bg) x++;
      self.draw_rect(layout.text_x + from * cell_w, y_top, (x - from) * cell_w, row_h, rgb_of(cell.bg), clip);
    }

    for (int x = 0; x < t.cols; x++)
    {
      TermCell* cell = &row[x];
      if (cell.wide == 0) continue;
      int left = layout.text_x + x * cell_w;
      int w = cell.wide * cell_w;
      char[3] fg = rgb_of(cell.fg);
      bool at_cursor = cursor_on && y == t.cursor_y && x == t.cursor_x;
      if (at_cursor)
      {
        UiConfig cursor = *cfg;
        cursor.cursor = rgb_of(t.cursor);
        cursor.cursor_style = t.cursor_style == GHOSTTY_CURSOR_STYLE_BAR ? CursorStyle.BAR : CursorStyle.BLOCK;
        if (t.cursor_style == GHOSTTY_CURSOR_STYLE_UNDERLINE && !self.unfocused)
        {
          int h = scale_px(2, g_display_scale);
          self.draw_rect(left, y_top + row_h - h, w, h, cursor.cursor, clip);
        }
        else
        {
          self.draw_cursor(left, y_top, w, &cursor, layout, row_h, baseline, cell_w, self.ascent_px);
          if (cursor.cursor_style == BLOCK && !self.unfocused) fg = rgb_of(cell.bg);
        }
      }
      if ((cell.flags & (CUB_FACE_UNDERLINE | CUB_FACE_WAVY)) != 0)
      {
        self.draw_underline((cell.flags & CUB_FACE_WAVY) != 0 ? UlStyle.WAVY : UlStyle.LINE, left, w, y_top, rgb_of(cell.ul), layout, row_h, baseline);
      }
      if ((cell.flags & TERM_STRIKE) != 0) self.draw_strike(left, w, baseline, fg, clip);
      if (glyphs && cell.cp > ' ')
      {
        RunFont* run = &fonts[((cell.flags & CUB_FACE_BOLD) != 0 ? 1 : 0) | ((cell.flags & CUB_FACE_ITALIC) != 0 ? 2 : 0)];
        self.blit_glyph_run((CInt)cell.cp, left, baseline, fg, clip, run);
        self.stretch_box(cell.cp, left, baseline, y_top, row_h, fg, clip, run);
        foreach (cp : cell.more)
        {
          if (cp == 0) break;
          self.draw_cluster_piece(cp, gb_props(cp), 0, left, left, w, baseline, fg, clip, run);
        }
      }
    }
  }

  GhosttyTerminalScrollbar bar = t.scrollbar();
  if (layout.scrollbar_w > 0 && bar.total > bar.len)
  {
    int h = (int)((ulong)layout.viewport_h * bar.len / bar.total);
    int least = scale_px(16, g_display_scale);
    if (h < least) h = least;
    int y = layout.y0 + (int)((ulong)(layout.viewport_h - h) * bar.offset / (bar.total - bar.len));
    self.draw_rect(layout.scrollbar_x, y, layout.scrollbar_w, h, cfg.scrollbar_fg, layout.clip_scrollbar);
  }
}

// ---------------------------------------------------------------------------
// Text
// ---------------------------------------------------------------------------

fn bool TermSpan.like(&self, TermCell* c) @inline => self.fg == c.fg && self.bg == c.bg && self.ul == c.ul && self.flags == c.flags;

// Adds `line` as one row. `cursor`: the cell the cursor is in, or -1; the bytes before it go to
// cursor_col.
fn void Term.add_text_row(&self, bool wrapped, uint plain_fg, int cursor, long* cursor_col)
{
  sz start = self.text.len();
  int end = (int)self.line.len;
  // Blanks at the end are not text, unless they are colored or the row goes on.
  while (!wrapped && end > 0)
  {
    TermCell* c = &self.line[end - 1];
    if (c.cp != 0 || c.wide != 1 || (c.flags & CUB_FACE_HAS_BG) != 0) break;
    end--;
  }
  if (cursor > end) end = cursor;
  TermRow row = { .spans = (int)self.text_spans.len(), .wrapped = wrapped };
  TermSpan span = { .start = -1 };
  for (int x = 0; x < end; x++)
  {
    TermCell* c = &self.line[x];
    int at = (int)(self.text.len() - start);
    if (x == cursor) *cursor_col = at;
    if (c.wide == 0) continue;
    if (span.start >= 0 && !span.like(c))
    {
      span.end = at;
      self.text_spans.push(span);
      span.start = -1;
    }
    if (span.start < 0 && (c.flags != 0 || c.fg != plain_fg))
    {
      span = { .start = at, .fg = c.fg, .bg = c.bg, .ul = c.ul, .flags = c.flags };
    }
    self.text.append_char32((Char32)(c.cp != 0 ? c.cp : ' '));
    foreach (cp : c.more)
    {
      if (cp == 0) break;
      self.text.append_char32((Char32)cp);
    }
  }
  row.len = (int)(self.text.len() - start);
  if (cursor >= end) *cursor_col = row.len;
  if (span.start >= 0)
  {
    span.end = row.len;
    self.text_spans.push(span);
  }
  self.text_rows.push(row);
  self.text.append_char('\n');
}

// Forgets the first `drop` rows, then all but the next `keep`.
fn void Term.cut_text(&self, sz drop, sz keep)
{
  TermRow[] rows = self.text_rows.array_view();
  sz spans_end = drop + keep < rows.len ? (sz)rows[drop + keep].spans : self.text_spans.len();
  sz spans_start = drop < rows.len ? (sz)rows[drop].spans : spans_end;
  if (drop > 0)
  {
    for (sz i = 0; i < keep; i++)
    {
      rows[i] = rows[i + drop];
      rows[i].spans -= (int)spans_start;
    }
    TermSpan[] spans = self.text_spans.array_view();
    for (sz i = spans_start; i < spans_end; i++) spans[i - spans_start] = spans[i];
  }
  self.text_rows.size = keep;
  self.text_spans.size = spans_end - spans_start;
}

// Makes *mark follow a row of the screen wherever output moves it.
fn bool Term.track(&self, GhosttyTrackedGridRef* mark, ushort row)
{
  GhosttyPoint at = { .tag = GHOSTTY_POINT_TAG_ACTIVE };
  at.value.coordinate.y = row;
  CInt rc = *mark != null ? ghostty_tracked_grid_ref_set(*mark, self.vt, at) : ghostty_terminal_grid_ref_track(self.vt, at, mark);
  return rc == GHOSTTY_SUCCESS;
}

// The scrollback and the screen as text, or what changed since the last call: rows in the
// scrollback stay as they are, so only those below the first row that was on screen then.
fn void Term.read_text(&self, bool all, CubTermText* out)
{
  GhosttyTerminalScrollbar bar = self.scrollbar();
  ushort cols, cursor_x, cursor_y;
  ghostty_terminal_get(self.vt, GHOSTTY_TERMINAL_DATA_COLS, &cols);
  ghostty_terminal_get(self.vt, GHOSTTY_TERMINAL_DATA_CURSOR_X, &cursor_x);
  ghostty_terminal_get(self.vt, GHOSTTY_TERMINAL_DATA_CURSOR_Y, &cursor_y);
  long total = (long)bar.total;
  long screen = bar.total > bar.len ? (long)(bar.total - bar.len) : 0;
  bool alt = self.on_alt_screen();

  long from = 0;
  long dropped = 0;
  GhosttyPointCoordinate at;
  if (!all && !self.restart && alt == self.mark_alt && (int)cols == self.mark_cols)
  {
    if (ghostty_tracked_grid_ref_point(self.mark, GHOSTTY_POINT_TAG_SCREEN, &at) == GHOSTTY_SUCCESS)
    {
      if ((long)at.y <= self.mark_row && self.mark_row <= (long)self.text_rows.len())
      {
        dropped = self.mark_row - (long)at.y;
        from = (long)at.y < screen ? (long)at.y : screen;
      }
    }
    else if (ghostty_tracked_grid_ref_point(self.last, GHOSTTY_POINT_TAG_SCREEN, &at) == GHOSTTY_SUCCESS)
    {
      if ((long)at.y <= self.last_row) dropped = self.last_row - (long)at.y;
    }
    else
    {
      dropped = (long)self.text_rows.len(); // all that was there is gone
    }
  }
  self.cut_text((sz)dropped, (sz)from);
  if (self.line.len != (sz)cols)
  {
    if (self.line.len > 0) free(self.line);
    self.line = mem::new_array(TermCell, (sz)cols);
  }

  self.text.clear();
  long cursor_row = screen + (long)cursor_y;
  long cursor_col = 0;
  sz used_text = 0;
  sz used_rows = self.text_rows.len();
  for (long y = from; y < total;)
  {
    self.scroll_to(y);
    ghostty_render_state_update(self.shown, self.vt);
    GhosttyRenderStateColors colors = { .size = GhosttyRenderStateColors::size };
    ghostty_render_state_get(self.shown, GHOSTTY_RENDER_STATE_DATA_COLORS, &colors);
    ghostty_render_state_get(self.shown, GHOSTTY_RENDER_STATE_DATA_ROW_ITERATOR, &self.iter);
    long before = y;
    for (long row = y < screen ? y : screen; ghostty_render_state_row_iterator_next(self.iter); row++)
    {
      if (row < y) continue;
      ulong raw;
      bool wrapped;
      ghostty_render_state_row_get(self.iter, GHOSTTY_RENDER_STATE_ROW_DATA_RAW, &raw);
      ghostty_row_get(raw, GHOSTTY_ROW_DATA_WRAP, &wrapped);
      self.read_row(self.line, &colors);
      self.add_text_row(wrapped, rgb_uint(colors.foreground), row == cursor_row ? (int)cursor_x : -1, &cursor_col);
      if (self.text_rows[self.text_rows.len() - 1].len > 0 || row <= cursor_row)
      {
        used_text = self.text.len();
        used_rows = self.text_rows.len();
      }
      y = row + 1;
    }
    if (y == before) break;
  }
  // Empty rows below the cursor are not text, and the last row has no newline.
  self.text.chop(used_text > 0 ? used_text - 1 : 0);
  self.text_rows.size = used_rows;
  self.scroll_to((long)bar.offset >= screen ? -1 : (long)bar.offset);
  ghostty_render_state_update(self.shown, self.vt); // also in the middle of a frame: what was held is gone

  self.restart = !self.track(&self.mark, 0) || !self.track(&self.last, cursor_y);
  self.mark_row = screen;
  self.last_row = cursor_row;
  self.mark_alt = alt;
  self.mark_cols = cols;
  String text = self.text.str_view();
  *out = {
    .dropped = dropped, .kept = from, .text = text.ptr, .len = text.len,
    .top = (long)bar.offset, .cursor_row = cursor_row, .cursor_col = cursor_col,
  };
}

fn Face* term_face(int id) => id >= 0 && id < g_term_faces.len() ? g_term_faces.get_ref(id) : null;

// The colors of the buffer's lines first .. last as spans of faces that live until the next frame.
fn void Term.text_colors(&self, TextBuf* text, sz first, sz last, SpanSet* set)
{
  set.free();
  sz rows = self.text_rows.len();
  if (last >= rows) last = rows - 1;
  if (first > last) return;
  if (last >= text.line_count()) return; // not the text these rows are of
  sz from = (sz)self.text_rows[first].spans;
  sz to = last + 1 < rows ? (sz)self.text_rows[last + 1].spans : self.text_spans.len();
  if (from >= to) return;
  Span[] spans = mem::new_array(Span, to - from);
  sz n = 0;
  for (sz line = first; line <= last; line++)
  {
    long start = (long)text.line_to_byte(line);
    sz end = line + 1 < rows ? (sz)self.text_rows[line + 1].spans : self.text_spans.len();
    for (sz i = (sz)self.text_rows[line].spans; i < end; i++)
    {
      TermSpan* s = self.text_spans.get_ref(i);
      int face = (int)g_term_faces.len();
      g_term_faces.push({ .set = true, .fg = s.fg, .bg = s.bg, .ul_color = s.ul, .flags = s.flags | CUB_FACE_HAS_FG | CUB_FACE_HAS_UL_COLOR });
      spans[n] = { .start = start + (long)s.start, .end = start + (long)s.end, .face = MAX_FACES + face, .order = (int)n };
      n++;
    }
  }
  set.spans = spans;
}

// ---------------------------------------------------------------------------
// Input
// ---------------------------------------------------------------------------

fn CInt term_named_key(String name)
{
  switch (name)
  {
    case "enter": return GHOSTTY_KEY_ENTER;
    case "tab": return GHOSTTY_KEY_TAB;
    case "backspace": return GHOSTTY_KEY_BACKSPACE;
    case "delete": return GHOSTTY_KEY_DELETE;
    case "escape": return GHOSTTY_KEY_ESCAPE;
    case "insert": return GHOSTTY_KEY_INSERT;
    case "left": return GHOSTTY_KEY_ARROW_LEFT;
    case "right": return GHOSTTY_KEY_ARROW_RIGHT;
    case "up": return GHOSTTY_KEY_ARROW_UP;
    case "down": return GHOSTTY_KEY_ARROW_DOWN;
    case "home": return GHOSTTY_KEY_HOME;
    case "end": return GHOSTTY_KEY_END;
    case "pageup": return GHOSTTY_KEY_PAGE_UP;
    case "pagedown": return GHOSTTY_KEY_PAGE_DOWN;
  }
  if (name.len >= 2 && name[0] == 'f')
  {
    int n = 0;
    foreach (c : name[1..]) n = n * 10 + (int)(c - '0');
    if (n >= 1 && n <= 12) return GHOSTTY_KEY_F1 + n - 1;
  }
  return GHOSTTY_KEY_UNIDENTIFIED;
}

const String TERM_SYMBOLS         = "`\\[],=-.';/";
const String TERM_SHIFTED_SYMBOLS = "~|{}<+_>\":?";
const String TERM_SHIFTED_DIGITS  = ")!@#$%^&*(";
const CInt[*] TERM_SYMBOL_KEYS = {
  GHOSTTY_KEY_BACKQUOTE, GHOSTTY_KEY_BACKSLASH, GHOSTTY_KEY_BRACKET_LEFT, GHOSTTY_KEY_BRACKET_RIGHT, GHOSTTY_KEY_COMMA,
  GHOSTTY_KEY_EQUAL, GHOSTTY_KEY_MINUS, GHOSTTY_KEY_PERIOD, GHOSTTY_KEY_QUOTE, GHOSTTY_KEY_SEMICOLON, GHOSTTY_KEY_SLASH,
};

// The key of a US keyboard that types `c`, for the protocols that name keys.
fn CInt term_char_key(char c)
{
  if (c >= 'a' && c <= 'z') return GHOSTTY_KEY_A + (CInt)(c - 'a');
  if (c >= 'A' && c <= 'Z') return GHOSTTY_KEY_A + (CInt)(c - 'A');
  if (c >= '0' && c <= '9') return GHOSTTY_KEY_DIGIT_0 + (CInt)(c - '0');
  if (c == ' ') return GHOSTTY_KEY_SPACE;
  if (try i = TERM_SYMBOLS.index_of_char(c)) return TERM_SYMBOL_KEYS[i];
  if (try i = TERM_SHIFTED_SYMBOLS.index_of_char(c)) return TERM_SYMBOL_KEYS[i];
  if (try i = TERM_SHIFTED_DIGITS.index_of_char(c)) return GHOSTTY_KEY_DIGIT_0 + (CInt)i;
  return GHOSTTY_KEY_UNIDENTIFIED;
}

fn void Term.press(&self, CInt key, uint mods, ushort consumed, String text, uint unshifted)
{
  char[128] bytes;
  usz n;
  ghostty_key_encoder_set_from_terminal(self.keys, self.vt);
  ghostty_key_event_set_action(self.key, GHOSTTY_KEY_ACTION_PRESS);
  ghostty_key_event_set_key(self.key, key);
  ghostty_key_event_set_mods(self.key, (ushort)mods); // CUB_MOD_* have the library's values
  ghostty_key_event_set_consumed_mods(self.key, consumed);
  ghostty_key_event_set_utf8(self.key, to_ghostty(text));
  ghostty_key_event_set_unshifted_codepoint(self.key, unshifted);
  if (ghostty_key_encoder_encode(self.keys, self.key, &bytes, bytes.len, &n) == GHOSTTY_SUCCESS)
  {
    self.reply.append_bytes(bytes[:(sz)n]);
  }
}

// ---------------------------------------------------------------------------
// ABI
// ---------------------------------------------------------------------------

// Starts a program (cub_proc_start) on a terminal of cols x rows cells. Returns the terminal and
// puts the program's handle into *proc; its exit is delivered by cub_proc_next as usual.
fn long cub_term_open(char* args, long args_len, char* env, long env_len, char* cwd, int cols, int rows, long scrollback,
                      long* proc, char* err, long errcap) @export("cub_term_open")
{
  if (cols < 1 || rows < 1 || cols > 4096 || rows > 4096 || scrollback < 0 || proc == null) return CUB_E_INVALID;
  sz slot = 0;
  while (slot < MAX_TERMS && g_terms[slot] != null) slot++;
  if (slot == MAX_TERMS) return CUB_E_INVALID;
  UiState* u = ui_state();
  u.r.ensure_glyph_cache(u.cfg.font_px);
  int cell_w = max(u.r.advance('0'), 1);
  int cell_h = max(u.r.line_h, 1);
  Term* t = term_create(cols, rows, cell_w, cell_h, scrollback);
  if (t == null) return CUB_E_IO;
  CubPtySize size = { .cols = cols, .rows = rows, .width = cols * cell_w, .height = rows * cell_h };
  long p = proc_launch(args, args_len, env, env_len, cwd, 1, &size, t, err, errcap);
  if (p < 0)
  {
    t.free();
    return p;
  }
  t.proc = p;
  *proc = p;
  g_terms[slot] = t;
  return handle_encode(&g_term_gens, slot);
}

// Ends the program when it still runs.
fn int cub_term_free(long term) @export("cub_term_free")
{
  Term* t = term_get(term);
  if (t == null) return CUB_E_BAD_HANDLE;
  if (t.proc != 0) proc_drop_term(t.proc);
  t.free();
  sz slot = (sz)handle_slot(&g_term_gens, term);
  g_terms[slot] = null;
  g_term_gens[slot] += 1;
  ui_state().redraw = true;
  return CUB_OK;
}

fn void term_free_all()
{
  for (sz i = 0; i < MAX_TERMS; i++)
  {
    if (g_terms[i] != null) cub_term_free(handle_encode(&g_term_gens, i));
  }
  g_term_faces.free();
}

// Also after a change of the font: the size of the cells is told, too.
fn int cub_term_resize(long term, int cols, int rows) @export("cub_term_resize")
{
  Term* t = term_get(term);
  if (t == null) return CUB_E_BAD_HANDLE;
  if (cols < 1 || rows < 1 || cols > 4096 || rows > 4096) return CUB_E_INVALID;
  UiState* u = ui_state();
  u.r.ensure_glyph_cache(u.cfg.font_px);
  t.cell_w = max(u.r.advance('0'), 1);
  t.cell_h = max(u.r.line_h, 1);
  t.restart = true;
  if (ghostty_terminal_resize(t.vt, (ushort)cols, (ushort)rows, (uint)t.cell_w, (uint)t.cell_h) != GHOSTTY_SUCCESS) return CUB_E_IO;
  CubPtySize size = { .cols = cols, .rows = rows, .width = cols * t.cell_w, .height = rows * t.cell_h };
  if (t.proc != 0) proc_resize_pty(t.proc, &size);
  t.flush();
  return CUB_OK;
}

// `ansi`: the first 16 colors of the palette, or null for the usual ones.
fn int cub_term_colors(long term, uint fg, uint bg, uint cursor, uint* ansi) @export("cub_term_colors")
{
  Term* t = term_get(term);
  if (t == null) return CUB_E_BAD_HANDLE;
  GhosttyColorRgb f = ghostty_rgb(fg);
  GhosttyColorRgb b = ghostty_rgb(bg);
  GhosttyColorRgb c = ghostty_rgb(cursor);
  GhosttyColorRgb[256] palette;
  ghostty_color_palette_default(&palette);
  if (ansi != null)
  {
    for (int i = 0; i < 16; i++) palette[i] = ghostty_rgb(ansi[i]);
  }
  ghostty_terminal_set(t.vt, GHOSTTY_TERMINAL_OPT_COLOR_FOREGROUND, &f);
  ghostty_terminal_set(t.vt, GHOSTTY_TERMINAL_OPT_COLOR_BACKGROUND, &b);
  ghostty_terminal_set(t.vt, GHOSTTY_TERMINAL_OPT_COLOR_CURSOR, &c);
  ghostty_terminal_set(t.vt, GHOSTTY_TERMINAL_OPT_COLOR_PALETTE, &palette);
  t.restart = true;
  return CUB_OK;
}

fn int cub_term_info(long term, CubTermInfo* info) @export("cub_term_info")
{
  Term* t = term_get(term);
  if (t == null) return CUB_E_BAD_HANDLE;
  if (info == null) return CUB_E_INVALID;
  GhosttyTerminalScrollbar bar = t.scrollbar();
  ushort cols;
  bool mouse;
  ghostty_terminal_get(t.vt, GHOSTTY_TERMINAL_DATA_COLS, &cols);
  ghostty_terminal_get(t.vt, GHOSTTY_TERMINAL_DATA_MOUSE_TRACKING, &mouse);
  *info = {
    .total = (long)bar.total, .top = (long)bar.offset, .cols = cols, .rows = (int)bar.len,
    .alt = t.on_alt_screen() ? 1 : 0, .mouse = mouse ? 1 : 0,
    .alt_scroll = t.mode(GHOSTTY_MODE_MOUSE_ALTERNATE_SCROLL) ? 1 : 0, .held = t.held_at > 0.0 ? 1 : 0,
  };
  return CUB_OK;
}

// TERM_BELL and so on since the last call.
fn int cub_term_news(long term) @export("cub_term_news")
{
  Term* t = term_get(term);
  if (t == null) return CUB_E_BAD_HANDLE;
  uint news = t.news;
  t.news = 0;
  return (int)news;
}

// The string of TERM_TITLE, TERM_NOTIFY or TERM_CLIPBOARD, valid until the next output. Returns its length.
fn long cub_term_string(long term, int what, char** out) @export("cub_term_string")
{
  Term* t = term_get(term);
  if (t == null) return CUB_E_BAD_HANDLE;
  if (out == null) return CUB_E_INVALID;
  String s;
  switch ((uint)what)
  {
    case TERM_TITLE:
      GhosttyString title;
      ghostty_terminal_get(t.vt, GHOSTTY_TERMINAL_DATA_TITLE, &title);
      s = ghostty_text(title);
    case TERM_NOTIFY: s = t.note.str_view();
    case TERM_CLIPBOARD: s = t.clip.str_view();
    default: return CUB_E_INVALID;
  }
  *out = s.ptr;
  return s.len;
}

// Another program than the first one is in the foreground.
fn int cub_term_busy(long term) @export("cub_term_busy")
{
  Term* t = term_get(term);
  return t != null && t.proc != 0 && proc_pty_busy(t.proc) ? 1 : 0;
}

// Shows the rows from `row` on; the screen when row < 0.
fn int cub_term_scroll(long term, long row) @export("cub_term_scroll")
{
  Term* t = term_get(term);
  if (t == null) return CUB_E_BAD_HANDLE;
  t.scroll_to(row);
  ui_state().redraw = true;
  return CUB_OK;
}

fn int cub_term_text(long term, int all, CubTermText* out) @export("cub_term_text")
{
  Term* t = term_get(term);
  if (t == null) return CUB_E_BAD_HANDLE;
  if (out == null) return CUB_E_INVALID;
  t.read_text(all != 0, out);
  return CUB_OK;
}

// Shows text as if the program had written it.
fn int cub_term_print(long term, char* text, long len) @export("cub_term_print")
{
  Term* t = term_get(term);
  if (t == null) return CUB_E_BAD_HANDLE;
  if (!valid_text(text, len)) return CUB_E_INVALID;
  t.feed(text[:(sz)len]);
  return CUB_OK;
}

// Whether the row goes on in the next one: the newline between them is not the program's.
fn int cub_term_row_wrapped(long term, long row) @export("cub_term_row_wrapped")
{
  Term* t = term_get(term);
  return t != null && row >= 0 && row < (long)t.text_rows.len() && t.text_rows[(sz)row].wrapped ? 1 : 0;
}

// A KEY event that gives no TEXT event. 0 when the terminal has no such key.
fn int cub_term_key(long term, char* name, long len, uint mods) @export("cub_term_key")
{
  Term* t = term_get(term);
  if (t == null) return CUB_E_BAD_HANDLE;
  if (!valid_text(name, len) || len == 0) return CUB_E_INVALID;
  String key = (String)name[:(sz)len];
  if (key == "space") key = " ";
  if (key.len == 1)
  {
    t.press(term_char_key(key[0]), mods, 0, key, key[0]);
  }
  else
  {
    CInt named = term_named_key(key);
    if (named == GHOSTTY_KEY_UNIDENTIFIED) return 0;
    t.press(named, mods, 0, "", 0);
  }
  t.flush();
  return 1;
}

// A TEXT event.
fn int cub_term_type(long term, char* text, long len) @export("cub_term_type")
{
  Term* t = term_get(term);
  if (t == null) return CUB_E_BAD_HANDLE;
  if (!valid_text(text, len)) return CUB_E_INVALID;
  String s = len > 0 ? (String)text[:(sz)len] : "";
  char c = s.len == 1 ? s[0] : 0;
  if (c >= 'A' && c <= 'Z')
  {
    t.press(term_char_key(c), GHOSTTY_MODS_SHIFT, GHOSTTY_MODS_SHIFT, s, (uint)c + 32);
  }
  else if ((c >= 'a' && c <= 'z') || (c >= '0' && c <= '9') || c == ' ')
  {
    t.press(term_char_key(c), 0, 0, s, c);
  }
  else
  {
    t.reply.append_string(s); // which key typed it is not known
  }
  t.flush();
  return CUB_OK;
}

fn bool term_read_paste(void* data, GhosttyString mime, GhosttyWriter writer)
{
  GhosttyString* text = data;
  return writer.write(writer.userdata, text.ptr, text.len);
}

fn int cub_term_paste(long term, char* text, long len) @export("cub_term_paste")
{
  Term* t = term_get(term);
  if (t == null) return CUB_E_BAD_HANDLE;
  if (!valid_text(text, len)) return CUB_E_INVALID;
  GhosttyString content = { text, (usz)len };
  GhosttyString mime = to_ghostty("text/plain");
  GhosttyPaste paste = {
    .size = GhosttyPaste::size, .location = GHOSTTY_CLIPBOARD_LOCATION_STANDARD, .source = GHOSTTY_PASTE_SOURCE_TEXT,
    .mimes = &mime, .mimes_len = 1, .reader = { .read = &term_read_paste, .userdata = &content },
    .allow_unsafe = true, // the user asked for it
  };
  bool pasted;
  CInt rc = ghostty_terminal_paste(t.vt, &paste, &pasted);
  t.flush();
  return rc == GHOSTTY_SUCCESS && pasted ? CUB_OK : CUB_E_IO;
}

// action: 0 press, 1 release, 2 move. button: 0 none, 1 left, 2 middle, 3 right, 4 wheel up,
// 5 wheel down. x, y: window pixels, over a view that shows the terminal's cells.
fn int cub_term_mouse(long term, long view, int action, int button, uint mods, int x, int y, int pressed) @export("cub_term_mouse")
{
  const CInt[6] BUTTONS = {
    0, GHOSTTY_MOUSE_BUTTON_LEFT, GHOSTTY_MOUSE_BUTTON_MIDDLE, GHOSTTY_MOUSE_BUTTON_RIGHT, GHOSTTY_MOUSE_BUTTON_FOUR, GHOSTTY_MOUSE_BUTTON_FIVE,
  };
  Term* t = term_get(term);
  UiView* v = ui_view(view);
  if (t == null || v == null) return CUB_E_BAD_HANDLE;
  if (button < 0 || button > 5 || action < 0 || action > 2) return CUB_E_INVALID;
  UiLayout layout = term_view_layout(ui_state(), v);
  GhosttyMouseEncoderSize size = {
    .size = GhosttyMouseEncoderSize::size,
    .screen_width = (uint)(t.cols * t.cell_w), .screen_height = (uint)(t.rows * t.cell_h),
    .cell_width = (uint)t.cell_w, .cell_height = (uint)t.cell_h,
  };
  bool any_pressed = pressed != 0;
  bool once_per_cell = true;
  ghostty_mouse_encoder_set_from_terminal(t.mouse, t.vt);
  ghostty_mouse_encoder_set(t.mouse, GHOSTTY_MOUSE_ENCODER_OPT_SIZE, &size);
  ghostty_mouse_encoder_set(t.mouse, GHOSTTY_MOUSE_ENCODER_OPT_ANY_BUTTON_PRESSED, &any_pressed);
  ghostty_mouse_encoder_set(t.mouse, GHOSTTY_MOUSE_ENCODER_OPT_TRACK_LAST_CELL, &once_per_cell);
  ghostty_mouse_event_set_action(t.pointer, action);
  if (button > 0)
  {
    ghostty_mouse_event_set_button(t.pointer, BUTTONS[button]);
  }
  else
  {
    ghostty_mouse_event_clear_button(t.pointer);
  }
  ghostty_mouse_event_set_mods(t.pointer, (ushort)mods);
  ghostty_mouse_event_set_position(t.pointer, { (float)(x - layout.text_x), (float)(y - layout.text_y) });
  char[128] bytes;
  usz n;
  if (ghostty_mouse_encoder_encode(t.mouse, t.pointer, &bytes, bytes.len, &n) == GHOSTTY_SUCCESS) t.reply.append_bytes(bytes[:(sz)n]);
  t.flush();
  return CUB_OK;
}

// Tells a program that asked for it whether its window has the focus.
fn int cub_term_focus(long term, int focused) @export("cub_term_focus")
{
  Term* t = term_get(term);
  if (t == null) return CUB_E_BAD_HANDLE;
  if (!t.mode(GHOSTTY_MODE_FOCUS_EVENT)) return CUB_OK;
  char[16] bytes;
  usz n;
  if (ghostty_focus_encode(focused != 0 ? GHOSTTY_FOCUS_GAINED : GHOSTTY_FOCUS_LOST, &bytes, bytes.len, &n) == GHOSTTY_SUCCESS)
  {
    t.reply.append_bytes(bytes[:(sz)n]);
  }
  t.flush();
  return CUB_OK;
}

// `show`: TERM_CELLS, TERM_TEXT, or 0 for an ordinary view again.
fn int cub_view_set_term(long view, long term, int show) @export("cub_view_set_term")
{
  UiView* v = ui_view(view);
  if (v == null) return CUB_E_BAD_HANDLE;
  if (show < 0 || show > TERM_TEXT) return CUB_E_INVALID;
  if (show != 0 && term_get(term) == null) return CUB_E_BAD_HANDLE;
  if (v.term == term && v.term_show == show) return CUB_OK;
  v.term = term;
  v.term_show = show;
  v.rect.flags = v.view_flags();
  v.row_key.valid = false;
  ui_state().redraw = true;
  return CUB_OK;
}

fn UiLayout term_view_layout(UiState* u, UiView* v)
{
  UiConfig cfg = view_cfg(u, v);
  CubViewRect rect = ui_view_rect(u, v);
  rect.flags &= ~TERM_HIDDEN_PARTS;
  return u.r.view_layout(&cfg, &rect, 1, "");
}

// How many cells fit into the view's text area.
fn int cub_view_grid(long view, int* cols, int* rows) @export("cub_view_grid")
{
  UiView* v = ui_view(view);
  if (v == null) return CUB_E_BAD_HANDLE;
  if (cols == null || rows == null) return CUB_E_INVALID;
  UiState* u = ui_state();
  UiLayout layout = term_view_layout(u, v);
  *cols = layout.usable_w / max(u.r.advance('0'), 1);
  *rows = (int)layout.visible_lines;
  return CUB_OK;
}
