-- Temporary stub, replaced in wave 2. Records the last event and quits on Ctrl+Q.
local ffi = require "ffi"

ffi.cdef [[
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
} CubEventStub;
void cub_sys_quit(void);
]]

local CUB_EV_KEY, CUB_MOD_CTRL = 1, 2

last_event_kind = 0
last_event_key = ""

function cub_dispatch(ev)
  ev = ffi.cast("CubEventStub*", ev)
  last_event_kind = ev.kind
  last_event_key = ffi.string(ev.key, ev.key_len)
  if ev.kind == CUB_EV_KEY and last_event_key == "q" and bit.band(ev.mods, CUB_MOD_CTRL) ~= 0 then
    ffi.C.cub_sys_quit()
  end
end
