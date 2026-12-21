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
//   underline highest span whose face has UNDERLINE or WAVY; ul_color is its HAS_UL_COLOR
//             color, else has_ul_color = false (render uses the final fg)
//   inverse   true when any covering span's face has INVERSE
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
  bool has_ul_color;
  bool inverse;
  UlStyle underline;
  int bg_priority;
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
  if (id <= 0 || id >= MAX_FACES) return null;
  Face* f = &g_faces[id];
  return f.set ? f : null;
}

fn int cub_ui_set_face(int id, CubFace* face) @export("cub_ui_set_face")
{
  if (id <= 0 || id >= MAX_FACES || face == null) return CUB_E_INVALID;
  g_faces[id] = { .set = true, .fg = face.fg, .bg = face.bg, .ul_color = face.ul_color, .flags = face.flags };
  ui_state().redraw = true;
  return CUB_OK;
}

fn int SpanSet.set(&self, CubSpan* spans, int count)
{
  if (count < 0 || (count > 0 && spans == null)) return CUB_E_INVALID;
  return CUB_OK;
}

fn void SpanSet.free(&self)
{
  if (self.spans.len > 0) free(self.spans);
  self.spans = {};
}

fn bool SpanSet.is_empty(&self) @inline => self.spans.len == 0;

fn void SpanCursor.init(&self, SpanSet* set, long pos)
{
  *self = { .set = set, .next_boundary = long::max };
}

fn Composed* SpanCursor.at(&self, long pos)
{
  return &self.cur;
}
