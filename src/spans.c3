module cub;
import std;

// Faces and per-view spans: storage, validation and per-position face composition.
// Pure data, no drawing: render.c3 asks a SpanCursor for the composed face at each
// character and paints it.
//
// Internal interface (frozen; render.c3 / api_ui.c3 depend on it):
//   g_faces                                face table, index = face id (0 unused)
//   fn void faces_reset()                  clears every face (ui_close)
//   fn Face* face_get(int id)              null for 0, out of range or never set
//   SpanSet                                one view's spans, sorted by (start, order)
//     fn int SpanSet.set(&self, CubSpan* spans, int count)
//         CUB_OK; CUB_E_INVALID for count < 0, spans == null with count > 0, a face id
//         outside 0..255, or more than MAX_SPAN_OVERLAP spans covering one byte;
//         CUB_E_RANGE for start < 0 or end < start. On error the previous set is kept.
//         Empty spans (end == start) and face-0 spans are dropped.
//     fn void SpanSet.free(&self)
//     fn bool SpanSet.is_empty(&self)
//   SpanCursor                             walks one SpanSet with non-decreasing positions
//     fn void SpanCursor.init(&self, SpanSet* set, long pos)
//     fn Composed* SpanCursor.at(&self, long pos)
//         composed face for the byte at pos; pos must not decrease between calls (forward
//         jumps are fine). O(1) while pos < next_boundary; recomposes only at boundaries.
//
// Composition over the spans covering a byte, in ascending (priority, order):
//   fg        highest span whose face has HAS_FG
//   bg        highest span whose face has HAS_BG; bg_priority is that span's priority and
//             bg_extend whether its face has EXTEND
//   underline highest span whose face has UNDERLINE or WAVY (WAVY when both); ul_color is its HAS_UL_COLOR
//             color, else has_ul_color = false (render uses the final fg)
//   inverse   true when any covering span's face has INVERSE
//   family    highest span whose face has a family_id; 0 = the default family
//   style     FONT_BOLD / FONT_ITALIC: highest span whose face sets each, so a face
//             without them keeps what lies under it
// Faces never set (or ids out of range) contribute nothing.

const int MAX_FACES        = 256;
const int MAX_SPAN_OVERLAP = 32;
const int REGION_PRIORITY  = 100;

struct Face
{
  bool set;
  uint fg;
  uint bg;
  uint ul_color;
  uint flags;
  int family;
  float scale; // 0 = unset
}

Face[MAX_FACES] g_faces;

enum UlStyle : char
{
  NONE,
  LINE,
  WAVY,
}

struct Composed
{
  bool has_fg;
  bool has_bg;
  bool bg_extend;
  bool bg_pill;
  bool has_ul_color;
  bool inverse;
  bool strike; // only terminals have it (TERM_STRIKE)
  UlStyle underline;
  uint style; // FONT_BOLD | FONT_ITALIC
  int family;
  int bg_priority;
  long bg_start;
  long bg_end;
  float scale; // 0 = unset: the highest-priority face that sets one wins
  char[3] fg;
  char[3] bg;
  char[3] ul_color;
}

struct Span
{
  long start;
  long end;
  int face;
  int priority;
  int order; // index in the array given to SpanSet.set
}

struct SpanSet
{
  Span[] spans; // sorted by (start, order)
}

struct SpanCursor
{
  SpanSet* set;
  sz next;                           // index of the next span not yet activated
  int[MAX_SPAN_OVERLAP] active;      // indices into set.spans, ascending (priority, order)
  int active_len;
  long next_boundary;                // min(next start, smallest active end)
  Composed cur;
}

fn void faces_reset()
{
  g_faces = {};
}

fn Face* face_get(int id)
{
  if (id >= MAX_FACES) return term_face(id - MAX_FACES);
  if (id <= 0) return null;
  Face* f = &g_faces[id];
  return f.set ? f : null;
}

fn int cub_ui_set_face(int id, CubFace* face) @export("cub_ui_set_face")
{
  if (id <= 0 || id >= MAX_FACES || face == null || face.family_id < 0 || face.family_id >= MAX_FAMILIES) return CUB_E_INVALID;
  if (!(face.scale >= 0.0f && face.scale <= 16.0f)) return CUB_E_INVALID;
  Face* old = &g_faces[id];
  bool layout_changed = !old.set
    ? (face.scale != 0.0f || face.family_id != 0 || (face.flags & (CUB_FACE_BOLD | CUB_FACE_ITALIC)) != 0)
    : (old.scale != face.scale || old.family != face.family_id
       || (old.flags & (CUB_FACE_BOLD | CUB_FACE_ITALIC)) != (face.flags & (CUB_FACE_BOLD | CUB_FACE_ITALIC)));
  g_faces[id] = { .set = true, .fg = face.fg, .bg = face.bg, .ul_color = face.ul_color, .flags = face.flags, .family = face.family_id, .scale = face.scale };
  ui_state().redraw = true;
  if (layout_changed) ui_state().layout_gen += 1;
  return CUB_OK;
}

fn int SpanSet.set(&self, CubSpan* spans, int count)
{
  if (count < 0 || (count > 0 && spans == null)) return CUB_E_INVALID;
  sz kept = 0;
  for (int i = 0; i < count; i++)
  {
    CubSpan* s = &spans[i];
    if (s.face < 0 || s.face >= MAX_FACES) return CUB_E_INVALID;
    if (s.start < 0 || s.end < s.start) return CUB_E_RANGE;
    if (s.end > s.start && s.face != 0) kept++;
  }
  if (kept == 0)
  {
    self.free();
    return CUB_OK;
  }
  Span[] out = mem::new_array(Span, kept);
  sz n = 0;
  for (int i = 0; i < count; i++)
  {
    CubSpan* s = &spans[i];
    if (s.end == s.start || s.face == 0) continue;
    out[n++] = { .start = s.start, .end = s.end, .face = s.face, .priority = s.priority, .order = i };
  }
  // Already-sorted input is the common case (decor pushes in start order);
  // sorting it again with quicksort degrades to O(N^2). Heapsort otherwise.
  bool already_sorted = true;
  for (sz i = 1; i < out.len; i++)
  {
    if (out[i].start < out[i - 1].start || (out[i].start == out[i - 1].start && out[i].order < out[i - 1].order))
    {
      already_sorted = false;
      break;
    }
  }
  if (!already_sorted)
  {
    span_heapsort(out);
  }
  // Sweep: ends of spans covering the current start; more than MAX_SPAN_OVERLAP is invalid.
  long[MAX_SPAN_OVERLAP] ends;
  int live = 0;
  foreach (&sp : out)
  {
    int w = 0;
    for (int j = 0; j < live; j++) if (ends[j] > sp.start) ends[w++] = ends[j];
    live = w;
    if (live == MAX_SPAN_OVERLAP)
    {
      free(out);
      return CUB_E_INVALID;
    }
    ends[live++] = sp.end;
  }
  self.free();
  self.spans = out;
  return CUB_OK;
}

fn int span_less(Span a, Span b) @inline => a.start != b.start ? (a.start < b.start ? -1 : 1) : (a.order < b.order ? -1 : (a.order > b.order ? 1 : 0));

fn void span_sift_down(Span[] arr, sz root, sz end)
{
  while (true)
  {
    sz child = root * 2 + 1;
    if (child >= end) return;
    if (child + 1 < end && span_less(arr[child], arr[child + 1]) < 0) child += 1;
    if (span_less(arr[root], arr[child]) >= 0) return;
    Span swap = arr[root];
    arr[root] = arr[child];
    arr[child] = swap;
    root = child;
  }
}

fn void span_heapsort(Span[] arr)
{
  if (arr.len < 2) return;
  for (sz i = arr.len / 2; i > 0; i--)
  {
    span_sift_down(arr, i - 1, arr.len);
  }
  for (sz end = arr.len; end > 1; end--)
  {
    Span swap = arr[0];
    arr[0] = arr[end - 1];
    arr[end - 1] = swap;
    span_sift_down(arr, 0, end - 1);
  }
}

fn void SpanSet.free(&self)
{
  if (self.spans.len > 0) free(self.spans);
  self.spans = {};
}

fn bool SpanSet.is_empty(&self) @inline => self.spans.len == 0;

fn uint face_style(uint flags) @inline
{
  return ((flags & CUB_FACE_BOLD) != 0 ? FONT_BOLD : 0) | ((flags & CUB_FACE_ITALIC) != 0 ? FONT_ITALIC : 0);
}

// Lays a face C3 applies itself (the escape face) over the composed span face. A
// highlight that sets both colors keeps them.
fn void Composed.overlay(&self, Face* f)
{
  if (f == null) return;
  if ((f.flags & CUB_FACE_HAS_FG) != 0 && !(self.has_fg && self.has_bg))
  {
    self.has_fg = true;
    self.fg = rgb_of(f.fg);
  }
  if ((f.flags & CUB_FACE_HAS_BG) != 0 && !self.has_bg)
  {
    self.has_bg = true;
    self.bg = rgb_of(f.bg);
    self.bg_pill = (f.flags & CUB_FACE_PILL) != 0;
  }
  if (self.underline == NONE && (f.flags & (CUB_FACE_UNDERLINE | CUB_FACE_WAVY)) != 0)
  {
    self.underline = (f.flags & CUB_FACE_WAVY) != 0 ? UlStyle.WAVY : UlStyle.LINE;
    self.has_ul_color = (f.flags & CUB_FACE_HAS_UL_COLOR) != 0;
    self.ul_color = rgb_of(f.ul_color);
  }
  if ((f.flags & CUB_FACE_INVERSE) != 0) self.inverse = true;
    if (self.family == 0) self.family = f.family;
    if (self.scale == 0.0f) self.scale = f.scale;
    self.style |= face_style(f.flags);
  }

// Overlays a higher-priority composed face (decor) onto a lower-priority one (syntax).
fn void Composed.overlay_composed(&self, Composed* top)
{
  if (top == null) return;
  if (top.has_fg)
  {
    self.has_fg = true;
    self.fg = top.fg;
  }
  if (top.has_bg)
  {
    self.has_bg = true;
    self.bg = top.bg;
    self.bg_priority = top.bg_priority;
    self.bg_extend = top.bg_extend;
    self.bg_pill = top.bg_pill;
    self.bg_start = top.bg_start;
    self.bg_end = top.bg_end;
  }
  if (top.underline != NONE)
  {
    self.underline = top.underline;
    self.has_ul_color = top.has_ul_color;
    self.ul_color = top.ul_color;
  }
  if (top.inverse) self.inverse = true;
  if (top.strike) self.strike = true;
  if (top.family != 0) self.family = top.family;
  if (top.scale != 0.0f) self.scale = top.scale;
  self.style |= top.style;
}

// Activates every span with start <= pos and end > pos from `next` on, keeping `active`
// sorted by (priority, order), then recomposes `cur` and next_boundary.
fn void SpanCursor.advance(&self, long pos)
{
  Span[] sp = self.set.spans;
  int w = 0;
  for (int j = 0; j < self.active_len; j++)
  {
    if (sp[self.active[j]].end > pos) self.active[w++] = self.active[j];
  }
  self.active_len = w;
  while (self.next < sp.len && sp[self.next].start <= pos)
  {
    int idx = (int)self.next++;
    Span* s = &sp[idx];
    if (s.end <= pos) continue;
    int k = self.active_len;
    while (k > 0)
    {
      Span* p = &sp[self.active[k - 1]];
      if (p.priority < s.priority || (p.priority == s.priority && p.order < s.order)) break;
      self.active[k] = self.active[k - 1];
      k--;
    }
    self.active[k] = idx;
    self.active_len++;
  }
  long nb = self.next < sp.len ? sp[self.next].start : long::max;
  Composed c;
  bool has_ul = false;
  for (int j = self.active_len - 1; j >= 0; j--)
  {
    Span* s = &sp[self.active[j]];
    if (s.end < nb) nb = s.end;
    Face* f = face_get(s.face);
    if (!f) continue;
    if (f.flags & CUB_FACE_INVERSE) c.inverse = true;
    if (f.flags & TERM_STRIKE) c.strike = true;
    // Bold and italic have no "off" value, so the highest span setting each wins
    // and the others add nothing.
    c.style |= face_style(f.flags);
    if (c.family == 0) c.family = f.family;
    if (c.scale == 0.0f) c.scale = f.scale;
    if (!c.has_fg && (f.flags & CUB_FACE_HAS_FG))
    {
      c.has_fg = true;
      c.fg = rgb_of(f.fg);
    }
    if (!c.has_bg && (f.flags & CUB_FACE_HAS_BG))
    {
      c.has_bg = true;
      c.bg_priority = s.priority;
      c.bg_extend = (f.flags & CUB_FACE_EXTEND) != 0;
      c.bg_pill = (f.flags & CUB_FACE_PILL) != 0;
      c.bg_start = s.start;
      c.bg_end = s.end;
      c.bg = rgb_of(f.bg);
    }
    if (!has_ul && (f.flags & (CUB_FACE_UNDERLINE | CUB_FACE_WAVY)))
    {
      has_ul = true;
      c.underline = (f.flags & CUB_FACE_WAVY) ? UlStyle.WAVY : UlStyle.LINE;
      if (f.flags & CUB_FACE_HAS_UL_COLOR)
      {
        c.has_ul_color = true;
        c.ul_color = rgb_of(f.ul_color);
      }
    }
  }
  self.cur = c;
  self.next_boundary = nb;
}

fn void SpanCursor.init(&self, SpanSet* set, long pos)
{
  *self = { .set = set, .next_boundary = long::max };
  self.advance(pos);
}

fn Composed* SpanCursor.at(&self, long pos)
{
  if (pos >= self.next_boundary) self.advance(pos);
  return &self.cur;
}
